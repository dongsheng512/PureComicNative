use super::Scheduler;
use crate::error::{AppError, AppResult};
use std::path::PathBuf;
use tracing::warn;

impl Scheduler {
    pub fn list_library(&self) -> AppResult<crate::library::LibraryIndex> {
        let mut lib = self
            .library
            .lock()
            .map_err(|_| AppError::internal("书库锁失败"))?;
        if let Err(e) = lib.reconcile_jobs(&self.cfg.jobs_dir()) {
            warn!(error = %e, "书库增强结果同步失败");
        }
        lib.refresh_covers(&self.cfg);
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

    pub fn add_library_path(&self, path: &str) -> AppResult<crate::library::LibraryEntry> {
        let mut lib = self
            .library
            .lock()
            .map_err(|_| AppError::internal("书库锁失败"))?;
        lib.upsert_path(PathBuf::from(path).as_path(), &self.cfg)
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
        let lib = self
            .library
            .lock()
            .map_err(|_| AppError::internal("书库锁失败"))?;
        lib.preview_scan(PathBuf::from(root).as_path())
    }

    pub fn import_library_paths(
        &self,
        paths: &[String],
    ) -> AppResult<crate::library::LibraryScanResult> {
        let mut lib = self
            .library
            .lock()
            .map_err(|_| AppError::internal("书库锁失败"))?;
        let bufs: Vec<PathBuf> = paths.iter().map(PathBuf::from).collect();
        lib.import_paths(&bufs, &self.cfg)
    }

    pub fn touch_library(&self, path: &str, page: Option<u32>) -> AppResult<()> {
        let mut lib = self
            .library
            .lock()
            .map_err(|_| AppError::internal("书库锁失败"))?;
        lib.touch(PathBuf::from(path).as_path(), page)
    }
}
