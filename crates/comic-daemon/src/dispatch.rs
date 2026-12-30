use crate::open_paths;
use crate::protocol::RpcError;
use comic_core::cache::{CacheGroupId, CachePartRef};
use comic_core::error::AppError;
use comic_core::job::CreateJobRequest;
use comic_core::preview::EnhanceOptionsDto;
use comic_core::Scheduler;
use serde::Deserialize;
use serde_json::{json, Value};
use std::sync::Arc;

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct AddPathParams {
    path: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct RemoveEntryParams {
    id: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct PreviewScanParams {
    root: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct ImportPathsParams {
    paths: Vec<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct TouchLibraryParams {
    path: String,
    #[serde(default)]
    page: Option<u32>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetEntryMetaParams {
    id: String,
    #[serde(default)]
    starred: Option<bool>,
    #[serde(default)]
    tags: Option<Vec<String>>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct AddReadTimeParams {
    path: String,
    seconds: u64,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CreateCollectionParams {
    title: String,
    entry_ids: Vec<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CollectionAddEntriesParams {
    id: String,
    entry_ids: Vec<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CollectionRemoveEntryParams {
    id: String,
    entry_id: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CollectionMoveEntryParams {
    id: String,
    entry_id: String,
    delta: i32,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CollectionRenameParams {
    id: String,
    title: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CollectionDissolveParams {
    id: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CollectionSetCoverParams {
    id: String,
    entry_id: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CollectionSetOrderParams {
    id: String,
    entry_ids: Vec<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct ValidateExternalOpenPathParams {
    path: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct JobIdParams {
    job_id: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct PathParams {
    path: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct EstimateDiskUsageParams {
    path: String,
    scale: u8,
    engine: Option<String>,
    image_format: Option<String>,
    output_dir: Option<String>,
    jpeg_quality: Option<u8>,
    output_max_side: Option<u32>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct PreviewPageParams {
    source: String,
    page_index: u32,
    #[serde(default)]
    options: Option<EnhanceOptionsDto>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CacheGroupParams {
    id: CacheGroupId,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CacheEntryParams {
    id: CacheGroupId,
    key: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CacheBookPartsParams {
    parts: Vec<CachePartRef>,
}

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
struct ReaderStateParams {
    job_id: Option<String>,
    source: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct PreparePagesParams {
    job_id: Option<String>,
    source: Option<String>,
    page_indexes: Vec<u32>,
    #[serde(default)]
    prefer_original: Option<bool>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct EnhancePagesParams {
    source: Option<String>,
    job_id: Option<String>,
    page_indexes: Vec<u32>,
    #[serde(default)]
    options: Option<EnhanceOptionsDto>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct LookupEnhancePagesParams {
    source: Option<String>,
    job_id: Option<String>,
    page_indexes: Vec<u32>,
    #[serde(default)]
    options: Option<EnhanceOptionsDto>,
}

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
struct PreheatParams {
    #[serde(default)]
    options: Option<EnhanceOptionsDto>,
}

fn parse_params<T: serde::de::DeserializeOwned>(params: Value) -> Result<T, RpcError> {
    let v = if params.is_null() {
        Value::Object(Default::default())
    } else {
        params
    };
    serde_json::from_value(v).map_err(|e| RpcError::invalid(format!("参数解析失败: {e}")))
}

fn to_value<T: serde::Serialize>(v: T) -> Result<Value, RpcError> {
    serde_json::to_value(v).map_err(|e| RpcError::from(AppError::from(e)))
}

pub const ALL_RPC_METHODS: &[&str] = &[
    "system.ping",
    "system.validate_external_open_path",
    "system.doctor",
    "system.export_diagnostics",
    "library.list",
    "library.add_path",
    "library.remove_entry",
    "library.preview_scan",
    "library.import_paths",
    "library.touch",
    "library.set_meta",
    "library.add_read_time",
    "library.collection.create",
    "library.collection.add_entries",
    "library.collection.remove_entry",
    "library.collection.move_entry",
    "library.collection.rename",
    "library.collection.dissolve",
    "library.collection.set_cover",
    "library.collection.set_order",
    "job.create",
    "job.retry",
    "job.probe_resume",
    "job.cancel",
    "job.get",
    "job.list",
    "job.clear_finished",
    "job.remove",
    "engine.validate_source",
    "engine.estimate_disk_usage",
    "engine.list_gpus",
    "engine.status",
    "engine.preview_page",
    "engine.list",
    "cache.overview",
    "cache.clear_group",
    "cache.group_entries",
    "cache.clear_entry",
    "cache.book_entries",
    "cache.clear_book",
    "reader.state",
    "reader.prepare_pages",
    "reader.enhance_pages",
    "reader.lookup_enhance_pages",
    "reader.enhance_cache_stats",
    "reader.clear_enhance_cache",
    "reader.cancel_enhance",
    "reader.preheat_engine",
    "reader.unload_models",
];

pub fn validate_request_params(method: &str, params: Value) -> Result<(), RpcError> {
    match method {
        "system.ping"
        | "library.list"
        | "job.list"
        | "job.clear_finished"
        | "engine.list_gpus"
        | "engine.status"
        | "cache.overview"
        | "cache.book_entries"
        | "system.doctor"
        | "system.export_diagnostics"
        | "engine.list"
        | "reader.enhance_cache_stats"
        | "reader.clear_enhance_cache"
        | "reader.cancel_enhance"
        | "reader.unload_models" => Ok(()),
        "library.add_path" => parse_params::<AddPathParams>(params).map(|_| ()),
        "library.remove_entry" => parse_params::<RemoveEntryParams>(params).map(|_| ()),
        "library.preview_scan" => parse_params::<PreviewScanParams>(params).map(|_| ()),
        "library.import_paths" => parse_params::<ImportPathsParams>(params).map(|_| ()),
        "library.touch" => parse_params::<TouchLibraryParams>(params).map(|_| ()),
        "library.set_meta" => parse_params::<SetEntryMetaParams>(params).map(|_| ()),
        "library.add_read_time" => parse_params::<AddReadTimeParams>(params).map(|_| ()),
        "library.collection.create" => parse_params::<CreateCollectionParams>(params).map(|_| ()),
        "library.collection.add_entries" => {
            parse_params::<CollectionAddEntriesParams>(params).map(|_| ())
        }
        "library.collection.remove_entry" => {
            parse_params::<CollectionRemoveEntryParams>(params).map(|_| ())
        }
        "library.collection.move_entry" => {
            parse_params::<CollectionMoveEntryParams>(params).map(|_| ())
        }
        "library.collection.rename" => parse_params::<CollectionRenameParams>(params).map(|_| ()),
        "library.collection.dissolve" => {
            parse_params::<CollectionDissolveParams>(params).map(|_| ())
        }
        "library.collection.set_cover" => {
            parse_params::<CollectionSetCoverParams>(params).map(|_| ())
        }
        "library.collection.set_order" => {
            parse_params::<CollectionSetOrderParams>(params).map(|_| ())
        }
        "system.validate_external_open_path" => {
            parse_params::<ValidateExternalOpenPathParams>(params).map(|_| ())
        }
        "job.create" => parse_params::<CreateJobRequest>(params).map(|_| ()),
        "job.retry" | "job.cancel" | "job.get" | "job.remove" => {
            parse_params::<JobIdParams>(params).map(|_| ())
        }
        "job.probe_resume" | "engine.validate_source" => {
            parse_params::<PathParams>(params).map(|_| ())
        }
        "engine.estimate_disk_usage" => parse_params::<EstimateDiskUsageParams>(params).map(|_| ()),
        "engine.preview_page" => parse_params::<PreviewPageParams>(params).map(|_| ()),
        "cache.clear_group" | "cache.group_entries" => {
            parse_params::<CacheGroupParams>(params).map(|_| ())
        }
        "cache.clear_entry" => parse_params::<CacheEntryParams>(params).map(|_| ()),
        "cache.clear_book" => parse_params::<CacheBookPartsParams>(params).map(|_| ()),
        "reader.state" => parse_params::<ReaderStateParams>(params).map(|_| ()),
        "reader.prepare_pages" => parse_params::<PreparePagesParams>(params).map(|_| ()),
        "reader.enhance_pages" => parse_params::<EnhancePagesParams>(params).map(|_| ()),
        "reader.lookup_enhance_pages" => {
            parse_params::<LookupEnhancePagesParams>(params).map(|_| ())
        }
        "reader.preheat_engine" => parse_params::<PreheatParams>(params).map(|_| ()),
        other => Err(RpcError::invalid(format!("未知方法: {other}"))),
    }
}

pub async fn dispatch(
    scheduler: Arc<Scheduler>,
    method: &str,
    params: Value,
) -> Result<Value, RpcError> {
    match method {
        "system.ping" => Ok(json!({
            "pong": true,
            "protocolVersion": crate::protocol::PROTOCOL_VERSION,
            "pid": std::process::id(),
        })),
        "library.list" => {
            let res = tokio::task::spawn_blocking(move || scheduler.list_library())
                .await
                .map_err(|e| RpcError::from(AppError::internal(e.to_string())))??;
            to_value(res)
        }
        "library.add_path" => {
            let p: AddPathParams = parse_params(params)?;
            let res = tokio::task::spawn_blocking(move || scheduler.add_library_path(&p.path))
                .await
                .map_err(|e| RpcError::from(AppError::internal(e.to_string())))??;
            to_value(res)
        }
        "library.remove_entry" => {
            let p: RemoveEntryParams = parse_params(params)?;
            tokio::task::spawn_blocking(move || scheduler.remove_library_entry(&p.id))
                .await
                .map_err(|e| RpcError::from(AppError::internal(e.to_string())))??;
            Ok(json!({ "ok": true }))
        }
        "library.preview_scan" => {
            let p: PreviewScanParams = parse_params(params)?;
            let res = tokio::task::spawn_blocking(move || scheduler.preview_library_scan(&p.root))
                .await
                .map_err(|e| RpcError::from(AppError::internal(e.to_string())))??;
            to_value(res)
        }
        "library.import_paths" => {
            let p: ImportPathsParams = parse_params(params)?;
            let res = tokio::task::spawn_blocking(move || scheduler.import_library_paths(&p.paths))
                .await
                .map_err(|e| RpcError::from(AppError::internal(e.to_string())))??;
            to_value(res)
        }
        "library.touch" => {
            let p: TouchLibraryParams = parse_params(params)?;
            tokio::task::spawn_blocking(move || scheduler.touch_library(&p.path, p.page))
                .await
                .map_err(|e| RpcError::from(AppError::internal(e.to_string())))??;
            Ok(json!({ "ok": true }))
        }
        "library.set_meta" => {
            let p: SetEntryMetaParams = parse_params(params)?;
            tokio::task::spawn_blocking(move || {
                scheduler.set_library_entry_meta(&p.id, p.starred, p.tags)
            })
            .await
            .map_err(|e| RpcError::from(AppError::internal(e.to_string())))??;
            Ok(json!({ "ok": true }))
        }
        "library.add_read_time" => {
            let p: AddReadTimeParams = parse_params(params)?;
            tokio::task::spawn_blocking(move || {
                scheduler.add_library_read_time(&p.path, p.seconds)
            })
            .await
            .map_err(|e| RpcError::from(AppError::internal(e.to_string())))??;
            Ok(json!({ "ok": true }))
        }
        "library.collection.create" => {
            let p: CreateCollectionParams = parse_params(params)?;
            let res = tokio::task::spawn_blocking(move || {
                scheduler.create_library_collection(&p.title, &p.entry_ids)
            })
            .await
            .map_err(|e| RpcError::from(AppError::internal(e.to_string())))??;
            to_value(res)
        }
        "library.collection.add_entries" => {
            let p: CollectionAddEntriesParams = parse_params(params)?;
            tokio::task::spawn_blocking(move || {
                scheduler.add_library_collection_entries(&p.id, &p.entry_ids)
            })
            .await
            .map_err(|e| RpcError::from(AppError::internal(e.to_string())))??;
            Ok(json!({ "ok": true }))
        }
        "library.collection.remove_entry" => {
            let p: CollectionRemoveEntryParams = parse_params(params)?;
            tokio::task::spawn_blocking(move || {
                scheduler.remove_library_collection_entry(&p.id, &p.entry_id)
            })
            .await
            .map_err(|e| RpcError::from(AppError::internal(e.to_string())))??;
            Ok(json!({ "ok": true }))
        }
        "library.collection.move_entry" => {
            let p: CollectionMoveEntryParams = parse_params(params)?;
            tokio::task::spawn_blocking(move || {
                scheduler.move_library_collection_entry(&p.id, &p.entry_id, p.delta)
            })
            .await
            .map_err(|e| RpcError::from(AppError::internal(e.to_string())))??;
            Ok(json!({ "ok": true }))
        }
        "library.collection.rename" => {
            let p: CollectionRenameParams = parse_params(params)?;
            tokio::task::spawn_blocking(move || {
                scheduler.rename_library_collection(&p.id, &p.title)
            })
            .await
            .map_err(|e| RpcError::from(AppError::internal(e.to_string())))??;
            Ok(json!({ "ok": true }))
        }
        "library.collection.dissolve" => {
            let p: CollectionDissolveParams = parse_params(params)?;
            tokio::task::spawn_blocking(move || scheduler.dissolve_library_collection(&p.id))
                .await
                .map_err(|e| RpcError::from(AppError::internal(e.to_string())))??;
            Ok(json!({ "ok": true }))
        }
        "library.collection.set_cover" => {
            let p: CollectionSetCoverParams = parse_params(params)?;
            tokio::task::spawn_blocking(move || {
                scheduler.set_library_collection_cover(&p.id, p.entry_id.as_deref())
            })
            .await
            .map_err(|e| RpcError::from(AppError::internal(e.to_string())))??;
            Ok(json!({ "ok": true }))
        }
        "library.collection.set_order" => {
            let p: CollectionSetOrderParams = parse_params(params)?;
            tokio::task::spawn_blocking(move || {
                scheduler.set_library_collection_order(&p.id, &p.entry_ids)
            })
            .await
            .map_err(|e| RpcError::from(AppError::internal(e.to_string())))??;
            Ok(json!({ "ok": true }))
        }
        "system.validate_external_open_path" => {
            let p: ValidateExternalOpenPathParams = parse_params(params)?;
            let normalized = open_paths::normalize_open_path(&p.path)
                .ok_or_else(|| RpcError::invalid("不支持的文件类型，或路径不存在"))?;
            Ok(json!({ "path": normalized }))
        }
        "job.create" => {
            let req: CreateJobRequest = parse_params(params)?;
            let res = scheduler.create_job(req).await?;
            to_value(res)
        }
        "job.retry" => {
            let p: JobIdParams = parse_params(params)?;
            let res = scheduler.retry_job(&p.job_id).await?;
            to_value(res)
        }
        "job.probe_resume" => {
            let p: PathParams = parse_params(params)?;
            let res = scheduler.probe_resume(&p.path).await?;
            to_value(res)
        }
        "job.cancel" => {
            let p: JobIdParams = parse_params(params)?;
            scheduler.cancel_job(&p.job_id).await?;
            Ok(json!({ "ok": true }))
        }
        "job.get" => {
            let p: JobIdParams = parse_params(params)?;
            let res = scheduler.get_job(&p.job_id).await?;
            to_value(res)
        }
        "job.list" => {
            let res = scheduler.list_jobs().await?;
            to_value(res)
        }
        "job.clear_finished" => {
            let removed = scheduler.clear_finished_jobs().await?;
            Ok(json!({ "removed": removed }))
        }
        "job.remove" => {
            let p: JobIdParams = parse_params(params)?;
            scheduler.remove_job(&p.job_id).await?;
            Ok(json!({ "ok": true }))
        }
        "engine.validate_source" => {
            let p: PathParams = parse_params(params)?;
            let res = scheduler.validate_source_path(&p.path).await?;
            to_value(res)
        }
        "engine.estimate_disk_usage" => {
            let p: EstimateDiskUsageParams = parse_params(params)?;
            let engine = match p.engine.as_deref() {
                Some(id) if !id.trim().is_empty() => comic_core::job::parse_engine_kind(id)?,
                _ => comic_engines::EngineKind::ApisrCoreMl,
            };
            let est_params = comic_core::estimate::EstimateParams {
                scale: p.scale,
                engine,
                image_format: comic_core::job::parse_image_format(
                    p.image_format.as_deref().unwrap_or("jpeg"),
                ),
                output_max_side: p.output_max_side,
                jpeg_quality: p.jpeg_quality.unwrap_or(92),
            };
            let out = p.output_dir.as_deref().map(std::path::Path::new);
            let res = scheduler.estimate(&p.path, est_params, out).await?;
            to_value(res)
        }
        "engine.list_gpus" => {
            let res = scheduler
                .engine()
                .list_gpus()
                .await
                .map_err(AppError::from)?;
            to_value(res)
        }
        "engine.status" => {
            let mut st = scheduler.engine().status();
            if !st.id.ends_with("-coreml") {
                let cfg = scheduler.config();
                let jobs = cfg.resolved_waifu2x_jobs();
                let mode = if cfg.use_directory_enhance() {
                    "目录批处理"
                } else {
                    "逐页并行"
                };
                st.detail = format!("{} · {} · 线程 -j {}", st.detail, mode, jobs);
            }
            to_value(st)
        }
        "engine.preview_page" => {
            let p: PreviewPageParams = parse_params(params)?;
            let res = scheduler
                .preview_page(&p.source, p.page_index, p.options)
                .await?;
            to_value(res)
        }
        "cache.overview" => {
            let res = scheduler.cache_overview().await?;
            to_value(res)
        }
        "cache.clear_group" => {
            let p: CacheGroupParams = parse_params(params)?;
            let res = scheduler.clear_cache_group(p.id).await?;
            to_value(res)
        }
        "cache.group_entries" => {
            let p: CacheGroupParams = parse_params(params)?;
            let res = scheduler.cache_group_entries(p.id).await?;
            to_value(res)
        }
        "cache.clear_entry" => {
            let p: CacheEntryParams = parse_params(params)?;
            let res = scheduler.clear_cache_entry(p.id, p.key).await?;
            to_value(res)
        }
        "cache.book_entries" => {
            let res = scheduler.cache_book_entries().await?;
            to_value(res)
        }
        "cache.clear_book" => {
            let p: CacheBookPartsParams = parse_params(params)?;
            let res = scheduler.clear_book_cache(p.parts).await?;
            to_value(res)
        }
        "system.doctor" => {
            let res = scheduler.doctor().await?;
            to_value(res)
        }
        "system.export_diagnostics" => {
            let path = scheduler.export_diagnostics(None).await?;
            Ok(json!({ "zipPath": path.display().to_string() }))
        }
        "engine.list" => {
            let mut list = scheduler.catalog();
            let cfg = scheduler.config();
            let jobs = cfg.resolved_waifu2x_jobs();
            let mode = if cfg.use_directory_enhance() {
                "目录批处理"
            } else {
                "逐页并行"
            };
            for e in &mut list {
                if !e.id.ends_with("-coreml") && !e.detail.contains("线程 -j") {
                    e.detail = format!("{} · {} · 线程 -j {}", e.detail, mode, jobs);
                }
            }
            to_value(list)
        }
        "reader.state" => {
            let p: ReaderStateParams = parse_params(params)?;
            let res = scheduler
                .get_reader_state(p.job_id.as_deref(), p.source.as_deref())
                .await?;
            to_value(res)
        }
        "reader.prepare_pages" => {
            let p: PreparePagesParams = parse_params(params)?;
            let res = scheduler
                .prepare_reader_pages(
                    p.job_id.as_deref(),
                    p.source.as_deref(),
                    &p.page_indexes,
                    p.prefer_original.unwrap_or(false),
                )
                .await?;
            to_value(res)
        }
        "reader.enhance_pages" => {
            let p: EnhancePagesParams = parse_params(params)?;
            let res = scheduler
                .enhance_reader_pages(
                    p.source.as_deref(),
                    p.job_id.as_deref(),
                    &p.page_indexes,
                    p.options,
                )
                .await?;
            to_value(res)
        }
        "reader.lookup_enhance_pages" => {
            let p: LookupEnhancePagesParams = parse_params(params)?;
            let src = p.source.filter(|s| !s.is_empty());
            if src.is_none() && p.job_id.as_ref().is_some_and(|s| !s.is_empty()) {
                return Err(RpcError::from(AppError::invalid("lookup 需要 source 路径")));
            }
            let sched = scheduler.clone();
            let res = tokio::task::spawn_blocking(move || {
                sched.lookup_reader_enhance_pages(
                    src.as_deref(),
                    p.job_id.as_deref(),
                    &p.page_indexes,
                    p.options,
                )
            })
            .await
            .map_err(|e| RpcError::from(AppError::internal(e.to_string())))??;
            to_value(res)
        }
        "reader.enhance_cache_stats" => {
            let sched = scheduler.clone();
            let stats = tokio::task::spawn_blocking(move || sched.reader_enhance_cache_stats())
                .await
                .map_err(|e| RpcError::from(AppError::internal(e.to_string())))?;
            to_value(stats)
        }
        "reader.clear_enhance_cache" => {
            let res = scheduler.clear_reader_enhance_cache().await?;
            to_value(res)
        }
        "reader.cancel_enhance" => {
            scheduler.cancel_reader_enhance();
            Ok(json!({ "ok": true }))
        }
        "reader.preheat_engine" => {
            let p: PreheatParams = parse_params(params)?;
            scheduler.preheat_reader_engine(p.options).await?;
            Ok(json!({ "ok": true }))
        }
        "reader.unload_models" => {
            scheduler.unload_reader_models().await;
            Ok(json!({ "ok": true }))
        }
        other => Err(RpcError::invalid(format!("未知方法: {other}"))),
    }
}
