//! On-demand single-page enhance for the reader, with a bounded disk cache.

use crate::config::AppConfig;
use crate::error::{AppError, AppResult};
use crate::pipeline::GpuLock;
use crate::preview::{options_from_dto, EnhanceOptionsDto};
use crate::reader::{source_cache_key_cached, ReaderPageFile};
use comic_engines::{EnhanceBatchRequest, UpscaleEngine};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::SystemTime;
use tokio::sync::Notify;
use tokio_util::sync::CancellationToken;
use uuid::Uuid;

/// Soft cap for the reader enhance cache (oldest files evicted first).
pub const MAX_CACHE_BYTES: u64 = 2 * 1024 * 1024 * 1024;
/// Extra safety: do not keep more than this many enhanced pages.
pub const MAX_CACHE_FILES: usize = 400;

/// 在途增强按缓存键分开。清一本书只拦住那本书的新任务，并等它自己的计数归零。
/// 全局计数留给「清空整组」。Notify 必须先 enable 再读计数，否则最后一次退出的
/// 通知会丢，等待方睡到超时。
static TOTAL_INFLIGHT: AtomicUsize = AtomicUsize::new(0);
static GLOBAL_CLEARING: AtomicBool = AtomicBool::new(false);
static GLOBAL_IDLE: Notify = Notify::const_new();
static GLOBAL_RESUME: Notify = Notify::const_new();

struct GateState {
    inflight: AtomicUsize,
    clearing: AtomicBool,
    idle: Notify,
    resume: Notify,
}

fn gates() -> &'static Mutex<HashMap<String, Arc<GateState>>> {
    static G: OnceLock<Mutex<HashMap<String, Arc<GateState>>>> = OnceLock::new();
    G.get_or_init(|| Mutex::new(HashMap::new()))
}

fn gate_for(key: &str) -> Arc<GateState> {
    let mut map = gates().lock().unwrap_or_else(|e| e.into_inner());
    map.entry(key.to_string())
        .or_insert_with(|| {
            Arc::new(GateState {
                inflight: AtomicUsize::new(0),
                clearing: AtomicBool::new(false),
                idle: Notify::new(),
                resume: Notify::new(),
            })
        })
        .clone()
}

fn release_inflight(gate: &GateState) {
    if gate.inflight.fetch_sub(1, Ordering::SeqCst) == 1 {
        gate.idle.notify_waiters();
    }
    if TOTAL_INFLIGHT.fetch_sub(1, Ordering::SeqCst) == 1 {
        GLOBAL_IDLE.notify_waiters();
    }
}

struct EnhanceInflight {
    gate: Arc<GateState>,
}

impl Drop for EnhanceInflight {
    fn drop(&mut self) {
        release_inflight(&self.gate);
    }
}

/// 清缓存期间新的增强进不来。`global` 拦住所有键；否则只拦住 `keys`。
pub(crate) struct EnhanceClearGuard {
    keys: Vec<Arc<GateState>>,
    global: bool,
}

impl Drop for EnhanceClearGuard {
    fn drop(&mut self) {
        if self.global {
            GLOBAL_CLEARING.store(false, Ordering::SeqCst);
            GLOBAL_RESUME.notify_waiters();
        }
        for gate in &self.keys {
            gate.clearing.store(false, Ordering::SeqCst);
            gate.resume.notify_waiters();
        }
    }
}

pub(crate) fn begin_clear_all() -> EnhanceClearGuard {
    GLOBAL_CLEARING.store(true, Ordering::SeqCst);
    EnhanceClearGuard {
        keys: Vec::new(),
        global: true,
    }
}

pub(crate) fn begin_clear_keys(keys: &[String]) -> EnhanceClearGuard {
    let keys: Vec<Arc<GateState>> = keys.iter().map(|k| gate_for(k)).collect();
    for gate in &keys {
        gate.clearing.store(true, Ordering::SeqCst);
    }
    EnhanceClearGuard {
        keys,
        global: false,
    }
}

async fn enter_enhance(key: &str) -> EnhanceInflight {
    let gate = gate_for(key);
    loop {
        let ready = {
            let global_resume = GLOBAL_RESUME.notified();
            let key_resume = gate.resume.notified();
            tokio::pin!(global_resume);
            tokio::pin!(key_resume);
            global_resume.as_mut().enable();
            key_resume.as_mut().enable();
            if !GLOBAL_CLEARING.load(Ordering::SeqCst) && !gate.clearing.load(Ordering::SeqCst) {
                TOTAL_INFLIGHT.fetch_add(1, Ordering::SeqCst);
                gate.inflight.fetch_add(1, Ordering::SeqCst);
                if GLOBAL_CLEARING.load(Ordering::SeqCst) || gate.clearing.load(Ordering::SeqCst) {
                    release_inflight(&gate);
                    false
                } else {
                    true
                }
            } else {
                tokio::select! {
                    _ = global_resume => {}
                    _ = key_resume => {}
                }
                false
            }
        };
        if ready {
            return EnhanceInflight { gate };
        }
    }
}

async fn wait_counter(
    counter: &AtomicUsize,
    idle: &Notify,
    deadline: tokio::time::Instant,
) -> bool {
    loop {
        let notified = idle.notified();
        tokio::pin!(notified);
        notified.as_mut().enable();
        if counter.load(Ordering::SeqCst) == 0 {
            return true;
        }
        if tokio::time::Instant::now() >= deadline {
            return false;
        }
        tokio::select! {
            _ = notified => {}
            _ = tokio::time::sleep_until(deadline) => return false,
        }
    }
}

pub(crate) async fn wait_paused(guard: &EnhanceClearGuard, timeout: std::time::Duration) -> bool {
    let deadline = tokio::time::Instant::now() + timeout;
    if guard.global {
        return wait_counter(&TOTAL_INFLIGHT, &GLOBAL_IDLE, deadline).await;
    }
    for gate in &guard.keys {
        if !wait_counter(&gate.inflight, &gate.idle, deadline).await {
            return false;
        }
    }
    true
}

/// 等待全部在途增强退出。不设置清理标志，只给还在用旧调用点的地方。
pub async fn wait_reader_enhance_idle(timeout: std::time::Duration) -> bool {
    let deadline = tokio::time::Instant::now() + timeout;
    wait_counter(&TOTAL_INFLIGHT, &GLOBAL_IDLE, deadline).await
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EnhanceCacheStats {
    pub bytes: u64,
    pub files: u32,
    pub max_bytes: u64,
    pub max_files: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EnhanceCacheClearResult {
    pub removed: u32,
    pub bytes_freed: u64,
}

pub fn cache_signature(options: Option<&EnhanceOptionsDto>) -> AppResult<String> {
    let mut opts = options_from_dto(options.cloned())?;
    let engine_kind = crate::job::parse_engine_kind(
        options
            .and_then(|o| o.engine.as_deref())
            .unwrap_or("apisr-coreml"),
    )
    .unwrap_or(comic_engines::EngineKind::ApisrCoreMl);
    opts.engine = engine_kind;
    opts.normalize_realcugan();
    let engine = match engine_kind {
        comic_engines::EngineKind::RealEsrganCoreMl => "realesrgan-coreml",
        comic_engines::EngineKind::Waifu2xCoreMl => "waifu2x-coreml",
        comic_engines::EngineKind::AnimeVideoCoreMl => "animevideo-coreml",
        comic_engines::EngineKind::SpanCoreMl => "span-coreml",
        comic_engines::EngineKind::ApisrCoreMl => "apisr-coreml",
        comic_engines::EngineKind::MangaJanaiCoreMl => "mangajanai-coreml",
        comic_engines::EngineKind::RealCuganCoreMl => "realcugan-coreml",
        comic_engines::EngineKind::Waifu2x => "waifu2x-vulkan",
        comic_engines::EngineKind::RealCugan => "realcugan-vulkan",
    };
    let model = match engine {
        "realesrgan-coreml" => "anime-6b-4x-v2",
        "realcugan-coreml" => "se-2x-v2",
        "animevideo-coreml" => "v3-4x-fp16",
        "span-coreml" => "modernspan-2x-v2",
        "apisr-coreml" => {
            if opts.scale == comic_engines::ScaleFactor::X4 {
                "rrdb-4x-v1"
            } else {
                "rrdb-2x-v1"
            }
        }
        "mangajanai-coreml" => "v3detail-span-2x-v2",
        _ => "anime-2x-v4",
    };
    // 实际解析到的模型文件：请求 n3 而本机只有 n2 时回退推理，键必须反映
    // 真实模型，否则日后装上 n3 模型后旧缓存继续冒充
    let resolved_model = match engine {
        "realesrgan-coreml" => comic_engines::resolve_realesrgan_coreml_model(),
        "realcugan-coreml" => comic_engines::resolve_realcugan_coreml_model_for_noise(opts.noise),
        "animevideo-coreml" => comic_engines::resolve_animevideo_coreml_model(),
        "span-coreml" => comic_engines::resolve_span_coreml_model(),
        "apisr-coreml" => comic_engines::resolve_apisr_coreml_model_for_scale(opts.scale.as_u8())
            .or_else(comic_engines::resolve_apisr_coreml_model),
        "mangajanai-coreml" => comic_engines::resolve_mangajanai_coreml_model(),
        _ => comic_engines::resolve_waifu2x_coreml_model_for_noise(opts.noise),
    };
    let model_tag = resolved_model
        .as_deref()
        .and_then(|p| {
            p.file_name()
                .and_then(|n| n.to_str())
                .map(|n| n.to_string())
        })
        .unwrap_or_else(|| "missing".into());
    let mut h = crate::image_io::digest_bytes(model_tag.as_bytes());
    h.truncate(8);
    let tta = if opts.tta { "t" } else { "" };
    let hbw = if opts.hybrid_bw { "-hbw" } else { "" };
    let scale = opts.scale.as_u8();
    let cap = reader_input_cap_for_kind(engine_kind, opts.scale, opts.preset);
    Ok(format!(
        "{engine}-{model}-m{h}-s{scale}-n{}{tta}-c{cap}-t{READER_TILE}-j-b2{hbw}",
        opts.noise
    ))
}

/// Do not shrink typical scans before Waifu2x; 2× of 2560 still fits the cache.
pub const MAX_INPUT_SIDE: u32 = 2560;
/// 2× APISR RRDB reader cap: 1920px -> 3840px covers 4K/5K displays while halving tile count.
pub const APISR_2X_INPUT_SIDE: u32 = 1920;
/// 4× Real-ESRGAN: keep enough source pixels so balloon text stays readable.
/// 512 crushed 1920px pages and the net painted mushy glyphs.
pub const ESRGAN_INPUT_SIDE: u32 = 1024;

pub fn reader_input_cap(engine: &str) -> u32 {
    let kind =
        crate::job::parse_engine_kind(engine).unwrap_or(comic_engines::EngineKind::ApisrCoreMl);
    let scale = match kind {
        comic_engines::EngineKind::RealEsrganCoreMl
        | comic_engines::EngineKind::AnimeVideoCoreMl => comic_engines::ScaleFactor::X4,
        _ => comic_engines::ScaleFactor::X2,
    };
    crate::job::model_input_cap(kind, scale, comic_engines::QualityPreset::Balanced)
}
/// Explicit tile is faster than auto-0 on typical Apple / discrete GPUs.
const READER_TILE: u32 = 512;

pub fn cache_file_with_key(
    cfg: &AppConfig,
    source_key: &str,
    page_index: u32,
    sig: &str,
) -> PathBuf {
    cfg.reader_enhance_dir()
        .join(source_key)
        .join(sig)
        .join(format!("{page_index:04}.jpg"))
}

pub fn cache_file(cfg: &AppConfig, source: &Path, page_index: u32, sig: &str) -> PathBuf {
    cache_file_with_key(cfg, &source_cache_key_cached(source), page_index, sig)
}

fn touch_mtime(path: &Path) {
    let now = SystemTime::now();
    if let Ok(f) = std::fs::File::open(path) {
        let _ = f.set_modified(now);
    }
}

fn collect_cache_files(root: &Path) -> Vec<(PathBuf, SystemTime, u64)> {
    let mut out = Vec::new();
    let Ok(walk) = std::fs::read_dir(root) else {
        return out;
    };
    let mut stack: Vec<PathBuf> = walk.filter_map(|e| e.ok().map(|e| e.path())).collect();
    while let Some(p) = stack.pop() {
        if p.is_dir() {
            let name = p.file_name().and_then(|n| n.to_str()).unwrap_or("");
            if name == ".batch" || name == ".scratch" {
                continue;
            }
            if let Ok(rd) = std::fs::read_dir(&p) {
                stack.extend(rd.filter_map(|e| e.ok().map(|e| e.path())));
            }
            continue;
        }
        let ext = p
            .extension()
            .and_then(|e| e.to_str())
            .map(|e| e.to_ascii_lowercase());
        if !matches!(ext.as_deref(), Some("png" | "jpg" | "jpeg")) {
            continue;
        }
        let fname = p.file_name().and_then(|n| n.to_str()).unwrap_or("");
        if fname.contains(".in.") || fname.contains(".tmp.") {
            continue;
        }
        if let Ok(meta) = p.metadata() {
            out.push((
                p,
                meta.modified().unwrap_or(SystemTime::UNIX_EPOCH),
                meta.len(),
            ));
        }
    }
    out
}

fn prune_empty_dirs(root: &Path) {
    let Ok(rd) = std::fs::read_dir(root) else {
        return;
    };
    for ent in rd.flatten() {
        let p = ent.path();
        if !p.is_dir() {
            continue;
        }
        prune_empty_dirs(&p);
        if std::fs::read_dir(&p)
            .map(|mut i| i.next().is_none())
            .unwrap_or(false)
        {
            let _ = std::fs::remove_dir(&p);
        }
    }
}

fn schedule_evict_cache(cfg: &AppConfig) {
    static BUSY: AtomicBool = AtomicBool::new(false);
    if BUSY
        .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
        .is_err()
    {
        return;
    }
    let cfg = cfg.clone();
    let spawn = std::thread::Builder::new()
        .name("reader-enhance-evict".into())
        .spawn(move || {
            let _ = evict_cache(&cfg, MAX_CACHE_BYTES, MAX_CACHE_FILES);
            BUSY.store(false, Ordering::SeqCst);
        });
    if spawn.is_err() {
        BUSY.store(false, Ordering::SeqCst);
    }
}

const STALE_TEMP_MAX_AGE: std::time::Duration = std::time::Duration::from_secs(600);

fn prune_stale_temp_dirs(root: &Path, max_age: std::time::Duration) {
    let now = SystemTime::now();
    for leaf in [".batch", ".scratch"] {
        let dir = root.join(leaf);
        let Ok(rd) = std::fs::read_dir(&dir) else {
            continue;
        };
        for ent in rd.flatten() {
            let p = ent.path();
            let Ok(meta) = std::fs::symlink_metadata(&p) else {
                continue;
            };
            let Ok(modified) = meta.modified() else {
                continue;
            };
            let Ok(age) = now.duration_since(modified) else {
                continue;
            };
            if age >= max_age {
                if meta.file_type().is_dir() {
                    let _ = std::fs::remove_dir_all(&p);
                } else {
                    let _ = std::fs::remove_file(&p);
                }
            }
        }
    }
}

/// Evict oldest cache files until under the given caps.
pub fn evict_cache(cfg: &AppConfig, max_bytes: u64, max_files: usize) -> AppResult<()> {
    let root = cfg.reader_enhance_dir();
    if !root.is_dir() {
        return Ok(());
    }
    prune_stale_temp_dirs(&root, STALE_TEMP_MAX_AGE);
    let mut files = collect_cache_files(&root);
    let mut total: u64 = files.iter().map(|f| f.2).sum();
    if files.len() <= max_files && total <= max_bytes {
        return Ok(());
    }
    files.sort_by_key(|f| f.1);
    let mut count = files.len();
    for (path, _, len) in files {
        if count <= max_files && total <= max_bytes {
            break;
        }
        if std::fs::remove_file(&path).is_ok() {
            total = total.saturating_sub(len);
            count = count.saturating_sub(1);
        }
    }
    prune_empty_dirs(&root);
    Ok(())
}

/// 与 `cache_stats` 同一套过滤：只数已经落地的图片，临时文件和中间目录不算。
pub(crate) fn weigh_cache_dir(dir: &Path) -> (SystemTime, u64, u64) {
    let files = collect_cache_files(dir);
    let mut newest = SystemTime::UNIX_EPOCH;
    let mut bytes = 0u64;
    for (_, modified, len) in &files {
        bytes = bytes.saturating_add(*len);
        if *modified > newest {
            newest = *modified;
        }
    }
    (newest, bytes, files.len() as u64)
}

pub fn cache_stats(cfg: &AppConfig) -> EnhanceCacheStats {
    let root = cfg.reader_enhance_dir();
    let files = if root.is_dir() {
        collect_cache_files(&root)
    } else {
        Vec::new()
    };
    EnhanceCacheStats {
        bytes: files.iter().map(|f| f.2).sum(),
        files: files.len() as u32,
        max_bytes: MAX_CACHE_BYTES,
        max_files: MAX_CACHE_FILES as u32,
    }
}

pub fn clear_cache(cfg: &AppConfig) -> AppResult<EnhanceCacheClearResult> {
    let root = cfg.reader_enhance_dir();
    if !root.is_dir() {
        return Ok(EnhanceCacheClearResult {
            removed: 0,
            bytes_freed: 0,
        });
    }
    let files = collect_cache_files(&root);
    let bytes_freed = files.iter().map(|f| f.2).sum();
    let removed = files.len() as u32;
    let _ = std::fs::remove_dir_all(&root);
    let _ = std::fs::create_dir_all(&root);
    Ok(EnhanceCacheClearResult {
        removed,
        bytes_freed,
    })
}

pub fn lookup_pages(
    source: &Path,
    page_indexes: &[u32],
    options: Option<EnhanceOptionsDto>,
    cfg: &AppConfig,
) -> AppResult<Vec<ReaderPageFile>> {
    let sig = cache_signature(options.as_ref())?;
    let source_key = source_cache_key_cached(source);
    let mut out = Vec::new();
    let names = crate::reader::listed_pages_with_known_key(source, &source_key, cfg)
        .map(|(_, _, n)| n)
        .unwrap_or_default();
    for &i in page_indexes {
        let path = cache_file_with_key(cfg, &source_key, i, &sig);
        if cache_ready(&path) {
            touch_mtime(&path);
            let name = names
                .get(i as usize)
                .cloned()
                .unwrap_or_else(|| format!("page-{i}"));
            out.push(ReaderPageFile {
                index: i,
                name,
                kind: "enhanced".into(),
                path: path.display().to_string(),
            });
        }
    }
    Ok(out)
}

pub fn reader_input_cap_for_kind(
    engine: comic_engines::EngineKind,
    scale: comic_engines::ScaleFactor,
    preset: comic_engines::QualityPreset,
) -> u32 {
    crate::job::model_input_cap(engine, scale, preset)
}

fn reader_engine_params(opts: &crate::job::EnhanceOptions) -> comic_engines::EnhanceParams {
    let mut opts = opts.clone();
    opts.normalize_realcugan();
    let mut params = opts.to_engine_params();
    params.tta = false;
    params.output_format = Some("jpg".into());
    params.tile_size = Some(READER_TILE);
    params.jobs = Some("2:2:2".into());
    // Reader cache keeps the model-optimal cap. Export cap is whole-book only.
    params.output_max_side = None;
    params.input_max_side = Some(reader_input_cap_for_kind(
        params.engine,
        params.scale,
        params.preset,
    ));
    params.fast_cache_encode = true;
    params
}

fn image_max_side(path: &Path) -> AppResult<u32> {
    if let Ok((w, h)) = crate::image_io::image_dimensions(path) {
        return Ok(w.max(h));
    }
    let img = crate::image_io::load_image(path)?;
    Ok(img.width().max(img.height()))
}

fn pick_reader_scale(
    _max_side: u32,
    requested: comic_engines::ScaleFactor,
) -> comic_engines::ScaleFactor {
    // Real-CUGAN has no 1× weights (only up2x/up3x/up4x).
    if requested.as_u8() < 2 {
        comic_engines::ScaleFactor::X2
    } else {
        requested
    }
}

fn cache_ready(path: &Path) -> bool {
    path.is_file() && path.metadata().map(|m| m.len() > 128).unwrap_or(false)
}

fn passthrough_ext(path: &Path) -> Option<&'static str> {
    if let Ok(reader) = image::ImageReader::open(path).and_then(|r| r.with_guessed_format()) {
        return match reader.format() {
            Some(image::ImageFormat::Jpeg) => Some("jpg"),
            Some(image::ImageFormat::Png) => Some("png"),
            _ => None,
        };
    }
    match path
        .extension()
        .and_then(|e| e.to_str())
        .map(|e| e.to_ascii_lowercase())
        .as_deref()
    {
        Some("jpg") | Some("jpeg") => Some("jpg"),
        Some("png") => Some("png"),
        _ => None,
    }
}

/// Formats that in-process Core ML engines (`open_rgb_capped`) decode directly
/// without intermediate PNG transcoding.
fn coreml_passthrough_ext(path: &Path) -> Option<&'static str> {
    if let Ok(reader) = image::ImageReader::open(path).and_then(|r| r.with_guessed_format()) {
        return match reader.format() {
            Some(image::ImageFormat::Jpeg) => Some("jpg"),
            Some(image::ImageFormat::Png) => Some("png"),
            Some(image::ImageFormat::WebP) => Some("webp"),
            Some(image::ImageFormat::Gif) => Some("gif"),
            Some(image::ImageFormat::Bmp) => Some("bmp"),
            _ => None,
        };
    }
    match path
        .extension()
        .and_then(|e| e.to_str())
        .map(|e| e.to_ascii_lowercase())
        .as_deref()
    {
        Some("jpg") | Some("jpeg") => Some("jpg"),
        Some("png") => Some("png"),
        Some("webp") => Some("webp"),
        Some("gif") => Some("gif"),
        Some("bmp") => Some("bmp"),
        _ => None,
    }
}

fn write_engine_input(original: &Path, dest: &Path, cap: u32) -> AppResult<()> {
    if let Some(parent) = dest.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let img = crate::image_io::prepare_for_engine(crate::image_io::load_image(original)?);
    let img = if img.width().max(img.height()) > cap {
        comic_engines::resize_dynamic_lanczos3(&img, cap, cap)
    } else {
        img
    };
    crate::image_io::write_engine_png(&img, dest)
}

fn link_or_copy(src: &Path, dest: &Path) -> AppResult<()> {
    if let Some(parent) = dest.parent() {
        std::fs::create_dir_all(parent)?;
    }
    if dest.exists() {
        let _ = std::fs::remove_file(dest);
    }
    std::fs::hard_link(src, dest).or_else(|_| std::fs::copy(src, dest).map(|_| ()))?;
    Ok(())
}

type StagedGroups = std::collections::BTreeMap<u8, Vec<(u32, String, PathBuf)>>;

fn stage_reader_batch(
    missing: Vec<(u32, String, PathBuf, PathBuf)>,
    batch_root: PathBuf,
    engine: comic_engines::EngineKind,
    requested: comic_engines::ScaleFactor,
    preset: comic_engines::QualityPreset,
) -> AppResult<StagedGroups> {
    let cap = reader_input_cap_for_kind(engine, requested, preset);
    let mut groups = StagedGroups::new();
    for (i, name, original, dest) in missing {
        let stem = format!("{i:04}");
        match prepare_reader_input(
            &original,
            &batch_root.join("prep"),
            &stem,
            engine,
            requested,
            cap,
        ) {
            Ok((prepared, owned, scale)) => {
                let batch_in = batch_root.join(format!("in-s{}", scale.as_u8()));
                let ext = if engine.is_in_process_coreml() {
                    coreml_passthrough_ext(&prepared)
                } else {
                    passthrough_ext(&prepared)
                }
                .unwrap_or("jpg");
                let staged = batch_in.join(format!("{stem}.{ext}"));
                let staged_ok = if owned {
                    if let Some(parent) = staged.parent() {
                        let _ = std::fs::create_dir_all(parent);
                    }
                    std::fs::rename(&prepared, &staged)
                        .or_else(|_| {
                            std::fs::copy(&prepared, &staged).map(|_| {
                                let _ = std::fs::remove_file(&prepared);
                            })
                        })
                        .map_err(AppError::from)
                } else {
                    link_or_copy(&prepared, &staged)
                };
                if let Err(e) = staged_ok {
                    let _ = std::fs::remove_dir_all(&batch_root);
                    return Err(e);
                }
                groups
                    .entry(scale.as_u8())
                    .or_default()
                    .push((i, name, dest));
            }
            Err(e) => {
                let _ = std::fs::remove_dir_all(&batch_root);
                return Err(e);
            }
        }
    }
    Ok(groups)
}

/// Prefer the original file when it is already small enough; for in-process Core ML
/// engines, pass native formats (JPEG/PNG/WebP/GIF/BMP) directly so `open_rgb_capped`
/// handles decode + resize in its overlapped background thread without temp PNG I/O.
fn prepare_reader_input(
    original: &Path,
    scratch: &Path,
    stem: &str,
    engine: comic_engines::EngineKind,
    requested: comic_engines::ScaleFactor,
    cap: u32,
) -> AppResult<(PathBuf, bool, comic_engines::ScaleFactor)> {
    if engine.is_in_process_coreml() && coreml_passthrough_ext(original).is_some() {
        return Ok((
            original.to_path_buf(),
            false,
            pick_reader_scale(0, requested),
        ));
    }
    let max_side = image_max_side(original)?;
    let scale = pick_reader_scale(max_side, requested);
    if max_side <= cap {
        if passthrough_ext(original).is_some() {
            return Ok((original.to_path_buf(), false, scale));
        }
        let dest = scratch.join(format!("{stem}-in.png"));
        let img = crate::image_io::prepare_for_engine(crate::image_io::load_image(original)?);
        crate::image_io::write_engine_png(&img, &dest)?;
        return Ok((dest, true, scale));
    }
    let dest = scratch.join(format!("{stem}-in.png"));
    write_engine_input(original, &dest, cap)?;
    Ok((dest, true, scale))
}

fn harvest_output(dir: &Path, stem: &str) -> Option<PathBuf> {
    for ext in ["jpg", "jpeg", "png", "webp"] {
        let p = dir.join(format!("{stem}.{ext}"));
        if p.is_file() {
            return Some(p);
        }
    }
    None
}

fn install_cache(tmp: &Path, dest: &Path) -> AppResult<()> {
    if let Some(parent) = dest.parent() {
        std::fs::create_dir_all(parent)?;
    }
    std::fs::rename(tmp, dest).or_else(|_| {
        std::fs::copy(tmp, dest).map(|_| {
            let _ = std::fs::remove_file(tmp);
        })
    })?;
    Ok(())
}

/// Unique scratch files so concurrent jobs for the same page cannot delete each other's input.
async fn enhance_one_page(
    engine: Arc<dyn UpscaleEngine>,
    gpu: GpuLock,
    original: &Path,
    dest: &Path,
    params: comic_engines::EnhanceParams,
    cancel: CancellationToken,
    cfg: &AppConfig,
) -> AppResult<()> {
    if cache_ready(dest) {
        return Ok(());
    }
    if dest.is_file() {
        let _ = std::fs::remove_file(dest);
    }
    let scratch = cfg.reader_enhance_dir().join(".scratch");
    std::fs::create_dir_all(&scratch)?;
    let id = Uuid::new_v4();
    let id_s = id.to_string();
    let cap = reader_input_cap_for_kind(params.engine, params.scale, params.preset);
    let original_buf = original.to_path_buf();
    let scratch_buf = scratch.clone();
    let stem = id_s.clone();
    let req_scale = params.scale;
    let engine_kind = params.engine;
    let (prepared, owned_in, scale) = tokio::task::spawn_blocking(move || {
        prepare_reader_input(
            &original_buf,
            &scratch_buf,
            &stem,
            engine_kind,
            req_scale,
            cap,
        )
    })
    .await
    .map_err(|e| AppError::internal(format!("prepare join: {e}")))??;
    let mut params = params;
    params.scale = scale;
    let tmp = scratch.join(format!("{id}-out.jpg"));

    let cleanup = || {
        if owned_in {
            let _ = std::fs::remove_file(&prepared);
        }
        let _ = std::fs::remove_file(&tmp);
    };

    if cache_ready(dest) {
        cleanup();
        return Ok(());
    }
    if cancel.is_cancelled() {
        cleanup();
        return Err(AppError::cancelled());
    }

    // GPU 锁等待可取消：整本增强占锁期间，阅读器取消应立即返回而非干等
    let _guard = tokio::select! {
        guard = gpu.lock() => guard,
        _ = cancel.cancelled() => {
            cleanup();
            return Err(AppError::cancelled());
        }
    };
    if cache_ready(dest) {
        drop(_guard);
        cleanup();
        return Ok(());
    }
    if cancel.is_cancelled() {
        drop(_guard);
        cleanup();
        return Err(AppError::cancelled());
    }
    if !prepared.is_file() {
        drop(_guard);
        cleanup();
        return Err(AppError::invalid(format!(
            "输入图不存在: {}",
            prepared.display()
        )));
    }

    let run = engine
        .enhance_batch(
            EnhanceBatchRequest::SingleFile {
                input: prepared.clone(),
                output: tmp.clone(),
                params,
            },
            cancel,
        )
        .await;
    drop(_guard);
    if owned_in {
        let _ = std::fs::remove_file(&prepared);
    }
    run?;
    if !tmp.is_file() {
        cleanup();
        return Err(AppError::internal("增强输出未生成"));
    }
    install_cache(&tmp, dest)?;
    if !cache_ready(dest) {
        let _ = std::fs::remove_file(dest);
        return Err(AppError::internal("增强结果无效"));
    }
    schedule_evict_cache(cfg);
    Ok(())
}

/// Enhance pages: cache hit returns immediately; misses share one engine process when possible.
pub async fn enhance_pages(
    source: &Path,
    page_indexes: &[u32],
    options: Option<EnhanceOptionsDto>,
    engine: Arc<dyn UpscaleEngine>,
    gpu: GpuLock,
    cfg: &AppConfig,
    cancel: CancellationToken,
) -> AppResult<Vec<ReaderPageFile>> {
    let key = source_cache_key_cached(source);
    let _inflight = enter_enhance(&key).await;
    if page_indexes.is_empty() {
        return Err(AppError::invalid("需要至少一页"));
    }
    if cancel.is_cancelled() {
        return Err(AppError::cancelled());
    }
    let mut opts = options_from_dto(options.clone())?;
    opts.engine = crate::job::parse_engine_kind(
        options
            .as_ref()
            .and_then(|o| o.engine.as_deref())
            .unwrap_or("apisr-coreml"),
    )
    .unwrap_or(comic_engines::EngineKind::ApisrCoreMl);
    opts.normalize_realcugan();
    let params = reader_engine_params(&opts);
    let sig = cache_signature(options.as_ref())?;
    let source_buf = source.to_path_buf();
    let cfg_lookup = cfg.clone();
    let indexes = page_indexes.to_vec();
    let sig_lookup = sig.clone();
    let key_lookup = key.clone();
    let (mut out, mut missing) = tokio::task::spawn_blocking(move || -> AppResult<_> {
        let names =
            crate::reader::listed_pages_with_known_key(&source_buf, &key_lookup, &cfg_lookup)
                .map(|(_, _, n)| n)
                .unwrap_or_default();
        let mut out = Vec::with_capacity(indexes.len());
        let mut missing_targets: Vec<(u32, PathBuf)> = Vec::new();
        for i in indexes {
            let dest = cache_file_with_key(&cfg_lookup, &key_lookup, i, &sig_lookup);
            let name = names
                .get(i as usize)
                .cloned()
                .unwrap_or_else(|| format!("page-{i}"));
            if cache_ready(&dest) {
                touch_mtime(&dest);
                out.push(ReaderPageFile {
                    index: i,
                    name,
                    kind: "enhanced".into(),
                    path: dest.display().to_string(),
                });
                continue;
            }
            missing_targets.push((i, dest));
        }
        let mut missing: Vec<(u32, String, PathBuf, PathBuf)> =
            Vec::with_capacity(missing_targets.len());
        if !missing_targets.is_empty() {
            let missing_indexes: Vec<u32> = missing_targets.iter().map(|(i, _)| *i).collect();
            let resolved =
                crate::reader::resolve_original_pages(&source_buf, &missing_indexes, &cfg_lookup)?;
            for ((i, dest), page_file) in missing_targets.into_iter().zip(resolved) {
                missing.push((i, page_file.name, PathBuf::from(page_file.path), dest));
            }
        }
        Ok((out, missing))
    })
    .await
    .map_err(|e| AppError::internal(format!("reader lookup join: {e}")))??;

    if missing.is_empty() {
        return Ok(out);
    }
    if cancel.is_cancelled() {
        return if out.is_empty() {
            Err(AppError::cancelled())
        } else {
            Ok(out)
        };
    }

    if missing.len() == 1 {
        let (i, name, original, dest) = missing.remove(0);
        enhance_one_page(engine, gpu, &original, &dest, params, cancel, cfg).await?;
        out.push(ReaderPageFile {
            index: i,
            name,
            kind: "enhanced".into(),
            path: dest.display().to_string(),
        });
        return Ok(out);
    }

    // Group by adaptive scale so one process can share a model load.
    let batch_root = cfg
        .reader_enhance_dir()
        .join(".batch")
        .join(Uuid::new_v4().to_string());
    let batch_root_stage = batch_root.clone();
    let engine_kind = params.engine;
    let req_scale = params.scale;
    let preset = params.preset;
    let groups = tokio::task::spawn_blocking(move || {
        stage_reader_batch(missing, batch_root_stage, engine_kind, req_scale, preset)
    })
    .await
    .map_err(|e| AppError::internal(format!("stage join: {e}")))??;

    if cancel.is_cancelled() {
        let _ = std::fs::remove_dir_all(&batch_root);
        return if out.is_empty() {
            Err(AppError::cancelled())
        } else {
            Ok(out)
        };
    }

    let mut last_err: Option<AppError> = None;
    for (scale, pages) in groups {
        if cancel.is_cancelled() {
            break;
        }
        let mut p = params.clone();
        p.scale = match comic_engines::ScaleFactor::try_from_u8(scale) {
            Ok(s) => s,
            Err(e) => {
                last_err = Some(AppError::invalid(e));
                continue;
            }
        };
        let batch_in = batch_root.join(format!("in-s{scale}"));
        let batch_out = batch_root.join(format!("out-s{scale}"));
        if let Err(e) = std::fs::create_dir_all(&batch_out) {
            last_err = Some(e.into());
            continue;
        }
        // GPU 锁等待可取消：整本增强占锁期间，阅读器取消应立即返回而非干等
        let _guard = tokio::select! {
            guard = gpu.lock() => guard,
            _ = cancel.cancelled() => break,
        };
        if cancel.is_cancelled() {
            drop(_guard);
            break;
        }
        let result = engine
            .enhance_batch(
                EnhanceBatchRequest::Directory {
                    input_dir: batch_in,
                    output_dir: batch_out.clone(),
                    params: p,
                },
                cancel.clone(),
            )
            .await;
        drop(_guard);
        if let Err(e) = result {
            last_err = Some(e.into());
        }
        for (i, name, dest) in pages {
            let stem = format!("{i:04}");
            if let Some(found) = harvest_output(&batch_out, &stem) {
                if install_cache(&found, &dest).is_ok() && cache_ready(&dest) {
                    out.push(ReaderPageFile {
                        index: i,
                        name,
                        kind: "enhanced".into(),
                        path: dest.display().to_string(),
                    });
                } else {
                    let _ = std::fs::remove_file(&dest);
                }
            }
        }
    }
    let _ = std::fs::remove_dir_all(&batch_root);
    schedule_evict_cache(cfg);

    if out.is_empty() {
        return Err(last_err.unwrap_or_else(|| AppError::internal("增强输出未生成")));
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pipeline::new_gpu_lock;
    use comic_engines::MockEngine;
    use image::{ImageBuffer, Rgb};

    fn folder_with_pages(dir: &Path, n: u32) {
        std::fs::create_dir_all(dir).unwrap();
        for i in 0..n {
            let img: ImageBuffer<Rgb<u8>, Vec<u8>> =
                ImageBuffer::from_pixel(8, 6, Rgb([i as u8, 2, 3]));
            image::DynamicImage::ImageRgb8(img)
                .save(dir.join(format!("{i:04}.png")))
                .unwrap();
        }
    }

    fn test_cfg(tmp: &Path) -> AppConfig {
        let cfg = AppConfig {
            work_root: tmp.join("work"),
            ..Default::default()
        };
        cfg.ensure_dirs().unwrap();
        cfg
    }

    #[test]
    fn signature_defaults_to_apisr_coreml() {
        let a = cache_signature(None).unwrap();
        assert!(a.starts_with("apisr-coreml-"), "{a}");
        assert!(a.ends_with("-j-b2"), "{a}");
        let b = cache_signature(Some(&EnhanceOptionsDto {
            engine: Some("realesrgan-coreml".into()),
            ..Default::default()
        }))
        .unwrap();
        assert!(b.starts_with("realesrgan-coreml-"), "{b}");
        assert!(b.ends_with("-j-b2"), "{b}");
        assert_ne!(a, b);
        let remapped = cache_signature(Some(&EnhanceOptionsDto {
            engine: Some("realcugan".into()),
            ..Default::default()
        }))
        .unwrap();
        assert!(remapped.starts_with("realcugan-coreml-"), "{remapped}");
        let w2x = cache_signature(Some(&EnhanceOptionsDto {
            engine: Some("waifu2x".into()),
            ..Default::default()
        }))
        .unwrap();
        assert!(w2x.starts_with("waifu2x-coreml-"), "{w2x}");
        let cug = cache_signature(Some(&EnhanceOptionsDto {
            engine: Some("realcugan-coreml".into()),
            ..Default::default()
        }))
        .unwrap();
        assert!(cug.starts_with("realcugan-coreml-"), "{cug}");
        assert_eq!(
            a.split('-').take(2).collect::<Vec<_>>(),
            ["apisr", "coreml"]
        );
        assert_ne!(a, cug);
        assert_ne!(w2x, cug);
    }

    #[test]
    fn nextgen_signatures_and_caps_are_distinct() {
        let span = cache_signature(Some(&EnhanceOptionsDto {
            engine: Some("span".into()),
            scale: Some(4),
            noise_level: Some(2),
            ..Default::default()
        }))
        .unwrap();
        assert!(span.starts_with("span-coreml-"), "{span}");
        assert!(span.contains("-s2-n0-c2560-"), "{span}");
        assert!(span.ends_with("-j-b2"), "{span}");

        let mj = cache_signature(Some(&EnhanceOptionsDto {
            engine: Some("manga-janai".into()),
            scale: Some(4),
            noise_level: Some(2),
            ..Default::default()
        }))
        .unwrap();
        assert!(mj.starts_with("mangajanai-coreml-"), "{mj}");
        assert!(mj.contains("-s2-n0-c2560-"), "{mj}");
        let mj_fast = cache_signature(Some(&EnhanceOptionsDto {
            engine: Some("manga-janai".into()),
            preset: Some("fast".into()),
            ..Default::default()
        }))
        .unwrap();
        assert!(mj_fast.contains("-s2-n0-c1920-"), "{mj_fast}");

        let apisr_2x = cache_signature(Some(&EnhanceOptionsDto {
            engine: Some("apisr".into()),
            scale: Some(2),
            ..Default::default()
        }))
        .unwrap();
        let apisr_2x_fast = cache_signature(Some(&EnhanceOptionsDto {
            engine: Some("apisr".into()),
            scale: Some(2),
            preset: Some("fast".into()),
            ..Default::default()
        }))
        .unwrap();
        let apisr_2x_quality = cache_signature(Some(&EnhanceOptionsDto {
            engine: Some("apisr".into()),
            scale: Some(2),
            preset: Some("quality".into()),
            ..Default::default()
        }))
        .unwrap();
        let apisr_3x_clamped = cache_signature(Some(&EnhanceOptionsDto {
            engine: Some("apisr-coreml".into()),
            scale: Some(3),
            ..Default::default()
        }))
        .unwrap();
        let apisr_4x = cache_signature(Some(&EnhanceOptionsDto {
            engine: Some("apisr-coreml".into()),
            scale: Some(4),
            ..Default::default()
        }))
        .unwrap();
        let apisr_4x_fast = cache_signature(Some(&EnhanceOptionsDto {
            engine: Some("apisr-coreml".into()),
            scale: Some(4),
            preset: Some("fast".into()),
            ..Default::default()
        }))
        .unwrap();
        let apisr_4x_quality = cache_signature(Some(&EnhanceOptionsDto {
            engine: Some("apisr-coreml".into()),
            scale: Some(4),
            preset: Some("quality".into()),
            ..Default::default()
        }))
        .unwrap();
        assert!(apisr_2x.starts_with("apisr-coreml-"), "{apisr_2x}");
        assert!(apisr_2x.contains("-s2-n0-c1920-"), "{apisr_2x}");
        assert!(apisr_2x_fast.contains("-s2-n0-c1600-"), "{apisr_2x_fast}");
        assert!(
            apisr_2x_quality.contains("-s2-n0-c2560-"),
            "{apisr_2x_quality}"
        );
        assert_eq!(apisr_2x, apisr_3x_clamped);
        assert!(apisr_4x.starts_with("apisr-coreml-"), "{apisr_4x}");
        assert!(apisr_4x.contains("-s4-n0-c1024-"), "{apisr_4x}");
        assert!(apisr_4x_fast.contains("-s4-n0-c800-"), "{apisr_4x_fast}");
        assert!(
            apisr_4x_quality.contains("-s4-n0-c1600-"),
            "{apisr_4x_quality}"
        );
        assert_ne!(apisr_2x, apisr_4x);
        assert_ne!(span, mj);
        assert_ne!(span, apisr_2x);

        assert_eq!(
            reader_input_cap_for_kind(
                comic_engines::EngineKind::SpanCoreMl,
                comic_engines::ScaleFactor::X2,
                comic_engines::QualityPreset::Balanced
            ),
            MAX_INPUT_SIDE
        );
        assert_eq!(
            reader_input_cap_for_kind(
                comic_engines::EngineKind::MangaJanaiCoreMl,
                comic_engines::ScaleFactor::X2,
                comic_engines::QualityPreset::Balanced
            ),
            MAX_INPUT_SIDE
        );
        assert_eq!(
            reader_input_cap_for_kind(
                comic_engines::EngineKind::ApisrCoreMl,
                comic_engines::ScaleFactor::X2,
                comic_engines::QualityPreset::Balanced
            ),
            APISR_2X_INPUT_SIDE
        );
        assert_eq!(
            reader_input_cap_for_kind(
                comic_engines::EngineKind::ApisrCoreMl,
                comic_engines::ScaleFactor::X4,
                comic_engines::QualityPreset::Balanced
            ),
            ESRGAN_INPUT_SIDE
        );

        let mut opts_4x = crate::job::EnhanceOptions {
            engine: comic_engines::EngineKind::ApisrCoreMl,
            scale: comic_engines::ScaleFactor::X4,
            ..Default::default()
        };
        let p4 = reader_engine_params(&opts_4x);
        assert_eq!(p4.scale, comic_engines::ScaleFactor::X4);
        assert_eq!(p4.input_max_side, Some(ESRGAN_INPUT_SIDE));

        opts_4x.scale = comic_engines::ScaleFactor::X2;
        let p2 = reader_engine_params(&opts_4x);
        assert_eq!(p2.scale, comic_engines::ScaleFactor::X2);
        assert_eq!(p2.input_max_side, Some(APISR_2X_INPUT_SIDE));
    }

    #[test]
    fn hybrid_bw_appends_hbw_suffix_only_when_enabled() {
        let base = cache_signature(Some(&EnhanceOptionsDto {
            engine: Some("apisr-coreml".into()),
            scale: Some(2),
            ..Default::default()
        }))
        .unwrap();
        let off = cache_signature(Some(&EnhanceOptionsDto {
            engine: Some("apisr-coreml".into()),
            scale: Some(2),
            hybrid_bw: Some(false),
            ..Default::default()
        }))
        .unwrap();
        let on = cache_signature(Some(&EnhanceOptionsDto {
            engine: Some("apisr-coreml".into()),
            scale: Some(2),
            hybrid_bw: Some(true),
            ..Default::default()
        }))
        .unwrap();
        assert_eq!(base, off);
        assert!(base.ends_with("-j-b2"), "{base}");
        assert_eq!(on, format!("{base}-hbw"));
        assert!(on.ends_with("-j-b2-hbw"), "{on}");
    }

    #[test]
    fn evict_drops_oldest() {
        let tmp = tempfile::tempdir().unwrap();
        let cfg = test_cfg(tmp.path());
        let root = cfg.reader_enhance_dir();
        let dir = root.join("book").join("sig");
        std::fs::create_dir_all(&dir).unwrap();
        for i in 0..5u32 {
            let p = dir.join(format!("{i:04}.png"));
            std::fs::write(&p, vec![1u8; 64]).unwrap();
            let t = SystemTime::UNIX_EPOCH + std::time::Duration::from_secs(10 + i as u64);
            let f = std::fs::File::open(&p).unwrap();
            f.set_modified(t).unwrap();
        }
        evict_cache(&cfg, 64 * 3, 3).unwrap();
        let left = collect_cache_files(&root);
        assert_eq!(left.len(), 3);
    }

    #[tokio::test]
    async fn enhance_then_lookup_hits() {
        let tmp = tempfile::tempdir().unwrap();
        let src = tmp.path().join("pages");
        folder_with_pages(&src, 2);
        let cfg = test_cfg(tmp.path());
        let engine: Arc<dyn UpscaleEngine> = Arc::new(MockEngine { delay_ms: 0 });
        let gpu = new_gpu_lock();
        let opts = Some(EnhanceOptionsDto {
            engine: Some("realcugan".into()),
            scale: Some(2),
            ..Default::default()
        });
        let first = enhance_pages(
            &src,
            &[0, 1],
            opts.clone(),
            engine.clone(),
            gpu.clone(),
            &cfg,
            CancellationToken::new(),
        )
        .await
        .unwrap();
        assert_eq!(first.len(), 2);
        assert!(first.iter().all(|p| p.kind == "enhanced"));
        for p in &first {
            assert!(PathBuf::from(&p.path).is_file());
        }
        let hit = lookup_pages(&src, &[0, 1], opts.clone(), &cfg).unwrap();
        assert_eq!(hit.len(), 2);
        let again = enhance_pages(
            &src,
            &[0],
            opts,
            engine,
            gpu,
            &cfg,
            CancellationToken::new(),
        )
        .await
        .unwrap();
        assert_eq!(again[0].path, first[0].path);
        let stats = cache_stats(&cfg);
        assert_eq!(stats.files, 2);
        let cleared = clear_cache(&cfg).unwrap();
        assert_eq!(cleared.removed, 2);
        assert!(lookup_pages(&src, &[0], None, &cfg).unwrap().is_empty());
    }

    #[test]
    fn coreml_reader_input_passes_through_webp_and_oversized_jpg() {
        let tmp = tempfile::tempdir().unwrap();
        let scratch = tmp.path().join("scratch");
        std::fs::create_dir_all(&scratch).unwrap();

        let webp_path = tmp.path().join("page.webp");
        image::DynamicImage::new_rgb8(64, 64)
            .save_with_format(&webp_path, image::ImageFormat::WebP)
            .unwrap();
        let (prep_webp, owned_webp, _) = prepare_reader_input(
            &webp_path,
            &scratch,
            "0000",
            comic_engines::EngineKind::RealCuganCoreMl,
            comic_engines::ScaleFactor::X2,
            MAX_INPUT_SIDE,
        )
        .unwrap();
        assert_eq!(prep_webp, webp_path);
        assert!(!owned_webp);
        assert!(!scratch.join("0000-in.png").exists());

        let big_jpg = tmp.path().join("big.jpg");
        image::DynamicImage::new_rgb8(1200, 900)
            .save_with_format(&big_jpg, image::ImageFormat::Jpeg)
            .unwrap();
        let (prep_jpg, owned_jpg, _) = prepare_reader_input(
            &big_jpg,
            &scratch,
            "0001",
            comic_engines::EngineKind::RealEsrganCoreMl,
            comic_engines::ScaleFactor::X4,
            ESRGAN_INPUT_SIDE,
        )
        .unwrap();
        assert_eq!(prep_jpg, big_jpg);
        assert!(!owned_jpg);
        assert!(!scratch.join("0001-in.png").exists());
    }

    #[test]
    fn cache_file_with_key_matches_cache_file() {
        let tmp = tempfile::tempdir().unwrap();
        let src = tmp.path().join("manga");
        std::fs::create_dir_all(&src).unwrap();
        std::fs::write(src.join("001.png"), b"x").unwrap();
        let cfg = AppConfig {
            work_root: tmp.path().join("work"),
            ..Default::default()
        };
        let key = crate::reader::source_cache_key(&src);
        assert_eq!(
            cache_file_with_key(&cfg, &key, 42, "sig"),
            cache_file(&cfg, &src, 42, "sig")
        );
    }

    #[test]
    fn prune_stale_temp_dirs_removes_only_expired_entries() {
        let tmp = tempfile::tempdir().unwrap();
        let cfg = AppConfig {
            work_root: tmp.path().join("work"),
            ..Default::default()
        };
        let root = cfg.reader_enhance_dir();
        let batch_old = root.join(".batch").join("old-job");
        let scratch_old = root.join(".scratch").join("old-file.png");
        let fresh_dir = root.join(".batch").join("active-job");
        std::fs::create_dir_all(&batch_old).unwrap();
        std::fs::write(batch_old.join("item.png"), b"stale").unwrap();
        std::fs::create_dir_all(scratch_old.parent().unwrap()).unwrap();
        std::fs::write(&scratch_old, b"stale").unwrap();
        std::fs::create_dir_all(&fresh_dir).unwrap();
        std::fs::write(fresh_dir.join("live.png"), b"fresh").unwrap();

        std::thread::sleep(std::time::Duration::from_millis(40));
        // 先只把 max_age 设为 25ms，再新建活跃目录做对比
        let fresh2 = root.join(".scratch").join("fresh-now.png");
        std::fs::write(&fresh2, b"now").unwrap();
        prune_stale_temp_dirs(&root, std::time::Duration::from_millis(25));

        assert!(!batch_old.exists());
        assert!(!scratch_old.exists());
        assert!(fresh2.exists());
    }
}
