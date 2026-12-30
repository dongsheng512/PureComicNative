//! In-process MangaJaNai (`2x_IllustrationJaNai_V3detail_SPAN_S`) via Core ML (macOS).
//!
//! Natively preserves fine B&W screentones AND color pages at 0.83 MB / ~465 ms.
//! For monochrome or yellowed-scan B&W manga pages, applies a gentle safety-guarded
//! "黑墨白纸" ink/paper levels pull (`y: 18..242 -> 0..255`) so washed-out scans render
//! with crisp black ink and pure white paper without touching dark/night or low-contrast art.

use crate::coreml_runner::InferContext;
use crate::tensor_coreml::{self, SLOT_APISR_2X, SLOT_MANGAJANAI, SLOT_SPAN};
use crate::{
    paths, EngineAvailability, EngineError, EngineKind, EngineStatus, EnhanceBatchRequest,
    EnhanceBatchResult, GpuInfo, UpscaleEngine,
};
use async_trait::async_trait;
use image::RgbImage;
use std::path::PathBuf;
use std::sync::LazyLock;
use tokio_util::sync::CancellationToken;
use tracing::{info, warn};

const SCALE: u32 = 2;
const ENGINE_INPUT_CAP: u32 = 2560;
const LABEL: &str = "mangajanai-coreml";

static COREML_BATCH_LOCK: LazyLock<tokio::sync::Mutex<()>> =
    LazyLock::new(|| tokio::sync::Mutex::new(()));
const PAGE_PREDICT_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(600);
const MODEL_LOAD_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(300);
static COREML_POISONED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ColorFallbackRoute {
    Apisr2x,
    Span2x,
    RealCugan2x,
    Lanczos3,
}

pub(crate) fn select_color_fallback_route(
    has_apisr_2x: bool,
    has_span: bool,
    has_realcugan: bool,
) -> ColorFallbackRoute {
    if has_apisr_2x {
        ColorFallbackRoute::Apisr2x
    } else if has_span {
        ColorFallbackRoute::Span2x
    } else if has_realcugan {
        ColorFallbackRoute::RealCugan2x
    } else {
        ColorFallbackRoute::Lanczos3
    }
}

fn infer_color_fallback(
    rgb: &RgbImage,
    blend: bool,
    cancel: &CancellationToken,
) -> Result<RgbImage, EngineError> {
    if cancel.is_cancelled() {
        return Err(EngineError::Cancelled);
    }
    let apisr_2x = paths::resolve_apisr_coreml_model_for_scale(2);
    let span = paths::resolve_span_coreml_model();
    let cugan = paths::resolve_realcugan_coreml_model_for_noise(0);
    let route = select_color_fallback_route(apisr_2x.is_some(), span.is_some(), cugan.is_some());

    info!(
        route = ?route,
        w = rgb.width(),
        h = rgb.height(),
        "mangajanai-coreml detected color page; routing to color-preserving 2x fallback"
    );

    let result = match route {
        ColorFallbackRoute::Apisr2x => {
            let p = apisr_2x.expect("checked is_some");
            tensor_coreml::load(SLOT_APISR_2X, &p, "APISR 2x").and_then(|()| {
                tensor_coreml::enhance_rgb(SLOT_APISR_2X, SCALE, "APISR 2x", rgb, blend, cancel)
            })
        }
        ColorFallbackRoute::Span2x => {
            let p = span.expect("checked is_some");
            tensor_coreml::load(SLOT_SPAN, &p, "SPAN").and_then(|()| {
                tensor_coreml::enhance_rgb(SLOT_SPAN, SCALE, "SPAN", rgb, blend, cancel)
            })
        }
        ColorFallbackRoute::RealCugan2x => {
            let p = cugan.expect("checked is_some");
            crate::realcugan_coreml::load_model_direct(&p, 0)
                .and_then(|()| crate::realcugan_coreml::infer_rgb(rgb, cancel))
        }
        ColorFallbackRoute::Lanczos3 => {
            let nw = rgb.width().saturating_mul(SCALE);
            let nh = rgb.height().saturating_mul(SCALE);
            return Ok(crate::resize::resize_rgb_lanczos3(rgb, nw, nh));
        }
    };

    match result {
        Ok(img) => Ok(img),
        Err(EngineError::Cancelled) => Err(EngineError::Cancelled),
        Err(err) => {
            warn!(
                route = ?route,
                error = %err,
                "mangajanai-coreml color fallback failed; degrading to Lanczos3 2x"
            );
            let nw = rgb.width().saturating_mul(SCALE);
            let nh = rgb.height().saturating_mul(SCALE);
            Ok(crate::resize::resize_rgb_lanczos3(rgb, nw, nh))
        }
    }
}

/// Gentle safety-guarded B&W manga "黑墨白纸" levels stretch.
/// Leaves dark/night scenes, bright washes, and low-contrast pencil pages untouched.
pub(crate) fn apply_bw_ink_paper_levels(img: &mut RgbImage) {
    let (w, h) = img.dimensions();
    if w == 0 || h == 0 {
        return;
    }
    let raw = img.as_raw();
    let step = if w >= 16 && h >= 16 { 4usize } else { 1usize };
    let mut hist = [0u32; 256];
    let mut total = 0u64;
    let wu = w as usize;
    let hu = h as usize;
    for y in (0..hu).step_by(step) {
        let row = y * wu * 3;
        for x in (0..wu).step_by(step) {
            let off = row + x * 3;
            let luma = (u32::from(raw[off]) * 77
                + u32::from(raw[off + 1]) * 150
                + u32::from(raw[off + 2]) * 29)
                >> 8;
            hist[luma.min(255) as usize] += 1;
            total += 1;
        }
    }
    if total == 0 {
        return;
    }

    let pct = |q: u64| -> u8 {
        let target = total.saturating_mul(q) / 100;
        let mut acc = 0u64;
        for (i, &cnt) in hist.iter().enumerate() {
            acc += u64::from(cnt);
            if acc >= target {
                return i as u8;
            }
        }
        255
    };
    let p5 = pct(5);
    let p95 = pct(95);
    if !(p95 >= 220 && p5 <= 55 && p95.saturating_sub(p5) >= 150) {
        return;
    }

    let black = (f32::from(p5) - 2.0).clamp(0.0, 18.0);
    let white = (f32::from(p95) + 2.0).clamp(242.0, 255.0);
    if black < 1.0 && white > 254.0 {
        return;
    }
    let scale = 255.0_f32 / (white - black);
    let mut lut = [0u8; 256];
    for (v, entry) in lut.iter_mut().enumerate() {
        let mapped = ((v as f32 - black) * scale).round().clamp(0.0, 255.0);
        *entry = mapped as u8;
    }
    for b in img.as_mut().iter_mut() {
        *b = lut[*b as usize];
    }
}

fn infer_rgb(
    rgb: &RgbImage,
    ctx: InferContext,
    cancel: &CancellationToken,
    is_legacy_1600p: bool,
) -> Result<RgbImage, EngineError> {
    if cancel.is_cancelled() {
        return Err(EngineError::Cancelled);
    }
    let is_manga_gray = ctx.src_gray
        || crate::jpeg_encode::is_monochrome_or_tinted_manga(
            rgb.as_raw(),
            rgb.width(),
            rgb.height(),
        );
    let mut out = if !is_manga_gray && is_legacy_1600p {
        return infer_color_fallback(rgb, ctx.blend, cancel);
    } else {
        tensor_coreml::enhance_rgb(SLOT_MANGAJANAI, SCALE, "MangaJaNai", rgb, ctx.blend, cancel)?
    };
    if is_manga_gray {
        apply_bw_ink_paper_levels(&mut out);
    }
    Ok(out)
}

#[derive(Clone)]
pub struct MangaJanaiCoreMlEngine {
    pub model_path: PathBuf,
}

impl MangaJanaiCoreMlEngine {
    pub fn new(model_path: PathBuf) -> Self {
        Self { model_path }
    }

    fn is_legacy_1600p_path(path: &std::path::Path) -> bool {
        path.file_name()
            .and_then(|n| n.to_str())
            .is_some_and(|n| n.contains("1600p"))
    }

    fn load(&self) -> Result<(), EngineError> {
        tensor_coreml::load(SLOT_MANGAJANAI, &self.model_path, "MangaJaNai")?;
        info!(model = %self.model_path.display(), "mangajanai-coreml model");
        Ok(())
    }
}

#[async_trait]
impl UpscaleEngine for MangaJanaiCoreMlEngine {
    fn id(&self) -> EngineKind {
        EngineKind::MangaJanaiCoreMl
    }

    fn is_available(&self) -> EngineAvailability {
        if !cfg!(target_os = "macos") {
            return EngineAvailability::Unavailable("仅 macOS".into());
        }
        crate::coreml_runner::model_availability(&self.model_path)
    }

    fn status(&self) -> EngineStatus {
        match self.is_available() {
            EngineAvailability::Ready => EngineStatus {
                id: LABEL.into(),
                available: true,
                detail: format!(
                    "Core ML 就绪（V3detail 精细网点 · 黑墨白纸）· {}",
                    self.model_path.display()
                ),
                version: Some("v3detail-span-2x".into()),
                threads: None,
                mode: Some("Core ML".into()),
                is_mock: false,
            },
            EngineAvailability::MissingBinary => EngineStatus {
                id: LABEL.into(),
                available: false,
                detail: "未找到 MangaJaNai Core ML 模型（2x_IllustrationJaNai_V3detail_SPAN_S）"
                    .into(),
                version: None,
                threads: None,
                mode: None,
                is_mock: false,
            },
            EngineAvailability::Unavailable(s) => EngineStatus {
                id: LABEL.into(),
                available: false,
                detail: s,
                version: None,
                threads: None,
                mode: None,
                is_mock: false,
            },
            _ => EngineStatus {
                id: LABEL.into(),
                available: false,
                detail: "不可用".into(),
                version: None,
                threads: None,
                mode: None,
                is_mock: false,
            },
        }
    }

    async fn list_gpus(&self) -> Result<Vec<GpuInfo>, EngineError> {
        Ok(vec![GpuInfo {
            id: 0,
            name: "Apple Core ML (ANE/GPU)".into(),
            is_cpu: false,
        }])
    }

    async fn preheat(&self, _noise: i8) -> Result<(), EngineError> {
        let engine = self.clone();
        crate::preheat_coreml(
            &COREML_BATCH_LOCK,
            &COREML_POISONED,
            MODEL_LOAD_TIMEOUT,
            LABEL,
            move || engine.load(),
        )
        .await
    }

    async fn enhance_batch(
        &self,
        req: EnhanceBatchRequest,
        cancel: CancellationToken,
    ) -> Result<EnhanceBatchResult, EngineError> {
        let engine = self.clone();
        let is_legacy_1600p = Self::is_legacy_1600p_path(&self.model_path);
        crate::coreml_runner::run_coreml_batch(
            LABEL,
            &COREML_BATCH_LOCK,
            &COREML_POISONED,
            MODEL_LOAD_TIMEOUT,
            PAGE_PREDICT_TIMEOUT,
            ENGINE_INPUT_CAP,
            96,
            req,
            cancel,
            move |_noise| engine.load(),
            move |rgb, ctx, cancel| infer_rgb(rgb, ctx, cancel, is_legacy_1600p),
        )
        .await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use image::Rgb;

    #[test]
    fn color_fallback_priority_order() {
        assert_eq!(
            select_color_fallback_route(true, true, true),
            ColorFallbackRoute::Apisr2x
        );
        assert_eq!(
            select_color_fallback_route(false, true, true),
            ColorFallbackRoute::Span2x
        );
        assert_eq!(
            select_color_fallback_route(false, false, true),
            ColorFallbackRoute::RealCugan2x
        );
        assert_eq!(
            select_color_fallback_route(false, false, false),
            ColorFallbackRoute::Lanczos3
        );
    }

    #[test]
    fn bw_ink_paper_levels_stretches_washed_scans_and_guards_dark_or_light() {
        // Washed-out B&W page: p5=20, p95=245, midtone=128
        let mut washed = RgbImage::new(64, 64);
        for y in 0..64u32 {
            for x in 0..64u32 {
                let v = if y < 16 {
                    20
                } else if y < 48 {
                    128
                } else {
                    245
                };
                washed.put_pixel(x, y, Rgb([v, v, v]));
            }
        }
        apply_bw_ink_paper_levels(&mut washed);
        assert!(washed.get_pixel(0, 0).0[0] <= 4);
        assert!(washed.get_pixel(0, 60).0[0] >= 252);
        let mid = washed.get_pixel(0, 32).0[0];
        assert!((115..=135).contains(&mid), "unexpected midtone {mid}");

        // Dark/night scene: must remain untouched
        let mut dark = RgbImage::new(32, 32);
        for y in 0..32u32 {
            for x in 0..32u32 {
                let v = if y < 16 { 10 } else { 120 };
                dark.put_pixel(x, y, Rgb([v, v, v]));
            }
        }
        let dark_orig = dark.clone();
        apply_bw_ink_paper_levels(&mut dark);
        assert_eq!(dark.as_raw(), dark_orig.as_raw());

        // Bright low-contrast scene: must remain untouched
        let mut light = RgbImage::new(32, 32);
        for y in 0..32u32 {
            for x in 0..32u32 {
                let v = if y < 16 { 140 } else { 250 };
                light.put_pixel(x, y, Rgb([v, v, v]));
            }
        }
        let light_orig = light.clone();
        apply_bw_ink_paper_levels(&mut light);
        assert_eq!(light.as_raw(), light_orig.as_raw());

        // Clean digital B&W page (p5=0, p95=255): must remain untouched
        let mut clean_digital = RgbImage::new(64, 64);
        for y in 0..64u32 {
            for x in 0..64u32 {
                let v = if y < 16 {
                    0
                } else if y < 48 {
                    128
                } else {
                    255
                };
                clean_digital.put_pixel(x, y, Rgb([v, v, v]));
            }
        }
        let clean_orig = clean_digital.clone();
        apply_bw_ink_paper_levels(&mut clean_digital);
        assert_eq!(clean_digital.as_raw(), clean_orig.as_raw());

        // Adjacent p5=6 and p5=7 pages must transition smoothly (no hard step jump)
        let make_page = |p5_val: u8| {
            let mut img = RgbImage::new(64, 64);
            for y in 0..64u32 {
                for x in 0..64u32 {
                    let v = if y < 16 {
                        p5_val
                    } else if y == 32 && x == 32 {
                        12
                    } else if y < 48 {
                        128
                    } else {
                        245
                    };
                    img.put_pixel(x, y, Rgb([v, v, v]));
                }
            }
            img
        };
        let mut p6 = make_page(6);
        let mut p7 = make_page(7);
        apply_bw_ink_paper_levels(&mut p6);
        apply_bw_ink_paper_levels(&mut p7);
        let v6 = i16::from(p6.get_pixel(32, 32).0[0]);
        let v7 = i16::from(p7.get_pixel(32, 32).0[0]);
        assert!(
            (v6 - v7).abs() <= 4,
            "discontinuity between p5=6 ({v6}) and p5=7 ({v7})"
        );
    }

    #[test]
    fn color_page_preserves_color_and_scales_2x() {
        let _guard = tensor_coreml::test_lock();
        let is_legacy_1600p = if let Some(model) = smoke_model_path() {
            let legacy = MangaJanaiCoreMlEngine::is_legacy_1600p_path(&model);
            MangaJanaiCoreMlEngine::new(model).load().unwrap();
            legacy
        } else {
            true
        };
        let img = RgbImage::from_pixel(64, 48, Rgb([220, 40, 60]));
        assert!(!crate::jpeg_encode::is_gray_rgb(
            img.as_raw(),
            img.width(),
            img.height()
        ));
        let out = infer_rgb(
            &img,
            InferContext {
                src_gray: false,
                blend: true,
            },
            &CancellationToken::new(),
            is_legacy_1600p,
        )
        .unwrap();
        assert_eq!(out.dimensions(), (128, 96));
        assert!(
            !crate::jpeg_encode::is_gray_rgb(out.as_raw(), out.width(), out.height()),
            "color page must not be desaturated by mangajanai routing"
        );
        let p = out.get_pixel(64, 48).0;
        assert!(p[0] > p[1] && p[0] > p[2], "red channel lost: {p:?}");
        tensor_coreml::unload_all();
    }

    #[cfg(target_os = "macos")]
    fn smoke_model_path() -> Option<PathBuf> {
        let candidates = [
            PathBuf::from(env!("CARGO_MANIFEST_DIR")).join(
                "../../third_party/mangajanai-coreml/2x_IllustrationJaNai_V3detail_SPAN_S.mlmodelc",
            ),
            PathBuf::from(
                "/Users/dongsheng/Documents/Code/MyTools/PureComicNative/third_party/mangajanai-coreml/2x_IllustrationJaNai_V3detail_SPAN_S.mlmodelc",
            ),
            PathBuf::from(env!("CARGO_MANIFEST_DIR"))
                .join("../../third_party/mangajanai-coreml/2x_MangaJaNai_1600p.mlmodelc"),
        ];
        candidates.into_iter().find(|p| p.exists())
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn enhance_small_gray_screentone_2x() {
        let Some(model) = smoke_model_path() else {
            return;
        };
        let _guard = tensor_coreml::test_lock();
        let dir = tempfile::tempdir().unwrap();
        let mut img = RgbImage::new(128, 128);
        for y in 0..128u32 {
            for x in 0..128u32 {
                let v = if ((x / 2) + (y / 2)) % 2 == 0 {
                    220
                } else {
                    80
                };
                img.put_pixel(x, y, Rgb([v, v, v]));
            }
        }
        assert!(crate::jpeg_encode::is_gray_rgb(
            img.as_raw(),
            img.width(),
            img.height()
        ));
        let inp = dir.path().join("in.png");
        let out = dir.path().join("out.jpg");
        image::DynamicImage::ImageRgb8(img).save(&inp).unwrap();
        let is_legacy_1600p = MangaJanaiCoreMlEngine::is_legacy_1600p_path(&model);
        let engine = MangaJanaiCoreMlEngine::new(model);
        engine.load().unwrap();
        crate::coreml_runner::run_single_file(
            LABEL,
            &inp,
            &out,
            ENGINE_INPUT_CAP,
            false,
            96,
            0,
            false,
            true,
            &CancellationToken::new(),
            move |rgb, ctx, cancel| infer_rgb(rgb, ctx, cancel, is_legacy_1600p),
        )
        .unwrap();
        let got = image::open(&out).unwrap().to_rgb8();
        assert_eq!(got.dimensions(), (256, 256));
        tensor_coreml::unload(SLOT_MANGAJANAI);
    }
}
