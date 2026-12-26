//! Doctor / diagnostics bundle for support.

use crate::config::AppConfig;
use crate::error::AppResult;
use comic_engines::{EngineStatus, GpuInfo, UpscaleEngine};
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::SystemTime;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DoctorReport {
    pub app_version: String,
    pub engine: EngineStatus,
    pub gpus: Vec<GpuInfo>,
    pub work_root: String,
    pub use_mock_engine: bool,
    pub os: String,
    pub arch: String,
    pub free_work_bytes: Option<u64>,
    pub jobs_on_disk: u32,
    pub timestamp: String,
    /// Host triple folder under third_party (e.g. darwin-arm64)
    pub host_target: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub waifu2x_binary: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub waifu2x_models: Option<String>,
    pub waifu2x_bundle_found: bool,
    /// `directory` (one process + -j) or `parallel` pages
    pub enhance_mode: String,
    /// waifu2x `-j load:proc:save`
    pub waifu2x_jobs: String,
    pub extract_concurrency: usize,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub unrar_binary: Option<String>,
    pub unrar_found: bool,
}

pub async fn collect_doctor(
    cfg: &AppConfig,
    engine: Arc<dyn UpscaleEngine>,
) -> AppResult<DoctorReport> {
    let gpus = engine.list_gpus().await.unwrap_or_default();
    let status = engine.status();
    let cfg_clone = cfg.clone();
    tokio::task::spawn_blocking(move || build_doctor_report(&cfg_clone, status, gpus))
        .await
        .map_err(|e| crate::error::AppError::internal(format!("doctor join: {e}")))
}

fn build_doctor_report(cfg: &AppConfig, engine: EngineStatus, gpus: Vec<GpuInfo>) -> DoctorReport {
    let free = fs2::available_space(&cfg.work_root)
        .ok()
        .or_else(|| fs2::available_space(std::env::temp_dir()).ok());
    let mut jobs_on_disk = 0u32;
    if let Ok(rd) = std::fs::read_dir(cfg.jobs_dir()) {
        jobs_on_disk = rd.filter_map(|e| e.ok()).count() as u32;
    }
    let resolved =
        comic_engines::resolve_waifu2x_paths(cfg.waifu2x_bin.as_deref(), cfg.models_dir.as_deref());
    let unrar_resolved = crate::unrar::resolve_unrar(cfg);
    DoctorReport {
        app_version: env!("CARGO_PKG_VERSION").into(),
        engine,
        gpus,
        work_root: cfg.work_root.display().to_string(),
        use_mock_engine: cfg.use_mock_engine,
        os: std::env::consts::OS.into(),
        arch: std::env::consts::ARCH.into(),
        free_work_bytes: free,
        jobs_on_disk,
        timestamp: chrono::Utc::now().to_rfc3339(),
        host_target: comic_engines::host_target_triple().into(),
        waifu2x_binary: resolved.as_ref().map(|p| p.binary.display().to_string()),
        waifu2x_models: resolved
            .as_ref()
            .map(|p| p.models_dir.display().to_string()),
        waifu2x_bundle_found: resolved.is_some(),
        enhance_mode: if cfg.use_directory_enhance() {
            "directory".into()
        } else {
            "parallel".into()
        },
        waifu2x_jobs: cfg.resolved_waifu2x_jobs(),
        extract_concurrency: if cfg.extract_concurrency == 0 {
            num_cpus::get()
        } else {
            cfg.extract_concurrency
        },
        unrar_binary: unrar_resolved.as_ref().map(|p| p.display().to_string()),
        unrar_found: unrar_resolved.is_some(),
    }
}

/// 路径脱敏：`$HOME` → `~`，`work_root` → `$WORK`。诊断包会离开本机，
/// 绝对路径（家目录、外接卷、用户名）不应随包泄露。
fn redact(text: &str, cfg: &AppConfig) -> String {
    let mut s = text.to_string();
    if let Ok(home) = std::env::var("HOME") {
        if !home.is_empty() {
            s = s.replace(&home, "~");
        }
    }
    let work = cfg.work_root.display().to_string();
    if !work.is_empty() {
        s = s.replace(&work, "$WORK");
    }
    s
}

fn read_file_tail(path: &Path, max_bytes: usize) -> std::io::Result<Vec<u8>> {
    use std::io::{Read, Seek, SeekFrom};

    let mut file = std::fs::File::open(path)?;
    let len = file.metadata()?.len();
    let max_u64 = max_bytes as u64;
    if len > max_u64 {
        file.seek(SeekFrom::End(-(max_u64 as i64)))?;
    }
    let mut buf = Vec::with_capacity(len.min(max_u64) as usize);
    file.take(max_u64).read_to_end(&mut buf)?;
    Ok(buf)
}

/// Write a small diagnostics zip under `out_dir` (or work_root/diagnostics).
pub async fn export_diagnostics_zip(
    cfg: &AppConfig,
    engine: Arc<dyn UpscaleEngine>,
    out_dir: Option<&Path>,
) -> AppResult<PathBuf> {
    let report = collect_doctor(cfg, engine).await?;
    let cfg_clone = cfg.clone();
    let out_dir_buf = out_dir.map(|p| p.to_path_buf());
    tokio::task::spawn_blocking(move || {
        write_diagnostics_zip(&cfg_clone, &report, out_dir_buf.as_deref())
    })
    .await
    .map_err(|e| crate::error::AppError::internal(format!("diagnostics join: {e}")))?
}

fn write_diagnostics_zip(
    cfg: &AppConfig,
    report: &DoctorReport,
    out_dir: Option<&Path>,
) -> AppResult<PathBuf> {
    use std::fs::File;
    use std::io::Write;
    use zip::write::SimpleFileOptions;
    use zip::{CompressionMethod, ZipWriter};

    let dir = out_dir
        .map(|p| p.to_path_buf())
        .unwrap_or_else(|| cfg.work_root.join("diagnostics"));
    std::fs::create_dir_all(&dir)?;
    let stamp = SystemTime::now()
        .duration_since(SystemTime::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let path = dir.join(format!("purecomic-diag-{stamp}.zip"));

    let file = File::create(&path)?;
    let mut zip = ZipWriter::new(file);
    let opts = SimpleFileOptions::default().compression_method(CompressionMethod::Deflated);

    let json = serde_json::to_vec_pretty(report)?;
    let json_redacted = redact(&String::from_utf8_lossy(&json), cfg);
    zip.start_file("doctor.json", opts)
        .map_err(|e| crate::error::AppError::internal(format!("zip: {e}")))?;
    zip.write_all(json_redacted.as_bytes())?;

    // include up to 5 most recent jobs (redacted paths partially — keep basenames)
    if let Ok(rd) = std::fs::read_dir(cfg.jobs_dir()) {
        let mut job_dirs: Vec<(SystemTime, PathBuf, String)> = rd
            .flatten()
            .filter_map(|e| {
                let p = e.path();
                if !p.is_dir() {
                    return None;
                }
                let modified = e
                    .metadata()
                    .and_then(|m| m.modified())
                    .unwrap_or(SystemTime::UNIX_EPOCH);
                Some((modified, p, e.file_name().to_string_lossy().into_owned()))
            })
            .collect();
        job_dirs.sort_by_key(|b| std::cmp::Reverse(b.0));

        let mut count = 0usize;
        for (_, job_dir, dir_name) in job_dirs {
            if count >= 5 {
                break;
            }
            let mut included = false;
            let log = job_dir.join("job.log");
            if log.is_file() {
                if let Ok(data) = std::fs::read_to_string(&log) {
                    let name = format!("jobs/{dir_name}/job.log");
                    let _ = zip.start_file(name, opts);
                    let _ = zip.write_all(redact(&data, cfg).as_bytes());
                    included = true;
                }
            }
            let man = job_dir.join("manifest.json");
            if man.is_file() {
                if let Ok(data) = std::fs::read_to_string(&man) {
                    let name = format!("jobs/{dir_name}/manifest.json");
                    let _ = zip.start_file(name, opts);
                    let _ = zip.write_all(redact(&data, cfg).as_bytes());
                    included = true;
                }
            }
            if included {
                count += 1;
            }
        }
    }

    // include trailing 256 KiB of daemon.log (redacted) if present
    let daemon_log_path = if let Ok(dir) = std::env::var("PURECOMIC_LOG_DIR") {
        PathBuf::from(dir).join("daemon.log")
    } else if let Some(home) = std::env::var_os("HOME") {
        PathBuf::from(home)
            .join("Library")
            .join("Logs")
            .join("PureComic")
            .join("daemon.log")
    } else {
        std::env::temp_dir()
            .join("PureComic")
            .join("Logs")
            .join("daemon.log")
    };
    if daemon_log_path.is_file() {
        const MAX_LOG_TAIL: usize = 256 * 1024;
        if let Ok(tail) = read_file_tail(&daemon_log_path, MAX_LOG_TAIL) {
            let text = String::from_utf8_lossy(&tail);
            let _ = zip.start_file("daemon.log", opts);
            let _ = zip.write_all(redact(&text, cfg).as_bytes());
        }
    }

    zip.finish()
        .map_err(|e| crate::error::AppError::internal(format!("zip finish: {e}")))?;
    Ok(path)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn redact_replaces_home_and_work_root() {
        let dir = tempfile::tempdir().unwrap();
        let cfg = AppConfig {
            work_root: dir.path().join("work"),
            ..Default::default()
        };
        let text = format!(
            "source={} log={}/jobs/x/manifest.json",
            cfg.work_root.display(),
            cfg.work_root.display()
        );
        assert_eq!(
            redact(&text, &cfg),
            "source=$WORK log=$WORK/jobs/x/manifest.json"
        );
    }

    #[tokio::test]
    async fn export_diagnostics_embeds_redacted_daemon_log() {
        let dir = tempfile::tempdir().unwrap();
        let log_dir = dir.path().join("logs");
        std::fs::create_dir_all(&log_dir).unwrap();
        let home = std::env::var("HOME").unwrap_or_else(|_| "/Users/test".into());
        std::fs::write(
            log_dir.join("daemon.log"),
            format!("INFO started home={home}/Books/a.cbz\n"),
        )
        .unwrap();
        std::env::set_var("PURECOMIC_LOG_DIR", &log_dir);

        let cfg = AppConfig {
            work_root: dir.path().join("work"),
            allow_mock_fallback: true,
            ..Default::default()
        };
        cfg.ensure_dirs().unwrap();
        let engine = Arc::new(comic_engines::MockEngine::default());
        let zip_path = export_diagnostics_zip(&cfg, engine, None).await.unwrap();
        std::env::remove_var("PURECOMIC_LOG_DIR");

        let file = std::fs::File::open(&zip_path).unwrap();
        let mut archive = zip::ZipArchive::new(file).unwrap();
        let mut entry = archive.by_name("daemon.log").expect("daemon.log in zip");
        let mut content = String::new();
        std::io::Read::read_to_string(&mut entry, &mut content).unwrap();
        assert!(!content.contains(&home));
        assert!(content.contains("~/Books/a.cbz"));
    }

    #[tokio::test]
    async fn export_diagnostics_caps_manifest_only_jobs_and_tails_large_log() {
        let dir = tempfile::tempdir().unwrap();
        let cfg = AppConfig {
            work_root: dir.path().join("work"),
            allow_mock_fallback: true,
            ..Default::default()
        };
        cfg.ensure_dirs().unwrap();
        for i in 0..8 {
            let jd = cfg.jobs_dir().join(format!("job-{i}"));
            std::fs::create_dir_all(&jd).unwrap();
            std::fs::write(jd.join("manifest.json"), format!("{{\"i\":{i}}}")).unwrap();
        }
        let log_dir = dir.path().join("logs");
        std::fs::create_dir_all(&log_dir).unwrap();
        let log_path = log_dir.join("daemon.log");
        let mut big = vec![b'A'; 300 * 1024];
        big.extend_from_slice(b"TAIL_MARKER_12345\n");
        std::fs::write(&log_path, &big).unwrap();

        let tail = read_file_tail(&log_path, 256 * 1024).unwrap();
        assert_eq!(tail.len(), 256 * 1024);
        assert!(tail.ends_with(b"TAIL_MARKER_12345\n"));

        let report = DoctorReport {
            app_version: "test".into(),
            engine: comic_engines::MockEngine::default().status(),
            gpus: vec![],
            work_root: cfg.work_root.display().to_string(),
            use_mock_engine: true,
            os: "macos".into(),
            arch: "aarch64".into(),
            free_work_bytes: None,
            jobs_on_disk: 8,
            timestamp: "now".into(),
            host_target: "darwin-arm64".into(),
            waifu2x_binary: None,
            waifu2x_models: None,
            waifu2x_bundle_found: false,
            enhance_mode: "directory".into(),
            waifu2x_jobs: "2:2:2".into(),
            extract_concurrency: 2,
            unrar_binary: None,
            unrar_found: false,
        };
        let zip_path = write_diagnostics_zip(&cfg, &report, None).unwrap();
        let file = std::fs::File::open(&zip_path).unwrap();
        let mut archive = zip::ZipArchive::new(file).unwrap();
        let mut manifest_count = 0usize;
        for i in 0..archive.len() {
            let name = archive.by_index(i).unwrap().name().to_string();
            if name.starts_with("jobs/") && name.ends_with("/manifest.json") {
                manifest_count += 1;
            }
        }
        assert_eq!(manifest_count, 5);
    }
}
