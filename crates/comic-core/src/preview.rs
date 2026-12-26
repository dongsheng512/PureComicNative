//! Single-page Before/After preview (shares GpuLock with batch jobs).

use crate::archive::{self, extract_page_to_png};
use crate::config::AppConfig;
use crate::error::{AppError, AppResult};
use crate::job::EnhanceOptions;
use crate::pipeline::GpuLock;
use base64::engine::general_purpose::STANDARD as B64;
use base64::Engine as _;
use comic_engines::{EnhanceBatchRequest, EnhanceParams, UpscaleEngine};
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use tokio_util::sync::CancellationToken;
use uuid::Uuid;

/// Single-image upscale: `input` path → `output` path. Shares the global GPU lock.
pub async fn enhance_single_file(
    engine: Arc<dyn UpscaleEngine>,
    gpu: GpuLock,
    input: PathBuf,
    output: PathBuf,
    params: EnhanceParams,
    cancel: CancellationToken,
) -> AppResult<()> {
    if !input.is_file() {
        return Err(AppError::invalid(format!(
            "输入图不存在: {}",
            input.display()
        )));
    }
    if let Some(parent) = output.parent() {
        std::fs::create_dir_all(parent)?;
    }
    if cancel.is_cancelled() {
        return Err(AppError::cancelled());
    }
    let _guard = gpu.lock().await;
    if cancel.is_cancelled() {
        return Err(AppError::cancelled());
    }
    engine
        .enhance_batch(
            EnhanceBatchRequest::SingleFile {
                input,
                output: output.clone(),
                params,
            },
            cancel,
        )
        .await?;
    if !output.is_file() {
        return Err(AppError::internal("增强输出未生成"));
    }
    Ok(())
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PreviewRequest {
    pub source: String,
    pub page_index: u32,
    #[serde(default)]
    pub options: Option<EnhanceOptionsDto>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EnhanceOptionsDto {
    pub preset: Option<String>,
    pub scale: Option<u8>,
    pub noise_level: Option<i8>,
    pub tta: Option<bool>,
    pub gpu_id: Option<i32>,
    pub engine: Option<String>,
    pub cugan_model: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PreviewResult {
    pub page_index: u32,
    pub page_name: String,
    /// data URL image/jpeg
    pub before_data_url: String,
    /// data URL image/jpeg
    pub after_data_url: String,
    pub width_before: u32,
    pub height_before: u32,
    pub width_after: u32,
    pub height_after: u32,
    pub engine: String,
}

pub(crate) fn options_from_dto(dto: Option<EnhanceOptionsDto>) -> AppResult<EnhanceOptions> {
    use comic_engines::{QualityPreset, ScaleFactor};
    let dto = dto.unwrap_or_default();
    let preset = match dto.preset.as_deref().unwrap_or("balanced") {
        "fast" => QualityPreset::Fast,
        "quality" => QualityPreset::Quality,
        _ => QualityPreset::Balanced,
    };
    let mut o = EnhanceOptions::from_preset(preset);
    if let Some(s) = dto.scale {
        o.scale = ScaleFactor::try_from_u8(s).map_err(AppError::invalid)?;
    }
    if let Some(n) = dto.noise_level {
        if !(-1..=3).contains(&n) {
            return Err(AppError::invalid("noise_level 须在 -1..=3"));
        }
        o.noise = n;
    }
    if let Some(tta) = dto.tta {
        o.tta = tta;
    }
    if let Some(g) = dto.gpu_id {
        o.gpu_id = Some(g);
    }
    o.engine = match dto.engine.as_deref() {
        Some(id) => crate::job::parse_engine_kind(id)?,
        None => comic_engines::EngineKind::RealCuganCoreMl,
    };
    if let Some(cm) = dto.cugan_model {
        o.cugan_model = cm;
    }
    Ok(o)
}

const PREVIEW_MAX_SIDE: u32 = 1600;
const PREVIEW_JPEG_QUALITY: u8 = 90;

fn file_to_data_url_preview(path: &Path) -> AppResult<(String, u32, u32)> {
    let img = crate::image_io::load_image(path)?;
    let orig_w = img.width();
    let orig_h = img.height();
    let resized = if orig_w.max(orig_h) > PREVIEW_MAX_SIDE {
        let scale = f64::from(PREVIEW_MAX_SIDE) / f64::from(orig_w.max(orig_h));
        let nw = (f64::from(orig_w) * scale).round().max(1.0) as u32;
        let nh = (f64::from(orig_h) * scale).round().max(1.0) as u32;
        img.resize_exact(nw, nh, image::imageops::FilterType::Triangle)
    } else {
        img
    };
    let rgb = resized.to_rgb8();
    let mut buf = Vec::new();
    {
        let mut enc =
            image::codecs::jpeg::JpegEncoder::new_with_quality(&mut buf, PREVIEW_JPEG_QUALITY);
        enc.encode_image(&rgb).map_err(|e| {
            AppError::new(crate::error::ErrorCode::DecodeFail, "预览编码失败")
                .with_detail(e.to_string())
        })?;
    }
    let url = format!("data:image/jpeg;base64,{}", B64.encode(&buf));
    Ok((url, orig_w, orig_h))
}

/// Run one-page enhance preview under the global GPU lock.
pub async fn preview_page(
    source: &Path,
    page_index: u32,
    options: Option<EnhanceOptionsDto>,
    engine: Arc<dyn UpscaleEngine>,
    gpu: GpuLock,
    cfg: &AppConfig,
) -> AppResult<PreviewResult> {
    let opts = options_from_dto(options)?;
    let source_buf = source.to_path_buf();
    let cfg_prep = cfg.clone();
    let (page_name, work, before_png, after_png) = tokio::task::spawn_blocking(move || {
        let v = archive::validate_source(&source_buf, &cfg_prep)?;
        if page_index as usize >= v.page_names.len() {
            return Err(AppError::invalid(format!(
                "页索引越界: {} (共 {} 页)",
                page_index, v.page_count
            )));
        }
        let page_name = v.page_names[page_index as usize].clone();
        let work = cfg_prep
            .work_root
            .join("preview")
            .join(Uuid::new_v4().to_string());
        std::fs::create_dir_all(&work)?;
        let before_png = work.join("before.png");
        let after_png = work.join("after.png");
        if let Err(e) = extract_page_to_png(&source_buf, page_index, &before_png, &cfg_prep) {
            let _ = std::fs::remove_dir_all(&work);
            return Err(e);
        }
        Ok((page_name, work, before_png, after_png))
    })
    .await
    .map_err(|e| AppError::internal(format!("preview prep join: {e}")))??;

    let result = async {
        enhance_single_file(
            engine.clone(),
            gpu,
            before_png.clone(),
            after_png.clone(),
            opts.to_engine_params(),
            CancellationToken::new(),
        )
        .await?;
        let engine_id = engine.status().id;
        let (
            before_data_url,
            width_before,
            height_before,
            after_data_url,
            width_after,
            height_after,
        ) = tokio::task::spawn_blocking(move || {
            let (before_url, wb, hb) = file_to_data_url_preview(&before_png)?;
            let (after_url, wa, ha) = file_to_data_url_preview(&after_png)?;
            Ok::<_, AppError>((before_url, wb, hb, after_url, wa, ha))
        })
        .await
        .map_err(|e| AppError::internal(format!("preview encode join: {e}")))??;
        Ok(PreviewResult {
            page_index,
            page_name,
            before_data_url,
            after_data_url,
            width_before,
            height_before,
            width_after,
            height_after,
            engine: engine_id,
        })
    }
    .await;
    let _ = tokio::task::spawn_blocking(move || {
        let _ = std::fs::remove_dir_all(&work);
    })
    .await;
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pipeline::new_gpu_lock;
    use comic_engines::MockEngine;
    use image::{ImageBuffer, Rgb};

    #[tokio::test]
    async fn preview_folder_page() {
        let tmp = tempfile::tempdir().unwrap();
        let src = tmp.path().join("pages");
        std::fs::create_dir_all(&src).unwrap();
        let img: ImageBuffer<Rgb<u8>, Vec<u8>> = ImageBuffer::from_pixel(16, 12, Rgb([3, 4, 5]));
        image::DynamicImage::ImageRgb8(img)
            .save(src.join("a.png"))
            .unwrap();

        let cfg = AppConfig {
            work_root: tmp.path().join("work"),
            ..Default::default()
        };
        cfg.ensure_dirs().unwrap();

        let engine: Arc<dyn UpscaleEngine> = Arc::new(MockEngine { delay_ms: 0 });
        let gpu = new_gpu_lock();
        let res = preview_page(
            &src,
            0,
            Some(EnhanceOptionsDto {
                preset: Some("fast".into()),
                scale: Some(2),
                ..Default::default()
            }),
            engine,
            gpu,
            &cfg,
        )
        .await
        .unwrap();
        assert!(res.before_data_url.starts_with("data:image/jpeg;base64,"));
        assert!(res.after_data_url.starts_with("data:image/jpeg;base64,"));
        assert_eq!(res.width_before, 16);
        assert_eq!(res.width_after, 32);
        assert_eq!(res.height_after, 24);
    }

    #[test]
    fn file_to_data_url_preview_downscales_large_images_while_preserving_original_dims() {
        let tmp = tempfile::tempdir().unwrap();
        let big = tmp.path().join("big.png");
        let img: ImageBuffer<Rgb<u8>, Vec<u8>> =
            ImageBuffer::from_pixel(2400, 1200, Rgb([12, 34, 56]));
        image::DynamicImage::ImageRgb8(img).save(&big).unwrap();

        let (url, w, h) = file_to_data_url_preview(&big).unwrap();
        assert_eq!((w, h), (2400, 1200));
        let b64 = url.strip_prefix("data:image/jpeg;base64,").unwrap();
        let bytes = B64.decode(b64).unwrap();
        let decoded = image::load_from_memory(&bytes).unwrap();
        assert_eq!(decoded.width().max(decoded.height()), PREVIEW_MAX_SIDE);
    }
}
