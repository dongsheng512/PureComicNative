//! In-process HFA2k SPAN 2× via Core ML (macOS). Fast, sharp anime/comic upscaling.

use crate::tensor_coreml::{self, SLOT_SPAN};
use crate::{
    EngineAvailability, EngineError, EngineKind, EngineStatus, EnhanceBatchRequest,
    EnhanceBatchResult, GpuInfo, UpscaleEngine,
};
use async_trait::async_trait;
use image::RgbImage;
use std::path::PathBuf;
use std::sync::LazyLock;
use tokio_util::sync::CancellationToken;
use tracing::info;

const SCALE: u32 = 2;
const ENGINE_INPUT_CAP: u32 = 2560;
const LABEL: &str = "span-coreml";

static COREML_BATCH_LOCK: LazyLock<tokio::sync::Mutex<()>> =
    LazyLock::new(|| tokio::sync::Mutex::new(()));
const PAGE_PREDICT_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(600);
const MODEL_LOAD_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(300);
static COREML_POISONED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

#[derive(Clone)]
pub struct SpanCoreMlEngine {
    pub model_path: PathBuf,
}

impl SpanCoreMlEngine {
    pub fn new(model_path: PathBuf) -> Self {
        Self { model_path }
    }

    fn load(&self) -> Result<(), EngineError> {
        tensor_coreml::load(SLOT_SPAN, &self.model_path, "SPAN")?;
        info!(model = %self.model_path.display(), "span-coreml model");
        Ok(())
    }
}

fn infer_rgb(rgb: &RgbImage, cancel: &CancellationToken) -> Result<RgbImage, EngineError> {
    tensor_coreml::enhance_rgb(SLOT_SPAN, SCALE, "SPAN", rgb, cancel)
}

#[async_trait]
impl UpscaleEngine for SpanCoreMlEngine {
    fn id(&self) -> EngineKind {
        EngineKind::SpanCoreMl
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
                version: Some("hfa2k-span-2x".into()),
                threads: None,
                mode: Some("Core ML".into()),
                is_mock: false,
            },
            EngineAvailability::MissingBinary => EngineStatus {
                id: LABEL.into(),
                available: false,
                detail: "未找到 SPAN Core ML 模型（2x_HFA2kSPAN）".into(),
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

#[cfg(all(test, target_os = "macos"))]
mod tests {
    use super::*;
    use image::{Rgb, RgbImage};

    fn smoke_model_path() -> Option<PathBuf> {
        let candidates = [
            PathBuf::from(env!("CARGO_MANIFEST_DIR"))
                .join("../../third_party/span-coreml/2x_HFA2kSPAN.mlmodelc"),
            PathBuf::from(
                "/Users/dongsheng/Documents/Code/MyTools/PureComicNative/third_party/span-coreml/2x_HFA2kSPAN.mlmodelc",
            ),
        ];
        candidates.into_iter().find(|p| p.exists())
    }

    #[test]
    fn enhance_small_gradient_2x() {
        let Some(model) = smoke_model_path() else {
            return;
        };
        let _guard = tensor_coreml::test_lock();
        let dir = tempfile::tempdir().unwrap();
        // 500x300 crosses the 480px inner stride boundary (2 horizontal tiles)
        let mut img = RgbImage::new(500, 300);
        for y in 0..300 {
            for x in 0..500 {
                img.put_pixel(x, y, Rgb([(40 + x / 3) as u8, (80 + y / 2) as u8, 175]));
            }
        }
        let inp = dir.path().join("in.png");
        let out = dir.path().join("out.jpg");
        image::DynamicImage::ImageRgb8(img).save(&inp).unwrap();
        let engine = SpanCoreMlEngine::new(model);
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
            &CancellationToken::new(),
            infer_rgb,
        )
        .unwrap();
        let got = image::open(&out).unwrap().to_rgb8();
        assert_eq!(got.dimensions(), (1000, 600));
        let live = got.pixels().filter(|p| p.0[1] > 20 && p.0[2] > 20).count();
        assert!(live > 100_000, "output too dark live={live}");
        tensor_coreml::unload(SLOT_SPAN);
    }
}
