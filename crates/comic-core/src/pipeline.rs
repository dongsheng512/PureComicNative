//! End-to-end job stages: validate → extract → enhance → export.
//!
//! Locking rule: never hold `manifest` write lock across long blocking work.

use crate::archive::{self, export_job_with_progress_and_cancel, extract_to_workdir};
use crate::config::AppConfig;
use crate::error::{AppError, AppResult};
use crate::estimate::assert_disk_ok;
use crate::job::{JobManifest, JobState, PageRecord, PageStatus, ProgressEvent};
use chrono::Utc;
use comic_engines::{EnhanceBatchRequest, UpscaleEngine};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::sync::{Mutex, RwLock};
use tokio_util::sync::CancellationToken;
use tracing::{error, info, warn};
use uuid::Uuid;

pub type ProgressCallback = Arc<dyn Fn(ProgressEvent) + Send + Sync>;

pub type GpuLock = Arc<Mutex<()>>;

pub fn new_gpu_lock() -> GpuLock {
    Arc::new(Mutex::new(()))
}

const MANIFEST_SAVE_MIN: Duration = Duration::from_millis(500);

/// 进度落盘的节流闸门：至少间隔 `MANIFEST_SAVE_MIN` 才写一次。
///
/// ⚠️ 只把窗口用在**成功**的写入上：失败时不推进 `last_save`，否则一次瞬时失败
/// 会被压住 500ms 才重试。错误必须往外传 —— 早先这里是 `let _ = m.save()`，
/// 把磁盘故障连错误一起节流吞掉，用户会看到进度永远停在某一页而毫无提示。
fn save_throttled(m: &JobManifest, last_save: &mut Instant) -> AppResult<()> {
    if last_save.elapsed() >= MANIFEST_SAVE_MIN {
        m.save()?;
        *last_save = Instant::now();
    }
    Ok(())
}

/// 事件节流闸门：**首个事件立即放行**，其后按 `window` 限流。
///
/// 别用 `Instant::now() - window` 去伪造"上次触发发生在窗口之前"：`Instant` 的
/// `Sub` 在越界时会 panic，机器刚开机就跑进这段代码（monotonic 时钟还没走够
/// 一个窗口）理论上可以命中。这里把"首帧放行"写成显式状态，顺带去掉了魔法回溯时刻。
struct Throttle {
    window: Duration,
    last: Option<Instant>,
}

impl Throttle {
    fn new(window: Duration) -> Self {
        Self { window, last: None }
    }

    /// 到点则放行并推进窗口；首帧恒为 true。
    fn allow(&mut self) -> bool {
        match self.last {
            Some(t) if t.elapsed() < self.window => false,
            _ => {
                self.last = Some(Instant::now());
                true
            }
        }
    }
}

/// Extract progress tick (stats only — cheap to send often).
#[derive(Clone, Debug)]
struct ExtractTick {
    pages_done: u32,
    pages_total: u32,
    current: Option<String>,
}

pub async fn run_job(
    manifest: Arc<RwLock<JobManifest>>,
    engine: Arc<dyn UpscaleEngine>,
    cfg: AppConfig,
    gpu: GpuLock,
    cancel: CancellationToken,
    on_progress: Option<ProgressCallback>,
) -> AppResult<()> {
    let res = run_job_inner(
        manifest.clone(),
        engine,
        cfg,
        gpu,
        cancel,
        on_progress.clone(),
    )
    .await;
    if let Err(ref e) = res {
        if e.code != crate::error::ErrorCode::Cancelled {
            let mut m = manifest.write().await;
            if !matches!(
                m.state,
                JobState::Failed | JobState::Cancelled | JobState::Completed
            ) {
                m.state = JobState::Failed;
                m.error = Some(e.clone());
                m.stats.eta_sec = None;
                m.stats.finished_at = Some(Utc::now());
                m.last_message = Some(e.message.clone());
                let _ = m.save();
                if let Some(cb) = &on_progress {
                    cb(ProgressEvent::from_manifest(&m, "failed", None));
                }
            }
        }
    }
    res
}

async fn run_job_inner(
    manifest: Arc<RwLock<JobManifest>>,
    engine: Arc<dyn UpscaleEngine>,
    cfg: AppConfig,
    gpu: GpuLock,
    cancel: CancellationToken,
    on_progress: Option<ProgressCallback>,
) -> AppResult<()> {
    let emit_cb = on_progress.clone();
    let emit = move |m: &JobManifest, stage: &str, cur: Option<String>| {
        if let Some(cb) = &emit_cb {
            cb(ProgressEvent::from_manifest(m, stage, cur));
        }
    };

    // --- Validate ---
    {
        let mut m = manifest.write().await;
        m.state = JobState::Validating;
        m.stats.started_at = Some(Utc::now());
        m.save()?;
        emit(&m, "validate", None);
    }

    if cancel.is_cancelled() {
        return mark_cancelled(&manifest, &on_progress).await;
    }

    {
        let m = manifest.read().await;
        let params = crate::estimate::EstimateParams {
            scale: m.options.scale as u8,
            engine: m.options.engine,
            image_format: m.output.image_format,
            output_max_side: Some(m.output.output_max_side),
            jpeg_quality: m.output.jpeg_quality,
        };
        let source = m.source.path.clone();
        let output_dir = m.output.dir.clone();
        drop(m);
        // assert_disk_ok 已经 validate_source 一次；不要再开一遍归档。
        let cfg_est = cfg.clone();
        tokio::task::spawn_blocking(move || {
            assert_disk_ok(&source, params, &cfg_est, Some(&output_dir))
        })
        .await
        .map_err(|e| AppError::internal(format!("磁盘检查 join: {e}")))??;
    }

    if cancel.is_cancelled() {
        return mark_cancelled(&manifest, &on_progress).await;
    }

    // --- Extract (skip if this is a resume and pages are already on disk) ---
    let extract_done = {
        let mut m = manifest.write().await;
        if m.pages.is_empty() {
            recover_pages_from_indir(&mut m);
        }
        let ready = !m.pages.is_empty()
            && m.pages
                .iter()
                .all(|p| p.in_path.as_ref().map(|x| x.is_file()).unwrap_or(false));
        if ready {
            for page in &mut m.pages {
                if page.out_path.as_ref().map(|p| p.is_file()).unwrap_or(false) {
                    page.status = PageStatus::Done;
                }
            }
            m.refresh_stats();
            let next = (m.stats.pages_done + 1).min(m.stats.pages_total.max(1));
            m.last_message = Some(format!(
                "从第 {next} 页继续（已完成 {}/{}）",
                m.stats.pages_done, m.stats.pages_total
            ));
            m.state = JobState::Extracting;
            m.save()?;
            emit(&m, "extract", None);
        }
        ready
    };

    if !extract_done {
        {
            let mut m = manifest.write().await;
            m.state = JobState::Extracting;
            m.stats.pages_done = 0;
            m.stats.pages_total = 0;
            m.save()?;
            emit(&m, "extract", None);
        }

        let mut working = {
            let m = manifest.read().await;
            m.clone()
        };

        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<ExtractTick>();
        let cfg_extract = cfg.clone();

        // 解压是 spawn_blocking 同步代码，用 AtomicBool 传播取消（token 不可跨 await 等待）
        let extract_cancel = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let flag = extract_cancel.clone();
        let token_extract = cancel.clone();
        let cancel_watcher = tokio::spawn(async move {
            token_extract.cancelled().await;
            flag.store(true, std::sync::atomic::Ordering::Relaxed);
        });

        let extract_cancel_worker = extract_cancel.clone();
        let extract_handle = tokio::task::spawn_blocking(move || {
            let tx_progress = tx.clone();
            let mut progress_cb = move |done: u32, total: u32, name: Option<&str>| {
                let _ = tx_progress.send(ExtractTick {
                    pages_done: done,
                    pages_total: total,
                    current: name.map(|s| s.to_string()),
                });
            };
            extract_to_workdir(
                &mut working,
                &cfg_extract,
                Some(&mut progress_cb as &mut archive::ExtractProgressCb<'_>),
                Some(&extract_cancel_worker),
            )?;
            working.refresh_stats();
            let total = working.pages.len() as u32;
            let _ = tx.send(ExtractTick {
                pages_done: total,
                pages_total: total,
                current: None,
            });
            Ok::<_, AppError>(working)
        });

        // 进度 tick 只更新内存 stats；落盘节流到 500ms，避免每页全量序列化数 MB JSON。
        // 这两处落盘都是"尽力而为"的：drain 循环里不能因为写失败就 `return Err`
        // （会跳过下面的 `extract_handle.await`，把 blocking 解压任务甩在后台继续往
        // 可能已被删掉的工作目录写盘）。真正的权威落盘是 join 之后那次 `m.save()?`。
        let mut last_save = Instant::now();
        // 事件同样节流到 200ms：每页一 tick 会造成前端 listJobs 洪峰；
        // 完成路径在 extract join 后另有最终 emit，不会丢尾帧
        let mut emit_gate = Throttle::new(Duration::from_millis(200));
        while let Some(tick) = rx.recv().await {
            if cancel.is_cancelled() {
                break;
            }
            let mut m = manifest.write().await;
            m.stats.pages_done = tick.pages_done;
            m.stats.pages_total = tick.pages_total;
            if last_save.elapsed() >= MANIFEST_SAVE_MIN {
                match m.save() {
                    Ok(()) => last_save = Instant::now(),
                    Err(e) => warn!(job = %m.job_id, error = %e, "解压进度落盘失败，稍后重试"),
                }
            }
            if emit_gate.allow() {
                emit(&m, "extract", tick.current);
            }
        }

        // 取消必须先置位 AtomicBool 再 abort watcher：否则 abort 可能抢在
        // store(true) 之前，解压循环看不到取消并继续写盘。
        // 再 join blocking 任务，避免 remove_job 删掉工作目录时解压还在写。
        if cancel.is_cancelled() {
            extract_cancel.store(true, std::sync::atomic::Ordering::SeqCst);
            cancel_watcher.abort();
            let _ = extract_handle.await;
            return mark_cancelled(&manifest, &on_progress).await;
        }
        cancel_watcher.abort();

        let extract_result = extract_handle
            .await
            .map_err(|e| AppError::internal(format!("extract join: {e}")))?;

        if cancel.is_cancelled() {
            return mark_cancelled(&manifest, &on_progress).await;
        }

        let working = extract_result?;
        {
            let mut m = manifest.write().await;
            m.pages = working.pages;
            m.metadata = working.metadata;
            m.refresh_stats();
            m.save()?;
            info!(pages = m.pages.len(), "extracted");
            emit(&m, "extract", None);
        }
    }

    if cancel.is_cancelled() {
        return mark_cancelled(&manifest, &on_progress).await;
    }

    // --- Enhance (directory batch by default — much faster than per-page process spawn) ---
    {
        let mut m = manifest.write().await;
        if m.pages.is_empty() {
            recover_pages_from_indir(&mut m);
        }
        m.state = JobState::Running;
        m.refresh_stats();
        m.save()?;
        emit(&m, "enhance", None);
    }

    // GPU 锁不再整本持有：enhance_directory_batch 按组持锁，组间让出给阅读器增强
    if cancel.is_cancelled() {
        return mark_cancelled(&manifest, &on_progress).await;
    }

    let page_count = {
        let m = manifest.read().await;
        m.pages.len()
    };
    if page_count == 0 {
        let mut m = manifest.write().await;
        m.state = JobState::Failed;
        m.error = Some(AppError::internal("解压后没有可增强的页"));
        m.stats.finished_at = Some(Utc::now());
        m.save()?;
        return Err(AppError::internal("解压后没有可增强的页"));
    }

    let mut params = {
        let m = manifest.read().await;
        m.options.to_engine_params()
    };
    params.jobs = Some(cfg.resolved_waifu2x_jobs());
    params.output_format = {
        let m = manifest.read().await;
        match m.output.image_format {
            crate::job::ImageFormat::Jpeg => Some("jpg".into()),
            crate::job::ImageFormat::Png => Some("png".into()),
            crate::job::ImageFormat::Webp => Some("webp".into()),
            // Same: 按源页主流扩展名推断，避免 sidecar 默认 PNG 输出引入二次转码
            crate::job::ImageFormat::Same => m
                .pages
                .first()
                .and_then(|p| Path::new(&p.name).extension())
                .and_then(|e| e.to_str())
                .map(|e| e.to_ascii_lowercase())
                .filter(|e| matches!(e.as_str(), "jpg" | "jpeg" | "png" | "webp"))
                .map(|e| if e == "jpeg" { "jpg".to_string() } else { e }),
        }
    };
    params.jpeg_quality = {
        let m = manifest.read().await;
        Some(m.output.jpeg_quality)
    };
    params.output_max_side = {
        let m = manifest.read().await;
        let side = m.output.output_max_side;
        if side == 0 {
            None
        } else {
            Some(side)
        }
    };
    // 进程内 Core ML 均支持直接写 JPEG/PNG（导出可原样拷贝）；仅 WebP 导出先写 PNG 中间页
    if params.engine.is_in_process_coreml()
        && !matches!(
            params.output_format.as_deref(),
            Some("jpg") | Some("jpeg") | Some("png")
        )
    {
        params.output_format = Some("png".into());
    }

    {
        let mut m = manifest.write().await;
        let jobs = cfg.resolved_waifu2x_jobs();
        let coreml = matches!(
            params.engine,
            comic_engines::EngineKind::Waifu2xCoreMl
                | comic_engines::EngineKind::RealEsrganCoreMl
                | comic_engines::EngineKind::RealCuganCoreMl
                | comic_engines::EngineKind::AnimeVideoCoreMl
        );
        let mode = if coreml {
            "Core ML"
        } else if cfg.use_directory_enhance() {
            "目录批处理"
        } else {
            "逐页"
        };
        // Core ML 不读 -j，那是 ncnn 进程的线程划分
        m.last_message = Some(if coreml {
            mode.to_string()
        } else {
            format!("{mode} · 线程 -j {jobs}")
        });
        let _ = m.save();
        emit(&m, "enhance", None);
    }

    // 4× 引擎（ESRGAN / AnimeVideo）内部还会把输入缩到 2560：stage 阶段直接用同一 cap，
    // 避免「先 Lanczos 到 4096 编码 PNG、引擎解码后再缩 2560」的双重重采样
    let input_cap = if matches!(
        params.engine,
        comic_engines::EngineKind::RealEsrganCoreMl | comic_engines::EngineKind::AnimeVideoCoreMl
    ) {
        2560
    } else {
        cfg.engine_input_max_side
    };
    params.input_max_side = Some(input_cap);
    let enhance_res = if cfg.use_directory_enhance() {
        info!(
            jobs = %cfg.resolved_waifu2x_jobs(),
            "enhance mode=directory (single process, multi-thread -j)"
        );
        enhance_directory_batch(
            &manifest,
            engine.as_ref(),
            &params,
            gpu.clone(),
            input_cap,
            cancel.clone(),
            on_progress.clone(),
        )
        .await
    } else {
        info!(
            concurrency = cfg.enhance_concurrency,
            "enhance mode=parallel pages"
        );
        enhance_parallel_pages(
            &manifest,
            engine.as_ref(),
            &params,
            cfg.enhance_concurrency.max(1),
            gpu.clone(),
            input_cap,
            cancel.clone(),
            on_progress.clone(),
        )
        .await
    };
    match enhance_res {
        Ok(()) => {}
        Err(e) if e.code == crate::error::ErrorCode::Cancelled || cancel.is_cancelled() => {
            return mark_cancelled(&manifest, &on_progress).await;
        }
        Err(e) => return Err(e),
    }

    if cancel.is_cancelled() {
        return mark_cancelled(&manifest, &on_progress).await;
    }

    // 完整性判定：必须全部页都增强成功才允许打包标 Completed，禁止对缺页任务静默标完成
    let (pages_done, pages_total, failed_pages) = {
        let m = manifest.read().await;
        let failed = m
            .pages
            .iter()
            .filter(|p| p.status == PageStatus::Failed)
            .count() as u32;
        (m.stats.pages_done, m.stats.pages_total, failed)
    };
    if pages_total > 0 && pages_done < pages_total {
        let msg = if pages_done == 0 {
            "全部页增强失败".to_string()
        } else {
            let err_pages = failed_pages.max(pages_total.saturating_sub(pages_done));
            format!(
                "部分页面增强失败（已完成 {pages_done}/{pages_total} 页，失败 {err_pages} 页），已中止打包，可重试续跑剩余页"
            )
        };
        let err = AppError::internal(msg.clone());
        let mut m = manifest.write().await;
        m.state = JobState::Failed;
        m.error = Some(err.clone());
        m.last_message = Some(msg);
        m.stats.eta_sec = None;
        m.stats.finished_at = Some(Utc::now());
        m.save()?;
        emit(&m, "failed", None);
        return Err(err);
    }

    {
        let mut m = manifest.write().await;
        m.state = JobState::Finalizing;
        m.stats.eta_sec = None;
        m.last_message = Some("正在打包（STORE，无二次压缩）…".into());
        m.refresh_stats();
        m.save()?;
        emit(&m, "repack", None);
    }

    let export_snapshot = {
        let m = manifest.read().await;
        m.clone()
    };
    let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<ExtractTick>();
    let export_cancel = Arc::new(std::sync::atomic::AtomicBool::new(cancel.is_cancelled()));
    let export_cancel_flag = export_cancel.clone();
    let export_cancel_token = cancel.clone();
    let cancel_watcher = tokio::spawn(async move {
        export_cancel_token.cancelled().await;
        export_cancel_flag.store(true, std::sync::atomic::Ordering::SeqCst);
    });
    let export_cancel_worker = export_cancel.clone();
    let export_result = tokio::task::spawn_blocking(move || {
        let tx = tx.clone();
        let mut cb = move |done: u32, total: u32, name: &str| {
            let _ = tx.send(ExtractTick {
                pages_done: done,
                pages_total: total,
                current: Some(name.to_string()),
            });
        };
        export_job_with_progress_and_cancel(
            &export_snapshot,
            Some(&mut cb as &mut archive::ExportProgressCb<'_>),
            Some(&export_cancel_worker),
        )
    });

    // 同上：drain 循环里的落盘是最尽力而为的，写失败只告警不 `return Err` ——
    // 这里提前返回会跳过下面的 `export_result.await`，把打包任务甩在后台继续写文件。
    // 收尾时那次 `m.save()?` 才是权威的：磁盘真坏了会在那里硬失败。
    let mut last_save = Instant::now();
    let mut emit_gate = Throttle::new(Duration::from_millis(200));
    while let Some(tick) = rx.recv().await {
        let mut m = manifest.write().await;
        m.stats.pages_done = tick.pages_done;
        m.stats.pages_total = tick.pages_total.max(1);
        let kind = tick.current.as_deref().unwrap_or("pack");
        let label = if kind == "encode" { "编码" } else { "写入" };
        m.last_message = Some(format!(
            "打包{label} {}/{}",
            tick.pages_done, tick.pages_total
        ));
        if let Err(e) = save_throttled(&m, &mut last_save) {
            warn!(job = %m.job_id, error = %e, "打包进度落盘失败，稍后重试");
        }
        if emit_gate.allow() {
            emit(&m, "repack", tick.current);
        }
    }

    cancel_watcher.abort();
    let export_result = export_result.await;

    match export_result {
        Ok(Ok(path)) => {
            let mut m = manifest.write().await;
            m.output_path = Some(path);
            m.state = JobState::Completed;
            m.error = None;
            m.stats.eta_sec = None;
            m.last_message = Some("打包完成".into());
            m.stats.finished_at = Some(Utc::now());
            m.refresh_stats();
            m.save()?;
            emit(&m, "done", None);
            info!(job = %m.job_id, "completed");
            Ok(())
        }
        Ok(Err(e)) if e.code == crate::error::ErrorCode::Cancelled || cancel.is_cancelled() => {
            mark_cancelled(&manifest, &on_progress).await
        }
        Ok(Err(e)) => {
            error!(?e, "export failed");
            // If expected output already on disk, still treat as completed
            {
                let mut m = manifest.write().await;
                if crate::job::heal_if_output_ready(&mut m) {
                    m.save()?;
                    emit(&m, "done", None);
                    info!(job = %m.job_id, "completed via existing output after export err");
                    return Ok(());
                }
                m.state = JobState::Failed;
                m.error = Some(e.clone());
                m.stats.eta_sec = None;
                m.stats.finished_at = Some(Utc::now());
                m.save()?;
                emit(&m, "failed", None);
            }
            Err(e)
        }
        Err(join_err) => {
            error!(?join_err, "export task join failed");
            let mut m = manifest.write().await;
            if crate::job::heal_if_output_ready(&mut m) {
                m.save()?;
                emit(&m, "done", None);
                return Ok(());
            }
            let e = AppError::internal(format!("export join: {join_err}"));
            m.state = JobState::Failed;
            m.error = Some(e.clone());
            m.stats.eta_sec = None;
            m.stats.finished_at = Some(Utc::now());
            m.save()?;
            emit(&m, "failed", None);
            Err(e)
        }
    }
}

/// One waifu2x process per group of pages (`in/` → `out/`), poll progress by
/// counting output files. GPU 锁按组持有、组间让出，阅读器单页增强可插队。
async fn enhance_directory_batch(
    manifest: &Arc<RwLock<JobManifest>>,
    engine: &dyn UpscaleEngine,
    params: &comic_engines::EnhanceParams,
    gpu: GpuLock,
    input_cap: u32,
    cancel: CancellationToken,
    on_progress: Option<ProgressCallback>,
) -> AppResult<()> {
    const GROUP_SIZE: usize = 6;

    let out_dir = {
        let m = manifest.read().await;
        m.out_dir()
    };
    std::fs::create_dir_all(&out_dir)?;

    // 收集待增强页（快照到普通 Vec，供 spawn_blocking 使用）
    let pending: Vec<(usize, PathBuf)> = {
        let m = manifest.read().await;
        m.pages
            .iter()
            .enumerate()
            .filter(|(_, p)| p.status != PageStatus::Done)
            .filter_map(|(i, p)| p.in_path.clone().map(|inp| (i, inp)))
            .filter(|(_, inp)| inp.is_file())
            .collect()
    };
    if pending.is_empty() {
        return Ok(());
    }

    let initial_done = {
        let m = manifest.read().await;
        m.stats.pages_done
    };
    let mut eta = EtaEstimator::new(initial_done);
    let poll_cancel = cancel.clone();
    let poll_manifest = manifest.clone();
    let poll_emit = on_progress.clone();
    let poller = tokio::spawn(async move {
        let mut last_save = Instant::now();
        let mut dirty = false;
        loop {
            tokio::select! {
                _ = poll_cancel.cancelled() => {
                    if dirty {
                        let m = poll_manifest.write().await;
                        let _ = m.save();
                    }
                    break;
                }
                _ = tokio::time::sleep(Duration::from_millis(350)) => {
                    let out_dir = {
                        let m = poll_manifest.read().await;
                        m.out_dir()
                    };
                    let index = tokio::task::spawn_blocking(move || index_output_dir(&out_dir))
                        .await
                        .ok()
                        .flatten();
                    let Some(index) = index else {
                        continue;
                    };
                    let mut m = poll_manifest.write().await;
                    let mut changed = false;
                    for page in &mut m.pages {
                        if page.status == PageStatus::Done {
                            continue;
                        }
                        if let Some(p) = page_output_from_index(page, &index) {
                            page.out_path = Some(p);
                            page.status = PageStatus::Done;
                            changed = true;
                        } else if page_output_ready(page) {
                            remap_out_path(page);
                            page.status = PageStatus::Done;
                            changed = true;
                        }
                    }
                    if changed {
                        m.refresh_stats();
                        let now = Instant::now();
                        eta.record(now, m.stats.pages_done);
                        m.stats.eta_sec = eta.estimate(now, m.stats.pages_done, m.stats.pages_total);
                        if last_save.elapsed() >= MANIFEST_SAVE_MIN {
                            let _ = m.save();
                            last_save = Instant::now();
                            dirty = false;
                        } else {
                            dirty = true;
                        }
                        if let Some(cb) = &poll_emit {
                            cb(ProgressEvent::from_manifest(&m, "enhance", None));
                        }
                    }
                }
            }
        }
    });

    let mut first_err: Option<AppError> = None;
    let groups: Vec<Vec<(usize, PathBuf)>> =
        pending.chunks(GROUP_SIZE).map(|c| c.to_vec()).collect();
    let workdir = manifest.read().await.workdir.clone();

    // 组间预准备：GPU/ANE 跑第 k 组时，后台 blocking 线程并行准备第 k+1 组的输入目录
    let in_process_coreml = params.engine.is_in_process_coreml();
    let spawn_stage = |group: Vec<(usize, PathBuf)>| {
        let stage_dir = workdir.join(format!("in_group_{}", Uuid::new_v4()));
        let staged_dir = stage_dir.clone();
        let handle = tokio::task::spawn_blocking(move || {
            stage_group_inputs(&group, &staged_dir, input_cap, in_process_coreml)
        });
        (stage_dir, handle)
    };

    let mut pending_stage = if !groups.is_empty() && !cancel.is_cancelled() {
        Some(spawn_stage(groups[0].clone()))
    } else {
        None
    };

    for idx in 0..groups.len() {
        let Some((stage_dir, stage_handle)) = pending_stage.take() else {
            break;
        };
        if cancel.is_cancelled() {
            let _ = stage_handle.await;
            let _ = std::fs::remove_dir_all(&stage_dir);
            break;
        }
        let staged = stage_handle
            .await
            .map_err(|e| AppError::internal(format!("stage join: {e}")))?;
        if let Err(e) = staged {
            first_err = Some(e);
            let _ = std::fs::remove_dir_all(&stage_dir);
            break;
        }

        // 提前在后台准备下一组，与本组 GPU/ANE 推理重叠
        if idx + 1 < groups.len() && !cancel.is_cancelled() {
            pending_stage = Some(spawn_stage(groups[idx + 1].clone()));
        }

        if !stage_dir.is_dir() {
            continue;
        }

        // 组级持锁：一组跑完即释放，让阅读器单页增强有机会拿到 GPU
        let guard = gpu.lock().await;
        if cancel.is_cancelled() {
            drop(guard);
            let _ = std::fs::remove_dir_all(&stage_dir);
            break;
        }
        let result = engine
            .enhance_batch(
                EnhanceBatchRequest::Directory {
                    input_dir: stage_dir.clone(),
                    output_dir: out_dir.clone(),
                    params: params.clone(),
                },
                cancel.clone(),
            )
            .await;
        drop(guard);
        let _ = std::fs::remove_dir_all(&stage_dir);
        if let Err(e) = result {
            first_err = Some(e.into());
            break;
        }
        tokio::task::yield_now().await;
    }

    // 取消或提前报错退出时，回收可能仍在后台预准备的下一组临时目录
    if let Some((orphan_dir, handle)) = pending_stage {
        let _ = handle.await;
        let _ = std::fs::remove_dir_all(&orphan_dir);
    }

    poller.abort();
    let _ = poller.await;

    if cancel.is_cancelled() {
        return Err(AppError::cancelled());
    }

    // 统一后处理：扫描/重映射输出，标记 Done / Failed
    {
        let mut m = manifest.write().await;
        let out_dir = m.out_dir();
        for page in &mut m.pages {
            if let Some(found) = scan_match_output(&out_dir, page) {
                page.out_path = Some(found);
                page.status = PageStatus::Done;
                continue;
            }
            remap_out_path(page);
            if page_output_ready(page) {
                page.status = PageStatus::Done;
            } else if page.status != PageStatus::Done {
                page.status = PageStatus::Failed;
                page.error = Some("输出缺失".into());
            }
        }
        m.refresh_stats();
        m.stats.eta_sec = None;
        m.save()?;
        if let Some(cb) = &on_progress {
            cb(ProgressEvent::from_manifest(&m, "enhance", None));
        }
    }

    match first_err {
        None => Ok(()),
        Some(e) => {
            let mut m = manifest.write().await;
            let done = m.stats.pages_done;
            if done == 0 {
                m.state = JobState::Failed;
                m.error = Some(e.clone());
                m.stats.finished_at = Some(Utc::now());
                m.save()?;
                return Err(e);
            }
            m.save()?;
            warn!(error = %e, done, "directory enhance partial; deferring to completeness check");
            Ok(())
        }
    }
}

fn is_coreml_native_ext(path: &Path) -> bool {
    matches!(
        path.extension()
            .and_then(|e| e.to_str())
            .map(|e| e.to_ascii_lowercase())
            .as_deref(),
        Some("jpg" | "jpeg" | "png" | "webp" | "gif" | "bmp")
    )
}

/// Stage one group of engine inputs: native files within the cap (or any native
/// format for in-process Core ML engines, which cap during overlapped decode)
/// are hard-linked/copied as-is; oversized or exotic formats for CLI engines
/// are decoded, downscaled and written as 8-bit PNG.
fn stage_group_inputs(
    group: &[(usize, PathBuf)],
    dest_dir: &Path,
    input_cap: u32,
    in_process_coreml: bool,
) -> AppResult<()> {
    std::fs::create_dir_all(dest_dir)?;
    for (_, src) in group {
        // hard_link/copy 均跟随 symlink；staging 输入不允许链接
        if crate::security::is_symlink_path(src) {
            continue;
        }
        let Some(name) = src.file_name() else {
            continue;
        };
        let stem = src.file_stem().and_then(|s| s.to_str()).unwrap_or("page");
        if in_process_coreml && is_coreml_native_ext(src) {
            let dst = dest_dir.join(name);
            std::fs::hard_link(src, &dst).or_else(|_| std::fs::copy(src, &dst).map(|_| ()))?;
            continue;
        }
        let native = crate::image_io::is_engine_native_path(src);
        let within_cap = crate::image_io::image_dimensions(src)
            .map(|(w, h)| w.max(h) <= input_cap)
            .unwrap_or(false);
        if native && within_cap {
            let dst = dest_dir.join(name);
            // 不能用 symlink：waifu2x 的目录扫描会跳过符号链接，输出为空且静默成功
            std::fs::hard_link(src, &dst).or_else(|_| std::fs::copy(src, &dst).map(|_| ()))?;
        } else {
            let img = crate::image_io::prepare_for_engine(crate::image_io::load_image(src)?);
            let img = if img.width().max(img.height()) > input_cap {
                comic_engines::resize_dynamic_lanczos3(&img, input_cap, input_cap)
            } else {
                img
            };
            crate::image_io::write_engine_png(&img, &dest_dir.join(format!("{stem}.png")))?;
        }
    }
    Ok(())
}

/// Sequential single-page enhance (fallback / mock). Prefer directory mode for speed.
/// 每页独立持 GPU 锁，页间让出给阅读器增强；输入超过 cap 时先等比缩小。
#[allow(clippy::too_many_arguments)]
async fn enhance_parallel_pages(
    manifest: &Arc<RwLock<JobManifest>>,
    engine: &dyn UpscaleEngine,
    params: &comic_engines::EnhanceParams,
    _concurrency: usize,
    gpu: GpuLock,
    input_cap: u32,
    cancel: CancellationToken,
    on_progress: Option<ProgressCallback>,
) -> AppResult<()> {
    let (page_count, initial_done) = {
        let m = manifest.read().await;
        (m.pages.len(), m.stats.pages_done)
    };
    let mut eta = EtaEstimator::new(initial_done);
    // 引擎输出扩展名：output_format 显式指定时遵从，否则默认 png
    let out_ext = params.output_format.as_deref().unwrap_or("png");
    let mut last_save = Instant::now();
    for idx in 0..page_count {
        if cancel.is_cancelled() {
            return Err(AppError::cancelled());
        }
        let (input, output, name) = {
            let m = manifest.read().await;
            let p = &m.pages[idx];
            (p.in_path.clone(), p.out_path.clone(), p.name.clone())
        };
        let (Some(input), Some(output)) = (input, output) else {
            continue;
        };
        let output = output.with_extension(out_ext);
        if output.is_file() {
            let mut m = manifest.write().await;
            m.pages[idx].out_path = Some(output);
            m.pages[idx].status = PageStatus::Done;
            m.refresh_stats();
            let now = Instant::now();
            eta.record(now, m.stats.pages_done);
            m.stats.eta_sec = eta.estimate(now, m.stats.pages_done, m.stats.pages_total);
            save_throttled(&m, &mut last_save)?;
            if let Some(cb) = &on_progress {
                cb(ProgressEvent::from_manifest(&m, "enhance", Some(name)));
            }
            continue;
        }
        // 超大输入：进程内 Core ML 在解码阶段直接缩放到 input_max_side；仅外部 CLI 引擎写 .capped PNG
        let input = if params.engine.is_in_process_coreml() && is_coreml_native_ext(&input) {
            input
        } else {
            let over = crate::image_io::image_dimensions(&input)
                .map(|(w, h)| w.max(h) > input_cap)
                .unwrap_or(false);
            if !over {
                input
            } else {
                let workdir = {
                    let m = manifest.read().await;
                    m.workdir.join(".capped")
                };
                let stem = format!("{idx:04}");
                let src = input.clone();
                let dest = workdir.join(format!("{stem}.png"));
                tokio::task::spawn_blocking(move || -> AppResult<PathBuf> {
                    let img =
                        crate::image_io::prepare_for_engine(crate::image_io::load_image(&src)?);
                    let img = comic_engines::resize_dynamic_lanczos3(&img, input_cap, input_cap);
                    crate::image_io::write_engine_png(&img, &dest)?;
                    Ok(dest)
                })
                .await
                .map_err(|e| AppError::internal(format!("cap join: {e}")))??
            }
        };

        // 页级持锁，页间让出
        let guard = gpu.lock().await;
        if cancel.is_cancelled() {
            drop(guard);
            return Err(AppError::cancelled());
        }
        match engine
            .enhance_batch(
                EnhanceBatchRequest::SingleFile {
                    input,
                    output: output.clone(),
                    params: params.clone(),
                },
                cancel.clone(),
            )
            .await
        {
            Ok(_) => {
                let mut m = manifest.write().await;
                if output.is_file() {
                    m.pages[idx].out_path = Some(output);
                    m.pages[idx].status = PageStatus::Done;
                } else {
                    m.pages[idx].status = PageStatus::Failed;
                }
                m.refresh_stats();
                let now = Instant::now();
                eta.record(now, m.stats.pages_done);
                m.stats.eta_sec = eta.estimate(now, m.stats.pages_done, m.stats.pages_total);
                save_throttled(&m, &mut last_save)?;
                if let Some(cb) = &on_progress {
                    cb(ProgressEvent::from_manifest(&m, "enhance", Some(name)));
                }
            }
            Err(e) => {
                let app_err: AppError = e.into();
                if app_err.code == crate::error::ErrorCode::Cancelled {
                    drop(guard);
                    return Err(app_err);
                }
                let mut m = manifest.write().await;
                m.pages[idx].status = PageStatus::Failed;
                m.pages[idx].error = Some(app_err.message);
                m.refresh_stats();
                save_throttled(&m, &mut last_save)?;
            }
        }
        drop(guard);
        tokio::task::yield_now().await;
    }
    {
        let mut m = manifest.write().await;
        m.stats.eta_sec = None;
        m.save()?;
    }
    Ok(())
}

struct EtaEstimator {
    samples: std::collections::VecDeque<(Instant, u32)>,
}

impl EtaEstimator {
    const WINDOW: usize = 8;

    fn new(initial_done: u32) -> Self {
        Self::with_start(Instant::now(), initial_done)
    }

    fn with_start(start: Instant, initial_done: u32) -> Self {
        let mut samples = std::collections::VecDeque::with_capacity(Self::WINDOW);
        samples.push_back((start, initial_done));
        Self { samples }
    }

    fn record(&mut self, now: Instant, pages_done: u32) {
        if self.samples.back().is_some_and(|(_, d)| *d == pages_done) {
            return;
        }
        if self.samples.len() >= Self::WINDOW {
            self.samples.pop_front();
        }
        self.samples.push_back((now, pages_done));
    }

    fn estimate(&self, now: Instant, pages_done: u32, pages_total: u32) -> Option<u64> {
        if pages_total == 0 || pages_done >= pages_total {
            return None;
        }
        let (base_time, base_done) = self.samples.front().copied()?;
        if pages_done <= base_done {
            return None;
        }
        let elapsed = now.saturating_duration_since(base_time).as_secs_f64();
        if elapsed < 0.05 {
            return None;
        }
        let newly_done = pages_done - base_done;
        let remaining = pages_total - pages_done;
        let per_page = elapsed / f64::from(newly_done);
        let eta = (per_page * f64::from(remaining)).ceil() as u64;
        Some(eta.max(1))
    }
}

pub(crate) fn recover_pages_from_indir(m: &mut JobManifest) {
    let in_dir = m.in_dir();
    let out_dir = m.out_dir();
    if !in_dir.is_dir() {
        return;
    }
    let mut files: Vec<PathBuf> = std::fs::read_dir(&in_dir)
        .into_iter()
        .flatten()
        .filter_map(|e| e.ok())
        .map(|e| e.path())
        .filter(|p| {
            !crate::security::is_symlink_path(p)
                && p.is_file()
                && p.extension()
                    .and_then(|e| e.to_str())
                    .map(crate::image_io::is_engine_native_ext)
                    .unwrap_or(false)
                && !p
                    .file_name()
                    .and_then(|n| n.to_str())
                    .map(|n| n.contains(".raw."))
                    .unwrap_or(false)
        })
        .collect();
    files.sort();
    if files.is_empty() {
        return;
    }
    let mut pages = Vec::with_capacity(files.len());
    for (idx, path) in files.into_iter().enumerate() {
        let stem = path
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("page")
            .to_string();
        let ext = path.extension().and_then(|e| e.to_str()).unwrap_or("png");
        let out = out_dir.join(format!("{stem}.{ext}"));
        pages.push(PageRecord {
            index: idx as u32,
            name: path
                .file_name()
                .and_then(|n| n.to_str())
                .unwrap_or("page.png")
                .to_string(),
            status: if out.is_file() {
                PageStatus::Done
            } else {
                PageStatus::Pending
            },
            in_path: Some(path),
            out_path: Some(out),
            error: None,
        });
    }
    info!(recovered = pages.len(), "recovered pages from in/");
    m.pages = pages;
    m.refresh_stats();
}

fn ext_rank(path: &Path) -> u8 {
    match path
        .extension()
        .and_then(|e| e.to_str())
        .map(|s| s.to_ascii_lowercase())
        .as_deref()
    {
        Some("jpg") => 0,
        Some("jpeg") => 1,
        Some("png") => 2,
        Some("webp") => 3,
        _ => 9,
    }
}

fn index_output_dir(out_dir: &Path) -> Option<HashMap<String, PathBuf>> {
    if !out_dir.is_dir() {
        return None;
    }
    let mut map = HashMap::new();
    let Ok(rd) = std::fs::read_dir(out_dir) else {
        return Some(map);
    };
    for e in rd.flatten() {
        let p = e.path();
        if !p.is_file() {
            continue;
        }
        let Some(stem) = p.file_stem().map(|s| s.to_string_lossy().into_owned()) else {
            continue;
        };
        match map.get(&stem) {
            Some(old) if ext_rank(old) <= ext_rank(&p) => {}
            _ => {
                map.insert(stem, p);
            }
        }
    }
    Some(map)
}

fn page_output_from_index(page: &PageRecord, index: &HashMap<String, PathBuf>) -> Option<PathBuf> {
    if let Some(p) = page.out_path.as_ref() {
        if let Some(stem) = p.file_stem() {
            if let Some(found) = index.get(stem.to_string_lossy().as_ref()) {
                return Some(found.clone());
            }
        }
    }
    let stem = page
        .in_path
        .as_ref()
        .and_then(|p| p.file_stem().map(|s| s.to_string_lossy().into_owned()))?;
    index.get(&stem).cloned()
}

fn page_output_ready(page: &PageRecord) -> bool {
    if page.out_path.as_ref().map(|p| p.is_file()).unwrap_or(false) {
        return true;
    }
    remap_out_path_exists(page).is_some()
}

fn remap_out_path(page: &mut PageRecord) {
    if page.out_path.as_ref().map(|p| p.is_file()).unwrap_or(false) {
        return;
    }
    if let Some(p) = remap_out_path_exists(page) {
        page.out_path = Some(p);
    }
}

fn remap_out_path_exists(page: &PageRecord) -> Option<PathBuf> {
    let base = page.out_path.as_ref().or(page.in_path.as_ref())?;
    scan_match_output(base.parent()?, page)
}

fn scan_match_output(out_dir: &Path, page: &PageRecord) -> Option<PathBuf> {
    if page.out_path.as_ref().map(|p| p.is_file()).unwrap_or(false) {
        return page.out_path.clone();
    }
    let stem = page
        .out_path
        .as_ref()
        .or(page.in_path.as_ref())
        .and_then(|p| p.file_stem().map(|s| s.to_string_lossy().into_owned()))?;
    for ext in ["jpg", "jpeg", "png", "webp"] {
        let p = out_dir.join(format!("{stem}.{ext}"));
        if p.is_file() {
            return Some(p);
        }
    }
    if let Ok(rd) = std::fs::read_dir(out_dir) {
        for e in rd.flatten() {
            let p = e.path();
            if !p.is_file() {
                continue;
            }
            if p.file_stem()
                .map(|s| s.to_string_lossy() == stem)
                .unwrap_or(false)
            {
                return Some(p);
            }
        }
    }
    None
}

async fn mark_cancelled(
    manifest: &Arc<RwLock<JobManifest>>,
    on_progress: &Option<ProgressCallback>,
) -> AppResult<()> {
    let mut m = manifest.write().await;
    m.state = JobState::Cancelled;
    m.error = Some(AppError::cancelled());
    m.stats.eta_sec = None;
    m.stats.finished_at = Some(Utc::now());
    m.refresh_stats();
    m.save()?;
    if let Some(cb) = on_progress {
        cb(ProgressEvent::from_manifest(&m, "cancelled", None));
    }
    warn!(job = %m.job_id, "job cancelled");
    Err(AppError::cancelled())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::AppConfig;
    use crate::error::ErrorCode;
    use crate::job::{EnhanceOptions, ImageFormat, OutputContainer, OutputOptions};
    use comic_engines::{MockEngine, UpscaleEngine};
    use image::{ImageBuffer, Rgb};

    fn tiny_png(dir: &Path, name: &str) {
        let img: ImageBuffer<Rgb<u8>, Vec<u8>> = ImageBuffer::from_pixel(8, 8, Rgb([9, 8, 7]));
        image::DynamicImage::ImageRgb8(img)
            .save(dir.join(name))
            .unwrap();
    }

    fn test_manifest(tmp: &Path, src: PathBuf, cfg: &AppConfig) -> Arc<RwLock<JobManifest>> {
        let out = tmp.join("out");
        std::fs::create_dir_all(&out).unwrap();
        let job_id = Uuid::new_v4().to_string();
        let workdir = cfg.jobs_dir().join(&job_id);
        let mut m = JobManifest::new(
            src,
            EnhanceOptions::default(),
            OutputOptions {
                dir: out,
                container: OutputContainer::Folder,
                image_format: ImageFormat::Png,
                ..Default::default()
            },
            workdir,
        );
        m.job_id = job_id;
        m.save().unwrap();
        Arc::new(RwLock::new(m))
    }

    #[tokio::test]
    async fn run_job_mock_completes() {
        let tmp = tempfile::tempdir().unwrap();
        let src = tmp.path().join("book");
        std::fs::create_dir_all(&src).unwrap();
        tiny_png(&src, "0.png");
        tiny_png(&src, "1.png");
        let cfg = AppConfig {
            work_root: tmp.path().join("work"),
            use_mock_engine: true,
            ..Default::default()
        };
        cfg.ensure_dirs().unwrap();
        let manifest = test_manifest(tmp.path(), src, &cfg);
        run_job(
            manifest.clone(),
            Arc::new(MockEngine { delay_ms: 0 }),
            cfg,
            new_gpu_lock(),
            CancellationToken::new(),
            None,
        )
        .await
        .unwrap();
        let m = manifest.read().await;
        assert_eq!(m.state, JobState::Completed);
        assert_eq!(m.stats.pages_done, 2);
    }

    #[tokio::test]
    async fn run_job_pre_cancelled() {
        let tmp = tempfile::tempdir().unwrap();
        let src = tmp.path().join("book");
        std::fs::create_dir_all(&src).unwrap();
        tiny_png(&src, "0.png");
        let cfg = AppConfig {
            work_root: tmp.path().join("work"),
            use_mock_engine: true,
            ..Default::default()
        };
        cfg.ensure_dirs().unwrap();
        let manifest = test_manifest(tmp.path(), src, &cfg);
        let cancel = CancellationToken::new();
        cancel.cancel();
        let err = run_job(
            manifest.clone(),
            Arc::new(MockEngine { delay_ms: 0 }),
            cfg,
            new_gpu_lock(),
            cancel,
            None,
        )
        .await
        .unwrap_err();
        assert_eq!(err.code, ErrorCode::Cancelled);
        let m = manifest.read().await;
        assert_eq!(m.state, JobState::Cancelled);
    }

    struct FailEngine;

    #[async_trait::async_trait]
    impl UpscaleEngine for FailEngine {
        fn id(&self) -> comic_engines::EngineKind {
            comic_engines::EngineKind::Waifu2x
        }
        fn is_available(&self) -> comic_engines::EngineAvailability {
            comic_engines::EngineAvailability::Ready
        }
        fn status(&self) -> comic_engines::EngineStatus {
            comic_engines::EngineStatus {
                id: "fail".into(),
                available: true,
                detail: "test".into(),
                version: None,
                threads: None,
                mode: None,
                is_mock: false,
            }
        }
        async fn list_gpus(
            &self,
        ) -> Result<Vec<comic_engines::GpuInfo>, comic_engines::EngineError> {
            Ok(vec![])
        }
        async fn enhance_batch(
            &self,
            _req: comic_engines::EnhanceBatchRequest,
            _cancel: CancellationToken,
        ) -> Result<comic_engines::EnhanceBatchResult, comic_engines::EngineError> {
            Err(comic_engines::EngineError::Image("forced failure".into()))
        }
    }

    fn cfg_book(tmp: &Path) -> (AppConfig, PathBuf) {
        let src = tmp.join("book");
        std::fs::create_dir_all(&src).unwrap();
        tiny_png(&src, "0.png");
        tiny_png(&src, "1.png");
        let cfg = AppConfig {
            work_root: tmp.join("work"),
            use_mock_engine: true,
            ..Default::default()
        };
        cfg.ensure_dirs().unwrap();
        (cfg, src)
    }

    #[tokio::test]
    async fn run_job_all_pages_fail() {
        let tmp = tempfile::tempdir().unwrap();
        let (cfg, src) = cfg_book(tmp.path());
        let manifest = test_manifest(tmp.path(), src, &cfg);
        let err = run_job(
            manifest.clone(),
            Arc::new(FailEngine),
            cfg,
            new_gpu_lock(),
            CancellationToken::new(),
            None,
        )
        .await
        .unwrap_err();
        assert_ne!(err.code, ErrorCode::Cancelled);
        let m = manifest.read().await;
        assert_eq!(m.state, JobState::Failed);
        assert_eq!(m.stats.pages_done, 0);
    }

    #[tokio::test]
    async fn run_job_resumes_remaining_page() {
        let tmp = tempfile::tempdir().unwrap();
        let (cfg, src) = cfg_book(tmp.path());
        let manifest = test_manifest(tmp.path(), src, &cfg);
        run_job(
            manifest.clone(),
            Arc::new(MockEngine { delay_ms: 0 }),
            cfg.clone(),
            new_gpu_lock(),
            CancellationToken::new(),
            None,
        )
        .await
        .unwrap();
        {
            let mut m = manifest.write().await;
            let page = m.pages.last_mut().unwrap();
            if let Some(out) = page.out_path.take() {
                let _ = std::fs::remove_file(out);
            }
            page.status = crate::job::PageStatus::Pending;
            m.refresh_stats();
            m.state = JobState::Extracting;
            m.stats.finished_at = None;
            m.save().unwrap();
        }
        run_job(
            manifest.clone(),
            Arc::new(MockEngine { delay_ms: 0 }),
            cfg,
            new_gpu_lock(),
            CancellationToken::new(),
            None,
        )
        .await
        .unwrap();
        let m = manifest.read().await;
        assert_eq!(m.state, JobState::Completed);
        assert!(m
            .pages
            .iter()
            .all(|p| p.status == crate::job::PageStatus::Done));
    }

    #[tokio::test]
    async fn heal_completed_output_after_finalizing() {
        let tmp = tempfile::tempdir().unwrap();
        let (cfg, src) = cfg_book(tmp.path());
        let manifest = test_manifest(tmp.path(), src, &cfg);
        run_job(
            manifest.clone(),
            Arc::new(MockEngine { delay_ms: 0 }),
            cfg,
            new_gpu_lock(),
            CancellationToken::new(),
            None,
        )
        .await
        .unwrap();
        let mut m = manifest.write().await;
        m.state = JobState::Finalizing;
        assert!(crate::job::heal_if_output_ready(&mut m));
        assert_eq!(m.state, JobState::Completed);
    }

    #[test]
    fn output_dir_index_prefers_jpg() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path();
        std::fs::write(dir.join("0001.png"), b"png").unwrap();
        std::fs::write(dir.join("0001.jpg"), b"jpg").unwrap();
        let index = index_output_dir(dir).expect("dir exists");
        assert_eq!(index.get("0001").unwrap().extension().unwrap(), "jpg");
        assert!(index_output_dir(&dir.join("missing")).is_none());
    }

    #[test]
    fn eta_estimator_drops_warmup_outlier_and_handles_bounds() {
        let t0 = Instant::now();
        let mut eta = EtaEstimator::with_start(t0, 0);
        assert_eq!(eta.estimate(t0, 0, 20), None);

        // Page 1 takes 10s (warmup), then pages 2..10 take 1s each.
        let mut cur = t0 + Duration::from_secs(10);
        eta.record(cur, 1);
        for p in 2..=10 {
            cur += Duration::from_secs(1);
            eta.record(cur, p);
        }
        // Sliding window of 8 drops t0/page1 warmup; remaining 10 pages at ~1s/page -> ~10s.
        let est = eta.estimate(cur, 10, 20).expect("eta");
        assert!(
            (9..=11).contains(&est),
            "expected ~10s after warmup dropped, got {est}s"
        );
        assert_eq!(eta.estimate(cur, 20, 20), None);
    }

    #[tokio::test]
    async fn run_job_emits_done_terminal_event() {
        let tmp = tempfile::tempdir().unwrap();
        let (cfg, src) = cfg_book(tmp.path());
        let manifest = test_manifest(tmp.path(), src, &cfg);
        let events = std::sync::Arc::new(std::sync::Mutex::new(Vec::<ProgressEvent>::new()));
        let sink = events.clone();
        let cb: ProgressCallback = Arc::new(move |ev| {
            sink.lock().unwrap().push(ev);
        });
        run_job(
            manifest,
            Arc::new(MockEngine { delay_ms: 0 }),
            cfg,
            new_gpu_lock(),
            CancellationToken::new(),
            Some(cb),
        )
        .await
        .unwrap();
        let recorded = events.lock().unwrap();
        assert_eq!(recorded.last().map(|e| e.stage.as_str()), Some("done"));
    }

    #[tokio::test]
    async fn run_job_emits_cancelled_terminal_event() {
        let tmp = tempfile::tempdir().unwrap();
        let (cfg, src) = cfg_book(tmp.path());
        let manifest = test_manifest(tmp.path(), src, &cfg);
        let events = std::sync::Arc::new(std::sync::Mutex::new(Vec::<ProgressEvent>::new()));
        let sink = events.clone();
        let cb: ProgressCallback = Arc::new(move |ev| {
            sink.lock().unwrap().push(ev);
        });
        let cancel = CancellationToken::new();
        cancel.cancel();
        let err = run_job(
            manifest,
            Arc::new(MockEngine { delay_ms: 0 }),
            cfg,
            new_gpu_lock(),
            cancel,
            Some(cb),
        )
        .await
        .unwrap_err();
        assert_eq!(err.code, ErrorCode::Cancelled);
        let recorded = events.lock().unwrap();
        assert_eq!(recorded.last().map(|e| e.stage.as_str()), Some("cancelled"));
    }

    #[tokio::test]
    async fn run_job_emits_failed_terminal_event() {
        let tmp = tempfile::tempdir().unwrap();
        let (mut cfg, src) = cfg_book(tmp.path());
        cfg.forced_free_bytes = Some(1);
        let manifest = test_manifest(tmp.path(), src, &cfg);
        let events = std::sync::Arc::new(std::sync::Mutex::new(Vec::<ProgressEvent>::new()));
        let sink = events.clone();
        let cb: ProgressCallback = Arc::new(move |ev| {
            sink.lock().unwrap().push(ev);
        });
        let err = run_job(
            manifest.clone(),
            Arc::new(MockEngine { delay_ms: 0 }),
            cfg,
            new_gpu_lock(),
            CancellationToken::new(),
            Some(cb),
        )
        .await
        .unwrap_err();
        assert_eq!(err.code, ErrorCode::DiskInsufficient);
        assert_eq!(manifest.read().await.state, JobState::Failed);
        let recorded = events.lock().unwrap();
        assert_eq!(recorded.last().map(|e| e.stage.as_str()), Some("failed"));
    }

    struct PartialFailEngine;

    #[async_trait::async_trait]
    impl UpscaleEngine for PartialFailEngine {
        fn id(&self) -> comic_engines::EngineKind {
            comic_engines::MockEngine { delay_ms: 0 }.id()
        }

        fn is_available(&self) -> comic_engines::EngineAvailability {
            comic_engines::MockEngine { delay_ms: 0 }.is_available()
        }

        fn status(&self) -> comic_engines::EngineStatus {
            comic_engines::MockEngine { delay_ms: 0 }.status()
        }

        async fn list_gpus(
            &self,
        ) -> Result<Vec<comic_engines::GpuInfo>, comic_engines::EngineError> {
            comic_engines::MockEngine { delay_ms: 0 }.list_gpus().await
        }

        async fn enhance_batch(
            &self,
            req: EnhanceBatchRequest,
            cancel: CancellationToken,
        ) -> Result<comic_engines::EnhanceBatchResult, comic_engines::EngineError> {
            let out_dir = match &req {
                EnhanceBatchRequest::Directory { output_dir, .. } => Some(output_dir.clone()),
                EnhanceBatchRequest::SingleFile { .. } => None,
            };
            let mut res = comic_engines::MockEngine { delay_ms: 0 }
                .enhance_batch(req, cancel)
                .await?;
            if let Some(dir) = out_dir {
                let _ = std::fs::remove_file(dir.join("00001.png"));
            }
            res.pages_ok = 1;
            res.pages_failed = 1;
            Ok(res)
        }
    }

    #[tokio::test]
    async fn run_job_marks_failed_on_partial_page_failure() {
        let tmp = tempfile::tempdir().unwrap();
        let (cfg, src) = cfg_book(tmp.path());
        let manifest = test_manifest(tmp.path(), src, &cfg);
        let events = std::sync::Arc::new(std::sync::Mutex::new(Vec::<ProgressEvent>::new()));
        let sink = events.clone();
        let cb: ProgressCallback = Arc::new(move |ev| {
            sink.lock().unwrap().push(ev);
        });

        let err = run_job(
            manifest.clone(),
            Arc::new(PartialFailEngine),
            cfg,
            new_gpu_lock(),
            CancellationToken::new(),
            Some(cb),
        )
        .await
        .unwrap_err();
        assert!(err.message.contains("部分页面增强失败"));

        let m = manifest.read().await;
        assert_eq!(m.state, JobState::Failed);
        assert_eq!(m.stats.pages_done, 1);
        assert_eq!(m.stats.pages_total, 2);
        assert!(m.output_path.is_none());
        let recorded = events.lock().unwrap();
        assert_eq!(recorded.last().map(|e| e.stage.as_str()), Some("failed"));
    }
}
