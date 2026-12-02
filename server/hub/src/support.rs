//! Help (spec 4): what a phone tells the operator about the app, by a random install id (`Yo-Install`), never by
//! the account and never signed: messages to the operator and their thread, reports of users, crash and error
//! reports. Messages are plain text to the hub, not end-to-end encrypted (spec 4). A test robot's (`robot_ranges`)
//! are answered `204` and dropped.

use crate::db::Install;
use crate::error::{refuse, Res};
use crate::request::{bad, header, Hubs, Peer};
use crate::{blobs, now_ms, Hub};
use axum::extract::State;
use axum::http::{HeaderMap, StatusCode};
use bytes::Bytes;
use yoip::{decode, encode, net::api};

/// The request's install id: `Yo-Install`, 32 lowercase hex digits.
fn install(headers: &HeaderMap) -> Res<Install> {
    header(headers, api::HEADER_INSTALL).filter(|text| api::install_valid(text)).and_then(blobs::unhex).ok_or_else(bad)
}

/// The install id of a request limited by its address, as every unsigned one (spec 4.1).
pub(crate) fn limited(hub: &Hub, peer: Peer, headers: &HeaderMap) -> Res<Install> {
    let install = install(headers)?;
    hub.limit_anonymous(peer.0, headers)?;
    Ok(install)
}

/// `POST /v1/help/report`: a user reported, for the operator to review; the reporter is the install id.
pub(crate) async fn post_report(State(hub): Hubs, peer: Peer, headers: HeaderMap, body: Bytes) -> Res<StatusCode> {
    if hub.robot(peer.0, &headers) {
        return Ok(StatusCode::NO_CONTENT);
    }
    let request: api::Report = decode(&body)?;
    if !(api::REPORT_SPAM..=api::REPORT_OTHER).contains(&request.reason) {
        return Err(bad());
    }
    let install = limited(&hub, peer, &headers)?;
    // Whether the reported user exists, as the mesh has it now: not "no such user" for a new one, and no report kept
    // for an account deleted meanwhile (its cleanup has run).
    hub.db.fresh().await?;
    if !hub.db.report(&install, &request.user_id, request.reason, now_ms()).await? {
        return Err(refuse(StatusCode::NOT_FOUND));
    }
    Ok(StatusCode::NO_CONTENT)
}

/// `POST /v1/help/messages`: a message to the operator. `429`: the day's are used up, or the thread is full.
pub(crate) async fn post_message(State(hub): Hubs, peer: Peer, headers: HeaderMap, body: Bytes) -> Res<StatusCode> {
    if hub.robot(peer.0, &headers) {
        return Ok(StatusCode::NO_CONTENT);
    }
    let request: api::Feedback = decode(&body)?;
    let (text, app_version) = request.check().map_err(|_| bad())?;
    let install = limited(&hub, peer, &headers)?;
    hub.db.support_message(&install, text, app_version, now_ms())?.done()?;
    Ok(StatusCode::NO_CONTENT)
}

/// `GET /v1/help/messages`: the install's thread with the operator, empty before its first message.
pub(crate) async fn get_messages(State(hub): Hubs, peer: Peer, headers: HeaderMap) -> Res<Vec<u8>> {
    let install = limited(&hub, peer, &headers)?;
    Ok(encode(&hub.db.support_thread(&install)?))
}

/// `POST /v1/help/read`: the operator's answers read, up to an id.
pub(crate) async fn post_read(State(hub): Hubs, peer: Peer, headers: HeaderMap, body: Bytes) -> Res<StatusCode> {
    let install = install(&headers)?;
    let request: api::SupportRead = decode(&body)?;
    if request.through > i64::MAX as u64 {
        return Err(bad());
    }
    hub.limit_anonymous(peer.0, &headers)?;
    hub.db.support_read(&install, true, request.through, now_ms())?;
    Ok(StatusCode::NO_CONTENT)
}

impl crate::murmur::Store {
    pub(crate) async fn store_report(
        &self,
        install: &Install,
        user: &yoip::UserId,
        reason: u8,
        now: u64,
    ) -> rusqlite::Result<()> {
        let value = serde_json::json!({"reporter":blobs::hex(install),"reported_id":blobs::hex(user),"reason":reason,"created_at":now});
        let id = format!("{}/{}/{now}/{reason}", blobs::hex(user), blobs::hex(install));
        self.handle
            .put_stray("support_report", murmur::Row { id, value: value.to_string(), blob: None }, &[])
            .await
            .map_err(crate::murmur::sql_err)
    }

    pub(crate) async fn clear_reports(&self, user: &yoip::UserId) -> rusqlite::Result<()> {
        let params = [blobs::hex(user).into()];
        loop {
            let page = self
                .handle
                .query_stray("support_report", "reported_id=?", &params, "id", 128, &[])
                .await
                .map_err(crate::murmur::sql_err)?;
            if page.rows.is_empty() {
                return crate::db::cleared(page.complete);
            }
            for row in page.rows {
                self.delete_found("support_report", &row.id).await?;
            }
        }
    }
}
