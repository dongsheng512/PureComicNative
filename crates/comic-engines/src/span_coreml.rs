//! In-process ModernSpanimationV1 SPAN 2× via Core ML (macOS). Fast, tone-accurate comic upscaling.

use crate::coreml_runner::InferContext;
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

fn infer_rgb(
    rgb: &RgbImage,
    ctx: InferContext,
    cancel: &CancellationToken,
) -> Result<RgbImage, EngineError> {
    tensor_coreml::enhance_rgb(SLOT_SPAN, SCALE, "SPAN", rgb, ctx.blend, cancel)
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
                version: Some("modernspanimation-v1-2x".into()),
                threads: None,
                mode: Some("Core ML".into()),
                is_mock: false,
            },
            EngineAvailability::MissingBinary => EngineStatus {
                id: LABEL.into(),
                available: false,
                detail: "未找到 SPAN Core ML 模型（2x_ModernSpanimationV1）".into(),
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
                .join("../../third_party/span-coreml/2x_ModernSpanimationV1.mlmodelc"),
            PathBuf::from(
                "/Users/dongsheng/Documents/Code/MyTools/PureComicNative/third_party/span-coreml/2x_ModernSpanimationV1.mlmodelc",
            ),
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
            true,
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

    #[test]
    fn tensor_tiling_single_and_multitile_blend_modes() {
        let Some(model) = smoke_model_path() else {
            return;
        };
        let _guard = tensor_coreml::test_lock();
        let engine = SpanCoreMlEngine::new(model);
        engine.load().unwrap();

        let make_gradient = |w: u32, h: u32| -> RgbImage {
            let mut img = RgbImage::new(w, h);
            for y in 0..h {
                for x in 0..w {
                    let r = (40 + (x * 160 / w.max(1))) as u8;
                    let g = (60 + (y * 140 / h.max(1))) as u8;
                    let b = (140 + ((x + y) % 40)) as u8;
                    img.put_pixel(x, y, Rgb([r, g, b]));
                }
            }
            img
        };

        let check_image = |got: &RgbImage, expected_w: u32, expected_h: u32, label: &str| {
            assert_eq!(got.dimensions(), (expected_w, expected_h), "{label} dims");
            // Check no black border strips along all four edges
            let edge_mean = |iter: Box<dyn Iterator<Item = &Rgb<u8>>>| -> f64 {
                let (sum, n) = iter.fold((0u64, 0u64), |(s, c), p| {
                    (s + p.0[0] as u64 + p.0[1] as u64 + p.0[2] as u64, c + 3)
                });
                sum as f64 / n.max(1) as f64
            };
            let top = edge_mean(Box::new((0..expected_w).map(|x| got.get_pixel(x, 0))));
            let bot = edge_mean(Box::new(
                (0..expected_w).map(|x| got.get_pixel(x, expected_h - 1)),
            ));
            let left = edge_mean(Box::new((0..expected_h).map(|y| got.get_pixel(0, y))));
            let right = edge_mean(Box::new(
                (0..expected_h).map(|y| got.get_pixel(expected_w - 1, y)),
            ));
            for (edge, val) in [("top", top), ("bot", bot), ("left", left), ("right", right)] {
                assert!(val > 40.0, "{label} {edge} border too dark: {val:.2}");
            }
        };

        let check_no_seam = |got: &RgbImage, col_x: u32, row_y: Option<u32>, label: &str| {
            let (w, h) = got.dimensions();
            let col_diff = |x: u32| -> f64 {
                let mut acc = 0u64;
                for y in 8..h - 8 {
                    let a = got.get_pixel(x - 1, y).0;
                    let b = got.get_pixel(x, y).0;
                    for k in 0..3 {
                        acc += (a[k] as i32 - b[k] as i32).unsigned_abs() as u64;
                    }
                }
                acc as f64 / ((h - 16) as f64 * 3.0)
            };
            let ref_diff = (col_diff(col_x - 40) + col_diff(col_x + 40)) * 0.5;
            let max_seam = (col_x.saturating_sub(24)..=(col_x + 24).min(w - 1))
                .map(col_diff)
                .fold(0.0f64, f64::max);
            assert!(
                max_seam <= ref_diff * 3.0 + 3.0,
                "{label} vertical seam jump at x={col_x}: max={max_seam:.2}, ref={ref_diff:.2}"
            );
            if let Some(ry) = row_y {
                let row_diff = |y: u32| -> f64 {
                    let mut acc = 0u64;
                    for x in 8..w - 8 {
                        let a = got.get_pixel(x, y - 1).0;
                        let b = got.get_pixel(x, y).0;
                        for k in 0..3 {
                            acc += (a[k] as i32 - b[k] as i32).unsigned_abs() as u64;
                        }
                    }
                    acc as f64 / ((w - 16) as f64 * 3.0)
                };
                let r_ref = (row_diff(ry - 40) + row_diff(ry + 40)) * 0.5;
                let r_max = (ry.saturating_sub(24)..=(ry + 24).min(h - 1))
                    .map(row_diff)
                    .fold(0.0f64, f64::max);
                assert!(
                    r_max <= r_ref * 3.0 + 3.0,
                    "{label} horizontal seam jump at y={ry}: max={r_max:.2}, ref={r_ref:.2}"
                );
            }
        };

        let cancel = CancellationToken::new();
        // 1. Single tile (<480): 320x240 -> 640x480
        let single = make_gradient(320, 240);
        for blend in [true, false] {
            let out = tensor_coreml::enhance_rgb(SLOT_SPAN, SCALE, "SPAN", &single, blend, &cancel)
                .unwrap();
            check_image(&out, 640, 480, &format!("single blend={blend}"));
        }

        // 2. Two horizontal edge-snapped tiles: 500x300 -> 1000x600
        let two_tile = make_gradient(500, 300);
        for blend in [true, false] {
            let out =
                tensor_coreml::enhance_rgb(SLOT_SPAN, SCALE, "SPAN", &two_tile, blend, &cancel)
                    .unwrap();
            let tag = format!("500x300 blend={blend}");
            check_image(&out, 1000, 600, &tag);
            // Midline between [0, 496) and [4, 500) is x=250 input -> x=500 output
            check_no_seam(&out, 500, None, &tag);
        }

        // 3. Multi-tile 2D (3x2): 1000x600 -> 2000x1200
        let multi = make_gradient(1000, 600);
        for blend in [true, false] {
            let out = tensor_coreml::enhance_rgb(SLOT_SPAN, SCALE, "SPAN", &multi, blend, &cancel)
                .unwrap();
            let tag = format!("1000x600 blend={blend}");
            check_image(&out, 2000, 1200, &tag);
            // x midlines: 488*2=976 (tile0/1), 740*2=1480 (tile1/2); y midline: 300*2=600
            check_no_seam(&out, 976, Some(600), &tag);
            check_no_seam(&out, 1480, Some(600), &tag);
        }

        tensor_coreml::unload(SLOT_SPAN);
    }
}
