//! Single-page Before/After preview (shares GpuLock with batch jobs).

use crate::archive::{self, extract_page_native, extract_page_to_png};
use crate::config::AppConfig;
use crate::error::{AppError, AppResult};
use crate::job::{EnhanceOptions, SourceKind};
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
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hybrid_bw: Option<bool>,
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
        None => comic_engines::EngineKind::ApisrCoreMl,
    };
    if let Some(cm) = dto.cugan_model {
        o.cugan_model = cm;
    }
    if let Some(hb) = dto.hybrid_bw {
        o.hybrid_bw = hb;
    }
    Ok(o)
}

const PREVIEW_MAX_SIDE: u32 = 3200;
const PREVIEW_JPEG_QUALITY: u8 = 95;

fn preview_engine_params(opts: &EnhanceOptions) -> EnhanceParams {
    let mut opts = opts.clone();
    opts.normalize_realcugan();
    let mut params = opts.to_engine_params();
    if opts.engine.is_in_process_coreml() {
        params.output_format = Some("jpg".into());
        params.jpeg_quality = Some(PREVIEW_JPEG_QUALITY);
        params.fast_cache_encode = true;
        params.input_max_side = Some(crate::job::model_input_cap(
            opts.engine,
            opts.scale,
            opts.preset,
        ));
    }
    params
}

fn sniff_native_engine_ext(path: &Path) -> Option<&'static str> {
    use std::io::Read;
    let mut buf = [0u8; 16];
    let mut f = std::fs::File::open(path).ok()?;
    let n = f.read(&mut buf).ok()?;
    match crate::image_io::sniff_image_ext(&buf[..n]) {
        Some("jpg") => Some("jpg"),
        Some("png") => Some("png"),
        Some("webp") => Some("webp"),
        _ => None,
    }
}

fn ext_matches_native(path: &Path, native: &str) -> bool {
    let ext = path
        .extension()
        .and_then(|e| e.to_str())
        .map(|e| e.to_ascii_lowercase());
    matches!(
        (ext.as_deref(), native),
        (Some("jpg" | "jpeg"), "jpg") | (Some("png"), "png") | (Some("webp"), "webp")
    )
}

fn prepare_preview_before(
    source: &Path,
    kind: SourceKind,
    page_index: u32,
    page_name: &str,
    work: &Path,
    cfg: &AppConfig,
    prefer_native: bool,
) -> AppResult<PathBuf> {
    if prefer_native {
        match kind {
            SourceKind::Folder => {
                let src = source.join(page_name);
                if !crate::security::is_symlink_path(&src) {
                    if let Some(ext) = sniff_native_engine_ext(&src) {
                        if ext_matches_native(&src, ext) {
                            return Ok(src);
                        }
                        let dst = work.join(format!("before.{ext}"));
                        std::fs::copy(&src, &dst)?;
                        return Ok(dst);
                    }
                }
            }
            SourceKind::Zip | SourceKind::Cbz | SourceKind::Cbr | SourceKind::Cb7 => {
                let raw_ext = Path::new(page_name)
                    .extension()
                    .and_then(|e| e.to_str())
                    .map(|e| e.to_ascii_lowercase())
                    .unwrap_or_default();
                if crate::image_io::is_engine_native_ext(&raw_ext) {
                    let raw = work.join(format!("before.raw.{raw_ext}"));
                    if extract_page_native(source, kind, page_index, page_name, &raw, cfg).is_ok() {
                        if let Some(ext) = sniff_native_engine_ext(&raw) {
                            let dst = work.join(format!("before.{ext}"));
                            if std::fs::rename(&raw, &dst).is_ok() {
                                return Ok(dst);
                            }
                        }
                        let _ = std::fs::remove_file(&raw);
                    }
                }
            }
            _ => {}
        }
    }
    let before_png = work.join("before.png");
    extract_page_to_png(source, page_index, &before_png, cfg)?;
    Ok(before_png)
}

fn file_to_data_url_preview(path: &Path) -> AppResult<(String, u32, u32)> {
    // 若已是 JPEG 且长边不超过 PREVIEW_MAX_SIDE，直接读取原始字节转 Base64，避免二次编解码
    if let Ok(reader) = image::ImageReader::open(path).and_then(|r| r.with_guessed_format()) {
        if reader.format() == Some(image::ImageFormat::Jpeg) {
            if let Ok((orig_w, orig_h)) = reader.into_dimensions() {
                if orig_w > 0 && orig_h > 0 && orig_w.max(orig_h) <= PREVIEW_MAX_SIDE {
                    let bytes = std::fs::read(path)?;
                    let url = format!("data:image/jpeg;base64,{}", B64.encode(&bytes));
                    return Ok((url, orig_w, orig_h));
                }
            }
        }
    }

    let img = crate::image_io::load_image(path)?;
    let orig_w = img.width();
    let orig_h = img.height();
    let resized = if orig_w.max(orig_h) > PREVIEW_MAX_SIDE {
        comic_engines::resize_dynamic_lanczos3(&img, PREVIEW_MAX_SIDE, PREVIEW_MAX_SIDE)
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
    let mut opts = options_from_dto(options)?;
    opts.normalize_realcugan();
    let prefer_native = opts.engine.is_in_process_coreml();
    let engine_params = preview_engine_params(&opts);
    let source_buf = source.to_path_buf();
    let cfg_prep = cfg.clone();
    let (page_name, work, before_path, after_path) = tokio::task::spawn_blocking(move || {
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
        let before_path = match prepare_preview_before(
            &source_buf,
            v.kind,
            page_index,
            &page_name,
            &work,
            &cfg_prep,
            prefer_native,
        ) {
            Ok(p) => p,
            Err(e) => {
                let _ = std::fs::remove_dir_all(&work);
                return Err(e);
            }
        };
        let after_path = if prefer_native {
            work.join("after.jpg")
        } else {
            work.join("after.png")
        };
        Ok((page_name, work, before_path, after_path))
    })
    .await
    .map_err(|e| AppError::internal(format!("preview prep join: {e}")))??;

    let result = async {
        enhance_single_file(
            engine.clone(),
            gpu,
            before_path.clone(),
            after_path.clone(),
            engine_params,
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
            let (before_url, wb, hb) = file_to_data_url_preview(&before_path)?;
            let (after_url, wa, ha) = file_to_data_url_preview(&after_path)?;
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
    fn options_from_dto_defaults_to_apisr_coreml() {
        let opts = options_from_dto(None).unwrap();
        assert_eq!(opts.engine, comic_engines::EngineKind::ApisrCoreMl);
        let params = preview_engine_params(&opts);
        assert_eq!(params.output_format.as_deref(), Some("jpg"));
        assert_eq!(params.jpeg_quality, Some(95));
        assert!(params.fast_cache_encode);
        assert_eq!(params.input_max_side, Some(1920));
    }

    #[test]
    fn file_to_data_url_preview_passes_through_jpeg_under_limit() {
        let tmp = tempfile::tempdir().unwrap();
        let jpg = tmp.path().join("page.jpg");
        let img: ImageBuffer<Rgb<u8>, Vec<u8>> =
            ImageBuffer::from_pixel(120, 80, Rgb([21, 43, 65]));
        image::DynamicImage::ImageRgb8(img)
            .save_with_format(&jpg, image::ImageFormat::Jpeg)
            .unwrap();
        let raw_bytes = std::fs::read(&jpg).unwrap();

        let (url, w, h) = file_to_data_url_preview(&jpg).unwrap();
        assert_eq!((w, h), (120, 80));
        let b64 = url.strip_prefix("data:image/jpeg;base64,").unwrap();
        let served = B64.decode(b64).unwrap();
        assert_eq!(served, raw_bytes);
    }

    #[test]
    fn file_to_data_url_preview_downscales_large_images_while_preserving_original_dims() {
        let tmp = tempfile::tempdir().unwrap();
        let big = tmp.path().join("big.png");
        let img: ImageBuffer<Rgb<u8>, Vec<u8>> =
            ImageBuffer::from_pixel(4000, 2000, Rgb([12, 34, 56]));
        image::DynamicImage::ImageRgb8(img).save(&big).unwrap();

        let (url, w, h) = file_to_data_url_preview(&big).unwrap();
        assert_eq!((w, h), (4000, 2000));
        let b64 = url.strip_prefix("data:image/jpeg;base64,").unwrap();
        let bytes = B64.decode(b64).unwrap();
        let decoded = image::load_from_memory(&bytes).unwrap();
        assert_eq!(decoded.width().max(decoded.height()), PREVIEW_MAX_SIDE);
        assert_eq!(PREVIEW_MAX_SIDE, 3200);
        assert_eq!(PREVIEW_JPEG_QUALITY, 95);
    }

    #[test]
    fn prepare_preview_before_keeps_native_jpeg_for_folder_and_cbz() {
        use std::io::Write;
        use zip::write::SimpleFileOptions;
        use zip::ZipWriter;

        let tmp = tempfile::tempdir().unwrap();
        let cfg = AppConfig {
            work_root: tmp.path().join("work"),
            ..Default::default()
        };
        let folder = tmp.path().join("folder");
        std::fs::create_dir_all(&folder).unwrap();
        let jpg_path = folder.join("001.jpg");
        let img: ImageBuffer<Rgb<u8>, Vec<u8>> = ImageBuffer::from_pixel(64, 48, Rgb([7, 8, 9]));
        image::DynamicImage::ImageRgb8(img)
            .save_with_format(&jpg_path, image::ImageFormat::Jpeg)
            .unwrap();
        let jpg_bytes = std::fs::read(&jpg_path).unwrap();

        let work = tmp.path().join("work1");
        std::fs::create_dir_all(&work).unwrap();
        let before_folder =
            prepare_preview_before(&folder, SourceKind::Folder, 0, "001.jpg", &work, &cfg, true)
                .unwrap();
        assert_eq!(before_folder, jpg_path);

        let cbz = tmp.path().join("book.cbz");
        {
            let f = std::fs::File::create(&cbz).unwrap();
            let mut w = ZipWriter::new(f);
            w.start_file("001.jpg", SimpleFileOptions::default())
                .unwrap();
            w.write_all(&jpg_bytes).unwrap();
            w.finish().unwrap();
        }
        let work2 = tmp.path().join("work2");
        std::fs::create_dir_all(&work2).unwrap();
        let before_cbz =
            prepare_preview_before(&cbz, SourceKind::Cbz, 0, "001.jpg", &work2, &cfg, true)
                .unwrap();
        assert_eq!(before_cbz.extension().and_then(|e| e.to_str()), Some("jpg"));
        assert_eq!(std::fs::read(&before_cbz).unwrap(), jpg_bytes);
    }
}
