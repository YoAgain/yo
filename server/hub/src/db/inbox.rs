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
    device: String,
    received_at: u64,
}

impl super::Db {
    /// Deletes the device's envelopes of `ids`; when each one deleted came (ms). An id counts as done only when
    /// Murmur can tell: found and deleted, or answered absent (a tombstone, or every member asked). An id that may
    /// still sit with a member out of reach (down, suspected, or newer than this hub's member list) gives
    /// `NotConnected` (503) after everything found is deleted, so the client sends the ACK again instead of getting
    /// the Yo a second time later. A repeated ACK of deleted envelopes finds their tombstones and is done.
    pub(super) async fn consume_messages(
        &self,
        store: &Store,
        device: &DeviceId,
        ids: &[u64],
    ) -> rusqlite::Result<Vec<u64>> {
        let home = store.home(device, &self.conn())?;
        let device_hex = hex(device);
        let members = store.handle.members();
        let mut times = Vec::with_capacity(ids.len());
        let mut failure: Option<rusqlite::Error> = None;
        // Remote query results include envelopes. Bound their memory even on a maximum-size ACK.
        for page in ids.chunks(32) {
            let mut missing: std::collections::BTreeSet<u64> = page.iter().copied().collect();
            let filter = |ids: &[u64]| {
                let markers = vec!["?"; ids.len()].join(",");
                let mut args = vec![home.clone().into(), device_hex.clone().into()];
                args.extend(ids.iter().map(|id| murmur::Value::Text(id.to_string())));
                (format!("to_node=? AND device=? AND id IN ({markers})"), args)
            };
            // The usual ACK is at home, or at a hub that holds the rows: read only the routing columns there.
            let mut rows: Vec<(String, AckRow)> = {
                let (predicate, args) = filter(page);
                let conn = self.conn();
                let sql = format!("SELECT id,to_node,from_node,device,received_at FROM stray.message WHERE {predicate}");
                let mut stmt = conn.prepare_cached(&sql)?;
                let rows = stmt
                    .query_map(rusqlite::params_from_iter(&args), |r| {
                        Ok((
                            r.get(0)?,
                            AckRow { to_node: r.get(1)?, from_node: r.get(2)?, device: r.get(3)?, received_at: r.get(4)? },
                        ))
                    })?
                    .collect::<rusqlite::Result<Vec<_>>>()?;
                rows
            };
            for (id, _) in &rows {
                missing.remove(&id.parse().map_err(sql_err)?);
            }
            if !missing.is_empty() {
                let wanted: Vec<u64> = missing.iter().copied().collect();
                let (predicate, args) = filter(&wanted);
                let mut unsure = true;
                match store.handle.query_stray("message", &predicate, &args, "id", wanted.len(), &[]).await {
                    Ok(found) => {
                        for row in found.rows {
                            if missing.remove(&row.id.parse().map_err(sql_err)?) {
                                rows.push((row.id, serde_json::from_str(&row.value).map_err(sql_err)?));
                            }
                        }
                        unsure = !found.complete;
                    }
                    Err(error) => {
                        failure.get_or_insert(sql_err(error));
                    }
                }
                if unsure && !missing.is_empty() {
                    // A query that left out a member cannot tell absent from out of reach. A point read can: it
                    // finds the row or its tombstone wherever one is held, and says so when it cannot.
                    let home = home.as_str();
                    let reads = missing.iter().map(|id| async move {
                        (id, store.handle.get_stray_from("message", &id.to_string(), &[home]).await)
                    });
                    for (id, read) in futures_util::future::join_all(reads).await {
                        match read {
                            Ok(Some(row)) => {
                                let meta: AckRow = serde_json::from_str(&row.value).map_err(sql_err)?;
                                // Another device's envelope is not this device's to delete: done here.
                                if meta.to_node == home && meta.device == device_hex {
                                    rows.push((id.to_string(), meta));
                                }
                            }
                            Ok(None) => {}
                            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
                            Err(error) => {
                                failure.get_or_insert(sql_err(error));
                            }
                        }
                    }
                }
            }
            if rows.is_empty() {
                continue;
            }
            let holders: Vec<_> = members
                .iter()
                .filter(|m| rows.iter().any(|(_, meta)| m.name == meta.to_node || m.name == meta.from_node))
                .map(|m| m.id)
                .collect();
            let ids: Vec<_> = rows.iter().map(|(id, _)| id.as_str()).collect();
            let deleted = store.handle.delete_stray_many("message", &ids, &holders).await;
            for ((_, meta), result) in rows.iter().zip(deleted) {
                match result {
                    Ok(()) => times.push(meta.received_at),
                    Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
                    Err(error) => {
                        failure.get_or_insert(sql_err(error));
                    }
                }
            }
        }
        match failure {
            Some(error) => Err(error),
            None => Ok(times),
        }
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
