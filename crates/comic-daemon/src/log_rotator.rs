use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use tracing_subscriber::fmt::MakeWriter;

pub const DEFAULT_MAX_LOG_BYTES: u64 = 5 * 1024 * 1024;
pub const DEFAULT_MAX_BACKUPS: usize = 2;

pub fn default_log_dir() -> PathBuf {
    if let Ok(dir) = std::env::var("PURECOMIC_LOG_DIR") {
        if !dir.trim().is_empty() {
            return PathBuf::from(dir);
        }
    }
    if let Some(home) = std::env::var_os("HOME") {
        PathBuf::from(home)
            .join("Library")
            .join("Logs")
            .join("PureComic")
    } else {
        std::env::temp_dir().join("PureComic").join("Logs")
    }
}

struct RotatingLogState {
    dir: PathBuf,
    filename: String,
    max_bytes: u64,
    max_backups: usize,
    file: Option<File>,
    written: u64,
}

impl RotatingLogState {
    fn open(dir: PathBuf, filename: String, max_bytes: u64, max_backups: usize) -> Self {
        let _ = fs::create_dir_all(&dir);
        let path = dir.join(&filename);
        let written = fs::metadata(&path).map(|m| m.len()).unwrap_or(0);
        let file = OpenOptions::new()
            .create(true)
            .append(true)
            .open(&path)
            .ok();
        Self {
            dir,
            filename,
            max_bytes: max_bytes.max(1024),
            max_backups,
            file,
            written,
        }
    }

    fn log_path(&self) -> PathBuf {
        self.dir.join(&self.filename)
    }

    fn backup_path(&self, idx: usize) -> PathBuf {
        self.dir.join(format!("{}.{}", self.filename, idx))
    }

    fn rotate(&mut self) {
        self.file = None;
        if self.max_backups > 0 {
            let oldest = self.backup_path(self.max_backups);
            let _ = fs::remove_file(&oldest);
            for i in (1..self.max_backups).rev() {
                let src = self.backup_path(i);
                if src.exists() {
                    let _ = fs::rename(&src, self.backup_path(i + 1));
                }
            }
            let active = self.log_path();
            if active.exists() {
                let _ = fs::rename(&active, self.backup_path(1));
            }
        } else {
            let _ = fs::remove_file(self.log_path());
        }
        self.written = 0;
        self.file = OpenOptions::new()
            .create(true)
            .append(true)
            .open(self.log_path())
            .ok();
    }

    fn write_bytes(&mut self, buf: &[u8]) {
        if self.written.saturating_add(buf.len() as u64) > self.max_bytes && self.written > 0 {
            self.rotate();
        }
        if let Some(ref mut f) = self.file {
            if f.write_all(buf).is_ok() {
                self.written = self.written.saturating_add(buf.len() as u64);
            }
        }
    }

    fn flush_file(&mut self) {
        if let Some(ref mut f) = self.file {
            let _ = f.flush();
        }
    }
}

#[derive(Clone)]
pub struct RotatingLogWriter {
    state: Arc<Mutex<RotatingLogState>>,
}

impl RotatingLogWriter {
    pub fn new(dir: &Path, filename: &str, max_bytes: u64, max_backups: usize) -> Self {
        Self {
            state: Arc::new(Mutex::new(RotatingLogState::open(
                dir.to_path_buf(),
                filename.to_string(),
                max_bytes,
                max_backups,
            ))),
        }
    }

    pub fn default_daemon() -> Self {
        Self::new(
            &default_log_dir(),
            "daemon.log",
            DEFAULT_MAX_LOG_BYTES,
            DEFAULT_MAX_BACKUPS,
        )
    }
}

pub struct TeeLogGuard {
    state: Arc<Mutex<RotatingLogState>>,
}

impl Write for TeeLogGuard {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        let _ = io::stderr().write_all(buf);
        if let Ok(mut st) = self.state.lock() {
            st.write_bytes(buf);
        }
        Ok(buf.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        let _ = io::stderr().flush();
        if let Ok(mut st) = self.state.lock() {
            st.flush_file();
        }
        Ok(())
    }
}

impl<'a> MakeWriter<'a> for RotatingLogWriter {
    type Writer = TeeLogGuard;

    fn make_writer(&'a self) -> Self::Writer {
        TeeLogGuard {
            state: self.state.clone(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rotates_at_threshold_and_keeps_max_3_files() {
        let tmp = tempfile::tempdir().unwrap();
        let writer = RotatingLogWriter::new(tmp.path(), "daemon.log", 1024, 2);

        let chunk = vec![b'A'; 600];
        for _ in 0..7 {
            let mut g = writer.make_writer();
            g.write_all(&chunk).unwrap();
            g.flush().unwrap();
        }

        assert!(tmp.path().join("daemon.log").is_file());
        assert!(tmp.path().join("daemon.log.1").is_file());
        assert!(tmp.path().join("daemon.log.2").is_file());
        assert!(!tmp.path().join("daemon.log.3").exists());
    }
}
