//! 7Z / CB7 archive support via macOS built-in `bsdtar` (libarchive) with zero external installs.

use crate::error::{AppError, AppResult};
use crate::image_io::is_image_path;
use crate::natural_sort::natural_cmp;
use crate::security::sanitize_entry_path;
use std::path::{Path, PathBuf};
use std::process::Command;

fn find_bsdtar() -> Option<PathBuf> {
    for cand in ["/usr/bin/bsdtar", "/usr/bin/tar"] {
        let p = PathBuf::from(cand);
        if p.is_file() {
            return Some(p);
        }
    }
    None
}

fn require_bsdtar() -> AppResult<PathBuf> {
    find_bsdtar().ok_or_else(|| AppError::unsupported("未找到 bsdtar，无法读取 7Z / CB7 压缩包"))
}

pub fn list_7z_images(archive: &Path) -> AppResult<(Vec<String>, bool, Vec<String>)> {
    let bin = require_bsdtar()?;
    let out = Command::new(&bin)
        .arg("-tf")
        .arg(archive)
        .output()
        .map_err(|e| AppError::internal(format!("执行 bsdtar 失败: {e}")))?;
    if !out.status.success() {
        let stderr = String::from_utf8_lossy(&out.stderr);
        return Err(AppError::unsupported(format!(
            "无法读取 7Z/CB7 压缩包: {}",
            stderr.trim()
        )));
    }
    let stdout = String::from_utf8_lossy(&out.stdout);
    let mut pages = Vec::new();
    let mut has_comic_info = false;
    for raw_line in stdout.lines() {
        let line = raw_line.trim_end_matches('\r');
        if line.is_empty() || line.ends_with('/') {
            continue;
        }
        if crate::archive::is_ignored_archive_entry(line) {
            continue;
        }
        let safe = sanitize_entry_path(line)?;
        let norm = safe.to_string_lossy().replace('\\', "/");
        if Path::new(&norm)
            .file_name()
            .and_then(|s| s.to_str())
            .is_some_and(|n| n.eq_ignore_ascii_case("comicinfo.xml"))
        {
            has_comic_info = true;
        }
        if is_image_path(Path::new(&norm)) {
            pages.push(line.to_string());
        }
    }
    if pages.is_empty() {
        return Err(AppError::unsupported(
            "7Z / CB7 压缩包中未找到可识别的图片页",
        ));
    }
    pages.sort_by(|a, b| natural_cmp(a, b));
    Ok((pages, has_comic_info, Vec::new()))
}

pub fn extract_7z_file(archive: &Path, entry_name: &str, dest: &Path) -> AppResult<()> {
    let _ = sanitize_entry_path(entry_name)?;
    let bin = require_bsdtar()?;
    if let Some(parent) = dest.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let out = Command::new(&bin)
        .arg("-xOf")
        .arg(archive)
        .arg("--")
        .arg(entry_name)
        .output()
        .map_err(|e| AppError::internal(format!("执行 bsdtar 解压失败: {e}")))?;
    if !out.status.success() || out.stdout.is_empty() {
        let stderr = String::from_utf8_lossy(&out.stderr);
        return Err(AppError::internal(format!(
            "无法从 7Z/CB7 抽取页面 {entry_name}: {}",
            stderr.trim()
        )));
    }
    std::fs::write(dest, &out.stdout)?;
    Ok(())
}

/// 整包单次顺序解压 7Z / CB7 到目标目录（避免实心 7z 逐页重复解压 O(N²)）。
/// 调用方应先通过 `list_7z_images` 校验条目路径。
pub fn extract_7z_all(archive: &Path, dest_dir: &Path) -> AppResult<()> {
    let bin = require_bsdtar()?;
    std::fs::create_dir_all(dest_dir)?;
    let out = Command::new(&bin)
        .arg("-xf")
        .arg(archive)
        .arg("-C")
        .arg(dest_dir)
        .output()
        .map_err(|e| AppError::internal(format!("执行 bsdtar 整包解压失败: {e}")))?;
    if !out.status.success() {
        let stderr = String::from_utf8_lossy(&out.stderr);
        return Err(AppError::internal(format!(
            "无法整包解压 7Z/CB7 压缩包: {}",
            stderr.trim()
        )));
    }
    Ok(())
}
