//! In-process APISR RRDB 2×/4× via Core ML (macOS).
//! Selects the requested scale model dynamically and falls back to the installed
//! scale if only one of 2× / 4× is present.

use crate::coreml_runner::InferContext;
use crate::tensor_coreml::{self, SLOT_APISR_2X, SLOT_APISR_4X, SLOT_MANGAJANAI};
use crate::{
    paths, resolve_apisr_coreml_model_for_scale, EngineAvailability, EngineError, EngineKind,
    EngineStatus, EnhanceBatchRequest, EnhanceBatchResult, GpuInfo, ScaleFactor, UpscaleEngine,
};
use async_trait::async_trait;
use image::RgbImage;
use std::path::{Path, PathBuf};
use std::sync::LazyLock;
use tokio_util::sync::CancellationToken;
use tracing::info;

const ENGINE_INPUT_CAP: u32 = 2560;
const LABEL: &str = "apisr-coreml";

static COREML_BATCH_LOCK: LazyLock<tokio::sync::Mutex<()>> =
    LazyLock::new(|| tokio::sync::Mutex::new(()));
const PAGE_PREDICT_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(600);
const MODEL_LOAD_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(300);
static COREML_POISONED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

pub(crate) fn select_apisr_scale_and_path(
    requested_scale: u8,
    path_2x: Option<PathBuf>,
    path_4x: Option<PathBuf>,
    fallback_path: &Path,
) -> (u8, PathBuf) {
    if requested_scale == 4 {
        if let Some(p) = path_4x {
            return (4, p);
        }
        if let Some(p) = path_2x {
            return (2, p);
        }
    } else {
        if let Some(p) = path_2x {
            return (2, p);
        }
        if let Some(p) = path_4x {
            return (4, p);
        }
    }
    let inferred_scale = if fallback_path
        .file_name()
        .and_then(|n| n.to_str())
        .is_some_and(|n| n.starts_with("4x_"))
    {
        4
    } else {
        2
    };
    (inferred_scale, fallback_path.to_path_buf())
}

pub(crate) fn should_route_bw_to_mangajanai(
    scale: u8,
    hybrid_bw: bool,
    is_manga_gray: bool,
    has_mangajanai: bool,
) -> bool {
    scale == 2 && hybrid_bw && is_manga_gray && has_mangajanai
}

fn slot_for_scale(scale: u8) -> i32 {
    if scale == 4 {
        SLOT_APISR_4X
    } else {
        SLOT_APISR_2X
    }
}

fn infer_rgb_2x(
    rgb: &RgbImage,
    ctx: InferContext,
    cancel: &CancellationToken,
) -> Result<RgbImage, EngineError> {
    tensor_coreml::enhance_rgb(SLOT_APISR_2X, 2, "APISR 2x", rgb, ctx.blend, cancel)
}

fn infer_rgb_2x_with_hybrid(
    rgb: &RgbImage,
    ctx: InferContext,
    cancel: &CancellationToken,
    hybrid_bw: bool,
) -> Result<RgbImage, EngineError> {
    if cancel.is_cancelled() {
        return Err(EngineError::Cancelled);
    }
    if hybrid_bw {
        let is_manga_gray = ctx.src_gray
            || crate::jpeg_encode::is_monochrome_or_tinted_manga(
                rgb.as_raw(),
                rgb.width(),
                rgb.height(),
            );
        if is_manga_gray {
            let mj_path = paths::resolve_mangajanai_coreml_model();
            if should_route_bw_to_mangajanai(2, hybrid_bw, is_manga_gray, mj_path.is_some()) {
                let path = mj_path.expect("checked is_some");
                info!(
                    model = %path.display(),
                    w = rgb.width(),
                    h = rgb.height(),
                    "apisr-coreml hybrid B&W routing to MangaJaNai 2x"
                );
                tensor_coreml::load(SLOT_MANGAJANAI, &path, "MangaJaNai")?;
                let mut out = tensor_coreml::enhance_rgb(
                    SLOT_MANGAJANAI,
                    2,
                    "MangaJaNai",
                    rgb,
                    ctx.blend,
                    cancel,
                )?;
                crate::mangajanai_coreml::apply_bw_ink_paper_levels(&mut out);
                return Ok(out);
            }
        }
    }
    infer_rgb_2x(rgb, ctx, cancel)
}

fn infer_rgb_4x(
    rgb: &RgbImage,
    ctx: InferContext,
    cancel: &CancellationToken,
) -> Result<RgbImage, EngineError> {
    tensor_coreml::enhance_rgb(SLOT_APISR_4X, 4, "APISR 4x", rgb, ctx.blend, cancel)
}

#[derive(Clone)]
pub struct ApisrCoreMlEngine {
    pub model_path: PathBuf,
}

impl ApisrCoreMlEngine {
    pub fn new(model_path: PathBuf) -> Self {
        Self { model_path }
    }

    fn resolve_for_request(&self, requested_scale: u8) -> (u8, PathBuf) {
        let p2 = resolve_apisr_coreml_model_for_scale(2);
        let p4 = resolve_apisr_coreml_model_for_scale(4);
        select_apisr_scale_and_path(requested_scale, p2, p4, &self.model_path)
    }

    fn load_resolved(scale: u8, path: &Path) -> Result<(), EngineError> {
        let slot = slot_for_scale(scale);
        tensor_coreml::load(slot, path, "APISR")?;
        info!(scale, slot, model = %path.display(), "apisr-coreml model");
        Ok(())
    }
}

#[async_trait]
impl UpscaleEngine for ApisrCoreMlEngine {
    fn id(&self) -> EngineKind {
        EngineKind::ApisrCoreMl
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
                detail: format!("Core ML 就绪 · {}", self.model_path.display()),
                version: Some("apisr-rrdb".into()),
                threads: None,
                mode: Some("Core ML".into()),
                is_mock: false,
            },
            EngineAvailability::MissingBinary => EngineStatus {
                id: LABEL.into(),
                available: false,
                detail: "未找到 APISR Core ML 模型（2x/4x_APISR_RRDB）".into(),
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
        self.preheat_for_scale(ScaleFactor::X2, _noise).await
    }

    async fn preheat_for_scale(&self, scale: ScaleFactor, _noise: i8) -> Result<(), EngineError> {
        let (resolved_scale, path) = self.resolve_for_request(scale.as_u8());
        crate::preheat_coreml(
            &COREML_BATCH_LOCK,
            &COREML_POISONED,
            MODEL_LOAD_TIMEOUT,
            LABEL,
            move || Self::load_resolved(resolved_scale, &path),
        )
        .await
    }

    async fn enhance_batch(
        &self,
        req: EnhanceBatchRequest,
        cancel: CancellationToken,
    ) -> Result<EnhanceBatchResult, EngineError> {
        let (requested_scale, hybrid_bw) = match &req {
            EnhanceBatchRequest::SingleFile { params, .. }
            | EnhanceBatchRequest::Directory { params, .. } => {
                (params.scale.as_u8(), params.hybrid_bw)
            }
        };
        let (effective_scale, path) = self.resolve_for_request(requested_scale);
        if effective_scale != requested_scale {
            info!(
                requested_scale,
                effective_scale,
                model = %path.display(),
                "apisr-coreml requested scale not installed; falling back"
            );
        }
        let infer_fn = move |rgb: &RgbImage, ctx: InferContext, cancel: &CancellationToken| {
            if effective_scale == 4 {
                infer_rgb_4x(rgb, ctx, cancel)
            } else {
                infer_rgb_2x_with_hybrid(rgb, ctx, cancel, hybrid_bw)
            }
        };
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
            move |_noise| Self::load_resolved(effective_scale, &path),
            infer_fn,
        )
        .await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scale_selection_prefers_requested_and_falls_back() {
        let p2 = PathBuf::from("/models/2x_APISR_RRDB.mlmodelc");
        let p4 = PathBuf::from("/models/4x_APISR_RRDB.mlmodelc");

        assert_eq!(
            select_apisr_scale_and_path(2, Some(p2.clone()), Some(p4.clone()), &p2),
            (2, p2.clone())
        );
        assert_eq!(
            select_apisr_scale_and_path(4, Some(p2.clone()), Some(p4.clone()), &p2),
            (4, p4.clone())
        );
        // Only 2x installed -> requesting 4x falls back to 2x
        assert_eq!(
            select_apisr_scale_and_path(4, Some(p2.clone()), None, &p2),
            (2, p2.clone())
        );
        // Only 4x installed -> requesting 2x falls back to 4x
        assert_eq!(
            select_apisr_scale_and_path(2, None, Some(p4.clone()), &p4),
            (4, p4.clone())
        );
        // Neither resolved -> infers scale from fallback filename
        assert_eq!(select_apisr_scale_and_path(2, None, None, &p4), (4, p4));
    }

    #[test]
    fn hybrid_bw_routing_gate() {
        assert!(should_route_bw_to_mangajanai(2, true, true, true));
        assert!(!should_route_bw_to_mangajanai(4, true, true, true));
        assert!(!should_route_bw_to_mangajanai(2, false, true, true));
        assert!(!should_route_bw_to_mangajanai(2, true, false, true));
        assert!(!should_route_bw_to_mangajanai(2, true, true, false));
    }

    #[cfg(target_os = "macos")]
    fn smoke_model_path(leaf: &str) -> Option<PathBuf> {
        let candidates = [
            PathBuf::from(env!("CARGO_MANIFEST_DIR"))
                .join("../../third_party/apisr-coreml")
                .join(leaf),
            PathBuf::from(
                "/Users/dongsheng/Documents/Code/MyTools/PureComicNative/third_party/apisr-coreml",
            )
            .join(leaf),
        ];
        candidates.into_iter().find(|p| p.exists())
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn enhance_small_gradient_2x_and_4x() {
        use image::Rgb;
        let _guard = tensor_coreml::test_lock();
        let dir = tempfile::tempdir().unwrap();
        let mut img = RgbImage::new(120, 90);
        for y in 0..90 {
            for x in 0..120 {
                img.put_pixel(x, y, Rgb([(40 + x) as u8, (80 + y) as u8, 175]));
            }
        }
        let inp = dir.path().join("in.png");
        image::DynamicImage::ImageRgb8(img).save(&inp).unwrap();

        if let Some(m2) = smoke_model_path("2x_APISR_RRDB.mlmodelc") {
            let out2 = dir.path().join("out2.jpg");
            ApisrCoreMlEngine::load_resolved(2, &m2).unwrap();
            crate::coreml_runner::run_single_file(
                LABEL,
                &inp,
                &out2,
                ENGINE_INPUT_CAP,
                false,
                96,
                0,
                false,
                true,
                &CancellationToken::new(),
                infer_rgb_2x,
            )
            .unwrap();
            let got2 = image::open(&out2).unwrap().to_rgb8();
            assert_eq!(got2.dimensions(), (240, 180));
            tensor_coreml::unload(SLOT_APISR_2X);
        }

        if let Some(m4) = smoke_model_path("4x_APISR_RRDB.mlmodelc") {
            let out4 = dir.path().join("out4.jpg");
            ApisrCoreMlEngine::load_resolved(4, &m4).unwrap();
            crate::coreml_runner::run_single_file(
                LABEL,
                &inp,
                &out4,
                ENGINE_INPUT_CAP,
                false,
                96,
                0,
                false,
                true,
                &CancellationToken::new(),
                infer_rgb_4x,
            )
            .unwrap();
            let got4 = image::open(&out4).unwrap().to_rgb8();
            assert_eq!(got4.dimensions(), (480, 360));
            tensor_coreml::unload(SLOT_APISR_4X);
        }
    }
}
