//! Local operator commands, using Murmur's admin.sock request/reply format.
use crate::{murmur::load_config, Hub};
use rusqlite::{Connection, OpenFlags, OptionalExtension};
use serde_json::{json, Value};
use std::fs;
use std::io::{self, ErrorKind};
use std::os::unix::fs::{FileTypeExt, MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{UnixListener, UnixStream};

/// Sends `command` (its name, then its arguments: `["remove", "hub-2"]`) to the running hub and returns its answer.
pub async fn request(command: &[&str], config: &Path) -> io::Result<String> {
    let path = load_config(config)?.node.data_dir.join("admin.sock");
    let mut stream = match UnixStream::connect(path).await {
        Err(e)
            if command == ["leave"] && matches!(e.kind(), ErrorKind::NotFound | ErrorKind::ConnectionRefused) =>
        {
            return Ok("ok".into());
        }
        result => result?,
    };
    stream.write_all(&serde_json::to_vec(command)?).await?;
    stream.shutdown().await?;
    let mut reply = Vec::new();
    stream.read_to_end(&mut reply).await?;
    serde_json::from_slice::<Result<String, String>>(&reply)?.map_err(io::Error::other)
}

pub struct Admin {
    listener: UnixListener,
    path: PathBuf,
    _lock: fs::File,
}

impl Drop for Admin {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.path);
    }
}

impl Admin {
    pub async fn bind(config: &Path) -> io::Result<Self> {
        let dir = load_config(config)?.node.data_dir;
        fs::create_dir_all(&dir)?;
        // Only one hub may clean stale sockets and start a node in this directory.
        let lock = fs::File::open(&dir)?;
        lock.try_lock()?;
        let path = dir.join("admin.sock");
        if fs::symlink_metadata(&path).is_ok_and(|m| m.file_type().is_socket())
            && UnixStream::connect(&path).await.is_err_and(|e| e.kind() == ErrorKind::ConnectionRefused)
        {
            fs::remove_file(&path)?;
        }
        let admin = Self { listener: UnixListener::bind(&path)?, path, _lock: lock };
        fs::set_permissions(&admin.path, fs::Permissions::from_mode(0o600))?;
        Ok(admin)
    }

    pub async fn serve(&self, hub: &Hub) -> io::Result<()> {
        let store = hub.db.murm.as_ref().ok_or_else(|| io::Error::other("missing Murmur node"))?;
        let uid = fs::metadata(&self.path)?.uid();
        loop {
            let (mut socket, _) = self.listener.accept().await?;
            if !socket.peer_cred().is_ok_and(|cred| cred.uid() == uid) {
                continue;
            }
            let mut bytes = Vec::new();
            let read = tokio::time::timeout(
                std::time::Duration::from_secs(2),
                (&mut socket).take(1024).read_to_end(&mut bytes),
            )
            .await;
            if !matches!(read, Ok(Ok(_))) {
                continue;
            }
            let cmd = serde_json::from_slice::<Vec<String>>(&bytes).unwrap_or_default();
            let cmd: Vec<&str> = cmd.iter().map(String::as_str).collect();
            // Murmur's refusals (a remove or leave that would take away the voters' majority) go back as they are:
            // they name the voters that do not answer and what to do first.
            let result = match cmd.as_slice() {
                ["invite"] => store.handle.invite().await,
                ["leave"] => store.handle.leave().await.map(|_| "ok".into()),
                ["remove", name] => store.handle.remove(name).await.map(|_| "ok".into()),
                ["status"] => self.status(store).map(|v| v.to_string()),
                _ => Err(io::Error::other("invalid admin command")),
            };
            let quit = cmd == ["leave"] && result.is_ok();
            let reply = serde_json::to_vec(&result.map_err(|e| e.to_string()))?;
            let _ = tokio::time::timeout(std::time::Duration::from_secs(2), socket.write_all(&reply)).await;
            if quit {
                return Ok(());
            }
        }
    }

    fn status(&self, store: &crate::murmur::Store) -> io::Result<Value> {
        let node = &store.handle;
        let members = node.members();
        let me =
            members.iter().find(|m| m.id == node.id()).ok_or_else(|| io::Error::other("node missing from roster"))?;
        let dir = self.path.parent().unwrap();
        let read_db = |name| {
            Connection::open_with_flags(dir.join(name), OpenFlags::SQLITE_OPEN_READ_ONLY).map_err(io::Error::other)
        };
        // Raft IDs are unsigned 64-bit values. Decode the persisted voter sets without SQLite's numeric coercion.
        let role = if node.leader() == Some(node.id()) {
            "leader"
        } else {
            let membership: Option<Vec<u8>> = read_db("synchronized.db")?
                .query_row("SELECT value FROM raft_meta WHERE key='members'", [], |r| r.get(0))
                .optional()
                .map_err(io::Error::other)?;
            let voter = match membership {
                Some(bytes) => {
                    let value: Value = serde_json::from_slice(&bytes)?;
                    let configs: Vec<Vec<u64>> = serde_json::from_value(value["membership"]["configs"].clone())?;
                    configs.iter().any(|ids| ids.contains(&node.id()))
                }
                None => false,
            };
            if voter {
                "follower"
            } else {
                "learner"
            }
        };
        let (done, committed) = store.sync_progress().map_err(io::Error::other)?;
        // spread has one queued parity job per record. Include outstanding media tombstones in both counts.
        let (pending, media, distributing): (u64, u64, u64) = read_db("stray.db")?
            .query_row(
                "SELECT (SELECT count(*) FROM spread), count(*), count(spread.slot)
             FROM records LEFT JOIN spread USING(slot)
             WHERE records.id >= 'message_blob' || char(0) AND records.id < 'message_blob' || char(1)
               AND (records.deleted IS NULL OR spread.slot IS NOT NULL)",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .map_err(io::Error::other)?;
        let members: Vec<_> =
            members.iter().map(|m| json!({"id": m.name, "zone": m.zone, "reachable": m.live})).collect();
        Ok(json!({
            "id": me.name, "zone": me.zone, "role": role, "members": members,
            "lag": committed.saturating_sub(done), "sync": {"done": done, "total": committed.max(done)},
            "pending_parity_copies": pending,
            "media": {"starts_in": 0, "done": media - distributing, "total": media}
        }))
    }
}
