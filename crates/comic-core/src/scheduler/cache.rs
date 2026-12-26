use super::{blocking_cache_op, dir_total_bytes, Scheduler};
use crate::error::{AppError, AppResult};
use std::path::PathBuf;

impl Scheduler {
    pub async fn cache_overview(&self) -> AppResult<crate::cache::CacheOverview> {
        let ctx = self.cache_context().await;
        let cfg = self.cfg.clone();
        tokio::task::spawn_blocking(move || crate::cache::collect_overview(&cfg, &ctx))
            .await
            .map_err(|e| AppError::internal(format!("缓存统计 join: {e}")))
    }

    /// 清理一个缓存组。每个组的"在途保护"不一样，这里逐个分派。
    pub async fn clear_cache_group(
        &self,
        id: crate::cache::CacheGroupId,
    ) -> AppResult<crate::cache::CacheClearResult> {
        use crate::cache::CacheGroupId as G;

        // jobs 必须走 clear_finished_jobs：它有 gc 锁、活跃保护、以及
        // "置 abandoned 标志防目录复活"这一整套。绝不在这里自己 remove_dir_all。
        if id == G::Jobs {
            let jobs_dir = self.cfg.jobs_dir();
            let before_dir = jobs_dir.clone();
            let before = tokio::task::spawn_blocking(move || dir_total_bytes(&before_dir))
                .await
                .map_err(|e| AppError::internal(format!("统计任务目录 join: {e}")))?;
            let removed = self.clear_finished_jobs().await?;
            let after = tokio::task::spawn_blocking(move || dir_total_bytes(&jobs_dir))
                .await
                .map_err(|e| AppError::internal(format!("统计任务目录 join: {e}")))?;
            return Ok(crate::cache::CacheClearResult {
                removed,
                bytes_freed: before.saturating_sub(after),
            });
        }

        let _enhance = if id == G::ReaderEnhance {
            Some(self.pause_reader_enhance(None).await?)
        } else {
            None
        };
        let ctx = self.cache_context().await;
        let cfg = self.cfg.clone();
        let gate_reads = id == G::Reader || id == G::Mobi;
        let lock_mobi = id == G::Mobi;
        blocking_cache_op(gate_reads, lock_mobi, move || {
            crate::cache::clear_group(&cfg, id, &ctx)
        })
        .await
    }

    /// 书库侧快照，供缓存页把磁盘目录归属回书名。
    ///
    /// 这里只取 id / path / title / job_id —— 哈希**重算**留给
    /// `cache.rs::BookIndex`，好让它与生产函数（`source_cache_key`、
    /// `mobi_cache_key_prefix`）共用同一份实现，避免出现第二套密钥算法。
    fn cache_book_refs(&self) -> Vec<crate::cache::CacheBookRef> {
        let Ok(lib) = self.library.lock() else {
            // 锁中毒时给空表：缓存页会退化成"全是未知目录"，但至少还能清，
            // 比整个命令失败强。
            return Vec::new();
        };
        lib.entries()
            .iter()
            .map(|e| crate::cache::CacheBookRef {
                id: e.id.clone(),
                path: e.path.clone(),
                title: e.title.clone(),
                job_id: e.job_id.clone(),
                source_missing: !std::path::Path::new(&e.path).exists(),
            })
            .collect()
    }

    /// 按漫画列出一个分组的占用明细。全树递归遍历，必须放 blocking 线程。
    pub async fn cache_group_entries(
        &self,
        id: crate::cache::CacheGroupId,
    ) -> AppResult<Vec<crate::cache::CacheEntry>> {
        let ctx = self.cache_context().await;
        let books = self.cache_book_refs();
        let cfg = self.cfg.clone();
        tokio::task::spawn_blocking(move || {
            crate::cache::collect_group_entries(&cfg, id, &ctx, &books)
        })
        .await
        .map_err(|e| AppError::internal(format!("缓存明细 join: {e}")))
    }

    /// 清掉**单本**缓存。
    ///
    /// 在途保护的时序与整组清理**完全一致**：单本不等于可以少一层保护 ——
    /// 正在写的那一页一样会写进一个已删除的目录，结果就是阅读器报错。
    pub async fn clear_cache_entry(
        &self,
        id: crate::cache::CacheGroupId,
        key: String,
    ) -> AppResult<crate::cache::CacheClearResult> {
        use crate::cache::CacheGroupId as G;

        if id == G::Jobs {
            // 在途任务**不从缓存页删**：那实质是"取消任务"，和"清缓存"是两件事，
            // 应该在队列面板里做（那里有明确的取消语义）。这里只清已结束的。
            if self.cache_context().await.protected_jobs.contains(&key) {
                return Err(AppError::invalid("任务正在进行中，请先在队列里取消"));
            }
            let dir = self.cfg.jobs_dir().join(&key);
            let before_dir = dir.clone();
            let before = tokio::task::spawn_blocking(move || dir_total_bytes(&before_dir))
                .await
                .map_err(|e| AppError::internal(format!("统计任务目录 join: {e}")))?;
            // 仍走 remove_job：它带 uuid 格式校验 + 防目录复活
            self.remove_job(&key).await?;
            let after_dir = dir.clone();
            let (after, exists) = tokio::task::spawn_blocking(move || {
                (dir_total_bytes(&after_dir), after_dir.exists())
            })
            .await
            .map_err(|e| AppError::internal(format!("统计任务目录 join: {e}")))?;
            return Ok(crate::cache::CacheClearResult {
                removed: u32::from(before != after || !exists),
                bytes_freed: before.saturating_sub(after),
            });
        }
        let _enhance = if id == G::ReaderEnhance {
            Some(
                self.pause_reader_enhance(Some(std::slice::from_ref(&key)))
                    .await?,
            )
        } else {
            None
        };
        let ctx = self.cache_context().await;
        let cfg = self.cfg.clone();
        let gate_reads = id == G::Reader || id == G::Mobi;
        let lock_mobi = id == G::Mobi;
        blocking_cache_op(gate_reads, lock_mobi, move || {
            crate::cache::clear_entry(&cfg, id, &key, &ctx)
        })
        .await
    }

    /// 缓存页**主视图**：一行 = 一本漫画占用的全部缓存（跨 5 类）。
    /// 全树递归遍历，必须放 blocking 线程。
    pub async fn cache_book_entries(&self) -> AppResult<Vec<crate::cache::BookCacheEntry>> {
        let ctx = self.cache_context().await;
        let books = self.cache_book_refs();
        let cfg = self.cfg.clone();
        tokio::task::spawn_blocking(move || crate::cache::collect_book_entries(&cfg, &ctx, &books))
            .await
            .map_err(|e| AppError::internal(format!("按书缓存明细 join: {e}")))
    }

    /// 清掉**一本书的全部类型缓存**。
    ///
    /// 与 `clear_cache_entry` 的关系：**不是**简单循环 —— 在途保护只做一遍。
    /// 一本漫画可能同时有 reader-enhance 和 reader 两类缓存，逐个做一遍
    /// 取消+等待会把 10s + 5s 的等待累加成 N 倍。先归并出要碰的组，再统一等一次。
    ///
    /// 安全语义与单清完全一致：封面仍只清孤儿、在途任务仍拒绝。
    pub async fn clear_book_cache(
        &self,
        parts: Vec<crate::cache::CachePartRef>,
    ) -> AppResult<crate::cache::CacheClearResult> {
        use crate::cache::CacheGroupId as G;

        let mut groups: Vec<G> = parts.iter().map(|p| p.group).collect();
        groups.sort_by_key(|g| g.as_str());
        groups.dedup();

        // 在途任务先拦下来：那实质是"取消任务"，该在队列面板里做。
        // 拦在**动任何磁盘内容之前** —— 否则会出现"清了半本、然后报错"。
        if groups.contains(&G::Jobs) {
            let ctx = self.cache_context().await;
            if parts
                .iter()
                .any(|p| p.group == G::Jobs && ctx.protected_jobs.contains(&p.key))
            {
                return Err(AppError::invalid("任务正在进行中，请先在队列里取消"));
            }
        }

        let enhance_keys: Vec<String> = parts
            .iter()
            .filter(|p| p.group == G::ReaderEnhance)
            .map(|p| p.key.clone())
            .collect();
        let _enhance = if enhance_keys.is_empty() {
            None
        } else {
            Some(self.pause_reader_enhance(Some(&enhance_keys)).await?)
        };

        let ctx = self.cache_context().await;
        let cfg = self.cfg.clone();
        let disk: Vec<(G, String)> = parts
            .iter()
            .filter(|p| p.group != G::Jobs)
            .map(|p| (p.group, p.key.clone()))
            .collect();

        let gate_reads = groups.contains(&G::Reader) || groups.contains(&G::Mobi);
        let lock_mobi = groups.contains(&G::Mobi);
        // 磁盘上的四类：一趟清掉。读页写锁和 mobi 构建锁盖住整个删除，
        // 避免等完之后又有新的读页写进正在删的目录。
        let mut total = blocking_cache_op(gate_reads, lock_mobi, move || {
            let mut acc = crate::cache::CacheClearResult {
                removed: 0,
                bytes_freed: 0,
            };
            for (group, key) in disk {
                let r = crate::cache::clear_entry(&cfg, group, &key, &ctx)?;
                acc.removed += r.removed;
                acc.bytes_freed = acc.bytes_freed.saturating_add(r.bytes_freed);
            }
            Ok(acc)
        })
        .await?;

        // 任务目录单独走 remove_job：它带 uuid 格式校验 + 防目录复活
        for p in parts.iter().filter(|p| p.group == G::Jobs) {
            let dir = self.cfg.jobs_dir().join(&p.key);
            let before_dir = dir.clone();
            let before = tokio::task::spawn_blocking(move || dir_total_bytes(&before_dir))
                .await
                .map_err(|e| AppError::internal(format!("统计任务目录 join: {e}")))?;
            self.remove_job(&p.key).await?;
            let after_dir = dir.clone();
            let (after, exists) = tokio::task::spawn_blocking(move || {
                (dir_total_bytes(&after_dir), after_dir.exists())
            })
            .await
            .map_err(|e| AppError::internal(format!("统计任务目录 join: {e}")))?;
            total.removed += u32::from(before != after || !exists);
            total.bytes_freed = total
                .bytes_freed
                .saturating_add(before.saturating_sub(after));
        }
        Ok(total)
    }

    pub(super) async fn resolve_reader_source(
        &self,
        job_id: Option<&str>,
        source: Option<&str>,
    ) -> AppResult<PathBuf> {
        if let Some(s) = source.filter(|s| !s.is_empty()) {
            return Ok(PathBuf::from(s));
        }
        if let Some(id) = job_id.filter(|s| !s.is_empty()) {
            let m = self.load_manifest_clone(id).await?;
            return Ok(m.source.path);
        }
        Err(AppError::invalid("需要 jobId 或 source"))
    }
}
