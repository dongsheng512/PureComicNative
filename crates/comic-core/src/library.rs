//! Local library index: records only, files stay on the original path.

use crate::archive;
use crate::config::AppConfig;
use crate::cover;
use crate::error::{AppError, AppResult};
use crate::image_io::{self, is_image_path};
use crate::job::SourceKind;
use crate::reader::{source_cache_key, title_from_source};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::fs::File;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::{LazyLock, Mutex};
use std::time::{Duration, Instant, SystemTime};

type CoverFailBackoffMap = HashMap<String, (Option<SystemTime>, Instant)>;

const COVER_FAIL_BACKOFF_DURATION: Duration = Duration::from_secs(300);
static COVER_FAIL_BACKOFF: LazyLock<Mutex<CoverFailBackoffMap>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

fn source_mtime(path: &str) -> Option<SystemTime> {
    std::fs::metadata(path).ok().and_then(|m| m.modified().ok())
}

fn should_skip_cover_retry(path: &str) -> bool {
    let cur_mtime = source_mtime(path);
    let Ok(mut map) = COVER_FAIL_BACKOFF.lock() else {
        return false;
    };
    let Some(&(recorded_mtime, failed_at)) = map.get(path) else {
        return false;
    };
    if recorded_mtime != cur_mtime || failed_at.elapsed() >= COVER_FAIL_BACKOFF_DURATION {
        map.remove(path);
        return false;
    }
    true
}

fn record_cover_failure(path: &str) {
    let cur_mtime = source_mtime(path);
    if let Ok(mut map) = COVER_FAIL_BACKOFF.lock() {
        map.insert(path.to_string(), (cur_mtime, Instant::now()));
    }
}

fn clear_cover_failure(path: &str) {
    if let Ok(mut map) = COVER_FAIL_BACKOFF.lock() {
        map.remove(path);
    }
}

const LIBRARY_VERSION: u32 = 1;
/// Longest side of cached cover JPEG. Sized for retina grids (~2× display width).
const COVER_MAX_SIDE: u32 = 720;
const COVER_JPEG_QUALITY: u8 = 90;
/// Bump when cover encode params change so old blurry thumbs regenerate.
const COVER_CACHE_TAG: &str = "v7";

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LibraryEntry {
    pub id: String,
    pub path: String,
    pub kind: String,
    pub title: String,
    pub page_count: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cover_path: Option<String>,
    /// Cached cover file length; `refresh_covers` compares this instead of decoding.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cover_len: Option<u64>,
    /// Cached cover mtime (unix seconds).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cover_mtime: Option<u64>,
    #[serde(default)]
    pub last_read_page: u32,
    pub added_at: DateTime<Utc>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_opened_at: Option<DateTime<Utc>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub job_id: Option<String>,
    #[serde(default)]
    pub enhance_state: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub output_path: Option<String>,
    #[serde(default)]
    pub missing: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub offline_reason: Option<String>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub starred: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub tags: Vec<String>,
    #[serde(default, skip_serializing_if = "is_zero_u64")]
    pub read_seconds: u64,
}

fn is_zero_u64(v: &u64) -> bool {
    *v == 0
}

pub fn detect_offline_reason(path: &Path) -> Option<String> {
    if path.exists() {
        return None;
    }
    let rel = path.strip_prefix("/Volumes").ok()?;
    let mut components = rel.components();
    let vol = match components.next()? {
        std::path::Component::Normal(name) => name,
        _ => return None,
    };
    // Require at least one component under `/Volumes/<VolName>/`.
    components.next()?;
    let mount_point = Path::new("/Volumes").join(vol);
    if !mount_point.exists() {
        Some("volume_unmounted".to_string())
    } else {
        None
    }
}

fn missing_and_offline_reason(path: &Path) -> (bool, Option<String>) {
    let missing = !path.exists();
    let offline_reason = if missing {
        detect_offline_reason(path)
    } else {
        None
    };
    (missing, offline_reason)
}

fn normalize_tags(raw_tags: Vec<String>) -> Vec<String> {
    let mut seen = std::collections::HashSet::new();
    let mut out = Vec::new();
    for tag in raw_tags {
        let trimmed = tag.trim();
        if trimmed.is_empty() {
            continue;
        }
        let capped: String = trimmed.chars().take(32).collect();
        let capped = capped.trim();
        if capped.is_empty() {
            continue;
        }
        let key = capped.to_lowercase();
        if seen.insert(key) {
            out.push(capped.to_string());
            if out.len() >= 20 {
                break;
            }
        }
    }
    out
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LibraryScanCandidate {
    pub path: String,
    pub title: String,
    pub kind: String,
    pub already_in_library: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LibraryScanPreview {
    pub root: String,
    /// true = 命中访问/候选上限被截断，结果可能不完整
    pub truncated: bool,
    pub candidates: Vec<LibraryScanCandidate>,
}

/// 扫描访问条目上限：宽扇出目录（如 /usr/share）不应拖垮 blocking 线程
const SCAN_MAX_VISITS: usize = 5000;
/// 候选上限
const SCAN_MAX_CANDIDATES: usize = 2000;
/// 单批导入上限
const IMPORT_MAX_BATCH: usize = 500;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LibraryScanResult {
    pub added: u32,
    #[serde(default)]
    pub updated: u32,
    pub existed: u32,
    pub skipped: u32,
    pub failed: u32,
    pub titles: Vec<String>,
    pub message: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LibraryCollection {
    pub id: String,
    pub title: String,
    pub entry_ids: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cover_entry_id: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LibraryIndex {
    pub entries: Vec<LibraryEntry>,
    #[serde(default)]
    pub collections: Vec<LibraryCollection>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct LibraryFile {
    version: u32,
    entries: Vec<LibraryEntry>,
    #[serde(default)]
    collections: Vec<LibraryCollection>,
}

#[derive(Debug, Clone)]
pub struct LibraryRefreshPatch {
    pub id: String,
    pub expected_path: String,
    pub missing: bool,
    pub offline_reason: Option<String>,
    pub job_id: Option<String>,
    pub enhance_state: String,
    pub output_path: Option<String>,
    pub cover_path: Option<String>,
    pub cover_len: Option<u64>,
    pub cover_mtime: Option<u64>,
}

/// Lock-free disk refresh computation (`missing`, `reconcile_jobs`, `refresh_covers`).
/// Callers snapshot entries under the store mutex, run this outside the lock,
/// then apply the resulting patches back under a brief lock.
pub fn compute_library_refresh(
    entries: &[LibraryEntry],
    cover_dir: &Path,
    jobs_dir: &Path,
    cfg: &AppConfig,
) -> Vec<LibraryRefreshPatch> {
    let mut patches = Vec::new();
    for orig in entries {
        let mut e = orig.clone();
        let mut changed = false;

        let (missing, offline_reason) = missing_and_offline_reason(Path::new(&e.path));
        if e.missing != missing || e.offline_reason != offline_reason {
            e.missing = missing;
            e.offline_reason = offline_reason;
            changed = true;
        }

        if let Some(out) = e.output_path.clone() {
            if !Path::new(&out).exists() {
                e.output_path = None;
                if e.enhance_state == "completed" {
                    e.enhance_state = "none".into();
                }
                changed = true;
            }
        }

        if let Some(job_id) = e.job_id.clone() {
            if !(e.enhance_state == "completed" && e.output_path.is_some()) {
                match crate::job::JobManifest::load(&jobs_dir.join(&job_id)) {
                    Ok(m) => {
                        let state = m.state.as_str();
                        if e.enhance_state != state {
                            e.enhance_state = state.to_string();
                            changed = true;
                        }
                        if m.state == crate::job::JobState::Completed {
                            if let Some(path) = m.output_path.filter(|p| p.exists()) {
                                let shown = path.display().to_string();
                                if e.output_path.as_deref() != Some(shown.as_str()) {
                                    e.output_path = Some(shown);
                                    changed = true;
                                }
                            }
                        }
                    }
                    Err(_) => {
                        if e.output_path.is_some() {
                            if e.enhance_state != "completed" {
                                e.enhance_state = "completed".into();
                                changed = true;
                            }
                        } else if e.enhance_state != "none" {
                            e.enhance_state = "none".into();
                            e.job_id = None;
                            changed = true;
                        }
                    }
                }
            }
        }

        if !e.missing && !cover_is_current(&e) {
            if let Some(p) = e.cover_path.clone() {
                let path = Path::new(&p);
                if cover_looks_real(path) {
                    remember_cover_stat(&mut e, path);
                    clear_cover_failure(&e.path);
                    changed = true;
                } else if !should_skip_cover_retry(&e.path) {
                    match ensure_cover(&e, cover_dir, cfg) {
                        Ok(c) => {
                            set_cover_path(&mut e, c);
                            clear_cover_failure(&e.path);
                            changed = true;
                        }
                        Err(_) => record_cover_failure(&e.path),
                    }
                }
            } else if !should_skip_cover_retry(&e.path) {
                match ensure_cover(&e, cover_dir, cfg) {
                    Ok(c) => {
                        set_cover_path(&mut e, c);
                        clear_cover_failure(&e.path);
                        changed = true;
                    }
                    Err(_) => record_cover_failure(&e.path),
                }
            }
        }

        if changed {
            patches.push(LibraryRefreshPatch {
                id: e.id,
                expected_path: e.path,
                missing: e.missing,
                offline_reason: e.offline_reason,
                job_id: e.job_id,
                enhance_state: e.enhance_state,
                output_path: e.output_path,
                cover_path: e.cover_path,
                cover_len: e.cover_len,
                cover_mtime: e.cover_mtime,
            });
        }
    }
    patches
}

#[derive(Debug, Clone)]
pub struct LibraryStore {
    path: PathBuf,
    cover_dir: PathBuf,
    entries: Vec<LibraryEntry>,
    collections: Vec<LibraryCollection>,
}

fn backup_corrupt_library_file(path: &Path) -> Option<PathBuf> {
    let stamp = Utc::now().format("%Y%m%d-%H%M%S");
    let file_name = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("library.json");
    let mut backup = path.with_file_name(format!("{file_name}.corrupt-{stamp}.bak"));
    if backup.exists() {
        let short_id = &uuid::Uuid::new_v4().simple().to_string()[..8];
        backup = path.with_file_name(format!("{file_name}.corrupt-{stamp}-{short_id}.bak"));
    }
    if std::fs::copy(path, &backup).is_ok() {
        Some(backup)
    } else {
        None
    }
}

impl LibraryStore {
    pub fn open(cfg: &AppConfig) -> AppResult<Self> {
        let path = cfg.library_path();
        let cover_dir = cfg.library_covers_dir();
        std::fs::create_dir_all(&cover_dir)?;
        let (entries, collections) = if path.is_file() {
            let data = std::fs::read_to_string(&path)?;
            let file: LibraryFile = match serde_json::from_str(&data) {
                Ok(parsed) => parsed,
                Err(e) => {
                    let corrupt_bak = backup_corrupt_library_file(&path);
                    let fallback_bak = path.with_extension("json.bak");
                    if fallback_bak.is_file() {
                        if let Ok(bak_raw) = std::fs::read_to_string(&fallback_bak) {
                            if let Ok(recovered) = serde_json::from_str::<LibraryFile>(&bak_raw) {
                                use std::io::Write;
                                let tmp = path.with_extension("json.tmp");
                                let restored_ok = (|| -> std::io::Result<()> {
                                    let mut f = std::fs::File::create(&tmp)?;
                                    f.write_all(bak_raw.as_bytes())?;
                                    f.sync_all()?;
                                    std::fs::rename(&tmp, &path)?;
                                    Ok(())
                                })();
                                if restored_ok.is_ok() {
                                    tracing::warn!(
                                        entries = recovered.entries.len(),
                                        corrupt_backup = ?corrupt_bak,
                                        "library.json 损坏，已自动从 library.json.bak 恢复"
                                    );
                                    return Ok(Self {
                                        path,
                                        cover_dir,
                                        entries: recovered.entries,
                                        collections: recovered.collections,
                                    });
                                }
                            }
                        }
                    }
                    let msg = if let Some(bak) = corrupt_bak {
                        format!("书库索引文件损坏，已保留原文件并备份至 {}", bak.display())
                    } else {
                        format!("书库索引文件损坏，已保留原文件未覆盖: {}", path.display())
                    };
                    return Err(AppError::internal(msg).with_detail(e.to_string()));
                }
            };
            (file.entries, file.collections)
        } else {
            (vec![], vec![])
        };
        Ok(Self {
            path,
            cover_dir,
            entries,
            collections,
        })
    }

    pub fn save(&self) -> AppResult<()> {
        use std::io::Write;

        if let Some(parent) = self.path.parent() {
            std::fs::create_dir_all(parent)?;
        }
        let file = LibraryFile {
            version: LIBRARY_VERSION,
            entries: self.entries.clone(),
            collections: self.collections.clone(),
        };
        let encoded = serde_json::to_vec_pretty(&file)?;
        let tmp = self.path.with_extension("json.tmp");
        {
            let mut f = std::fs::File::create(&tmp)?;
            f.write_all(&encoded)?;
            f.sync_all()?;
        }
        if self.path.is_file() {
            let _ = std::fs::copy(&self.path, self.path.with_extension("json.bak"));
        }
        std::fs::rename(&tmp, &self.path)?;
        Ok(())
    }

    pub fn list(&mut self) -> Vec<LibraryEntry> {
        for e in &mut self.entries {
            let (missing, offline_reason) = missing_and_offline_reason(Path::new(&e.path));
            e.missing = missing;
            e.offline_reason = offline_reason;
        }
        let mut out = self.entries.clone();
        out.sort_by(|a, b| {
            b.last_opened_at
                .cmp(&a.last_opened_at)
                .then(b.added_at.cmp(&a.added_at))
        });
        out
    }

    pub fn list_index(&mut self) -> LibraryIndex {
        let entries = self.list();
        LibraryIndex {
            entries,
            collections: self.collections.clone(),
        }
    }

    /// 书库当前**引用**的封面文件名集合（不含路径）。
    ///
    /// 清理封面缓存时的唯一判据：只删不在这个集合里的文件。
    /// **不能按 `COVER_CACHE_TAG` 判断** —— `refresh_covers` 明确保留了
    /// 指向旧 tag 的 `cover_path`（"已有能显示的封面就保留（含旧版 v3 路径）"），
    /// 按 tag 判断会删掉正在用的封面。
    pub fn referenced_cover_names(&self) -> std::collections::HashSet<String> {
        self.entries
            .iter()
            .filter_map(|e| e.cover_path.as_deref())
            .filter_map(|p| Path::new(p).file_name())
            .map(|n| n.to_string_lossy().into_owned())
            .collect()
    }

    /// 只读遍历书库条目 —— 缓存归属索引的输入。
    ///
    /// 别用 `list()` 代替：它会把每条目的 `missing` 改写并 clone 一遍，
    /// 只为读几个字段没必要付这个代价，也避免让统计路径产生写副作用。
    pub fn entries(&self) -> &[LibraryEntry] {
        &self.entries
    }

    pub fn snapshot_for_refresh(&self) -> (Vec<LibraryEntry>, PathBuf) {
        (self.entries.clone(), self.cover_dir.clone())
    }

    pub fn apply_refresh_patches(&mut self, patches: Vec<LibraryRefreshPatch>) -> AppResult<bool> {
        let mut dirty = false;
        for patch in patches {
            if let Some(entry) = self
                .entries
                .iter_mut()
                .find(|e| e.id == patch.id && e.path == patch.expected_path)
            {
                entry.missing = patch.missing;
                entry.offline_reason = patch.offline_reason;
                entry.job_id = patch.job_id;
                entry.enhance_state = patch.enhance_state;
                entry.output_path = patch.output_path;
                entry.cover_path = patch.cover_path;
                entry.cover_len = patch.cover_len;
                entry.cover_mtime = patch.cover_mtime;
                dirty = true;
            }
        }
        if dirty {
            self.save()?;
        }
        Ok(dirty)
    }

    pub fn refresh_covers(&mut self, cfg: &AppConfig) {
        let mut dirty = false;
        for e in &mut self.entries {
            let (missing, offline_reason) = missing_and_offline_reason(Path::new(&e.path));
            e.missing = missing;
            e.offline_reason = offline_reason;
            if e.missing {
                continue;
            }
            // 已有能显示的封面就保留（含旧版 v3 路径）。
            // 否则每次改 COVER_CACHE_TAG，list_library 会同步重抽全书封面，
            // 前端一直拿不到列表，看起来像书库被清空。
            if cover_is_current(e) {
                continue;
            }
            if let Some(p) = e.cover_path.clone() {
                let path = Path::new(&p);
                if cover_looks_real(path) {
                    remember_cover_stat(e, path);
                    dirty = true;
                    continue;
                }
            }
            if let Ok(c) = ensure_cover(e, &self.cover_dir, cfg) {
                set_cover_path(e, c);
                dirty = true;
            }
        }
        if dirty {
            let _ = self.save();
        }
    }

    pub fn upsert_path(&mut self, raw: &Path, cfg: &AppConfig) -> AppResult<LibraryEntry> {
        let (path, id) = prepare_upsert_meta(raw)?;
        let (cover_dir, existing) = self.snapshot_matching_entry(&path, &id);
        let outcome = compute_upsert_outcome(&path, id, existing, &cover_dir, cfg)?;
        self.apply_upsert_outcome(outcome)
    }

    pub(crate) fn snapshot_matching_entry(
        &self,
        abs: &Path,
        id: &str,
    ) -> (PathBuf, Option<LibraryEntry>) {
        let existing = self
            .entries
            .iter()
            .find(|e| e.id == id || paths_eq(&e.path, abs))
            .cloned();
        (self.cover_dir.clone(), existing)
    }

    pub(crate) fn apply_upsert_outcome(
        &mut self,
        outcome: UpsertOutcome,
    ) -> AppResult<LibraryEntry> {
        let snap = match outcome {
            UpsertOutcome::Updated {
                id,
                path,
                kind,
                page_count,
                cover,
                clear_cover,
            } => {
                let p = Path::new(&path);
                if let Some(existing) = self
                    .entries
                    .iter_mut()
                    .find(|e| e.id == id || paths_eq(&e.path, p))
                {
                    let (missing, offline_reason) = missing_and_offline_reason(p);
                    existing.missing = missing;
                    existing.offline_reason = offline_reason;
                    existing.path = path;
                    existing.kind = kind;
                    existing.page_count = page_count;
                    if clear_cover {
                        existing.cover_path = None;
                        existing.cover_len = None;
                        existing.cover_mtime = None;
                    }
                    if let Some(c) = cover {
                        set_cover_path(existing, c);
                    }
                    existing.clone()
                } else {
                    let (missing, offline_reason) = missing_and_offline_reason(p);
                    let title = title_from_source(p);
                    let mut entry = LibraryEntry {
                        id,
                        path,
                        kind,
                        title,
                        page_count,
                        cover_path: None,
                        cover_len: None,
                        cover_mtime: None,
                        last_read_page: 0,
                        added_at: Utc::now(),
                        last_opened_at: None,
                        job_id: None,
                        enhance_state: "none".into(),
                        output_path: None,
                        missing,
                        offline_reason,
                        starred: false,
                        tags: Vec::new(),
                        read_seconds: 0,
                    };
                    if let Some(c) = cover {
                        set_cover_path(&mut entry, c);
                    }
                    self.entries.push(entry.clone());
                    entry
                }
            }
            UpsertOutcome::New(entry) => {
                let entry = *entry;
                let p = PathBuf::from(&entry.path);
                if let Some(existing) = self
                    .entries
                    .iter_mut()
                    .find(|e| e.id == entry.id || paths_eq(&e.path, &p))
                {
                    existing.missing = entry.missing;
                    existing.offline_reason = entry.offline_reason;
                    existing.path = entry.path;
                    existing.kind = entry.kind;
                    existing.page_count = entry.page_count;
                    if let Some(c) = entry.cover_path {
                        set_cover_path(existing, PathBuf::from(c));
                    }
                    existing.clone()
                } else {
                    self.entries.push(entry.clone());
                    entry
                }
            }
        };
        self.save()?;
        Ok(snap)
    }

    pub fn remove(&mut self, id: &str) -> AppResult<bool> {
        let before = self.entries.len();
        if let Some(e) = self.entries.iter().find(|e| e.id == id) {
            if let Some(c) = &e.cover_path {
                let _ = std::fs::remove_file(c);
            }
        }
        self.entries.retain(|e| e.id != id);
        if self.entries.len() == before {
            return Ok(false);
        }
        self.detach_ids(&[id.to_string()]);
        self.save()?;
        Ok(true)
    }

    pub fn create_collection(
        &mut self,
        title: &str,
        entry_ids: &[String],
    ) -> AppResult<LibraryCollection> {
        let title = title.trim();
        if title.is_empty() {
            return Err(AppError::invalid("合集名称不能为空"));
        }
        let ids = self.clean_member_ids(entry_ids);
        if ids.is_empty() {
            return Err(AppError::invalid("合集至少需要一本现有的书"));
        }
        self.detach_ids(&ids);
        let col = LibraryCollection {
            id: uuid::Uuid::new_v4().to_string(),
            title: title.to_string(),
            entry_ids: ids,
            cover_entry_id: None,
        };
        self.collections.push(col.clone());
        self.save()?;
        Ok(col)
    }

    pub fn add_to_collection(&mut self, id: &str, entry_ids: &[String]) -> AppResult<()> {
        let ids = self.clean_member_ids(entry_ids);
        if ids.is_empty() {
            return Err(AppError::invalid("没有可加入的书"));
        }
        if !self.collections.iter().any(|c| c.id == id) {
            return Err(AppError::not_found("没有这个合集"));
        }
        self.detach_ids_except(&ids, id);
        let Some(col) = self.collections.iter_mut().find(|c| c.id == id) else {
            return Err(AppError::not_found("没有这个合集"));
        };
        for entry_id in ids {
            if !col.entry_ids.iter().any(|x| x == &entry_id) {
                col.entry_ids.push(entry_id);
            }
        }
        self.save()?;
        Ok(())
    }

    pub fn remove_from_collection(&mut self, id: &str, entry_id: &str) -> AppResult<()> {
        let Some(col) = self.collections.iter_mut().find(|c| c.id == id) else {
            return Err(AppError::not_found("没有这个合集"));
        };
        col.entry_ids.retain(|x| x != entry_id);
        if col.cover_entry_id.as_deref() == Some(entry_id) {
            col.cover_entry_id = None;
        }
        self.collections.retain(|c| !c.entry_ids.is_empty());
        self.save()?;
        Ok(())
    }

    pub fn move_in_collection(&mut self, id: &str, entry_id: &str, delta: i32) -> AppResult<()> {
        let Some(col) = self.collections.iter_mut().find(|c| c.id == id) else {
            return Err(AppError::not_found("没有这个合集"));
        };
        let Some(pos) = col.entry_ids.iter().position(|x| x == entry_id) else {
            return Err(AppError::not_found("合集里没有这本书"));
        };
        let next = pos as i32 + delta;
        if next < 0 || next >= col.entry_ids.len() as i32 {
            return Ok(());
        }
        col.entry_ids.swap(pos, next as usize);
        self.save()?;
        Ok(())
    }

    pub fn rename_collection(&mut self, id: &str, title: &str) -> AppResult<()> {
        let title = title.trim();
        if title.is_empty() {
            return Err(AppError::invalid("合集名称不能为空"));
        }
        let Some(col) = self.collections.iter_mut().find(|c| c.id == id) else {
            return Err(AppError::not_found("没有这个合集"));
        };
        col.title = title.to_string();
        self.save()?;
        Ok(())
    }

    pub fn dissolve_collection(&mut self, id: &str) -> AppResult<()> {
        let before = self.collections.len();
        self.collections.retain(|c| c.id != id);
        if self.collections.len() == before {
            return Err(AppError::not_found("没有这个合集"));
        }
        self.save()?;
        Ok(())
    }

    pub fn set_collection_cover(&mut self, id: &str, entry_id: Option<&str>) -> AppResult<()> {
        let Some(col) = self.collections.iter_mut().find(|c| c.id == id) else {
            return Err(AppError::not_found("没有这个合集"));
        };
        if let Some(eid) = entry_id {
            if !col.entry_ids.iter().any(|x| x == eid) {
                return Err(AppError::invalid("封面必须在当前合集内"));
            }
            col.cover_entry_id = Some(eid.to_string());
        } else {
            col.cover_entry_id = None;
        }
        self.save()?;
        Ok(())
    }

    pub fn set_collection_order(&mut self, id: &str, entry_ids: &[String]) -> AppResult<()> {
        let Some(col) = self.collections.iter_mut().find(|c| c.id == id) else {
            return Err(AppError::not_found("没有这个合集"));
        };
        let mut next: Vec<String> = Vec::with_capacity(col.entry_ids.len());
        for eid in entry_ids {
            if col.entry_ids.iter().any(|x| x == eid) && !next.iter().any(|x| x == eid) {
                next.push(eid.clone());
            }
        }
        for existing in &col.entry_ids {
            if !next.iter().any(|x| x == existing) {
                next.push(existing.clone());
            }
        }
        col.entry_ids = next;
        self.save()?;
        Ok(())
    }

    fn clean_member_ids(&self, entry_ids: &[String]) -> Vec<String> {
        let mut out = Vec::new();
        for id in entry_ids {
            if self.entries.iter().any(|e| e.id == *id) && !out.iter().any(|x| x == id) {
                out.push(id.clone());
            }
        }
        out
    }

    fn detach_ids(&mut self, ids: &[String]) {
        self.detach_ids_except(ids, "");
    }

    fn detach_ids_except(&mut self, ids: &[String], keep: &str) {
        for col in &mut self.collections {
            if col.id == keep {
                continue;
            }
            col.entry_ids.retain(|id| !ids.iter().any(|x| x == id));
            if col
                .cover_entry_id
                .as_ref()
                .is_some_and(|id| ids.iter().any(|x| x == id))
            {
                col.cover_entry_id = None;
            }
        }
        self.collections
            .retain(|c| c.id == keep || !c.entry_ids.is_empty());
    }

    pub fn touch(&mut self, path: &Path, page: Option<u32>) -> AppResult<()> {
        let path = canonicalize_or_abs(path);
        let id = source_cache_key(&path);
        if let Some(e) = self
            .entries
            .iter_mut()
            .find(|e| e.id == id || paths_eq(&e.path, &path))
        {
            e.last_opened_at = Some(Utc::now());
            if let Some(p) = page {
                e.last_read_page = p;
            }
            self.save()?;
        }
        Ok(())
    }

    pub fn set_entry_meta(
        &mut self,
        id: &str,
        starred: Option<bool>,
        tags: Option<Vec<String>>,
    ) -> AppResult<()> {
        let Some(entry) = self.entries.iter_mut().find(|e| e.id == id) else {
            return Err(AppError::not_found("书库中没有这条记录"));
        };
        if let Some(s) = starred {
            entry.starred = s;
        }
        if let Some(raw_tags) = tags {
            entry.tags = normalize_tags(raw_tags);
        }
        self.save()?;
        Ok(())
    }

    pub fn add_read_time(&mut self, path: &str, seconds: u64) -> AppResult<()> {
        if seconds == 0 {
            return Ok(());
        }
        let clamped = seconds.min(86_400);
        let target = canonicalize_or_abs(Path::new(path));
        if let Some(e) = self
            .entries
            .iter_mut()
            .find(|e| e.path == path || paths_eq(&e.path, &target))
        {
            e.read_seconds = e.read_seconds.saturating_add(clamped);
            self.save()?;
        }
        Ok(())
    }

    pub fn attach_job(
        &mut self,
        path: &Path,
        job_id: &str,
        state: &str,
        output: Option<&str>,
    ) -> AppResult<()> {
        let path = canonicalize_or_abs(path);
        let id = source_cache_key(&path);
        if let Some(e) = self
            .entries
            .iter_mut()
            .find(|e| e.id == id || paths_eq(&e.path, &path))
        {
            e.job_id = Some(job_id.to_string());
            e.enhance_state = state.to_string();
            // None 表示「这次没有新成品」，保留上一份还能打开的导出。
            if let Some(o) = output.filter(|o| Path::new(o).exists()) {
                e.output_path = Some(o.to_string());
            }
            self.save()?;
        }
        Ok(())
    }

    /// 把仍挂在条目上的任务状态和成品路径对齐到磁盘。
    ///
    /// 已完成且成品还在的条目不再读 manifest。任务目录丢了时：
    /// 有成品就视为已完成，否则清掉悬挂的「增强中」。
    pub fn reconcile_jobs(&mut self, jobs_dir: &Path) -> AppResult<()> {
        let mut dirty = false;
        for e in &mut self.entries {
            if let Some(out) = e.output_path.clone() {
                if !Path::new(&out).exists() {
                    e.output_path = None;
                    if e.enhance_state == "completed" {
                        e.enhance_state = "none".into();
                    }
                    dirty = true;
                }
            }
            let Some(job_id) = e.job_id.clone() else {
                continue;
            };
            if e.enhance_state == "completed" && e.output_path.is_some() {
                continue;
            }
            let loaded = crate::job::JobManifest::load(&jobs_dir.join(&job_id));
            let Ok(m) = loaded else {
                if e.output_path.is_some() {
                    if e.enhance_state != "completed" {
                        e.enhance_state = "completed".into();
                        dirty = true;
                    }
                } else if e.enhance_state != "none" {
                    e.enhance_state = "none".into();
                    e.job_id = None;
                    dirty = true;
                }
                continue;
            };
            let state = m.state.as_str();
            if e.enhance_state != state {
                e.enhance_state = state.to_string();
                dirty = true;
            }
            if m.state == crate::job::JobState::Completed {
                if let Some(path) = m.output_path.filter(|p| p.exists()) {
                    let shown = path.display().to_string();
                    if e.output_path.as_deref() != Some(shown.as_str()) {
                        e.output_path = Some(shown);
                        dirty = true;
                    }
                }
            }
        }
        if dirty {
            self.save()?;
        }
        Ok(())
    }

    pub fn preview_scan(&self, root: &Path) -> AppResult<LibraryScanPreview> {
        let scan = discover_scan_candidates(root)?;
        Ok(self.mark_existing_candidates(scan))
    }

    pub(crate) fn mark_existing_candidates(&self, scan: ScanCandidates) -> LibraryScanPreview {
        let existing_ids: std::collections::HashSet<&str> =
            self.entries.iter().map(|e| e.id.as_str()).collect();
        let existing_paths: std::collections::HashSet<PathBuf> = self
            .entries
            .iter()
            .map(|e| canonicalize_or_abs(Path::new(&e.path)))
            .collect();
        let candidates = scan
            .entries
            .into_iter()
            .map(|(abs, id)| {
                let already = existing_ids.contains(id.as_str()) || existing_paths.contains(&abs);
                LibraryScanCandidate {
                    path: abs.display().to_string(),
                    title: title_from_source(&abs),
                    kind: kind_str(SourceKind::detect(&abs)),
                    already_in_library: already,
                }
            })
            .collect();
        LibraryScanPreview {
            root: scan.root_abs.display().to_string(),
            truncated: scan.truncated,
            candidates,
        }
    }

    pub fn import_paths(
        &mut self,
        paths: &[PathBuf],
        cfg: &AppConfig,
    ) -> AppResult<LibraryScanResult> {
        let metas = prepare_import_metas(paths)?;
        let (cover_dir, tasks) = self.snapshot_import_tasks(metas);
        let outcomes = compute_import_outcomes(tasks, &cover_dir, cfg);
        self.apply_import_outcomes(outcomes)
    }

    pub(crate) fn snapshot_import_tasks(
        &self,
        metas: Vec<Option<ImportMeta>>,
    ) -> (PathBuf, Vec<Option<ImportPrepTask>>) {
        let mut by_id: std::collections::HashMap<&str, &LibraryEntry> =
            std::collections::HashMap::with_capacity(self.entries.len());
        let mut by_path: std::collections::HashMap<PathBuf, &LibraryEntry> =
            std::collections::HashMap::with_capacity(self.entries.len());
        for e in &self.entries {
            by_id.insert(e.id.as_str(), e);
            by_path.insert(canonicalize_or_abs(Path::new(&e.path)), e);
        }
        let tasks = metas
            .into_iter()
            .map(|m| {
                m.map(|meta| {
                    let existing = by_id
                        .get(meta.id.as_str())
                        .copied()
                        .or_else(|| by_path.get(&meta.raw_abs).copied())
                        .or_else(|| by_path.get(&meta.abs).copied())
                        .cloned();
                    ImportPrepTask {
                        raw_is_dir: meta.raw_is_dir,
                        abs: meta.abs,
                        id: meta.id,
                        existing,
                    }
                })
            })
            .collect();
        (self.cover_dir.clone(), tasks)
    }

    pub(crate) fn apply_import_outcomes(
        &mut self,
        outcomes: Vec<ImportPrepOutcome>,
    ) -> AppResult<LibraryScanResult> {
        let mut added = 0u32;
        let mut updated = 0u32;
        let mut existed = 0u32;
        let mut skipped = 0u32;
        let mut failed = 0u32;
        let mut titles = Vec::new();
        let mut seen_new_ids = std::collections::HashSet::new();
        let mut dirty = false;

        for outcome in outcomes {
            match outcome {
                ImportPrepOutcome::Empty | ImportPrepOutcome::SkippedDir => skipped += 1,
                ImportPrepOutcome::Failed => failed += 1,
                ImportPrepOutcome::Existing {
                    id,
                    new_path,
                    new_kind,
                    new_page_count,
                    new_cover,
                    clear_cover,
                    prior_pages,
                    title,
                } => {
                    let p = Path::new(&new_path);
                    if let Some(e) = self
                        .entries
                        .iter_mut()
                        .find(|e| e.id == id || paths_eq(&e.path, p))
                    {
                        let (missing, offline_reason) = missing_and_offline_reason(p);
                        e.missing = missing;
                        e.offline_reason = offline_reason;
                        e.path = new_path;
                        e.kind = new_kind;
                        e.page_count = new_page_count;
                        if clear_cover {
                            e.cover_path = None;
                            e.cover_len = None;
                            e.cover_mtime = None;
                        }
                        if let Some(cover) = new_cover {
                            set_cover_path(e, cover);
                        }
                        existed += 1;
                        if prior_pages != new_page_count {
                            updated += 1;
                            titles.push(title);
                        }
                        dirty = true;
                    } else {
                        let (missing, offline_reason) = missing_and_offline_reason(p);
                        let mut entry = LibraryEntry {
                            id: id.clone(),
                            path: new_path,
                            kind: new_kind,
                            title: title.clone(),
                            page_count: new_page_count,
                            cover_path: None,
                            cover_len: None,
                            cover_mtime: None,
                            last_read_page: 0,
                            added_at: Utc::now(),
                            last_opened_at: None,
                            job_id: None,
                            enhance_state: "none".into(),
                            output_path: None,
                            missing,
                            offline_reason,
                            starred: false,
                            tags: Vec::new(),
                            read_seconds: 0,
                        };
                        if let Some(cover) = new_cover {
                            set_cover_path(&mut entry, cover);
                        }
                        if seen_new_ids.insert(id) {
                            added += 1;
                            titles.push(title);
                            self.entries.push(entry);
                            dirty = true;
                        } else {
                            existed += 1;
                        }
                    }
                }
                ImportPrepOutcome::New(entry) => {
                    let entry = *entry;
                    if !seen_new_ids.insert(entry.id.clone()) {
                        existed += 1;
                        continue;
                    }
                    let p = PathBuf::from(&entry.path);
                    if let Some(e) = self
                        .entries
                        .iter_mut()
                        .find(|e| e.id == entry.id || paths_eq(&e.path, &p))
                    {
                        e.missing = entry.missing;
                        e.offline_reason = entry.offline_reason;
                        e.path = entry.path;
                        e.kind = entry.kind;
                        e.page_count = entry.page_count;
                        if let Some(cover) = entry.cover_path {
                            set_cover_path(e, PathBuf::from(cover));
                        }
                        existed += 1;
                    } else {
                        added += 1;
                        titles.push(entry.title.clone());
                        self.entries.push(entry);
                    }
                    dirty = true;
                }
            }
        }
        if dirty {
            self.save()?;
        }
        let message = import_result_message(added, updated, existed, skipped, failed, &titles);
        Ok(LibraryScanResult {
            added,
            updated,
            existed,
            skipped,
            failed,
            titles,
            message,
        })
    }
}

pub(crate) enum UpsertOutcome {
    Updated {
        id: String,
        path: String,
        kind: String,
        page_count: u32,
        cover: Option<PathBuf>,
        clear_cover: bool,
    },
    New(Box<LibraryEntry>),
}

pub(crate) fn prepare_upsert_meta(raw: &Path) -> AppResult<(PathBuf, String)> {
    let path = canonicalize_or_abs(raw);
    if is_hidden(&path) {
        return Err(AppError::invalid("忽略隐藏文件"));
    }
    let id = source_cache_key(&path);
    Ok((path, id))
}

pub(crate) fn compute_upsert_outcome(
    path: &Path,
    id: String,
    existing: Option<LibraryEntry>,
    cover_dir: &Path,
    cfg: &AppConfig,
) -> AppResult<UpsertOutcome> {
    if let Some(mut existing) = existing {
        let mut clear_cover = false;
        // 重新导入时刷新页数（例如原先把 __MACOSX 算进页数）
        if let Ok(v) = archive::validate_source(path, cfg) {
            if existing.page_count != v.page_count {
                existing.page_count = v.page_count;
                if let Some(c) = existing.cover_path.take() {
                    let _ = std::fs::remove_file(&c);
                }
                existing.cover_len = None;
                existing.cover_mtime = None;
                let dest = cover_dest(cover_dir, &existing);
                let _ = std::fs::remove_file(&dest);
                clear_cover = true;
            } else {
                existing.page_count = v.page_count;
            }
            existing.kind = kind_str(v.kind);
        }
        let cover = if existing.page_count == 0 || !cover_is_current(&existing) {
            ensure_cover(&existing, cover_dir, cfg).ok()
        } else {
            None
        };
        return Ok(UpsertOutcome::Updated {
            id: existing.id,
            path: path.display().to_string(),
            kind: existing.kind,
            page_count: existing.page_count,
            cover,
            clear_cover,
        });
    }

    let kind = SourceKind::detect(path);
    if matches!(kind, SourceKind::Unknown) {
        return Err(AppError::unsupported("不是可导入的漫画文件或图片文件夹"));
    }

    let (kind_label, page_count) = match archive::validate_source(path, cfg) {
        Ok(v) => (kind_str(v.kind), v.page_count),
        Err(e) if path.is_file() && is_comic_archive(path) => {
            tracing::warn!(error = %e.message, path = %path.display(), "validate failed, still index");
            (kind_str(kind), 0)
        }
        Err(e) => return Err(e),
    };

    let (missing, offline_reason) = missing_and_offline_reason(path);
    let mut entry = LibraryEntry {
        id,
        path: path.display().to_string(),
        kind: kind_label,
        title: title_from_source(path),
        page_count,
        cover_path: None,
        cover_len: None,
        cover_mtime: None,
        last_read_page: 0,
        added_at: Utc::now(),
        last_opened_at: None,
        job_id: None,
        enhance_state: "none".into(),
        output_path: None,
        missing,
        offline_reason,
        starred: false,
        tags: Vec::new(),
        read_seconds: 0,
    };
    match ensure_cover(&entry, cover_dir, cfg) {
        Ok(cover) => set_cover_path(&mut entry, cover),
        Err(e) => {
            tracing::warn!(
                error = %e.message,
                path = %path.display(),
                "cover generation failed"
            );
        }
    }
    Ok(UpsertOutcome::New(Box::new(entry)))
}

pub(crate) struct ScanCandidates {
    root_abs: PathBuf,
    truncated: bool,
    entries: Vec<(PathBuf, String)>,
}

pub(crate) fn discover_scan_candidates(root: &Path) -> AppResult<ScanCandidates> {
    if !root.is_dir() {
        return Err(AppError::invalid("扫描路径不是文件夹"));
    }
    if is_system_root(root) {
        return Err(AppError::invalid("拒绝扫描系统根目录"));
    }
    let (mut found, mut truncated) = discover_comics(root);
    if found.len() > SCAN_MAX_CANDIDATES {
        found.truncate(SCAN_MAX_CANDIDATES);
        truncated = true;
    }
    let entries = found
        .into_iter()
        .map(|p| {
            let abs = canonicalize_or_abs(&p);
            let id = source_cache_key(&abs);
            (abs, id)
        })
        .collect();
    Ok(ScanCandidates {
        root_abs: canonicalize_or_abs(root),
        truncated,
        entries,
    })
}

pub(crate) struct ImportMeta {
    raw_is_dir: bool,
    raw_abs: PathBuf,
    abs: PathBuf,
    id: String,
}

pub(crate) struct ImportPrepTask {
    raw_is_dir: bool,
    abs: PathBuf,
    id: String,
    existing: Option<LibraryEntry>,
}

pub(crate) enum ImportPrepOutcome {
    Empty,
    SkippedDir,
    Failed,
    Existing {
        id: String,
        new_path: String,
        new_kind: String,
        new_page_count: u32,
        new_cover: Option<PathBuf>,
        clear_cover: bool,
        prior_pages: u32,
        title: String,
    },
    New(Box<LibraryEntry>),
}

pub(crate) fn prepare_import_metas(paths: &[PathBuf]) -> AppResult<Vec<Option<ImportMeta>>> {
    if paths.len() > IMPORT_MAX_BATCH {
        return Err(AppError::invalid(format!(
            "单批导入上限 {IMPORT_MAX_BATCH}（当前 {}）",
            paths.len()
        )));
    }
    let metas = paths
        .iter()
        .map(|p| {
            if p.as_os_str().is_empty() {
                None
            } else {
                let raw_is_dir = p.is_dir();
                let abs = canonicalize_or_abs(p);
                let raw_abs = if p.is_absolute() {
                    p.to_path_buf()
                } else {
                    std::env::current_dir()
                        .map(|c| c.join(p))
                        .unwrap_or_else(|_| p.to_path_buf())
                };
                let id = source_cache_key(&abs);
                Some(ImportMeta {
                    raw_is_dir,
                    raw_abs,
                    abs,
                    id,
                })
            }
        })
        .collect();
    Ok(metas)
}

pub(crate) fn compute_import_outcomes(
    tasks: Vec<Option<ImportPrepTask>>,
    cover_dir: &Path,
    cfg: &AppConfig,
) -> Vec<ImportPrepOutcome> {
    use rayon::prelude::*;

    tasks
        .into_par_iter()
        .map(|maybe_task| {
            let Some(task) = maybe_task else {
                return ImportPrepOutcome::Empty;
            };
            if is_hidden(&task.abs) {
                return if task.raw_is_dir {
                    ImportPrepOutcome::SkippedDir
                } else {
                    ImportPrepOutcome::Failed
                };
            }
            if let Some(mut existing) = task.existing {
                let prior_pages = existing.page_count;
                let mut clear_cover = false;
                if let Ok(v) = archive::validate_source(&task.abs, cfg) {
                    if existing.page_count != v.page_count {
                        existing.page_count = v.page_count;
                        if let Some(c) = existing.cover_path.take() {
                            let _ = std::fs::remove_file(&c);
                        }
                        existing.cover_len = None;
                        existing.cover_mtime = None;
                        let dest = cover_dest(cover_dir, &existing);
                        let _ = std::fs::remove_file(&dest);
                        clear_cover = true;
                    }
                    existing.kind = kind_str(v.kind);
                }
                let new_cover = if existing.page_count == 0 || !cover_is_current(&existing) {
                    ensure_cover(&existing, cover_dir, cfg).ok()
                } else {
                    None
                };
                return ImportPrepOutcome::Existing {
                    id: existing.id,
                    new_path: task.abs.display().to_string(),
                    new_kind: existing.kind,
                    new_page_count: existing.page_count,
                    new_cover,
                    clear_cover,
                    prior_pages,
                    title: existing.title,
                };
            }

            let kind = SourceKind::detect(&task.abs);
            if matches!(kind, SourceKind::Unknown) {
                return if task.raw_is_dir {
                    ImportPrepOutcome::SkippedDir
                } else {
                    ImportPrepOutcome::Failed
                };
            }
            let (kind_label, page_count) = match archive::validate_source(&task.abs, cfg) {
                Ok(v) => (kind_str(v.kind), v.page_count),
                Err(e) if task.abs.is_file() && is_comic_archive(&task.abs) => {
                    tracing::warn!(error = %e.message, path = %task.abs.display(), "validate failed, still index");
                    (kind_str(kind), 0)
                }
                Err(_) => {
                    return if task.raw_is_dir {
                        ImportPrepOutcome::SkippedDir
                    } else {
                        ImportPrepOutcome::Failed
                    };
                }
            };
            let (missing, offline_reason) = missing_and_offline_reason(&task.abs);
            let mut entry = LibraryEntry {
                id: task.id,
                path: task.abs.display().to_string(),
                kind: kind_label,
                title: title_from_source(&task.abs),
                page_count,
                cover_path: None,
                cover_len: None,
                cover_mtime: None,
                last_read_page: 0,
                added_at: Utc::now(),
                last_opened_at: None,
                job_id: None,
                enhance_state: "none".into(),
                output_path: None,
                missing,
                offline_reason,
                starred: false,
                tags: Vec::new(),
                read_seconds: 0,
            };
            if let Ok(cover) = ensure_cover(&entry, cover_dir, cfg) {
                set_cover_path(&mut entry, cover);
            }
            ImportPrepOutcome::New(Box::new(entry))
        })
        .collect()
}

fn kind_str(k: SourceKind) -> String {
    serde_json::to_value(k)
        .ok()
        .and_then(|v| v.as_str().map(str::to_string))
        .unwrap_or_else(|| "unknown".into())
}

fn canonicalize_or_abs(path: &Path) -> PathBuf {
    std::fs::canonicalize(path).unwrap_or_else(|_| {
        if path.is_absolute() {
            path.to_path_buf()
        } else {
            std::env::current_dir()
                .map(|c| c.join(path))
                .unwrap_or_else(|_| path.to_path_buf())
        }
    })
}

fn import_result_message(
    added: u32,
    updated: u32,
    existed: u32,
    skipped: u32,
    failed: u32,
    titles: &[String],
) -> String {
    let sample = match titles {
        [one] => format!("「{one}」"),
        [one, ..] => format!("「{one}」等"),
        [] => String::new(),
    };
    match (added, updated, existed, skipped, failed) {
        (0, u, _, 0, 0) if u > 0 => format!("已刷新 {u} 本{sample}"),
        (a, 0, _, 0, 0) if a > 0 => format!("已导入 {a} 本{sample}"),
        (a, u, _, 0, 0) if a > 0 && u > 0 => format!("已导入 {a} 本，刷新 {u} 本"),
        (0, 0, e, 0, 0) if e > 0 => "所选书籍已在书库，页数未变化".into(),
        _ => format!(
            "已导入 {added} 本（刷新 {updated}，已在书库 {existed}，跳过 {skipped}，失败 {failed}）"
        ),
    }
}

fn paths_eq(a: &str, b: &Path) -> bool {
    Path::new(a) == b || canonicalize_or_abs(Path::new(a)) == canonicalize_or_abs(b)
}

fn is_hidden(path: &Path) -> bool {
    path.file_name()
        .and_then(|n| n.to_str())
        .map(|n| n.starts_with('.') || n == "__MACOSX")
        .unwrap_or(false)
}

pub fn is_comic_archive(path: &Path) -> bool {
    matches!(
        SourceKind::detect(path),
        SourceKind::Cbz
            | SourceKind::Zip
            | SourceKind::Cbr
            | SourceKind::Cb7
            | SourceKind::Epub
            | SourceKind::Mobi
            | SourceKind::Pdf
    )
}

fn looks_like_enhance_output(name: &str) -> bool {
    let stem = Path::new(name)
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or(name);
    let lower = stem.to_ascii_lowercase();
    let trimmed = if let Some(idx) = lower.rfind(" (") {
        if lower.ends_with(')') {
            let digits = &lower[idx + 2..lower.len() - 1];
            if !digits.is_empty() && digits.bytes().all(|b| b.is_ascii_digit()) {
                &lower[..idx]
            } else {
                lower.as_str()
            }
        } else {
            lower.as_str()
        }
    } else {
        lower.as_str()
    };
    matches!(
        trimmed.len().checked_sub(3).map(|i| &trimmed[i..]),
        Some("_x1" | "_x2" | "_x3" | "_x4")
    )
}

fn dir_has_images(dir: &Path) -> bool {
    let Ok(rd) = std::fs::read_dir(dir) else {
        return false;
    };
    rd.flatten().any(|e| {
        let p = e.path();
        p.is_file() && !crate::security::is_symlink_path(&p) && is_image_path(&p) && !is_hidden(&p)
    })
}

/// 明显的系统根：扫描它们只有代价没有收益（用户库不会建在这里）
fn is_system_root(p: &Path) -> bool {
    let s = p.to_string_lossy();
    matches!(s.as_ref(), "/" | "/System" | "/private" | "/dev")
        || s.eq_ignore_ascii_case("C:\\Windows")
        || s.eq_ignore_ascii_case("C:\\")
}

/// Find comics under `root`: archives in root and one subdirectory, plus image folders.
/// Returns `(candidates, truncated)`；访问条目超 `SCAN_MAX_VISITS` 即截断。
pub fn discover_comics(root: &Path) -> (Vec<PathBuf>, bool) {
    let mut archives = Vec::new();
    let mut image_dirs = Vec::new();
    let mut root_has_images = false;
    let mut visits = 0usize;
    let mut truncated = false;

    let Ok(rd) = std::fs::read_dir(root) else {
        return (vec![], false);
    };
    for ent in rd.flatten() {
        visits += 1;
        if visits >= SCAN_MAX_VISITS {
            truncated = true;
            break;
        }
        let p = ent.path();
        if is_hidden(&p) {
            continue;
        }
        if p.is_file() {
            if is_comic_archive(&p) {
                if looks_like_enhance_output(&p.file_name().unwrap_or_default().to_string_lossy()) {
                    continue;
                }
                archives.push(p);
            } else if is_image_path(&p) {
                root_has_images = true;
            }
        } else if p.is_dir() {
            if dir_has_images(&p) {
                image_dirs.push(p.clone());
            }
            if let Ok(sub) = std::fs::read_dir(&p) {
                for s in sub.flatten() {
                    visits += 1;
                    if visits >= SCAN_MAX_VISITS {
                        truncated = true;
                        break;
                    }
                    let sp = s.path();
                    if sp.is_file() && is_comic_archive(&sp) && !is_hidden(&sp) {
                        if looks_like_enhance_output(
                            &sp.file_name().unwrap_or_default().to_string_lossy(),
                        ) {
                            continue;
                        }
                        archives.push(sp);
                    }
                }
            }
        }
    }

    let mut out = archives;
    if out.is_empty() && image_dirs.is_empty() && root_has_images {
        out.push(root.to_path_buf());
    } else {
        out.extend(image_dirs);
    }
    out.sort();
    out.dedup();
    (out, truncated)
}

fn cover_dest(cover_dir: &Path, entry: &LibraryEntry) -> PathBuf {
    cover_dir.join(format!("{}.{}.jpg", entry.id, COVER_CACHE_TAG))
}

fn cover_file_stat(path: &Path) -> Option<(u64, u64)> {
    let meta = path.metadata().ok()?;
    if !meta.is_file() {
        return None;
    }
    let len = meta.len();
    if len <= 32 {
        return None;
    }
    let mtime = meta
        .modified()
        .ok()?
        .duration_since(std::time::UNIX_EPOCH)
        .ok()?
        .as_secs();
    Some((len, mtime))
}

fn remember_cover_stat(entry: &mut LibraryEntry, path: &Path) {
    if let Some((len, mtime)) = cover_file_stat(path) {
        entry.cover_len = Some(len);
        entry.cover_mtime = Some(mtime);
    }
}

fn set_cover_path(entry: &mut LibraryEntry, path: PathBuf) {
    remember_cover_stat(entry, &path);
    entry.cover_path = Some(path.display().to_string());
}

/// True when the cover file is present and its size/mtime match the last write.
fn cover_is_current(entry: &LibraryEntry) -> bool {
    let Some(p) = entry.cover_path.as_deref() else {
        return false;
    };
    let Some((len, mtime)) = cover_file_stat(Path::new(p)) else {
        return false;
    };
    entry.cover_len == Some(len) && entry.cover_mtime == Some(mtime)
}

fn cover_looks_real(path: &Path) -> bool {
    if !path.is_file()
        || path.metadata().map(|m| m.len() <= 32).unwrap_or(true)
        || !image_io::file_looks_like_image(path)
    {
        return false;
    }
    match image_io::load_image(path) {
        Ok(img) => cover::cover_image_usable(&img),
        Err(_) => false,
    }
}

fn ensure_cover(entry: &LibraryEntry, cover_dir: &Path, cfg: &AppConfig) -> AppResult<PathBuf> {
    std::fs::create_dir_all(cover_dir)?;
    let dest = cover_dest(cover_dir, entry);
    if cover_looks_real(&dest) {
        return Ok(dest);
    }
    // 旧版缓存或损坏文件：删掉重做
    if dest.exists() {
        let _ = std::fs::remove_file(&dest);
    }
    let src = PathBuf::from(&entry.path);
    let kind = SourceKind::detect(&src);
    let extracted = if matches!(kind, SourceKind::Mobi) {
        match crate::ebook::mobi_cover_bytes(&src)
            .and_then(|bytes| write_cover_from_bytes(&bytes, &dest))
        {
            Ok(()) => Ok(()),
            Err(_) => try_cover_from_pages(&src, cfg, &dest),
        }
    } else {
        try_cover_from_pages(&src, cfg, &dest)
    };
    extracted?;
    Ok(dest)
}

/// Named cover file if present; otherwise page 0, then page 1 if the first is unusable.
fn try_cover_from_pages(source: &Path, cfg: &AppConfig, dest: &Path) -> AppResult<()> {
    let mut last_err = AppError::unsupported("无法抽取封面页");
    if let Ok(v) = archive::validate_source(source, cfg) {
        if let Some(idx) = v
            .page_names
            .iter()
            .position(|name| cover::is_explicit_cover_name(name))
        {
            match crate::reader::resolve_source_page(source, idx as u32, cfg) {
                Ok(page) => match write_cover_jpeg(Path::new(&page.path), dest) {
                    Ok(()) => return Ok(()),
                    Err(e) => last_err = e,
                },
                Err(e) => last_err = e,
            }
        }
    }
    for idx in [0u32, 1] {
        match crate::reader::resolve_source_page(source, idx, cfg) {
            Ok(page) => match image_io::load_image(Path::new(&page.path)) {
                Ok(img) => {
                    if cover::cover_image_usable(&img) {
                        return encode_cover_jpeg(&img, dest);
                    }
                }
                Err(e) => last_err = e,
            },
            Err(e) => last_err = e,
        }
    }
    match extract_first_page(source, cfg).and_then(|(_, page)| write_cover_jpeg(&page, dest)) {
        Ok(()) => Ok(()),
        Err(_) => Err(last_err),
    }
}

fn write_cover_from_bytes(bytes: &[u8], dest: &Path) -> AppResult<()> {
    let img = image::load_from_memory(bytes).map_err(|e| {
        AppError::new(crate::error::ErrorCode::DecodeFail, "封面解码失败")
            .with_detail(e.to_string())
    })?;
    if !cover::cover_image_usable(&img) {
        return Err(AppError::unsupported("内嵌封面不像可用的封面图"));
    }
    encode_cover_jpeg(&img, dest)
}

fn extract_first_page(source: &Path, cfg: &AppConfig) -> AppResult<(String, PathBuf)> {
    if source.is_dir() {
        let v = archive::validate_source(source, cfg)?;
        let name = v
            .page_names
            .first()
            .cloned()
            .ok_or_else(|| AppError::unsupported("文件夹中没有图片"))?;
        let p = source.join(&name);
        if p.is_file() {
            return Ok((name, p));
        }
    }
    crate::reader::resolve_source_page(source, 0, cfg).map(|f| (f.name, PathBuf::from(f.path)))
}

fn write_cover_jpeg(src: &Path, dest: &Path) -> AppResult<()> {
    encode_cover_jpeg(&image_io::load_image(src)?, dest)
}

fn encode_cover_jpeg(img: &image::DynamicImage, dest: &Path) -> AppResult<()> {
    // Lanczos3 keeps line art / text sharper than the default triangle filter.
    let thumb = comic_engines::resize_dynamic_lanczos3(img, COVER_MAX_SIDE, COVER_MAX_SIDE);
    let rgb = thumb.to_rgb8();
    if let Some(parent) = dest.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let mut file = File::create(dest)?;
    let mut enc = image::codecs::jpeg::JpegEncoder::new_with_quality(&mut file, COVER_JPEG_QUALITY);
    enc.encode(
        rgb.as_raw(),
        rgb.width(),
        rgb.height(),
        image::ExtendedColorType::Rgb8,
    )
    .map_err(|e| {
        AppError::new(crate::error::ErrorCode::DecodeFail, "封面编码失败")
            .with_detail(e.to_string())
    })?;
    let _ = file.flush();
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use zip::write::SimpleFileOptions;
    use zip::ZipWriter;

    fn cfg_tmp(dir: &Path) -> AppConfig {
        let c = AppConfig {
            work_root: dir.join("work"),
            ..Default::default()
        };
        c.ensure_dirs().unwrap();
        c
    }

    fn write_tiny_png(path: &Path) {
        let mut img: image::ImageBuffer<image::Rgb<u8>, Vec<u8>> = image::ImageBuffer::new(32, 48);
        for (x, y, pixel) in img.enumerate_pixels_mut() {
            *pixel = image::Rgb([
                (x * 7 + 20) as u8,
                (y * 5 + 40) as u8,
                (x * 3 + y * 4) as u8,
            ]);
        }
        image::DynamicImage::ImageRgb8(img).save(path).unwrap();
    }

    #[test]
    fn collection_groups_entries_without_moving_files() {
        let tmp = tempfile::tempdir().unwrap();
        let cfg = cfg_tmp(tmp.path());
        let a = tmp.path().join("a");
        let b = tmp.path().join("b");
        std::fs::create_dir_all(&a).unwrap();
        std::fs::create_dir_all(&b).unwrap();
        write_tiny_png(&a.join("001.png"));
        write_tiny_png(&b.join("001.png"));
        let mut store = LibraryStore::open(&cfg).unwrap();
        let ea = store.upsert_path(&a, &cfg).unwrap();
        let eb = store.upsert_path(&b, &cfg).unwrap();
        let col = store
            .create_collection("一部", &[eb.id.clone(), ea.id.clone()])
            .unwrap();
        assert_eq!(col.entry_ids, vec![eb.id.clone(), ea.id.clone()]);
        store
            .add_to_collection(&col.id, std::slice::from_ref(&ea.id))
            .unwrap();
        let again = LibraryStore::open(&cfg).unwrap();
        assert_eq!(again.collections.len(), 1);
        assert_eq!(again.collections[0].entry_ids.len(), 2);
        assert!(a.join("001.png").is_file());
        store.remove(&ea.id).unwrap();
        let left = LibraryStore::open(&cfg).unwrap();
        assert_eq!(left.collections[0].entry_ids, vec![eb.id]);
    }

    #[test]
    fn collection_set_cover_and_set_order_validate_and_preserve_members() {
        let tmp = tempfile::tempdir().unwrap();
        let cfg = cfg_tmp(tmp.path());
        let a = tmp.path().join("vol_1");
        let b = tmp.path().join("vol_2");
        let c = tmp.path().join("vol_3");
        for dir in [&a, &b, &c] {
            std::fs::create_dir_all(dir).unwrap();
            write_tiny_png(&dir.join("001.png"));
        }
        let mut store = LibraryStore::open(&cfg).unwrap();
        let ea = store.upsert_path(&a, &cfg).unwrap();
        let eb = store.upsert_path(&b, &cfg).unwrap();
        let ec = store.upsert_path(&c, &cfg).unwrap();
        let col = store
            .create_collection("系列", &[ec.id.clone(), ea.id.clone(), eb.id.clone()])
            .unwrap();

        // Reject cover outside collection
        assert!(store
            .set_collection_cover(&col.id, Some("missing"))
            .is_err());

        // Set valid cover and persist
        store.set_collection_cover(&col.id, Some(&eb.id)).unwrap();
        let reloaded = LibraryStore::open(&cfg).unwrap();
        assert_eq!(
            reloaded.collections[0].cover_entry_id.as_deref(),
            Some(eb.id.as_str())
        );

        // Clear cover
        store.set_collection_cover(&col.id, None).unwrap();
        assert_eq!(store.collections[0].cover_entry_id, None);

        // Partial order with duplicate & foreign id must preserve all existing members
        store
            .set_collection_order(
                &col.id,
                &[
                    eb.id.clone(),
                    "foreign".to_string(),
                    eb.id.clone(),
                    ea.id.clone(),
                ],
            )
            .unwrap();
        let ordered = LibraryStore::open(&cfg).unwrap();
        assert_eq!(
            ordered.collections[0].entry_ids,
            vec![eb.id.clone(), ea.id.clone(), ec.id.clone()]
        );
    }

    fn write_solid_png(path: &Path, color: [u8; 3]) {
        let img: image::ImageBuffer<image::Rgb<u8>, Vec<u8>> =
            image::ImageBuffer::from_pixel(24, 36, image::Rgb(color));
        image::DynamicImage::ImageRgb8(img).save(path).unwrap();
    }

    fn write_cbz(path: &Path, name: &str, bytes: &[u8]) {
        let f = File::create(path).unwrap();
        let mut w = ZipWriter::new(f);
        w.start_file(name, SimpleFileOptions::default()).unwrap();
        w.write_all(bytes).unwrap();
        w.finish().unwrap();
    }

    #[test]
    fn reimport_refreshes_stale_page_count() {
        let tmp = tempfile::tempdir().unwrap();
        let cfg = cfg_tmp(tmp.path());
        let folder = tmp.path().join("book");
        std::fs::create_dir_all(&folder).unwrap();
        std::fs::write(folder.join("001.png"), b"x").unwrap();
        let mut store = LibraryStore::open(&cfg).unwrap();
        let first = store.upsert_path(&folder, &cfg).unwrap();
        assert_eq!(first.page_count, 1);
        let pos = store.entries.iter().position(|e| e.id == first.id).unwrap();
        store.entries[pos].page_count = 99;
        store.save().unwrap();
        let r = store.import_paths(&[folder], &cfg).unwrap();
        assert_eq!(r.added, 0);
        assert_eq!(r.existed, 1);
        assert_eq!(r.updated, 1);
        assert!(r.message.contains("刷新"));
        assert_eq!(store.list()[0].page_count, 1);
    }

    #[test]
    fn refresh_keeps_existing_cover_path() {
        let tmp = tempfile::tempdir().unwrap();
        let cfg = cfg_tmp(tmp.path());
        let folder = tmp.path().join("book");
        std::fs::create_dir_all(&folder).unwrap();
        write_tiny_png(&folder.join("001.png"));
        let mut store = LibraryStore::open(&cfg).unwrap();
        let e = store.upsert_path(&folder, &cfg).unwrap();
        let old = e.cover_path.clone().unwrap();
        // 假装封面仍在旧版路径（v3），不要为了对齐新 tag 去重抽
        store.entries[0].cover_path = Some(old.clone());
        store.refresh_covers(&cfg);
        assert_eq!(store.list()[0].cover_path.as_deref(), Some(old.as_str()));
    }

    #[test]
    fn refresh_covers_uses_stat_without_rewriting() {
        let tmp = tempfile::tempdir().unwrap();
        let cfg = cfg_tmp(tmp.path());
        let folder = tmp.path().join("book");
        std::fs::create_dir_all(&folder).unwrap();
        write_tiny_png(&folder.join("001.png"));
        let mut store = LibraryStore::open(&cfg).unwrap();
        let e = store.upsert_path(&folder, &cfg).unwrap();
        assert!(e.cover_len.is_some() && e.cover_mtime.is_some());
        let dest = PathBuf::from(e.cover_path.as_ref().unwrap());
        let meta = dest.metadata().unwrap();
        store.refresh_covers(&cfg);
        let after = &store.list()[0];
        assert_eq!(after.cover_path.as_deref(), e.cover_path.as_deref());
        assert_eq!(after.cover_len, Some(meta.len()));
    }

    #[test]
    fn refresh_replaces_invalid_cover() {
        let tmp = tempfile::tempdir().unwrap();
        let cfg = cfg_tmp(tmp.path());
        let folder = tmp.path().join("book");
        std::fs::create_dir_all(&folder).unwrap();
        write_tiny_png(&folder.join("001.png"));
        let mut store = LibraryStore::open(&cfg).unwrap();
        let e = store.upsert_path(&folder, &cfg).unwrap();
        let dest = PathBuf::from(e.cover_path.as_ref().unwrap());
        assert!(cover_looks_real(&dest));
        std::fs::write(&dest, [0x00, 0x05, 0x16, 0x07, 0, 0, 0, 0]).unwrap();
        assert!(!cover_looks_real(&dest));
        store.refresh_covers(&cfg);
        let cover = PathBuf::from(store.list()[0].cover_path.as_ref().unwrap());
        assert!(cover_looks_real(&cover));
    }

    #[test]
    fn upsert_same_path_once() {
        let tmp = tempfile::tempdir().unwrap();
        let cfg = cfg_tmp(tmp.path());
        let folder = tmp.path().join("book");
        std::fs::create_dir_all(&folder).unwrap();
        std::fs::write(folder.join("001.jpg"), b"x").unwrap();
        let mut store = LibraryStore::open(&cfg).unwrap();
        let a = store.upsert_path(&folder, &cfg).unwrap();
        let b = store.upsert_path(&folder, &cfg).unwrap();
        assert_eq!(a.id, b.id);
        assert_eq!(store.list().len(), 1);
        assert!(PathBuf::from(&a.path).exists());
        assert!(folder.is_dir());
    }

    #[test]
    fn remove_does_not_delete_source() {
        let tmp = tempfile::tempdir().unwrap();
        let cfg = cfg_tmp(tmp.path());
        let folder = tmp.path().join("keep");
        std::fs::create_dir_all(&folder).unwrap();
        std::fs::write(folder.join("001.png"), b"x").unwrap();
        let mut store = LibraryStore::open(&cfg).unwrap();
        let e = store.upsert_path(&folder, &cfg).unwrap();
        assert!(store.remove(&e.id).unwrap());
        assert!(folder.join("001.png").is_file());
        assert!(store.list().is_empty());
    }

    #[test]
    fn scan_finds_cbz_and_skips_enhance_output() {
        let tmp = tempfile::tempdir().unwrap();
        let cfg = cfg_tmp(tmp.path());
        let root = tmp.path().join("comics");
        std::fs::create_dir_all(root.join("vol2")).unwrap();
        write_cbz(&root.join("one.cbz"), "001.jpg", b"aa");
        write_cbz(&root.join("one_x2.cbz"), "001.jpg", b"bb");
        write_cbz(&root.join("vol2").join("two.cbz"), "001.jpg", b"cc");
        let (found, truncated) = discover_comics(&root);
        assert!(!truncated);
        let names: Vec<_> = found
            .iter()
            .filter_map(|p| p.file_name().map(|s| s.to_string_lossy().into_owned()))
            .collect();
        assert!(names.iter().any(|n| n == "one.cbz"));
        assert!(names.iter().any(|n| n == "two.cbz"));
        assert!(!names.iter().any(|n| n.contains("_x2")));
        let mut store = LibraryStore::open(&cfg).unwrap();
        let preview = store.preview_scan(&root).unwrap();
        assert_eq!(preview.candidates.len(), 2);
        assert!(preview.candidates.iter().all(|c| !c.already_in_library));
        let only_one = vec![PathBuf::from(&preview.candidates[0].path)];
        let r = store.import_paths(&only_one, &cfg).unwrap();
        assert_eq!(r.added, 1);
        assert_eq!(store.list().len(), 1);
        let rest: Vec<_> = preview
            .candidates
            .iter()
            .map(|c| PathBuf::from(&c.path))
            .collect();
        let r2 = store.import_paths(&rest, &cfg).unwrap();
        assert_eq!(r2.added, 1);
        assert_eq!(r2.existed, 1);
        assert_eq!(store.list().len(), 2);
    }

    #[test]
    fn preview_scan_rejects_system_root() {
        let tmp = tempfile::tempdir().unwrap();
        let cfg = cfg_tmp(tmp.path());
        let store = LibraryStore::open(&cfg).unwrap();
        assert!(store.preview_scan(Path::new("/")).is_err());
        assert!(store.preview_scan(Path::new("/System")).is_err());
    }

    #[test]
    fn cover_uses_second_page_when_first_is_solid() {
        let tmp = tempfile::tempdir().unwrap();
        let cfg = cfg_tmp(tmp.path());
        let folder = tmp.path().join("webtoon-pack");
        std::fs::create_dir_all(&folder).unwrap();
        write_solid_png(&folder.join("001.png"), [40, 110, 170]);
        write_tiny_png(&folder.join("002.png"));
        let mut store = LibraryStore::open(&cfg).unwrap();
        let e = store.upsert_path(&folder, &cfg).unwrap();
        let cover = PathBuf::from(e.cover_path.expect("cover"));
        let img = image_io::load_image(&cover).unwrap();
        assert!(cover::cover_image_usable(&img));
    }

    #[test]
    fn cover_prefers_named_cover_file() {
        let tmp = tempfile::tempdir().unwrap();
        let cfg = cfg_tmp(tmp.path());
        let folder = tmp.path().join("manga");
        std::fs::create_dir_all(&folder).unwrap();
        write_tiny_png(&folder.join("001.png"));
        write_tiny_png(&folder.join("封面.png"));
        let mut store = LibraryStore::open(&cfg).unwrap();
        let e = store.upsert_path(&folder, &cfg).unwrap();
        assert!(e.cover_path.is_some());
        assert!(cover::is_explicit_cover_name("封面.png"));
    }

    #[test]
    fn reconcile_completed_job_keeps_output_readable() {
        let tmp = tempfile::tempdir().unwrap();
        let cfg = cfg_tmp(tmp.path());
        let folder = tmp.path().join("book");
        std::fs::create_dir_all(&folder).unwrap();
        std::fs::write(folder.join("001.png"), b"x").unwrap();
        let out = tmp.path().join("book_x2.cbz");
        std::fs::write(&out, b"cbz").unwrap();
        let mut store = LibraryStore::open(&cfg).unwrap();
        let entry = store.upsert_path(&folder, &cfg).unwrap();
        let mut manifest = crate::job::JobManifest::new(
            folder.clone(),
            crate::job::EnhanceOptions::default(),
            crate::job::OutputOptions::default(),
            cfg.jobs_dir(),
        );
        manifest.state = crate::job::JobState::Completed;
        manifest.output_path = Some(out.clone());
        manifest.workdir = cfg.jobs_dir().join(&manifest.job_id);
        manifest.save().unwrap();
        store
            .attach_job(&folder, &manifest.job_id, "running", None)
            .unwrap();
        store.reconcile_jobs(&cfg.jobs_dir()).unwrap();
        let listed = store.list();
        let got = listed.iter().find(|e| e.id == entry.id).unwrap();
        assert_eq!(got.enhance_state, "completed");
        assert_eq!(got.output_path.as_deref(), Some(out.to_str().unwrap()));

        // 重跑只把状态改成进行中，不能把还能看的成品清掉。
        store
            .attach_job(&folder, "job-rerun", "running", None)
            .unwrap();
        let again = store.list();
        let got = again.iter().find(|e| e.id == entry.id).unwrap();
        assert_eq!(got.enhance_state, "running");
        assert_eq!(got.output_path.as_deref(), Some(out.to_str().unwrap()));

        // 成品文件没了就不要再显示成已增强。
        std::fs::remove_file(&out).unwrap();
        store.reconcile_jobs(&cfg.jobs_dir()).unwrap();
        let cleared = store.list();
        let got = cleared.iter().find(|e| e.id == entry.id).unwrap();
        assert!(got.output_path.is_none());
    }

    #[test]
    fn import_paths_parallel_batch_persists_once() {
        let tmp = tempfile::tempdir().unwrap();
        let cfg = cfg_tmp(tmp.path());
        let mut batch = Vec::new();
        for i in 0..4u32 {
            let folder = tmp.path().join(format!("comic_{i}"));
            std::fs::create_dir_all(&folder).unwrap();
            let img = image::DynamicImage::new_rgb8(64, 64);
            img.save_with_format(folder.join("001.png"), image::ImageFormat::Png)
                .unwrap();
            batch.push(folder);
        }
        let mut store = LibraryStore::open(&cfg).unwrap();
        let res = store.import_paths(&batch, &cfg).unwrap();
        assert_eq!(res.added, 4);
        assert_eq!(res.failed, 0);
        assert_eq!(store.entries().len(), 4);
        for e in store.entries() {
            assert_eq!(e.page_count, 1);
            assert!(e
                .cover_path
                .as_deref()
                .is_some_and(|p| Path::new(p).is_file()));
        }
        let reopened = LibraryStore::open(&cfg).unwrap();
        assert_eq!(reopened.entries().len(), 4);
    }

    #[test]
    fn corrupt_library_json_errors_and_creates_backup_without_overwriting() {
        let tmp = tempfile::tempdir().unwrap();
        let cfg = cfg_tmp(tmp.path());
        std::fs::create_dir_all(cfg.library_path().parent().unwrap()).unwrap();
        let raw_corrupt = "{ invalid json !!!";
        std::fs::write(cfg.library_path(), raw_corrupt).unwrap();

        let err = LibraryStore::open(&cfg).unwrap_err();
        assert!(err.message.contains("书库索引文件损坏"));
        assert_eq!(
            std::fs::read_to_string(cfg.library_path()).unwrap(),
            raw_corrupt
        );

        let lib_path = cfg.library_path();
        let parent = lib_path.parent().unwrap();
        let backups: Vec<_> = std::fs::read_dir(parent)
            .unwrap()
            .filter_map(|e| e.ok())
            .filter(|e| {
                let name = e.file_name().to_string_lossy().into_owned();
                name.starts_with("library.json.corrupt-") && name.ends_with(".bak")
            })
            .collect();
        assert_eq!(backups.len(), 1);
        assert_eq!(
            std::fs::read_to_string(backups[0].path()).unwrap(),
            raw_corrupt
        );
    }

    #[test]
    fn import_and_reimport_do_not_overwrite_last_opened_at() {
        let tmp = tempfile::tempdir().unwrap();
        let cfg = cfg_tmp(tmp.path());
        let book_a = tmp.path().join("book_a");
        let book_b = tmp.path().join("book_b");
        std::fs::create_dir_all(&book_a).unwrap();
        std::fs::create_dir_all(&book_b).unwrap();
        write_tiny_png(&book_a.join("001.png"));
        write_tiny_png(&book_b.join("001.png"));

        let mut store = LibraryStore::open(&cfg).unwrap();
        let entry_a = store.upsert_path(&book_a, &cfg).unwrap();
        assert!(entry_a.last_opened_at.is_none());

        store.touch(&book_a, Some(1)).unwrap();
        let opened_stamp = store
            .entries()
            .iter()
            .find(|e| e.id == entry_a.id)
            .unwrap()
            .last_opened_at
            .expect("touch should set last_opened_at");

        // 批量导入未读新书 B + 重复导入已读 A
        let res = store
            .import_paths(&[book_a.clone(), book_b.clone()], &cfg)
            .unwrap();
        assert_eq!(res.added, 1);
        assert_eq!(res.existed, 1);

        // 单独重新 upsert A 也不得改写其已有的 last_opened_at
        let _ = store.upsert_path(&book_a, &cfg).unwrap();

        let listed = store.list();
        assert_eq!(listed[0].id, entry_a.id);
        assert_eq!(listed[0].last_opened_at, Some(opened_stamp));
        assert!(listed[1].last_opened_at.is_none());
    }

    #[test]
    fn two_phase_library_refresh_syncs_missing_jobs_and_covers_without_lock() {
        let tmp = tempfile::tempdir().unwrap();
        let cfg = cfg_tmp(tmp.path());
        let book = tmp.path().join("book_refresh");
        std::fs::create_dir_all(&book).unwrap();
        write_tiny_png(&book.join("001.png"));

        let mut store = LibraryStore::open(&cfg).unwrap();
        let entry = store.upsert_path(&book, &cfg).unwrap();
        let missing_out = tmp.path().join("gone.cbz");
        std::fs::write(&missing_out, b"x").unwrap();
        store
            .attach_job(
                &book,
                "job-x",
                "completed",
                Some(missing_out.to_str().unwrap()),
            )
            .unwrap();
        std::fs::remove_file(&missing_out).unwrap();
        if let Some(cover) = &entry.cover_path {
            let _ = std::fs::remove_file(cover);
        }

        let (snap, cover_dir) = store.snapshot_for_refresh();
        let patches = compute_library_refresh(&snap, &cover_dir, &cfg.jobs_dir(), &cfg);
        assert!(!patches.is_empty());
        assert!(store.apply_refresh_patches(patches).unwrap());

        let updated = store.entries().iter().find(|e| e.id == entry.id).unwrap();
        assert!(updated.output_path.is_none());
        assert_eq!(updated.enhance_state, "none");
        assert!(updated
            .cover_path
            .as_deref()
            .is_some_and(|p| Path::new(p).is_file()));
    }

    #[test]
    fn corrupt_library_json_recovers_from_valid_bak_and_keeps_corrupt_backup() {
        let tmp = tempfile::tempdir().unwrap();
        let cfg = cfg_tmp(tmp.path());
        let book = tmp.path().join("book_bak");
        std::fs::create_dir_all(&book).unwrap();
        write_tiny_png(&book.join("001.png"));

        {
            let mut store = LibraryStore::open(&cfg).unwrap();
            let _ = store.upsert_path(&book, &cfg).unwrap();
            // 第二次 save 产生 library.json.bak
            store.save().unwrap();
        }
        assert!(cfg.library_path().with_extension("json.bak").is_file());

        // 破坏主文件 library.json
        let raw_corrupt = "{ broken primary json";
        std::fs::write(cfg.library_path(), raw_corrupt).unwrap();

        let recovered = LibraryStore::open(&cfg).unwrap();
        assert_eq!(recovered.entries().len(), 1);
        assert_eq!(recovered.entries()[0].title, "book_bak");

        let lib_path = cfg.library_path();
        let parent = lib_path.parent().unwrap();
        let corrupt_baks: Vec<_> = std::fs::read_dir(parent)
            .unwrap()
            .filter_map(|e| e.ok())
            .filter(|e| {
                let name = e.file_name().to_string_lossy().into_owned();
                name.starts_with("library.json.corrupt-") && name.ends_with(".bak")
            })
            .collect();
        assert_eq!(corrupt_baks.len(), 1);
        assert_eq!(
            std::fs::read_to_string(corrupt_baks[0].path()).unwrap(),
            raw_corrupt
        );
    }

    #[test]
    fn corrupt_library_json_and_corrupt_bak_errors_without_overwriting() {
        let tmp = tempfile::tempdir().unwrap();
        let cfg = cfg_tmp(tmp.path());
        std::fs::create_dir_all(cfg.library_path().parent().unwrap()).unwrap();
        std::fs::write(cfg.library_path(), "{ bad primary").unwrap();
        std::fs::write(cfg.library_path().with_extension("json.bak"), "{ bad bak").unwrap();

        let err = LibraryStore::open(&cfg).unwrap_err();
        assert!(err.message.contains("书库索引文件损坏"));
        assert_eq!(
            std::fs::read_to_string(cfg.library_path()).unwrap(),
            "{ bad primary"
        );
    }

    #[test]
    fn looks_like_enhance_output_checks_stem_suffix_only() {
        assert!(looks_like_enhance_output("one_x2.cbz"));
        assert!(looks_like_enhance_output("book_x4 (2).cbz"));
        assert!(looks_like_enhance_output("book_x3"));
        assert!(looks_like_enhance_output("TITLE_X1.ZIP"));
        assert!(!looks_like_enhance_output("vol_x2_raw.cbz"));
        assert!(!looks_like_enhance_output("series_x2_special.zip"));
        assert!(!looks_like_enhance_output("one_x5.cbz"));
        assert!(!looks_like_enhance_output("normal.cbz"));
    }

    #[test]
    fn cover_failure_backoff_skips_and_resets_on_mtime_change() {
        let tmp = tempfile::tempdir().unwrap();
        let src = tmp.path().join("broken.cbz");
        std::fs::write(&src, b"not-a-zip").unwrap();
        let path_str = src.to_string_lossy().into_owned();

        clear_cover_failure(&path_str);
        assert!(!should_skip_cover_retry(&path_str));

        record_cover_failure(&path_str);
        assert!(should_skip_cover_retry(&path_str));

        // 模拟源文件更新（mtime 变化）后应立即允许重试
        if let Ok(mut map) = COVER_FAIL_BACKOFF.lock() {
            if let Some(entry) = map.get_mut(&path_str) {
                entry.0 = Some(SystemTime::UNIX_EPOCH);
            }
        }
        assert!(!should_skip_cover_retry(&path_str));

        clear_cover_failure(&path_str);
    }

    #[test]
    fn detect_offline_reason_distinguishes_unmounted_volumes() {
        let tmp = tempfile::tempdir().unwrap();
        let existing = tmp.path().join("present.cbz");
        std::fs::write(&existing, b"x").unwrap();
        assert_eq!(detect_offline_reason(&existing), None);

        let missing_local = tmp.path().join("missing.cbz");
        assert_eq!(detect_offline_reason(&missing_local), None);

        let unmounted = Path::new("/Volumes/__purecomic_nonexistent_volume__/Comics/book.cbz");
        assert_eq!(
            detect_offline_reason(unmounted).as_deref(),
            Some("volume_unmounted")
        );

        let mount_root_only = Path::new("/Volumes/__purecomic_nonexistent_volume__");
        assert_eq!(detect_offline_reason(mount_root_only), None);
    }

    #[test]
    fn set_entry_meta_normalizes_tags_and_persists() {
        let tmp = tempfile::tempdir().unwrap();
        let cfg = cfg_tmp(tmp.path());
        let folder = tmp.path().join("meta_book");
        std::fs::create_dir_all(&folder).unwrap();
        write_tiny_png(&folder.join("001.png"));

        let mut store = LibraryStore::open(&cfg).unwrap();
        let entry = store.upsert_path(&folder, &cfg).unwrap();
        assert!(!entry.starred);
        assert!(entry.tags.is_empty());

        let mut raw_tags = vec![
            "  Sci-Fi  ".to_string(),
            "".to_string(),
            "   ".to_string(),
            "sci-fi".to_string(),
            "x".repeat(40),
        ];
        for i in 0..25 {
            raw_tags.push(format!("tag-{i}"));
        }

        store
            .set_entry_meta(&entry.id, Some(true), Some(raw_tags))
            .unwrap();

        let reloaded = LibraryStore::open(&cfg).unwrap();
        let got = reloaded
            .entries()
            .iter()
            .find(|e| e.id == entry.id)
            .unwrap();
        assert!(got.starred);
        assert_eq!(got.tags.len(), 20);
        assert_eq!(got.tags[0], "Sci-Fi");
        assert_eq!(got.tags[1].chars().count(), 32);
        assert_eq!(got.tags[2], "tag-0");

        // Updating only starred preserves existing tags.
        store.set_entry_meta(&entry.id, Some(false), None).unwrap();
        let after = LibraryStore::open(&cfg).unwrap();
        let got2 = after.entries().iter().find(|e| e.id == entry.id).unwrap();
        assert!(!got2.starred);
        assert_eq!(got2.tags.len(), 20);

        // Missing entry returns error.
        assert!(store
            .set_entry_meta("no-such-id", Some(true), None)
            .is_err());
    }

    #[test]
    fn add_read_time_ignores_zero_clamps_and_persists() {
        let tmp = tempfile::tempdir().unwrap();
        let cfg = cfg_tmp(tmp.path());
        let folder = tmp.path().join("time_book");
        std::fs::create_dir_all(&folder).unwrap();
        write_tiny_png(&folder.join("001.png"));

        let mut store = LibraryStore::open(&cfg).unwrap();
        let entry = store.upsert_path(&folder, &cfg).unwrap();
        assert_eq!(entry.read_seconds, 0);

        store.add_read_time(&entry.path, 0).unwrap();
        store.add_read_time(&entry.path, 120).unwrap();
        // Single add clamped to 86_400s.
        store.add_read_time(&entry.path, 200_000).unwrap();

        let reloaded = LibraryStore::open(&cfg).unwrap();
        let got = reloaded
            .entries()
            .iter()
            .find(|e| e.id == entry.id)
            .unwrap();
        assert_eq!(got.read_seconds, 86_520);

        // Canonical/raw path match still works.
        store.add_read_time(folder.to_str().unwrap(), 30).unwrap();
        let after = LibraryStore::open(&cfg).unwrap();
        let got2 = after.entries().iter().find(|e| e.id == entry.id).unwrap();
        assert_eq!(got2.read_seconds, 86_550);

        // Saturating add does not overflow.
        store.entries[0].read_seconds = u64::MAX - 10;
        store.add_read_time(&entry.path, 50).unwrap();
        assert_eq!(store.entries[0].read_seconds, u64::MAX);
    }
}
