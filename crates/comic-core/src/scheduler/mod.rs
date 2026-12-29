//! Job scheduler: create, list, cancel, background run.

use crate::config::AppConfig;
use crate::error::{AppError, AppResult};
use crate::job::{CreateJobRequest, CreateJobResult, JobManifest, JobState, JobStatus, ResumeHint};
use crate::pipeline::{self, new_gpu_lock, GpuLock, ProgressCallback};
use comic_engines::{EngineHub, EngineInfo, EngineKind, MockEngine, UpscaleEngine};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex as StdMutex};
use std::time::Duration;
use tokio::sync::RwLock;
use tokio_util::sync::CancellationToken;
use tracing::{info, warn};

enum WorkerSlot {
    Pending,
    Running(tokio::task::JoinHandle<()>),
}

struct ClearActive(Arc<AtomicBool>);

impl Drop for ClearActive {
    fn drop(&mut self) {
        self.0.store(false, Ordering::Release);
    }
}

struct LiveJob {
    manifest: Arc<RwLock<JobManifest>>,
    cancel: CancellationToken,
    /// 源路径快照：jobs 锁内做同源去重，避免嵌套读 manifest 锁
    source: PathBuf,
    /// worker 仍视为活动（含 handle 尚未挂上的预约窗口）
    active: Arc<AtomicBool>,
    /// remove_job 等待超时后置位：worker 后续 save() 全部跳过，防目录复活
    abandoned: Arc<AtomicBool>,
    /// worker 任务句柄：remove_job 等其挂上并退出，避免删除后目录被重建
    handle: Arc<StdMutex<WorkerSlot>>,
    handle_ready: Arc<tokio::sync::Notify>,
}

pub struct Scheduler {
    pub(super) cfg: AppConfig,
    pub(super) gpu: GpuLock,
    hub: EngineHub,
    override_engine: Option<Arc<dyn UpscaleEngine>>,
    jobs: Arc<RwLock<HashMap<String, LiveJob>>>,
    on_progress: Arc<RwLock<Option<ProgressCallback>>>,
    pub(super) library: Arc<StdMutex<crate::library::LibraryStore>>,
    pub(super) reader_enhance_cancels: Arc<StdMutex<Vec<(u64, String, CancellationToken)>>>,
    pub(super) reader_enhance_cancel_seq: AtomicU64,
    /// Serializes resume discovery with finished-job GC so a resumed id is not deleted mid-insert.
    gc: tokio::sync::Mutex<()>,
    /// Terminal disk jobs: reuse JobStatus while manifest mtime/len are unchanged.
    disk_status_cache: Arc<StdMutex<HashMap<String, CachedDiskStatus>>>,
    /// Last successful source validate. Estimate and job creation reuse it.
    source_validation: Arc<StdMutex<Option<CachedValidation>>>,
    /// One in-flight validate per scheduler, so estimate does not scan the book again.
    validate_gate: Arc<tokio::sync::Mutex<()>>,
    /// Whole-book job queue semaphore: serializes extract+enhance+repack across books
    /// so submitting multiple books keeps later jobs in `Pending` without concurrent disk extraction.
    job_permits: Arc<tokio::sync::Semaphore>,
}

struct CachedValidation {
    path: PathBuf,
    mtime_nanos: u128,
    len: u64,
    result: crate::archive::ValidateResult,
}

struct CachedDiskStatus {
    mtime_nanos: u128,
    len: u64,
    status: JobStatus,
}

pub(super) fn source_stamp(path: &Path) -> Option<(u128, u64)> {
    let meta = std::fs::metadata(path).ok()?;
    let modified = meta.modified().ok()?;
    let nanos = modified
        .duration_since(std::time::UNIX_EPOCH)
        .ok()?
        .as_nanos();
    Some((nanos, meta.len()))
}

mod cache;
mod library;
mod reader;
#[cfg(test)]
mod tests;

/// 在 blocking 线程里删缓存。需要时先独占读页，再拿 mobi 构建锁，锁盖住整个 `op`。
pub(super) async fn blocking_cache_op<T, F>(
    gate_reads: bool,
    lock_mobi: bool,
    op: F,
) -> AppResult<T>
where
    T: Send + 'static,
    F: FnOnce() -> AppResult<T> + Send + 'static,
{
    tokio::task::spawn_blocking(move || {
        let _reads = if gate_reads {
            Some(
                crate::reader::acquire_reader_clear_permit(Duration::from_secs(5))
                    .ok_or_else(|| AppError::invalid("正在读取，请稍后再清理缓存"))?,
            )
        } else {
            None
        };
        let _mobi = if lock_mobi {
            Some(crate::ebook::mobi_build_lock())
        } else {
            None
        };
        op()
    })
    .await
    .map_err(|e| AppError::internal(format!("缓存清理 join: {e}")))?
}

impl Scheduler {
    pub fn new(cfg: AppConfig) -> AppResult<Self> {
        cfg.ensure_dirs()?;
        let hub = EngineHub::from_config(
            cfg.waifu2x_bin.as_deref(),
            cfg.models_dir.as_deref(),
            cfg.use_mock_engine,
            cfg.allow_mock_fallback,
        );
        let library = Arc::new(StdMutex::new(crate::library::LibraryStore::open(&cfg)?));
        Ok(Self {
            cfg,
            gpu: new_gpu_lock(),
            hub,
            override_engine: None,
            jobs: Arc::new(RwLock::new(HashMap::new())),
            on_progress: Arc::new(RwLock::new(None)),
            library,
            reader_enhance_cancels: Arc::new(StdMutex::new(Vec::new())),
            reader_enhance_cancel_seq: AtomicU64::new(0),
            gc: tokio::sync::Mutex::new(()),
            disk_status_cache: Arc::new(StdMutex::new(HashMap::new())),
            source_validation: Arc::new(StdMutex::new(None)),
            validate_gate: Arc::new(tokio::sync::Mutex::new(())),
            job_permits: Arc::new(tokio::sync::Semaphore::new(1)),
        })
    }

    /// 启动时把"会自己长个儿"的缓存夹回上限。
    ///
    /// 只在代码里补上上限是不够的：淘汰挂在"构建新缓存"那条路径上，
    /// 所以**存量**超限的部分要等用户下次打开同类型的新书才会被回收。
    /// 这里在启动时补跑一次，让历史上已经长出去的部分也收回来。
    ///
    /// 放独立线程：遍历上 GB 的目录树有真实磁盘 IO，不能拖慢启动。
    /// 失败只记日志 —— 缓存清不掉不该影响应用能用。
    pub fn spawn_cache_maintenance(&self) {
        let cfg = self.cfg.clone();
        let spawn = std::thread::Builder::new()
            .name("cache-maintenance".into())
            .spawn(move || {
                // 不拿读页写锁：拿到之后会把「刚翻完的那本」也删掉，下一页整本重建。
                // 正在读的目录由 pin 跳过。
                if let Err(e) = crate::ebook::evict_mobi_cache_blocking(&cfg, None) {
                    warn!(error = %e.message, "mobi cache eviction failed");
                }
            });
        if let Err(e) = spawn {
            warn!(error = %e, "failed to spawn cache maintenance thread");
        }
    }

    pub fn with_engine(cfg: AppConfig, engine: Arc<dyn UpscaleEngine>) -> AppResult<Self> {
        cfg.ensure_dirs()?;
        let hub = EngineHub::from_config(
            cfg.waifu2x_bin.as_deref(),
            cfg.models_dir.as_deref(),
            true,
            true,
        );
        let library = Arc::new(StdMutex::new(crate::library::LibraryStore::open(&cfg)?));
        Ok(Self {
            cfg,
            gpu: new_gpu_lock(),
            hub,
            override_engine: Some(engine),
            jobs: Arc::new(RwLock::new(HashMap::new())),
            on_progress: Arc::new(RwLock::new(None)),
            library,
            reader_enhance_cancels: Arc::new(StdMutex::new(Vec::new())),
            reader_enhance_cancel_seq: AtomicU64::new(0),
            gc: tokio::sync::Mutex::new(()),
            disk_status_cache: Arc::new(StdMutex::new(HashMap::new())),
            source_validation: Arc::new(StdMutex::new(None)),
            validate_gate: Arc::new(tokio::sync::Mutex::new(())),
            job_permits: Arc::new(tokio::sync::Semaphore::new(1)),
        })
    }

    pub async fn set_progress_callback(&self, cb: ProgressCallback) {
        *self.on_progress.write().await = Some(cb);
    }

    pub async fn clear_progress_callback(&self) {
        *self.on_progress.write().await = None;
    }

    /// Gracefully cancel and drain all in-flight jobs within `timeout` before process exit.
    pub async fn shutdown(&self, timeout: Duration) {
        self.cancel_reader_enhance();
        let lives: Vec<(String, LiveJob)> = {
            let mut map = self.jobs.write().await;
            map.drain().collect()
        };
        if lives.is_empty() {
            return;
        }
        let deadline = tokio::time::Instant::now() + timeout;
        for (id, live) in lives {
            live.cancel.cancel();
            live.active.store(false, Ordering::Release);
            if let Ok(mut m) = live.manifest.try_write() {
                if !matches!(
                    m.state,
                    JobState::Completed | JobState::Failed | JobState::Cancelled
                ) {
                    m.state = JobState::Cancelling;
                    let _ = m.save();
                }
            }
            let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
            if remaining.is_zero() {
                warn!(job = %id, "shutdown: drain budget exhausted");
                persist_shutdown_timeout_cancelled(&live).await;
                live.abandoned.store(true, Ordering::Release);
                continue;
            }
            if let Some(handle) = wait_for_worker_handle(&live, remaining).await {
                let rem = deadline.saturating_duration_since(tokio::time::Instant::now());
                if rem.is_zero() || tokio::time::timeout(rem, handle).await.is_err() {
                    warn!(job = %id, "shutdown: worker timed out");
                    persist_shutdown_timeout_cancelled(&live).await;
                    live.abandoned.store(true, Ordering::Release);
                }
            } else {
                warn!(job = %id, "shutdown: worker handle unavailable");
                persist_shutdown_timeout_cancelled(&live).await;
                live.abandoned.store(true, Ordering::Release);
            }
        }
    }

    pub fn config(&self) -> &AppConfig {
        &self.cfg
    }

    pub fn engine(&self) -> Arc<dyn UpscaleEngine> {
        self.pick_engine(self.hub.default_kind())
            .unwrap_or_else(|_| Arc::new(MockEngine::default()))
    }

    pub fn catalog(&self) -> Vec<EngineInfo> {
        self.hub.catalog()
    }

    fn pick_engine(&self, kind: EngineKind) -> AppResult<Arc<dyn UpscaleEngine>> {
        if let Some(e) = &self.override_engine {
            return Ok(e.clone());
        }
        self.hub
            .pick(kind)
            .map_err(|m| AppError::new(crate::error::ErrorCode::BinaryIntegrity, m))
    }

    pub async fn create_job(&self, req: CreateJobRequest) -> AppResult<CreateJobResult> {
        // 显式点名（非 auto、非空串——空串会被 parse_engine_kind 映射为默认引擎）
        // 的引擎缺失时不允许静默降级 mock
        let explicit_engine = req
            .engine
            .as_deref()
            .is_some_and(|e| !e.trim().is_empty() && !e.eq_ignore_ascii_case("auto"));
        let (source, mut options, output) = req.into_parts()?;
        // Real-CUGAN 参数归一化：实际生效值写进 manifest（引擎内部同规则仅兜底）
        let normalized = options.normalize_realcugan();
        self.ensure_engine_ready(options.engine, explicit_engine)?;
        let engine = self.pick_engine(options.engine)?;
        let est = self
            .estimate(
                &source.to_string_lossy(),
                crate::estimate::EstimateParams {
                    scale: options.scale.as_u8(),
                    engine: options.engine,
                    image_format: output.image_format,
                    output_max_side: Some(output.output_max_side),
                    jpeg_quality: output.jpeg_quality,
                },
                Some(&output.dir),
            )
            .await?;
        if !est.ok {
            return Err(AppError::disk(
                est.message.unwrap_or_else(|| "磁盘空间不足".into()),
            ));
        }
        if !output.dir.exists() {
            std::fs::create_dir_all(&output.dir)?;
        }

        let want = source_key(&source);
        if let Some(live_id) = self.live_active_id_for_source(&want).await {
            return Err(AppError::invalid(format!(
                "该书已在队列中处理（任务 {live_id}）"
            )));
        }

        // 与 clear_finished_jobs 互斥：避免 resume 扫到的目录在 insert 前被 GC 删掉。
        let _gc = self.gc.lock().await;
        // 磁盘 resume 放在 jobs 写锁外，扫目录进 blocking，避免卡住 cancel/list。
        let jobs_dir = self.cfg.jobs_dir();
        let source_for_resume = source.clone();
        let resume =
            tokio::task::spawn_blocking(move || find_resume_in_dir(&jobs_dir, &source_for_resume))
                .await
                .map_err(|e| AppError::internal(format!("resume join: {e}")))?;
        let (job_id, manifest, resumed, done, total, next) = if let Some(hint) = resume {
            let dir = self.cfg.jobs_dir().join(&hint.job_id);
            let mut m = JobManifest::load(&dir)?;
            remap_done_from_disk(&mut m);
            m.options = options;
            m.output = output;
            m.state = JobState::Pending;
            m.error = None;
            m.last_message = Some(hint.message.clone());
            m.refresh_stats();
            let done = m.stats.pages_done;
            let total = m.stats.pages_total;
            let next = hint.next_page;
            info!(job = %hint.job_id, done, total, "resuming job");
            (hint.job_id, m, true, done, total, next)
        } else {
            let job_id = uuid::Uuid::new_v4().to_string();
            let workdir = self.cfg.jobs_dir().join(&job_id);
            let mut manifest = JobManifest::new(source.clone(), options, output, workdir);
            manifest.job_id = job_id.clone();
            manifest.workdir = self.cfg.jobs_dir().join(&job_id);
            if normalized {
                manifest.last_message = Some(format!(
                    "参数已按模型包归一化：{}× / n{}",
                    manifest.options.scale.as_u8(),
                    manifest.options.noise
                ));
            }
            (job_id, manifest, false, 0, 0, 1)
        };

        let cancel = CancellationToken::new();
        let manifest_arc = Arc::new(RwLock::new(manifest));
        let handle_slot = Arc::new(StdMutex::new(WorkerSlot::Pending));
        let handle_ready = Arc::new(tokio::sync::Notify::new());
        let active = Arc::new(AtomicBool::new(true));
        let abandoned = Arc::new(AtomicBool::new(false));
        {
            let mut m = manifest_arc.try_write().expect("fresh manifest lock");
            m.abandoned = abandoned.clone();
            // 真实引擎缺失回退 mock 时，任务消息里显式警告（不覆盖归一化提示）
            if engine.status().id == "mock" && !self.cfg.use_mock_engine {
                let note = "⚠️ 真实引擎不可用，使用模拟引擎（最近邻放大，非真实超分）";
                m.last_message = Some(match m.last_message.take() {
                    Some(existing) => format!("{existing}；{note}"),
                    None => note.into(),
                });
            }
        }

        let cfg = self.cfg.clone();
        let gpu = self.gpu.clone();
        let on_progress = self.on_progress.read().await.clone();
        let library_job = Arc::clone(&self.library);
        let permits = self.job_permits.clone();

        // 写锁内只做「再检查 + 预约插入 + 挂上 handle」；不读磁盘、不嵌套 manifest。
        {
            let mut jobs = self.jobs.write().await;
            for (id, live) in jobs.iter() {
                if live.active.load(Ordering::Acquire) && source_key(&live.source) == want {
                    return Err(AppError::invalid(format!(
                        "该书已在队列中处理（任务 {id}）"
                    )));
                }
            }
            jobs.insert(
                job_id.clone(),
                LiveJob {
                    manifest: manifest_arc.clone(),
                    cancel: cancel.clone(),
                    source: source.clone(),
                    active: active.clone(),
                    abandoned: abandoned.clone(),
                    handle: handle_slot.clone(),
                    handle_ready: handle_ready.clone(),
                },
            );

            let job_id_spawn = job_id.clone();
            let manifest_run = manifest_arc.clone();
            let cancel_run = cancel.clone();
            let active_run = active.clone();
            let active_identity = active.clone();
            let jobs_map = self.jobs.clone();
            let handle = tokio::spawn(async move {
                let res = {
                    let _clear = ClearActive(active_run);
                    // 获取整本作业排队许可：前序任务未结束时保持 Pending，避免多本书同时解压撑爆磁盘 IO
                    let permit = match permits.clone().try_acquire_owned() {
                        Ok(p) => Some(p),
                        Err(_) => {
                            {
                                let mut m = manifest_run.write().await;
                                m.state = JobState::Pending;
                                if m.last_message.is_none() {
                                    m.last_message = Some("排队等待前序任务完成…".into());
                                }
                                let _ = m.save();
                            }
                            tokio::select! {
                                p = permits.acquire_owned() => p.ok(),
                                _ = cancel_run.cancelled() => None,
                            }
                        }
                    };
                    if permit.is_none() || cancel_run.is_cancelled() {
                        let mut m = manifest_run.write().await;
                        m.state = JobState::Cancelled;
                        m.error = Some(AppError::cancelled());
                        m.stats.eta_sec = None;
                        m.stats.finished_at = Some(chrono::Utc::now());
                        let _ = m.save();
                        if let Some(cb) = &on_progress {
                            cb(crate::job::ProgressEvent::from_manifest(
                                &m,
                                "cancelled",
                                None,
                            ));
                        }
                        Err(AppError::cancelled())
                    } else {
                        let _permit = permit;
                        pipeline::run_job(
                            manifest_run.clone(),
                            engine,
                            cfg,
                            gpu,
                            cancel_run,
                            on_progress,
                        )
                        .await
                    }
                };
                if let Err(e) = res {
                    warn!(job = %job_id_spawn, error = %e, "job ended with error");
                } else {
                    info!(job = %job_id_spawn, "job finished ok");
                }
                let drop_from_map = {
                    let m = manifest_run.read().await;
                    remember_library_job(&library_job, &m);
                    !is_active_state(m.state) && m.save().is_ok()
                };
                if drop_from_map {
                    let mut map = jobs_map.write().await;
                    let same_slot = map
                        .get(&job_id_spawn)
                        .is_some_and(|live| Arc::ptr_eq(&live.active, &active_identity));
                    if same_slot {
                        map.remove(&job_id_spawn);
                    }
                }
            });
            *handle_slot.lock().unwrap_or_else(|e| e.into_inner()) = WorkerSlot::Running(handle);
            handle_ready.notify_waiters();
        }

        if let Err(e) = manifest_arc.read().await.save() {
            let _ = self.remove_job(&job_id).await;
            return Err(e);
        }

        {
            let p = manifest_arc.read().await.source.path.clone();
            if let Ok(mut lib) = self.library.lock() {
                let _ = lib.upsert_path(&p, &self.cfg);
                let _ = lib.attach_job(&p, &job_id, "running", None);
            }
        }

        let (actual_scale, actual_noise, actual_cugan_model) = {
            let m = manifest_arc.read().await;
            (
                m.options.scale.as_u8(),
                m.options.noise,
                m.options.cugan_model.clone(),
            )
        };
        Ok(CreateJobResult {
            job_id,
            resumed,
            pages_done: done,
            pages_total: total,
            next_page: next,
            actual_scale,
            actual_noise,
            actual_cugan_model,
        })
    }

    /// 复用失败或已取消任务的 manifest 参数重新入队（天然衔接断点续跑）。
    pub async fn retry_job(&self, job_id: &str) -> AppResult<CreateJobResult> {
        validate_job_id(job_id)?;
        if let Some(live) = self.jobs.read().await.get(job_id) {
            if live.active.load(Ordering::Acquire) {
                return Err(AppError::invalid("该任务仍在运行中"));
            }
        }
        let dir = self.cfg.jobs_dir().join(job_id);
        let m = JobManifest::load(&dir)?;
        if is_active_state(m.state) {
            return Err(AppError::invalid("该任务仍在运行中"));
        }
        if matches!(m.state, JobState::Completed) {
            return Err(AppError::invalid("该任务已完成，无需重试"));
        }
        let engine_str = match m.options.engine {
            EngineKind::Waifu2xCoreMl => "waifu2x-coreml",
            EngineKind::RealEsrganCoreMl => "realesrgan-coreml",
            EngineKind::RealCuganCoreMl => "realcugan-coreml",
            EngineKind::AnimeVideoCoreMl => "animevideo-coreml",
            EngineKind::SpanCoreMl => "span-coreml",
            EngineKind::ApisrCoreMl => "apisr-coreml",
            EngineKind::MangaJanaiCoreMl => "mangajanai-coreml",
            EngineKind::Waifu2x => "waifu2x-vulkan",
            EngineKind::RealCugan => "realcugan-vulkan",
        };
        let preset_str = match m.options.preset {
            comic_engines::QualityPreset::Fast => "fast",
            comic_engines::QualityPreset::Balanced => "balanced",
            comic_engines::QualityPreset::Quality => "quality",
        };
        let container_str = match m.output.container {
            crate::job::OutputContainer::Cbz => "cbz",
            crate::job::OutputContainer::Zip => "zip",
            crate::job::OutputContainer::Folder => "folder",
        };
        let fmt_str = match m.output.image_format {
            crate::job::ImageFormat::Jpeg => "jpeg",
            crate::job::ImageFormat::Png => "png",
            crate::job::ImageFormat::Webp => "webp",
            crate::job::ImageFormat::Same => "same",
        };
        if let Ok(mut cache) = self.disk_status_cache.lock() {
            cache.remove(job_id);
        }
        self.create_job(CreateJobRequest {
            source: m.source.path.display().to_string(),
            engine: Some(engine_str.into()),
            preset: preset_str.into(),
            output: crate::job::OutputOptionsDto {
                dir: m.output.dir.display().to_string(),
                container: container_str.into(),
                image_format: fmt_str.into(),
                jpeg_quality: Some(m.output.jpeg_quality),
                webp_quality: Some(m.output.webp_quality),
                naming: Some(m.output.naming),
                output_max_side: Some(m.output.output_max_side),
            },
            enhance: crate::job::EnhanceDto {
                scale: Some(m.options.scale.as_u8()),
                noise_level: Some(m.options.noise),
                tile_size: m.options.tile_size,
                tta: Some(m.options.tta),
                gpu_id: m.options.gpu_id,
                cugan_model: Some(m.options.cugan_model),
            },
        })
        .await
    }

    pub async fn probe_resume(&self, path: &str) -> AppResult<Option<ResumeHint>> {
        let source = PathBuf::from(path);
        if let Some(id) = self.live_job_for_source(&source).await {
            let jobs = self.jobs.read().await;
            if let Some(live) = jobs.get(&id) {
                let m = live.manifest.read().await;
                return Ok(Some(ResumeHint::from_counts(
                    id,
                    m.source.path.display().to_string(),
                    m.stats.pages_done,
                    m.stats.pages_total,
                )));
            }
        }
        let jobs_dir = self.cfg.jobs_dir();
        tokio::task::spawn_blocking(move || find_resume_in_dir(&jobs_dir, &source))
            .await
            .map_err(|e| AppError::internal(format!("probe_resume join: {e}")))
    }

    pub async fn cancel_job(&self, job_id: &str) -> AppResult<()> {
        validate_job_id(job_id)?;
        // 1) Live in-memory job: **cancel token FIRST** (never wait on write lock before this,
        //    or extract/enhance holding the lock will make cancel appear stuck).
        {
            let jobs = self.jobs.read().await;
            if let Some(live) = jobs.get(job_id) {
                live.cancel.cancel();
                info!(job = %job_id, "cancel token fired");
                // Best-effort state flip; use try_write so we never block cancel path.
                if let Ok(mut m) = live.manifest.try_write() {
                    if !matches!(
                        m.state,
                        JobState::Completed | JobState::Failed | JobState::Cancelled
                    ) {
                        m.state = JobState::Cancelling;
                        let _ = m.save();
                    }
                } else {
                    // Worker holds the lock; token is enough — state will flip when worker exits.
                    warn!(job = %job_id, "manifest busy; cancel token already set");
                }
                return Ok(());
            }
        }

        // 2) Disk-only / orphan job (app restarted, hot-reload, or worker already exited).
        //    Mark cancelled on disk so UI does not keep showing a zombie "running" task.
        let dir = self.cfg.jobs_dir().join(job_id);
        if !dir.is_dir() {
            return Err(AppError::not_found(format!(
                "任务不存在: {job_id}（内存与磁盘均无记录）"
            )));
        }
        let mut m = JobManifest::load(&dir)?;
        if matches!(
            m.state,
            JobState::Completed | JobState::Failed | JobState::Cancelled
        ) {
            return Ok(());
        }
        m.state = JobState::Cancelled;
        m.error = Some(AppError::cancelled().with_detail(
            "任务进程已不在内存中（应用可能已重启）。已标记为取消，无法再中止已退出的引擎。",
        ));
        m.stats.finished_at = Some(chrono::Utc::now());
        m.save()?;
        info!(job = %job_id, "orphan job marked cancelled on disk");
        Ok(())
    }

    pub async fn get_job(&self, job_id: &str) -> AppResult<JobStatus> {
        validate_job_id(job_id)?;
        let live = {
            let jobs = self.jobs.read().await;
            jobs.get(job_id).map(|l| l.manifest.clone())
        };
        if let Some(manifest) = live {
            let status_opt = {
                let m = manifest.read().await;
                if crate::job::needs_heal_if_output_ready(&m) {
                    None
                } else {
                    Some(m.to_status())
                }
            };
            if let Some(status) = status_opt {
                return Ok(status);
            }
            let mut m = manifest.write().await;
            if crate::job::heal_if_output_ready(&mut m) {
                let _ = m.save();
            }
            return Ok(m.to_status());
        }
        let dir = self.cfg.jobs_dir().join(job_id);
        let cache = self.disk_status_cache.clone();
        tokio::task::spawn_blocking(move || load_disk_job_status(&dir, &cache))
            .await
            .map_err(|e| AppError::internal(format!("get_job join: {e}")))?
    }

    pub async fn list_jobs(&self) -> AppResult<Vec<JobStatus>> {
        let (lives, live_ids) = {
            let map = self.jobs.read().await;
            let lives: Vec<Arc<RwLock<JobManifest>>> =
                map.values().map(|l| l.manifest.clone()).collect();
            let ids: HashSet<String> = map.keys().cloned().collect();
            (lives, ids)
        };
        let mut out = Vec::new();
        for manifest in lives {
            let status_opt = {
                let m = manifest.read().await;
                if crate::job::needs_heal_if_output_ready(&m) {
                    None
                } else {
                    Some(m.to_status())
                }
            };
            if let Some(status) = status_opt {
                out.push(status);
            } else {
                let mut m = manifest.write().await;
                if crate::job::heal_if_output_ready(&mut m) {
                    let _ = m.save();
                }
                out.push(m.to_status());
            }
        }
        let jobs_dir = self.cfg.jobs_dir();
        let cache = self.disk_status_cache.clone();
        let disk = tokio::task::spawn_blocking(move || {
            load_orphan_job_statuses(&jobs_dir, &live_ids, &cache)
        })
        .await
        .map_err(|e| AppError::internal(format!("list_jobs join: {e}")))?;
        out.extend(disk);
        out.sort_by(|a, b| b.job_id.cmp(&a.job_id));
        Ok(out)
    }

    /// Remove one job directory (and drop from memory if present).
    /// Active live jobs are cancelled first and awaited before the directory is
    /// removed — otherwise the worker's final manifest save recreates the folder
    /// and the job "resurrects" in list_jobs.
    pub async fn remove_job(&self, job_id: &str) -> AppResult<()> {
        validate_job_id(job_id)?;
        let live = self.jobs.write().await.remove(job_id);
        if let Some(live) = live {
            live.cancel.cancel();
            live.active.store(false, Ordering::Release);
            match wait_for_worker_handle(&live, Duration::from_secs(15)).await {
                Some(handle) => {
                    if tokio::time::timeout(Duration::from_secs(15), handle)
                        .await
                        .is_err()
                    {
                        // 超时：worker 可能卡在 sidecar 上。置放弃标志，其后续
                        // manifest.save() 全部跳过，防止目录复活。
                        warn!(job = %job_id, "remove_job: worker 未在 15s 内退出，已置放弃标志");
                        live.abandoned.store(true, Ordering::Release);
                    }
                }
                None => {
                    warn!(job = %job_id, "remove_job: worker handle 未就绪");
                    live.abandoned.store(true, Ordering::Release);
                }
            }
        }
        let dir = self.cfg.jobs_dir().join(job_id);
        if dir.is_dir() {
            // 数 GB 目录删除放 blocking 线程，避免卡 tokio worker
            let dir2 = dir.clone();
            tokio::task::spawn_blocking(move || std::fs::remove_dir_all(&dir2))
                .await
                .map_err(|e| AppError::internal(format!("删除任务目录 join: {e}")))?
                .map_err(|e| {
                    AppError::internal(format!("删除任务目录失败: {}: {e}", dir.display()))
                })?;
            info!(job = %job_id, "job directory removed");
        }
        if let Ok(mut cache) = self.disk_status_cache.lock() {
            cache.remove(job_id);
        }
        Ok(())
    }

    /// Delete finished jobs: completed / failed / cancelled (and disk orphans).
    /// Does **not** touch live active workers.
    /// Returns number of job folders removed.
    pub async fn clear_finished_jobs(&self) -> AppResult<u32> {
        let _gc = self.gc.lock().await;

        {
            let mut map = self.jobs.write().await;
            let mut drop_ids = Vec::new();
            for (id, live) in map.iter() {
                if live.active.load(Ordering::Acquire) {
                    continue;
                }
                let state = live.manifest.read().await.state;
                if !is_active_state(state) {
                    drop_ids.push(id.clone());
                }
            }
            for id in drop_ids {
                let still_live = match map.get(&id) {
                    Some(live) if live.active.load(Ordering::Acquire) => true,
                    Some(live) => is_active_state(live.manifest.read().await.state),
                    None => false,
                };
                if !still_live {
                    map.remove(&id);
                }
            }
        }

        let protect: HashSet<String> = {
            let map = self.jobs.read().await;
            let mut set = HashSet::new();
            for (id, live) in map.iter() {
                if live.active.load(Ordering::Acquire) {
                    set.insert(id.clone());
                    continue;
                }
                let state = live.manifest.read().await.state;
                if is_active_state(state) {
                    set.insert(id.clone());
                }
            }
            set
        };

        let jobs_dir = self.cfg.jobs_dir();
        let canon_jobs = std::fs::canonicalize(&jobs_dir).unwrap_or_else(|_| jobs_dir.clone());
        let mut dirs: Vec<(String, PathBuf)> = Vec::new();
        if let Ok(rd) = std::fs::read_dir(&jobs_dir) {
            for e in rd.flatten() {
                let id = e.file_name().to_string_lossy().to_string();
                let path = e.path();
                if protect.contains(&id)
                    || crate::security::is_symlink_path(&path)
                    || !path.is_dir()
                {
                    continue;
                }
                if validate_job_id(&id).is_err() {
                    warn!(dir = %id, "skipping non-UUID dir inside jobs_dir during clear_finished_jobs");
                    continue;
                }
                let manifest_path = path.join("manifest.json");
                if !manifest_path.is_file() || crate::security::is_symlink_path(&manifest_path) {
                    warn!(job = %id, "skipping dir without valid manifest.json during clear_finished_jobs");
                    continue;
                }
                let Ok(m) = JobManifest::load(&path) else {
                    warn!(job = %id, "skipping dir with invalid/unowned manifest.json during clear_finished_jobs");
                    continue;
                };
                if m.schema_version != crate::job::MANIFEST_SCHEMA_VERSION || m.job_id != id {
                    warn!(job = %id, manifest_job_id = %m.job_id, schema = m.schema_version, "skipping dir with mismatched manifest identity");
                    continue;
                }
                if is_active_state(m.state) {
                    warn!(job = %id, state = ?m.state, "skipping non-terminal manifest dir during clear_finished_jobs");
                    continue;
                }
                let Ok(canon_dir) = std::fs::canonicalize(&path) else {
                    continue;
                };
                let Ok(canon_workdir) = std::fs::canonicalize(&m.workdir) else {
                    warn!(job = %id, workdir = %m.workdir.display(), "skipping manifest with missing workdir");
                    continue;
                };
                if !canon_dir.starts_with(&canon_jobs) || canon_workdir != canon_dir {
                    warn!(job = %id, workdir = %m.workdir.display(), "skipping manifest with mismatched or out-of-root workdir");
                    continue;
                }
                dirs.push((id, path));
            }
        }
        let cache = self.disk_status_cache.clone();
        let removed = tokio::task::spawn_blocking(move || {
            let mut n = 0u32;
            for (id, path) in dirs {
                match std::fs::remove_dir_all(&path) {
                    Ok(()) => {
                        n += 1;
                        if let Ok(mut c) = cache.lock() {
                            c.remove(&id);
                        }
                        info!(job = %id, "cleared finished/orphan job");
                    }
                    Err(err) => {
                        warn!(job = %id, error = %err, "failed to remove job dir");
                    }
                }
            }
            n
        })
        .await
        .map_err(|e| AppError::internal(format!("清理任务目录 join: {e}")))?;
        Ok(removed)
    }

    pub async fn validate_source_path(
        &self,
        path: &str,
    ) -> AppResult<crate::archive::ValidateResult> {
        let pathb = PathBuf::from(path);
        let _gate = self.validate_gate.lock().await;
        if let Some(hit) = self.cached_validation(&pathb) {
            return Ok(hit);
        }
        let cfg = self.cfg.clone();
        let path_for_task = pathb.clone();
        let result = tokio::task::spawn_blocking(move || {
            crate::archive::validate_source(&path_for_task, &cfg)
        })
        .await
        .map_err(|e| AppError::internal(format!("校验源 join: {e}")))??;
        self.store_validation(&pathb, &result);
        Ok(result)
    }

    fn cached_validation(&self, path: &Path) -> Option<crate::archive::ValidateResult> {
        let (mtime_nanos, len) = source_stamp(path)?;
        let guard = self
            .source_validation
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let cached = guard.as_ref()?;
        if cached.path == path && cached.mtime_nanos == mtime_nanos && cached.len == len {
            Some(cached.result.clone())
        } else {
            None
        }
    }

    fn store_validation(&self, path: &Path, result: &crate::archive::ValidateResult) {
        let Some((mtime_nanos, len)) = source_stamp(path) else {
            return;
        };
        let mut guard = self
            .source_validation
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        *guard = Some(CachedValidation {
            path: path.to_path_buf(),
            mtime_nanos,
            len,
            result: result.clone(),
        });
    }

    pub async fn estimate(
        &self,
        path: &str,
        params: crate::estimate::EstimateParams,
        output_dir: Option<&Path>,
    ) -> AppResult<crate::estimate::DiskEstimate> {
        let validated = self.validate_source_path(path).await?;
        let cfg = self.cfg.clone();
        let source = PathBuf::from(path);
        let output = output_dir.map(Path::to_path_buf);
        tokio::task::spawn_blocking(move || {
            crate::estimate::estimate_validated(
                &source,
                params,
                &cfg,
                output.as_deref(),
                &validated,
            )
        })
        .await
        .map_err(|e| AppError::internal(format!("磁盘估算 join: {e}")))
    }

    pub async fn preview_page(
        &self,
        source: &str,
        page_index: u32,
        options: Option<crate::preview::EnhanceOptionsDto>,
    ) -> AppResult<crate::preview::PreviewResult> {
        let kind = crate::job::parse_engine_kind(
            options
                .as_ref()
                .and_then(|o| o.engine.as_deref())
                .unwrap_or("realcugan-coreml"),
        )?;
        let engine = self.pick_engine(kind)?;
        crate::preview::preview_page(
            PathBuf::from(source).as_path(),
            page_index,
            options,
            engine,
            self.gpu.clone(),
            &self.cfg,
        )
        .await
    }

    pub async fn doctor(&self) -> AppResult<crate::diagnostics::DoctorReport> {
        crate::diagnostics::collect_doctor(&self.cfg, self.engine()).await
    }

    pub async fn export_diagnostics(&self, out_dir: Option<PathBuf>) -> AppResult<PathBuf> {
        crate::diagnostics::export_diagnostics_zip(&self.cfg, self.engine(), out_dir.as_deref())
            .await
    }
}

impl Scheduler {
    pub fn gpu_lock(&self) -> GpuLock {
        self.gpu.clone()
    }

    pub fn ensure_engine_ready(&self, kind: EngineKind, explicit: bool) -> AppResult<()> {
        if self.cfg.use_mock_engine && self.override_engine.is_none() {
            return Ok(());
        }
        let e = self.pick_engine(kind)?;
        // 静默回退到 mock（最近邻放大）会让用户拿到「假超分」。显式点名的引擎
        // 直接拒绝；仅 auto/未指定可在开发与 CLI 环境回退（desktop release 已
        // 关 allow_mock_fallback）。
        if e.status().id == "mock" && !self.cfg.use_mock_engine {
            if explicit {
                return Err(AppError::new(
                    crate::error::ErrorCode::BinaryIntegrity,
                    format!(
                        "请求的引擎不可用，已阻止降级为模拟引擎（最近邻放大）: {kind:?}。\
                         请安装对应引擎后重试"
                    ),
                ));
            }
            warn!("请求的引擎 {kind:?} 不可用，回退到模拟引擎（最近邻放大，非真实超分）");
        }
        match e.is_available() {
            comic_engines::EngineAvailability::Ready => Ok(()),
            comic_engines::EngineAvailability::MissingBinary => Err(AppError::new(
                crate::error::ErrorCode::BinaryIntegrity,
                match kind {
                    EngineKind::RealCugan => "未找到 Real-CUGAN，请运行 scripts/fetch-realcugan.sh",
                    EngineKind::Waifu2xCoreMl => {
                        "未找到 Waifu2x Core ML 模型，请运行 scripts/fetch-waifu2x-coreml.sh"
                    }
                    EngineKind::RealEsrganCoreMl => {
                        "未找到 Real-ESRGAN Core ML 模型，请运行 scripts/fetch-realesrgan-coreml.sh"
                    }
                    EngineKind::RealCuganCoreMl => {
                        "未找到 Real-CUGAN Core ML 模型，请运行 scripts/fetch-realcugan-coreml.sh"
                    }
                    EngineKind::AnimeVideoCoreMl => {
                        "未找到 AnimeVideo Core ML 模型，请运行 scripts/fetch-animevideo-coreml.sh"
                    }
                    EngineKind::SpanCoreMl => {
                        "未找到 SPAN Core ML 模型，请运行 scripts/fetch-nextgen-coreml.sh span"
                    }
                    EngineKind::ApisrCoreMl => {
                        "未找到 APISR Core ML 模型，请运行 scripts/fetch-nextgen-coreml.sh apisr"
                    }
                    EngineKind::MangaJanaiCoreMl => {
                        "未找到 MangaJaNai Core ML 模型，请运行 scripts/fetch-nextgen-coreml.sh mangajanai"
                    }
                    EngineKind::Waifu2x => {
                        "未找到 Waifu2x 引擎，请重新安装应用或运行 scripts/fetch-waifu2x.sh"
                    }
                },
            )),
            comic_engines::EngineAvailability::ChecksumMismatch => Err(AppError::new(
                crate::error::ErrorCode::BinaryIntegrity,
                "引擎损坏或校验失败，请重新下载对应 sidecar",
            )),
            comic_engines::EngineAvailability::Unavailable(s) => Err(AppError::new(
                crate::error::ErrorCode::BinaryIntegrity,
                format!("引擎不可用: {s}"),
            )),
        }
    }

    async fn live_job_for_source(&self, source: &std::path::Path) -> Option<String> {
        let want = source_key(source);
        self.live_active_id_for_source(&want).await
    }

    pub(super) async fn live_id_for_source(&self, want: &str) -> Option<String> {
        let map = self.jobs.read().await;
        for (id, live) in map.iter() {
            if source_key(&live.source) == want {
                return Some(id.clone());
            }
        }
        None
    }

    pub(super) async fn live_active_id_for_source(&self, want: &str) -> Option<String> {
        let map = self.jobs.read().await;
        for (id, live) in map.iter() {
            if live.active.load(Ordering::Acquire) && source_key(&live.source) == want {
                return Some(id.clone());
            }
        }
        None
    }
}

pub(super) fn source_key(p: &std::path::Path) -> String {
    std::fs::canonicalize(p)
        .unwrap_or_else(|_| p.to_path_buf())
        .to_string_lossy()
        .to_string()
}

fn find_resume_in_dir(jobs_dir: &Path, source: &Path) -> Option<ResumeHint> {
    let want = source_key(source);
    let mut best: Option<ResumeHint> = None;
    let rd = std::fs::read_dir(jobs_dir).ok()?;
    for e in rd.flatten() {
        let Ok(mut m) = JobManifest::load(&e.path()) else {
            continue;
        };
        if source_key(&m.source.path) != want {
            continue;
        }
        if matches!(m.state, JobState::Completed) {
            continue;
        }
        remap_done_from_disk(&mut m);
        let done = m.stats.pages_done;
        let total = m.stats.pages_total.max(m.pages.len() as u32);
        // 尚未解压也无失败记录的空壳跳过；但 Failed/Cancelled 任务即使在校验或打包阶段中断也允许复用旧目录重试
        let terminal_incomplete = matches!(m.state, JobState::Failed | JobState::Cancelled);
        if !terminal_incomplete
            && total == 0
            && done == 0
            && m.pages.is_empty()
            && !m.in_dir().is_dir()
        {
            continue;
        }
        if !terminal_incomplete && done >= total && total > 0 {
            continue;
        }
        best = Some(ResumeHint::from_counts(
            m.job_id.clone(),
            m.source.path.display().to_string(),
            done,
            total,
        ));
    }
    best
}

fn manifest_stat(dir: &Path) -> Option<(u128, u64)> {
    let meta = JobManifest::manifest_path(dir).metadata().ok()?;
    let mtime = meta
        .modified()
        .ok()?
        .duration_since(std::time::UNIX_EPOCH)
        .ok()?
        .as_nanos();
    Some((mtime, meta.len()))
}

fn remember_disk_status(
    cache: &StdMutex<HashMap<String, CachedDiskStatus>>,
    id: &str,
    mtime_nanos: u128,
    len: u64,
    status: &JobStatus,
) {
    if is_active_state(status.state) {
        return;
    }
    if let Ok(mut g) = cache.lock() {
        g.insert(
            id.to_string(),
            CachedDiskStatus {
                mtime_nanos,
                len,
                status: status.clone(),
            },
        );
    }
}

fn load_disk_job_status(
    dir: &Path,
    cache: &StdMutex<HashMap<String, CachedDiskStatus>>,
) -> AppResult<JobStatus> {
    // ⚠️ 缓存键必须与 `remember_disk_status` 的写入键**同一个**取值来源。
    // 这里读的是目录名，写入侧原先用的是 manifest 里的 `status.job_id` ——
    // 两者一旦不一致（目录被改名、manifest 由别处复制而来），缓存就永远不命中；
    // 更糟的是两个目录若声明了同一个 job_id，第二个目录会读到第一个的状态。
    let id = dir
        .file_name()
        .map(|s| s.to_string_lossy().into_owned())
        .unwrap_or_default();
    if id.is_empty() {
        // 拿不到稳定键就不走缓存，避免所有异常目录挤在同一个 "" 键上互相污染。
        let mut m = JobManifest::load(dir)?;
        if crate::job::heal_if_output_ready(&mut m) || heal_orphan_active_job(&mut m) {
            let _ = m.save();
        }
        return Ok(m.to_status());
    }
    if let Some((mtime, len)) = manifest_stat(dir) {
        if let Ok(g) = cache.lock() {
            if let Some(hit) = g.get(&id) {
                if hit.mtime_nanos == mtime && hit.len == len {
                    return Ok(hit.status.clone());
                }
            }
        }
    }
    let mut m = JobManifest::load(dir)?;
    if crate::job::heal_if_output_ready(&mut m) || heal_orphan_active_job(&mut m) {
        let _ = m.save();
    }
    let status = m.to_status();
    if let Some((mtime, len)) = manifest_stat(dir) {
        remember_disk_status(cache, &id, mtime, len, &status);
    }
    Ok(status)
}

fn load_orphan_job_statuses(
    jobs_dir: &Path,
    live_ids: &HashSet<String>,
    cache: &StdMutex<HashMap<String, CachedDiskStatus>>,
) -> Vec<JobStatus> {
    let mut out = Vec::new();
    let Ok(rd) = std::fs::read_dir(jobs_dir) else {
        return out;
    };
    for e in rd.flatten() {
        let id = e.file_name().to_string_lossy().to_string();
        let path = e.path();
        if live_ids.contains(&id) || !path.is_dir() {
            continue;
        }
        if let Ok(status) = load_disk_job_status(&path, cache) {
            out.push(status);
        }
    }
    out
}

fn remap_done_from_disk(m: &mut JobManifest) {
    if m.pages.is_empty() {
        crate::pipeline::recover_pages_from_indir(m);
    }
    for page in &mut m.pages {
        if page.out_path.as_ref().map(|p| p.is_file()).unwrap_or(false) {
            page.status = crate::job::PageStatus::Done;
        }
    }
    m.refresh_stats();
}

/// job_id 一律由 `Uuid::new_v4().to_string()` 生成；入口先校验格式，
/// 拒绝 `../x`、绝对路径等会经 `jobs_dir().join()` 穿越到任意目录的输入。
pub(super) fn validate_job_id(job_id: &str) -> AppResult<()> {
    if uuid::Uuid::parse_str(job_id).is_ok() {
        Ok(())
    } else {
        Err(AppError::path_traversal(format!(
            "非法任务 ID（应为 UUID）: {job_id}"
        )))
    }
}

async fn persist_shutdown_timeout_cancelled(live: &LiveJob) {
    let lock_res = tokio::time::timeout(Duration::from_millis(50), live.manifest.write()).await;
    if let Ok(mut m) = lock_res {
        if !matches!(
            m.state,
            JobState::Completed | JobState::Failed | JobState::Cancelled
        ) {
            m.state = JobState::Cancelled;
            m.error = Some(
                AppError::cancelled()
                    .with_detail("应用退出时任务收尾超时，已标记为取消并保留已完成页供续跑"),
            );
            m.stats.eta_sec = None;
            m.stats.finished_at = Some(chrono::Utc::now());
            let _ = m.save();
        }
    }
}

async fn wait_for_worker_handle(
    live: &LiveJob,
    timeout: Duration,
) -> Option<tokio::task::JoinHandle<()>> {
    let deadline = tokio::time::Instant::now() + timeout;
    loop {
        {
            let mut slot = live.handle.lock().unwrap_or_else(|e| e.into_inner());
            if let WorkerSlot::Running(h) = std::mem::replace(&mut *slot, WorkerSlot::Pending) {
                return Some(h);
            }
        }
        if tokio::time::Instant::now() >= deadline {
            return None;
        }
        tokio::select! {
            _ = live.handle_ready.notified() => {}
            _ = tokio::time::sleep(Duration::from_millis(20)) => {}
        }
    }
}

/// 递归统计一个目录的总字节数（不存在的目录返回 0）。
/// 用于清理前后对比得出"实际回收了多少" —— 比让每个清理路径自己记账可靠。
pub(super) fn dir_total_bytes(root: &Path) -> u64 {
    let mut total = 0u64;
    let mut stack = vec![root.to_path_buf()];
    while let Some(dir) = stack.pop() {
        let Ok(rd) = std::fs::read_dir(&dir) else {
            continue;
        };
        for e in rd.flatten() {
            let p = e.path();
            match p.metadata() {
                Ok(m) if m.is_dir() => stack.push(p),
                Ok(m) if m.is_file() => total = total.saturating_add(m.len()),
                _ => {}
            }
        }
    }
    total
}

fn remember_library_job(library: &StdMutex<crate::library::LibraryStore>, m: &JobManifest) {
    let output = m
        .output_path
        .as_ref()
        .filter(|p| p.exists())
        .map(|p| p.display().to_string());
    if let Ok(mut lib) = library.lock() {
        let _ = lib.attach_job(
            &m.source.path,
            &m.job_id,
            m.state.as_str(),
            output.as_deref(),
        );
    }
}

pub(super) fn is_active_state(state: JobState) -> bool {
    matches!(
        state,
        JobState::Pending
            | JobState::Validating
            | JobState::Extracting
            | JobState::Running
            | JobState::Finalizing
            | JobState::Cancelling
    )
}

/// Jobs left "running" on disk after process exit have no worker — mark failed/cancelled.
fn heal_orphan_active_job(m: &mut JobManifest) -> bool {
    if !is_active_state(m.state) {
        return false;
    }
    // Avoid racing create_job: manifest is saved to disk before the LiveJob map insert
    // is visible to concurrent list_jobs. Give a short grace period.
    let age = chrono::Utc::now().signed_duration_since(m.created_at);
    if age.num_seconds() < 5 {
        return false;
    }
    m.state = JobState::Failed;
    m.error = Some(AppError::new(
        crate::error::ErrorCode::Internal,
        "任务在应用退出或热重载后中断（无活动进程）",
    ));
    m.stats.finished_at = Some(chrono::Utc::now());
    true
}
