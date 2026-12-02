//! Embedded Murmur node and hub storage.
use crate::config::MurmurConfig;
use murmur::Node;
use rusqlite::Connection;
use std::{future::Future, time::Duration};

pub(crate) fn sql_err(e: impl Into<Box<dyn std::error::Error + Send + Sync>>) -> rusqlite::Error {
    rusqlite::Error::ToSqlConversionFailure(e.into())
}
/// Whether an error of `Node::start`/`Node::join` is a refusal for good: starting again with the same data dir, key
/// and token cannot succeed, the operator has to act (a data dir restored from an older copy, a node removed from the
/// mesh, a key whose disk is gone). Murmur says so with `ErrorKind::PermissionDenied` (oy14/murmur-api-final.md, 1;
/// an OS refusal on the data dir has that kind too, and a restart does not fix it either); Murmur f7421e5 does not
/// yet, so its texts tell. Only for start and join: a running node's calls can be `PermissionDenied` in passing.
pub(crate) fn refused_for_good(error: &std::io::Error) -> bool {
    const TEXTS: [&str; 5] = [
        "an older copy of this node",
        "removed from the mesh",
        "this key was a member",
        "removed more than 23 hours ago",
        "invite belongs to an unknown leader",
    ];
    error.kind() == std::io::ErrorKind::PermissionDenied || {
        let text = error.to_string();
        TEXTS.iter().any(|t| text.contains(t))
    }
}

/// A start or join refused for good (`refused_for_good`), as `Store::start` hands it on: told apart from every other
/// startup failure by its type, not by where it came from.
#[derive(Debug)]
pub struct RefusedForGood(pub std::io::Error);

impl std::fmt::Display for RefusedForGood {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        self.0.fmt(f)
    }
}

impl std::error::Error for RefusedForGood {}

/// Whether a database error is a start or join refused for good.
pub(crate) fn is_refused_for_good(error: &rusqlite::Error) -> bool {
    matches!(error, rusqlite::Error::ToSqlConversionFailure(cause) if cause.is::<RefusedForGood>())
}

/// Why the node stopped on its own while it ran, `None` while it runs: its data dir is an older copy, or it was
/// removed and has handed over its rows (kind `PermissionDenied`, set for good). `Node::fault` as Murmur builds it
/// (oy14/murmur-api-final.md, 2, patch r14/a-15); Murmur f7421e5 has no such call yet, so the hub cannot tell. Once
/// it lands, this is `node.fault()`.
pub(crate) fn fault(node: &Node) -> Option<std::io::Error> {
    let _ = node;
    None
}

/// The marker an operator (or a restore script) leaves in or beside a data dir that came from a backup or snapshot.
pub(crate) const RESTORED_MARKER: &str = "restored-from-backup";

/// What to do with a data dir the hub will not start on: Murmur's own advice for an older copy.
const START_ANEW: &str = "remove this member (`yo-hub remove NAME` on a member), then join anew with a NEW key and an \
     EMPTY data dir (delete the whole data dir, node.key included, and use a new invite)";

/// The run ledger beside the data dir (`<data_dir>.last-run`, outside it): every run of the data dir's Murmur marks
/// (`synchronized.db`, table `marks`: a random run id and its counter, counted up every 30 s and on disk before any
/// member hears of it) as this hub last saw them. A data dir restored from a backup or snapshot has an older counter
/// for one of them, or lacks a run. Outside the data dir, so restoring the data dir alone does not restore it.
fn ledger_path(dir: &std::path::Path) -> std::path::PathBuf {
    let mut name = dir.file_name().map(|n| n.to_os_string()).unwrap_or_default();
    name.push(".last-run");
    dir.with_file_name(name)
}

/// The data dir's Murmur marks: run -> counter (none before its first start).
fn marks(dir: &std::path::Path) -> std::io::Result<std::collections::BTreeMap<u64, u64>> {
    let path = dir.join("synchronized.db");
    if !path.exists() {
        return Ok(Default::default());
    }
    let other = std::io::Error::other;
    let db = Connection::open_with_flags(path, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY).map_err(other)?;
    db.busy_timeout(Duration::from_secs(5)).map_err(other)?;
    let tables: i64 =
        db.query_row("SELECT count(*) FROM sqlite_schema WHERE name='marks'", [], |r| r.get(0)).map_err(other)?;
    if tables == 0 {
        return Ok(Default::default());
    }
    let mut stmt = db.prepare("SELECT run,seq FROM marks").map_err(other)?;
    let rows = stmt
        .query_map([], |r| Ok((r.get::<_, i64>(0)? as u64, r.get::<_, i64>(1)? as u64)))
        .map_err(other)?
        .collect::<rusqlite::Result<_>>()
        .map_err(other);
    rows
}

/// Writes the data dir's marks to its ledger (`ledger_path`), atomically: at start once the node runs, then every
/// minute (`Hub::watch_node`).
pub(crate) fn record_runs(dir: &std::path::Path) -> std::io::Result<()> {
    let marks = marks(dir)?;
    if marks.is_empty() {
        return Ok(());
    }
    let text: String = marks.iter().map(|(run, seq)| format!("{run:x} {seq:x}\n")).collect();
    let path = ledger_path(dir);
    let fresh = path.with_extension("last-run.new");
    {
        use std::io::Write;
        let mut file = std::fs::File::create(&fresh)?;
        file.write_all(text.as_bytes())?;
        file.sync_all()?;
    }
    std::fs::rename(fresh, path)
}

/// Refuses, for good, a start the operator tools forbid because Murmur cannot tell (or it breaks the mesh):
/// - a data dir marked `restored-from-backup` (in it or beside it);
/// - a data dir older than its last recorded run (`ledger_path`): restored from a backup or snapshot;
/// - a `node.key` without the data it belongs to (no `synchronized.db`): a lost disk with the key kept or copied
///   back. Its old member is in the mesh with that key; coming back with it would let it vote as that member.
///
/// Not caught: the data dir and the ledger restored together (a whole-machine or whole-volume snapshot, the founder's
/// single-node image), and a copy younger than the ledger's last write (at most a minute). Murmur catches many of
/// those itself once a member heard of a later run (its marks); for the rest the rule stands: never restore.
fn refuse_restored(cfg: &murmur::Config) -> std::io::Result<()> {
    let dir = &cfg.node.data_dir;
    let refused = |why: String| -> std::io::Result<()> {
        let error = std::io::Error::new(std::io::ErrorKind::PermissionDenied, format!("{why}: {START_ANEW}"));
        Err(std::io::Error::other(RefusedForGood(error)))
    };
    for marker in [dir.join(RESTORED_MARKER), dir.with_file_name(RESTORED_MARKER)] {
        if marker.exists() {
            return refused(format!("{} says this data dir was restored from a backup", marker.display()));
        }
    }
    let key = dir.join(&cfg.node.key);
    let has_data = dir.join("synchronized.db").exists();
    if key.exists() && !has_data {
        return refused(format!(
            "{} is there but the data it belongs to is gone (a lost disk); its old member still has that key",
            key.display()
        ));
    }
    let ledger = ledger_path(dir);
    let recorded = match std::fs::read_to_string(&ledger) {
        Ok(text) => text,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(e) => return Err(e),
    };
    if !key.exists() && !has_data {
        // A new, empty data dir (the old one deleted to join anew): the ledger was the old node's.
        return std::fs::remove_file(ledger);
    }
    let now = marks(dir)?;
    for line in recorded.lines() {
        let Some((run, seq)) = line.split_once(' ') else { continue };
        let (Ok(run), Ok(seq)) = (u64::from_str_radix(run, 16), u64::from_str_radix(seq, 16)) else { continue };
        if now.get(&run).is_none_or(|have| *have < seq) {
            return refused(format!(
                "this data dir is older than its last recorded run ({} names run {run:x} at {seq:x}): it was \
                 restored from a backup or snapshot",
                ledger.display()
            ));
        }
    }
    Ok(())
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
    /// Murmur's data dir (`record_runs`).
    pub(crate) data_dir: std::path::PathBuf,
    name: String,
    pub(crate) clock: std::sync::atomic::AtomicU64,
    pub(crate) clock_limit: std::sync::atomic::AtomicU64,
    raft_db: std::sync::Mutex<Connection>,
    pub(crate) node_tag: u64,
    runtime: Option<tokio::runtime::Runtime>,
    /// Callers of `fresh` so far, numbered from 1.
    arrivals: std::sync::atomic::AtomicU64,
    /// The arrivals the last read barrier covered (all numbered up to it); held while one is under way.
    barrier: tokio::sync::Mutex<u64>,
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
        refuse_restored(&cfg).map_err(|e| match e.get_ref().is_some_and(|inner| inner.is::<RefusedForGood>()) {
            true => rusqlite::Error::ToSqlConversionFailure(e.into_inner().expect("checked above")),
            false => sql_err(e),
        })?;
        let data_dir = cfg.node.data_dir.clone();
        let name = cfg.node.id.clone();
        let node_tag = Self::node_tag(&name)?;
        let raft_db = cfg.node.data_dir.join("synchronized.db");
        let rt = tokio::runtime::Builder::new_multi_thread().worker_threads(4).enable_all().build().map_err(sql_err)?;
        let result = std::thread::scope(|s| {
            s.spawn(|| {
                rt.block_on(async {
                    let started = match join {
                        Some(token) => Node::join(cfg, token).await,
                        None if new_mesh => Node::found(cfg).await,
                        None => Node::start(cfg).await,
                    };
                    let node = started.map_err(|e| match refused_for_good(&e) {
                        true => std::io::Error::other(RefusedForGood(e)),
                        false => e,
                    })?;
                    let progress = Connection::open_with_flags(raft_db, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)
                        .map_err(std::io::Error::other)?;
                    // Murmur writes it meanwhile (a catch-up, a snapshot): wait for it rather than fail with BUSY.
                    progress.busy_timeout(Duration::from_millis(500)).map_err(std::io::Error::other)?;
                    Ok::<_, std::io::Error>((node, progress))
                })
            })
            .join()
            .expect("node startup")
        });
        if result.is_ok() {
            // This run's first mark is on disk before the node answers anyone: recorded from here on.
            if let Err(error) = record_runs(&data_dir) {
                eprintln!("yo-hub: recording the data dir's runs: {error}");
            }
        }
        match result {
            Ok((handle, progress)) => Ok(Self {
                data_dir,
                handle,
                name,
                node_tag,
                clock: 0.into(),
                clock_limit: 0.into(),
                raft_db: progress.into(),
                runtime: Some(rt),
                arrivals: 0.into(),
                barrier: tokio::sync::Mutex::new(0),
            }),
            Err(error) => {
                rt.shutdown_background();
                // A refusal for good keeps its type (`is_refused_for_good`), every other failure its kind.
                if error.get_ref().is_some_and(|inner| inner.is::<RefusedForGood>()) {
                    return Err(rusqlite::Error::ToSqlConversionFailure(error.into_inner().expect("checked above")));
                }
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

    pub(crate) fn replication_lagging(&self) -> rusqlite::Result<bool> {
        let (applied, committed) = self.sync_progress()?;
        Ok(applied < committed)
    }

    pub(crate) fn spawn(&self, task: impl Future<Output = ()> + Send + 'static) {
        self.runtime.as_ref().unwrap().spawn(task);
    }

    /// A read barrier: once it returns, this copy has applied everything the mesh committed before it was called, so
    /// what the hub reads here next is no older than that (a lagging follower, a leader cut off from the others, a
    /// node back from a split). A no-op through the leader's log: committed by a majority, and on a follower waited
    /// for until applied here (`execute_synced`). Fails, "later", when no majority answers. Murmur is to offer a
    /// cheaper one without a log entry (`Node::read_barrier`, oy14/murmur-api.md, 3).
    ///
    /// Callers share barriers: one started after a caller arrived serves it too, and one is under way at a time, so
    /// the mesh sees one such entry per round trip however many requests wait.
    pub(crate) async fn fresh(&self) -> rusqlite::Result<()> {
        use std::sync::atomic::Ordering::SeqCst;
        let me = self.arrivals.fetch_add(1, SeqCst) + 1;
        let mut covered = self.barrier.lock().await;
        if *covered >= me {
            return Ok(());
        }
        // Everyone who arrived so far arrived before this barrier starts.
        let now = self.arrivals.load(SeqCst);
        self.handle.execute_synced("SELECT 1", &[]).await.map_err(sql_err)?;
        *covered = now;
        Ok(())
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

#[cfg(test)]
mod tests {
    use std::io::{Error, ErrorKind};

    /// Murmur's start and join refusals as of f7421e5 are for good; what a restart can change is not.
    #[test]
    fn refusals_for_good_are_told_from_passing_failures() {
        for text in [
            "this data dir is an older copy of this node's, members know a later state of it: remove this member and \
             join with an empty data dir and a new key",
            "removed from the mesh; join again with a new token",
            "removed from the mesh; join again with a new token; 3 rows in this data dir were not handed over, \
             joining from it saves them",
            "this key was a member and its disk is gone: remove the old member, delete node.key and join with a new key",
            "removed more than 23 hours ago: join with an empty data dir and a new key",
            "invite belongs to an unknown leader",
        ] {
            assert!(super::refused_for_good(&Error::other(text)), "{text}");
        }
        // The kind Murmur is to give them (oy14/murmur-api.md).
        assert!(super::refused_for_good(&Error::new(ErrorKind::PermissionDenied, "refused")));
        for (kind, text) in [
            (ErrorKind::NotConnected, "cannot confirm membership with the mesh leader"),
            (ErrorKind::TimedOut, "no majority answers the leader; the outcome is unknown"),
            (ErrorKind::Other, "no Murmur leader"),
        ] {
            assert!(!super::refused_for_good(&Error::new(kind, text)), "{text}");
        }
    }
}
