//! Three Yo hub processes on Murmur (real TCP on localhost, invite+join):
//! register, prekeys (take without duplicates), send at A / fetch at C / ack everywhere,
//! blob upload at A / download & delete at C, concurrent username race, and device limits.

use libsignal_protocol::KeyPair;
use sha2::{Digest, Sha256};
use std::collections::HashSet;
use std::fs;
use std::path::PathBuf;
use std::process::{Child, Command};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;
use tokio::net::TcpListener;
use yo_hub::now_ms;
use yoip::net::{api, cert, devices, handle::Handle, request};

static SEQ: AtomicU64 = AtomicU64::new(0);
const REGIONS: [&str; 3] = ["eu", "us", "ap"];

struct MurmCluster {
    root: PathBuf,
    hubs: Vec<Child>,
    urls: Vec<String>,
}

impl Drop for MurmCluster {
    fn drop(&mut self) {
        for hub in &mut self.hubs {
            let _ = hub.kill();
            let _ = hub.wait();
        }
        let _ = fs::remove_dir_all(&self.root);
    }
}

async fn wait_until(timeout: Duration, mut pred: impl FnMut() -> bool) {
    tokio::time::timeout(timeout, async {
        while !pred() {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await
    .expect("timed out waiting for Murmur cluster condition");
}

impl MurmCluster {
    async fn start(add_devices: bool) -> Self {
        let seq = SEQ.fetch_add(1, Ordering::Relaxed);
        let root = std::env::temp_dir().join(format!("yo-murm-test-{}-{seq}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).unwrap();

        let bin = env!("CARGO_BIN_EXE_yo-hub");
        let keys = root.join("keys");
        assert!(Command::new(bin).env_clear().arg("test-keys").arg(&keys).status().unwrap().success());
        let mut cluster = Self { root: root.clone(), hubs: vec![], urls: vec![] };
        for (i, region) in REGIONS.iter().enumerate() {
            let mut config: toml::Table = toml::from_str(include_str!("../murmur.toml")).unwrap();
            let node = config["node"].as_table_mut().unwrap();
            node.insert("id".into(), format!("hub-{i}").into());
            node.insert("zone".into(), (*region).into());
            node.insert("listen".into(), "127.0.0.1:0".into());
            node.insert("data_dir".into(), format!("../hub-{i}").into());
            let config_dir = root.join(format!("config-{i}"));
            fs::create_dir(&config_dir).unwrap();
            let path = config_dir.join("murmur.toml");
            fs::write(&path, toml::to_string(&config).unwrap()).unwrap();
            let socket = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let addr = socket.local_addr().unwrap();
            let url = format!("http://{addr}");
            // Pass the reserved listener as systemd would, so another cluster cannot claim the port.
            let fd = std::os::fd::OwnedFd::from(socket.into_std().unwrap());
            let mut cmd = Command::new("/bin/sh");
            cmd.args(["-c", r#"exec "$0" 3<&0 </dev/null"#, bin]).stdin(std::process::Stdio::from(fd));
            let hub_config = config_dir.join("hub.toml");
            fs::write(&hub_config, format!("listen = \"{addr}\"\n[mail]\nenabled = true\n")).unwrap();
            cmd.env_clear()
                .env("LISTEN_PID", std::process::id().to_string())
                .env("LISTEN_FDS", "1")
                .current_dir(&root)
                .env("TOKIO_WORKER_THREADS", "2")
                .env("YO_CONFIG", hub_config)
                .env("YO_DB", ":memory:")
                .env("YO_LIMITS", "unlimited")
                .env("YO_ADD_DEVICES", if add_devices { "1" } else { "0" })
                .env("YO_BLOB_DIR", root.join(format!("blobs-{i}")))
                .env("YO_BLOB_MIN_FREE_MB", "0")
                .env("YO_HUB_KEY_FILE", keys.join("hub.key"))
                .env("YO_SERVER_CERT_FILE", keys.join("server.cert"))
                .env("YO_ZK_PARAMS_FILE", keys.join("zk.params"));
            if i == 0 {
                cmd.env("YO_MURMUR_NEW_MESH", "1");
            } else {
                let token = cluster.command(i - 1, &["invite"]);
                cmd.env("YO_MURMUR_JOIN", token.trim());
            }
            cluster.hubs.push(cmd.spawn().unwrap());
            tokio::time::timeout(Duration::from_secs(25), async {
                loop {
                    assert!(cluster.hubs[i].try_wait().unwrap().is_none(), "hub {i} exited before listening");
                    if reqwest::get(&url).await.is_ok_and(|response| response.status().is_success()) {
                        break;
                    }
                    tokio::time::sleep(Duration::from_millis(40)).await;
                }
            })
            .await
            .unwrap();
            cluster.urls.push(url);
        }
        cluster
    }

    fn command(&self, i: usize, args: &[&str]) -> String {
        let output = Command::new(env!("CARGO_BIN_EXE_yo-hub"))
            .env_clear()
            .env("TOKIO_WORKER_THREADS", "1")
            .args(args)
            .arg("--config")
            .arg(self.root.join(format!("config-{i}")))
            .output()
            .unwrap();
        assert!(output.status.success(), "{args:?}: {}", String::from_utf8_lossy(&output.stderr));
        String::from_utf8(output.stdout).unwrap()
    }

    fn status(&self, i: usize) -> serde_json::Value {
        let output = self.command(i, &["status", "--json"]);
        assert_eq!(output.lines().count(), 1);
        serde_json::from_str(&output).unwrap()
    }

    fn db(&self, i: usize, name: &str) -> rusqlite::Connection {
        rusqlite::Connection::open_with_flags(
            self.root.join(format!("hub-{i}/{name}.db")),
            rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY,
        )
        .unwrap()
    }
}

#[tokio::test]
async fn operator_status_and_leader_leave() {
    let mut cluster = MurmCluster::start(false).await;
    let mut leader = None;
    wait_until(Duration::from_secs(20), || {
        let mut followers = 0;
        leader = None;
        for (i, zone) in REGIONS.iter().enumerate() {
            let st = cluster.status(i);
            assert_eq!(st["id"], format!("hub-{i}"));
            assert_eq!(st["zone"], *zone);
            let members = st["members"].as_array().unwrap();
            if !REGIONS.iter().enumerate().all(|(j, z)| {
                members.iter().any(|m| m["id"] == format!("hub-{j}") && m["zone"] == *z && m["reachable"] == true)
            }) {
                return false;
            }
            assert_eq!(st["media"], serde_json::json!({"starts_in": 0, "done": 0, "total": 0}));
            assert_eq!(st["pending_parity_copies"], 0);
            let done = st["sync"]["done"].as_u64().unwrap();
            let total = st["sync"]["total"].as_u64().unwrap();
            assert_eq!(st["lag"], total - done);
            if done == 0 || done != total {
                return false;
            }
            match st["role"].as_str().unwrap() {
                "leader" => {
                    leader = Some(i);
                }
                "follower" => followers += 1,
                "learner" => (),
                other => panic!("unknown role {other}"),
            }
        }
        followers == 2 && leader.is_some()
    })
    .await;
    let old = leader.unwrap();
    let uploader = Phone::register_with_prekeys(&cluster.urls[old], "uploader", [4; 16], 1).await;
    let blob_id = [0x42; 16];
    let payload = b"handoff test payload";
    uploader.upload_blob(&cluster.urls[old], blob_id, 1, payload).await;
    wait_until(Duration::from_secs(10), || {
        (0..3)
            .filter(|&i| {
                let media = &cluster.status(i)["media"];
                media["total"] == 1 && media["done"] == 1
            })
            .count()
            >= 2
    })
    .await;
    assert_eq!(cluster.command(old, &["leave"]).trim(), "ok");
    wait_until(Duration::from_secs(10), || cluster.hubs[old].try_wait().unwrap().is_some_and(|s| s.success())).await;
    cluster.command(old, &["leave"]);
    wait_until(Duration::from_secs(15), || {
        (0..3).filter(|i| *i != old).any(|i| {
            let st = cluster.status(i);
            st["role"] == "leader"
                && st["members"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .any(|m| m["id"] == format!("hub-{old}") && m["reachable"] == false)
        })
    })
    .await;
    let survivor = &cluster.urls[(old + 1) % 3];
    let response = reqwest::get(format!("{survivor}{}", api::blob_path(&blob_id))).await.unwrap();
    assert_eq!(response.error_for_status().unwrap().bytes().await.unwrap().as_ref(), payload);
}

fn public(pair: &KeyPair) -> [u8; 32] {
    pair.public_key.public_key_bytes().try_into().unwrap()
}

fn signed_prekey(id: u32) -> api::SignedPrekey {
    api::SignedPrekey { id, key: vec![(id & 0xff) as u8; 32].into(), signature: vec![0x5a; 64].into() }
}

fn build_register_body(
    account: &KeyPair,
    auth: &KeyPair,
    device_id: [u8; 16],
    device_key: [u8; 32],
    name: &str,
    prekeys: api::Prekeys,
) -> Vec<u8> {
    let handle = Handle::username(name);
    let sign =
        |msg: &[u8]| (*account.private_key.calculate_signature(msg, &mut rand::rng()).unwrap()).try_into().unwrap();
    let cert =
        cert::DeviceCertificate { account_key: public(account), signature: sign(&cert::to_be_signed(&device_key)) };
    let body = api::Register {
        username: handle.value.clone(),
        attest: None,
        device: api::NewDevice {
            device_id,
            device_key,
            auth_key: public(auth),
            certificate: cert.to_bytes().into(),
            push: api::Push::none(),
            registration_id: 1,
            proof: sign(&api::registration_to_be_signed(&handle, &device_id, &device_key, &public(auth))),
            prekeys,
        },
    };
    yoip::encode(&body)
}

struct Phone {
    user: yoip::UserId,
    device: yoip::DeviceId,
    hash: [u8; 32],
    auth: KeyPair,
    last_time: AtomicU64,
}

impl Phone {
    async fn register_with_prekeys(url: &str, name: &str, device_id: [u8; 16], one_time_count: u32) -> Self {
        let account = KeyPair::generate(&mut rand::rng());
        let auth = KeyPair::generate(&mut rand::rng());
        let device_key = public(&KeyPair::generate(&mut rand::rng()));
        let prekeys = api::Prekeys {
            signed: Some(signed_prekey(1)),
            last_resort: Some(signed_prekey(2)),
            one_time: (10..10 + one_time_count)
                .map(|id| api::Prekey { id, key: vec![(id & 0xff) as u8; 32].into() })
                .collect(),
            kyber: (100..100 + one_time_count).map(signed_prekey).collect(),
        };
        let encoded = build_register_body(&account, &auth, device_id, device_key, name, prekeys);
        let bytes = reqwest::Client::new()
            .post(format!("{url}{}", api::REGISTER))
            .body(encoded)
            .send()
            .await
            .unwrap()
            .error_for_status()
            .unwrap()
            .bytes()
            .await
            .unwrap();
        let user = yoip::decode::<api::Registered>(&bytes).unwrap().user_id;
        Self {
            user,
            device: device_id,
            hash: devices::hash(&public(&account), &[device_key]),
            auth,
            last_time: AtomicU64::new(0),
        }
    }

    fn next_time(&self) -> u64 {
        let now = now_ms();
        let mut prev = self.last_time.load(Ordering::Relaxed);
        loop {
            let next = now.max(prev + 1);
            match self.last_time.compare_exchange_weak(prev, next, Ordering::Relaxed, Ordering::Relaxed) {
                Ok(_) => return next,
                Err(actual) => prev = actual,
            }
        }
    }

    fn headers_for_hash(&self, method: &str, path: &str, body_hash: &[u8; 32]) -> [(&'static str, String); 3] {
        let time = self.next_time();
        let data = request::to_be_signed_hash(method, path, time, body_hash);
        let sig = self.auth.private_key.calculate_signature(&data, &mut rand::rng()).unwrap();
        [
            (request::HEADER_TIME, time.to_string()),
            (request::HEADER_SIGNATURE, yoip::b64(&sig)),
            (request::HEADER_DEVICE, yoip::b64(&self.device)),
        ]
    }

    fn headers(&self, method: &str, path: &str, body: &[u8]) -> [(&'static str, String); 3] {
        let hash: [u8; 32] = Sha256::digest(body).into();
        self.headers_for_hash(method, path, &hash)
    }

    async fn signed(&self, url: &str, method: reqwest::Method, path: &str, body: Vec<u8>) -> reqwest::Response {
        let headers = self.headers(method.as_str(), path, &body);
        let mut req = reqwest::Client::new().request(method, format!("{url}{path}"));
        for (k, v) in headers {
            req = req.header(k, v);
        }
        req.body(body).send().await.unwrap()
    }

    async fn inbox(&self, url: &str, wait: u64) -> api::Inbox {
        let resp = self.signed(url, reqwest::Method::GET, &api::inbox_path(wait), vec![]).await;
        assert_eq!(resp.status(), 200);
        yoip::decode(&resp.bytes().await.unwrap()).unwrap()
    }

    async fn ack(&self, url: &str, ids: Vec<u64>) {
        let resp = self.signed(url, reqwest::Method::POST, api::INBOX_ACK, yoip::encode(&api::Ack { ids })).await;
        assert_eq!(resp.status(), 204);
    }

    async fn lookup_prekey(&self, url: &str, target: yoip::UserId) -> api::LookupResult {
        let body = yoip::encode(&api::Lookup {
            handle: Handle::user(&target),
            flags: api::LOOKUP_PREKEYS,
            except: Vec::new(),
        });
        let resp = self.signed(url, reqwest::Method::POST, api::LOOKUP, body).await;
        {
            let st = resp.status();
            if st != 200 {
                let b = resp.text().await.unwrap_or_default();
                panic!("lookup status {st}: {b}");
            }
        }
        yoip::decode(&resp.bytes().await.unwrap()).unwrap()
    }

    async fn deliver_to(url: &str, recipient: &Phone, marker: u8) {
        let mut body = vec![yoip::protocol::envelope::SEALED; 1024];
        body[1] = marker;
        let resp = reqwest::Client::new()
            .post(format!("{url}{}/{}", api::INBOX, yoip::b64(&recipient.user)))
            .header(api::HEADER_DEVICES, yoip::b64(&recipient.hash))
            .body(body)
            .send()
            .await
            .unwrap();
        assert_eq!(resp.status(), 202);
    }

    async fn upload_blob(&self, url: &str, blob_id: [u8; 16], fetches: u32, payload: &[u8]) {
        let path = format!("{}/{}?fetches={fetches}", api::BLOBS, yoip::b64(&blob_id));
        let body_hash: [u8; 32] = Sha256::digest(payload).into();
        let headers = self.headers_for_hash("PUT", &path, &body_hash);
        let mut req = reqwest::Client::new()
            .put(format!("{url}{path}"))
            .header(reqwest::header::CONTENT_LENGTH, payload.len().to_string())
            .header(api::HEADER_BODY_HASH, yoip::b64(&body_hash));
        for (k, v) in headers {
            req = req.header(k, v);
        }
        let resp = req.body(payload.to_vec()).send().await.unwrap();
        assert_eq!(resp.status(), 201);
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn three_hubs_register_prekeys_mail_blobs_and_username_race() {
    let mut cluster = MurmCluster::start(false).await;
    let [url_a, url_b, url_c] = [&cluster.urls[0], &cluster.urls[1], &cluster.urls[2]];

    // 1. Register Alice at hub A (with 12 one-time + 12 kyber prekeys) and Bob at hub B.
    let alice = Arc::new(Phone::register_with_prekeys(url_a, "alice", [1; 16], 12).await);
    let bob = Arc::new(Phone::register_with_prekeys(url_b, "bob", [2; 16], 4).await);

    // Wait briefly for coordinated registration to be visible on all 3 hubs.
    let client = reqwest::Client::new();
    for url in [url_a, url_b, url_c] {
        wait_until(Duration::from_secs(5), || {
            (0..3).all(|i| {
                cluster.db(i, "app").query_row("SELECT count(*) FROM account", [], |r| r.get::<_, i64>(0)).unwrap_or(0)
                    == 2
            })
        })
        .await;
        let st = client.get(format!("{url}/v1/username/alice")).send().await.unwrap().status();
        assert_eq!(st, 409, "alice must appear taken on {url}");
    }

    // 2. Prekeys: concurrent lookups of Alice across all 3 hubs MUST NEVER hand out any one-time or kyber key twice!
    let mut lookup_tasks = Vec::new();
    for i in 0..12usize {
        let bob = Arc::clone(&bob);
        let url = cluster.urls[i % 3].clone();
        let target = alice.user;
        lookup_tasks.push(tokio::spawn(async move { bob.lookup_prekey(&url, target).await }));
    }
    let mut seen_ot = HashSet::new();
    let mut seen_kyber = HashSet::new();
    for t in lookup_tasks {
        let res = t.await.unwrap();
        assert_eq!(res.bundles.len(), 1);
        let bundle = &res.bundles[0];
        if let Some(ot) = &bundle.one_time {
            assert!(seen_ot.insert(ot.id), "one-time prekey {} handed out twice!", ot.id);
        }
        if bundle.kyber.id != 2 {
            assert!(seen_kyber.insert(bundle.kyber.id), "kyber prekey {} handed out twice!", bundle.kyber.id);
        }
    }
    assert_eq!(seen_ot.len(), 12, "all 12 one-time prekeys must be dispensed across hubs");
    assert_eq!(seen_kyber.len(), 12, "all 12 kyber prekeys must be dispensed across hubs");

    // Upload fresh prekeys at hub C and verify lookup at hub A sees them.
    let fresh_prekeys = api::Prekeys {
        signed: None,
        last_resort: None,
        one_time: vec![api::Prekey { id: 500, key: vec![0x77; 32].into() }],
        kyber: vec![signed_prekey(501)],
    };
    let resp = alice.signed(url_c, reqwest::Method::PUT, api::PREKEYS, yoip::encode(&fresh_prekeys)).await;
    assert_eq!(resp.status(), 204);
    let after_upload = bob.lookup_prekey(url_a, alice.user).await;
    assert_eq!(after_upload.bundles[0].one_time.as_ref().map(|p| p.id), Some(500));
    assert_eq!(after_upload.bundles[0].kyber.id, 501);

    // Let heartbeats establish the new links before measuring delivery.
    tokio::time::sleep(Duration::from_secs(2)).await;
    // B is the recipient home. Leave its HTTP poll waiting before the write at A.
    let poll = tokio::spawn({
        let phone = bob.clone();
        let url = url_b.clone();
        async move { phone.inbox(&url, 10).await }
    });
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert!(!poll.is_finished());
    let inbox = tokio::time::timeout(Duration::from_millis(200), async {
        Phone::deliver_to(url_a, &bob, 0xd0).await;
        poll.await.unwrap()
    })
    .await
    .expect("replicated delivery should wake B within 200 ms");
    assert_eq!(inbox.items[0].envelope.as_slice()[1], 0xd0);
    bob.ack(url_b, vec![inbox.items[0].id]).await;

    // 3. Send at hub A -> fetch at hub C -> ack at hub B removes everywhere!
    Phone::deliver_to(url_a, &alice, 0xaa).await;
    Phone::deliver_to(url_a, &alice, 0xbb).await;

    let fetched_c = alice.inbox(url_c, 0).await;
    assert_eq!(fetched_c.items.len(), 2, "fetching at hub C must pull messages delivered at hub A");
    assert_eq!(fetched_c.items[0].envelope.as_slice()[1], 0xaa);
    assert_eq!(fetched_c.items[1].envelope.as_slice()[1], 0xbb);

    // Ack both at hub B -> consumed on every holder; fetching at A, B, and C all see empty inbox.
    let ids: Vec<u64> = fetched_c.items.iter().map(|i| i.id).collect();
    alice.ack(url_b, ids).await;
    for url in [url_a, url_b, url_c] {
        let inbox = alice.inbox(url, 0).await;
        assert!(inbox.items.is_empty(), "acked envelopes must be gone on {url}");
    }

    // 4. Blob upload at hub A (multi-part) -> download at hub C -> delete at C removes everywhere!
    let blob_id = [0x42u8; 16];
    let payload: Vec<u8> = (0..(1536 * 1024)).map(|i| (i % 251) as u8).collect();
    alice.upload_blob(url_a, blob_id, 1, &payload).await;

    let blob_path = format!("{}/{}", api::BLOBS, yoip::b64(&blob_id));
    let dl = client.get(format!("{url_c}{blob_path}")).send().await.unwrap();
    assert_eq!(dl.status(), 200, "blob uploaded at A must be downloadable at C");
    let got_bytes = dl.bytes().await.unwrap();
    assert_eq!(got_bytes.as_ref(), payload.as_slice());

    // Keep metadata visible so GET reaches the file lookup. Model the interval
    // between reading metadata and the holders releasing their files.
    let slots = || {
        (0..3).filter_map(|i| {
            let slot = cluster.db(i, "stray").query_row(
                "SELECT slot FROM records WHERE id='message_blob'||char(0)||lower(hex(?)) AND blob=1",
                [blob_id],
                |r| r.get::<_, i64>(0),
            ).ok()?;
            Some(cluster.root.join(format!("hub-{i}/blobs/{slot}")))
        }).collect::<Vec<_>>()
    };
    wait_until(Duration::from_secs(10), || slots().len() == 2).await;
    let files = slots();
    for file in &files {
        fs::rename(file, file.with_extension("saved")).unwrap();
    }
    let missing = client.get(format!("{url_c}{blob_path}")).send().await.unwrap();
    assert_eq!(missing.status(), 404);
    for file in &files {
        fs::rename(file.with_extension("saved"), file).unwrap();
    }

    let del = client.delete(format!("{url_c}{blob_path}")).send().await.unwrap();
    assert_eq!(del.status(), 204);
    for url in [url_a, url_b, url_c] {
        let again = client.get(format!("{url}{blob_path}")).send().await.unwrap();
        assert_eq!(again.status(), 404, "deleted blob must be gone immediately on {url}");
    }
    wait_until(Duration::from_secs(5), || {
        (0..3).all(|i| {
            cluster.db(i, "stray").query_row("SELECT NOT EXISTS(SELECT 1 FROM message_blob)", [], |r| r.get(0)).unwrap()
        })
    })
    .await;

    let group_id = [0x62; 16];
    let group_path = api::blob_path(&group_id);
    bob.upload_blob(url_c, group_id, 3, &payload).await;
    // The PUT confirms its first copy. Wait for placement, including the uploader's home.
    wait_until(Duration::from_secs(5), || {
        cluster
            .db(1, "stray")
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM blob_day WHERE user_id=lower(hex(?)) AND count=1)",
                [bob.user],
                |r| r.get(0),
            )
            .unwrap()
    })
    .await;
    let (first, second) = tokio::join!(
        client.delete(format!("{url_a}{group_path}")).send(),
        client.delete(format!("{url_b}{group_path}")).send(),
    );
    assert_eq!(first.unwrap().status(), 204);
    assert_eq!(second.unwrap().status(), 204);
    wait_until(Duration::from_secs(5), || {
        let counts: Vec<(bool, usize)> = (0..3)
            .map(|i| {
                cluster.db(i, "stray").query_row(
            "SELECT EXISTS(SELECT 1 FROM message_blob WHERE id=?1), (SELECT count(*) FROM blob_done WHERE blob_id=?1)",
            ["62".repeat(16)], |r| Ok((r.get(0)?, r.get(1)?)),
        ).unwrap()
            })
            .collect();
        counts.iter().filter(|(present, _)| *present).count() >= 2
            && counts.iter().filter(|(present, _)| *present).all(|(_, done)| *done == 2)
    })
    .await;
    assert_eq!(
        client.get(format!("{url_c}{group_path}")).send().await.unwrap().bytes().await.unwrap().as_ref(),
        payload
    );
    assert_eq!(client.delete(format!("{url_c}{group_path}")).send().await.unwrap().status(), 204);
    for url in [url_a, url_b, url_c] {
        let again = client.get(format!("{url}{group_path}")).send().await.unwrap();
        assert_eq!(again.status(), 404, "group blob must be gone immediately after final ack on {url}");
    }
    wait_until(Duration::from_secs(5), || {
        (0..3).all(|i| {
            cluster.db(i, "stray").query_row("SELECT NOT EXISTS(SELECT 1 FROM message_blob)", [], |r| r.get(0)).unwrap()
        })
    })
    .await;

    // 5. Concurrent username race on two hubs (A and B): EXACTLY ONE wins (200), the other loses (409)!
    let race_urls = [url_a.clone(), url_b.clone()];
    let mut race_tasks = Vec::new();
    for (idx, url) in race_urls.into_iter().enumerate() {
        race_tasks.push(tokio::spawn(async move {
            let account = KeyPair::generate(&mut rand::rng());
            let auth = KeyPair::generate(&mut rand::rng());
            let device_key = public(&KeyPair::generate(&mut rand::rng()));
            let prekeys = api::Prekeys {
                signed: Some(signed_prekey(1)),
                last_resort: Some(signed_prekey(2)),
                one_time: Vec::new(),
                kyber: Vec::new(),
            };
            let body = build_register_body(&account, &auth, [50 + idx as u8; 16], device_key, "satoshi", prekeys);
            let resp = reqwest::Client::new().post(format!("{url}{}", api::REGISTER)).body(body).send().await.unwrap();
            let status = resp.status().as_u16();
            let bytes = resp.bytes().await.unwrap();
            (status, bytes)
        }));
    }
    let mut statuses = Vec::new();
    let mut winner_user = None;
    for t in race_tasks {
        let (st, bytes) = t.await.unwrap();
        statuses.push(st);
        if st == 200 {
            winner_user = Some(yoip::decode::<api::Registered>(&bytes).unwrap().user_id);
        }
    }
    statuses.sort();
    assert_eq!(statuses, vec![200, 409], "exactly one hub must win the username race");
    let winner = winner_user.unwrap();
    wait_until(Duration::from_secs(5), || {
        (0..3).all(|i| {
            cluster
                .db(i, "app")
                .query_row(
                    "SELECT user_id FROM account_name WHERE kind = 2 AND value = ?1",
                    [yoip::net::handle::skeleton("satoshi").as_bytes()],
                    |r| r.get::<_, Vec<u8>>(0),
                )
                .ok()
                .as_deref()
                == Some(winner.as_slice())
        })
    })
    .await;

    Phone::deliver_to(url_a, &bob, 0xcc).await;
    Phone::deliver_to(url_b, &alice, 0xcd).await;
    // Check physical parity before stopping the origin. A mesh read could still be served by A.
    wait_until(Duration::from_secs(15), || {
        cluster
            .db(1, "stray")
            .query_row(
                "SELECT count(*)=2 FROM records WHERE instr(id, 'message' || char(0)) = 1 AND deleted IS NULL",
                [],
                |r| r.get::<_, bool>(0),
            )
            .unwrap()
    })
    .await;
    let group_id = [0x73; 16];
    let group_path = api::blob_path(&group_id);
    alice.upload_blob(url_a, group_id, 2, &payload).await;
    assert_eq!(client.delete(format!("{url_c}{group_path}")).send().await.unwrap().status(), 204);
    wait_until(Duration::from_secs(10), || {
        (1..3)
            .any(|i| cluster.db(i, "stray").query_row("SELECT count(*)=1 FROM message_blob", [], |r| r.get(0)).unwrap())
    })
    .await;
    let empty = Phone::register_with_prekeys(url_a, "empty", [8; 16], 1).await;
    wait_until(Duration::from_secs(5), || {
        cluster
            .db(2, "app")
            .query_row("SELECT EXISTS(SELECT 1 FROM account_device WHERE id=?)", [empty.device], |r| r.get(0))
            .unwrap()
    })
    .await;
    cluster.hubs[0].kill().unwrap();
    assert!(!cluster.hubs[0].wait().unwrap().success());
    let dl = client.get(format!("{url_c}{group_path}")).send().await.unwrap();
    assert_eq!(dl.status(), 200);
    assert_eq!(dl.bytes().await.unwrap().as_ref(), payload.as_slice());
    let surviving = bob.inbox(url_c, 0).await;
    assert_eq!(surviving.items.len(), 1);
    assert_eq!(surviving.items[0].envelope.as_slice()[1], 0xcc);
    let away = alice.inbox(url_c, 0).await;
    assert_eq!(away.items.len(), 1);
    assert_eq!(away.items[0].envelope.as_slice()[1], 0xcd);
    assert!(empty.inbox(url_c, 0).await.items.is_empty(), "empty partial inbox is a successful poll");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn three_hubs_enforce_device_limits_network_wide() {
    let cluster = MurmCluster::start(true).await;
    let account = KeyPair::generate(&mut rand::rng());
    let client = reqwest::Client::new();

    // Register 16 devices across the 3 hubs for the same account; all 16 must succeed with distinct numbers.
    let mut numbers = HashSet::new();
    for i in 0..yoip::net::limits::MAX_DEVICES {
        let url = &cluster.urls[i % 3];
        let auth = KeyPair::generate(&mut rand::rng());
        let device_key = public(&KeyPair::generate(&mut rand::rng()));
        let prekeys = api::Prekeys {
            signed: Some(signed_prekey(1)),
            last_resort: Some(signed_prekey(2)),
            one_time: Vec::new(),
            kyber: Vec::new(),
        };
        let body = build_register_body(&account, &auth, [100 + i as u8; 16], device_key, "multidev", prekeys);
        let resp = client.post(format!("{url}{}", api::REGISTER)).body(body).send().await.unwrap();
        assert_eq!(resp.status(), 200, "device {i} should register");
        let reg: api::Registered = yoip::decode(&resp.bytes().await.unwrap()).unwrap();
        assert!(numbers.insert(reg.device_id), "duplicate device number {}", reg.device_id);
    }
    assert_eq!(numbers.len(), yoip::net::limits::MAX_DEVICES);

    // The 17th device on another hub MUST be refused with 409 device_limit.
    let auth = KeyPair::generate(&mut rand::rng());
    let device_key = public(&KeyPair::generate(&mut rand::rng()));
    let prekeys = api::Prekeys {
        signed: Some(signed_prekey(1)),
        last_resort: Some(signed_prekey(2)),
        one_time: Vec::new(),
        kyber: Vec::new(),
    };
    let body = build_register_body(&account, &auth, [200u8; 16], device_key, "multidev", prekeys);
    let resp = client.post(format!("{}{}", cluster.urls[2], api::REGISTER)).body(body).send().await.unwrap();
    assert_eq!(resp.status(), 409);
    assert!(resp.bytes().await.unwrap().starts_with(api::DEVICE_LIMIT));
}

/// A registration whose answer was lost (a follower's 5xx after the leader committed it) is sent again with the same
/// account key: the name is bound to that key, so the answer is the first one's, never `409`.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn register_retry_with_the_same_key_answers_as_the_first_time() {
    let cluster = MurmCluster::start(false).await;
    let account = KeyPair::generate(&mut rand::rng());
    let auth = KeyPair::generate(&mut rand::rng());
    let device_key = public(&KeyPair::generate(&mut rand::rng()));
    let prekeys = || api::Prekeys {
        signed: Some(signed_prekey(1)),
        last_resort: Some(signed_prekey(2)),
        one_time: Vec::new(),
        kyber: Vec::new(),
    };
    let body = build_register_body(&account, &auth, [60; 16], device_key, "retrying", prekeys());
    let client = reqwest::Client::new();
    let mut answers = Vec::new();
    // The same request at its hub and again at the others (the app fails over).
    for url in [&cluster.urls[0], &cluster.urls[0], &cluster.urls[1], &cluster.urls[2]] {
        let resp = client.post(format!("{url}{}", api::REGISTER)).body(body.clone()).send().await.unwrap();
        assert_eq!(resp.status(), 200);
        answers.push(yoip::decode::<api::Registered>(&resp.bytes().await.unwrap()).unwrap());
    }
    for a in &answers[1..] {
        assert_eq!(
            (a.user_id, a.device_id, &a.username),
            (answers[0].user_id, answers[0].device_id, &answers[0].username)
        );
    }
    // The same key from a new install of the app: its user and name, not "name taken".
    let auth = KeyPair::generate(&mut rand::rng());
    let device_key = public(&KeyPair::generate(&mut rand::rng()));
    let body = build_register_body(&account, &auth, [61; 16], device_key, "retrying", prekeys());
    let resp = client.post(format!("{}{}", cluster.urls[1], api::REGISTER)).body(body).send().await.unwrap();
    assert_eq!(resp.status(), 200);
    let again: api::Registered = yoip::decode(&resp.bytes().await.unwrap()).unwrap();
    assert_eq!((again.user_id, &again.username), (answers[0].user_id, &answers[0].username));
    // Another key for the same name is still refused.
    let other = KeyPair::generate(&mut rand::rng());
    let body = build_register_body(&other, &auth, [62; 16], device_key, "retrying", prekeys());
    let resp = client.post(format!("{}{}", cluster.urls[2], api::REGISTER)).body(body).send().await.unwrap();
    assert_eq!(resp.status(), 409);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn download_with_recipient_home_and_hash_node_down() {
    let mut cluster = MurmCluster::start(false).await;
    let [a, b, c] = [&cluster.urls[0], &cluster.urls[1], &cluster.urls[2]];
    let uploader = Phone::register_with_prekeys(a, "uploader", [10; 16], 1).await;
    let recipient = Phone::register_with_prekeys(b, "recipient", [11; 16], 1).await;
    let id = (0..=255)
        .map(|byte| [byte; 16])
        .find(|id| {
            ["hub-0", "hub-1", "hub-2"]
                .into_iter()
                .max_by_key(|name| Sha256::new().chain_update(id).chain_update(name).finalize())
                == Some("hub-1")
        })
        .unwrap();
    let data = vec![91; 100_000];
    uploader.upload_blob(a, id, 1, &data).await;
    wait_until(Duration::from_secs(10), || {
        [0, 1].into_iter().all(|i| {
            cluster
                .db(i, "stray")
                .query_row(
                    "SELECT EXISTS(SELECT 1 FROM message_blob WHERE from_node='hub-0' AND hash_node='hub-1')",
                    [],
                    |r| r.get(0),
                )
                .unwrap()
        })
    })
    .await;
    cluster.hubs[1].kill().unwrap();
    cluster.hubs[1].wait().unwrap();
    let path = api::blob_path(&id);
    let response = reqwest::get(format!("{c}{path}")).await.unwrap();
    assert_eq!(response.status(), 200);
    assert_eq!(response.bytes().await.unwrap().as_ref(), data.as_slice());
    // The recipient can ACK from another hub once the dead peer leaves the live set.
    tokio::time::sleep(Duration::from_secs(4)).await;
    assert_eq!(recipient.signed(c, reqwest::Method::DELETE, &path, vec![]).await.status(), 204);
    wait_until(Duration::from_secs(5), || {
        cluster.db(0, "stray").query_row("SELECT NOT EXISTS(SELECT 1 FROM message_blob)", [], |r| r.get(0)).unwrap()
    })
    .await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn lookup_under_concurrent_device_replacement_never_omits_bundle() {
    let cluster = MurmCluster::start(false).await;
    let [url_a, url_b, url_c] = [cluster.urls[0].clone(), cluster.urls[1].clone(), cluster.urls[2].clone()];
    let account = KeyPair::generate(&mut rand::rng());
    let auth0 = KeyPair::generate(&mut rand::rng());
    let prekeys = || api::Prekeys {
        signed: Some(signed_prekey(1)),
        last_resort: Some(signed_prekey(2)),
        one_time: vec![api::Prekey { id: 10, key: vec![0x11; 32].into() }],
        kyber: vec![signed_prekey(100)],
    };
    let body = build_register_body(
        &account,
        &auth0,
        [30; 16],
        public(&KeyPair::generate(&mut rand::rng())),
        "carol",
        prekeys(),
    );
    let resp = reqwest::Client::new().post(format!("{url_a}{}", api::REGISTER)).body(body).send().await.unwrap();
    assert_eq!(resp.status(), 200);
    let carol_user = yoip::decode::<api::Registered>(&resp.bytes().await.unwrap()).unwrap().user_id;
    let bob = Arc::new(Phone::register_with_prekeys(&url_b, "bob2", [31; 16], 1).await);
    wait_until(Duration::from_secs(5), || {
        (0..3).all(|i| {
            cluster.db(i, "app").query_row("SELECT count(*) FROM account", [], |r| r.get::<_, i64>(0)).unwrap_or(0) == 2
        })
    })
    .await;

    let done = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let done_reader = Arc::clone(&done);
    let bob_reader = Arc::clone(&bob);
    let reader = tokio::spawn(async move {
        let mut checked = 0usize;
        while !done_reader.load(Ordering::Relaxed) || checked < 20 {
            let res = bob_reader.lookup_prekey(&url_c, carol_user).await;
            assert_eq!(res.devices.len(), 1, "carol must always have one device");
            assert_eq!(res.bundles.len(), 1, "lookup must never return a device without its bundle");
            assert_eq!(res.bundles[0].device_key, res.devices[0].key, "bundle must match returned device");
            checked += 1;
        }
    });

    let client = reqwest::Client::new();
    for round in 1u8..=20 {
        let auth = KeyPair::generate(&mut rand::rng());
        let body = build_register_body(
            &account,
            &auth,
            [50 + round; 16],
            public(&KeyPair::generate(&mut rand::rng())),
            "carol",
            prekeys(),
        );
        let resp = client.post(format!("{url_a}{}", api::REGISTER)).body(body).send().await.unwrap();
        assert_eq!(resp.status(), 200);
    }
    done.store(true, Ordering::Relaxed);
    reader.await.unwrap();
}

fn signal(hub: &Child, signal: &str) {
    assert!(Command::new("kill").args([signal, &hub.id().to_string()]).status().unwrap().success());
}

async fn ack_status(phone: &Phone, url: &str, ids: Vec<u64>) -> reqwest::StatusCode {
    phone.signed(url, reqwest::Method::POST, api::INBOX_ACK, yoip::encode(&api::Ack { ids })).await.status()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_ack_sent_again_while_the_home_is_down_is_done() {
    let mut cluster = MurmCluster::start(false).await;
    let [a, b] = [&cluster.urls[0], &cluster.urls[1]];
    let c = cluster.urls[2].clone();
    let bob = Phone::register_with_prekeys(&c, "bob", [21; 16], 1).await;
    Phone::deliver_to(a, &bob, 0x51).await;
    wait_until(Duration::from_secs(10), || {
        [0, 2].into_iter().all(|i| {
            cluster.db(i, "stray").query_row("SELECT EXISTS(SELECT 1 FROM message)", [], |r| r.get(0)).unwrap()
        })
    })
    .await;
    cluster.hubs[2].kill().unwrap();
    cluster.hubs[2].wait().unwrap();
    // Past the liveness window: hub-2 is a member that does not answer.
    tokio::time::sleep(Duration::from_secs(5)).await;
    let inbox = bob.inbox(a, 0).await;
    assert_eq!(inbox.items.len(), 1);
    let ids = vec![inbox.items[0].id];
    assert_eq!(ack_status(&bob, a, ids.clone()).await, 204);
    // The answer was lost, say: the app sends the same ACK again, at the same hub or the next one.
    assert_eq!(ack_status(&bob, a, ids.clone()).await, 204, "a repeated ACK of a deleted envelope is done");
    assert_eq!(ack_status(&bob, b, ids).await, 204, "also at a hub that never held it");
    for url in [a, b] {
        assert!(bob.inbox(url, 0).await.items.is_empty(), "acked envelope must be gone on {url}");
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_ack_at_a_home_that_missed_the_envelope_deletes_it_where_it_is() {
    let cluster = MurmCluster::start(false).await;
    let [a, b, c] = [&cluster.urls[0], &cluster.urls[1], &cluster.urls[2]];
    let bob = Arc::new(Phone::register_with_prekeys(c, "bob", [22; 16], 1).await);
    // Stop bob's home: the envelope is confirmed at hub-0 and routed around hub-2.
    signal(&cluster.hubs[2], "-STOP");
    Phone::deliver_to(a, &bob, 0x52).await;
    tokio::time::sleep(Duration::from_secs(5)).await;
    let inbox = bob.inbox(a, 0).await;
    assert_eq!(inbox.items.len(), 1);
    let ids = vec![inbox.items[0].id];
    // The ACK reaches the home first thing when it runs again, before the envelope's copy does.
    let ack = tokio::spawn({
        let bob = bob.clone();
        let (c, ids) = (c.clone(), ids.clone());
        async move { ack_status(&bob, &c, ids).await }
    });
    tokio::time::sleep(Duration::from_millis(300)).await;
    signal(&cluster.hubs[2], "-CONT");
    let mut status = ack.await.unwrap();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
    while status != 204 {
        assert_eq!(status, 503, "an ACK that cannot reach the envelope yet is refused, not dropped");
        assert!(tokio::time::Instant::now() < deadline, "the ACK never went through");
        tokio::time::sleep(Duration::from_millis(250)).await;
        status = ack_status(&bob, c, ids.clone()).await;
    }
    // A 204 means the envelope is gone: no hub hands it out again.
    tokio::time::sleep(Duration::from_secs(3)).await;
    for url in [a, b, c] {
        assert!(bob.inbox(url, 0).await.items.is_empty(), "acked envelope came again on {url}");
    }
}
