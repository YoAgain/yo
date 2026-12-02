//! Multi-statement account changes committed together by the leader.
use super::*;
use crate::murmur::{field, statement, Statement, Store};

fn prekeys(batch: &mut Vec<Statement>, device: &DeviceId, keys: &api::Prekeys, most: u32) -> rusqlite::Result<()> {
    for (kind, key) in [(SIGNED, &keys.signed), (LAST_RESORT, &keys.last_resort)] {
        if let Some(key) = key {
            batch.push(statement("DELETE FROM account_prekey WHERE device_id=? AND kind=?", params![device, kind])?);
            batch.push(statement(
                "INSERT INTO account_prekey SELECT id,?2,?3,?4,?5 FROM account_device WHERE id=?1",
                params![device, kind, key.id, key.key.as_slice(), key.signature.as_slice()],
            )?);
        }
    }
    let ec = keys.one_time.iter().map(|p| (ONE_TIME, p.id, p.key.as_slice(), &[][..]));
    let pq = keys.kyber.iter().map(|p| (KYBER, p.id, p.key.as_slice(), p.signature.as_slice()));
    let mut newest = 0;
    for (kind, id, key, signature) in ec.chain(pq) {
        batch.push(statement("INSERT OR IGNORE INTO account_prekey SELECT id,?2,?3,?4,?5 FROM account_device
            WHERE id=?1 AND prekey_max<?3 AND (SELECT count(*) FROM account_prekey WHERE device_id=?1 AND kind=?2) < ?6",
            params![device,kind,id,key,signature,most])?);
        newest = newest.max(id);
    }
    batch.push(statement(
        "UPDATE account_device SET prekey_max=max(prekey_max,?2) WHERE id=?1",
        params![device, newest],
    )?);
    Ok(())
}

impl Store {
    pub(super) async fn upload_prekeys(
        &self,
        device: &DeviceId,
        keys: &api::Prekeys,
        most: u32,
    ) -> rusqlite::Result<Write<()>> {
        let mut batch = Vec::new();
        prekeys(&mut batch, device, keys, most)?;
        Ok(if self.batch(batch).await?.last().unwrap().changes == 1 {
            Write::Done(())
        } else {
            Write::Refused(Conflict::DeviceGone)
        })
    }

    #[allow(clippy::too_many_arguments)]
    pub(super) async fn register(
        &self,
        skeleton: &[u8],
        spelling: &str,
        fresh: &UserId,
        account_key: &Key,
        device: &NewDevice,
        keys: &api::Prekeys,
        most: u32,
        add_devices: bool,
        replace: Option<u8>,
        now: u64,
    ) -> rusqlite::Result<(Write<(UserId, Option<String>, u8)>, Vec<super::cleanup::Owed>)> {
        let id = &device.device_id;
        let mut batch=vec![
            statement("INSERT INTO account(id,account_key,created_at) SELECT ?1,?2,?3 WHERE NOT EXISTS(SELECT 1 FROM account WHERE account_key=?2)", params![fresh,account_key,now])?,
            statement("INSERT INTO account_key SELECT account_key,id FROM account WHERE id=?",params![fresh])?,
            statement("INSERT INTO account_name(kind,value,user_id,spelling) SELECT ?2,?3,id,?4 FROM account WHERE id=?1",params![fresh,KIND_USERNAME,skeleton,spelling])?,
        ];
        let retiring =
            "FROM account_device WHERE user_id=(SELECT id FROM account WHERE account_key=?1) AND (?2 OR number=?3)";
        batch.push(statement(
            &format!("INSERT INTO account_device_gone SELECT id,?4 {retiring}"),
            params![account_key, !add_devices, replace, now],
        )?);
        // Their envelopes are owed (`cleanup`): noted in this batch, so also if its outcome stays unknown.
        batch.push(super::cleanup::note("device", retiring, params![account_key, !add_devices, replace, now])?);
        batch.push(statement(&format!("DELETE {retiring} RETURNING id"), params![account_key, !add_devices, replace])?);
        batch.push(statement(
            "INSERT INTO account_device(id,user_id,device_key,auth_key,push_platform,push_token,
            created_at,last_seen_at,app,registration_id,version,home_node,number)
            SELECT ?1,id,?3,?4,?5,?6,?7,?8,?9,?10,?11,?13,(
                WITH RECURSIVE slots(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM slots WHERE n<?12)
                SELECT min(n) FROM slots WHERE n NOT IN (SELECT number FROM account_device WHERE user_id=a.id)
                AND n NOT IN (SELECT number FROM account_slot_gone WHERE user_id=a.id AND at>?14)
            ) FROM account a WHERE account_key=?2 RETURNING user_id,number",
            params![
                id,
                account_key,
                device.device_key,
                device.auth_key,
                device.push_platform,
                device.push_token,
                now,
                to_the_hour(now),
                device.app,
                device.registration_id,
                device.version,
                yoip::net::limits::MAX_DEVICES,
                self.node_id(),
                now.saturating_sub(super::SLOT_KEPT_MS)
            ],
        )?);
        if !device.push_token.is_empty() {
            batch.push(statement("UPDATE account_device SET push_platform=0,push_token=x'' WHERE id!=?1 AND push_platform=?2 AND push_token=?3",
                params![id,device.push_platform,device.push_token])?);
        }
        prekeys(&mut batch, id, keys, most)?;
        batch.push(statement("SELECT coalesce(spelling,CAST(value AS TEXT)) FROM account_name WHERE kind=?1 AND user_id=(SELECT id FROM account WHERE account_key=?2)",params![KIND_USERNAME,account_key])?);
        let result = match self.batch(batch).await {
            Ok(result) => result,
            Err(error) => {
                let msg = error.to_string();
                // A registration sent again (its answer lost, or "later" with the outcome unknown and committed
                // after all): the same device of the same account is there, so it answers as the first time did.
                // Also when that device took the account's last place: then its second insert finds no free number
                // (NOT NULL fails before the id's uniqueness), which is no device limit for it.
                let conflict = if msg.contains("account_name.kind") || msg.contains("reserved username") {
                    Conflict::UsernameTaken
                } else if msg.contains("account_key.key") {
                    Conflict::KeyTaken
                } else if msg.contains("retired device")
                    || msg.contains("account_device.id")
                    || msg.contains("account_device.device_key")
                    || msg.contains("account_device.number")
                {
                    let stmt = statement("SELECT d.user_id,d.number FROM account_device d JOIN account a ON a.id=d.user_id WHERE d.id=? AND d.device_key=? AND d.auth_key=? AND a.account_key=?",params![id,device.device_key,device.auth_key,account_key])?;
                    let known = self.execute(stmt).await?;
                    if let Some(r) = known.rows.first() {
                        let user = field(r, 0)?;
                        let done = Write::Done((user, username_of(&self.read()?, &user)?, field(r, 1)?));
                        return Ok((done, Vec::new()));
                    }
                    if msg.contains("account_device.number") {
                        Conflict::DeviceLimit
                    } else {
                        Conflict::DeviceTaken
                    }
                } else {
                    return Err(error);
                };
                return Ok((Write::Refused(conflict), Vec::new()));
            }
        };
        let device_row = &result[6].rows[0];
        // Their envelopes are the caller's to clear now (`Db::register`); noted for later either way.
        let retired = super::cleanup::noted(&result[4].rows)?;
        let name = result.last().unwrap().rows.first().map(|r| field(r, 0)).transpose()?;
        Ok((Write::Done((field(device_row, 0)?, name, field(device_row, 1)?)), retired))
    }
}

impl Store {
    /// Whether the leader knows a device this copy does not (asked only on that miss).
    pub(crate) async fn known_device_at_leader(&self, device: &DeviceId) -> rusqlite::Result<bool> {
        let asked = statement("SELECT 1 FROM account_device WHERE id=?1", &[&device.as_slice()])?;
        Ok(!self.execute(asked).await?.rows.is_empty())
    }

    pub(crate) async fn lookup_bundles(
        &self,
        user: &UserId,
        except: &[Key],
    ) -> rusqlite::Result<Option<(Vec<api::Device>, Vec<api::Bundle>)>> {
        use murmur::Value;
        use std::collections::HashMap;

        let mut args = vec![Value::Blob(user.to_vec())];
        args.extend(except.iter().map(|key| Value::Blob(key.to_vec())));
        let excluded = if except.is_empty() {
            String::new()
        } else {
            format!(" AND d.device_key NOT IN ({})", vec!["?"; except.len()].join(","))
        };
        // All four statements select from one leader transaction. A replacement can
        // happen before or after it, including when the caller is a lagging follower.
        let eligible = format!(
            "FROM account_device d
            JOIN account_prekey s ON s.device_id=d.id AND s.kind={SIGNED}
            JOIN account_prekey l ON l.device_id=d.id AND l.kind={LAST_RESORT}
            WHERE d.user_id=?1{excluded}"
        );
        let mut batch = vec![
            statement(
                "SELECT device_key,number FROM account_device WHERE user_id=? ORDER BY device_key",
                params![user],
            )?,
            (
                format!(
                    "SELECT d.id,d.device_key,d.registration_id,s.id,s.key,s.signature,l.id,l.key,l.signature
                      {eligible} ORDER BY d.device_key"
                ),
                args.clone(),
            ),
        ];
        for kind in [ONE_TIME, KYBER] {
            batch.push((
                format!(
                    "WITH chosen(device,id) AS MATERIALIZED (
                SELECT d.id,(SELECT min(p.id) FROM account_prekey p WHERE p.device_id=d.id AND p.kind={kind})
                {eligible})
                DELETE FROM account_prekey WHERE kind={kind} AND (device_id,id) IN (SELECT device,id FROM chosen)
                RETURNING device_id,id,key,signature"
                ),
                args.clone(),
            ));
        }
        let results = self.batch(batch).await?;
        let devices = results[0]
            .rows
            .iter()
            .map(|r| Ok(api::Device { key: field(r, 0)?, id: field(r, 1)? }))
            .collect::<rusqlite::Result<Vec<_>>>()?;
        if devices.is_empty() {
            return Ok(None);
        }
        let signed = |r: &[Value], i| -> rusqlite::Result<api::SignedPrekey> {
            Ok(api::SignedPrekey {
                id: field(r, i)?,
                key: field::<Vec<u8>>(r, i + 1)?.into(),
                signature: field::<Vec<u8>>(r, i + 2)?.into(),
            })
        };
        let claims = |rows: &[Vec<Value>]| -> rusqlite::Result<HashMap<DeviceId, api::SignedPrekey>> {
            rows.iter().map(|r| Ok((field(r, 0)?, signed(r, 1)?))).collect()
        };
        let mut one_time = claims(&results[2].rows)?;
        let mut kyber = claims(&results[3].rows)?;
        let mut bundles = Vec::new();
        for r in &results[1].rows {
            let device: DeviceId = field(r, 0)?;
            bundles.push(api::Bundle {
                device_key: field(r, 1)?,
                registration_id: field(r, 2)?,
                signed: signed(r, 3)?,
                one_time: one_time.remove(&device).map(|p| api::Prekey { id: p.id, key: p.key }),
                kyber: kyber.remove(&device).unwrap_or(signed(r, 6)?),
            });
        }
        Ok(Some((devices, bundles)))
    }
}
