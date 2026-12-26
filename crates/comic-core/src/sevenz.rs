//! 7Z / CB7 archive support via macOS built-in `bsdtar` (libarchive) with zero external installs.

use crate::config::AppConfig;
use crate::error::{AppError, AppResult};
use crate::image_io::is_image_path;
use crate::natural_sort::natural_cmp;
use crate::security::{
    run_command_bounded, run_command_with_output_limit, sanitize_entry_path,
    stream_command_stdout_to_file_with_limits, validate_extracted_tree,
};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::AtomicBool;
use std::time::Duration;

const MAX_LISTING_STDOUT_BYTES: usize = 16 * 1024 * 1024;
const LISTING_TIMEOUT: Duration = Duration::from_secs(30);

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

fn parse_tvf_entry_name(line: &str) -> Option<&str> {
    let bytes = line.as_bytes();
    let mut i = 0;
    for _ in 0..8 {
        while i < bytes.len() && bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        if i >= bytes.len() {
            return None;
        }
        while i < bytes.len() && !bytes[i].is_ascii_whitespace() {
            i += 1;
        }
    }
    // bsdtar separates the time/year column from the literal entry name with a single space.
    if i < bytes.len() && bytes[i] == b' ' {
        i += 1;
    } else {
        return None;
    }
    let name = &line[i..];
    if name.is_empty() {
        None
    } else {
        Some(name)
    }
}

fn parse_tvf_entries(cfg: &AppConfig, stdout: &str) -> AppResult<Vec<String>> {
    let mut entry_count = 0u32;
    let mut total_bytes = 0u64;
    let mut files = Vec::new();

    for raw_line in stdout.lines() {
        let line = raw_line.trim_end_matches('\r');
        if line.trim().is_empty() {
            continue;
        }
        entry_count += 1;
        if entry_count > cfg.max_archive_entries {
            return Err(AppError::new(
                crate::error::ErrorCode::UnsupportedFormat,
                format!("7Z/CB7 压缩包条目数超过上限 ({})", cfg.max_archive_entries),
            ));
        }

        let parts: Vec<&str> = line.split_whitespace().collect();
        let Some(mode) = parts.first() else {
            continue;
        };
        let kind_ch = mode.chars().next().unwrap_or('?');
        match kind_ch {
            '-' => {
                if let Some(size_str) = parts.get(4) {
                    if let Ok(size) = size_str.parse::<u64>() {
                        if size > cfg.max_page_bytes {
                            return Err(AppError::new(
                                crate::error::ErrorCode::UnsupportedFormat,
                                format!(
                                    "7Z/CB7 条目解压后过大 ({size} > {} bytes)",
                                    cfg.max_page_bytes
                                ),
                            ));
                        }
                        total_bytes = total_bytes.saturating_add(size);
                        if total_bytes > cfg.max_extract_bytes {
                            return Err(AppError::disk(format!(
                                "7Z/CB7 解压总量将超过上限 ({} bytes)",
                                cfg.max_extract_bytes
                            )));
                        }
                    }
                }
                if let Some(name) = parse_tvf_entry_name(line) {
                    if !name.ends_with('/') {
                        files.push(name.to_string());
                    }
                } else {
                    return Err(AppError::unsupported(format!(
                        "无法解析 7Z/CB7 条目名称: {line}"
                    )));
                }
            }
            'd' => {}
            'l' | 'h' => {
                return Err(AppError::path_traversal(format!(
                    "拒绝 7Z/CB7 压缩包中的链接条目: {line}"
                )));
            }
            _ => {
                return Err(AppError::path_traversal(format!(
                    "拒绝 7Z/CB7 压缩包中的特殊文件条目: {line}"
                )));
            }
        }
    }
    Ok(files)
}

#[cfg(test)]
fn parse_tvf_listing(cfg: &AppConfig, stdout: &str) -> AppResult<()> {
    parse_tvf_entries(cfg, stdout).map(|_| ())
}

fn scan_7z_entries(
    cfg: &AppConfig,
    archive: &Path,
    cancel: Option<&AtomicBool>,
) -> AppResult<Vec<String>> {
    let bin = require_bsdtar()?;
    let mut cmd = Command::new(&bin);
    // Keep UTF-8 filenames intact while normalizing month/day/time columns.
    cmd.env("LC_TIME", "C").arg("-tvf").arg(archive);
    let out = run_command_with_output_limit(
        cmd,
        MAX_LISTING_STDOUT_BYTES,
        LISTING_TIMEOUT,
        cancel,
        "bsdtar -tvf",
    )?;
    if !out.status.success() {
        let stderr = String::from_utf8_lossy(&out.stderr);
        return Err(AppError::unsupported(format!(
            "无法读取 7Z/CB7 压缩包详情: {}",
            stderr.trim()
        )));
    }
    let stdout = String::from_utf8_lossy(&out.stdout);
    parse_tvf_entries(cfg, &stdout)
}

/// Inspect `bsdtar -tvf` listing before any extraction: reject symlinks/hardlinks/special
/// device entries and enforce archive entry count, per-file byte limit, and total byte limit.
pub fn validate_7z_entries(cfg: &AppConfig, archive: &Path) -> AppResult<()> {
    validate_7z_entries_with_cancel(cfg, archive, None)
}

/// Inspect `bsdtar -tvf` listing with bounded stdout, timeout, and optional cancellation.
pub fn validate_7z_entries_with_cancel(
    cfg: &AppConfig,
    archive: &Path,
    cancel: Option<&AtomicBool>,
) -> AppResult<()> {
    scan_7z_entries(cfg, archive, cancel).map(|_| ())
}

pub fn list_7z_images(
    cfg: &AppConfig,
    archive: &Path,
) -> AppResult<(Vec<String>, bool, Vec<String>)> {
    let entries = scan_7z_entries(cfg, archive, None)?;
    let mut pages = Vec::new();
    let mut has_comic_info = false;
    for line in entries {
        if line.is_empty() || line.ends_with('/') {
            continue;
        }
        if crate::archive::is_ignored_archive_entry(&line) {
            continue;
        }
        let safe = sanitize_entry_path(&line)?;
        let norm = safe.to_string_lossy().replace('\\', "/");
        if Path::new(&norm)
            .file_name()
            .and_then(|s| s.to_str())
            .is_some_and(|n| n.eq_ignore_ascii_case("comicinfo.xml"))
        {
            has_comic_info = true;
        }
        if is_image_path(Path::new(&norm)) {
            pages.push(line);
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

pub fn extract_7z_file(
    cfg: &AppConfig,
    archive: &Path,
    entry_name: &str,
    dest: &Path,
) -> AppResult<u64> {
    extract_7z_file_with_cancel(cfg, archive, entry_name, dest, None)
}

pub fn extract_7z_file_with_cancel(
    cfg: &AppConfig,
    archive: &Path,
    entry_name: &str,
    dest: &Path,
    cancel: Option<&AtomicBool>,
) -> AppResult<u64> {
    let _ = sanitize_entry_path(entry_name)?;
    let bin = require_bsdtar()?;
    let mut cmd = Command::new(&bin);
    cmd.arg("-xOf").arg(archive).arg("--").arg(entry_name);
    stream_command_stdout_to_file_with_limits(
        cmd,
        dest,
        cfg.max_page_bytes,
        Duration::from_secs(60),
        cancel,
        &format!("7Z/CB7 页面 {entry_name}"),
    )
}

/// 整包单次顺序解压 7Z / CB7 到目标目录（避免实心 7z 逐页重复解压 O(N²)）。
/// 解压前校验条目类型与路径安全，解压过程支持 timeout 与 cancel，解压后校验落地目录树。
pub fn extract_7z_all(
    cfg: &AppConfig,
    archive: &Path,
    dest_dir: &Path,
    cancel: Option<&AtomicBool>,
) -> AppResult<u64> {
    let entries = scan_7z_entries(cfg, archive, cancel)?;
    for line in &entries {
        sanitize_entry_path(line)?;
    }

    let bin = require_bsdtar()?;
    std::fs::create_dir_all(dest_dir)?;
    let mut cmd = Command::new(&bin);
    cmd.arg("-xf").arg(archive).arg("-C").arg(dest_dir);
    let out = match run_command_bounded(cmd, Duration::from_secs(180), cancel, "bsdtar 整包解压")
    {
        Ok(o) => o,
        Err(e) => {
            let _ = std::fs::remove_dir_all(dest_dir);
            return Err(e);
        }
    };
    if !out.status.success() {
        let stderr = String::from_utf8_lossy(&out.stderr);
        let _ = std::fs::remove_dir_all(dest_dir);
        return Err(AppError::internal(format!(
            "无法整包解压 7Z/CB7 压缩包: {}",
            stderr.trim()
        )));
    }

    match validate_extracted_tree(dest_dir, cfg.max_page_bytes, cfg.max_extract_bytes) {
        Ok(total) => Ok(total),
        Err(e) => {
            let _ = std::fs::remove_dir_all(dest_dir);
            Err(e)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sevenz_rejects_symlink_entry_before_extract() {
        if find_bsdtar().is_none() {
            return;
        }
        let tmp = tempfile::tempdir().unwrap();
        let staging = tmp.path().join("src");
        std::fs::create_dir_all(&staging).unwrap();
        std::fs::write(staging.join("001.png"), b"pngbytes").unwrap();
        #[cfg(unix)]
        std::os::unix::fs::symlink("001.png", staging.join("evil.png")).unwrap();

        let archive = tmp.path().join("symlink.cb7");
        let status = Command::new("/usr/bin/bsdtar")
            .args(["--format", "7zip", "-cf"])
            .arg(&archive)
            .args(["-C"])
            .arg(&staging)
            .args(["001.png", "evil.png"])
            .status()
            .unwrap();
        assert!(status.success());

        let cfg = AppConfig::default();
        let err = list_7z_images(&cfg, &archive).unwrap_err();
        assert_eq!(err.code, crate::error::ErrorCode::PathTraversal);

        let dest = tmp.path().join("out");
        let err2 = extract_7z_all(&cfg, &archive, &dest, None).unwrap_err();
        assert_eq!(err2.code, crate::error::ErrorCode::PathTraversal);
        assert!(!dest.exists());
    }

    #[test]
    fn sevenz_rejects_hardlink_and_special_entries() {
        let cfg = AppConfig::default();
        let hardlink_listing =
            "hrw-r--r--  0 user staff       0 Dec 12 12:00 hard.png link to 001.png\n";
        assert_eq!(
            parse_tvf_listing(&cfg, hardlink_listing).unwrap_err().code,
            crate::error::ErrorCode::PathTraversal
        );
        let device_listing = "crw-rw-rw-  0 root wheel       0 Dec 12 12:00 devnull\n";
        assert_eq!(
            parse_tvf_listing(&cfg, device_listing).unwrap_err().code,
            crate::error::ErrorCode::PathTraversal
        );
    }

    #[test]
    fn sevenz_enforces_page_and_total_byte_limits_and_cancel() {
        if find_bsdtar().is_none() {
            return;
        }
        let tmp = tempfile::tempdir().unwrap();
        let staging = tmp.path().join("src");
        std::fs::create_dir_all(&staging).unwrap();
        std::fs::write(staging.join("001.png"), vec![1u8; 4096]).unwrap();
        std::fs::write(staging.join("002.png"), vec![2u8; 4096]).unwrap();

        let archive = tmp.path().join("pages.cb7");
        let status = Command::new("/usr/bin/bsdtar")
            .args(["--format", "7zip", "-cf"])
            .arg(&archive)
            .args(["-C"])
            .arg(&staging)
            .args(["001.png", "002.png"])
            .status()
            .unwrap();
        assert!(status.success());

        // 1) 单页上限拦截
        let cfg_small_page = AppConfig {
            max_page_bytes: 2048,
            ..Default::default()
        };
        assert_eq!(
            list_7z_images(&cfg_small_page, &archive).unwrap_err().code,
            crate::error::ErrorCode::UnsupportedFormat
        );
        let single_dest = tmp.path().join("single.png");
        assert_eq!(
            extract_7z_file(&cfg_small_page, &archive, "001.png", &single_dest)
                .unwrap_err()
                .code,
            crate::error::ErrorCode::UnsupportedFormat
        );
        assert!(!single_dest.exists());

        // 2) 总量上限拦截
        let cfg_small_total = AppConfig {
            max_page_bytes: 8192,
            max_extract_bytes: 6000,
            ..Default::default()
        };
        assert_eq!(
            list_7z_images(&cfg_small_total, &archive).unwrap_err().code,
            crate::error::ErrorCode::DiskInsufficient
        );
        let all_dest = tmp.path().join("all");
        assert_eq!(
            extract_7z_all(&cfg_small_total, &archive, &all_dest, None)
                .unwrap_err()
                .code,
            crate::error::ErrorCode::DiskInsufficient
        );
        assert!(!all_dest.exists());

        // 3) 取消标志生效且不残留目录
        let cfg_ok = AppConfig::default();
        let cancel = AtomicBool::new(true);
        let cancelled_dest = tmp.path().join("cancelled");
        assert_eq!(
            extract_7z_all(&cfg_ok, &archive, &cancelled_dest, Some(&cancel))
                .unwrap_err()
                .code,
            crate::error::ErrorCode::Cancelled
        );
        assert!(!cancelled_dest.exists());
    }

    #[test]
    fn sevenz_single_tvf_scan_preserves_spaces_and_unicode_and_rejects_traversal() {
        if find_bsdtar().is_none() {
            return;
        }
        let tmp = tempfile::tempdir().unwrap();
        let staging = tmp.path().join("src");
        std::fs::create_dir_all(staging.join("sub dir")).unwrap();
        std::fs::write(staging.join("  lead.png"), b"img1").unwrap();
        std::fs::write(staging.join("sub dir").join("第 02 页.jpg"), b"img2").unwrap();

        let archive = tmp.path().join("unicode.cb7");
        let status = Command::new("/usr/bin/bsdtar")
            .args(["--format", "7zip", "-cf"])
            .arg(&archive)
            .args(["-C"])
            .arg(&staging)
            .args(["  lead.png", "sub dir"])
            .status()
            .unwrap();
        assert!(status.success());

        let cfg = AppConfig::default();
        let (pages, has_ci, _) = list_7z_images(&cfg, &archive).unwrap();
        assert!(!has_ci);
        assert_eq!(pages, vec!["  lead.png", "sub dir/第 02 页.jpg"]);

        let traversal_listing = "-rw-r--r--  0 0      0          10 Dec 26 09:30 ../escape.png\n";
        let entries = parse_tvf_entries(&cfg, traversal_listing).unwrap();
        assert_eq!(entries, vec!["../escape.png"]);
        assert_eq!(
            sanitize_entry_path(&entries[0]).unwrap_err().code,
            crate::error::ErrorCode::PathTraversal
        );
    }
}
