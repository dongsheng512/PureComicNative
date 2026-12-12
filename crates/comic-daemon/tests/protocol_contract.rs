use comic_core::config::AppConfig;
use comic_core::Scheduler;
use comic_daemon::dispatch::{dispatch, validate_request_params, ALL_RPC_METHODS};
use comic_daemon::protocol::{ProgressPayload, RpcError, RpcEvent, RpcResponse, PROTOCOL_VERSION};
use serde::Deserialize;
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet};
use std::path::PathBuf;
use std::sync::Arc;

#[derive(Debug, Deserialize)]
struct MethodFixture {
    method: String,
    request: Value,
    response: Value,
}

#[derive(Debug, Deserialize)]
struct ErrorFixtures {
    errors: Vec<Value>,
}

#[derive(Debug, Deserialize)]
struct EventFixtures {
    ready: Value,
    progress: Value,
}

fn fixtures_dir() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("..")
        .join("..")
        .join("protocol")
        .join("fixtures")
}

fn assert_same_object_keys(actual: &Value, expected: &Value, context: &str) {
    let actual_obj = actual
        .as_object()
        .unwrap_or_else(|| panic!("{context}: actual is not an object: {actual}"));
    let expected_obj = expected
        .as_object()
        .unwrap_or_else(|| panic!("{context}: expected is not an object: {expected}"));

    let actual_keys: BTreeSet<&str> = actual_obj.keys().map(String::as_str).collect();
    let expected_keys: BTreeSet<&str> = expected_obj.keys().map(String::as_str).collect();
    assert_eq!(
        actual_keys, expected_keys,
        "{context}: object keys mismatch"
    );
}

#[test]
fn all_45_methods_have_valid_request_fixtures() {
    let dir = fixtures_dir();
    let mut fixture_methods = BTreeSet::new();
    let mut fixtures = BTreeMap::new();

    for entry in std::fs::read_dir(&dir).expect("read protocol/fixtures") {
        let path = entry.unwrap().path();
        if path.extension().and_then(|s| s.to_str()) != Some("json") {
            continue;
        }
        let stem = path.file_stem().unwrap().to_string_lossy().to_string();
        if stem.starts_with('_') {
            continue;
        }
        let raw = std::fs::read_to_string(&path).expect("read fixture");
        let parsed: MethodFixture =
            serde_json::from_str(&raw).unwrap_or_else(|e| panic!("parse {stem}: {e}"));
        assert_eq!(parsed.method, stem, "fixture filename must match method");
        assert!(
            fixture_methods.insert(parsed.method.clone()),
            "duplicate method fixture: {}",
            parsed.method
        );
        fixtures.insert(parsed.method.clone(), parsed);
    }

    let expected_methods: BTreeSet<String> =
        ALL_RPC_METHODS.iter().map(|s| (*s).to_string()).collect();
    assert_eq!(expected_methods.len(), 45);
    assert_eq!(
        fixture_methods, expected_methods,
        "fixture set must exactly match ALL_RPC_METHODS"
    );

    for (method, fixture) in &fixtures {
        validate_request_params(method, fixture.request.clone())
            .unwrap_or_else(|e| panic!("request fixture failed validation for {method}: {e:?}"));
    }
}

#[test]
fn error_and_event_fixtures_match_wire_types() {
    let dir = fixtures_dir();

    let err_raw = std::fs::read_to_string(dir.join("_error.json")).expect("read _error.json");
    let err_fixtures: ErrorFixtures = serde_json::from_str(&err_raw).expect("parse _error.json");
    assert_eq!(err_fixtures.errors.len(), 2);

    let wire_no_detail = serde_json::to_value(RpcResponse::err(1, RpcError::invalid("x"))).unwrap();
    assert_same_object_keys(&wire_no_detail, &err_fixtures.errors[0], "_error[0]");
    assert_same_object_keys(
        &wire_no_detail["error"],
        &err_fixtures.errors[0]["error"],
        "_error[0].error",
    );

    let wire_with_detail = serde_json::to_value(RpcResponse::err(
        2,
        RpcError {
            code: "IO_ERROR".to_string(),
            message: "读取失败".to_string(),
            detail: Some("permission denied".to_string()),
        },
    ))
    .unwrap();
    assert_same_object_keys(&wire_with_detail, &err_fixtures.errors[1], "_error[1]");
    assert_same_object_keys(
        &wire_with_detail["error"],
        &err_fixtures.errors[1]["error"],
        "_error[1].error",
    );

    let ev_raw = std::fs::read_to_string(dir.join("_events.json")).expect("read _events.json");
    let ev_fixtures: EventFixtures = serde_json::from_str(&ev_raw).expect("parse _events.json");

    let ready_wire = serde_json::to_value(RpcEvent {
        event: "daemon.ready".to_string(),
        payload: serde_json::json!({
            "protocolVersion": PROTOCOL_VERSION,
            "pid": 4242
        }),
    })
    .unwrap();
    assert_same_object_keys(&ready_wire, &ev_fixtures.ready, "_events.ready");
    assert_same_object_keys(
        &ready_wire["payload"],
        &ev_fixtures.ready["payload"],
        "_events.ready.payload",
    );

    let progress_wire = serde_json::to_value(RpcEvent {
        event: "job.progress".to_string(),
        payload: serde_json::to_value(ProgressPayload {
            job_id: "job-001".to_string(),
            stage: "enhance".to_string(),
            pages_done: 3,
            pages_total: 24,
            current_page: Some("003.jpg".to_string()),
            eta_sec: Some(42),
            message: Some("处理中".to_string()),
        })
        .unwrap(),
    })
    .unwrap();
    assert_same_object_keys(&progress_wire, &ev_fixtures.progress, "_events.progress");
    assert_same_object_keys(
        &progress_wire["payload"],
        &ev_fixtures.progress["payload"],
        "_events.progress.payload",
    );
}

#[tokio::test]
async fn live_dispatch_stateless_responses_match_fixture_keys() {
    let tmp = tempfile::tempdir().expect("tempdir");
    let cfg = AppConfig {
        work_root: tmp.path().to_path_buf(),
        allow_mock_fallback: true,
        ..Default::default()
    };
    cfg.ensure_dirs().expect("ensure_dirs");
    let scheduler = Arc::new(Scheduler::new(cfg).expect("scheduler"));

    let dir = fixtures_dir();
    let stateless_methods = [
        "system.ping",
        "library.list",
        "job.list",
        "job.clear_finished",
        "engine.list",
        "engine.status",
        "engine.list_gpus",
        "cache.overview",
        "cache.book_entries",
        "system.doctor",
        "reader.enhance_cache_stats",
        "reader.clear_enhance_cache",
        "reader.cancel_enhance",
        "reader.unload_models",
    ];

    for method in stateless_methods {
        let raw = std::fs::read_to_string(dir.join(format!("{method}.json"))).unwrap();
        let fixture: MethodFixture = serde_json::from_str(&raw).unwrap();
        let actual = dispatch(scheduler.clone(), method, fixture.request.clone())
            .await
            .unwrap_or_else(|e| panic!("dispatch {method} failed: {e:?}"));

        if actual.is_object() {
            let actual_obj = actual.as_object().unwrap();
            let expected_obj = fixture.response.as_object().unwrap();
            let actual_keys: BTreeSet<&str> = actual_obj.keys().map(String::as_str).collect();
            let expected_keys: BTreeSet<&str> = expected_obj.keys().map(String::as_str).collect();
            let extra: Vec<&&str> = actual_keys.difference(&expected_keys).collect();
            assert!(
                extra.is_empty(),
                "{method}: actual response has keys missing from fixture: {extra:?}"
            );
        } else if let Some(arr) = actual.as_array() {
            let expected_arr = fixture
                .response
                .as_array()
                .unwrap_or_else(|| panic!("{method}: expected array fixture"));
            if let (Some(first_actual), Some(first_expected)) = (arr.first(), expected_arr.first())
            {
                let actual_obj = first_actual.as_object().unwrap();
                let expected_obj = first_expected.as_object().unwrap();
                let actual_keys: BTreeSet<&str> = actual_obj.keys().map(String::as_str).collect();
                let expected_keys: BTreeSet<&str> =
                    expected_obj.keys().map(String::as_str).collect();
                let extra: Vec<&&str> = actual_keys.difference(&expected_keys).collect();
                assert!(
                    extra.is_empty(),
                    "{method}[0]: actual response has keys missing from fixture: {extra:?}"
                );
            }
        }
    }
}
