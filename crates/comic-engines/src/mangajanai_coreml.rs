//! In-process MangaJaNai 1600p 2× via Core ML (macOS) for B&W screentone manga.
//!
//! Includes smart color-page protection: each page reuses `ctx.src_gray` and, when
//! non-strict-gray, checks `is_monochrome_or_tinted_manga` so yellowed B&W scans
//! still run through `SLOT_MANGAJANAI`, while color pages (covers / color inserts /
//! dual-color highlights) are automatically routed to an installed color-preserving
//! 2× engine in priority order: `APISR 2x` → `SPAN 2x` → `Real-CUGAN 2x` → `Lanczos3`.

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

fn infer_rgb(
    rgb: &RgbImage,
    ctx: InferContext,
    cancel: &CancellationToken,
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
    if !is_manga_gray {
        return infer_color_fallback(rgb, ctx.blend, cancel);
    }
    tensor_coreml::enhance_rgb(SLOT_MANGAJANAI, SCALE, "MangaJaNai", rgb, ctx.blend, cancel)
}

#[derive(Clone)]
pub struct MangaJanaiCoreMlEngine {
    pub model_path: PathBuf,
}

impl MangaJanaiCoreMlEngine {
    pub fn new(model_path: PathBuf) -> Self {
        Self { model_path }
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
                    "Core ML 就绪（彩页自动护色）· {}",
                    self.model_path.display()
                ),
                version: Some("mangajanai-1600p-2x".into()),
                threads: None,
                mode: Some("Core ML".into()),
                is_mock: false,
            },
            EngineAvailability::MissingBinary => EngineStatus {
                id: LABEL.into(),
                available: false,
                detail: "未找到 MangaJaNai Core ML 模型（2x_MangaJaNai_1600p）".into(),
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
            infer_rgb,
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
    fn color_page_preserves_color_and_scales_2x() {
        let _guard = tensor_coreml::test_lock();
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
            PathBuf::from(env!("CARGO_MANIFEST_DIR"))
                .join("../../third_party/mangajanai-coreml/2x_MangaJaNai_1600p.mlmodelc"),
            PathBuf::from(
                "/Users/dongsheng/Documents/Code/MyTools/PureComicNative/third_party/mangajanai-coreml/2x_MangaJaNai_1600p.mlmodelc",
            ),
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
            infer_rgb,
        )
        .unwrap();
        let got = image::open(&out).unwrap().to_rgb8();
        assert_eq!(got.dimensions(), (256, 256));
        tensor_coreml::unload(SLOT_MANGAJANAI);
    }
}
