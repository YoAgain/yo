//! Embedded Murmur node and hub storage.
use crate::config::MurmurConfig;
use murmur::Node;
use rusqlite::Connection;
use std::{future::Future, time::Duration};

pub(crate) fn sql_err(e: impl Into<Box<dyn std::error::Error + Send + Sync>>) -> rusqlite::Error {
    rusqlite::Error::ToSqlConversionFailure(e.into())
}
pub(crate) type Statement = (String, Vec<murmur::Value>);
pub(crate) fn statement(sql: &str, args: &[&dyn rusqlite::ToSql]) -> rusqlite::Result<Statement> {
    use rusqlite::types::ToSqlOutput;
    let values = args
        .iter()
        .map(|v| match v.to_sql()? {
            ToSqlOutput::Borrowed(v) => v.try_into().map_err(sql_err),
            ToSqlOutput::Owned(v) => Ok(v),
            _ => Err(rusqlite::Error::InvalidQuery),
        })
        .collect::<rusqlite::Result<_>>()?;
    Ok((sql.to_string(), values))
}
pub(crate) fn field<T: rusqlite::types::FromSql>(row: &[murmur::Value], i: usize) -> rusqlite::Result<T> {
    T::column_result(row.get(i).ok_or(rusqlite::Error::InvalidQuery)?.into()).map_err(sql_err)
}
pub(crate) struct Store {
    pub handle: Node,
    name: String,
    pub(crate) clock: std::sync::atomic::AtomicU64,
    pub(crate) clock_limit: std::sync::atomic::AtomicU64,
    raft_db: std::sync::Mutex<Connection>,
    pub(crate) node_tag: u64,
    runtime: Option<tokio::runtime::Runtime>,
}

impl Drop for Store {
    fn drop(&mut self) {
        if let Some(rt) = self.runtime.take() {
            let node = self.handle.clone();
            std::thread::scope(|s| {
                s.spawn(move || {
                    let _ = rt.block_on(node.stop());
                    rt.shutdown_timeout(Duration::from_secs(2));
                })
                .join()
                .expect("node shutdown")
            });
        }
    }
}

pub(crate) fn load_config(path: &std::path::Path) -> std::io::Result<murmur::Config> {
    let mut config = murmur::Config::from_toml(&std::fs::read_to_string(path)?)?;
    if let Some(parent) = path.parent() {
        config.node.data_dir = parent.join(config.node.data_dir);
    }
    Ok(config)
}

impl Store {
    pub(crate) fn open(options: &MurmurConfig) -> rusqlite::Result<Self> {
        let cfg = load_config(&options.config).map_err(sql_err)?;
        Self::start(cfg, options.join.as_deref(), options.new_mesh)
    }

    pub(crate) fn start(cfg: murmur::Config, join: Option<&str>, new_mesh: bool) -> rusqlite::Result<Self> {
        // Replicated rows include every SQL column. Align existing holders with fresh nodes
        // before Murmur caches the schema, keeping outstanding completion rows.
        let stray = cfg.node.data_dir.join("stray.db");
        if stray.is_file() {
            let mut db = Connection::open_with_flags(stray, rusqlite::OpenFlags::SQLITE_OPEN_READ_WRITE)?;
            let tx = db.transaction()?;
            tx.execute_batch("DROP INDEX IF EXISTS blob_done_by_device")?;
            for (base, column) in [("message_blob", "ack_hashes"), ("blob_done", "device")] {
                for table in [base.to_owned(), format!("__murm_deleted_{base}")] {
                    if tx.prepare("SELECT 1 FROM pragma_table_info(?) WHERE name=?")?.exists([&table, column])? {
                        tx.execute_batch(&format!("ALTER TABLE {table} DROP COLUMN {column}"))?;
                    }
                }
            }
            tx.commit()?;
        }
        let name = cfg.node.id.clone();
        let node_tag = Self::node_tag(&name)?;
        let raft_db = cfg.node.data_dir.join("synchronized.db");
        let rt = tokio::runtime::Builder::new_multi_thread().worker_threads(4).enable_all().build().map_err(sql_err)?;
        let result = std::thread::scope(|s| {
            s.spawn(|| {
                rt.block_on(async {
                    let node = match join {
                        Some(token) => Node::join(cfg, token).await?,
                        None if new_mesh => Node::found(cfg).await?,
                        None => Node::start(cfg).await?,
                    };
                    let progress = Connection::open_with_flags(raft_db, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)
                        .map_err(std::io::Error::other)?;
                    Ok::<_, std::io::Error>((node, progress))
                })
            })
            .join()
            .expect("node startup")
        });
        match result {
            Ok((handle, progress)) => Ok(Self {
                handle,
                name,
                node_tag,
                clock: 0.into(),
                clock_limit: 0.into(),
                raft_db: progress.into(),
                runtime: Some(rt),
            }),
            Err(error) => {
                rt.shutdown_background();
                Err(sql_err(error))
            }
        }
    }

    pub(crate) fn hash_node(&self, id: &[u8]) -> rusqlite::Result<String> {
        use sha2::{Digest, Sha256};
        self.handle
            .members()
            .into_iter()
            .map(|m| m.name)
            .max_by_key(|name| Sha256::new().chain_update(id).chain_update(name).finalize())
            .ok_or(rusqlite::Error::QueryReturnedNoRows)
    }

    pub(crate) fn holder_ids(&self, names: &[&str]) -> Vec<u64> {
        self.handle.members().into_iter().filter(|m| names.contains(&m.name.as_str())).map(|m| m.id).collect()
    }

    pub(crate) fn sync_progress(&self) -> rusqlite::Result<(u64, u64)> {
        // Murmur persists its local Raft progress as JSON LogIds. Read both indices in one snapshot.
        let db = self.raft_db.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        db.query_row(
            "SELECT coalesce(max(CASE key WHEN 'applied' THEN json_extract(CAST(value AS TEXT),'$.index') END),0)
                         , coalesce(max(CASE key WHEN 'commit' THEN json_extract(CAST(value AS TEXT),'$.index') END),0)
                      FROM raft_meta WHERE key IN ('commit','applied')",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
    }

    /// Waits up to `budget` until this replica has applied what it knew to be committed when asked: false if not.
    pub(crate) async fn caught_up(&self, budget: Duration) -> rusqlite::Result<bool> {
        let (applied, committed) = self.sync_progress()?;
        if applied >= committed {
            return Ok(true);
        }
        let deadline = tokio::time::Instant::now() + budget;
        while tokio::time::Instant::now() < deadline {
            tokio::time::sleep(Duration::from_millis(10)).await;
            if self.sync_progress()?.0 >= committed {
                return Ok(true);
            }
        }
        Ok(false)
    }

    pub(crate) fn replication_lagging(&self) -> rusqlite::Result<bool> {
        let (applied, committed) = self.sync_progress()?;
        Ok(applied < committed)
    }

    pub(crate) fn spawn(&self, task: impl Future<Output = ()> + Send + 'static) {
        self.runtime.as_ref().unwrap().spawn(task);
    }

    pub(crate) async fn execute(&self, (sql, args): Statement) -> rusqlite::Result<murmur::WriteResult> {
        self.handle.execute_synced(&sql, &args).await.map_err(sql_err)
    }

    pub(crate) async fn batch(&self, statements: Vec<Statement>) -> rusqlite::Result<Vec<murmur::WriteResult>> {
        self.handle.transaction_synced(statements).await.map_err(sql_err)
    }

    /// Deletes a stray row found by a query; one deleted meanwhile (an ACK, a sweep, another clear) is gone as wanted.
    pub(crate) async fn delete_found(&self, table: &str, id: &str) -> rusqlite::Result<()> {
        match self.handle.delete_stray(table, id).await {
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
            result => result.map_err(sql_err),
        }
    }

    pub(crate) fn node_id(&self) -> &str {
        &self.name
    }
    pub(crate) fn read(&self) -> rusqlite::Result<Connection> {
        let c = self.handle.connection().map_err(sql_err)?;
        c.execute_batch("PRAGMA foreign_keys=ON")?;
        Ok(c)
    }
    /// At synchronous startup, migration and maintenance entry points only.
    pub(crate) fn wait<F: Future>(&self, f: F) -> F::Output {
        let _entered = self.runtime.as_ref().unwrap().enter();
        futures_executor::block_on(f)
    }
}
