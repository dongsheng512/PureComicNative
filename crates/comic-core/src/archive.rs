//! Folder / ZIP / CBZ import & export with safety limits.
//! ComicInfo.xml is byte-preserved when present.

use crate::config::AppConfig;
use crate::error::{AppError, AppResult};
use crate::image_io::{self, is_image_path};
use crate::job::{ImageFormat, JobManifest, OutputContainer, PageRecord, PageStatus, SourceKind};
use crate::natural_sort::natural_cmp;
use crate::security::{check_entry_limits, sanitize_entry_path};
use std::fs::File;
use std::io::{Read, Seek, Write};
use std::path::{Path, PathBuf};
use walkdir::WalkDir;
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipArchive, ZipWriter};

#[derive(Debug, Clone, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ValidateResult {
    pub kind: SourceKind,
    pub page_count: u32,
    pub has_comic_info: bool,
    pub warnings: Vec<String>,
    pub page_names: Vec<String>,
}

/// Finder / Windows 夹带的非页面条目（解压进阅读器会变成「乱码页」）。
pub(crate) fn is_ignored_archive_entry(name: &str) -> bool {
    name.replace('\\', "/").split('/').any(|part| {
        if part.is_empty() {
            return false;
        }
        let lower = part.to_ascii_lowercase();
        lower == "__macosx"
            || lower == "thumbs.db"
            || lower == "desktop.ini"
            || part.starts_with('.')
    })
}

/// ZIP 本地文件名：无 Language encoding bit 时 zip crate 按 CP437 解。
/// macOS 压缩工具常写 UTF-8 却不置位；中文 Windows 则多为 GBK/GB18030。
pub(crate) fn decode_zip_name(raw: &[u8]) -> String {
    let s = if let Ok(s) = std::str::from_utf8(raw) {
        s.to_string()
    } else if let Some(cow) =
        encoding_rs::GB18030.decode_without_bom_handling_and_without_replacement(raw)
    {
        cow.into_owned()
    } else {
        String::from_utf8_lossy(raw).into_owned()
    };
    s.replace('\\', "/")
}

fn zip_entry_name(entry: &zip::read::ZipFile<'_>) -> String {
    decode_zip_name(entry.name_raw())
}

fn find_zip_entry_index<R: Read + Seek>(
    archive: &mut ZipArchive<R>,
    want: &str,
) -> AppResult<usize> {
    let want = want.replace('\\', "/");
    for i in 0..archive.len() {
        let entry = archive
            .by_index(i)
            .map_err(|e| AppError::internal(format!("zip 条目: {e}")))?;
        if entry.is_dir() {
            continue;
        }
        let decoded = zip_entry_name(&entry);
        if decoded == want || entry.name().replace('\\', "/") == want {
            return Ok(i);
        }
    }
    Err(AppError::not_found(format!("压缩包中找不到页: {want}")))
}

pub fn validate_source(path: &Path, cfg: &AppConfig) -> AppResult<ValidateResult> {
    let kind = SourceKind::detect(path);
    match kind {
        SourceKind::Folder => validate_folder(path),
        SourceKind::Zip | SourceKind::Cbz => validate_zip(path, cfg),
        SourceKind::Epub => validate_epub(path, cfg),
        SourceKind::Mobi => validate_mobi(path),
        SourceKind::Cbr => validate_cbr(path, cfg),
        SourceKind::Cb7 => validate_cb7(path, cfg),
        SourceKind::Pdf => validate_pdf(path),
        SourceKind::Unknown => Err(AppError::unsupported(
            "不支持的格式；请使用 Folder / ZIP / CBZ / CBR / CB7 / 7Z / EPUB / MOBI / PDF",
        )),
    }
}

fn validate_cb7(path: &Path, cfg: &AppConfig) -> AppResult<ValidateResult> {
    let (page_names, has_comic_info, warnings) = crate::sevenz::list_7z_images(cfg, path)?;
    Ok(ValidateResult {
        kind: SourceKind::Cb7,
        page_count: page_names.len() as u32,
        has_comic_info,
        warnings,
        page_names,
    })
}

fn validate_pdf(path: &Path) -> AppResult<ValidateResult> {
    let page_names = crate::pdf_render::list_pdf_page_names(path)?;
    Ok(ValidateResult {
        kind: SourceKind::Pdf,
        page_count: page_names.len() as u32,
        has_comic_info: false,
        warnings: Vec::new(),
        page_names,
    })
}

fn validate_cbr(path: &Path, cfg: &AppConfig) -> AppResult<ValidateResult> {
    let (page_names, has_comic_info, warnings) = crate::unrar::list_rar_images(cfg, path)?;
    Ok(ValidateResult {
        kind: SourceKind::Cbr,
        page_count: page_names.len() as u32,
        has_comic_info,
        warnings,
        page_names,
    })
}

fn validate_epub(path: &Path, cfg: &AppConfig) -> AppResult<ValidateResult> {
    let (page_names, warnings) = crate::ebook::list_epub_images(path, cfg)?;
    Ok(ValidateResult {
        kind: SourceKind::Epub,
        page_count: page_names.len() as u32,
        has_comic_info: false,
        warnings,
        page_names,
    })
}

fn validate_mobi(path: &Path) -> AppResult<ValidateResult> {
    let page_names = crate::ebook::list_mobi_image_names(path)?;
    Ok(ValidateResult {
        kind: SourceKind::Mobi,
        page_count: page_names.len() as u32,
        has_comic_info: false,
        warnings: vec!["MOBI/AZW 导出将为 CBZ/文件夹（不回写 Kindle 格式）".into()],
        page_names,
    })
}

fn validate_folder(path: &Path) -> AppResult<ValidateResult> {
    if !path.is_dir() {
        return Err(AppError::not_found("路径不是文件夹"));
    }
    let mut names = collect_folder_images(path)?;
    names.sort_by(|a, b| natural_cmp(a, b));
    Ok(ValidateResult {
        kind: SourceKind::Folder,
        page_count: names.len() as u32,
        has_comic_info: path.join("ComicInfo.xml").is_file(),
        warnings: vec![],
        page_names: names,
    })
}

fn collect_folder_images(root: &Path) -> AppResult<Vec<String>> {
    let mut names = Vec::new();
    for entry in WalkDir::new(root).into_iter().filter_map(|e| e.ok()) {
        let p = entry.path();
        // symlink 页会把根外文件内容带进导出物，直接跳过
        if p.is_file() && !crate::security::is_symlink_path(p) && is_image_path(p) {
            let rel = p
                .strip_prefix(root)
                .unwrap_or(p)
                .to_string_lossy()
                .replace('\\', "/");
            if is_ignored_archive_entry(&rel) {
                continue;
            }
            names.push(rel);
        }
    }
    if names.is_empty() {
        return Err(AppError::unsupported("文件夹中未找到图片"));
    }
    Ok(names)
}

fn validate_zip(path: &Path, cfg: &AppConfig) -> AppResult<ValidateResult> {
    let file = File::open(path)?;
    let mut archive = ZipArchive::new(file)
        .map_err(|e| AppError::unsupported(format!("无法打开 ZIP/CBZ: {e}")))?;
    let mut page_names = Vec::new();
    let mut has_comic_info = false;
    let mut total_uncomp = 0u64;
    let mut warnings = Vec::new();

    for i in 0..archive.len() {
        let entry = archive
            .by_index(i)
            .map_err(|e| AppError::internal(format!("读取 zip 条目失败: {e}")))?;
        let name = zip_entry_name(&entry);
        if name.ends_with('/') || is_ignored_archive_entry(&name) {
            continue;
        }
        // symlink / unix mode check — zip crate may not always flag; reject absolute etc.
        let safe = match sanitize_entry_path(&name) {
            Ok(p) => p,
            Err(_) => {
                warnings.push(format!("跳过非法路径条目: {name}"));
                continue;
            }
        };
        let safe_str = safe.to_string_lossy().replace('\\', "/");
        let uncomp = entry.size();
        let comp = entry.compressed_size();
        // 单条失败不整包拒绝（线稿高压缩比页常见）；仍累计体积用于总量上限
        if let Err(e) = check_entry_limits(cfg, i as u32, comp, uncomp, total_uncomp) {
            warnings.push(format!("跳过条目 {safe_str}: {}", e.message));
            continue;
        }
        total_uncomp = total_uncomp.saturating_add(uncomp);

        if safe_str.eq_ignore_ascii_case("ComicInfo.xml") || safe_str.ends_with("/ComicInfo.xml") {
            has_comic_info = true;
            continue;
        }
        if is_image_path(Path::new(&safe_str)) {
            page_names.push(safe_str);
        } else if !safe_str.eq_ignore_ascii_case("comicinfo.xml") {
            // ignore non-image
        }
    }

    page_names.sort_by(|a, b| natural_cmp(a, b));
    if page_names.is_empty() {
        return Err(AppError::unsupported("压缩包中未找到图片页"));
    }
    if page_names.len() as u32 > cfg.max_archive_entries {
        warnings.push("页数接近上限".into());
    }

    Ok(ValidateResult {
        kind: SourceKind::detect(path),
        page_count: page_names.len() as u32,
        has_comic_info,
        warnings,
        page_names,
    })
}

/// Copy one ZIP/CBZ entry to `dest` without decode/re-encode.
/// 写 tmp + 原子 rename：并发同页或崩溃都不会留下半截文件。
pub fn extract_zip_entry_raw(source: &Path, name: &str, dest: &Path) -> AppResult<()> {
    if let Some(parent) = dest.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let file = File::open(source)?;
    let mut archive =
        ZipArchive::new(file).map_err(|e| AppError::unsupported(format!("无法打开压缩包: {e}")))?;
    let idx = find_zip_entry_index(&mut archive, name)?;
    let mut entry = archive
        .by_index(idx)
        .map_err(|e| AppError::internal(format!("读取页失败: {e}")))?;
    let declared = entry.size();
    let tmp = unique_tmp_sibling(dest);
    let mut f = File::create(&tmp)?;
    if let Err(e) = copy_limited(&mut entry, &mut f, declared) {
        drop(f);
        let _ = std::fs::remove_file(&tmp);
        return Err(e);
    }
    drop(f);
    std::fs::rename(&tmp, dest)?;
    Ok(())
}

/// 带上限的流拷贝：条目声明的未压缩大小与真实流不符（zip 炸弹）时拒绝。
fn copy_limited<R: Read, W: Write>(reader: R, writer: &mut W, declared: u64) -> AppResult<u64> {
    let copied = std::io::copy(&mut reader.take(declared.saturating_add(1)), writer)?;
    if copied > declared {
        return Err(AppError::invalid(
            "压缩包条目实际大小超过声明值，已中止解压",
        ));
    }
    Ok(copied)
}

/// Batch-extract multiple pages from a ZIP/CBZ/EPUB opening the archive only once
/// and building an O(1) entry lookup table. Each target is written to a temp sibling
/// and atomically renamed into place.
pub fn extract_zip_entries_raw_batch(source: &Path, items: &[(&str, &Path)]) -> AppResult<()> {
    if items.is_empty() {
        return Ok(());
    }
    let file = File::open(source)?;
    let mut archive =
        ZipArchive::new(file).map_err(|e| AppError::internal(format!("打开压缩包失败: {e}")))?;
    let mut index_map = std::collections::HashMap::with_capacity(archive.len());
    let mut ci_map = std::collections::HashMap::with_capacity(archive.len());
    for i in 0..archive.len() {
        let entry = archive
            .by_index(i)
            .map_err(|e| AppError::internal(format!("zip 条目: {e}")))?;
        if entry.is_dir() {
            continue;
        }
        let decoded = zip_entry_name(&entry);
        let raw_name = entry.name().replace('\\', "/");
        index_map.entry(decoded.clone()).or_insert(i);
        index_map.entry(raw_name).or_insert(i);
        ci_map.entry(decoded.to_ascii_lowercase()).or_insert(i);
    }
    for (want, dest) in items {
        if dest.is_file() && image_io::file_looks_like_image(dest) {
            continue;
        }
        if let Some(parent) = dest.parent() {
            std::fs::create_dir_all(parent)?;
        }
        let norm = want.replace('\\', "/");
        let zip_idx = index_map
            .get(&norm)
            .or_else(|| ci_map.get(&norm.to_ascii_lowercase()))
            .copied()
            .ok_or_else(|| AppError::not_found(format!("压缩包中找不到页: {want}")))?;
        let tmp = unique_tmp_sibling(dest);
        let res = (|| -> AppResult<()> {
            let mut entry = archive
                .by_index(zip_idx)
                .map_err(|e| AppError::internal(format!("读取页失败: {e}")))?;
            let declared = entry.size();
            let mut out = File::create(&tmp)?;
            copy_limited(&mut entry, &mut out, declared)?;
            Ok(())
        })();
        if let Err(e) = res {
            let _ = std::fs::remove_file(&tmp);
            return Err(e);
        }
        std::fs::rename(&tmp, dest)?;
    }
    Ok(())
}

/// Extract one page as original bytes (jpg/png/webp stay as-is) for the reader.
/// 统一写 tmp + 原子 rename：半截文件不会成为命中缓存，并发同页也不会交错损坏。
pub fn extract_page_native(
    source: &Path,
    kind: SourceKind,
    page_index: u32,
    page_name: &str,
    dest: &Path,
    cfg: &AppConfig,
) -> AppResult<()> {
    if dest.is_file() {
        if image_io::file_looks_like_image(dest) {
            return Ok(());
        }
        let _ = std::fs::remove_file(dest);
    }
    if let Some(parent) = dest.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let tmp = unique_tmp_sibling(dest);
    let result = (|| -> AppResult<()> {
        match kind {
            SourceKind::Folder => {
                let src = source.join(page_name);
                if image_io::is_engine_native_path(&src) {
                    std::fs::copy(&src, &tmp)?;
                } else {
                    image_io::convert_file_to_engine_png(&src, &tmp)?;
                }
            }
            SourceKind::Zip | SourceKind::Cbz => {
                extract_zip_entry_raw(source, page_name, &tmp)?;
            }
            SourceKind::Epub => {
                crate::ebook::extract_epub_page_raw(source, page_name, &tmp)?;
            }
            SourceKind::Cbr => {
                crate::unrar::extract_rar_file(cfg, source, page_name, &tmp)?;
            }
            SourceKind::Cb7 => {
                crate::sevenz::extract_7z_file(cfg, source, page_name, &tmp)?;
            }
            SourceKind::Pdf => {
                crate::pdf_render::render_page_png(
                    source,
                    page_index,
                    crate::pdf_render::DEFAULT_PDF_MAX_LONG_SIDE,
                    &tmp,
                )?;
            }
            SourceKind::Mobi => {
                crate::ebook::extract_mobi_page_index(source, page_index as usize, &tmp, cfg)?;
            }
            other => {
                return Err(AppError::unsupported(format!("无法抽取原图: {other:?}")));
            }
        }
        Ok(())
    })();
    if let Err(e) = result {
        let _ = std::fs::remove_file(&tmp);
        return Err(e);
    }
    std::fs::rename(&tmp, dest)?;
    Ok(())
}

/// Extract a single page (by index in natural order) to a PNG path for preview.
pub fn extract_page_to_png(
    source: &Path,
    page_index: u32,
    dest_png: &Path,
    cfg: &AppConfig,
) -> AppResult<()> {
    if let Some(parent) = dest_png.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let v = validate_source(source, cfg)?;
    if page_index as usize >= v.page_names.len() {
        return Err(AppError::invalid(format!(
            "页索引越界: {} / {}",
            page_index, v.page_count
        )));
    }
    let name = &v.page_names[page_index as usize];
    match v.kind {
        SourceKind::Folder => {
            let src = source.join(name);
            image_io::convert_file_to_engine_png(&src, dest_png)?;
        }
        SourceKind::Zip | SourceKind::Cbz => {
            extract_zip_entry_to_png(source, name, dest_png)?;
        }
        SourceKind::Epub => {
            crate::ebook::extract_epub_page(source, name, dest_png)?;
        }
        SourceKind::Mobi => {
            crate::ebook::extract_mobi_page_index(source, page_index as usize, dest_png, cfg)?;
        }
        SourceKind::Pdf => {
            crate::pdf_render::render_page_png(
                source,
                page_index,
                crate::pdf_render::DEFAULT_PDF_MAX_LONG_SIDE,
                dest_png,
            )?;
        }
        SourceKind::Cb7 => {
            let ext = Path::new(name)
                .extension()
                .and_then(|e| e.to_str())
                .unwrap_or("bin");
            let tmp = dest_png.with_extension(format!("raw.{ext}"));
            crate::sevenz::extract_7z_file(cfg, source, name, &tmp)?;
            let r = image_io::convert_file_to_engine_png(&tmp, dest_png);
            let _ = std::fs::remove_file(&tmp);
            r?;
        }
        SourceKind::Cbr => {
            let name = &v.page_names[page_index as usize];
            let ext = Path::new(name)
                .extension()
                .and_then(|e| e.to_str())
                .unwrap_or("bin");
            let tmp = dest_png.with_extension(format!("raw.{ext}"));
            crate::unrar::extract_rar_file(cfg, source, name, &tmp)?;
            image_io::convert_file_to_engine_png(&tmp, dest_png)?;
            let _ = std::fs::remove_file(&tmp);
        }
        other => {
            return Err(AppError::unsupported(format!("无法预览: {other:?}")));
        }
    }
    Ok(())
}

fn extract_zip_entry_to_png(source: &Path, name: &str, dest_png: &Path) -> AppResult<()> {
    let file = File::open(source)?;
    let mut archive =
        ZipArchive::new(file).map_err(|e| AppError::unsupported(format!("无法打开压缩包: {e}")))?;
    let idx = find_zip_entry_index(&mut archive, name)?;
    let mut entry = archive
        .by_index(idx)
        .map_err(|e| AppError::internal(format!("读取页失败: {e}")))?;
    let ext = Path::new(name)
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("bin");
    let tmp = dest_png.with_extension(format!("raw.{ext}"));
    if let Some(parent) = tmp.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let declared = entry.size();
    {
        let mut f = File::create(&tmp)?;
        copy_limited(&mut entry, &mut f, declared)?;
    }
    image_io::convert_file_to_engine_png(&tmp, dest_png)?;
    let _ = std::fs::remove_file(&tmp);
    Ok(())
}

/// Called during extract with (pages_done_so_far, pages_total, current_name).
/// `pages_done` here means **extracted** count (not yet enhanced).
pub type ExtractProgressCb<'a> = dyn FnMut(u32, u32, Option<&str>) + Send + 'a;

/// 取消时各提取循环尽快退出（不等待整本解压完）。
pub fn extract_cancelled(cancel: Option<&std::sync::atomic::AtomicBool>) -> bool {
    cancel
        .map(|c| c.load(std::sync::atomic::Ordering::Relaxed))
        .unwrap_or(false)
}

/// Extract pages into `manifest.in_dir()` as sequential PNGs for the engine.
/// Invokes `on_progress` after total is known and after each page is written.
pub fn extract_to_workdir(
    manifest: &mut JobManifest,
    cfg: &AppConfig,
    on_progress: Option<&mut ExtractProgressCb<'_>>,
    cancel: Option<&std::sync::atomic::AtomicBool>,
) -> AppResult<()> {
    std::fs::create_dir_all(manifest.in_dir())?;
    std::fs::create_dir_all(manifest.out_dir())?;
    std::fs::create_dir_all(manifest.meta_dir())?;

    match manifest.source.kind {
        SourceKind::Folder => extract_folder(manifest, cfg, on_progress, cancel)?,
        SourceKind::Zip | SourceKind::Cbz => extract_zip(manifest, cfg, on_progress, cancel)?,
        SourceKind::Epub => extract_epub(manifest, cfg, on_progress, cancel)?,
        SourceKind::Mobi => extract_mobi(manifest, cfg, on_progress, cancel)?,
        SourceKind::Cbr => extract_cbr(manifest, cfg, on_progress, cancel)?,
        SourceKind::Cb7 => extract_cb7(manifest, cfg, on_progress, cancel)?,
        SourceKind::Pdf => extract_pdf(manifest, cfg, on_progress, cancel)?,
        other => {
            return Err(AppError::unsupported(format!("无法解压: {other:?}")));
        }
    }
    // Final: pages are Pending for enhance; extract progress used pages_done as extracted count.
    // Reset pages_done to 0 for enhance stage (none Done yet).
    manifest.refresh_stats();
    Ok(())
}

fn report_extract(
    on_progress: Option<&mut ExtractProgressCb<'_>>,
    done: u32,
    total: u32,
    name: Option<&str>,
    manifest: &mut JobManifest,
) {
    manifest.stats.pages_done = done;
    manifest.stats.pages_total = total;
    if let Some(cb) = on_progress {
        cb(done, total, name);
    }
}

fn extract_cb7(
    manifest: &mut JobManifest,
    cfg: &AppConfig,
    mut on_progress: Option<&mut ExtractProgressCb<'_>>,
    cancel: Option<&std::sync::atomic::AtomicBool>,
) -> AppResult<()> {
    struct RemoveDirGuard(PathBuf);
    impl Drop for RemoveDirGuard {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    let (names, _, _) = crate::sevenz::list_7z_images(cfg, &manifest.source.path)?;
    let total = names.len() as u32;
    report_extract(
        on_progress.as_deref_mut(),
        0,
        total,
        Some("解压 7Z/CB7 压缩包…"),
        manifest,
    );
    if extract_cancelled(cancel) {
        return Err(AppError::cancelled());
    }

    // 单次 bsdtar 整包解压，避免实心 7z 逐页提取导致 O(N²) 重复解压
    let raw_dir = manifest
        .workdir
        .join(format!("_cb7_{}", uuid::Uuid::new_v4()));
    let _cleanup = RemoveDirGuard(raw_dir.clone());
    crate::sevenz::extract_7z_all(cfg, &manifest.source.path, &raw_dir, cancel)?;

    let in_dir = manifest.in_dir();
    let out_dir = manifest.out_dir();
    let mut pages = Vec::with_capacity(names.len());
    for (idx, name) in names.iter().enumerate() {
        if extract_cancelled(cancel) {
            return Err(AppError::cancelled());
        }
        let orig_ext = Path::new(name)
            .extension()
            .and_then(|e| e.to_str())
            .unwrap_or("bin");
        let (in_path, out_path) =
            engine_page_paths(&in_dir, &out_dir, idx, name, manifest.output.image_format);
        let safe = sanitize_entry_path(name)?;
        let extracted = raw_dir.join(&safe);
        if extracted.is_file() && !crate::security::is_symlink_path(&extracted) {
            if image_io::is_engine_native_ext(orig_ext) {
                if std::fs::rename(&extracted, &in_path).is_err() {
                    std::fs::copy(&extracted, &in_path)?;
                }
            } else {
                image_io::convert_file_to_engine_png(&extracted, &in_path)?;
            }
        } else if image_io::is_engine_native_ext(orig_ext) {
            crate::sevenz::extract_7z_file_with_cancel(
                cfg,
                &manifest.source.path,
                name,
                &in_path,
                cancel,
            )?;
        } else {
            let tmp = in_dir.join(format!("_raw_{idx:05}.{orig_ext}"));
            crate::sevenz::extract_7z_file_with_cancel(
                cfg,
                &manifest.source.path,
                name,
                &tmp,
                cancel,
            )?;
            image_io::convert_file_to_engine_png(&tmp, &in_path)?;
            let _ = std::fs::remove_file(&tmp);
        }
        pages.push(PageRecord {
            index: idx as u32,
            name: name.clone(),
            status: PageStatus::Pending,
            in_path: Some(in_path),
            out_path: Some(out_path),
            error: None,
        });
        report_extract(
            on_progress.as_deref_mut(),
            (idx + 1) as u32,
            total,
            Some(name),
            manifest,
        );
    }
    manifest.pages = pages;
    Ok(())
}

fn run_extract_parallel<T: Send>(concurrency: usize, op: impl FnOnce() -> T + Send) -> T {
    let threads = concurrency.max(1);
    if threads < rayon::current_num_threads() {
        if let Ok(pool) = rayon::ThreadPoolBuilder::new().num_threads(threads).build() {
            return pool.install(op);
        }
    }
    op()
}

fn extract_pdf(
    manifest: &mut JobManifest,
    cfg: &AppConfig,
    mut on_progress: Option<&mut ExtractProgressCb<'_>>,
    cancel: Option<&std::sync::atomic::AtomicBool>,
) -> AppResult<()> {
    use rayon::prelude::*;

    const PDF_CHUNK: usize = 4;

    let names = crate::pdf_render::list_pdf_page_names(&manifest.source.path)?;
    let total = names.len() as u32;
    report_extract(on_progress.as_deref_mut(), 0, total, None, manifest);
    let source_path = manifest.source.path.clone();
    let img_fmt = manifest.output.image_format;
    let in_dir = manifest.in_dir();
    let out_dir = manifest.out_dir();
    let indexed: Vec<(usize, String)> = names.into_iter().enumerate().collect();
    let mut pages = Vec::with_capacity(indexed.len());

    // 按 4 页分块并行栅格化（CoreGraphics CGPDFDocument 线程安全），块间检查取消并汇报进度
    for chunk in indexed.chunks(PDF_CHUNK) {
        if extract_cancelled(cancel) {
            return Err(AppError::cancelled());
        }
        let chunk_results: Vec<AppResult<PageRecord>> =
            run_extract_parallel(cfg.extract_concurrency, || {
                chunk
                    .par_iter()
                    .map(|(idx, name)| {
                        if extract_cancelled(cancel) {
                            return Err(AppError::cancelled());
                        }
                        let (in_path, out_path) =
                            engine_page_paths(&in_dir, &out_dir, *idx, name, img_fmt);
                        crate::pdf_render::render_page_png(
                            &source_path,
                            *idx as u32,
                            crate::pdf_render::DEFAULT_PDF_MAX_LONG_SIDE,
                            &in_path,
                        )?;
                        Ok(PageRecord {
                            index: *idx as u32,
                            name: name.clone(),
                            status: PageStatus::Pending,
                            in_path: Some(in_path),
                            out_path: Some(out_path),
                            error: None,
                        })
                    })
                    .collect()
            });

        for r in chunk_results {
            let page = r?;
            let page_name = page.name.clone();
            pages.push(page);
            report_extract(
                on_progress.as_deref_mut(),
                pages.len() as u32,
                total,
                Some(&page_name),
                manifest,
            );
        }
    }
    if extract_cancelled(cancel) {
        return Err(AppError::cancelled());
    }
    manifest.pages = pages;
    Ok(())
}

fn extract_epub(
    manifest: &mut JobManifest,
    cfg: &AppConfig,
    mut on_progress: Option<&mut ExtractProgressCb<'_>>,
    cancel: Option<&std::sync::atomic::AtomicBool>,
) -> AppResult<()> {
    let (names, _warnings) = crate::ebook::list_epub_images(&manifest.source.path, cfg)?;
    let total = names.len() as u32;
    report_extract(on_progress.as_deref_mut(), 0, total, None, manifest);

    // 单次打开 EPUB ZIP 并建立 O(1) 索引表，避免逐页重复打开/扫描目录
    let file = File::open(&manifest.source.path)?;
    let mut archive = ZipArchive::new(file)
        .map_err(|e| AppError::unsupported(format!("无法打开 EPUB（需为 ZIP 包）: {e}")))?;
    let mut exact_map: std::collections::HashMap<String, usize> =
        std::collections::HashMap::with_capacity(archive.len());
    let mut lower_map: std::collections::HashMap<String, usize> =
        std::collections::HashMap::with_capacity(archive.len());
    for i in 0..archive.len() {
        let Ok(entry) = archive.by_index(i) else {
            continue;
        };
        if entry.is_dir() {
            continue;
        }
        let decoded = zip_entry_name(&entry);
        let raw_norm = entry.name().replace('\\', "/");
        if let Ok(safe) = sanitize_entry_path(&decoded) {
            let safe_str = safe.to_string_lossy().replace('\\', "/");
            lower_map.entry(safe_str.to_ascii_lowercase()).or_insert(i);
            exact_map.entry(safe_str).or_insert(i);
        }
        lower_map.entry(decoded.to_ascii_lowercase()).or_insert(i);
        exact_map.entry(decoded).or_insert(i);
        exact_map.entry(raw_norm).or_insert(i);
    }

    let in_dir = manifest.in_dir();
    let out_dir = manifest.out_dir();
    let mut pages = Vec::with_capacity(names.len());
    for (idx, name) in names.iter().enumerate() {
        if extract_cancelled(cancel) {
            return Err(AppError::cancelled());
        }
        let want = name.replace('\\', "/");
        let zip_idx = exact_map
            .get(&want)
            .or_else(|| lower_map.get(&want.to_ascii_lowercase()))
            .copied()
            .ok_or_else(|| AppError::not_found(format!("EPUB 中找不到页: {name}")))?;

        let mut entry = archive
            .by_index(zip_idx)
            .map_err(|e| AppError::internal(format!("读取 EPUB 页失败: {e}")))?;
        let orig_ext = Path::new(name)
            .extension()
            .and_then(|e| e.to_str())
            .unwrap_or("bin");
        let (in_path, out_path) =
            engine_page_paths(&in_dir, &out_dir, idx, name, manifest.output.image_format);
        let declared = entry.size();
        if image_io::is_engine_native_ext(orig_ext) {
            let mut f = File::create(&in_path)?;
            copy_limited(&mut entry, &mut f, declared)?;
        } else {
            let tmp = in_dir.join(format!("_raw_{idx:05}.{orig_ext}"));
            {
                let mut f = File::create(&tmp)?;
                copy_limited(&mut entry, &mut f, declared)?;
            }
            image_io::convert_file_to_engine_png(&tmp, &in_path)?;
            let _ = std::fs::remove_file(&tmp);
        }
        pages.push(PageRecord {
            index: idx as u32,
            name: name.clone(),
            status: PageStatus::Pending,
            in_path: Some(in_path),
            out_path: Some(out_path),
            error: None,
        });
        report_extract(
            on_progress.as_deref_mut(),
            (idx + 1) as u32,
            total,
            Some(name),
            manifest,
        );
    }
    manifest.pages = pages;
    Ok(())
}

fn extract_mobi(
    manifest: &mut JobManifest,
    cfg: &AppConfig,
    mut on_progress: Option<&mut ExtractProgressCb<'_>>,
    cancel: Option<&std::sync::atomic::AtomicBool>,
) -> AppResult<()> {
    use rayon::prelude::*;

    let source_path = manifest.source.path.clone();
    let in_dir = manifest.in_dir();
    let out_dir = manifest.out_dir();
    let img_fmt = manifest.output.image_format;
    let concurrency = cfg.extract_concurrency;

    let (pages, total_count, names) =
        crate::ebook::with_mobi_image_slices(&source_path, |items| {
            let total = items.len() as u32;
            report_extract(
                on_progress.as_deref_mut(),
                0,
                total,
                Some("解析 MOBI…"),
                manifest,
            );

            let results: Vec<AppResult<(String, PageRecord)>> =
                run_extract_parallel(concurrency, || {
                    items
                        .par_iter()
                        .enumerate()
                        .map(|(idx, (name, bytes))| {
                            if extract_cancelled(cancel) {
                                return Err(AppError::cancelled());
                            }
                            let (in_path, out_path) =
                                engine_page_paths(&in_dir, &out_dir, idx, name, img_fmt);
                            crate::ebook::write_mobi_engine_input(bytes, &in_path)?;
                            Ok((
                                name.clone(),
                                PageRecord {
                                    index: idx as u32,
                                    name: name.clone(),
                                    status: PageStatus::Pending,
                                    in_path: Some(in_path),
                                    out_path: Some(out_path),
                                    error: None,
                                },
                            ))
                        })
                        .collect()
                });

            let mut pages = Vec::with_capacity(results.len());
            let mut names = Vec::with_capacity(results.len());
            for r in results {
                let (name, page) = r?;
                names.push(name);
                pages.push(page);
            }
            Ok((pages, total, names))
        })?;

    for (i, name) in names.iter().enumerate() {
        report_extract(
            on_progress.as_deref_mut(),
            (i + 1) as u32,
            total_count,
            Some(name),
            manifest,
        );
    }
    if extract_cancelled(cancel) {
        return Err(AppError::cancelled());
    }
    manifest.pages = pages;
    Ok(())
}

fn extract_cbr(
    manifest: &mut JobManifest,
    cfg: &AppConfig,
    mut on_progress: Option<&mut ExtractProgressCb<'_>>,
    cancel: Option<&std::sync::atomic::AtomicBool>,
) -> AppResult<()> {
    use rayon::prelude::*;

    let (names, has_ci, _warnings) = crate::unrar::list_rar_images(cfg, &manifest.source.path)?;
    let raw_dir = manifest.workdir.join("rar_raw");

    // 需要落盘的条目 = 图片页 +（可选）ComicInfo.xml；逐条受控解压，
    // 不再使用整包 `unrar x`（穿越/覆盖行为依赖外部二进制版本）
    let mut wanted = names.clone();
    if has_ci {
        if let Ok(entries) = crate::unrar::list_rar_entries(cfg, &manifest.source.path) {
            if let Some(ci) = entries.iter().find(|e| {
                let s = e.replace('\\', "/");
                s.eq_ignore_ascii_case("ComicInfo.xml") || s.ends_with("/ComicInfo.xml")
            }) {
                wanted.push(ci.clone());
            }
        }
    }
    report_extract(
        on_progress.as_deref_mut(),
        0,
        names.len() as u32,
        Some("解压 CBR…"),
        manifest,
    );
    crate::unrar::extract_rar_entries(cfg, &manifest.source.path, &wanted, &raw_dir, cancel)?;

    if has_ci {
        for cand in ["ComicInfo.xml", "comicinfo.xml"] {
            let p = raw_dir.join(cand);
            if p.is_file() {
                let dest = manifest.meta_dir().join("ComicInfo.xml");
                std::fs::copy(&p, &dest)?;
                manifest.metadata.comic_info_src = Some(dest);
                break;
            }
        }
        if manifest.metadata.comic_info_src.is_none() {
            for e in WalkDir::new(&raw_dir).into_iter().filter_map(|e| e.ok()) {
                let p = e.path();
                if p.file_name()
                    .and_then(|n| n.to_str())
                    .map(|n| n.eq_ignore_ascii_case("ComicInfo.xml"))
                    .unwrap_or(false)
                {
                    let dest = manifest.meta_dir().join("ComicInfo.xml");
                    std::fs::copy(p, &dest)?;
                    manifest.metadata.comic_info_src = Some(dest);
                    break;
                }
            }
        }
    }

    let total = names.len() as u32;
    report_extract(
        on_progress.as_deref_mut(),
        0,
        total,
        Some("解压 CBR…"),
        manifest,
    );
    let in_dir = manifest.in_dir();
    let out_dir = manifest.out_dir();
    let raw = raw_dir.clone();
    // 页面已按安全名落盘在 raw_dir，直接转换/拷贝为引擎输入
    let results: Vec<AppResult<(usize, PageRecord)>> =
        run_extract_parallel(cfg.extract_concurrency, || {
            names
                .par_iter()
                .enumerate()
                .map(|(idx, name)| {
                    if extract_cancelled(cancel) {
                        return Err(AppError::cancelled());
                    }
                    let src = raw.join(name);
                    let (in_path, out_path) = engine_page_paths(
                        &in_dir,
                        &out_dir,
                        idx,
                        name,
                        manifest.output.image_format,
                    );
                    image_io::write_engine_input(&src, &in_path)?;
                    Ok((
                        idx,
                        PageRecord {
                            index: idx as u32,
                            name: name.clone(),
                            status: PageStatus::Pending,
                            in_path: Some(in_path),
                            out_path: Some(out_path),
                            error: None,
                        },
                    ))
                })
                .collect()
        });

    let mut pages = vec![None; names.len()];
    let mut done = 0u32;
    for r in results {
        let (idx, page) = r?;
        pages[idx] = Some(page);
        done += 1;
        report_extract(
            on_progress.as_deref_mut(),
            done,
            total,
            Some(&names[idx]),
            manifest,
        );
    }
    if extract_cancelled(cancel) {
        return Err(AppError::cancelled());
    }
    manifest.pages = pages.into_iter().flatten().collect();
    let _ = std::fs::remove_dir_all(&raw_dir);
    Ok(())
}

fn extract_folder(
    manifest: &mut JobManifest,
    cfg: &AppConfig,
    mut on_progress: Option<&mut ExtractProgressCb<'_>>,
    cancel: Option<&std::sync::atomic::AtomicBool>,
) -> AppResult<()> {
    use rayon::prelude::*;

    let root = manifest.source.path.clone();
    let mut names = collect_folder_images(&root)?;
    names.sort_by(|a, b| natural_cmp(a, b));

    if root.join("ComicInfo.xml").is_file() {
        let dest = manifest.meta_dir().join("ComicInfo.xml");
        std::fs::copy(root.join("ComicInfo.xml"), &dest)?;
        manifest.metadata.comic_info_src = Some(dest);
    }

    let total = names.len() as u32;
    report_extract(on_progress.as_deref_mut(), 0, total, None, manifest);
    let in_dir = manifest.in_dir();
    let out_dir = manifest.out_dir();
    let results: Vec<AppResult<(usize, PageRecord)>> =
        run_extract_parallel(cfg.extract_concurrency, || {
            names
                .par_iter()
                .enumerate()
                .map(|(idx, name)| {
                    if extract_cancelled(cancel) {
                        return Err(AppError::cancelled());
                    }
                    let src = root.join(name);
                    // collect 阶段已过滤 symlink；这里防 TOCTOU（校验后被换成链接）
                    if crate::security::is_symlink_path(&src) {
                        return Err(AppError::path_traversal(format!("拒绝符号链接页: {name}")));
                    }
                    let (in_path, out_path) = engine_page_paths(
                        &in_dir,
                        &out_dir,
                        idx,
                        name,
                        manifest.output.image_format,
                    );
                    image_io::write_engine_input(&src, &in_path)?;
                    Ok((
                        idx,
                        PageRecord {
                            index: idx as u32,
                            name: name.clone(),
                            status: PageStatus::Pending,
                            in_path: Some(in_path),
                            out_path: Some(out_path),
                            error: None,
                        },
                    ))
                })
                .collect()
        });

    let mut pages = vec![None; names.len()];
    let mut done = 0u32;
    for r in results {
        let (idx, page) = r?;
        pages[idx] = Some(page);
        done += 1;
        manifest.pages = pages.iter().filter_map(|p| p.clone()).collect();
        report_extract(
            on_progress.as_deref_mut(),
            done,
            total,
            Some(&names[idx]),
            manifest,
        );
    }
    if extract_cancelled(cancel) {
        return Err(AppError::cancelled());
    }
    manifest.pages = pages.into_iter().flatten().collect();
    Ok(())
}

fn extract_zip(
    manifest: &mut JobManifest,
    cfg: &AppConfig,
    mut on_progress: Option<&mut ExtractProgressCb<'_>>,
    cancel: Option<&std::sync::atomic::AtomicBool>,
) -> AppResult<()> {
    let file = File::open(&manifest.source.path)?;
    let mut archive =
        ZipArchive::new(file).map_err(|e| AppError::unsupported(format!("无法打开压缩包: {e}")))?;

    // First pass: comic info + ordered image names
    let mut image_entries: Vec<(usize, String)> = Vec::new();
    let mut total_uncomp = 0u64;

    for i in 0..archive.len() {
        if extract_cancelled(cancel) {
            return Err(AppError::cancelled());
        }
        let entry = archive
            .by_index(i)
            .map_err(|e| AppError::internal(format!("zip 条目: {e}")))?;
        let name = zip_entry_name(&entry);
        if name.ends_with('/') || is_ignored_archive_entry(&name) {
            continue;
        }
        // 与 validate_source 的语义保持一致：恶意/超限条目跳过（警告），
        // 而不是让整包任务失败（否则「校验通过、解压失败」）
        let safe = match sanitize_entry_path(&name) {
            Ok(s) => s,
            Err(_) => continue,
        };
        let safe_str = safe.to_string_lossy().replace('\\', "/");
        if check_entry_limits(
            cfg,
            i as u32,
            entry.compressed_size(),
            entry.size(),
            total_uncomp,
        )
        .is_err()
        {
            continue;
        }
        total_uncomp = total_uncomp.saturating_add(entry.size());

        if safe_str.eq_ignore_ascii_case("ComicInfo.xml") || safe_str.ends_with("/ComicInfo.xml") {
            drop(entry);
            let Ok(mut e) = archive.by_index(i) else {
                continue;
            };
            let declared = e.size();
            let dest = manifest.meta_dir().join("ComicInfo.xml");
            let mut out = File::create(&dest)?;
            copy_limited(&mut e, &mut out, declared)?;
            manifest.metadata.comic_info_src = Some(dest);
            continue;
        }
        if is_image_path(Path::new(&safe_str)) {
            image_entries.push((i, safe_str));
        }
    }

    image_entries.sort_by(|a, b| natural_cmp(&a.1, &b.1));
    if image_entries.is_empty() {
        return Err(AppError::unsupported("压缩包无图片"));
    }

    let total = image_entries.len() as u32;
    report_extract(on_progress.as_deref_mut(), 0, total, None, manifest);

    let in_dir = manifest.in_dir();
    let out_dir = manifest.out_dir();
    // Sequential zip read (archive is not thread-safe), write native jpg/png/webp
    // without a PNG re-encode — that was the extract bottleneck.
    let mut pages = Vec::with_capacity(image_entries.len());
    for (idx, (zip_idx, name)) in image_entries.iter().enumerate() {
        if extract_cancelled(cancel) {
            return Err(AppError::cancelled());
        }
        let mut entry = archive
            .by_index(*zip_idx)
            .map_err(|e| AppError::internal(format!("读取页失败: {e}")))?;
        let orig_ext = Path::new(name)
            .extension()
            .and_then(|e| e.to_str())
            .unwrap_or("bin");
        let (in_path, out_path) =
            engine_page_paths(&in_dir, &out_dir, idx, name, manifest.output.image_format);
        let declared = entry.size();
        if image_io::is_engine_native_ext(orig_ext) {
            let mut f = File::create(&in_path)?;
            copy_limited(&mut entry, &mut f, declared)?;
        } else {
            let tmp = in_dir.join(format!("_raw_{idx:05}.{orig_ext}"));
            {
                let mut f = File::create(&tmp)?;
                copy_limited(&mut entry, &mut f, declared)?;
            }
            image_io::convert_file_to_engine_png(&tmp, &in_path)?;
            let _ = std::fs::remove_file(&tmp);
        }
        pages.push(PageRecord {
            index: idx as u32,
            name: name.clone(),
            status: PageStatus::Pending,
            in_path: Some(in_path),
            out_path: Some(out_path),
            error: None,
        });
        report_extract(
            on_progress.as_deref_mut(),
            (idx + 1) as u32,
            total,
            Some(name),
            manifest,
        );
    }
    manifest.pages = pages;
    Ok(())
}

fn engine_page_paths(
    in_dir: &Path,
    out_dir: &Path,
    idx: usize,
    orig_name: &str,
    format: ImageFormat,
) -> (PathBuf, PathBuf) {
    let ext = Path::new(orig_name)
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("png");
    let in_ext = if image_io::is_engine_native_ext(ext) {
        ext.to_ascii_lowercase()
    } else {
        "png".into()
    };
    let out_ext = match format {
        ImageFormat::Png => "png".into(),
        ImageFormat::Jpeg => "jpg".into(),
        ImageFormat::Webp => "webp".into(),
        ImageFormat::Same => in_ext.clone(),
    };
    let stem = format!("{idx:05}");
    (
        in_dir.join(format!("{stem}.{in_ext}")),
        out_dir.join(format!("{stem}.{out_ext}")),
    )
}

/// Expected output path for a job (without writing).
pub fn expected_output_path(manifest: &JobManifest) -> PathBuf {
    let scale = manifest.options.scale as u8;
    let stem = manifest
        .source
        .path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("comic");
    let mut name = manifest
        .output
        .naming
        .replace("{stem}", stem)
        .replace("{scale}", &scale.to_string());
    // 消毒：命名模板可注入路径分隔符/上级目录，防止写到输出目录外
    name = name.replace(['/', '\\'], "_");
    while name.starts_with('.') {
        name.remove(0);
    }
    if name.trim().is_empty() {
        name = stem.to_string();
    }
    match manifest.output.container {
        OutputContainer::Folder => manifest.output.dir.join(&name),
        OutputContainer::Cbz => manifest.output.dir.join(format!("{name}.cbz")),
        OutputContainer::Zip => manifest.output.dir.join(format!("{name}.zip")),
    }
}

/// Pack progress: (done, total, note).
pub type ExportProgressCb<'a> = dyn FnMut(u32, u32, &str) + Send + 'a;

const FOLDER_JOB_MARKER: &str = ".purecomic-job-id";

pub(crate) fn export_zip_comment(job_id: &str) -> String {
    format!("purecomic-job:{job_id}")
}

struct StagingDirGuard(Option<PathBuf>);

impl Drop for StagingDirGuard {
    fn drop(&mut self) {
        if let Some(dir) = self.0.take() {
            let _ = std::fs::remove_dir_all(dir);
        }
    }
}

struct StagingFileGuard(Option<PathBuf>);

impl Drop for StagingFileGuard {
    fn drop(&mut self) {
        if let Some(file) = self.0.take() {
            let _ = std::fs::remove_file(file);
        }
    }
}

/// 抽取/导出共用的唯一临时名：并发同目标不会互踩同一个 `.tmp`，
/// 写完后原子 rename 到最终路径。
fn unique_tmp_sibling(path: &Path) -> PathBuf {
    let name = path
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_else(|| "out".into());
    path.with_file_name(format!("{name}.{}.tmp", uuid::Uuid::new_v4().simple()))
}

fn folder_owned_by_job(dir: &Path, expected_job_id: &str) -> bool {
    std::fs::read_to_string(dir.join(FOLDER_JOB_MARKER))
        .map(|raw| raw.trim() == expected_job_id)
        .unwrap_or(false)
}

fn resolve_non_colliding_output_path(
    base: &Path,
    container: OutputContainer,
) -> AppResult<PathBuf> {
    if !base.exists() {
        return Ok(base.to_path_buf());
    }
    let parent = base.parent().unwrap_or_else(|| Path::new("."));
    let stem = match container {
        OutputContainer::Folder => base.file_name().and_then(|s| s.to_str()).unwrap_or("comic"),
        OutputContainer::Cbz | OutputContainer::Zip => {
            base.file_stem().and_then(|s| s.to_str()).unwrap_or("comic")
        }
    };
    for idx in 2..=999u32 {
        let candidate = match container {
            OutputContainer::Folder => parent.join(format!("{stem} ({idx})")),
            OutputContainer::Cbz => parent.join(format!("{stem} ({idx}).cbz")),
            OutputContainer::Zip => parent.join(format!("{stem} ({idx}).zip")),
        };
        if !candidate.exists() {
            return Ok(candidate);
        }
    }
    Err(AppError::invalid(format!(
        "目标输出路径已被占用且无法生成不冲突文件名: {}",
        base.display()
    )))
}

/// 校验 zip 可正常打开、条目数不少于预期，且确认为当前任务导出（防误复用他人产物）。
pub(crate) fn zip_is_complete(path: &Path, min_entries: usize, expected_job_id: &str) -> bool {
    if min_entries == 0 {
        return false;
    }
    let file = match File::open(path) {
        Ok(f) => f,
        Err(_) => return false,
    };
    match zip::ZipArchive::new(file) {
        Ok(archive) => {
            archive.len() >= min_entries
                && archive.comment() == export_zip_comment(expected_job_id).as_bytes()
        }
        Err(_) => false,
    }
}

/// Folder 导出完整性：须带本任务归属标记，且非隐藏页文件数不少于预期。
pub(crate) fn folder_export_complete(dir: &Path, done_pages: usize, expected_job_id: &str) -> bool {
    if done_pages == 0 || !folder_owned_by_job(dir, expected_job_id) {
        return false;
    }
    let count = std::fs::read_dir(dir)
        .map(|rd| {
            rd.filter_map(|e| e.ok())
                .filter(|e| {
                    e.path().is_file()
                        && !e
                            .file_name()
                            .to_str()
                            .is_some_and(|name| name.starts_with('.'))
                })
                .count()
        })
        .unwrap_or(0);
    count >= done_pages
}

/// Pack enhanced pages to output path using fixed defaults / options.
pub fn export_job(manifest: &JobManifest) -> AppResult<PathBuf> {
    export_job_with_progress(manifest, None)
}

pub fn export_job_with_progress(
    manifest: &JobManifest,
    on_progress: Option<&mut ExportProgressCb<'_>>,
) -> AppResult<PathBuf> {
    export_job_with_progress_and_cancel(manifest, on_progress, None)
}

pub fn export_job_with_progress_and_cancel(
    manifest: &JobManifest,
    on_progress: Option<&mut ExportProgressCb<'_>>,
    cancel: Option<&std::sync::atomic::AtomicBool>,
) -> AppResult<PathBuf> {
    if extract_cancelled(cancel) {
        return Err(AppError::cancelled());
    }
    std::fs::create_dir_all(&manifest.output.dir)?;
    let out_path = expected_output_path(manifest);
    let done_count = manifest
        .pages
        .iter()
        .filter(|p| p.status == PageStatus::Done)
        .count();

    // Idempotent only when the existing target belongs to *this* job and is complete.
    // Unowned existing targets are never deleted or overwritten; export writes to a
    // non-colliding sibling path instead.
    let actual_out = match manifest.output.container {
        OutputContainer::Folder => {
            if out_path.is_dir() && folder_export_complete(&out_path, done_count, &manifest.job_id)
            {
                return Ok(out_path);
            }
            if out_path.is_dir() && folder_owned_by_job(&out_path, &manifest.job_id) {
                std::fs::remove_dir_all(&out_path)?;
                out_path
            } else if out_path.exists() {
                resolve_non_colliding_output_path(&out_path, manifest.output.container)?
            } else {
                out_path
            }
        }
        OutputContainer::Cbz | OutputContainer::Zip => {
            if out_path.is_file() && zip_is_complete(&out_path, done_count, &manifest.job_id) {
                return Ok(out_path);
            }
            if out_path.exists() {
                resolve_non_colliding_output_path(&out_path, manifest.output.container)?
            } else {
                out_path
            }
        }
    };

    match manifest.output.container {
        OutputContainer::Folder => export_folder(manifest, &actual_out, on_progress, cancel)?,
        OutputContainer::Cbz | OutputContainer::Zip => {
            export_zip(manifest, &actual_out, on_progress, cancel)?
        }
    }
    Ok(actual_out)
}

fn export_folder(
    manifest: &JobManifest,
    dir: &Path,
    mut on_progress: Option<&mut ExportProgressCb<'_>>,
    cancel: Option<&std::sync::atomic::AtomicBool>,
) -> AppResult<()> {
    use rayon::prelude::*;
    use std::sync::atomic::{AtomicU32, Ordering};
    use std::sync::Mutex;

    if dir.exists() {
        return Err(AppError::invalid(format!(
            "目标目录已存在: {}",
            dir.display()
        )));
    }
    // 先写临时目录再原子 rename，崩溃不会留下「看似成功」的半截目录
    let tmp_dir = unique_tmp_sibling(dir);
    std::fs::create_dir_all(&tmp_dir)?;
    let mut guard = StagingDirGuard(Some(tmp_dir.clone()));
    let done_pages: Vec<_> = manifest
        .pages
        .iter()
        .filter(|p| p.status == PageStatus::Done)
        .collect();
    let total = done_pages.len() as u32;
    if let Some(cb) = on_progress.as_deref_mut() {
        cb(0, total, "encode");
    }
    let counter = AtomicU32::new(0);
    let progress = Mutex::new(on_progress);
    // 峰值内存 ≈ EXPORT_CHUNK × 单页：rayon 全量并行时 8 核 × 300MB ≈ 2.4GB，
    // 大页漫画导出 OOM。按组串行、组内并行。
    const EXPORT_CHUNK: usize = 4;
    for chunk in done_pages.chunks(EXPORT_CHUNK) {
        if extract_cancelled(cancel) {
            return Err(AppError::cancelled());
        }
        let results: Vec<AppResult<()>> = chunk
            .par_iter()
            .map(|page| {
                if extract_cancelled(cancel) {
                    return Err(AppError::cancelled());
                }
                let src = page
                    .out_path
                    .as_ref()
                    .ok_or_else(|| AppError::internal("缺少输出路径"))?;
                let orig_ext = Path::new(&page.name).extension().and_then(|e| e.to_str());
                let out_name = export_page_filename(page, &manifest.output.image_format);
                let dest = tmp_dir.join(&out_name);
                encode_or_copy_page(manifest, page, src, orig_ext, &dest)?;
                let n = counter.fetch_add(1, Ordering::Relaxed) + 1;
                if let Ok(mut g) = progress.lock() {
                    if let Some(cb) = g.as_deref_mut() {
                        cb(n, total, "encode");
                    }
                }
                Ok(())
            })
            .collect();
        for r in results {
            r?;
        }
    }
    if let Some(ci) = &manifest.metadata.comic_info_src {
        std::fs::copy(ci, tmp_dir.join("ComicInfo.xml"))?;
    }
    std::fs::write(tmp_dir.join(FOLDER_JOB_MARKER), &manifest.job_id)?;
    std::fs::rename(&tmp_dir, dir)?;
    guard.0 = None;
    Ok(())
}

fn encode_or_copy_page(
    manifest: &JobManifest,
    _page: &PageRecord,
    src: &Path,
    orig_ext: Option<&str>,
    dest: &Path,
) -> AppResult<()> {
    if image_io::export_can_passthrough(manifest.output.image_format, src, orig_ext) {
        if let Some(parent) = dest.parent() {
            std::fs::create_dir_all(parent)?;
        }
        std::fs::copy(src, dest)?;
        return Ok(());
    }
    let img = image_io::load_image(src)?;
    image_io::save_export(
        &img,
        dest,
        manifest.output.image_format,
        manifest.output.jpeg_quality,
        manifest.output.webp_quality,
        orig_ext,
        manifest.output.output_max_side,
    )
}

fn encode_or_copy_bytes(
    manifest: &JobManifest,
    src: &Path,
    orig_ext: Option<&str>,
) -> AppResult<Vec<u8>> {
    if image_io::export_can_passthrough(manifest.output.image_format, src, orig_ext) {
        return Ok(std::fs::read(src)?);
    }
    let img = image_io::load_image(src)?;
    image_io::save_export_bytes(
        &img,
        manifest.output.image_format,
        manifest.output.jpeg_quality,
        manifest.output.webp_quality,
        orig_ext,
        manifest.output.output_max_side,
    )
}

fn export_zip(
    manifest: &JobManifest,
    path: &Path,
    mut on_progress: Option<&mut ExportProgressCb<'_>>,
    cancel: Option<&std::sync::atomic::AtomicBool>,
) -> AppResult<()> {
    use rayon::prelude::*;
    use std::sync::atomic::{AtomicU32, Ordering};
    use std::sync::Mutex;

    let done_pages: Vec<_> = manifest
        .pages
        .iter()
        .filter(|p| p.status == PageStatus::Done)
        .collect();
    let total = done_pages.len() as u32;
    if let Some(cb) = on_progress.as_deref_mut() {
        cb(0, total.max(1), "encode");
    }

    // 按 CHUNK 编码后立刻写入 zip，峰值内存 ≈ CHUNK × 单页，而不是整本。
    let counter = AtomicU32::new(0);
    let progress = Mutex::new(on_progress);
    const CHUNK: usize = 8;

    let tmp_path = unique_tmp_sibling(path);
    let file = File::create(&tmp_path)?;
    let mut guard = StagingFileGuard(Some(tmp_path.clone()));
    let mut zip = ZipWriter::new(std::io::BufWriter::new(file));
    zip.set_comment(export_zip_comment(&manifest.job_id));
    // Images are already compressed (JPEG/PNG/WebP). STORE is the CBZ convention
    // and avoids a second Deflate pass that barely shrinks but costs a lot of CPU.
    let opts = SimpleFileOptions::default().compression_method(CompressionMethod::Stored);

    let pack_total = total.max(1);
    let mut packed = 0u32;
    for chunk in done_pages.chunks(CHUNK) {
        if extract_cancelled(cancel) {
            return Err(AppError::cancelled());
        }
        let encoded: Vec<AppResult<(u32, String, Vec<u8>)>> = chunk
            .par_iter()
            .map(|page| {
                if extract_cancelled(cancel) {
                    return Err(AppError::cancelled());
                }
                let src = page
                    .out_path
                    .as_ref()
                    .ok_or_else(|| AppError::internal("缺少输出路径"))?;
                let orig_ext = Path::new(&page.name).extension().and_then(|e| e.to_str());
                let out_name = export_page_filename(page, &manifest.output.image_format);
                let data = encode_or_copy_bytes(manifest, src, orig_ext)?;
                let n = counter.fetch_add(1, Ordering::Relaxed) + 1;
                if let Ok(mut g) = progress.lock() {
                    if let Some(cb) = g.as_deref_mut() {
                        cb(n, pack_total, "encode");
                    }
                }
                Ok((page.index, out_name, data))
            })
            .collect();
        for item in encoded {
            let (_idx, out_name, data) = match item {
                Ok(v) => v,
                Err(e) => {
                    let _ = std::fs::remove_file(&tmp_path);
                    return Err(e);
                }
            };
            zip.start_file(out_name, opts)
                .map_err(|e| AppError::internal(format!("zip 写入: {e}")))?;
            zip.write_all(&data)?;
            packed += 1;
            if let Ok(mut g) = progress.lock() {
                if let Some(cb) = g.as_deref_mut() {
                    cb(packed, pack_total, "pack");
                }
            }
        }
    }

    if let Some(ci) = &manifest.metadata.comic_info_src {
        let mut data = Vec::new();
        File::open(ci)?.read_to_end(&mut data)?;
        zip.start_file("ComicInfo.xml", opts)
            .map_err(|e| AppError::internal(format!("zip ComicInfo: {e}")))?;
        zip.write_all(&data)?;
    }

    zip.finish()
        .map_err(|e| AppError::internal(format!("zip 完成: {e}")))?;
    // 原子落盘：目标路径只会在完整写入后出现
    std::fs::rename(&tmp_path, path)?;
    guard.0 = None;
    Ok(())
}

fn export_page_filename(page: &PageRecord, format: &ImageFormat) -> String {
    let base = format!("{:05}", page.index);
    let ext = match format {
        ImageFormat::Png => "png",
        ImageFormat::Webp => "webp",
        ImageFormat::Jpeg => "jpg",
        ImageFormat::Same => Path::new(&page.name)
            .extension()
            .and_then(|e| e.to_str())
            .unwrap_or("jpg"),
    };
    format!("{base}.{ext}")
}

#[cfg(test)]
mod tests {
    use super::*;
    use image::{ImageBuffer, Rgb};
    use std::io::Write;

    fn write_tiny_png(path: &Path) {
        let img: ImageBuffer<Rgb<u8>, Vec<u8>> = ImageBuffer::from_pixel(8, 8, Rgb([1, 2, 3]));
        image::DynamicImage::ImageRgb8(img).save(path).unwrap();
    }

    #[test]
    fn folder_validate_and_extract() {
        let dir = tempfile::tempdir().unwrap();
        write_tiny_png(&dir.path().join("b.png"));
        write_tiny_png(&dir.path().join("a.png"));
        let cfg = AppConfig::default();
        let v = validate_source(dir.path(), &cfg).unwrap();
        assert_eq!(v.page_count, 2);
        assert_eq!(v.page_names[0], "a.png");
    }

    #[cfg(unix)]
    #[test]
    fn folder_collect_skips_symlink_pages() {
        use std::os::unix::fs::symlink;

        let dir = tempfile::tempdir().unwrap();
        let secret_dir = tempfile::tempdir().unwrap();
        let secret = secret_dir.path().join("id_rsa");
        std::fs::write(&secret, b"secret-key-bytes").unwrap();

        write_tiny_png(&dir.path().join("001.png"));
        symlink(&secret, dir.path().join("002.jpg")).unwrap();

        let cfg = AppConfig::default();
        assert!(!crate::security::is_symlink_path(
            &dir.path().join("001.png")
        ));
        assert!(crate::security::is_symlink_path(
            &dir.path().join("002.jpg")
        ));

        let v = validate_source(dir.path(), &cfg).unwrap();
        assert_eq!(
            v.page_count, 1,
            "symlink 页不得进入页列表: {:?}",
            v.page_names
        );
        assert_eq!(v.page_names[0], "001.png");
    }

    #[test]
    fn zip_cbz_roundtrip_export() {
        let dir = tempfile::tempdir().unwrap();
        let cbz = dir.path().join("sample.cbz");
        {
            let file = File::create(&cbz).unwrap();
            let mut zip = ZipWriter::new(file);
            let opts = SimpleFileOptions::default();
            // embed a real png
            let png_path = dir.path().join("p.png");
            write_tiny_png(&png_path);
            let data = std::fs::read(&png_path).unwrap();
            zip.start_file("002.png", opts).unwrap();
            zip.write_all(&data).unwrap();
            zip.start_file("001.png", opts).unwrap();
            zip.write_all(&data).unwrap();
            zip.start_file("ComicInfo.xml", opts).unwrap();
            zip.write_all(b"<ComicInfo></ComicInfo>").unwrap();
            zip.finish().unwrap();
        }

        let cfg = AppConfig::default();
        let v = validate_source(&cbz, &cfg).unwrap();
        assert_eq!(v.page_count, 2);
        assert!(v.has_comic_info);
        assert_eq!(v.page_names[0], "001.png");
    }

    #[test]
    fn unique_tmp_siblings_differ() {
        let p = Path::new("/tmp/out/out.cbz");
        let a = unique_tmp_sibling(p);
        let b = unique_tmp_sibling(p);
        assert_ne!(a, b);
        assert!(a.to_string_lossy().ends_with(".tmp"));
        assert_eq!(a.parent(), p.parent());
    }

    #[test]
    fn cbr_named_zip_is_treated_as_cbz() {
        let dir = tempfile::tempdir().unwrap();
        let cbr = dir.path().join("fake.cbr");
        {
            let file = File::create(&cbr).unwrap();
            let mut zip = ZipWriter::new(file);
            let opts = SimpleFileOptions::default();
            let png_path = dir.path().join("p.png");
            write_tiny_png(&png_path);
            let data = std::fs::read(&png_path).unwrap();
            zip.start_file("001.png", opts).unwrap();
            zip.write_all(&data).unwrap();
            zip.finish().unwrap();
        }
        let cfg = AppConfig::default();
        let v = validate_source(&cbr, &cfg).unwrap();
        assert_eq!(v.kind, SourceKind::Cbz);
        assert_eq!(v.page_count, 1);
    }

    #[test]
    fn real_cbr_without_unrar_is_explicit() {
        let dir = tempfile::tempdir().unwrap();
        let cbr = dir.path().join("book.cbr");
        std::fs::write(&cbr, b"Rar!\x1A\x07\x00not-a-real-rar").unwrap();
        let cfg = AppConfig {
            unrar_bin: Some(PathBuf::from("/no/such/unrar-binary")),
            ..Default::default()
        };
        let err = validate_source(&cbr, &cfg).unwrap_err();
        assert_eq!(err.code, crate::error::ErrorCode::UnrarMissing);
        assert!(err
            .detail
            .unwrap_or_default()
            .contains("brew install unrar"));
    }

    #[test]
    fn decode_zip_name_utf8_and_gbk() {
        assert_eq!(decode_zip_name("绍宋/8.jpg".as_bytes()), "绍宋/8.jpg");
        let (gbk, _, _) = encoding_rs::GBK.encode("绍宋/Chapter_001/8.jpg");
        assert_eq!(decode_zip_name(&gbk), "绍宋/Chapter_001/8.jpg");
        assert!(is_ignored_archive_entry("__MACOSX/绍宋/._8.jpg"));
        assert!(is_ignored_archive_entry("绍宋/._8.jpg"));
        assert!(is_ignored_archive_entry("绍宋/.DS_Store"));
        assert!(!is_ignored_archive_entry("绍宋/Chapter_060/8.jpg"));
    }

    fn clear_zip_utf8_flags(buf: &mut [u8]) {
        let mut i = 0;
        while i + 10 < buf.len() {
            if buf[i..].starts_with(b"PK\x03\x04") {
                let f = u16::from_le_bytes([buf[i + 6], buf[i + 7]]) & !0x800;
                buf[i + 6] = f as u8;
                buf[i + 7] = (f >> 8) as u8;
                i += 4;
            } else if buf[i..].starts_with(b"PK\x01\x02") {
                let f = u16::from_le_bytes([buf[i + 8], buf[i + 9]]) & !0x800;
                buf[i + 8] = f as u8;
                buf[i + 9] = (f >> 8) as u8;
                i += 4;
            } else {
                i += 1;
            }
        }
    }

    fn crc32_ieee(data: &[u8]) -> u32 {
        let mut crc = 0xFFFF_FFFFu32;
        for &b in data {
            crc ^= b as u32;
            for _ in 0..8 {
                crc = if crc & 1 != 0 {
                    (crc >> 1) ^ 0xEDB8_8320
                } else {
                    crc >> 1
                };
            }
        }
        !crc
    }

    fn write_stored_zip(path: &Path, entries: &[(&[u8], &[u8])]) {
        let mut locals = Vec::new();
        let mut centrals = Vec::new();
        let mut offset = 0u32;
        for (name, data) in entries {
            let crc = crc32_ieee(data);
            let mut local = Vec::new();
            local.extend_from_slice(b"PK\x03\x04");
            local.extend_from_slice(&20u16.to_le_bytes());
            local.extend_from_slice(&0u16.to_le_bytes());
            local.extend_from_slice(&0u16.to_le_bytes());
            local.extend_from_slice(&0u16.to_le_bytes());
            local.extend_from_slice(&0u16.to_le_bytes());
            local.extend_from_slice(&crc.to_le_bytes());
            local.extend_from_slice(&(data.len() as u32).to_le_bytes());
            local.extend_from_slice(&(data.len() as u32).to_le_bytes());
            local.extend_from_slice(&(name.len() as u16).to_le_bytes());
            local.extend_from_slice(&0u16.to_le_bytes());
            local.extend_from_slice(name);
            local.extend_from_slice(data);
            let mut central = Vec::new();
            central.extend_from_slice(b"PK\x01\x02");
            central.extend_from_slice(&20u16.to_le_bytes());
            central.extend_from_slice(&20u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&crc.to_le_bytes());
            central.extend_from_slice(&(data.len() as u32).to_le_bytes());
            central.extend_from_slice(&(data.len() as u32).to_le_bytes());
            central.extend_from_slice(&(name.len() as u16).to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u32.to_le_bytes());
            central.extend_from_slice(&offset.to_le_bytes());
            central.extend_from_slice(name);
            offset += local.len() as u32;
            locals.extend_from_slice(&local);
            centrals.extend_from_slice(&central);
        }
        let mut out = locals;
        let cd_off = out.len() as u32;
        out.extend_from_slice(&centrals);
        out.extend_from_slice(b"PK\x05\x06");
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        let n = entries.len() as u16;
        out.extend_from_slice(&n.to_le_bytes());
        out.extend_from_slice(&n.to_le_bytes());
        out.extend_from_slice(&(centrals.len() as u32).to_le_bytes());
        out.extend_from_slice(&cd_off.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        std::fs::write(path, out).unwrap();
    }

    #[test]
    fn zip_skips_macos_junk_and_decodes_utf8_without_flag() {
        let dir = tempfile::tempdir().unwrap();
        let png_path = dir.path().join("p.png");
        write_tiny_png(&png_path);
        let data = std::fs::read(&png_path).unwrap();
        let zip_path = dir.path().join("book.zip");
        {
            let file = File::create(&zip_path).unwrap();
            let mut zip = ZipWriter::new(file);
            let opts = SimpleFileOptions::default();
            zip.start_file("绍宋/Chapter_001/8.jpg", opts).unwrap();
            zip.write_all(&data).unwrap();
            zip.start_file("__MACOSX/绍宋/Chapter_001/._8.jpg", opts)
                .unwrap();
            zip.write_all(&[0, 5, 0x16, 7, 0, 0, 0, 0]).unwrap();
            zip.start_file("绍宋/Chapter_001/._8.jpg", opts).unwrap();
            zip.write_all(&[0, 5, 0x16, 7]).unwrap();
            zip.finish().unwrap();
        }
        let mut bytes = std::fs::read(&zip_path).unwrap();
        clear_zip_utf8_flags(&mut bytes);
        std::fs::write(&zip_path, bytes).unwrap();

        let cfg = AppConfig::default();
        let v = validate_source(&zip_path, &cfg).unwrap();
        assert_eq!(v.page_count, 1);
        assert_eq!(v.page_names[0], "绍宋/Chapter_001/8.jpg");

        let dest = dir.path().join("out.jpg");
        extract_zip_entry_raw(&zip_path, "绍宋/Chapter_001/8.jpg", &dest).unwrap();
        assert_eq!(std::fs::read(&dest).unwrap(), data);
    }

    #[test]
    fn zip_decodes_gbk_names_without_utf8_flag() {
        let dir = tempfile::tempdir().unwrap();
        let png_path = dir.path().join("p.png");
        write_tiny_png(&png_path);
        let data = std::fs::read(&png_path).unwrap();
        let (name, _, _) = encoding_rs::GBK.encode("绍宋/001.png");
        let zip_path = dir.path().join("gbk.zip");
        write_stored_zip(&zip_path, &[(&name, data.as_slice())]);

        let cfg = AppConfig::default();
        let v = validate_source(&zip_path, &cfg).unwrap();
        assert_eq!(v.page_count, 1);
        assert_eq!(v.page_names[0], "绍宋/001.png");
    }

    fn make_export_test_manifest(
        dir: &Path,
        out_dir: &Path,
        container: OutputContainer,
        page_count: usize,
    ) -> JobManifest {
        use crate::job::{EnhanceOptions, OutputOptions};

        let src = dir.join("book.cbz");
        let _ = std::fs::write(&src, b"src");
        let work = dir.join("work");
        let out_pages_dir = work.join("out");
        std::fs::create_dir_all(&out_pages_dir).unwrap();
        let mut m = JobManifest::new(
            src,
            EnhanceOptions::default(),
            OutputOptions {
                dir: out_dir.to_path_buf(),
                container,
                image_format: ImageFormat::Png,
                naming: "{stem}_x{scale}".into(),
                ..Default::default()
            },
            work,
        );
        for idx in 0..page_count {
            let p = out_pages_dir.join(format!("{idx:05}.png"));
            write_tiny_png(&p);
            m.pages.push(PageRecord {
                index: idx as u32,
                name: format!("{idx:05}.png"),
                status: PageStatus::Done,
                in_path: None,
                out_path: Some(p),
                error: None,
            });
        }
        m.refresh_stats();
        m
    }

    #[test]
    fn export_folder_never_deletes_or_reuses_unowned_dir() {
        let dir = tempfile::tempdir().unwrap();
        let out_dir = dir.path().join("exports");
        std::fs::create_dir_all(&out_dir).unwrap();

        // 场景 A：同名目录存在但文件数少于 done_count（原先会被 remove_dir_all 误删）
        let m1 = make_export_test_manifest(dir.path(), &out_dir, OutputContainer::Folder, 2);
        let colliding = expected_output_path(&m1);
        std::fs::create_dir_all(&colliding).unwrap();
        let user_file = colliding.join("important.txt");
        std::fs::write(&user_file, b"keep-me").unwrap();

        let exported1 = export_job(&m1).unwrap();
        assert_ne!(exported1, colliding);
        assert_eq!(
            exported1.file_name().unwrap().to_string_lossy(),
            "book_x2 (2)"
        );
        assert_eq!(std::fs::read(&user_file).unwrap(), b"keep-me");
        assert!(folder_export_complete(&exported1, 2, &m1.job_id));

        // 场景 B：同名目录文件数 >= done_count 但属于其他来源（不得误复用）
        std::fs::write(colliding.join("other1.png"), b"x").unwrap();
        std::fs::write(colliding.join("other2.png"), b"y").unwrap();
        let m2 = make_export_test_manifest(dir.path(), &out_dir, OutputContainer::Folder, 2);
        let exported2 = export_job(&m2).unwrap();
        assert_eq!(
            exported2.file_name().unwrap().to_string_lossy(),
            "book_x2 (3)"
        );
        assert_eq!(std::fs::read(&user_file).unwrap(), b"keep-me");
    }

    #[test]
    fn export_zip_never_deletes_or_reuses_unowned_file() {
        let dir = tempfile::tempdir().unwrap();
        let out_dir = dir.path().join("exports");
        std::fs::create_dir_all(&out_dir).unwrap();

        // 场景 A：同名损坏/非 zip 文件（原先会被 remove_file 删除）
        let m1 = make_export_test_manifest(dir.path(), &out_dir, OutputContainer::Cbz, 1);
        let colliding = expected_output_path(&m1);
        std::fs::write(&colliding, b"user-data-not-a-zip").unwrap();

        let exported1 = export_job(&m1).unwrap();
        assert_ne!(exported1, colliding);
        assert_eq!(
            exported1.file_name().unwrap().to_string_lossy(),
            "book_x2 (2).cbz"
        );
        assert_eq!(std::fs::read(&colliding).unwrap(), b"user-data-not-a-zip");
        assert!(zip_is_complete(&exported1, 1, &m1.job_id));

        // 场景 B：同名合法但无本任务归属标记的 zip（不得误复用）
        let png_path = dir.path().join("p.png");
        write_tiny_png(&png_path);
        let bytes = std::fs::read(&png_path).unwrap();
        write_stored_zip(&colliding, &[(b"00000.png", bytes.as_slice())]);
        let exported2 = export_job(&m1).unwrap();
        assert_eq!(
            exported2.file_name().unwrap().to_string_lossy(),
            "book_x2 (3).cbz"
        );
    }

    #[test]
    fn export_is_idempotent_for_owned_complete_output() {
        let dir = tempfile::tempdir().unwrap();
        let out_dir = dir.path().join("exports");
        let m = make_export_test_manifest(dir.path(), &out_dir, OutputContainer::Cbz, 2);

        let first = export_job(&m).unwrap();
        let second = export_job(&m).unwrap();
        assert_eq!(first, second);
        assert!(!out_dir.join("book_x2 (2).cbz").exists());
    }

    #[test]
    fn export_job_honors_cancel_and_cleans_staging() {
        let dir = tempfile::tempdir().unwrap();
        let out_dir = dir.path().join("exports");
        let m = make_export_test_manifest(dir.path(), &out_dir, OutputContainer::Cbz, 2);
        let cancel = std::sync::atomic::AtomicBool::new(true);

        let err = export_job_with_progress_and_cancel(&m, None, Some(&cancel)).unwrap_err();
        assert_eq!(err.code, crate::error::ErrorCode::Cancelled);
        assert!(!expected_output_path(&m).exists());
        if out_dir.is_dir() {
            let entries: Vec<_> = std::fs::read_dir(&out_dir).unwrap().collect();
            assert!(entries.is_empty());
        }
    }
}
