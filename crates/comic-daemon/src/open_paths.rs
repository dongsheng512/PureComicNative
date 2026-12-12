use comic_core::security::is_symlink_path;
use std::path::{Path, PathBuf};

const COMIC_EXTS: &[&str] = &[
    "cbz", "cbr", "cb7", "zip", "rar", "7z", "epub", "mobi", "azw", "azw3", "pdf",
];
const IMAGE_EXTS: &[&str] = &["jpg", "jpeg", "png", "webp", "gif", "bmp", "avif"];

fn has_comic_ext(path: &Path) -> bool {
    path.extension()
        .and_then(|e| e.to_str())
        .map(|e| COMIC_EXTS.iter().any(|x| e.eq_ignore_ascii_case(x)))
        .unwrap_or(false)
}

fn is_image_file(path: &Path) -> bool {
    path.extension()
        .and_then(|x| x.to_str())
        .map(|x| IMAGE_EXTS.iter().any(|i| x.eq_ignore_ascii_case(i)))
        .unwrap_or(false)
}

/// 目录需包含至少一个漫画/图片文件。最多下探 3 层，每层/总计有上限，避免扫整盘。
fn dir_contains_comic_content(path: &Path) -> bool {
    const MAX_DEPTH: usize = 3;
    const MAX_PER_DIR: usize = 128;
    const MAX_VISITS: usize = 512;

    fn walk(path: &Path, depth: usize, visits: &mut usize) -> bool {
        if depth > MAX_DEPTH || *visits >= MAX_VISITS {
            return false;
        }
        let rd = match std::fs::read_dir(path) {
            Ok(rd) => rd,
            Err(_) => return false,
        };
        for (n, e) in rd.flatten().enumerate() {
            if n >= MAX_PER_DIR || *visits >= MAX_VISITS {
                break;
            }
            *visits += 1;
            let p = e.path();
            if p.is_file() && !is_symlink_path(&p) && (has_comic_ext(&p) || is_image_file(&p)) {
                return true;
            }
            if p.is_dir() && walk(&p, depth + 1, visits) {
                return true;
            }
        }
        false
    }

    let mut visits = 0usize;
    walk(path, 0, &mut visits)
}

pub fn is_allowed_comic_path(path: &Path) -> bool {
    if !path.exists() {
        return false;
    }
    if path.is_dir() {
        return dir_contains_comic_content(path);
    }
    if !path.is_file() {
        return false;
    }
    has_comic_ext(path)
}

fn percent_decode(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(h), Some(l)) = (
                (bytes[i + 1] as char).to_digit(16),
                (bytes[i + 2] as char).to_digit(16),
            ) {
                out.push(((h << 4) | l) as u8);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn parse_file_url_path(raw: &str) -> Option<PathBuf> {
    if let Some(rest) = raw.strip_prefix("file://") {
        let without_host = if let Some(stripped) = rest.strip_prefix("localhost/") {
            format!("/{stripped}")
        } else if rest.starts_with('/') {
            rest.to_string()
        } else {
            return None;
        };
        return Some(PathBuf::from(percent_decode(&without_host)));
    }
    if raw.contains("://") {
        return None;
    }
    Some(PathBuf::from(raw))
}

/// 规范化为绝对路径字符串；非法或不存在则 None。
pub fn normalize_open_path(raw: &str) -> Option<String> {
    let trimmed = raw.trim().trim_matches('"');
    if trimmed.is_empty() || trimmed.starts_with('-') {
        return None;
    }
    let path = parse_file_url_path(trimmed)?;
    let path = std::fs::canonicalize(&path).unwrap_or(path);
    if !is_allowed_comic_path(&path) {
        return None;
    }
    Some(path.to_string_lossy().into_owned())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_flags_and_empty() {
        assert!(normalize_open_path("").is_none());
        assert!(normalize_open_path("--help").is_none());
        assert!(normalize_open_path("https://example.com/a.cbz").is_none());
    }

    #[test]
    fn accepts_nested_folder_comic_and_file_url() {
        let root = std::env::temp_dir().join(format!(
            "purecomic-open-{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0)
        ));
        let nested = root.join("Vol 1").join("Ch1");
        std::fs::create_dir_all(&nested).unwrap();
        std::fs::write(nested.join("001.jpg"), [0xff, 0xd8, 0xff, 0xd9]).unwrap();

        let normalized = normalize_open_path(&root.to_string_lossy());
        assert!(normalized.is_some());

        let encoded = format!("file://{}", root.to_string_lossy().replace(' ', "%20"));
        assert!(normalize_open_path(&encoded).is_some());

        let _ = std::fs::remove_dir_all(&root);
    }
}
