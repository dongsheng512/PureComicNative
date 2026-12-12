use super::*;
use crate::job::{EnhanceDto, OutputOptionsDto};
use comic_engines::Waifu2xEngine;
use image::{ImageBuffer, Rgb};
use std::time::Duration;

#[test]
fn job_id_rejects_traversal_and_non_uuid() {
    assert!(validate_job_id("0e0d1a97-6c3b-4f60-9f0e-2f15372f5aa1").is_ok());
    for bad in ["../..", "/tmp/x", "a/b", "", "not-a-uuid", "..", "."] {
        let err = validate_job_id(bad).unwrap_err();
        assert_eq!(
            err.code,
            crate::error::ErrorCode::PathTraversal,
            "case {bad:?}"
        );
    }
}

#[tokio::test]
async fn cancel_job_rejects_traversal_id() {
    let tmp = tempfile::tempdir().unwrap();
    let cfg = AppConfig {
        work_root: tmp.path().join("work"),
        use_mock_engine: true,
        ..Default::default()
    };
    cfg.ensure_dirs().unwrap();
    let sched = Scheduler::new(cfg).unwrap();
    let err = sched.cancel_job("../../../../Users").await.unwrap_err();
    assert_eq!(err.code, crate::error::ErrorCode::PathTraversal);
    // 穿越目标目录必须原样存在（未被触碰）
    assert!(tmp.path().exists());
}

#[tokio::test]
async fn preheat_reader_engine_skips_when_gpu_busy() {
    let tmp = tempfile::tempdir().unwrap();
    let cfg = AppConfig {
        work_root: tmp.path().join("work"),
        use_mock_engine: true,
        ..Default::default()
    };
    cfg.ensure_dirs().unwrap();
    let sched = Scheduler::new(cfg).unwrap();
    let gpu = sched.gpu.clone();
    let _hold = gpu.lock().await;
    let started = std::time::Instant::now();
    sched.preheat_reader_engine(None).await.unwrap();
    assert!(started.elapsed() < Duration::from_secs(1));
}

#[tokio::test]
async fn end_to_end_folder_mock() {
    let tmp = tempfile::tempdir().unwrap();
    let src = tmp.path().join("pages");
    std::fs::create_dir_all(&src).unwrap();
    for i in 0..3 {
        let img: ImageBuffer<Rgb<u8>, Vec<u8>> =
            ImageBuffer::from_pixel(16, 16, Rgb([i as u8 * 40, 10, 20]));
        image::DynamicImage::ImageRgb8(img)
            .save(src.join(format!("{i}.png")))
            .unwrap();
    }
    let out = tmp.path().join("out");
    std::fs::create_dir_all(&out).unwrap();

    let cfg = AppConfig {
        work_root: tmp.path().join("work"),
        use_mock_engine: true,
        ..Default::default()
    };
    cfg.ensure_dirs().unwrap();

    let sched = Scheduler::new(cfg).unwrap();
    let created = sched
        .create_job(CreateJobRequest {
            source: src.display().to_string(),
            engine: Some("waifu2x".into()),
            preset: "fast".into(),
            output: OutputOptionsDto {
                dir: out.display().to_string(),
                container: "cbz".into(),
                image_format: "jpeg".into(),
                jpeg_quality: Some(90),
                webp_quality: None,
                naming: Some("{stem}_x{scale}".into()),
                output_max_side: None,
            },
            enhance: EnhanceDto {
                scale: Some(2),
                ..Default::default()
            },
        })
        .await
        .unwrap();
    let id = created.job_id;

    // wait for completion
    let mut status = None;
    for _ in 0..100 {
        tokio::time::sleep(Duration::from_millis(50)).await;
        let s = sched.get_job(&id).await.unwrap();
        if matches!(
            s.state,
            JobState::Completed | JobState::Failed | JobState::Cancelled
        ) {
            status = Some(s);
            break;
        }
    }
    let s = status.expect("job should finish");
    assert_eq!(s.state, JobState::Completed, "err={:?}", s.error);
    assert_eq!(s.pages_done, 3);
    assert!(s.output_path.is_some());
}

#[tokio::test]
async fn cancel_orphan_disk_job() {
    let tmp = tempfile::tempdir().unwrap();
    let cfg = AppConfig {
        work_root: tmp.path().join("work"),
        use_mock_engine: true,
        ..Default::default()
    };
    cfg.ensure_dirs().unwrap();

    let job_id = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee";
    let workdir = cfg.jobs_dir().join(job_id);
    let mut m = JobManifest::new(
        tmp.path().join("x.cbz"),
        crate::job::EnhanceOptions::default(),
        crate::job::OutputOptions {
            dir: tmp.path().join("out"),
            ..Default::default()
        },
        workdir,
    );
    m.job_id = job_id.into();
    m.state = JobState::Running;
    m.save().unwrap();

    let sched = Scheduler::new(cfg).unwrap();
    // not in memory map — should still succeed
    sched.cancel_job(job_id).await.unwrap();
    let s = sched.get_job(job_id).await.unwrap();
    assert_eq!(s.state, JobState::Cancelled);
}

fn tiny_png(dir: &std::path::Path, name: &str) {
    let img: ImageBuffer<Rgb<u8>, Vec<u8>> = ImageBuffer::from_pixel(8, 8, Rgb([3, 4, 5]));
    image::DynamicImage::ImageRgb8(img)
        .save(dir.join(name))
        .unwrap();
}

fn sample_req(src: &std::path::Path, out: &std::path::Path) -> CreateJobRequest {
    CreateJobRequest {
        source: src.display().to_string(),
        engine: Some("waifu2x".into()),
        preset: "fast".into(),
        output: OutputOptionsDto {
            dir: out.display().to_string(),
            container: "folder".into(),
            image_format: "png".into(),
            jpeg_quality: Some(90),
            webp_quality: None,
            naming: Some("{stem}_x{scale}".into()),
            output_max_side: None,
        },
        enhance: EnhanceDto {
            scale: Some(1),
            ..Default::default()
        },
    }
}

#[tokio::test]
async fn probe_resume_announces_next_page() {
    let tmp = tempfile::tempdir().unwrap();
    let src = tmp.path().join("book");
    std::fs::create_dir_all(&src).unwrap();
    for i in 0..5 {
        tiny_png(&src, &format!("{i}.png"));
    }
    let cfg = AppConfig {
        work_root: tmp.path().join("work"),
        use_mock_engine: true,
        ..Default::default()
    };
    cfg.ensure_dirs().unwrap();

    let job_id = "resume-job-1";
    let workdir = cfg.jobs_dir().join(job_id);
    let mut m = JobManifest::new(
        src.clone(),
        crate::job::EnhanceOptions::default(),
        crate::job::OutputOptions {
            dir: tmp.path().join("out"),
            container: crate::job::OutputContainer::Folder,
            image_format: crate::job::ImageFormat::Png,
            ..Default::default()
        },
        workdir.clone(),
    );
    m.job_id = job_id.into();
    m.state = JobState::Cancelled;
    std::fs::create_dir_all(m.in_dir()).unwrap();
    std::fs::create_dir_all(m.out_dir()).unwrap();
    for i in 0..5 {
        tiny_png(&m.in_dir(), &format!("{i:05}.png"));
    }
    tiny_png(&m.out_dir(), "00000.png");
    tiny_png(&m.out_dir(), "00001.png");
    m.save().unwrap();

    let sched = Scheduler::new(cfg).unwrap();
    let hint = sched
        .probe_resume(&src.display().to_string())
        .await
        .unwrap()
        .expect("should find resume");
    assert_eq!(hint.pages_done, 2);
    assert_eq!(hint.pages_total, 5);
    assert_eq!(hint.next_page, 3);
    assert!(hint.message.contains("第 3 页"), "{}", hint.message);
}

#[tokio::test]
async fn create_job_rejects_damaged_engine() {
    let tmp = tempfile::tempdir().unwrap();
    let src = tmp.path().join("book");
    std::fs::create_dir_all(&src).unwrap();
    tiny_png(&src, "0.png");
    let out = tmp.path().join("out");
    std::fs::create_dir_all(&out).unwrap();

    let cfg = AppConfig {
        work_root: tmp.path().join("work"),
        use_mock_engine: false,
        allow_mock_fallback: false,
        ..Default::default()
    };
    cfg.ensure_dirs().unwrap();
    let models = tmp.path().join("models");
    std::fs::create_dir_all(&models).unwrap();
    let engine = Arc::new(Waifu2xEngine::new(
        tmp.path().join("missing-waifu2x"),
        models,
    ));
    let sched = Scheduler::with_engine(cfg, engine).unwrap();
    let err = sched.create_job(sample_req(&src, &out)).await.unwrap_err();
    assert_eq!(err.code, crate::error::ErrorCode::BinaryIntegrity);
    assert!(
        err.message.contains("引擎") || err.message.contains("Waifu2x"),
        "{}",
        err.message
    );
}

#[tokio::test]
async fn cancel_large_mock_book_stops() {
    let tmp = tempfile::tempdir().unwrap();
    let src = tmp.path().join("book");
    std::fs::create_dir_all(&src).unwrap();
    for i in 0..120 {
        tiny_png(&src, &format!("{i:03}.png"));
    }
    let out = tmp.path().join("out");
    std::fs::create_dir_all(&out).unwrap();

    let cfg = AppConfig {
        work_root: tmp.path().join("work"),
        use_mock_engine: true,
        ..Default::default()
    };
    cfg.ensure_dirs().unwrap();

    let engine = Arc::new(MockEngine { delay_ms: 30 });
    let sched = Scheduler::with_engine(cfg, engine).unwrap();
    let created = sched.create_job(sample_req(&src, &out)).await.unwrap();
    tokio::time::sleep(Duration::from_millis(120)).await;
    sched.cancel_job(&created.job_id).await.unwrap();

    let mut last = None;
    for _ in 0..80 {
        tokio::time::sleep(Duration::from_millis(50)).await;
        let s = sched.get_job(&created.job_id).await.unwrap();
        if matches!(
            s.state,
            JobState::Cancelled | JobState::Failed | JobState::Completed
        ) {
            last = Some(s);
            break;
        }
    }
    let s = last.expect("large job should stop after cancel");
    assert_ne!(s.state, JobState::Running);
    assert!(
        matches!(s.state, JobState::Cancelled | JobState::Completed),
        "state={:?} err={:?}",
        s.state,
        s.error
    );
}

/// C11 回归：并发 create_job 同源时，写锁内「检查+插入」保证只有一个通过去重
#[tokio::test]
async fn concurrent_create_job_same_source_deduped() {
    let tmp = tempfile::tempdir().unwrap();
    let src = tmp.path().join("book");
    std::fs::create_dir_all(&src).unwrap();
    for i in 0..8 {
        tiny_png(&src, &format!("{i}.png"));
    }
    let out = tmp.path().join("out");
    std::fs::create_dir_all(&out).unwrap();

    let cfg = AppConfig {
        work_root: tmp.path().join("work"),
        use_mock_engine: true,
        ..Default::default()
    };
    cfg.ensure_dirs().unwrap();

    // 足够的每页延迟，保证两个请求都落在任务进行中的窗口内
    let sched =
        Arc::new(Scheduler::with_engine(cfg, Arc::new(MockEngine { delay_ms: 50 })).unwrap());
    let a = sched.clone();
    let b = sched.clone();
    let src2 = src.clone();
    let out2 = out.clone();
    let (ra, rb) = tokio::join!(
        async move { a.create_job(sample_req(&src, &out)).await },
        async move { b.create_job(sample_req(&src2, &out2)).await },
    );
    let ok_count = [&ra, &rb].iter().filter(|r| r.is_ok()).count();
    let dup_count = [&ra, &rb]
        .iter()
        .filter(|r| {
            r.as_ref()
                .err()
                .is_some_and(|e| e.message.contains("已在队列中"))
        })
        .count();
    assert_eq!(ok_count, 1, "只有一个请求应成功: {ra:?} {rb:?}");
    assert_eq!(dup_count, 1, "另一个应报已在队列中: {ra:?} {rb:?}");
    // 清理：取消残留任务，等待 worker 退出。
    // 竞态里谁先注册并不固定，成功方可能是任意一个 future——
    // 早先这里写死 ra.unwrap()，b 先赢时会 panic（去重本身是对的）。
    let id = ra.or(rb).unwrap().job_id;
    let _ = sched.cancel_job(&id).await;
    for _ in 0..100 {
        tokio::time::sleep(Duration::from_millis(50)).await;
        if matches!(
            sched.get_job(&id).await.unwrap().state,
            JobState::Cancelled | JobState::Completed | JobState::Failed
        ) {
            break;
        }
    }
}

async fn insert_live(
    sched: &Scheduler,
    job_id: String,
    source: PathBuf,
    manifest: JobManifest,
    running: bool,
) {
    let mut map = sched.jobs.write().await;
    map.insert(
        job_id,
        LiveJob {
            manifest: Arc::new(RwLock::new(manifest)),
            cancel: CancellationToken::new(),
            source,
            active: Arc::new(AtomicBool::new(running)),
            abandoned: Arc::new(AtomicBool::new(false)),
            handle: Arc::new(StdMutex::new(WorkerSlot::Pending)),
            handle_ready: Arc::new(tokio::sync::Notify::new()),
        },
    );
}

#[tokio::test]
async fn clear_finished_jobs_keeps_running_live_job() {
    let tmp = tempfile::tempdir().unwrap();
    let cfg = AppConfig {
        work_root: tmp.path().join("work"),
        use_mock_engine: true,
        ..Default::default()
    };
    cfg.ensure_dirs().unwrap();
    let job_id = "0e0d1a97-6c3b-4f60-9f0e-2f15372f5aa1".to_string();
    let workdir = cfg.jobs_dir().join(&job_id);
    std::fs::create_dir_all(&workdir).unwrap();
    let mut m = JobManifest::new(
        tmp.path().join("book"),
        crate::job::EnhanceOptions::default(),
        crate::job::OutputOptions {
            dir: tmp.path().join("out"),
            ..Default::default()
        },
        workdir,
    );
    m.job_id = job_id.clone();
    m.state = JobState::Running;
    m.save().unwrap();
    let sched = Scheduler::new(cfg).unwrap();
    insert_live(&sched, job_id.clone(), tmp.path().join("book"), m, true).await;
    let _ = sched.clear_finished_jobs().await.unwrap();
    assert!(
        sched.jobs.read().await.contains_key(&job_id),
        "running live job must survive clear_finished_jobs"
    );
    assert!(sched.config().jobs_dir().join(&job_id).is_dir());
}

#[tokio::test]
async fn finished_job_dropped_from_memory_still_listed() {
    let tmp = tempfile::tempdir().unwrap();
    let src = tmp.path().join("pages");
    std::fs::create_dir_all(&src).unwrap();
    for i in 0..2 {
        tiny_png(&src, &format!("{i}.png"));
    }
    let out = tmp.path().join("out");
    std::fs::create_dir_all(&out).unwrap();
    let cfg = AppConfig {
        work_root: tmp.path().join("work"),
        use_mock_engine: true,
        ..Default::default()
    };
    cfg.ensure_dirs().unwrap();
    let sched = Scheduler::new(cfg).unwrap();
    let created = sched.create_job(sample_req(&src, &out)).await.unwrap();
    let id = created.job_id;
    let mut done = None;
    for _ in 0..100 {
        tokio::time::sleep(Duration::from_millis(50)).await;
        let s = sched.get_job(&id).await.unwrap();
        if matches!(s.state, JobState::Completed | JobState::Failed) {
            done = Some(s);
            break;
        }
    }
    let s = done.expect("job should finish");
    assert_eq!(s.state, JobState::Completed);
    for _ in 0..40 {
        if !sched.jobs.read().await.contains_key(&id) {
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert!(
        !sched.jobs.read().await.contains_key(&id),
        "terminal job should leave the in-memory map"
    );
    let listed = sched.list_jobs().await.unwrap();
    assert!(
        listed
            .iter()
            .any(|j| j.job_id == id && j.state == JobState::Completed),
        "list_jobs should still load the finished job from disk"
    );
}

#[tokio::test]
async fn reader_enhance_unregisters_cancel_slot() {
    let tmp = tempfile::tempdir().unwrap();
    let src = tmp.path().join("book");
    std::fs::create_dir_all(&src).unwrap();
    tiny_png(&src, "0.png");
    let cfg = AppConfig {
        work_root: tmp.path().join("work"),
        use_mock_engine: true,
        ..Default::default()
    };
    cfg.ensure_dirs().unwrap();
    let sched =
        Scheduler::with_engine(cfg, Arc::new(comic_engines::MockEngine::default())).unwrap();
    let path = src.display().to_string();
    for _ in 0..8 {
        let _ = sched
            .enhance_reader_pages(Some(&path), None, &[0], None)
            .await;
    }
    let n = sched
        .reader_enhance_cancels
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .len();
    assert_eq!(n, 0, "cancel slots must unregister after each batch");
}

#[tokio::test]
async fn retry_job_requeues_failed_manifest_and_completes() {
    let tmp = tempfile::tempdir().unwrap();
    let src = tmp.path().join("pages");
    std::fs::create_dir_all(&src).unwrap();
    for i in 0..2 {
        tiny_png(&src, &format!("{i}.png"));
    }
    let out = tmp.path().join("out");
    std::fs::create_dir_all(&out).unwrap();
    let cfg = AppConfig {
        work_root: tmp.path().join("work"),
        use_mock_engine: true,
        ..Default::default()
    };
    cfg.ensure_dirs().unwrap();
    let job_id = "11111111-2222-3333-4444-555555555555".to_string();
    let workdir = cfg.jobs_dir().join(&job_id);
    std::fs::create_dir_all(&workdir).unwrap();
    let mut m = JobManifest::new(
        src.clone(),
        crate::job::EnhanceOptions::default(),
        crate::job::OutputOptions {
            dir: out.clone(),
            ..Default::default()
        },
        workdir,
    );
    m.job_id = job_id.clone();
    m.state = JobState::Failed;
    m.error = Some(AppError::internal("transient error"));
    m.save().unwrap();

    let sched = Scheduler::new(cfg).unwrap();
    let retried = sched.retry_job(&job_id).await.unwrap();
    assert_eq!(retried.job_id, job_id);
    assert!(retried.resumed);

    let mut done = None;
    for _ in 0..100 {
        tokio::time::sleep(Duration::from_millis(50)).await;
        let s = sched.get_job(&job_id).await.unwrap();
        if matches!(s.state, JobState::Completed | JobState::Failed) {
            done = Some(s);
            break;
        }
    }
    let s = done.expect("retried job should finish");
    assert_eq!(s.state, JobState::Completed);
}

#[tokio::test]
async fn shutdown_drains_active_job_and_persists_cancelled_manifest() {
    let tmp = tempfile::tempdir().unwrap();
    let src = tmp.path().join("book");
    let out = tmp.path().join("out");
    std::fs::create_dir_all(&src).unwrap();
    std::fs::create_dir_all(&out).unwrap();
    let img: ImageBuffer<Rgb<u8>, Vec<u8>> = ImageBuffer::from_pixel(8, 8, Rgb([5, 6, 7]));
    for i in 0..8 {
        image::DynamicImage::ImageRgb8(img.clone())
            .save(src.join(format!("{i:02}.png")))
            .unwrap();
    }

    let cfg = AppConfig {
        work_root: tmp.path().join("work"),
        use_mock_engine: true,
        ..Default::default()
    };
    cfg.ensure_dirs().unwrap();
    let sched = Scheduler::with_engine(cfg.clone(), Arc::new(MockEngine { delay_ms: 80 })).unwrap();
    let created = sched
        .create_job(CreateJobRequest {
            source: src.display().to_string(),
            engine: Some("waifu2x".into()),
            preset: "balanced".into(),
            output: OutputOptionsDto {
                dir: out.display().to_string(),
                container: "folder".into(),
                image_format: "png".into(),
                jpeg_quality: None,
                webp_quality: None,
                naming: None,
                output_max_side: None,
            },
            enhance: EnhanceDto {
                scale: Some(2),
                ..Default::default()
            },
        })
        .await
        .unwrap();

    tokio::time::sleep(Duration::from_millis(60)).await;
    let started = std::time::Instant::now();
    sched.shutdown(Duration::from_secs(5)).await;
    assert!(started.elapsed() < Duration::from_secs(5));

    let manifest = JobManifest::load(&cfg.jobs_dir().join(&created.job_id)).unwrap();
    assert_eq!(manifest.state, JobState::Cancelled);
}

#[tokio::test]
async fn clear_finished_jobs_skips_unowned_or_non_uuid_dirs() {
    let tmp = tempfile::tempdir().unwrap();
    let cfg = AppConfig {
        work_root: tmp.path().join("work"),
        use_mock_engine: true,
        ..Default::default()
    };
    cfg.ensure_dirs().unwrap();
    let jobs_dir = cfg.jobs_dir();

    // 1) 非 UUID 目录
    let non_uuid_dir = jobs_dir.join("user_notes");
    std::fs::create_dir_all(&non_uuid_dir).unwrap();
    std::fs::write(non_uuid_dir.join("important.txt"), b"keep").unwrap();

    // 2) UUID 格式但没有 manifest.json 的目录
    let uuid_no_manifest = jobs_dir.join("22222222-3333-4444-5555-666666666666");
    std::fs::create_dir_all(&uuid_no_manifest).unwrap();
    std::fs::write(uuid_no_manifest.join("keep.txt"), b"keep").unwrap();

    // 3) 伪 `{}` manifest.json（核验报告 4.2 复现场景，必须保留）
    let fake_empty_manifest_dir = jobs_dir.join("aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee");
    std::fs::create_dir_all(&fake_empty_manifest_dir).unwrap();
    std::fs::write(fake_empty_manifest_dir.join("manifest.json"), b"{}").unwrap();
    std::fs::write(
        fake_empty_manifest_dir.join("user-data.txt"),
        b"must-survive",
    )
    .unwrap();

    // 4) job_id 与目录名不匹配的合法 manifest
    let mismatch_dir = jobs_dir.join("44444444-5555-6666-7777-888888888888");
    std::fs::create_dir_all(&mismatch_dir).unwrap();
    let mut m_mismatch = JobManifest::new(
        tmp.path().join("book.cbz"),
        crate::job::EnhanceOptions::default(),
        crate::job::OutputOptions::default(),
        mismatch_dir.clone(),
    );
    m_mismatch.job_id = "99999999-5555-6666-7777-888888888888".into();
    m_mismatch.state = JobState::Completed;
    std::fs::write(
        mismatch_dir.join("manifest.json"),
        serde_json::to_vec_pretty(&m_mismatch).unwrap(),
    )
    .unwrap();
    std::fs::write(mismatch_dir.join("user-data.txt"), b"must-survive").unwrap();

    // 5) 非终态（Running）的合法 manifest
    let active_disk_id = "55555555-6666-7777-8888-999999999999";
    let active_disk_dir = jobs_dir.join(active_disk_id);
    std::fs::create_dir_all(&active_disk_dir).unwrap();
    let mut m_active = JobManifest::new(
        tmp.path().join("book.cbz"),
        crate::job::EnhanceOptions::default(),
        crate::job::OutputOptions::default(),
        active_disk_dir.clone(),
    );
    m_active.job_id = active_disk_id.into();
    m_active.state = JobState::Running;
    m_active.save().unwrap();

    // 6) workdir 指向外部目录的 manifest
    let escaped_id = "66666666-7777-8888-9999-000000000000";
    let escaped_dir = jobs_dir.join(escaped_id);
    let outside_dir = tmp.path().join("outside");
    std::fs::create_dir_all(&escaped_dir).unwrap();
    std::fs::create_dir_all(&outside_dir).unwrap();
    let mut m_escaped = JobManifest::new(
        tmp.path().join("book.cbz"),
        crate::job::EnhanceOptions::default(),
        crate::job::OutputOptions::default(),
        outside_dir,
    );
    m_escaped.job_id = escaped_id.into();
    m_escaped.state = JobState::Completed;
    std::fs::write(
        escaped_dir.join("manifest.json"),
        serde_json::to_vec_pretty(&m_escaped).unwrap(),
    )
    .unwrap();

    // 7) 合法已完成任务目录（应被清理）
    let owned_id = "33333333-4444-5555-6666-777777777777";
    let owned_dir = jobs_dir.join(owned_id);
    std::fs::create_dir_all(&owned_dir).unwrap();
    let mut m = JobManifest::new(
        tmp.path().join("book.cbz"),
        crate::job::EnhanceOptions::default(),
        crate::job::OutputOptions::default(),
        owned_dir.clone(),
    );
    m.job_id = owned_id.into();
    m.state = JobState::Completed;
    m.save().unwrap();

    let sched = Scheduler::new(cfg).unwrap();
    let removed = sched.clear_finished_jobs().await.unwrap();
    assert_eq!(removed, 1);
    assert!(!owned_dir.exists());
    assert!(non_uuid_dir.join("important.txt").is_file());
    assert!(uuid_no_manifest.join("keep.txt").is_file());
    assert!(fake_empty_manifest_dir.join("user-data.txt").is_file());
    assert!(mismatch_dir.join("user-data.txt").is_file());
    assert!(active_disk_dir.join("manifest.json").is_file());
    assert!(escaped_dir.join("manifest.json").is_file());
}

#[tokio::test]
async fn shutdown_timeout_flushes_cancelled_terminal_state() {
    let tmp = tempfile::tempdir().unwrap();
    let src = tmp.path().join("book");
    let out = tmp.path().join("out");
    std::fs::create_dir_all(&src).unwrap();
    std::fs::create_dir_all(&out).unwrap();
    let img: ImageBuffer<Rgb<u8>, Vec<u8>> = ImageBuffer::from_pixel(8, 8, Rgb([5, 6, 7]));
    for i in 0..8 {
        image::DynamicImage::ImageRgb8(img.clone())
            .save(src.join(format!("{i:02}.png")))
            .unwrap();
    }

    let cfg = AppConfig {
        work_root: tmp.path().join("work"),
        use_mock_engine: true,
        ..Default::default()
    };
    cfg.ensure_dirs().unwrap();
    let sched =
        Scheduler::with_engine(cfg.clone(), Arc::new(MockEngine { delay_ms: 150 })).unwrap();
    let created = sched
        .create_job(CreateJobRequest {
            source: src.display().to_string(),
            engine: Some("waifu2x".into()),
            preset: "balanced".into(),
            output: OutputOptionsDto {
                dir: out.display().to_string(),
                container: "folder".into(),
                image_format: "png".into(),
                jpeg_quality: None,
                webp_quality: None,
                naming: None,
                output_max_side: None,
            },
            enhance: EnhanceDto {
                scale: Some(2),
                ..Default::default()
            },
        })
        .await
        .unwrap();

    tokio::time::sleep(Duration::from_millis(40)).await;
    sched.shutdown(Duration::from_millis(10)).await;

    let manifest = JobManifest::load(&cfg.jobs_dir().join(&created.job_id)).unwrap();
    assert_eq!(manifest.state, JobState::Cancelled);
}
