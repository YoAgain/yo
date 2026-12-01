//! Optional local diagnostics. A send can flush somebody else's earlier outbox
//! entry. Join by the saved inner ciphertext, never by request order or time.
use super::*;
use yoip::protocol::{content::Message, envelope::Plain};

type MediaId = [u8; 16];
type Digest = [u8; 32];
pub(super) type FirstInbox = HashMap<MediaId, (Digest, Instant)>;

pub(super) struct InboxRead {
    start: Instant,
    end: Instant,
    hub: usize,
    status: u16,
    rows: usize,
}

#[derive(Default)]
pub(super) struct Receipts {
    secrets: Mutex<HashMap<String, [u8; 32]>>,
    payloads: Mutex<HashMap<Digest, MediaId>>,
    envelopes: Mutex<HashMap<Digest, MediaId>>,
    accepted: Mutex<HashMap<Digest, Instant>>,
    first_accepted: Mutex<HashMap<(String, MediaId), Instant>>,
    pub(super) deleted: Mutex<BTreeSet<String>>,
    pub(super) blob_acks: Mutex<BTreeSet<String>>,
}

impl Receipts {
    pub(super) fn saved(&self, state: &yo_core::state::State) {
        if state.user_id.len() != 32 {
            return;
        }
        let path = api::deliver_path(&yo_tests::user_id(&state.user_id));
        self.secrets.lock().unwrap().insert(path, state.account_secret);
        let mut payloads = self.payloads.lock().unwrap();
        for entry in &state.outbox {
            let Ok(plain) = yoip::decode::<Plain>(&entry.plain) else { continue };
            let Ok(message) = Message::decode(plain.content.as_slice()) else { continue };
            let (Content::Photo(media) | Content::Video { media, .. }) = message.content else { continue };
            for p in &entry.payloads {
                payloads.insert(yoip::sha256(&p.payload), media.id);
            }
        }
    }

    pub(super) fn posting(&self, path: &str, body: &[u8]) -> Vec<Digest> {
        let Some(key) = self.secrets.lock().unwrap().get(path).copied() else { return Vec::new() };
        let Ok(post) = yoip::decode::<api::Copies>(body) else { return Vec::new() };
        let mut posted = Vec::new();
        for copy in post.copies {
            let bytes = copy.envelope.as_slice();
            let Ok((payload, _)) = yo_core::sealed::testing::open(&key, bytes) else { continue };
            if let Some(id) = self.payloads.lock().unwrap().get(&yoip::sha256(&payload)).copied() {
                let digest = yoip::sha256(bytes);
                self.envelopes.lock().unwrap().insert(digest, id);
                posted.push(digest);
            }
        }
        posted
    }

    pub(super) fn accepted(&self, path: &str, posted: &[Digest], at: Instant) {
        let mut accepted = self.accepted.lock().unwrap();
        let envelopes = self.envelopes.lock().unwrap();
        let mut first = self.first_accepted.lock().unwrap();
        for &digest in posted {
            first.entry((path.to_owned(), envelopes[&digest])).and_modify(|t| *t = at.min(*t)).or_insert(at);
            accepted.entry(digest).and_modify(|t| *t = at.min(*t)).or_insert(at);
        }
    }

    pub(super) fn inbox(&self, proc_: &Proc, response: &Response, started: Instant, at: Instant, hub: usize) {
        let Ok(inbox) = yoip::decode::<api::Inbox>(&response.body) else { return };
        proc_.inbox_reads.lock().unwrap().push(InboxRead {
            start: started, end: at, hub, status: response.status, rows: inbox.items.len(),
        });
        let envelopes = self.envelopes.lock().unwrap();
        let mut first = proc_.first_inbox.lock().unwrap();
        for item in inbox.items {
            let digest = yoip::sha256(item.envelope.as_slice());
            if let Some(&id) = envelopes.get(&digest) {
                first.entry(id).or_insert((digest, at));
            }
        }
    }

    pub(super) fn describe(
        &self,
        proc_: &Proc,
        id: MediaId,
        starts: impl Iterator<Item = Instant>,
        sent: Instant,
    ) -> String {
        let first = proc_.first_inbox.lock().unwrap().get(&id).copied();
        let Some((digest, seen)) = first else { return "no matching raw inbox envelope".into() };
        let Some(accepted) = self.accepted.lock().unwrap().get(&digest).copied() else {
            return "no matching real 202 response".into();
        };
        let user = proc_.user.lock().unwrap().clone();
        if user.len() != 32 {
            return "recipient unavailable".into();
        }
        let path = api::deliver_path(&yo_tests::user_id(&user));
        let Some(first) = self.first_accepted.lock().unwrap().get(&(path, id)).copied() else {
            return "no recipient 202".into();
        };
        let mut counts = [0; 4];
        for t in starts {
            counts[if t < first {
                0
            } else if t < accepted {
                1
            } else if t < seen {
                2
            } else {
                3
            }] += 1;
        }
        let reads = proc_.inbox_reads.lock().unwrap();
        let earlier: Vec<_> = reads.iter().filter(|read| read.start >= accepted && read.end < seen)
            .map(|read| (read.hub + 1, read.status, read.rows)).collect();
        let event_after_raw = seen.elapsed().as_millis();
        format!("first_202_after_start_ms={} raw_inbox_after_matching_202_ms={} misses_before_first_202={} between_posts={} before_raw_inbox={} after_raw_inbox={} event_after_raw_ms={event_after_raw} intervening_inbox_hub_status_rows={earlier:?}",
            first.saturating_duration_since(sent).as_millis(), seen.saturating_duration_since(accepted).as_millis(), counts[0], counts[1], counts[2], counts[3])
    }
}
