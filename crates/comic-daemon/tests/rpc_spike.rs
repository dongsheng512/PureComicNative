use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Write};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

const TINY_PNG: &[u8] = &[
    0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52,
    0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1f, 0x15, 0xc4,
    0x89, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9c, 0x63, 0x00, 0x01, 0x00, 0x00,
    0x05, 0x00, 0x01, 0x0d, 0x0a, 0x2d, 0xb4, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4e, 0x44, 0xae,
    0x42, 0x60, 0x82,
];

fn rpc_call(
    stdin: &mut impl Write,
    reader: &mut BufReader<std::process::ChildStdout>,
    id: u64,
    method: &str,
    params: Value,
) -> Value {
    let req = json!({ "id": id, "method": method, "params": params });
    writeln!(stdin, "{req}").unwrap();
    stdin.flush().unwrap();
    let mut line = String::new();
    reader.read_line(&mut line).unwrap();
    let resp: Value = serde_json::from_str(line.trim()).unwrap();
    assert_eq!(resp["id"], id);
    resp
}

#[test]
fn daemon_rpc_spike_and_eof_exit() {
    let temp = tempfile::tempdir().expect("tempdir");
    let bin = env!("CARGO_BIN_EXE_purecomic-daemon");

    let mut child = Command::new(bin)
        .arg("--work-root")
        .arg(temp.path())
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn purecomic-daemon");

    let mut stdin = child.stdin.take().expect("stdin");
    let stdout = child.stdout.take().expect("stdout");
    let mut reader = BufReader::new(stdout);

    // 1. First frame must be daemon.ready
    let mut line = String::new();
    reader.read_line(&mut line).expect("read ready");
    let ready: Value = serde_json::from_str(line.trim()).expect("ready json");
    assert_eq!(ready["event"], "daemon.ready");
    assert_eq!(ready["payload"]["protocolVersion"], 1);
    assert!(ready["payload"]["pid"].as_u64().is_some());

    // 2. system.ping
    writeln!(stdin, r#"{{"id":1,"method":"system.ping","params":{{}}}}"#).unwrap();
    stdin.flush().unwrap();
    line.clear();
    reader.read_line(&mut line).unwrap();
    let ping: Value = serde_json::from_str(line.trim()).unwrap();
    assert_eq!(ping["id"], 1);
    assert_eq!(ping["result"]["pong"], true);

    // 3. engine.list
    writeln!(stdin, r#"{{"id":2,"method":"engine.list","params":{{}}}}"#).unwrap();
    stdin.flush().unwrap();
    line.clear();
    reader.read_line(&mut line).unwrap();
    let engines: Value = serde_json::from_str(line.trim()).unwrap();
    assert_eq!(engines["id"], 2);
    assert!(engines["result"].is_array());

    // 4. library.list
    writeln!(stdin, r#"{{"id":3,"method":"library.list","params":{{}}}}"#).unwrap();
    stdin.flush().unwrap();
    line.clear();
    reader.read_line(&mut line).unwrap();
    let lib: Value = serde_json::from_str(line.trim()).unwrap();
    assert_eq!(lib["id"], 3);
    assert!(lib["result"]["entries"].is_array());

    // 5. reader.cancel_enhance & reader.enhance_cache_stats
    writeln!(
        stdin,
        r#"{{"id":4,"method":"reader.cancel_enhance","params":{{}}}}"#
    )
    .unwrap();
    stdin.flush().unwrap();
    line.clear();
    reader.read_line(&mut line).unwrap();
    let cancel: Value = serde_json::from_str(line.trim()).unwrap();
    assert_eq!(cancel["id"], 4);
    assert_eq!(cancel["result"]["ok"], true);

    let stats = rpc_call(
        &mut stdin,
        &mut reader,
        5,
        "reader.enhance_cache_stats",
        json!({}),
    );
    assert!(stats["result"]["bytes"].is_u64());
    assert!(stats["result"]["files"].is_u64());
    assert!(stats["result"]["maxBytes"].is_u64());
    assert!(stats["result"]["maxFiles"].is_u64());

    // 6. Drop stdin -> daemon must exit cleanly within 2 seconds (zero orphans)
    drop(stdin);
    let deadline = Instant::now() + Duration::from_secs(2);
    loop {
        if let Some(status) = child.try_wait().expect("try_wait") {
            assert!(status.success(), "expected clean exit, got {status}");
            break;
        }
        assert!(
            Instant::now() < deadline,
            "purecomic-daemon did not exit after stdin EOF"
        );
        std::thread::sleep(Duration::from_millis(25));
    }
}

#[test]
fn library_collections_scan_and_external_validation() {
    let work = tempfile::tempdir().expect("work tempdir");
    let library_root = tempfile::tempdir().expect("library tempdir");
    let vol1 = library_root.path().join("Vol 1");
    let vol2 = library_root.path().join("Vol 2");
    std::fs::create_dir_all(&vol1).unwrap();
    std::fs::create_dir_all(&vol2).unwrap();
    std::fs::write(vol1.join("001.png"), TINY_PNG).unwrap();
    std::fs::write(vol2.join("001.png"), TINY_PNG).unwrap();

    let bin = env!("CARGO_BIN_EXE_purecomic-daemon");
    let mut child = Command::new(bin)
        .arg("--work-root")
        .arg(work.path())
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn purecomic-daemon");

    let mut stdin = child.stdin.take().unwrap();
    let mut reader = BufReader::new(child.stdout.take().unwrap());
    let mut ready_line = String::new();
    reader.read_line(&mut ready_line).unwrap();

    // 1. preview_scan
    let scan = rpc_call(
        &mut stdin,
        &mut reader,
        1,
        "library.preview_scan",
        json!({ "root": library_root.path() }),
    );
    let candidates = scan["result"]["candidates"].as_array().unwrap();
    assert_eq!(candidates.len(), 2);

    // 2. import_paths
    let paths: Vec<String> = candidates
        .iter()
        .map(|c| c["path"].as_str().unwrap().to_string())
        .collect();
    let imported = rpc_call(
        &mut stdin,
        &mut reader,
        2,
        "library.import_paths",
        json!({ "paths": paths }),
    );
    assert_eq!(imported["result"]["added"], 2);

    // 3. list
    let list = rpc_call(&mut stdin, &mut reader, 3, "library.list", json!({}));
    let entries = list["result"]["entries"].as_array().unwrap();
    assert_eq!(entries.len(), 2);
    let id1 = entries[0]["id"].as_str().unwrap().to_string();
    let id2 = entries[1]["id"].as_str().unwrap().to_string();
    let path1 = entries[0]["path"].as_str().unwrap().to_string();

    // 4. collection create -> rename -> move_entry -> remove_entry -> dissolve
    let col = rpc_call(
        &mut stdin,
        &mut reader,
        4,
        "library.collection.create",
        json!({ "title": "Test Series", "entryIds": [id1, id2] }),
    );
    let col_id = col["result"]["id"].as_str().unwrap().to_string();

    let renamed = rpc_call(
        &mut stdin,
        &mut reader,
        5,
        "library.collection.rename",
        json!({ "id": col_id, "title": "Renamed Series" }),
    );
    assert_eq!(renamed["result"]["ok"], true);

    let moved = rpc_call(
        &mut stdin,
        &mut reader,
        6,
        "library.collection.move_entry",
        json!({ "id": col_id, "entryId": id2, "delta": -1 }),
    );
    assert_eq!(moved["result"]["ok"], true);

    let set_cover = rpc_call(
        &mut stdin,
        &mut reader,
        11,
        "library.collection.set_cover",
        json!({ "id": col_id, "entryId": id2 }),
    );
    assert_eq!(set_cover["result"]["ok"], true);

    let set_order = rpc_call(
        &mut stdin,
        &mut reader,
        12,
        "library.collection.set_order",
        json!({ "id": col_id, "entryIds": [id1, id2] }),
    );
    assert_eq!(set_order["result"]["ok"], true);

    let listed_after_order = rpc_call(&mut stdin, &mut reader, 13, "library.list", json!({}));
    let cols = listed_after_order["result"]["collections"]
        .as_array()
        .unwrap();
    let updated_col = cols
        .iter()
        .find(|c| c["id"].as_str() == Some(col_id.as_str()))
        .unwrap();
    assert_eq!(updated_col["coverEntryId"].as_str(), Some(id2.as_str()));
    assert_eq!(updated_col["entryIds"], json!([id1, id2]));

    let removed_from_col = rpc_call(
        &mut stdin,
        &mut reader,
        7,
        "library.collection.remove_entry",
        json!({ "id": col_id, "entryId": id2 }),
    );
    assert_eq!(removed_from_col["result"]["ok"], true);

    let dissolved = rpc_call(
        &mut stdin,
        &mut reader,
        8,
        "library.collection.dissolve",
        json!({ "id": col_id }),
    );
    assert_eq!(dissolved["result"]["ok"], true);

    // 5. touch + set_meta + add_read_time + remove_entry
    let touched = rpc_call(
        &mut stdin,
        &mut reader,
        9,
        "library.touch",
        json!({ "path": path1, "page": 0 }),
    );
    assert_eq!(touched["result"]["ok"], true);

    let set_meta = rpc_call(
        &mut stdin,
        &mut reader,
        14,
        "library.set_meta",
        json!({ "id": id1, "starred": true, "tags": [" Fav ", "fav", "Action"] }),
    );
    assert_eq!(set_meta["result"]["ok"], true);

    let added_time = rpc_call(
        &mut stdin,
        &mut reader,
        15,
        "library.add_read_time",
        json!({ "path": path1, "seconds": 95 }),
    );
    assert_eq!(added_time["result"]["ok"], true);

    let listed_meta = rpc_call(&mut stdin, &mut reader, 16, "library.list", json!({}));
    let meta_entry = listed_meta["result"]["entries"]
        .as_array()
        .unwrap()
        .iter()
        .find(|e| e["id"].as_str() == Some(id1.as_str()))
        .unwrap();
    assert_eq!(meta_entry["starred"], true);
    assert_eq!(meta_entry["tags"], json!(["Fav", "Action"]));
    assert_eq!(meta_entry["readSeconds"], 95);

    let removed_entry = rpc_call(
        &mut stdin,
        &mut reader,
        10,
        "library.remove_entry",
        json!({ "id": id1 }),
    );
    assert_eq!(removed_entry["result"]["ok"], true);

    // 6. external open path validation
    let valid_ext = rpc_call(
        &mut stdin,
        &mut reader,
        11,
        "system.validate_external_open_path",
        json!({ "path": vol1 }),
    );
    assert!(valid_ext["result"]["path"].as_str().is_some());

    let invalid_ext = rpc_call(
        &mut stdin,
        &mut reader,
        12,
        "system.validate_external_open_path",
        json!({ "path": "/nonexistent/path/book.cbz" }),
    );
    assert_eq!(invalid_ext["error"]["code"], "INVALID_ARGUMENT");

    drop(stdin);
    let _ = child.wait();
}

#[test]
fn jobs_cache_and_diagnostics_rpc() {
    let work = tempfile::tempdir().expect("work tempdir");
    let bin = env!("CARGO_BIN_EXE_purecomic-daemon");
    let mut child = Command::new(bin)
        .arg("--work-root")
        .arg(work.path())
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn purecomic-daemon");

    let mut stdin = child.stdin.take().unwrap();
    let mut reader = BufReader::new(child.stdout.take().unwrap());
    let mut ready_line = String::new();
    reader.read_line(&mut ready_line).unwrap();

    let jobs = rpc_call(&mut stdin, &mut reader, 1, "job.list", json!({}));
    assert!(jobs["result"].is_array());

    let eng_status = rpc_call(&mut stdin, &mut reader, 2, "engine.status", json!({}));
    assert!(eng_status["result"]["id"].is_string());

    let gpus = rpc_call(&mut stdin, &mut reader, 3, "engine.list_gpus", json!({}));
    assert!(gpus["result"].is_array());

    let cache_ov = rpc_call(&mut stdin, &mut reader, 4, "cache.overview", json!({}));
    assert!(cache_ov["result"]["groups"].is_array());

    let cache_books = rpc_call(&mut stdin, &mut reader, 5, "cache.book_entries", json!({}));
    assert!(cache_books["result"].is_array());

    let doctor = rpc_call(&mut stdin, &mut reader, 6, "system.doctor", json!({}));
    assert!(doctor["result"]["appVersion"].is_string());
    assert!(doctor["result"]["os"].is_string());

    let exported = rpc_call(
        &mut stdin,
        &mut reader,
        7,
        "system.export_diagnostics",
        json!({}),
    );
    let zip_path = exported["result"]["zipPath"].as_str().unwrap();
    assert!(std::path::Path::new(zip_path).is_file());

    drop(stdin);
    let _ = child.wait();
}

#[test]
fn daemon_eof_drains_active_job_cleanly() {
    let work = tempfile::tempdir().expect("work tempdir");
    let src = tempfile::tempdir().expect("src tempdir");
    let out = tempfile::tempdir().expect("out tempdir");
    for i in 0..16 {
        std::fs::write(src.path().join(format!("{i:02}.png")), TINY_PNG).unwrap();
    }

    let bin = env!("CARGO_BIN_EXE_purecomic-daemon");
    let mut child = Command::new(bin)
        .arg("--work-root")
        .arg(work.path())
        .arg("--allow-mock")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn purecomic-daemon");

    let mut stdin = child.stdin.take().unwrap();
    let mut reader = BufReader::new(child.stdout.take().unwrap());
    let mut ready_line = String::new();
    reader.read_line(&mut ready_line).unwrap();

    let created = rpc_call(
        &mut stdin,
        &mut reader,
        1,
        "job.create",
        json!({
            "source": src.path(),
            "output": {
                "dir": out.path(),
                "container": "folder",
                "imageFormat": "png"
            },
            "enhance": { "scale": 2 }
        }),
    );
    let job_id = created["result"]["jobId"]
        .as_str()
        .expect("jobId string")
        .to_string();

    // Immediately close stdin while job is active; daemon must drain and exit cleanly.
    drop(stdin);
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        if let Some(status) = child.try_wait().expect("try_wait") {
            assert!(status.success(), "expected clean exit, got {status}");
            break;
        }
        assert!(
            Instant::now() < deadline,
            "purecomic-daemon did not drain active job and exit within 5s"
        );
        std::thread::sleep(Duration::from_millis(25));
    }

    let manifest_path = work.path().join("jobs").join(&job_id).join("manifest.json");
    let raw = std::fs::read_to_string(&manifest_path).expect("manifest.json must exist");
    let parsed: Value = serde_json::from_str(&raw).expect("manifest.json must be valid JSON");
    let state = parsed["state"].as_str().unwrap_or_default();
    assert!(
        state == "cancelled" || state == "completed",
        "expected terminal manifest state after EOF drain, got {state:?}"
    );
}
