use crate::{
    blobs::hex,
    murmur::{sql_err, Store},
};
use murmur::Row;
use rusqlite::Connection;
use serde::Deserialize;
use std::time::{SystemTime, UNIX_EPOCH};
use yoip::DeviceId;

impl Store {
    pub(crate) fn node_tag(name: &str) -> rusqlite::Result<u64> {
        name.strip_prefix("hub-")
            .and_then(|n| n.parse::<u64>().ok())
            .filter(|n| *n < 1 << NODE_BITS && name == format!("hub-{n}"))
            .ok_or_else(|| sql_err("expected unique node id hub-0 through hub-1023"))
    }
}
const EPOCH_50US: u64 = 1_767_225_600 * 20_000;
const SEQ_BITS: u32 = 4;
const NODE_BITS: u32 = 10;
impl Store {
    // Writers hold the shared connection while assigning IDs. Reserve a range across
    // restarts (including clock rollback), then issue its IDs entirely in memory.
    pub(crate) fn next_id(&self, ro: &Connection) -> rusqlite::Result<u64> {
        use std::sync::atomic::Ordering::Relaxed;
        let now = SystemTime::now().duration_since(UNIX_EPOCH).map_err(sql_err)?;
        let tick = (now.as_micros() as u64 / 50).saturating_sub(EPOCH_50US) << SEQ_BITS;
        let mut next = tick.max(self.clock.load(Relaxed) + 1);
        if next > self.clock_limit.load(Relaxed) {
            const RANGE: u64 = 1 << 24;
            let limit: u64 = ro.query_row(
                "UPDATE local.message_clock SET tick=max(tick+1,?1)+?2 WHERE id=1 RETURNING tick",
                [next, RANGE],
                |r| r.get(0),
            )?;
            next = limit - RANGE;
            self.clock_limit.store(limit, Relaxed);
        }
        self.clock.store(next, Relaxed);
        Ok((next << NODE_BITS) | self.node_tag)
    }

    pub(crate) fn home(&self, device: &DeviceId, ro: &Connection) -> rusqlite::Result<String> {
        ro.query_row("SELECT home_node FROM account_device WHERE id=?", [device], |r| r.get(0))
    }

    pub(crate) async fn store_envelope(
        &self,
        id: u64,
        device: &DeviceId,
        from: &str,
        to: &str,
        received_at: u64,
        envelope: &[u8],
    ) -> rusqlite::Result<()> {
        let value = serde_json::json!({"from_node":from,"to_node":to,"device":hex(device),"received_at":received_at,"envelope":yoip::b64(envelope)});
        self.handle
            .put_stray("message", Row { id: id.to_string(), value: value.to_string(), blob: None }, &[from, to])
            .await
            .map_err(sql_err)
    }

    pub(crate) async fn fetch_messages(
        &self,
        device: &DeviceId,
        most: usize,
        home: String,
    ) -> rusqlite::Result<Vec<(u64, Vec<u8>, u64)>> {
        let params = [home.clone().into(), hex(device).into()];
        let fetch = async |hints: &[&str]| {
            self.handle.query_stray("message", "to_node=? AND device=?", &params, "CAST(id AS INTEGER)", most, hints)
                .await.map_err(sql_err)
        };
        let page = fetch(&[&home]).await?;
        // The sender or a parity holder can still serve mail while the inbox home is down.
        let rows = if page.complete { page.rows } else { fetch(&[]).await?.rows };
        rows.into_iter()
            .map(|row| {
                let meta: Message = serde_json::from_str(&row.value).map_err(sql_err)?;
                Ok((row.id.parse().map_err(sql_err)?, yoip::unb64(&meta.envelope).map_err(sql_err)?, meta.received_at))
            })
            .collect()
    }

    pub(crate) fn message_count(&self, d: &DeviceId, most: u32, ro: &Connection) -> rusqlite::Result<u32> {
        // Local backpressure only. A delivery never has to read every replica's queue.
        ro.query_row(
            "SELECT count(*) FROM (SELECT 1 FROM stray.message WHERE device=? LIMIT ?)",
            rusqlite::params![hex(d), most],
            |r| r.get(0),
        )
    }
    pub(crate) async fn prune_local_messages(&self, cutoff: u64) -> rusqlite::Result<usize> {
        let ids = self
            .read()?
            .prepare("SELECT id FROM stray.message WHERE received_at < ? LIMIT 1024")?
            .query_map([cutoff], |r| r.get::<_, String>(0))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        for id in &ids {
            self.delete_found("message", id).await?;
        }
        Ok(ids.len())
    }
}

/// The end of a `clear_*` loop: an empty page is all cleared only if every holder answered. Murmur leaves out members
/// out of reach or suspected (and marks the page incomplete): their rows wait for the next try (`Db::settle_cleanups`).
pub(crate) fn cleared(complete: bool) -> rusqlite::Result<()> {
    if complete {
        Ok(())
    } else {
        Err(sql_err(std::io::Error::new(std::io::ErrorKind::NotConnected, "incomplete: a holder did not answer")))
    }
}

#[derive(Deserialize)]
struct Message {
    envelope: String,
    received_at: u64,
}

#[derive(Deserialize)]
struct AckRow {
    to_node: String,
    from_node: String,
    received_at: u64,
}

impl super::Db {
    pub(super) async fn consume_messages(
        &self,
        store: &Store,
        device: &DeviceId,
        ids: &[u64],
    ) -> rusqlite::Result<Vec<u64>> {
        let home = store.home(device, &self.conn())?;
        let members = store.handle.members();
        let home_live = members.iter().any(|m| m.name == home && m.live);
        let mut times = Vec::with_capacity(ids.len());
        // Remote query results include envelopes. Bound their memory even on a maximum-size ACK.
        for page in ids.chunks(32) {
            let markers = vec!["?"; page.len()].join(",");
            let predicate = format!("to_node=? AND device=? AND id IN ({markers})");
            let mut args = vec![home.clone().into(), hex(device).into()];
            args.extend(page.iter().map(|id| murmur::Value::Text(id.to_string())));
            let rows: Vec<(String, AckRow)> = if home == store.node_id() || !home_live {
                // The usual ACK is at home. Read only the routing columns, including when a
                // failover hub already holds the rows and can delete them without a search.
                let rows = {
                    let conn = self.conn();
                    let sql = format!("SELECT id,to_node,from_node,received_at FROM stray.message WHERE {predicate}");
                    let mut stmt = conn.prepare_cached(&sql)?;
                    let rows = stmt
                        .query_map(rusqlite::params_from_iter(&args), |r| {
                            Ok((r.get(0)?, AckRow { to_node: r.get(1)?, from_node: r.get(2)?, received_at: r.get(3)? }))
                        })?
                        .collect::<rusqlite::Result<Vec<_>>>()?;
                    rows
                };
                let wanted = page.iter().collect::<std::collections::HashSet<_>>().len();
                if !home_live && rows.len() < wanted {
                    return Err(sql_err(std::io::Error::from(std::io::ErrorKind::NotConnected)));
                }
                if rows.len() < wanted {
                    // Not all here: the home's name was taken again by a new node, and what was addressed to it
                    // before lives with the old node's heir (found by the same hint the fetch used).
                    store
                        .handle
                        .query_stray("message", &predicate, &args, "id", page.len(), &[&home])
                        .await
                        .map_err(sql_err)?
                        .rows
                        .into_iter()
                        .map(|row| Ok((row.id, serde_json::from_str(&row.value).map_err(sql_err)?)))
                        .collect::<rusqlite::Result<_>>()?
                } else {
                    rows
                }
            } else {
                store
                    .handle
                    .query_stray("message", &predicate, &args, "id", page.len(), &[])
                    .await
                    .map_err(sql_err)?
                    .rows
                    .into_iter()
                    .map(|row| Ok((row.id, serde_json::from_str(&row.value).map_err(sql_err)?)))
                    .collect::<rusqlite::Result<_>>()?
            };
            let holders: Vec<_> = members
                .iter()
                .filter(|m| rows.iter().any(|(_, meta)| m.name == meta.to_node || m.name == meta.from_node))
                .map(|m| m.id)
                .collect();
            let ids: Vec<_> = rows.iter().map(|(id, _)| id.as_str()).collect();
            let deleted = store.handle.delete_stray_many("message", &ids, &holders).await;
            for ((_, meta), result) in rows.into_iter().zip(deleted) {
                match result {
                    Ok(()) => times.push(meta.received_at),
                    Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
                    Err(error) => return Err(sql_err(error)),
                }
            }
        }
        Ok(times)
    }
}

impl Store {
    pub(crate) async fn clear_device_rows(&self, devices: &[DeviceId]) -> rusqlite::Result<()> {
        for device in devices {
            loop {
                let page = self
                    .handle
                    .query_stray("message", "device=?", &[hex(device).into()], "id", 128, &[])
                    .await
                    .map_err(crate::murmur::sql_err)?;
                if page.rows.is_empty() {
                    cleared(page.complete)?;
                    break;
                }
                for row in page.rows {
                    self.delete_found("message", &row.id).await?;
                }
            }
        }
        Ok(())
    }
}
