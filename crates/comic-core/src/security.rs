//! Archive safety limits: zip bomb, path traversal, symlink rejection.

use crate::config::AppConfig;
use crate::error::{AppError, AppResult};
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU8, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

/// True when the path itself is a symbolic link（不跟随目标）。
/// 文件夹漫画按「文件夹即漫画根」处理，页文件一律不允许链接出根。
pub fn is_symlink_path(p: &Path) -> bool {
    p.symlink_metadata()
        .map(|m| m.file_type().is_symlink())
        .unwrap_or(false)
}

pub fn sanitize_entry_path(name: &str) -> AppResult<PathBuf> {
    let path = Path::new(name);
    if path.is_absolute() {
        return Err(AppError::path_traversal(format!(
            "拒绝绝对路径条目: {name}"
        )));
    }
    let mut out = PathBuf::new();
    for c in path.components() {
        match c {
            Component::Normal(s) => out.push(s),
            Component::CurDir => {}
            Component::ParentDir => {
                return Err(AppError::path_traversal(format!("拒绝父目录穿越: {name}")));
            }
            Component::RootDir | Component::Prefix(_) => {
                return Err(AppError::path_traversal(format!("拒绝非法路径: {name}")));
            }
        }
    }
    if out.as_os_str().is_empty() {
        return Err(AppError::path_traversal("空路径条目"));
    }
    Ok(out)
}

pub fn check_entry_limits(
    cfg: &AppConfig,
    entry_index: u32,
    compressed_size: u64,
    uncompressed_size: u64,
    total_uncompressed: u64,
) -> AppResult<()> {
    if entry_index >= cfg.max_archive_entries {
        return Err(AppError::new(
            crate::error::ErrorCode::UnsupportedFormat,
            format!("压缩包条目数超过上限 ({})", cfg.max_archive_entries),
        ));
    }
    if uncompressed_size > cfg.max_page_bytes {
        return Err(AppError::new(
            crate::error::ErrorCode::UnsupportedFormat,
            format!(
                "单文件解压后过大 ({} > {} bytes)",
                uncompressed_size, cfg.max_page_bytes
            ),
        ));
    }
    if total_uncompressed.saturating_add(uncompressed_size) > cfg.max_extract_bytes {
        return Err(AppError::disk(format!(
            "解压总量将超过上限 ({} bytes)",
            cfg.max_extract_bytes
        )));
    }
    // Zip-bomb 启发：仅当「解压后较大」且压缩比异常时拦截。
    // 小文件高压缩比（漫画线稿）很常见，不应拒绝。
    const RATIO_CHECK_MIN_UNCOMPRESSED: u64 = 8 * 1024 * 1024; // 8 MiB
    if compressed_size > 0 && uncompressed_size >= RATIO_CHECK_MIN_UNCOMPRESSED {
        let ratio = uncompressed_size as f64 / compressed_size as f64;
        if ratio > cfg.max_compression_ratio {
            return Err(AppError::new(
                crate::error::ErrorCode::UnsupportedFormat,
                format!(
                    "可疑压缩比 {:.1}（上限 {}，条目解压后 {} bytes）",
                    ratio, cfg.max_compression_ratio, uncompressed_size
                ),
            ));
        }
    }
    Ok(())
}

const WATCHDOG_NONE: u8 = 0;
const WATCHDOG_TIMEOUT: u8 = 1;
const WATCHDOG_CANCELLED: u8 = 2;

struct ProcessWatchdog {
    finished: Arc<AtomicBool>,
    reason: Arc<AtomicU8>,
    handle: Option<std::thread::JoinHandle<()>>,
}

impl ProcessWatchdog {
    fn spawn(pid: u32, timeout: Duration, cancel: Option<&AtomicBool>) -> Self {
        let finished = Arc::new(AtomicBool::new(false));
        let reason = Arc::new(AtomicU8::new(WATCHDOG_NONE));
        let cancel_ptr = cancel.map(|c| c as *const AtomicBool as usize);
        let fin_bg = finished.clone();
        let reason_bg = reason.clone();

        let handle = std::thread::spawn(move || {
            let start = Instant::now();
            while !fin_bg.load(Ordering::Acquire) {
                let is_cancelled = cancel_ptr
                    .map(|addr| unsafe { &*(addr as *const AtomicBool) }.load(Ordering::Acquire))
                    .unwrap_or(false);
                if is_cancelled {
                    reason_bg.store(WATCHDOG_CANCELLED, Ordering::Release);
                    kill_pid(pid);
                    break;
                }
                if start.elapsed() >= timeout {
                    reason_bg.store(WATCHDOG_TIMEOUT, Ordering::Release);
                    kill_pid(pid);
                    break;
                }
                std::thread::sleep(Duration::from_millis(20));
            }
        });

        Self {
            finished,
            reason,
            handle: Some(handle),
        }
    }

    fn finish(mut self) -> u8 {
        self.finished.store(true, Ordering::Release);
        if let Some(h) = self.handle.take() {
            let _ = h.join();
        }
        self.reason.load(Ordering::Acquire)
    }
}

impl Drop for ProcessWatchdog {
    fn drop(&mut self) {
        self.finished.store(true, Ordering::Release);
        if let Some(h) = self.handle.take() {
            let _ = h.join();
        }
    }
}

fn configure_process_group(cmd: &mut std::process::Command) {
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        unsafe {
            cmd.pre_exec(|| {
                if libc::setpgid(0, 0) != 0 {
                    return Err(std::io::Error::last_os_error());
                }
                Ok(())
            });
        }
    }
}

fn kill_pid(pid: u32) {
    #[cfg(unix)]
    if pid > 0 {
        unsafe {
            let _ = libc::kill(-(pid as libc::pid_t), libc::SIGKILL);
            let _ = libc::kill(pid as libc::pid_t, libc::SIGKILL);
        }
    }
}

/// Stream a child process stdout directly to `dest` with a hard byte limit.
/// Kills the child immediately if output exceeds `max_bytes` so a bomb cannot exhaust RAM or disk.
pub fn stream_command_stdout_to_file(
    cmd: std::process::Command,
    dest: &Path,
    max_bytes: u64,
    label: &str,
) -> AppResult<u64> {
    stream_command_stdout_to_file_with_limits(
        cmd,
        dest,
        max_bytes,
        Duration::from_secs(60),
        None,
        label,
    )
}

pub fn stream_command_stdout_to_file_with_limits(
    mut cmd: std::process::Command,
    dest: &Path,
    max_bytes: u64,
    timeout: Duration,
    cancel: Option<&AtomicBool>,
    label: &str,
) -> AppResult<u64> {
    use std::io::{BufWriter, Read, Write};
    use std::process::Stdio;

    if cancel.is_some_and(|c| c.load(Ordering::Acquire)) {
        return Err(AppError::cancelled());
    }

    if let Some(parent) = dest.parent() {
        std::fs::create_dir_all(parent)?;
    }

    cmd.stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    configure_process_group(&mut cmd);

    let mut child = cmd
        .spawn()
        .map_err(|e| AppError::internal(format!("启动外部解压进程失败 ({label}): {e}")))?;

    let pid = child.id();
    let watchdog = ProcessWatchdog::spawn(pid, timeout, cancel);

    let stderr_handle = child.stderr.take().map(|err| {
        std::thread::spawn(move || {
            let mut buf = Vec::new();
            let _ = err.take(8 * 1024).read_to_end(&mut buf);
            String::from_utf8_lossy(&buf).trim().to_string()
        })
    });

    let mut stdout = child
        .stdout
        .take()
        .ok_or_else(|| AppError::internal(format!("无法读取解压输出 ({label})")))?;

    let file = std::fs::File::create(dest)?;
    let mut writer = BufWriter::new(file);
    let mut chunk = [0u8; 64 * 1024];
    let mut written = 0u64;

    loop {
        let n = match stdout.read(&mut chunk) {
            Ok(0) => break,
            Ok(n) => n,
            Err(e) => {
                drop(writer);
                kill_pid(pid);
                let _ = child.kill();
                let _ = child.wait();
                let reason = watchdog.finish();
                if let Some(h) = stderr_handle {
                    let _ = h.join();
                }
                let _ = std::fs::remove_file(dest);
                return match reason {
                    WATCHDOG_CANCELLED => Err(AppError::cancelled()),
                    WATCHDOG_TIMEOUT => Err(AppError::new(
                        crate::error::ErrorCode::Timeout,
                        format!("抽取 {label} 超时"),
                    )),
                    _ => Err(AppError::internal(format!("读取 {label} 失败: {e}"))),
                };
            }
        };

        written = written.saturating_add(n as u64);
        if written > max_bytes {
            drop(writer);
            kill_pid(pid);
            let _ = child.kill();
            let _ = child.wait();
            let _ = watchdog.finish();
            if let Some(h) = stderr_handle {
                let _ = h.join();
            }
            let _ = std::fs::remove_file(dest);
            return Err(AppError::new(
                crate::error::ErrorCode::UnsupportedFormat,
                format!("{label} 解压后超过单页上限 ({max_bytes} bytes)"),
            ));
        }

        if let Err(e) = writer.write_all(&chunk[..n]) {
            drop(writer);
            kill_pid(pid);
            let _ = child.kill();
            let _ = child.wait();
            let _ = watchdog.finish();
            if let Some(h) = stderr_handle {
                let _ = h.join();
            }
            let _ = std::fs::remove_file(dest);
            return Err(e.into());
        }
    }

    if let Err(e) = writer.flush() {
        kill_pid(pid);
        let _ = child.kill();
        let _ = child.wait();
        let _ = watchdog.finish();
        if let Some(h) = stderr_handle {
            let _ = h.join();
        }
        let _ = std::fs::remove_file(dest);
        return Err(e.into());
    }
    drop(writer);

    let status = child.wait()?;
    let reason = watchdog.finish();
    let stderr_msg = stderr_handle
        .and_then(|h| h.join().ok())
        .unwrap_or_default();

    if reason == WATCHDOG_CANCELLED {
        let _ = std::fs::remove_file(dest);
        return Err(AppError::cancelled());
    }
    if reason == WATCHDOG_TIMEOUT {
        let _ = std::fs::remove_file(dest);
        return Err(AppError::new(
            crate::error::ErrorCode::Timeout,
            format!("抽取 {label} 超时"),
        ));
    }

    if !status.success() || written == 0 {
        let _ = std::fs::remove_file(dest);
        return Err(AppError::not_found(format!(
            "无法抽取 {label}: {}",
            if stderr_msg.is_empty() {
                "输出为空或解压失败".to_string()
            } else {
                stderr_msg
            }
        )));
    }

    Ok(written)
}

/// Run a short-lived external extractor command with bounded output, timeout, and cancellation.
pub fn run_command_bounded(
    cmd: std::process::Command,
    timeout: Duration,
    cancel: Option<&AtomicBool>,
    label: &str,
) -> AppResult<std::process::Output> {
    run_command_with_output_limit(cmd, 64 * 1024, timeout, cancel, label)
}

/// Run an external command with configurable stdout limit, timeout, and cancellation.
pub fn run_command_with_output_limit(
    mut cmd: std::process::Command,
    max_stdout_bytes: usize,
    timeout: Duration,
    cancel: Option<&AtomicBool>,
    label: &str,
) -> AppResult<std::process::Output> {
    use std::io::Read;
    use std::process::Stdio;

    if cancel.is_some_and(|c| c.load(Ordering::Acquire)) {
        return Err(AppError::cancelled());
    }

    cmd.stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    configure_process_group(&mut cmd);

    let mut child = cmd
        .spawn()
        .map_err(|e| AppError::internal(format!("启动 {label} 失败: {e}")))?;

    let pid = child.id();
    let watchdog = ProcessWatchdog::spawn(pid, timeout, cancel);
    let stdout_overflow = Arc::new(AtomicBool::new(false));
    let overflow_flag = stdout_overflow.clone();

    let stdout_handle = child.stdout.take().map(|out| {
        std::thread::spawn(move || {
            let mut buf = Vec::new();
            let mut limited = out.take((max_stdout_bytes as u64).saturating_add(1));
            let _ = limited.read_to_end(&mut buf);
            if buf.len() > max_stdout_bytes {
                overflow_flag.store(true, Ordering::Release);
                kill_pid(pid);
                buf.truncate(max_stdout_bytes);
            }
            buf
        })
    });
    let stderr_handle = child.stderr.take().map(|err| {
        std::thread::spawn(move || {
            let mut buf = Vec::new();
            let _ = err.take(8 * 1024).read_to_end(&mut buf);
            buf
        })
    });

    let status = child.wait()?;
    let reason = watchdog.finish();
    let stdout = stdout_handle
        .and_then(|h| h.join().ok())
        .unwrap_or_default();
    let stderr = stderr_handle
        .and_then(|h| h.join().ok())
        .unwrap_or_default();

    if reason == WATCHDOG_CANCELLED {
        return Err(AppError::cancelled());
    }
    if reason == WATCHDOG_TIMEOUT {
        return Err(AppError::new(
            crate::error::ErrorCode::Timeout,
            format!("{label} 执行超时"),
        ));
    }
    if stdout_overflow.load(Ordering::Acquire) {
        return Err(AppError::new(
            crate::error::ErrorCode::UnsupportedFormat,
            format!("{label} 输出超过上限 ({max_stdout_bytes} bytes)"),
        ));
    }

    Ok(std::process::Output {
        status,
        stdout,
        stderr,
    })
}

/// Validate an extracted archive directory tree: reject symlinks, special files,
/// root escapes, oversized pages, and total extracted bytes exceeding limits.
pub fn validate_extracted_tree(
    root: &Path,
    max_page_bytes: u64,
    max_extract_bytes: u64,
) -> AppResult<u64> {
    let canon_root = std::fs::canonicalize(root)?;
    let mut total_bytes = 0u64;

    for entry in walkdir::WalkDir::new(root).follow_links(false) {
        let entry = entry.map_err(|e| AppError::internal(format!("检查解压目录失败: {e}")))?;
        let p = entry.path();
        if p == root {
            continue;
        }
        let meta = std::fs::symlink_metadata(p)?;
        let ft = meta.file_type();
        if ft.is_symlink() {
            return Err(AppError::path_traversal(format!(
                "拒绝压缩包符号链接条目: {}",
                p.display()
            )));
        }
        if !ft.is_file() && !ft.is_dir() {
            return Err(AppError::path_traversal(format!(
                "拒绝压缩包特殊文件条目: {}",
                p.display()
            )));
        }
        let canon_p = std::fs::canonicalize(p)?;
        if !canon_p.starts_with(&canon_root) {
            return Err(AppError::path_traversal(format!(
                "拒绝越界解压路径: {}",
                p.display()
            )));
        }
        if ft.is_file() {
            let len = meta.len();
            if len > max_page_bytes {
                return Err(AppError::new(
                    crate::error::ErrorCode::UnsupportedFormat,
                    format!("解压单文件过大 ({len} > {max_page_bytes} bytes)"),
                ));
            }
            total_bytes = total_bytes.saturating_add(len);
            if total_bytes > max_extract_bytes {
                return Err(AppError::disk(format!(
                    "解压总量超过上限 ({max_extract_bytes} bytes)"
                )));
            }
        }
    }

    Ok(total_bytes)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_traversal() {
        assert!(sanitize_entry_path("../etc/passwd").is_err());
        assert!(sanitize_entry_path("/abs/path").is_err());
        assert!(sanitize_entry_path("ok/page.jpg").is_ok());
    }

    #[test]
    fn allows_high_ratio_small_entries() {
        let cfg = AppConfig::default();
        // 5 MiB 解压 / ~45 KiB 压缩 ≈ 110×，漫画常见，且 < 8 MiB 门槛 → 放行
        assert!(check_entry_limits(&cfg, 0, 45_000, 5_000_000, 0).is_ok());
    }

    #[test]
    fn rejects_bomb_like_ratio_on_large_entry() {
        let cfg = AppConfig::default();
        // 50 MiB / 50 KiB = 1000× > 500，且解压后 ≥ 8 MiB → 拒绝
        assert!(check_entry_limits(&cfg, 0, 50_000, 50 * 1024 * 1024, 0).is_err());
    }

    #[test]
    fn stream_command_stdout_kills_child_and_removes_partial_on_limit() {
        let tmp = tempfile::tempdir().unwrap();
        let dest = tmp.path().join("page.bin");
        let mut cmd = std::process::Command::new("/bin/sh");
        cmd.args(["-c", "dd if=/dev/zero bs=4096 count=64 2>/dev/null"]);
        let err = stream_command_stdout_to_file(cmd, &dest, 8 * 1024, "test-bomb").unwrap_err();
        assert_eq!(err.code, crate::error::ErrorCode::UnsupportedFormat);
        assert!(!dest.exists());
    }

    #[cfg(unix)]
    #[test]
    fn run_command_with_output_limit_cancels_inflight_promptly() {
        let cancel = Arc::new(AtomicBool::new(false));
        let flag = cancel.clone();
        let handle = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(100));
            flag.store(true, Ordering::Release);
        });
        let mut cmd = std::process::Command::new("/bin/sh");
        cmd.args(["-c", "sleep 5"]);
        let start = Instant::now();
        let err = run_command_with_output_limit(
            cmd,
            64 * 1024,
            Duration::from_secs(10),
            Some(cancel.as_ref()),
            "test-cancel",
        )
        .unwrap_err();
        let elapsed = start.elapsed();
        let _ = handle.join();
        assert_eq!(err.code, crate::error::ErrorCode::Cancelled);
        assert!(
            elapsed < Duration::from_millis(1500),
            "expected prompt cancel, took {elapsed:?}"
        );
    }

    #[cfg(unix)]
    #[test]
    fn run_command_with_output_limit_rejects_oversized_stdout() {
        let mut cmd = std::process::Command::new("/bin/sh");
        cmd.args(["-c", "dd if=/dev/zero bs=4096 count=1 2>/dev/null"]);
        let err = run_command_with_output_limit(
            cmd,
            256,
            Duration::from_secs(10),
            None,
            "test-stdout-limit",
        )
        .unwrap_err();
        assert_eq!(err.code, crate::error::ErrorCode::UnsupportedFormat);
    }
}
