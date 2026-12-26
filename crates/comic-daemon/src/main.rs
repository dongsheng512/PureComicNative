use comic_daemon::{dispatch, protocol};

#[global_allocator]
static GLOBAL: mimalloc::MiMalloc = mimalloc::MiMalloc;

use comic_core::config::AppConfig;
use comic_core::Scheduler;
use protocol::{ProgressPayload, RpcError, RpcRequest, RpcResponse};
use serde_json::json;
use std::path::PathBuf;
use std::sync::Arc;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader, BufWriter};
use tokio::sync::mpsc;

#[derive(serde::Serialize)]
struct TypedRpcEvent<'a, T: serde::Serialize> {
    event: &'a str,
    payload: &'a T,
}

struct CliArgs {
    work_root: Option<PathBuf>,
    resources_dir: Option<PathBuf>,
    #[cfg_attr(not(debug_assertions), allow(dead_code))]
    allow_mock: bool,
}

fn parse_args() -> CliArgs {
    let mut args = std::env::args().skip(1);
    let mut work_root = None;
    let mut resources_dir = None;
    let mut allow_mock = false;

    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--work-root" => {
                if let Some(v) = args.next() {
                    work_root = Some(PathBuf::from(v));
                }
            }
            "--resources-dir" => {
                if let Some(v) = args.next() {
                    resources_dir = Some(PathBuf::from(v));
                }
            }
            "--allow-mock" => {
                allow_mock = true;
            }
            other => {
                tracing::warn!("ignoring unknown argument: {other}");
            }
        }
    }

    CliArgs {
        work_root,
        resources_dir,
        allow_mock,
    }
}

fn default_dev_work_root() -> PathBuf {
    if let Some(home) = std::env::var_os("HOME") {
        PathBuf::from(home)
            .join("Library")
            .join("Application Support")
            .join("app.comic.enhance.dev")
            .join("work")
    } else {
        std::env::temp_dir().join("PureComicDev").join("work")
    }
}

fn send_json_line<T: serde::Serialize>(tx: &mpsc::UnboundedSender<String>, value: &T) {
    match serde_json::to_string(value) {
        Ok(line) => {
            let _ = tx.send(line);
        }
        Err(e) => {
            tracing::error!("failed to serialize NDJSON frame: {e}");
        }
    }
}

#[tokio::main]
async fn main() {
    let log_writer = comic_daemon::log_rotator::RotatingLogWriter::default_daemon();
    tracing_subscriber::fmt()
        .with_writer(log_writer)
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "info,comic_core=debug".into()),
        )
        .init();

    let cli = parse_args();
    let mut cfg = AppConfig::from_env();
    cfg.work_root = cli.work_root.unwrap_or_else(default_dev_work_root);

    if let Some(res) = cli.resources_dir {
        comic_engines::paths::set_packaged_third_party(&res);
        if cfg.models_dir.is_none() {
            cfg.models_dir = Some(res);
        }
    }

    #[cfg(debug_assertions)]
    if cli.allow_mock {
        cfg.allow_mock_fallback = true;
    }
    #[cfg(not(debug_assertions))]
    {
        cfg.allow_mock_fallback = false;
    }

    if let Err(e) = cfg.ensure_dirs() {
        tracing::error!(
            "failed to ensure work dirs at {}: {e}",
            cfg.work_root.display()
        );
        std::process::exit(1);
    }

    let scheduler = match Scheduler::new(cfg) {
        Ok(s) => Arc::new(s),
        Err(e) => {
            tracing::error!("failed to initialize Scheduler: {e}");
            std::process::exit(1);
        }
    };
    scheduler.spawn_cache_maintenance();

    let (tx, mut rx) = mpsc::unbounded_channel::<String>();
    let writer_handle = tokio::spawn(async move {
        let mut stdout = BufWriter::with_capacity(64 * 1024, tokio::io::stdout());
        while let Some(first) = rx.recv().await {
            if stdout.write_all(first.as_bytes()).await.is_err() {
                break;
            }
            if stdout.write_all(b"\n").await.is_err() {
                break;
            }
            while let Ok(next) = rx.try_recv() {
                if stdout.write_all(next.as_bytes()).await.is_err() {
                    return;
                }
                if stdout.write_all(b"\n").await.is_err() {
                    return;
                }
            }
            if stdout.flush().await.is_err() {
                break;
            }
        }
    });

    let event_tx = tx.clone();
    scheduler
        .set_progress_callback(Arc::new(move |ev| {
            let payload = ProgressPayload {
                job_id: ev.job_id,
                stage: ev.stage,
                pages_done: ev.pages_done,
                pages_total: ev.pages_total,
                current_page: ev.current_page,
                eta_sec: ev.eta_sec,
                message: ev.message,
            };
            let frame = TypedRpcEvent {
                event: "job.progress",
                payload: &payload,
            };
            send_json_line(&event_tx, &frame);
        }))
        .await;

    let ready_payload = json!({
        "protocolVersion": protocol::PROTOCOL_VERSION,
        "pid": std::process::id(),
    });
    let ready = TypedRpcEvent {
        event: "daemon.ready",
        payload: &ready_payload,
    };
    send_json_line(&tx, &ready);

    let stdin = tokio::io::stdin();
    let mut lines = BufReader::new(stdin).lines();

    #[cfg(unix)]
    let mut sigterm = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
        .expect("install SIGTERM handler");

    loop {
        #[cfg(unix)]
        let next_line = tokio::select! {
            res = lines.next_line() => res,
            _ = sigterm.recv() => {
                tracing::info!("received SIGTERM, shutting down gracefully");
                break;
            }
        };
        #[cfg(not(unix))]
        let next_line = lines.next_line().await;

        match next_line {
            Ok(Some(line)) => {
                let trimmed = line.trim();
                if trimmed.is_empty() {
                    continue;
                }
                match serde_json::from_str::<RpcRequest>(trimmed) {
                    Ok(req) => {
                        let sched = scheduler.clone();
                        let resp_tx = tx.clone();
                        tokio::spawn(async move {
                            let resp =
                                match dispatch::dispatch(sched, &req.method, req.params).await {
                                    Ok(val) => RpcResponse::ok(req.id, val),
                                    Err(err) => RpcResponse::err(req.id, err),
                                };
                            send_json_line(&resp_tx, &resp);
                        });
                    }
                    Err(e) => {
                        if let Ok(partial) = serde_json::from_str::<serde_json::Value>(trimmed) {
                            if let Some(id) = partial.get("id").and_then(|v| v.as_u64()) {
                                let resp = RpcResponse::err(
                                    id,
                                    RpcError::invalid(format!("JSON 请求格式错误: {e}")),
                                );
                                send_json_line(&tx, &resp);
                                continue;
                            }
                        }
                        tracing::warn!("ignoring malformed NDJSON line: {e}");
                    }
                }
            }
            Ok(None) => {
                tracing::info!("stdin closed (EOF), draining scheduler before exit");
                break;
            }
            Err(e) => {
                tracing::warn!("stdin read error ({e}), draining scheduler before exit");
                break;
            }
        }
    }

    scheduler.shutdown(std::time::Duration::from_secs(5)).await;
    scheduler.clear_progress_callback().await;
    drop(tx);
    let _ = tokio::time::timeout(std::time::Duration::from_millis(500), writer_handle).await;
}
