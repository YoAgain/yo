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

/// Left in the data dir by a completed `leave`; a start that serves takes it away (`Admin::serving`).
const LEFT: &str = "left";

/// Sends `command` (its name, then its arguments: `["remove", "hub-2"]`) to the running hub and returns its answer.
pub async fn request(command: &[&str], config: &Path) -> io::Result<String> {
    let config = load_config(config)?;
    let dir = config.node.data_dir;
    let mut stream = match UnixStream::connect(dir.join("admin.sock")).await {
        Err(e) if command == ["leave"] && matches!(e.kind(), ErrorKind::NotFound | ErrorKind::ConnectionRefused) => {
            // Nothing to leave: this node left already, or it never had a key. A hub that is stopped, crashed or
            // refused at start is still a member (a voter, maybe): "ok" would tell the operator it is gone.
            if dir.join(LEFT).exists() || !dir.join(&config.node.key).exists() {
                return Ok("ok".into());
            }
            return Err(io::Error::new(
                e.kind(),
                format!(
                    "the hub is not running ({e}), and a stopped hub is still a member of the mesh: start it and \
                     leave again, or remove it on another member with `yo-hub remove {}`",
                    config.node.id
                ),
            ));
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

    /// The hub serves: a `leave` from before no longer holds (the node joined again).
    pub fn serving(&self) {
        let _ = fs::remove_file(self.dir().join(LEFT));
    }

    fn dir(&self) -> &Path {
        self.path.parent().unwrap_or(Path::new("."))
    }

    /// Answers operator commands; returns once a `leave` is done (the node handed over and stopped).
    pub async fn serve(&self, hub: &Hub) -> io::Result<()> {
        let store = hub.db.murm.as_ref().ok_or_else(|| io::Error::other("missing Murmur node"))?;
        let uid = fs::metadata(&self.path)?.uid();
        loop {
            // A failed accept (out of file descriptors, say) must not end the hub: this returning ends it.
            let mut socket = match self.listener.accept().await {
                Ok((socket, _)) => socket,
                Err(error) => {
                    eprintln!("yo-hub: admin socket: {error}");
                    tokio::time::sleep(std::time::Duration::from_millis(200)).await;
                    continue;
                }
            };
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
                ["leave"] => store.handle.leave().await.map(|_| "ok".into()).map_err(|e| {
                    // The node keeps running: perhaps retired already (a voter whose last count could not be made
                    // and whom the leader does not call removed). It answers 503 meanwhile; it is not gone.
                    io::Error::new(
                        e.kind(),
                        format!(
                            "leave did not finish: {e}. This hub keeps running and is still counted until it leaves \
                             (it may already be retired and answer 503): run `yo-hub leave` again once the other \
                             voters and the leader answer, or remove it on another member with `yo-hub remove {}`",
                            store.node_id()
                        ),
                    )
                }),
                ["remove", name] => remove_named(store, name).await,
                ["remove-id", id, generation] => match (id.parse::<u64>(), generation.parse::<u64>()) {
                    (Ok(id), Ok(generation)) => remove_id(store, id, generation, None).await,
                    _ => Err(io::Error::new(ErrorKind::InvalidInput, format!("not a member id and generation: {id} {generation}"))),
                },
                ["status"] => self.status(store).await.map(|v| v.to_string()),
                _ => Err(io::Error::other("invalid admin command")),
            };
            let quit = cmd == ["leave"] && result.is_ok();
            if quit {
                if let Err(error) = fs::write(self.dir().join(LEFT), b"") {
                    eprintln!("yo-hub: noting the leave: {error}");
                }
            }
            let reply = serde_json::to_vec(&result.map_err(|e| e.to_string()))?;
            let _ = tokio::time::timeout(std::time::Duration::from_secs(2), socket.write_all(&reply)).await;
            if quit {
                return Ok(());
            }
        }
    }

    async fn status(&self, store: &crate::murmur::Store) -> io::Result<Value> {
        let node = &store.handle;
        let members = node.members();
        // A node removed from the mesh is in no member list of its own any more: its own name, while it hands over.
        let (my_name, my_zone, my_generation) = match members.iter().find(|m| m.id == node.id()) {
            Some(me) => (me.name.clone(), me.zone.clone(), Some(me.generation.to_string())),
            None => (store.node_id().to_owned(), String::new(), None),
        };
        // Rows a removed or leaving node still has to hand over (none: no handover under way).
        let handover_pending = node.handover_pending().await;
        let dir = self.dir();
        let read_db = |name| {
            let db = Connection::open_with_flags(dir.join(name), OpenFlags::SQLITE_OPEN_READ_ONLY)
                .map_err(io::Error::other)?;
            // Murmur writes these meanwhile: wait for it a little instead of failing with "database is locked".
            db.busy_timeout(std::time::Duration::from_secs(2)).map_err(io::Error::other)?;
            Ok::<_, io::Error>(db)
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
        let sync = store.sync_progress();
        let (done, committed) = (sync.applied, sync.leader_committed);
        let barrier = store.last_barrier_failure().map(|(why, ago)| json!({"reason": why, "ago_ms": ago.as_millis() as u64}));
        // Safe to stop every node and update (Murmur's `upgrade_blockers`: no retired member, no recent removal or
        // join, ...). It asks the leader first (a read barrier), so it can say "not safe" because nobody answers.
        let upgrade = match tokio::time::timeout(std::time::Duration::from_secs(8), node.upgrade_blockers()).await {
            Ok(Ok(blockers)) => json!({"safe": blockers.is_empty(), "blockers": blockers}),
            Ok(Err(e)) => json!({"safe": false, "blockers": [format!("cannot tell: {e}")]}),
            Err(_) => json!({"safe": false, "blockers": ["cannot tell: no answer within 8 s"]}),
        };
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
        let members: Vec<_> = members
            .iter()
            .map(|m| {
                json!({"id": m.name, "member_id": m.id.to_string(), "generation": m.generation.to_string(),
                    "zone": m.zone, "reachable": m.live, "retired": m.retired})
            })
            .collect();
        Ok(json!({
            "id": my_name, "member_id": node.id().to_string(), "generation": my_generation, "zone": my_zone, "role": role, "members": members,
            "leaving": node.leaving(), "handover_pending": handover_pending,
            "lag": sync.behind, "sync": {"done": done, "total": committed.max(done)},
            "leader_heard_ms": sync.leader_heard.map(|d| d.as_millis() as u64),
            "read_barrier_failed": barrier, "upgrade": upgrade,
            "pending_parity_copies": pending,
            "media": {"starts_in": 0, "done": media - distributing, "total": media}
        }))
    }
}

/// `yo-hub remove NAME`: the member this node knows by that name, removed by its id and generation (`remove_id`): a
/// repeat after an unknown outcome acts on that admission only, never on another node that took the name meanwhile,
/// nor on the same id admitted again.
async fn remove_named(store: &crate::murmur::Store, name: &str) -> io::Result<String> {
    let Some(member) = store.handle.members().into_iter().find(|m| m.name == name) else {
        return Err(io::Error::new(
            ErrorKind::NotFound,
            format!("no member named {name} (removed already, or never one): `yo-hub status --json` lists them"),
        ));
    };
    remove_id(store, member.id, member.generation, Some(name)).await
}

/// `yo-hub remove --id ID --generation G`, and `remove_named`'s step: Murmur's `remove_id`, the safe repeat. Its answer
/// names the member id and generation; an unknown outcome (`TimedOut`: it may have been removed) says to repeat with
/// them. A repeat for an admission that is no member any more (Murmur refuses a remove that names no member) is done.
async fn remove_id(store: &crate::murmur::Store, id: u64, generation: u64, name: Option<&str>) -> io::Result<String> {
    let what = match name {
        Some(name) => format!("{name} (member id {id}, generation {generation})"),
        None => format!("member id {id}, generation {generation}"),
    };
    let listed = || store.handle.members().iter().any(|m| m.id == id && m.generation == generation);
    match store.handle.remove_id(id, generation).await {
        Ok(()) => Ok(format!("ok: removed {what}")),
        Err(e) if e.kind() == ErrorKind::TimedOut => Err(io::Error::new(
            e.kind(),
            format!(
                "removing {what}: the outcome is unknown ({e}); check `yo-hub status --json`, then repeat only with                  `yo-hub remove --id {id} --generation {generation}`, which is safe (a name may belong to another node                  by then)"
            ),
        )),
        Err(e) if !listed() => Ok(format!("ok: {what} is no member any more ({e})")),
        Err(e) => Err(io::Error::new(e.kind(), format!("removing {what}: {e}"))),
    }
}
