use super::{is_active_state, validate_job_id, Scheduler};
use crate::error::{AppError, AppResult};
use crate::job::JobManifest;
use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex as StdMutex};
use std::time::Duration;
use tokio_util::sync::CancellationToken;
use tracing::warn;

struct UnregisterReaderCancel {
    slots: Arc<StdMutex<Vec<(u64, String, CancellationToken)>>>,
    id: u64,
}

impl Drop for UnregisterReaderCancel {
    fn drop(&mut self) {
        let mut slots = self.slots.lock().unwrap_or_else(|e| e.into_inner());
        slots.retain(|(slot_id, _, _)| *slot_id != self.id);
    }
}

impl Scheduler {
    pub async fn get_reader_state(
        &self,
        job_id: Option<&str>,
        source: Option<&str>,
    ) -> AppResult<crate::reader::ReaderState> {
        if let Some(id) = job_id.filter(|s| !s.is_empty()) {
            let m = self.load_manifest_clone(id).await?;
            let mut state = crate::reader::state_from_manifest(&m);
            if state.pages.is_empty() {
                if let Ok(from_src) = crate::reader::state_from_source(&m.source.path, &self.cfg) {
                    state.page_count = from_src.page_count;
                    state.pages = from_src.pages;
                }
            }
            return Ok(state);
        }
        let source = source
            .filter(|s| !s.is_empty())
            .ok_or_else(|| AppError::invalid("需要 jobId 或 source"))?;
        if let Some(id) = self.find_job_id_for_source(source).await {
            let m = self.load_manifest_clone(&id).await?;
            let mut state = crate::reader::state_from_manifest(&m);
            if state.pages.is_empty() {
                if let Ok(from_src) = crate::reader::state_from_source(&m.source.path, &self.cfg) {
                    state.page_count = from_src.page_count;
                    state.pages = from_src.pages;
                }
            }
            return Ok(state);
        }
        crate::reader::state_from_source(PathBuf::from(source).as_path(), &self.cfg)
    }

    pub async fn enhance_reader_pages(
        &self,
        source: Option<&str>,
        job_id: Option<&str>,
        page_indexes: &[u32],
        options: Option<crate::preview::EnhanceOptionsDto>,
    ) -> AppResult<Vec<crate::reader::ReaderPageFile>> {
        let src = self.resolve_reader_source(job_id, source).await?;
        let requested_engine = options.as_ref().and_then(|o| o.engine.as_deref());
        let kind = crate::job::parse_engine_kind(requested_engine.unwrap_or("apisr-coreml"))?;
        // 阅读器引擎来自用户持久化偏好，视为显式点名
        self.ensure_engine_ready(kind, requested_engine.is_some())?;
        let engine = self.pick_engine(kind)?;
        let cancel = CancellationToken::new();
        let id = self
            .reader_enhance_cancel_seq
            .fetch_add(1, Ordering::Relaxed);
        let cache_key = crate::reader::source_cache_key_cached(src.as_path());
        {
            let mut slots = self
                .reader_enhance_cancels
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            slots.push((id, cache_key, cancel.clone()));
        }
        let _unreg = UnregisterReaderCancel {
            slots: self.reader_enhance_cancels.clone(),
            id,
        };
        crate::reader_enhance::enhance_pages(
            src.as_path(),
            page_indexes,
            options,
            engine,
            self.gpu.clone(),
            &self.cfg,
            cancel,
        )
        .await
    }

    pub fn cancel_reader_enhance(&self) {
        let mut slots = self
            .reader_enhance_cancels
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        for (_, _, token) in slots.drain(..) {
            token.cancel();
        }
    }

    /// 打开 AI，或开着 AI 时换引擎/降噪，把模型加载和 warmup 提前做掉。
    /// GPU 正被导出或另一次增强占用时直接跳过：下一次增强仍会 load。
    /// 预热失败只记日志，不打断阅读。
    pub async fn preheat_reader_engine(
        &self,
        options: Option<crate::preview::EnhanceOptionsDto>,
    ) -> AppResult<()> {
        let requested_engine = options.as_ref().and_then(|o| o.engine.as_deref());
        let kind = crate::job::parse_engine_kind(requested_engine.unwrap_or("apisr-coreml"))?;
        self.ensure_engine_ready(kind, requested_engine.is_some())?;
        // 持锁直到预热结束，避免和正在排队的增强交错加载同一个模型槽。
        let Ok(_gpu) = self.gpu.try_lock() else {
            return Ok(());
        };
        let engine = self.pick_engine(kind)?;
        let scale = options
            .as_ref()
            .and_then(|o| o.scale)
            .and_then(|s| comic_engines::ScaleFactor::try_from_u8(s).ok())
            .unwrap_or(comic_engines::ScaleFactor::X2);
        let noise = options.as_ref().and_then(|o| o.noise_level).unwrap_or(0);
        // TODO(engine-tuning): 合并 engine-tuning 分支后切换为 engine.preheat_for_scale(scale, noise).await
        let _ = scale;
        if let Err(e) = engine.preheat(noise).await {
            warn!(error = %e, "reader engine preheat failed");
        }
        Ok(())
    }

    /// 退出阅读器或空闲时主动卸载 Core ML 模型，避免 GPU/ANE 权重长期驻留内存。
    /// 若 GPU 正被导出或增强占用，直接跳过以免阻塞正在执行的任务。
    pub async fn unload_reader_models(&self) {
        let Ok(_gpu) = self.gpu.try_lock() else {
            return;
        };
        let _ = tokio::task::spawn_blocking(comic_engines::unload_all_coreml_models).await;
    }

    /// 只取消这一本书的在途增强。槽位留给任务自己的 Drop 摘掉，
    /// 避免把别的书的取消令牌一起排空。
    fn cancel_reader_enhance_keys(&self, keys: &[String]) {
        let want: HashSet<&str> = keys.iter().map(String::as_str).collect();
        let slots = self
            .reader_enhance_cancels
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        for (_, key, token) in slots.iter() {
            if want.contains(key.as_str()) {
                token.cancel();
            }
        }
    }

    /// 先挡住新的增强，再取消已在跑的，然后等计数归零。
    /// 守卫要一直拿到删除结束：提前丢掉的话，新任务会在删除过程中写回目录。
    pub(super) async fn pause_reader_enhance(
        &self,
        keys: Option<&[String]>,
    ) -> AppResult<crate::reader_enhance::EnhanceClearGuard> {
        let guard = match keys {
            Some(keys) => crate::reader_enhance::begin_clear_keys(keys),
            None => crate::reader_enhance::begin_clear_all(),
        };
        match keys {
            Some(keys) => self.cancel_reader_enhance_keys(keys),
            None => self.cancel_reader_enhance(),
        }
        if !crate::reader_enhance::wait_paused(&guard, Duration::from_secs(10)).await {
            return Err(AppError::invalid("阅读增强仍在进行，请稍后再清理"));
        }
        Ok(guard)
    }

    pub fn lookup_reader_enhance_pages(
        &self,
        source: Option<&str>,
        _job_id: Option<&str>,
        page_indexes: &[u32],
        options: Option<crate::preview::EnhanceOptionsDto>,
    ) -> AppResult<Vec<crate::reader::ReaderPageFile>> {
        let src = if let Some(s) = source.filter(|s| !s.is_empty()) {
            PathBuf::from(s)
        } else {
            return Err(AppError::invalid("需要 source"));
        };
        crate::reader_enhance::lookup_pages(src.as_path(), page_indexes, options, &self.cfg)
    }

    pub fn reader_enhance_cache_stats(&self) -> crate::reader_enhance::EnhanceCacheStats {
        crate::reader_enhance::cache_stats(&self.cfg)
    }

    pub async fn clear_reader_enhance_cache(
        &self,
    ) -> AppResult<crate::reader_enhance::EnhanceCacheClearResult> {
        let _guard = self.pause_reader_enhance(None).await?;
        let cfg = self.cfg.clone();
        tokio::task::spawn_blocking(move || crate::reader_enhance::clear_cache(&cfg))
            .await
            .map_err(|e| AppError::internal(format!("清理增强缓存 join: {e}")))?
    }

    /// 缓存清单的**运行态快照** —— 磁盘上看不到、只有调度器知道的那部分：
    /// 哪些任务还活着（不能删目录）、书库正在引用哪些封面（不能删文件）。
    pub(super) async fn cache_context(&self) -> crate::cache::CacheContext {
        let protected_jobs: HashSet<String> = {
            let map = self.jobs.read().await;
            let mut set = HashSet::new();
            for (id, live) in map.iter() {
                if live.active.load(Ordering::Acquire) {
                    set.insert(id.clone());
                    continue;
                }
                // 与 clear_finished_jobs 的保护集保持**完全一致**，
                // 否则页面上承诺"可回收 X"而实际清不掉，或反过来删了在跑的。
                if is_active_state(live.manifest.read().await.state) {
                    set.insert(id.clone());
                }
            }
            set
        };
        let referenced_covers = match self.library.lock() {
            Ok(g) => g.referenced_cover_names(),
            Err(_) => HashSet::new(),
        };
        crate::cache::CacheContext {
            protected_jobs,
            referenced_covers,
        }
    }

    pub async fn prepare_reader_page(
        &self,
        job_id: Option<&str>,
        source: Option<&str>,
        page_index: u32,
    ) -> AppResult<crate::reader::ReaderPageFile> {
        let mut pages = self
            .prepare_reader_pages(job_id, source, &[page_index], false)
            .await?;
        pages
            .pop()
            .ok_or_else(|| AppError::internal("未返回页文件"))
    }

    pub async fn prepare_reader_pages(
        &self,
        job_id: Option<&str>,
        source: Option<&str>,
        page_indexes: &[u32],
        prefer_original: bool,
    ) -> AppResult<Vec<crate::reader::ReaderPageFile>> {
        // 在读页期间挂"在途"标记：清空整本缓存时会等它归零，
        // 免得把正在写盘的那一页写进已被删除的目录。
        let _inflight = crate::reader::ReaderInflightGuard::enter().await;
        let cfg = self.cfg.clone();
        let indexes = page_indexes.to_vec();
        if prefer_original {
            let src = self.resolve_reader_source(job_id, source).await?;
            return tokio::task::spawn_blocking(move || {
                crate::reader::resolve_original_pages(src.as_path(), &indexes, &cfg)
            })
            .await
            .map_err(|e| AppError::internal(format!("reader join: {e}")))?;
        }
        if let Some(id) = job_id.filter(|s| !s.is_empty()) {
            let m = self.load_manifest_clone(id).await?;
            return tokio::task::spawn_blocking(move || {
                crate::reader::resolve_pages(Some(&m), None, &indexes, &cfg)
            })
            .await
            .map_err(|e| AppError::internal(format!("reader join: {e}")))?;
        }
        let source = source
            .filter(|s| !s.is_empty())
            .ok_or_else(|| AppError::invalid("需要 jobId 或 source"))?;
        if let Some(id) = self.find_live_job_id_for_source(source).await {
            let m = self.load_manifest_clone(&id).await?;
            return tokio::task::spawn_blocking(move || {
                crate::reader::resolve_pages(Some(&m), None, &indexes, &cfg)
            })
            .await
            .map_err(|e| AppError::internal(format!("reader join: {e}")))?;
        }
        let src = PathBuf::from(source);
        tokio::task::spawn_blocking(move || {
            crate::reader::resolve_pages(None, Some(src.as_path()), &indexes, &cfg)
        })
        .await
        .map_err(|e| AppError::internal(format!("reader join: {e}")))?
    }

    pub(super) async fn load_manifest_clone(&self, job_id: &str) -> AppResult<JobManifest> {
        validate_job_id(job_id)?;
        if let Some(live) = self.jobs.read().await.get(job_id) {
            return Ok(live.manifest.read().await.clone());
        }
        JobManifest::load(&self.cfg.jobs_dir().join(job_id))
    }

    async fn find_live_job_id_for_source(&self, source: &str) -> Option<String> {
        let want = super::source_key(Path::new(source));
        self.live_id_for_source(&want).await
    }

    async fn find_job_id_for_source(&self, source: &str) -> Option<String> {
        let want = super::source_key(Path::new(source));
        let live_ids: HashSet<String> = {
            let map = self.jobs.read().await;
            for (id, live) in map.iter() {
                if super::source_key(&live.source) == want {
                    return Some(id.clone());
                }
            }
            map.keys().cloned().collect()
        };
        let jobs_dir = self.cfg.jobs_dir();
        let source_owned = source.to_string();
        tokio::task::spawn_blocking(move || {
            find_disk_job_id_for_source(&jobs_dir, &live_ids, &source_owned, &want)
        })
        .await
        .ok()
        .flatten()
    }
}

#[derive(serde::Deserialize)]
struct ManifestSourceRef {
    #[serde(default)]
    job_id: String,
    source: ManifestSourcePathRef,
}

#[derive(serde::Deserialize)]
struct ManifestSourcePathRef {
    path: PathBuf,
}

fn find_disk_job_id_for_source(
    jobs_dir: &Path,
    live_ids: &HashSet<String>,
    source_raw: &str,
    want_key: &str,
) -> Option<String> {
    let rd = std::fs::read_dir(jobs_dir).ok()?;
    let mut dirs: Vec<(String, PathBuf)> = rd
        .flatten()
        .filter_map(|e| {
            let id = e.file_name().to_string_lossy().into_owned();
            let p = e.path();
            if live_ids.contains(&id) || !p.is_dir() {
                return None;
            }
            Some((id, p))
        })
        .collect();
    // Match list_jobs ordering: descending job_id, stop at first matching manifest.
    dirs.sort_by(|a, b| b.0.cmp(&a.0));
    for (id, dir) in dirs {
        let manifest_path = JobManifest::manifest_path(&dir);
        let Ok(data) = std::fs::read(&manifest_path) else {
            continue;
        };
        let Ok(meta) = serde_json::from_slice::<ManifestSourceRef>(&data) else {
            continue;
        };
        if super::source_key(&meta.source.path) == want_key
            || meta.source.path.to_string_lossy() == source_raw
        {
            return Some(if meta.job_id.is_empty() {
                id
            } else {
                meta.job_id
            });
        }
    }
    None
}
