//! YoIP – Yo over OyIP: what a Yo carries (core/SPEC.md): the plaintext of a message between Yo devices, a typed content, never
//! free-form bytes. Built on OyIP's frame and control messages (`oyip::seal::control`): a Yo (type 1) with a photo
//! (`With` 4) or a video (`With` 5), and a service's connection (type 14) are Yo's; a name, a receipt, a group's
//! change, a profile key, a probe and a sync are OyIP's control messages, here under the names Yo has always used.

use oy_client::AppContent;
use oyip::seal::control::{self, Control, Frame};
pub use oyip::seal::control::{
    BlobId, GroupKey, GroupTag, KeyedBy, Read, SyncMessage, BLOB_ID_LEN, GROUP_KEY_LEN, MAX_GROUP, MAX_NAME_LEN,
    MAX_READ, TYPE_GROUP, TYPE_PROBE, TYPE_PROBE_REPLY, TYPE_PROFILE, TYPE_PROFILE_KEY, TYPE_RECEIPT, TYPE_SYNC,
    WITH_GROUP, WITH_PROFILE_KEY,
};
pub use oyip::seal::media::Media;
use oyip::Error;
use serde::{Deserialize, Serialize};
use tls_codec::{TlsDeserializeBytes, TlsSerialize, TlsSize};

/// What a Yo carries (spec 3.2, `With`): kinds, sorted, each once. 1-3 (text, link, location) are reserved; 6 and 7
/// (the group, the sender's profile key) are OyIP's.
pub const WITH_PHOTO: u16 = 4;
pub const WITH_VIDEO: u16 = 5;

/// A Yo: with nothing, a photo or a video, to a contact or a group.
pub const TYPE_YO: u16 = 1;
/// Silent, between a user and a service: a connection with another one, `uint8 kind` and its 32-byte code.
pub const TYPE_CONNECT: u16 = 14;
/// The kinds a connection carries (`connect`): connect, end, connected, refused, ended, declined.
pub use crate::connect::{CONNECT, CONNECTED, CONNECT_DECLINED, CONNECT_END, CONNECT_ENDED, CONNECT_REFUSED};

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub enum Content {
    /// A Yo with nothing: the plain message.
    #[default]
    Yo,
    /// A Yo with a photo (JPEG or HEIC).
    Photo(Media),
    /// A Yo with a short video (MP4 or QuickTime), `duration_ms` long.
    Video {
        media: Media,
        duration_ms: u32,
    },
    Profile {
        name: String,
    },
    /// Something from the receiver arrived (spec 3.2). Never shown.
    Receipt,
    /// A group made or changed at the hub: fetch it there. Never shown.
    Group(GroupTag),
    /// The sender's profile key: what the receiver shows the hub so that its deliveries to the sender are a contact's
    /// (spec 3.3). Never shown.
    ProfileKey([u8; 32]),
    Probe([u8; 32]),
    ProbeReply([u8; 32]),
    Sync(SyncMessage),
    /// A connection of a service with another one (`CONNECT_…`) and its code. Never shown.
    Connect {
        kind: u8,
        code: [u8; 32],
    },
    /// A type this version does not know: newer apps may send it.
    Unknown(u16),
}

impl From<Control> for Content {
    fn from(control: Control) -> Self {
        match control {
            Control::Profile { name } => Content::Profile { name },
            Control::Receipt => Content::Receipt,
            Control::Group(tag) => Content::Group(tag),
            Control::ProfileKey(key) => Content::ProfileKey(key),
            Control::Probe(token) => Content::Probe(token),
            Control::ProbeReply(token) => Content::ProbeReply(token),
            Control::Sync(sync) => Content::Sync(sync),
        }
    }
}

impl Content {
    /// The control message it is, if it is one (OyIP's, handled alike by every client).
    pub fn control(&self) -> Option<Control> {
        Some(match self {
            Content::Profile { name } => Control::Profile { name: name.clone() },
            Content::Receipt => Control::Receipt,
            Content::Group(tag) => Control::Group(*tag),
            Content::ProfileKey(key) => Control::ProfileKey(*key),
            Content::Probe(token) => Control::Probe(*token),
            Content::ProbeReply(token) => Control::ProbeReply(*token),
            Content::Sync(sync) => Control::Sync(sync.clone()),
            _ => return None,
        })
    }
}

#[derive(TlsSerialize, TlsDeserializeBytes, TlsSize)]
struct Photo {
    id: BlobId,
    key: [u8; 32],
    sha256: [u8; 32],
    size: u32,
    width: u16,
    height: u16,
}

#[derive(TlsSerialize, TlsDeserializeBytes, TlsSize)]
struct Video {
    photo: Photo,
    duration_ms: u32,
}

impl From<&Media> for Photo {
    fn from(m: &Media) -> Self {
        Photo { id: m.id, key: m.key, sha256: m.sha256, size: m.size, width: m.width, height: m.height }
    }
}

impl From<Photo> for Media {
    fn from(p: Photo) -> Self {
        Media { id: p.id, key: p.key, sha256: p.sha256, size: p.size, width: p.width, height: p.height }
    }
}

/// A Yo's body: empty, or what it carries, sorted by kind, each kind once, at least one. Kinds this version does not
/// know are skipped (the Yo still shows); of a photo and a video, the photo; and the group it goes to, if any.
fn read_yo(body: &[u8]) -> Result<(Content, Option<GroupTag>), Error> {
    let with = control::attachments(body)?;
    let mut content = None;
    for item in &with {
        let data = item.data.as_slice();
        match item.kind {
            WITH_PHOTO => content = content.or(Some(Content::Photo(oyip::decode::<Photo>(data)?.into()))),
            // A video after a photo is not read (spec 3.2): the photo wins.
            WITH_VIDEO if content.is_none() => {
                let Video { photo, duration_ms } = oyip::decode(data)?;
                content = Some(Content::Video { media: photo.into(), duration_ms });
            }
            _ => {}
        }
    }
    Ok((content.unwrap_or(Content::Yo), control::group_in(&with)?))
}

/// The message of before, now Oy's (`oy_client::Message`) with Yo's content.
pub type Message = oy_client::Message<Content>;

impl AppContent for Content {
    fn control(&self) -> Option<Control> {
        Content::control(self)
    }

    fn from_control(control: Control) -> Self {
        control.into()
    }

    fn unknown(&self) -> Option<u16> {
        match self {
            Content::Unknown(kind) => Some(*kind),
            _ => None,
        }
    }

    /// A Yo, with a photo or video or not: what a person sent.
    fn shown(&self) -> bool {
        matches!(self, Content::Yo | Content::Photo(_) | Content::Video { .. })
    }

    fn media(&self) -> Option<&Media> {
        match self {
            Content::Photo(media) | Content::Video { media, .. } => Some(media),
            _ => None,
        }
    }

    fn without_media_key(self) -> Self {
        match self {
            Content::Photo(media) => Content::Photo(oy_client::media::without_key(media)),
            Content::Video { media, duration_ms } => {
                Content::Video { media: oy_client::media::without_key(media), duration_ms }
            }
            content => content,
        }
    }

    /// A service's connection is Yo's to take (`connect`), never a message.
    fn app_only(&self) -> bool {
        matches!(self, Content::Connect { .. })
    }

    fn take(&self, user: &str, host: &mut dyn oy_client::app_only::AppHost<Self>) {
        if let Content::Connect { kind, code } = self {
            crate::connect::taken(user, *kind, *code, self, host);
        }
    }

    /// A content message carries the sender's profile key (`WITH_PROFILE_KEY`) in a Yo's `With` list (spec 3.2);
    /// receipts, names, and group and key messages carry none.
    fn encode(&self, sent_at_ms: u64, group: Option<GroupTag>, profile_key: Option<KeyedBy>) -> Result<Vec<u8>, Error> {
        let key = profile_key.map(|keyed| (WITH_PROFILE_KEY, control::profile_key_data(keyed)));
        let group = group.map(|tag| (WITH_GROUP, oyip::encode(&tag)));
        if group.is_some() && !matches!(self, Content::Yo | Content::Photo(_) | Content::Video { .. }) {
            return Err(Error::Format);
        }
        let (kind, body) = match self {
            Content::Yo => (TYPE_YO, control::attach([group, key].into_iter().flatten().collect())),
            Content::Photo(media) => {
                let photo = (WITH_PHOTO, oyip::encode(&Photo::from(media)));
                (TYPE_YO, control::attach([Some(photo), group, key].into_iter().flatten().collect()))
            }
            Content::Video { media, duration_ms } => {
                let video = (WITH_VIDEO, oyip::encode(&Video { photo: media.into(), duration_ms: *duration_ms }));
                (TYPE_YO, control::attach([Some(video), group, key].into_iter().flatten().collect()))
            }
            Content::Connect { kind, code } => (TYPE_CONNECT, [&[*kind][..], code].concat()),
            Content::Unknown(_) => return Err(Error::Unsupported),
            other => Content::control(other).expect("a control message").encode()?,
        };
        Ok(Frame::new(sent_at_ms, kind, body).encode())
    }

    /// The sender's profile key a message carries, with its generation, if it does: only a Yo carries one.
    fn profile_key_of(bytes: &[u8]) -> Option<KeyedBy> {
        let frame = Frame::decode(bytes).ok()?;
        let body = frame.body.as_slice();
        if frame.kind != TYPE_YO || body.is_empty() {
            return None;
        }
        control::profile_key_in(&control::attachments(body).ok()?)
    }

    fn decode(bytes: &[u8]) -> Result<(u64, Option<GroupTag>, Self), Error> {
        let frame = Frame::decode(bytes)?;
        let body = frame.body.as_slice();
        let mut group = None;
        let content = match frame.kind {
            TYPE_YO => {
                let (content, tag) = read_yo(body)?;
                group = tag;
                content
            }
            TYPE_CONNECT => {
                let (kind, code) = body.split_first().ok_or(Error::Format)?;
                Content::Connect { kind: *kind, code: code.try_into().map_err(|_| Error::Format)? }
            }
            other => match Control::decode(other, body)? {
                Some(control) => control.into(),
                None => Content::Unknown(other),
            },
        };
        Ok((frame.sent_at, group, content))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use oyip::seal::control::With;

    fn wire(kind: u16, body: Vec<u8>) -> Vec<u8> {
        Frame::new(5, kind, body).encode()
    }

    fn with_list(with: Vec<With>) -> Vec<u8> {
        control::attach(with.into_iter().map(|w| (w.kind, w.data.as_slice().to_vec())).collect())
    }

    #[test]
    fn a_video_after_a_photo_is_not_read() {
        let photo = Photo { id: [1; 16], key: [2; 32], sha256: [3; 32], size: 9, width: 1, height: 1 };
        let with = with_list(vec![
            With { kind: WITH_PHOTO, data: oyip::encode(&photo).into() },
            With { kind: WITH_VIDEO, data: vec![0xff; 3].into() },
        ]);
        let (content, _) = read_yo(&with).unwrap();
        assert!(matches!(content, Content::Photo(_)));
    }
    use proptest::prelude::*;

    fn media(n: u8) -> Media {
        Media { id: [n; 16], key: [n + 1; 32], sha256: [n + 2; 32], size: 300_000, width: 1200, height: 1600 }
    }

    #[test]
    fn a_yo_carries_a_photo_or_a_video() {
        for (content, len) in
            [(Content::Photo(media(1)), 108), (Content::Video { media: media(2), duration_ms: 9_500 }, 112)]
        {
            let message = Message { sent_at_ms: 7, group: None, content };
            let bytes = message.encode().unwrap();
            assert_eq!(Message::decode(&bytes).unwrap(), message);
            assert_eq!(bytes.len(), len, "spec 3.2; in the smallest envelope");
        }
        // The key never shows in a log.
        assert!(!format!("{:?}", Content::Photo(media(1))).contains("key"));
    }

    #[test]
    fn what_a_yo_carries_is_strict_and_unknown_kinds_are_skipped() {
        let yo = |with: Vec<With>| {
            let body = oyip::encode(&with);
            // The list as OyIP encodes it: the vector of `With`, length-prefixed.
            wire(TYPE_YO, body)
        };
        let photo = || With { kind: WITH_PHOTO, data: oyip::encode(&Photo::from(&media(3))).into() };
        let other = |kind| With { kind, data: vec![1, 2, 3].into() };
        // Unknown kinds around a photo: the photo.
        let decoded = Message::decode(&yo(vec![other(1), photo(), other(99)])).unwrap();
        assert_eq!(decoded.content, Content::Photo(media(3)));
        // Nothing known: a plain Yo.
        assert_eq!(Message::decode(&yo(vec![other(99)])).unwrap().content, Content::Yo);
        // The sender's profile key on a Yo: read beside it, skipped by `decode` (and so by apps before it).
        let group = GroupTag { key: [3; 32], revision: 2 };
        let keyed = Message { sent_at_ms: 5, group: Some(group), content: Content::Photo(media(3)) };
        let bytes = keyed.encode_with_key(Some(([7; 32], 3))).unwrap();
        assert_eq!(Message::decode(&bytes).unwrap(), keyed);
        assert_eq!(Message::profile_key_of(&bytes), Some(([7; 32], 3)));
        assert_eq!(Message::profile_key_of(&keyed.encode().unwrap()), None);
        let plain = Message { sent_at_ms: 5, group: None, content: Content::Yo };
        let bytes = plain.encode_with_key(Some(([8; 32], 1))).unwrap();
        assert_eq!(Message::decode(&bytes).unwrap(), plain, "a plain Yo with only the key is a plain Yo");
        assert_eq!(Message::profile_key_of(&bytes), Some(([8; 32], 1)));
        assert_eq!(bytes.len(), 53, "spec 3.2: 13 bytes, 53 with the key");
        let receipt = Message { sent_at_ms: 5, group: None, content: Content::Receipt };
        assert_eq!(
            receipt.encode_with_key(Some(([8; 32], 1))).unwrap(),
            receipt.encode().unwrap(),
            "no key on a receipt"
        );
        // An empty list, a kind twice, out of order, a short photo: refused.
        assert!(Message::decode(&yo(vec![])).is_err());
        assert!(Message::decode(&yo(vec![photo(), photo()])).is_err());
        assert!(Message::decode(&yo(vec![other(99), photo()])).is_err());
        assert!(Message::decode(&yo(vec![With { kind: WITH_PHOTO, data: vec![0; 10].into() }])).is_err());
    }

    #[test]
    fn a_group_yo_and_a_group_round_trip() {
        let tag = GroupTag { key: [9; 32], revision: 3 };
        for content in [Content::Yo, Content::Photo(media(1)), Content::Video { media: media(2), duration_ms: 1 }] {
            let message = Message { sent_at_ms: 9, group: Some(tag), content };
            assert_eq!(Message::decode(&message.encode().unwrap()).unwrap(), message);
        }
        let message = Message { sent_at_ms: 9, group: None, content: Content::Group(tag) };
        assert_eq!(Message::decode(&message.encode().unwrap()).unwrap(), message);
        // The key never shows in a log; a group on a profile: refused.
        assert!(!format!("{tag:?}").contains("[9"));
        let profile = Content::Profile { name: "A".into() };
        assert_eq!(Message { sent_at_ms: 9, group: Some(tag), content: profile }.encode(), Err(Error::Format));
    }

    #[test]
    fn a_yo_is_tiny() {
        let bytes = Message { sent_at_ms: 1, group: None, content: Content::Yo }.encode().unwrap();
        assert_eq!(bytes.len(), 2 + 8 + 2 + 1);
    }

    #[test]
    fn unknown_types_are_reported_not_refused() {
        assert_eq!(Message::decode(&wire(99, vec![1, 2])).unwrap().content, Content::Unknown(99));
    }

    #[test]
    fn refuses_bad_names() {
        for name in ["", "THIS NAME IS FAR TOO LONG FOR A YO NAME", "a\nb"] {
            let message = Message { sent_at_ms: 0, group: None, content: Content::Profile { name: name.into() } };
            assert_eq!(message.encode(), Err(Error::Format));
        }
    }

    /// The bytes of every kind, as the content of before (yoip's, protocol/content.rs) wrote them: Yo and OyIP split
    /// the code, never the wire.
    #[test]
    fn the_wire_is_the_one_of_before() {
        let golden: [(Content, &str); 4] = [
            (Content::Yo, "00010000000000000007000100"),
            (Content::Receipt, "00010000000000000007000600"),
            (Content::Probe([1; 32]), "00010000000000000007000b20".to_owned().leak()),
            (Content::Connect { kind: 2, code: [3; 32] }, "00010000000000000007000e21".to_owned().leak()),
        ];
        for (content, prefix) in golden {
            let bytes = Message { sent_at_ms: 7, group: None, content }.encode().unwrap();
            let hex: String = bytes.iter().map(|b| format!("{b:02x}")).collect();
            assert!(hex.starts_with(prefix), "{hex} vs {prefix}");
        }
    }

    proptest! {
        #[test]
        fn never_panics(bytes in proptest::collection::vec(any::<u8>(), 0..300)) {
            let _ = Message::decode(&bytes);
        }
    }
}

#[cfg(test)]
mod seen_tests {
    use super::*;

    #[test]
    fn seen_bodies_are_exact_and_unknown_kinds_are_skipped() {
        for seen in [
            SyncMessage::Read(vec![
                Read { user: Some([3; 16]), group: None, through_sent_at: 10 },
                Read { user: None, group: Some([4; 32]), through_sent_at: 11 },
            ]),
            SyncMessage::StorageChanged,
            SyncMessage::Unknown(42, vec![1, 2]),
        ] {
            let message = Message { sent_at_ms: 1, group: None, content: Content::Sync(seen) };
            assert_eq!(Message::decode(&message.encode().unwrap()).unwrap(), message);
        }
        // The fuzzer's find: a kind this version does not know encodes back as it came.
        let mut found = vec![0, 1, 0x10, 0, 0, 0x10, 0, 0, 0, 0, 0, 0x0d];
        found.extend([0x1d; 29]);
        found.push(0);
        let message = Message::decode(&found).unwrap();
        assert!(matches!(message.content, Content::Sync(SyncMessage::Unknown(0x1d, _))));
        assert_eq!(Message::decode(&message.encode().unwrap()).unwrap(), message);
    }
}
