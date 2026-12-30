use super::Scheduler;
use crate::error::{AppError, AppResult};
use std::path::PathBuf;
use tracing::warn;

impl Scheduler {
    pub fn list_library(&self) -> AppResult<crate::library::LibraryIndex> {
        let (entries, cover_dir) = {
            let lib = self
                .library
                .lock()
                .map_err(|_| AppError::internal("书库锁失败"))?;
            lib.snapshot_for_refresh()
        };

        let patches = crate::library::compute_library_refresh(
            &entries,
            &cover_dir,
            &self.cfg.jobs_dir(),
            &self.cfg,
        );

        let mut lib = self
            .library
            .lock()
            .map_err(|_| AppError::internal("书库锁失败"))?;
        if !patches.is_empty() {
            if let Err(e) = lib.apply_refresh_patches(patches) {
                warn!(error = %e, "书库刷新状态落盘失败");
            }
        }
        Ok(lib.list_index())
    }

    pub fn create_library_collection(
        &self,
        title: &str,
        entry_ids: &[String],
    ) -> AppResult<crate::library::LibraryCollection> {
        let mut lib = self
            .library
            .lock()
            .map_err(|_| AppError::internal("书库锁失败"))?;
        lib.create_collection(title, entry_ids)
    }

    pub fn add_library_collection_entries(&self, id: &str, entry_ids: &[String]) -> AppResult<()> {
        let mut lib = self
            .library
            .lock()
            .map_err(|_| AppError::internal("书库锁失败"))?;
        lib.add_to_collection(id, entry_ids)
    }

    pub fn remove_library_collection_entry(&self, id: &str, entry_id: &str) -> AppResult<()> {
        let mut lib = self
            .library
            .lock()
            .map_err(|_| AppError::internal("书库锁失败"))?;
        lib.remove_from_collection(id, entry_id)
    }

    pub fn move_library_collection_entry(
        &self,
        id: &str,
        entry_id: &str,
        delta: i32,
    ) -> AppResult<()> {
        let mut lib = self
            .library
            .lock()
            .map_err(|_| AppError::internal("书库锁失败"))?;
        lib.move_in_collection(id, entry_id, delta)
    }

    pub fn rename_library_collection(&self, id: &str, title: &str) -> AppResult<()> {
        let mut lib = self
            .library
            .lock()
            .map_err(|_| AppError::internal("书库锁失败"))?;
        lib.rename_collection(id, title)
    }

    pub fn dissolve_library_collection(&self, id: &str) -> AppResult<()> {
        let mut lib = self
            .library
            .lock()
            .map_err(|_| AppError::internal("书库锁失败"))?;
        lib.dissolve_collection(id)
    }

    pub fn set_library_collection_cover(&self, id: &str, entry_id: Option<&str>) -> AppResult<()> {
        let mut lib = self
            .library
            .lock()
            .map_err(|_| AppError::internal("书库锁失败"))?;
        lib.set_collection_cover(id, entry_id)
    }

    pub fn set_library_collection_order(&self, id: &str, entry_ids: &[String]) -> AppResult<()> {
        let mut lib = self
            .library
            .lock()
            .map_err(|_| AppError::internal("书库锁失败"))?;
        lib.set_collection_order(id, entry_ids)
    }

    pub fn add_library_path(&self, path: &str) -> AppResult<crate::library::LibraryEntry> {
        let raw = PathBuf::from(path);
        let (abs, id) = crate::library::prepare_upsert_meta(&raw)?;
        let (cover_dir, existing) = {
            let lib = self
                .library
                .lock()
                .map_err(|_| AppError::internal("书库锁失败"))?;
            lib.snapshot_matching_entry(&abs, &id)
        };
        let outcome =
            crate::library::compute_upsert_outcome(&abs, id, existing, &cover_dir, &self.cfg)?;
        let mut lib = self
            .library
            .lock()
            .map_err(|_| AppError::internal("书库锁失败"))?;
        lib.apply_upsert_outcome(outcome)
    }

    pub fn remove_library_entry(&self, id: &str) -> AppResult<()> {
        let mut lib = self
            .library
            .lock()
            .map_err(|_| AppError::internal("书库锁失败"))?;
        if lib.remove(id)? {
            Ok(())
        } else {
            Err(AppError::not_found("书库中没有这条记录"))
        }
    }

    pub fn preview_library_scan(
        &self,
        root: &str,
    ) -> AppResult<crate::library::LibraryScanPreview> {
        let root_buf = PathBuf::from(root);
        let scan = crate::library::discover_scan_candidates(&root_buf)?;
        let lib = self
            .library
            .lock()
            .map_err(|_| AppError::internal("书库锁失败"))?;
        Ok(lib.mark_existing_candidates(scan))
    }

    pub fn import_library_paths(
        &self,
        paths: &[String],
    ) -> AppResult<crate::library::LibraryScanResult> {
        let bufs: Vec<PathBuf> = paths.iter().map(PathBuf::from).collect();
        let metas = crate::library::prepare_import_metas(&bufs)?;
        let (cover_dir, tasks) = {
            let lib = self
                .library
                .lock()
                .map_err(|_| AppError::internal("书库锁失败"))?;
            lib.snapshot_import_tasks(metas)
        };
        let outcomes = crate::library::compute_import_outcomes(tasks, &cover_dir, &self.cfg);
        let mut lib = self
            .library
            .lock()
            .map_err(|_| AppError::internal("书库锁失败"))?;
        lib.apply_import_outcomes(outcomes)
    }

    pub fn touch_library(&self, path: &str, page: Option<u32>) -> AppResult<()> {
        let mut lib = self
            .library
            .lock()
            .map_err(|_| AppError::internal("书库锁失败"))?;
        lib.touch(PathBuf::from(path).as_path(), page)
    }

    pub fn set_library_entry_meta(
        &self,
        id: &str,
        starred: Option<bool>,
        tags: Option<Vec<String>>,
    ) -> AppResult<()> {
        let mut lib = self
            .library
            .lock()
            .map_err(|_| AppError::internal("书库锁失败"))?;
        lib.set_entry_meta(id, starred, tags)
    }

    pub fn add_library_read_time(&self, path: &str, seconds: u64) -> AppResult<()> {
        let mut lib = self
            .library
            .lock()
            .map_err(|_| AppError::internal("书库锁失败"))?;
        lib.add_read_time(path, seconds)
    }
}
