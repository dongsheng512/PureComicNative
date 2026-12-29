//! Shared Core ML batch runner, single-open image loader, and background encode overlapping.

use crate::{
    check_hard_dimensions, EngineAvailability, EngineError, EnhanceBatchRequest,
    EnhanceBatchResult, EnhanceParams, QualityPreset,
};

#[derive(Debug, Clone, Copy)]
pub(crate) struct InferContext {
    pub src_gray: bool,
    pub blend: bool,
}
use image::{DynamicImage, ImageDecoder, RgbImage};
use std::collections::VecDeque;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, LazyLock};
use std::time::{Duration, Instant};
use tokio::sync::{OwnedRwLockReadGuard, RwLock};
use tokio_util::sync::CancellationToken;
use tracing::{info, warn};

#[cfg(target_os = "macos")]
unsafe extern "C" {
    fn comic_coreml_reclaim_memory();
}

pub(crate) fn reclaim_memory() {
    #[cfg(target_os = "macos")]
    unsafe {
        comic_coreml_reclaim_memory();
    }
}

static IDLE_UNLOAD_EPOCH: AtomicU64 = AtomicU64::new(0);
static COREML_ACTIVITY_LOCK: LazyLock<Arc<RwLock<()>>> =
    LazyLock::new(|| Arc::new(RwLock::new(())));
const IDLE_UNLOAD_DELAY: Duration = Duration::from_secs(180);

pub(crate) fn bump_idle_unload_epoch() -> u64 {
    IDLE_UNLOAD_EPOCH.fetch_add(1, Ordering::AcqRel) + 1
}

pub(crate) async fn acquire_activity_guard() -> OwnedRwLockReadGuard<()> {
    COREML_ACTIVITY_LOCK.clone().read_owned().await
}

async fn try_idle_unload_with(
    epoch: &AtomicU64,
    lock: &Arc<RwLock<()>>,
    token: u64,
    unload: impl FnOnce() + Send + 'static,
) -> bool {
    if epoch.load(Ordering::Acquire) != token {
        return false;
    }
    let Ok(unload_guard) = lock.clone().try_write_owned() else {
        return false;
    };
    if epoch.load(Ordering::Acquire) != token {
        return false;
    }
    tokio::task::spawn_blocking(move || {
        let _hold = unload_guard;
        unload();
    })
    .await
    .is_ok()
}

fn schedule_idle_unload() {
    let token = bump_idle_unload_epoch();
    if let Ok(handle) = tokio::runtime::Handle::try_current() {
        handle.spawn(async move {
            tokio::time::sleep(IDLE_UNLOAD_DELAY).await;
            let _ = try_idle_unload_with(
                &IDLE_UNLOAD_EPOCH,
                &COREML_ACTIVITY_LOCK,
                token,
                crate::unload_all_coreml_models,
            )
            .await;
        });
    }
}

/// Single-open RGB image loader with hard dimension guardrails and input long-side cap.
///
/// Opens the file once, checks header dimensions via `ImageDecoder::dimensions()`
/// before allocating the decoded pixel buffer, and downscales with Lanczos3 if
/// the long side exceeds `input_cap`.
pub(crate) fn open_rgb_capped(input: &Path, input_cap: u32) -> Result<RgbImage, EngineError> {
    let reader = image::ImageReader::open(input)
        .map_err(|e| EngineError::Image(e.to_string()))?
        .with_guessed_format()
        .map_err(|e| EngineError::Image(e.to_string()))?;
    let decoder = reader
        .into_decoder()
        .map_err(|e| EngineError::Image(e.to_string()))?;
    let (w, h) = decoder.dimensions();
    check_hard_dimensions(w, h)?;
    let dynimg =
        DynamicImage::from_decoder(decoder).map_err(|e| EngineError::Image(e.to_string()))?;
    let dynimg = if dynimg.width().max(dynimg.height()) > input_cap {
        crate::resize::resize_dynamic_lanczos3(&dynimg, input_cap, input_cap)
    } else {
        dynimg
    };
    if dynimg.color().has_alpha() {
        let rgba = dynimg.into_rgba8();
        let (rw, rh) = rgba.dimensions();
        let mut rgb = RgbImage::new(rw, rh);
        for (dst, src) in rgb
            .as_mut()
            .as_chunks_mut::<3>()
            .0
            .iter_mut()
            .zip(rgba.as_raw().as_chunks::<4>().0.iter())
        {
            let a = src[3] as u32;
            if a == 255 {
                dst[0] = src[0];
                dst[1] = src[1];
                dst[2] = src[2];
            } else if a == 0 {
                dst[0] = 255;
                dst[1] = 255;
                dst[2] = 255;
            } else {
                let inv = 255 - a;
                dst[0] = ((src[0] as u32 * a + 255 * inv) / 255) as u8;
                dst[1] = ((src[1] as u32 * a + 255 * inv) / 255) as u8;
                dst[2] = ((src[2] as u32 * a + 255 * inv) / 255) as u8;
            }
        }
        Ok(rgb)
    } else {
        Ok(dynimg.into_rgb8())
    }
}

pub(crate) fn wants_png(params: &EnhanceParams) -> bool {
    !matches!(params.output_format.as_deref(), Some("jpg") | Some("jpeg"))
}

pub(crate) fn jpeg_quality_of(params: &EnhanceParams, default_q: u8) -> u8 {
    params.jpeg_quality.unwrap_or(default_q).clamp(1, 100)
}

pub(crate) fn model_availability(path: &Path) -> EngineAvailability {
    if !(path.is_file() || path.is_dir()) {
        return EngineAvailability::MissingBinary;
    }
    match crate::paths::verify_optional_model_pin(path) {
        Ok(()) => EngineAvailability::Ready,
        Err(msg) => EngineAvailability::Unavailable(msg),
    }
}

pub(crate) fn write_output(
    cropped: &RgbImage,
    output: &Path,
    png: bool,
    quality: u8,
    max_side: u32,
    fast_cache: bool,
    force_gray: Option<bool>,
) -> Result<(), EngineError> {
    if let Some(parent) = output.parent() {
        std::fs::create_dir_all(parent).map_err(|e| EngineError::Io(e.to_string()))?;
    }
    let fitted = crate::jpeg_encode::fit_long_side(cropped, max_side);
    if png {
        fitted
            .save_with_format(output, image::ImageFormat::Png)
            .map_err(|e| EngineError::Image(e.to_string()))?;
    } else if fast_cache {
        crate::jpeg_encode::write_fast_cache_jpeg_with_gray(output, &fitted, quality, force_gray)?;
    } else {
        crate::jpeg_encode::write_comic_jpeg_with_gray(output, &fitted, quality, force_gray)?;
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn run_single_file<F>(
    label: &'static str,
    input: &Path,
    output: &Path,
    input_cap: u32,
    png: bool,
    quality: u8,
    max_side: u32,
    fast_cache: bool,
    blend: bool,
    cancel: &CancellationToken,
    infer: F,
) -> Result<(), EngineError>
where
    F: FnOnce(&RgbImage, InferContext, &CancellationToken) -> Result<RgbImage, EngineError>,
{
    let t0 = Instant::now();
    let rgb = open_rgb_capped(input, input_cap)?;
    let src_gray = crate::jpeg_encode::is_gray_rgb(rgb.as_raw(), rgb.width(), rgb.height());
    let mut cropped = infer(&rgb, InferContext { src_gray, blend }, cancel)?;
    if src_gray {
        crate::jpeg_encode::desaturate_rgb_inplace(cropped.as_mut());
    }
    let (w, h) = cropped.dimensions();
    write_output(
        &cropped,
        output,
        png,
        quality,
        max_side,
        fast_cache,
        Some(src_gray),
    )?;
    reclaim_memory();
    info!(
        w,
        h,
        png,
        src_gray,
        ms = t0.elapsed().as_millis() as u64,
        "{label} page"
    );
    Ok(())
}

type EncodeJob = std::thread::JoinHandle<Result<(), EngineError>>;
type DecodeJob = std::thread::JoinHandle<Result<(RgbImage, bool), EngineError>>;

fn spawn_decode(path: PathBuf, input_cap: u32) -> DecodeJob {
    std::thread::spawn(move || {
        let rgb = open_rgb_capped(&path, input_cap)?;
        let src_gray = crate::jpeg_encode::is_gray_rgb(rgb.as_raw(), rgb.width(), rgb.height());
        Ok((rgb, src_gray))
    })
}

async fn join_decode(job: DecodeJob) -> Result<(RgbImage, bool), EngineError> {
    match tokio::task::spawn_blocking(move || job.join()).await {
        Ok(Ok(res)) => res,
        Ok(Err(_)) => Err(EngineError::Process("解码线程异常退出".into())),
        Err(e) => Err(EngineError::Process(e.to_string())),
    }
}

const MAX_ENCODE_INFLIGHT: usize = 2;

async fn settle_one_encode(
    label: &'static str,
    handle: EncodeJob,
    ok: &mut u32,
    failed: &mut u32,
    last_err: &mut Option<EngineError>,
) {
    let joined = tokio::task::spawn_blocking(move || handle.join()).await;
    let result = match joined {
        Ok(Ok(result)) => result,
        Ok(Err(_)) => Err(EngineError::Process("编码线程异常退出".into())),
        Err(e) => Err(EngineError::Process(e.to_string())),
    };
    match result {
        Ok(()) => *ok += 1,
        Err(e) => {
            warn!(error = %e, "{label} encode failed");
            *failed += 1;
            if last_err.is_none() {
                *last_err = Some(e);
            }
        }
    }
}

async fn drain_encodes(
    label: &'static str,
    queue: &mut VecDeque<EncodeJob>,
    keep_at_most: usize,
    ok: &mut u32,
    failed: &mut u32,
    last_err: &mut Option<EngineError>,
) {
    while queue.len() > keep_at_most {
        if let Some(handle) = queue.pop_front() {
            settle_one_encode(label, handle, ok, failed, last_err).await;
        }
    }
}

/// Shared Core ML batch execution: handles poison check, batch lock acquisition,
/// timed model loading with lock handoff on hang, single-file inference, and
/// directory batch inference with 3-stage Decode(i+1) || CoreML(i) || Encode(i-1) pipelining.
#[allow(clippy::too_many_arguments)]
pub(crate) async fn run_coreml_batch<L, I>(
    label: &'static str,
    batch_lock: &'static tokio::sync::Mutex<()>,
    poisoned: &'static AtomicBool,
    load_timeout: Duration,
    predict_timeout: Duration,
    input_cap: u32,
    default_jpeg_q: u8,
    req: EnhanceBatchRequest,
    cancel: CancellationToken,
    load_fn: L,
    infer_fn: I,
) -> Result<EnhanceBatchResult, EngineError>
where
    L: FnOnce(i8) -> Result<(), EngineError> + Send + 'static,
    I: Fn(&RgbImage, InferContext, &CancellationToken) -> Result<RgbImage, EngineError>
        + Send
        + Sync
        + Copy
        + 'static,
{
    if cancel.is_cancelled() {
        return Err(EngineError::Cancelled);
    }
    if poisoned.load(Ordering::Relaxed) {
        return Err(EngineError::Process(
            "Core ML 推理此前超时未返回，引擎可能卡死；请重启应用后再试".into(),
        ));
    }
    bump_idle_unload_epoch();
    let activity = tokio::select! {
        g = acquire_activity_guard() => g,
        _ = cancel.cancelled() => return Err(EngineError::Cancelled),
    };
    let mut guard = Some((
        tokio::select! {
            g = batch_lock.lock() => g,
            _ = cancel.cancelled() => return Err(EngineError::Cancelled),
        },
        activity,
    ));
    let (noise, scale, png, quality, max_side, effective_input_cap, fast_cache, blend) = match &req
    {
        EnhanceBatchRequest::SingleFile { params, .. }
        | EnhanceBatchRequest::Directory { params, .. } => (
            params.noise_level,
            params.scale.as_u8(),
            wants_png(params),
            jpeg_quality_of(params, default_jpeg_q),
            params.output_max_side.unwrap_or(0),
            match params.input_max_side {
                Some(cap) if cap > 0 => cap.min(input_cap),
                _ => input_cap,
            },
            params.fast_cache_encode,
            params.preset != QualityPreset::Fast,
        ),
    };
    {
        let mut load_guard = guard.take();
        let mut loader = tokio::task::spawn_blocking(move || {
            let keep = match label {
                "realcugan-coreml" => crate::EngineKind::RealCuganCoreMl,
                "realesrgan-coreml" => crate::EngineKind::RealEsrganCoreMl,
                "animevideo-coreml" => crate::EngineKind::AnimeVideoCoreMl,
                "span-coreml" => crate::EngineKind::SpanCoreMl,
                "apisr-coreml" => crate::EngineKind::ApisrCoreMl,
                "mangajanai-coreml" => crate::EngineKind::MangaJanaiCoreMl,
                _ => crate::EngineKind::Waifu2xCoreMl,
            };
            crate::unload_other_coreml_models(keep);
            let r = load_fn(noise);
            (r, load_guard.take())
        });
        match tokio::time::timeout(load_timeout, &mut loader).await {
            Ok(Ok((r, g))) => {
                guard = g;
                r?;
            }
            Ok(Err(join)) => return Err(EngineError::Process(join.to_string())),
            Err(_) => {
                poisoned.store(true, Ordering::Relaxed);
                tokio::spawn(async move {
                    let _ = loader.await;
                    poisoned.store(false, Ordering::Relaxed);
                });
                warn!("{label} model load timed out");
                return Err(EngineError::Timeout(load_timeout));
            }
        }
    }

    match req {
        EnhanceBatchRequest::SingleFile { input, output, .. } => {
            let inp = input.clone();
            let outp = output.clone();
            let cancel2 = cancel.clone();
            let mut handle = tokio::task::spawn_blocking(move || {
                run_single_file(
                    label,
                    &inp,
                    &outp,
                    effective_input_cap,
                    png,
                    quality,
                    max_side,
                    fast_cache,
                    blend,
                    &cancel2,
                    infer_fn,
                )
            });
            match tokio::time::timeout(predict_timeout, &mut handle).await {
                Ok(r) => {
                    r.map_err(|e| EngineError::Process(e.to_string()))??;
                }
                Err(_) => {
                    poisoned.store(true, Ordering::Relaxed);
                    let g = guard.take();
                    tokio::spawn(async move {
                        let _g = g;
                        let _ = handle.await;
                        poisoned.store(false, Ordering::Relaxed);
                    });
                    warn!("{label} predict timed out");
                    return Err(EngineError::Timeout(predict_timeout));
                }
            }
            drop(guard);
            schedule_idle_unload();
            Ok(EnhanceBatchResult {
                pages_ok: 1,
                pages_failed: 0,
                message: Some(label.into()),
            })
        }
        EnhanceBatchRequest::Directory {
            input_dir,
            output_dir,
            ..
        } => {
            tokio::fs::create_dir_all(&output_dir).await?;
            let mut ok = 0u32;
            let mut failed = 0u32;
            let mut last_err: Option<EngineError> = None;
            let mut entries: Vec<PathBuf> = std::fs::read_dir(&input_dir)
                .map_err(|e| EngineError::Io(e.to_string()))?
                .filter_map(|e| e.ok().map(|e| e.path()))
                .filter(|p| p.is_file())
                .collect();
            entries.sort();
            let out_ext = if png { "png" } else { "jpg" };
            let max_encode_inflight = if scale >= 4 { 1 } else { MAX_ENCODE_INFLIGHT };
            let mut encode_queue: VecDeque<EncodeJob> =
                VecDeque::with_capacity(max_encode_inflight);
            // 三级流水线：预解码第 i+1 页 || Core ML 推理第 i 页 || 多线程并发编码写盘
            let mut next_decode: Option<DecodeJob> = entries
                .first()
                .cloned()
                .map(|p| spawn_decode(p, effective_input_cap));
            for i in 0..entries.len() {
                if cancel.is_cancelled() {
                    if let Some(dj) = next_decode.take() {
                        let _ = join_decode(dj).await;
                    }
                    drain_encodes(
                        label,
                        &mut encode_queue,
                        0,
                        &mut ok,
                        &mut failed,
                        &mut last_err,
                    )
                    .await;
                    return Err(EngineError::Cancelled);
                }
                let path = &entries[i];
                let decoded = match next_decode.take() {
                    Some(dj) => join_decode(dj).await,
                    None => join_decode(spawn_decode(path.clone(), effective_input_cap)).await,
                };
                // 立刻在后台启动下一页解码，与本页 Core ML 推理完全重叠
                if i + 1 < entries.len() && !cancel.is_cancelled() {
                    next_decode = Some(spawn_decode(entries[i + 1].clone(), effective_input_cap));
                }
                let (rgb, src_gray) = match decoded {
                    Ok(pair) => pair,
                    Err(e) => {
                        warn!(error = %e, file = %path.display(), "{label} decode failed");
                        failed += 1;
                        if last_err.is_none() {
                            last_err = Some(e);
                        }
                        continue;
                    }
                };
                let Some(name) = path.file_name().map(|n| n.to_owned()) else {
                    continue;
                };
                let dest = output_dir.join(name).with_extension(out_ext);
                let c2 = cancel.clone();
                let ctx = InferContext { src_gray, blend };
                let mut handle = tokio::task::spawn_blocking(move || infer_fn(&rgb, ctx, &c2));
                let inferred = match tokio::time::timeout(predict_timeout, &mut handle).await {
                    Ok(Ok(Ok(img))) => Some(img),
                    Ok(Ok(Err(e))) => {
                        warn!(error = %e, file = %path.display(), "{label} page failed");
                        failed += 1;
                        if last_err.is_none() {
                            last_err = Some(e);
                        }
                        None
                    }
                    Ok(Err(join)) => {
                        let e = EngineError::Process(join.to_string());
                        warn!(error = %e, "{label} join failed");
                        failed += 1;
                        if last_err.is_none() {
                            last_err = Some(e);
                        }
                        None
                    }
                    Err(_) => {
                        if let Some(dj) = next_decode.take() {
                            let _ = join_decode(dj).await;
                        }
                        drain_encodes(
                            label,
                            &mut encode_queue,
                            0,
                            &mut ok,
                            &mut failed,
                            &mut last_err,
                        )
                        .await;
                        poisoned.store(true, Ordering::Relaxed);
                        let g = guard.take();
                        tokio::spawn(async move {
                            let _g = g;
                            let _ = handle.await;
                            poisoned.store(false, Ordering::Relaxed);
                        });
                        warn!(file = %path.display(), "{label} predict timed out");
                        return Err(EngineError::Timeout(predict_timeout));
                    }
                };
                let Some(mut img) = inferred else {
                    continue;
                };
                drain_encodes(
                    label,
                    &mut encode_queue,
                    max_encode_inflight - 1,
                    &mut ok,
                    &mut failed,
                    &mut last_err,
                )
                .await;
                encode_queue.push_back(std::thread::spawn(move || {
                    if src_gray {
                        crate::jpeg_encode::desaturate_rgb_inplace(img.as_mut());
                    }
                    write_output(
                        &img,
                        &dest,
                        png,
                        quality,
                        max_side,
                        fast_cache,
                        Some(src_gray),
                    )
                }));
            }
            drain_encodes(
                label,
                &mut encode_queue,
                0,
                &mut ok,
                &mut failed,
                &mut last_err,
            )
            .await;
            reclaim_memory();
            drop(guard);
            schedule_idle_unload();
            info!(ok, failed, png, "{label} directory done");
            if ok == 0 {
                return Err(last_err
                    .unwrap_or_else(|| EngineError::Process(format!("{label} 未写出任何页"))));
            }
            Ok(EnhanceBatchResult {
                pages_ok: ok,
                pages_failed: failed,
                message: Some(label.into()),
            })
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn idle_unload_skips_when_epoch_changed() {
        let epoch = AtomicU64::new(1);
        let lock = Arc::new(RwLock::new(()));
        let called = Arc::new(AtomicBool::new(false));
        let c2 = called.clone();
        epoch.fetch_add(1, Ordering::AcqRel);
        let ran = try_idle_unload_with(&epoch, &lock, 1, move || {
            c2.store(true, Ordering::Release);
        })
        .await;
        assert!(!ran);
        assert!(!called.load(Ordering::Acquire));
    }

    #[tokio::test]
    async fn idle_unload_skips_when_activity_guard_held() {
        let epoch = AtomicU64::new(7);
        let lock = Arc::new(RwLock::new(()));
        let _active = lock.clone().read_owned().await;
        let called = Arc::new(AtomicBool::new(false));
        let c2 = called.clone();
        let ran = try_idle_unload_with(&epoch, &lock, 7, move || {
            c2.store(true, Ordering::Release);
        })
        .await;
        assert!(!ran);
        assert!(!called.load(Ordering::Acquire));
    }

    #[tokio::test]
    async fn idle_unload_runs_when_idle_and_epoch_matches() {
        let epoch = AtomicU64::new(42);
        let lock = Arc::new(RwLock::new(()));
        let called = Arc::new(AtomicBool::new(false));
        let c2 = called.clone();
        let ran = try_idle_unload_with(&epoch, &lock, 42, move || {
            c2.store(true, Ordering::Release);
        })
        .await;
        assert!(ran);
        assert!(called.load(Ordering::Acquire));
    }
}
