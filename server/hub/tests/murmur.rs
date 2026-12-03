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
    add_devices: bool,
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

/// `wait_until`, naming what it waited for when it times out.
async fn wait_for(what: &str, timeout: Duration, mut pred: impl FnMut() -> bool) {
    let waited = tokio::time::timeout(timeout, async {
        while !pred() {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await;
    assert!(waited.is_ok(), "timed out after {timeout:?} waiting until {what}");
}

/// How a hub process starts its node.
enum Launch {
    New,
    Join(String),
    Again,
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
        let mut cluster = Self { root: root.clone(), hubs: vec![], urls: vec![], add_devices };
        for (i, region) in REGIONS.iter().enumerate() {
            let mut config: toml::Table = toml::from_str(include_str!("../murmur.toml")).unwrap();
            let node = config["node"].as_table_mut().unwrap();
            node.insert("id".into(), format!("hub-{i}").into());
            node.insert("zone".into(), (*region).into());
            // A fixed port: a hub started again must come back at the address the mesh admitted.
            let port = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
            node.insert("listen".into(), format!("127.0.0.1:{port}").into());
            node.insert("data_dir".into(), format!("../hub-{i}").into());
            let config_dir = root.join(format!("config-{i}"));
            fs::create_dir(&config_dir).unwrap();
            let path = config_dir.join("murmur.toml");
            fs::write(&path, toml::to_string(&config).unwrap()).unwrap();
            let launch = match i {
                0 => Launch::New,
                _ => Launch::Join(cluster.command(i - 1, &["invite"]).trim().to_owned()),
            };
            let (hub, url) = cluster.spawn(i, launch).await;
            cluster.hubs.push(hub);
            cluster.urls.push(url);
            cluster.wait_serving(i).await;
        }
        cluster
    }

    /// Starts hub `i`'s process on a fresh HTTP listener; `wait_serving` waits until it answers.
    async fn spawn(&self, i: usize, launch: Launch) -> (Child, String) {
        self.spawn_with(i, launch, &[]).await
    }

    /// `spawn` with more environment variables.
    async fn spawn_with(&self, i: usize, launch: Launch, env: &[(&str, &str)]) -> (Child, String) {
        let bin = env!("CARGO_BIN_EXE_yo-hub");
        let (root, keys) = (&self.root, self.root.join("keys"));
        let config_dir = root.join(format!("config-{i}"));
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
            .current_dir(root)
            .env("TOKIO_WORKER_THREADS", "2")
            .env("YO_CONFIG", hub_config)
            .env("YO_DB", ":memory:")
            .env("YO_LIMITS", "unlimited")
            .env("YO_ADD_DEVICES", if self.add_devices { "1" } else { "0" })
            .env("YO_BLOB_DIR", root.join(format!("blobs-{i}")))
            .env("YO_BLOB_MIN_FREE_MB", "0")
            .env("YO_HUB_KEY_FILE", keys.join("hub.key"))
            .env("YO_SERVER_CERT_FILE", keys.join("server.cert"))
            .env("YO_ZK_PARAMS_FILE", keys.join("zk.params"));
        match launch {
            Launch::New => {
                cmd.env("YO_MURMUR_NEW_MESH", "1");
            }
            Launch::Join(token) => {
                cmd.env("YO_MURMUR_JOIN", token);
            }
            Launch::Again => {}
        }
        cmd.envs(env.iter().copied());
        // A test that reads what the hub said: its stderr to that file.
        if let Some((_, path)) = env.iter().find(|(name, _)| *name == "TEST_STDERR") {
            cmd.stderr(fs::File::create(path).unwrap());
        }
        (cmd.spawn().unwrap(), url)
    }

    /// Starts hub `i` and waits up to `secs` for it to exit: its status (None: still running, then killed) and stderr.
    async fn run_to_exit(&self, i: usize, launch: Launch, secs: u64) -> (Option<i32>, String) {
        let log = self.root.join(format!("stderr-{i}-{}", SEQ.fetch_add(1, Ordering::Relaxed)));
        let (mut hub, _) = self.spawn_with(i, launch, &[("TEST_STDERR", log.to_str().unwrap())]).await;
        let deadline = tokio::time::Instant::now() + Duration::from_secs(secs);
        let code = loop {
            if let Some(status) = hub.try_wait().unwrap() {
                break status.code();
            }
            if tokio::time::Instant::now() >= deadline {
                let _ = hub.kill();
                let _ = hub.wait();
                break None;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        };
        (code, fs::read_to_string(log).unwrap_or_default())
    }

    async fn wait_serving(&mut self, i: usize) {
        let url = self.urls[i].clone();
        tokio::time::timeout(Duration::from_secs(25), async {
            loop {
                assert!(self.hubs[i].try_wait().unwrap().is_none(), "hub {i} exited before listening");
                if reqwest::get(&url).await.is_ok_and(|response| response.status().is_success()) {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(40)).await;
            }
        })
        .await
        .unwrap();
    }

    /// Kills hub `i` (no shutdown) and waits for it.
    fn kill(&mut self, i: usize) {
        let _ = self.hubs[i].kill();
        let _ = self.hubs[i].wait();
    }

    /// Starts hub `i` again on its data dir; it serves before this returns.
    async fn restart(&mut self, i: usize) {
        self.restart_with(i, &[]).await
    }

    /// `restart` with more environment variables.
    async fn restart_with(&mut self, i: usize, env: &[(&str, &str)]) {
        let (hub, url) = self.spawn_with(i, Launch::Again, env).await;
        self.hubs[i] = hub;
        self.urls[i] = url;
        self.wait_serving(i).await;
    }

    /// Freezes (SIGSTOP) or thaws (SIGCONT) hub `i`: cut off without losing anything.
    fn signal(&self, i: usize, signal: &str) {
        let pid = self.hubs[i].id().to_string();
        assert!(Command::new("kill").args([signal, &pid]).status().unwrap().success());
    }

    /// Waits until all three are voters (a joined hub starts as a learner): only then do two make a majority.
    async fn three_voters(&self) {
        wait_for("three voters", Duration::from_secs(30), || {
            (0..3).filter(|&i| self.status(i)["role"] == "follower").count() == 2
        })
        .await;
    }

    /// The leader's index, from the hubs' own status.
    async fn leader(&self) -> usize {
        let mut leader = None;
        wait_until(Duration::from_secs(20), || {
            leader = (0..3).find(|&i| self.status(i)["role"] == "leader");
            leader.is_some()
        })
        .await;
        leader.unwrap()
    }

    /// The operator command's exit status, stdout and stderr, whatever they are.
    fn try_command(&self, i: usize, args: &[&str]) -> (Option<i32>, String, String) {
        let output = Command::new(env!("CARGO_BIN_EXE_yo-hub"))
            .env_clear()
            .env("TOKIO_WORKER_THREADS", "1")
            .args(args)
            .arg("--config")
            .arg(self.root.join(format!("config-{i}")))
            .output()
            .unwrap();
        let text = |bytes: Vec<u8>| String::from_utf8_lossy(&bytes).into_owned();
        (output.status.code(), text(output.stdout), text(output.stderr))
    }

    /// Rows of a stray table that are still there on any hub (`device`/`user_id` as hex).
    fn stray_rows(&self, sql: &str, hex: &str) -> i64 {
        (0..3)
            .map(|i| {
                rusqlite::Connection::open_with_flags(
                    self.root.join(format!("hub-{i}/stray.db")),
                    rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY,
                )
                .and_then(|db| {
                    db.busy_timeout(Duration::from_secs(5))?;
                    db.query_row(sql, [hex], |r| r.get::<_, i64>(0))
                })
                .unwrap_or_else(|e| panic!("hub-{i} stray.db: {e}"))
            })
            .sum()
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
    // Left, like removed: 78, which the units do not restart (0 would be, only to be refused by Murmur).
    wait_for("the hub that left exits 78", Duration::from_secs(10), || {
        cluster.hubs[old].try_wait().unwrap().is_some_and(|s| s.code() == Some(78))
    })
    .await;
    assert_eq!(cluster.command(old, &["leave"]).trim(), "ok", "left already");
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

    // A member that is not running (stopped, crashed, refused at start) has not left: "ok" would tell the operator
    // it is gone while the mesh still counts it as a voter.
    let stopped = (old + 2) % 3;
    cluster.kill(stopped);
    let (code, stdout, stderr) = cluster.try_command(stopped, &["leave"]);
    assert!(code != Some(0) && stderr.contains("not running"), "leave on a stopped member: {code:?} {stdout} {stderr}");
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
        Self::register_account(url, &account, name, device_id, one_time_count).await
    }

    /// Registers a device of `account` (the same key again: its user, the device replacing the others).
    async fn register_account(
        url: &str,
        account: &KeyPair,
        name: &str,
        device_id: [u8; 16],
        one_time_count: u32,
    ) -> Self {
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
        let encoded = build_register_body(account, &auth, device_id, device_key, name, prekeys);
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
            hash: devices::hash(&public(account), &[device_key]),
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

// ---- Murmur f7421e5: unknown outcomes, refusals, removal (oy14) ----

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn copy_dir(from: &std::path::Path, to: &std::path::Path) {
    let _ = fs::remove_dir_all(to);
    fs::create_dir_all(to).unwrap();
    for entry in fs::read_dir(from).unwrap() {
        let entry = entry.unwrap();
        let target = to.join(entry.file_name());
        if entry.file_type().unwrap().is_dir() {
            copy_dir(&entry.path(), &target);
        } else if entry.file_type().unwrap().is_file() {
            fs::copy(entry.path(), target).unwrap();
        }
    }
}

fn prekeys() -> api::Prekeys {
    api::Prekeys {
        signed: Some(signed_prekey(1)),
        last_resort: Some(signed_prekey(2)),
        one_time: Vec::new(),
        kyber: Vec::new(),
    }
}

/// A sealed envelope for every device of `user` as `hash` names them: the status only.
async fn deliver_status(url: &str, user: &yoip::UserId, hash: &[u8; 32]) -> u16 {
    reqwest::Client::new()
        .post(format!("{url}{}/{}", api::INBOX, yoip::b64(user)))
        .header(api::HEADER_DEVICES, yoip::b64(hash))
        .body(vec![yoip::protocol::envelope::SEALED; 1024])
        .send()
        .await
        .unwrap()
        .status()
        .as_u16()
}

/// Sends `request` until its answer is not "later" (a 503 of a hub that waits for its majority): what the app does.
async fn definite(mut request: impl AsyncFnMut() -> u16) -> u16 {
    for _ in 0..60 {
        match request().await {
            503 => tokio::time::sleep(Duration::from_millis(500)).await,
            status => return status,
        }
    }
    request().await
}

const WAITING: &str = "SELECT count(*) FROM message WHERE device=?1";

/// A synced write on a leader that no majority answers fails in time, "later", with its outcome unknown: Murmur may
/// commit it once the others are back. Here: a new phone with the account key (the old device retired). Its replay
/// answers as the first time would have, and the old device's envelopes still go: before, only a first answer
/// cleared them, and a replay found the device already retired and left them for good.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_replacement_on_a_cut_off_leader_is_503_in_time_and_still_clears_the_old_device() {
    let cluster = MurmCluster::start(false).await;
    let leader = cluster.leader().await;
    let url = cluster.urls[leader].clone();
    let account = KeyPair::generate(&mut rand::rng());
    let old = Phone::register_account(&url, &account, "dora", [70; 16], 1).await;
    Phone::deliver_to(&url, &old, 0x70).await;
    let device = hex(&old.device);
    wait_for("the envelope is stored", Duration::from_secs(10), || cluster.stray_rows(WAITING, &device) >= 1).await;

    let followers: Vec<usize> = (0..3).filter(|&i| i != leader).collect();
    for &i in &followers {
        cluster.signal(i, "-STOP");
    }
    let auth = KeyPair::generate(&mut rand::rng());
    let body = build_register_body(&account, &auth, [71; 16], public(&KeyPair::generate(&mut rand::rng())), "dora", prekeys());
    let register = format!("{url}{}", api::REGISTER);
    let client = reqwest::Client::new();
    let started = std::time::Instant::now();
    let status = client.post(&register).body(body.clone()).send().await.unwrap().status();
    let took = started.elapsed();
    for &i in &followers {
        cluster.signal(i, "-CONT");
    }
    assert_eq!(status, 503, "a write without a majority is \"later\"");
    assert!(took < Duration::from_secs(10), "and that in time, not for as long as the split lasts: {took:?}");

    // The app sends the same registration again.
    let replayed = definite(async || client.post(&register).body(body.clone()).send().await.unwrap().status().as_u16());
    assert_eq!(replayed.await, 200);
    let inbox = old.signed(&url, reqwest::Method::GET, &api::inbox_path(0), vec![]).await;
    assert_eq!(inbox.status(), 410, "the old device is retired");
    wait_for("the old device's envelopes are gone", Duration::from_secs(30), || {
        cluster.stray_rows(WAITING, &device) == 0
    })
    .await;
}

/// An account deleted on a leader that no majority answers: "later", committed once the others are back, and its
/// replay answers 410 (the device is gone with it). Its envelopes and photos still go.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_account_deleted_on_a_cut_off_leader_still_loses_its_rows() {
    let cluster = MurmCluster::start(false).await;
    let leader = cluster.leader().await;
    let url = cluster.urls[leader].clone();
    let phone = Phone::register_with_prekeys(&url, "erin", [72; 16], 1).await;
    Phone::deliver_to(&url, &phone, 0x72).await;
    phone.upload_blob(&url, [73; 16], 1, &[0x73; 4096]).await;
    let (device, user) = (hex(&phone.device), hex(&phone.user));
    let photos = "SELECT count(*) FROM message_blob WHERE user_id=?1";
    wait_for("the envelope and the photo are stored", Duration::from_secs(10), || {
        cluster.stray_rows(WAITING, &device) >= 1 && cluster.stray_rows(photos, &user) >= 1
    })
    .await;

    let followers: Vec<usize> = (0..3).filter(|&i| i != leader).collect();
    for &i in &followers {
        cluster.signal(i, "-STOP");
    }
    let status = phone.signed(&url, reqwest::Method::DELETE, api::ACCOUNT, vec![]).await.status();
    for &i in &followers {
        cluster.signal(i, "-CONT");
    }
    assert_eq!(status, 503);
    let replayed = definite(async || phone.signed(&url, reqwest::Method::DELETE, api::ACCOUNT, vec![]).await.status().as_u16());
    let replayed = replayed.await;
    assert!(matches!(replayed, 204 | 410), "{replayed}");
    wait_for("the account's envelopes and photos are gone", Duration::from_secs(30), || {
        cluster.stray_rows(WAITING, &device) == 0 && cluster.stray_rows(photos, &user) == 0
    })
    .await;
}

/// A leader cut off from the others cannot know what was registered or replaced meanwhile: a delivery, a lookup and a
/// device it has not seen are "later", never "not on Yo" (404) or "unknown device" (401). Back together, a made-up
/// account is 404 again.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_cut_off_leader_answers_later_not_unknown() {
    let cluster = MurmCluster::start(false).await;
    let leader = cluster.leader().await;
    let url = cluster.urls[leader].clone();
    let phone = Phone::register_with_prekeys(&url, "fynn", [74; 16], 1).await;
    let made_up = [0xEE; 16];
    let followers: Vec<usize> = (0..3).filter(|&i| i != leader).collect();
    for &i in &followers {
        cluster.signal(i, "-STOP");
    }
    let delivery = deliver_status(&url, &made_up, &phone.hash).await;
    let lookup = yoip::encode(&api::Lookup { handle: Handle::username("nobody"), flags: 0, except: Vec::new() });
    let lookup = phone.signed(&url, reqwest::Method::POST, api::LOOKUP, lookup).await.status().as_u16();
    let stranger = Phone {
        user: made_up,
        device: [0xEF; 16],
        hash: [0; 32],
        auth: KeyPair::generate(&mut rand::rng()),
        last_time: AtomicU64::new(0),
    };
    let unknown_device = stranger.signed(&url, reqwest::Method::GET, &api::inbox_path(0), vec![]).await.status().as_u16();
    for &i in &followers {
        cluster.signal(i, "-CONT");
    }
    assert_eq!((delivery, lookup, unknown_device), (503, 503, 503), "a cut-off leader cannot tell");
    assert_eq!(definite(async || deliver_status(&url, &made_up, &phone.hash).await).await, 404);
}

/// A hub that was cut off while a device was replaced, and comes back, has the old roster until it catches up. A
/// delivery addressed to the old roster must not be stored for the retired device there (`202`, then never read:
/// the Yo is lost): it is `409` with the new roster, or "later". Here the old leader, frozen while the others
/// replaced the device, answers the moment it is thawed, before any member has told it.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_hub_back_from_a_split_never_stores_for_a_replaced_device() {
    let cluster = MurmCluster::start(false).await;
    cluster.three_voters().await;
    let old = cluster.leader().await;
    let account = KeyPair::generate(&mut rand::rng());
    let first = Phone::register_account(&cluster.urls[old], &account, "hedy", [76; 16], 1).await;
    wait_for("the account on every hub", Duration::from_secs(10), || {
        (0..3).all(|i| {
            let db = cluster.db(i, "app");
            db.query_row("SELECT count(*) FROM account WHERE id=?1", [&first.user], |r| r.get::<_, i64>(0)).unwrap() == 1
        })
    })
    .await;
    cluster.signal(old, "-STOP");
    let others: Vec<usize> = (0..3).filter(|&i| i != old).collect();
    let mut new_leader = None;
    wait_for("a new leader", Duration::from_secs(20), || {
        new_leader = others.iter().copied().find(|&i| cluster.status(i)["role"] == "leader");
        new_leader.is_some()
    })
    .await;
    let new_leader = new_leader.unwrap();
    // A new phone with the account key: the first device is retired.
    let auth = KeyPair::generate(&mut rand::rng());
    let body = build_register_body(&account, &auth, [77; 16], public(&KeyPair::generate(&mut rand::rng())), "hedy", prekeys());
    let register = format!("{}{}", cluster.urls[new_leader], api::REGISTER);
    let client = reqwest::Client::new();
    let registered = definite(async || client.post(&register).body(body.clone()).send().await.unwrap().status().as_u16());
    assert_eq!(registered.await, 200);
    // The new leader goes quiet too, and the old one comes back: it has not heard of the new phone.
    cluster.signal(new_leader, "-STOP");
    cluster.signal(old, "-CONT");
    let url = cluster.urls[old].clone();
    let at_once = deliver_status(&url, &first.user, &first.hash).await;
    let settled = definite(async || deliver_status(&url, &first.user, &first.hash).await).await;
    cluster.signal(new_leader, "-CONT");
    assert_ne!(at_once, 202, "stored for the retired device");
    assert!(matches!(at_once, 409 | 503), "{at_once}");
    assert_eq!(settled, 409, "the new roster");
}

/// A registration sent again after its first try was taken (its answer lost, or "later" and committed after all)
/// answers as the first time did, also when that device took the account's last place.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_registration_sent_again_into_the_last_place_answers_as_the_first_time() {
    let cluster = MurmCluster::start(true).await;
    let url = cluster.urls[0].clone();
    let account = KeyPair::generate(&mut rand::rng());
    for n in 1..yoip::net::limits::MAX_DEVICES as u8 {
        Phone::register_account(&url, &account, "ivo", [n; 16], 0).await;
    }
    let auth = KeyPair::generate(&mut rand::rng());
    let last = build_register_body(&account, &auth, [99; 16], public(&KeyPair::generate(&mut rand::rng())), "ivo", prekeys());
    let client = reqwest::Client::new();
    let mut answers = Vec::new();
    for _ in 0..2 {
        let resp = client.post(format!("{url}{}", api::REGISTER)).body(last.clone()).send().await.unwrap();
        answers.push(resp.status().as_u16());
    }
    assert_eq!(answers, [200, 200], "the last place, then the same registration again");
}

/// `DELETE /v1/devices/{n}` sent again (after a "later" whose removal was committed after all) must not retire a
/// device registered meanwhile: a number its account removed is not given to a new device for a while, and the
/// removal sent again answers `204`.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_device_removal_sent_again_never_retires_a_newer_device() {
    let cluster = MurmCluster::start(true).await;
    let url = cluster.urls[0].clone();
    let account = KeyPair::generate(&mut rand::rng());
    let first = Phone::register_account(&url, &account, "jola", [80; 16], 0).await;
    Phone::register_account(&url, &account, "jola", [81; 16], 0).await;
    let path = "/v1/devices/2";
    assert_eq!(first.signed(&url, reqwest::Method::DELETE, path, vec![]).await.status(), 204);
    let newer = Phone::register_account(&url, &account, "jola", [82; 16], 0).await;
    assert_eq!(first.signed(&url, reqwest::Method::DELETE, path, vec![]).await.status(), 204, "sent again");
    let inbox = newer.signed(&url, reqwest::Method::GET, &api::inbox_path(0), vec![]).await.status();
    assert_eq!(inbox, 200, "the newer device is still there");
}

/// `DELETE /v1/devices/{n}` on a leader no majority answers: "later", with the outcome unknown (it is committed once
/// the others are back). A device registered before the app sends the removal again does not take that number, and
/// the removal sent again answers `204` without retiring it.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_device_removal_with_an_unknown_outcome_sent_again_retires_nothing_else() {
    let cluster = MurmCluster::start(true).await;
    cluster.three_voters().await;
    let leader = cluster.leader().await;
    let url = cluster.urls[leader].clone();
    let account = KeyPair::generate(&mut rand::rng());
    let first = Phone::register_account(&url, &account, "lino", [84; 16], 0).await;
    let second = Phone::register_account(&url, &account, "lino", [85; 16], 0).await;
    let followers: Vec<usize> = (0..3).filter(|&i| i != leader).collect();
    for &i in &followers {
        cluster.signal(i, "-STOP");
    }
    let path = "/v1/devices/2";
    let removal = first.signed(&url, reqwest::Method::DELETE, path, vec![]).await.status();
    for &i in &followers {
        cluster.signal(i, "-CONT");
    }
    assert_eq!(removal, 503, "\"later\", the outcome unknown");
    let newer = Phone::register_account(&url, &account, "lino", [86; 16], 0).await;
    let again = definite(async || first.signed(&url, reqwest::Method::DELETE, path, vec![]).await.status().as_u16());
    assert_eq!(again.await, 204, "sent again");
    let gone = second.signed(&url, reqwest::Method::GET, &api::inbox_path(0), vec![]).await.status();
    let kept = newer.signed(&url, reqwest::Method::GET, &api::inbox_path(0), vec![]).await.status();
    assert_eq!((gone.as_u16(), kept.as_u16()), (410, 200), "the second device retired, the newer one kept");
}

/// `yo-hub remove NODE` is the operator's answer to Murmur's refusals ("remove this member and join with an empty
/// data dir and a new key"). A remove or leave that would take away the voters' majority is refused with Murmur's
/// own words. A removed hub started again is refused for good: it exits 78, which its unit does not restart.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn operator_remove_keeps_the_majority_and_a_removed_hub_exits_78() {
    let mut cluster = MurmCluster::start(false).await;
    let leader = cluster.leader().await;
    let (gone, staying) = ((leader + 1) % 3, (leader + 2) % 3);
    // Both others voters (a learner's removal needs no majority check), every member reachable.
    wait_for("three voters, all reachable", Duration::from_secs(30), || {
        (0..3).filter(|&i| cluster.status(i)["role"] == "follower").count() == 2
            && cluster.status(leader)["members"].as_array().unwrap().iter().all(|m| m["reachable"] == true)
    })
    .await;
    cluster.kill(gone);
    let (gone_name, staying_name) = (format!("hub-{gone}"), format!("hub-{staying}"));

    let (code, _, stderr) = cluster.try_command(leader, &["remove", &staying_name]);
    assert!(code != Some(0) && stderr.contains("refused"), "remove {staying_name}: {code:?} {stderr}");
    let (code, _, stderr) = cluster.try_command(staying, &["leave"]);
    assert!(code != Some(0) && stderr.contains("refused"), "leave {staying_name}: {code:?} {stderr}");

    let mut removed = cluster.try_command(leader, &["remove", &gone_name]);
    for _ in 0..40 {
        if removed.0 == Some(0) {
            break;
        }
        tokio::time::sleep(Duration::from_millis(500)).await;
        removed = cluster.try_command(leader, &["remove", &gone_name]);
    }
    assert!(removed.0 == Some(0) && removed.1.starts_with("ok: removed"), "{removed:?}");
    let members = cluster.status(leader)["members"].clone();
    assert!(members.as_array().unwrap().iter().all(|m| m["id"] != gone_name.as_str()), "{members}");

    let (mut hub, _) = cluster.spawn(gone, Launch::Again).await;
    let status = tokio::time::timeout(Duration::from_secs(40), async {
        loop {
            if let Some(status) = hub.try_wait().unwrap() {
                return status;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .expect("a removed hub does not serve");
    assert_eq!(status.code(), Some(78), "{status}");
}

/// A hub whose data dir was restored from an older copy (a backup, a VM snapshot) is refused by Murmur at start:
/// it exits 78, and the unit leaves it stopped for the operator instead of asking the mesh again every two seconds.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_hub_restored_from_an_older_copy_exits_78() {
    let mut cluster = MurmCluster::start(false).await;
    let leader = cluster.leader().await;
    let follower = (leader + 1) % 3;
    let dir = cluster.root.join(format!("hub-{follower}"));
    let copy = cluster.root.join("copy");
    cluster.kill(follower);
    copy_dir(&dir, &copy);
    cluster.restart(follower).await;
    Phone::register_with_prekeys(&cluster.urls[follower], "gina", [75; 16], 1).await;
    tokio::time::sleep(Duration::from_secs(6)).await;
    cluster.kill(follower);
    copy_dir(&copy, &dir);
    let (mut hub, _) = cluster.spawn(follower, Launch::Again).await;
    let status = tokio::time::timeout(Duration::from_secs(40), async {
        loop {
            if let Some(status) = hub.try_wait().unwrap() {
                return status;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .expect("an older copy does not serve");
    assert_eq!(status.code(), Some(78), "{status}");
}

/// A running hub that the mesh removes (the operator's `yo-hub remove`) hands over its rows, and then its node stops
/// on its own (`Node::fault`, REMOVED). The hub answers "later" from the moment it knows, never from its copy that
/// no longer follows, and exits 78, which its unit does not restart.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_hub_whose_node_stops_on_its_own_answers_503_and_exits_78() {
    let mut cluster = MurmCluster::start(false).await;
    cluster.three_voters().await;
    let leader = cluster.leader().await;
    let gone = (leader + 1) % 3;
    let phone = Phone::register_with_prekeys(&cluster.urls[leader], "kira", [83; 16], 1).await;
    let (code, out, err) = cluster.try_command(leader, &["remove", &format!("hub-{gone}")]);
    assert!(code == Some(0) && out.starts_with("ok: removed"), "{code:?} {out} {err}");
    let url = cluster.urls[gone].clone();
    let mut last = None;
    let status = tokio::time::timeout(Duration::from_secs(60), async {
        loop {
            if let Some(status) = cluster.hubs[gone].try_wait().unwrap() {
                return status;
            }
            let inbox = api::inbox_path(0);
            let headers = phone.headers("GET", &inbox, &[]);
            let mut ask = reqwest::Client::new().get(format!("{url}{inbox}"));
            for (k, v) in headers {
                ask = ask.header(k, v);
            }
            if let Ok(response) = ask.send().await {
                last = Some(response.status().as_u16());
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .expect("a removed hub stops");
    assert_eq!(status.code(), Some(78), "{status}");
    assert_ne!(last, Some(200), "the last answer came from a copy that no longer follows");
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

/// `YO_MURMUR_INVITE_FILE` asks for one invite and writes it to a new file. The variable stays in the unit: a later
/// start found the file there, failed with "File exists" (exit 2) and was restarted every two seconds for good.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_hub_started_again_with_its_invite_file_serves_and_asks_no_second_invite() {
    let mut cluster = MurmCluster::start(false).await;
    let hub = 2;
    let file = cluster.root.join("invite-file");
    let env = [("YO_MURMUR_INVITE_FILE", file.to_str().unwrap())];
    cluster.kill(hub);
    cluster.restart_with(hub, &env).await;
    let token = fs::read_to_string(&file).unwrap();
    assert!(!token.trim().is_empty(), "the first start writes an invite");
    cluster.kill(hub);
    cluster.restart_with(hub, &env).await;
    assert_eq!(fs::read_to_string(&file).unwrap(), token, "and only that one");
}

/// A photo for two, deleted while the node its id hashes to is down: both DELETEs count once each and answer 204 (a
/// 503 after its fetch was marked would be sent again and count as the other recipient's), and once that node is
/// back the photo is gone from every holder, not left until its time runs out.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_photo_deleted_while_a_holder_is_down_is_gone_everywhere_once_it_is_back() {
    let mut cluster = MurmCluster::start(false).await;
    let leader = cluster.leader().await;
    let (down, other) = ((leader + 1) % 3, (leader + 2) % 3);
    let down_name = format!("hub-{down}");
    let uploader = Phone::register_with_prekeys(&cluster.urls[leader], "ines", [76; 16], 1).await;
    let id = (0..=255)
        .map(|byte| [byte, 0x5a, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
        .find(|id| {
            ["hub-0", "hub-1", "hub-2"]
                .into_iter()
                .max_by_key(|name| Sha256::new().chain_update(id).chain_update(name).finalize())
                == Some(down_name.as_str())
        })
        .unwrap();
    let key = hex(&id);
    let data = vec![0x76; 50_000];
    uploader.upload_blob(&cluster.urls[leader], id, 2, &data).await;
    let copies = "SELECT count(*) FROM message_blob WHERE id=?1";
    wait_for("both holders have the photo", Duration::from_secs(10), || cluster.stray_rows(copies, &key) >= 2).await;
    cluster.kill(down);
    // Out of the live set, so that it is routed around.
    tokio::time::sleep(Duration::from_secs(5)).await;

    let client = reqwest::Client::new();
    let path = api::blob_path(&id);
    let url = cluster.urls[other].clone();
    for fetch in 0..2 {
        let status = client.delete(format!("{url}{path}")).send().await.unwrap().status();
        assert_eq!(status, 204, "DELETE {fetch}");
    }
    // Not served again; "later" while a holder is out of reach (Murmur cannot tell gone from there yet).
    let status = client.get(format!("{url}{path}")).send().await.unwrap().status();
    assert!(matches!(status.as_u16(), 404 | 503), "{status}");
    cluster.restart(down).await;
    wait_for("no holder keeps the photo", Duration::from_secs(30), || cluster.stray_rows(copies, &key) == 0).await;
    for (i, url) in cluster.urls.iter().enumerate() {
        let status = client.get(format!("{url}{path}")).send().await.unwrap().status();
        assert_eq!(status, 404, "hub-{i}");
    }
}


// ---- operator rules: a lost or restored node never comes back (oy14, "tooling forbids risky ops") ----

/// A data dir an operator marked `restored-from-backup` does not start: exit 78 (not restarted), and the hub says to
/// remove the member and join anew.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_data_dir_marked_restored_from_backup_does_not_start() {
    let mut cluster = MurmCluster::start(false).await;
    let follower = (cluster.leader().await + 1) % 3;
    cluster.kill(follower);
    fs::write(cluster.root.join(format!("hub-{follower}/restored-from-backup")), "").unwrap();
    let (code, said) = cluster.run_to_exit(follower, Launch::Again, 30).await;
    assert_eq!(code, Some(78), "{said}");
    assert!(said.contains("restored from a backup") && said.contains("yo-hub remove"), "{said}");
}

/// A data dir restored from a copy taken before its last run, started while no member answers (Murmur cannot ask
/// anyone whether it is an older copy): the run ledger beside it refuses it at once, exit 78.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_data_dir_older_than_its_recorded_runs_does_not_start() {
    let mut cluster = MurmCluster::start(false).await;
    let follower = (cluster.leader().await + 1) % 3;
    let dir = cluster.root.join(format!("hub-{follower}"));
    let copy = cluster.root.join("backup");
    cluster.kill(follower);
    copy_dir(&dir, &copy);
    cluster.restart(follower).await;
    tokio::time::sleep(Duration::from_secs(2)).await;
    for i in 0..3 {
        cluster.kill(i);
    }
    copy_dir(&copy, &dir);
    let (code, said) = cluster.run_to_exit(follower, Launch::Again, 40).await;
    assert_eq!(code, Some(78), "{said}");
    assert!(said.contains("older than its last recorded run"), "{said}");
}

/// A node that lost its disk but kept (or copied back) its node.key does not join with it: its old member is in the
/// mesh with that key. The hub refuses before it asks the mesh anything, exit 78, saying to delete node.key.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_join_with_node_key_but_no_data_is_refused() {
    let mut cluster = MurmCluster::start(false).await;
    let leader = cluster.leader().await;
    let follower = (leader + 1) % 3;
    let dir = cluster.root.join(format!("hub-{follower}"));
    cluster.kill(follower);
    for entry in fs::read_dir(&dir).unwrap() {
        let path = entry.unwrap().path();
        if path.file_name().is_some_and(|name| name != "node.key") {
            if path.is_dir() { fs::remove_dir_all(&path).unwrap() } else { fs::remove_file(&path).unwrap() }
        }
    }
    let token = cluster.command(leader, &["invite"]).trim().to_owned();
    let (code, said) = cluster.run_to_exit(follower, Launch::Join(token), 40).await;
    assert_eq!(code, Some(78), "{said}");
    assert!(said.contains("node.key is there but the data it belongs to is gone"), "{said}");
}


/// `PUT /v1/storage` sent again after its first try was stored (its answer lost, or "later" with the outcome unknown
/// and committed after all) finds its own write: `204`, not `409` with its own data. Another write at the old
/// version is still `409`.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_storage_write_sent_again_after_it_was_stored_is_done() {
    let cluster = MurmCluster::start(false).await;
    let url = cluster.urls[1].clone();
    let phone = Phone::register_with_prekeys(&url, "mona", [87; 16], 1).await;
    let write = |data: &[u8]| yoip::encode(&api::Storage { version: 0, data: data.to_vec().into() });
    let put = async |body: Vec<u8>| phone.signed(&url, reqwest::Method::PUT, api::STORAGE, body).await.status().as_u16();
    assert_eq!(put(write(b"first")).await, 204);
    assert_eq!(put(write(b"first")).await, 204, "the same write again: done");
    assert_eq!(put(write(b"other")).await, 409, "another write at the old version");
}


/// A hub that joined already and starts again with an invite Murmur refuses for good (spent, or another mesh's, as
/// here): its data dir holds a member's state, so it starts as that member instead of exiting 78 for good.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_member_started_again_with_a_refused_invite_starts_as_the_member() {
    let mut cluster = MurmCluster::start(false).await;
    let other = MurmCluster::start(false).await;
    let foreign = other.command(0, &["invite"]).trim().to_owned();
    let follower = (cluster.leader().await + 1) % 3;
    cluster.kill(follower);
    let (hub, url) = cluster.spawn(follower, Launch::Join(foreign)).await;
    cluster.hubs[follower] = hub;
    cluster.urls[follower] = url;
    cluster.wait_serving(follower).await;
    let st = cluster.status(follower);
    assert_eq!(st["id"], format!("hub-{follower}"), "{st}");
}

/// A leave that cannot finish (here: the other voters do not answer) is an error, and the hub keeps running: the
/// operator is told that it is still counted and what to do, never "ok".
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_leave_that_cannot_finish_says_what_to_do_and_the_hub_keeps_running() {
    let mut cluster = MurmCluster::start(false).await;
    cluster.three_voters().await;
    let leader = cluster.leader().await;
    let leaving = (leader + 1) % 3;
    let others: Vec<usize> = (0..3).filter(|&i| i != leaving).collect();
    for &i in &others {
        cluster.signal(i, "-STOP");
    }
    let (code, out, err) = cluster.try_command(leaving, &["leave"]);
    for &i in &others {
        cluster.signal(i, "-CONT");
    }
    assert_ne!(code, Some(0), "{out}");
    assert!(err.contains("leave did not finish") && err.contains("yo-hub remove"), "{err}");
    assert!(cluster.hubs[leaving].try_wait().unwrap().is_none(), "the hub keeps running");
}


/// RUST_LOG brings Murmur's and openraft's own lines (leader changes, elections) to stderr; without it the output
/// stays as before (warnings only).
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn rust_log_shows_murmur_and_openraft_lines_and_none_without_it() {
    let mut cluster = MurmCluster::start(false).await;
    let follower = (cluster.leader().await + 1) % 3;
    let mut said = Vec::new();
    for env in [&[("RUST_LOG", "info")][..], &[][..]] {
        cluster.kill(follower);
        let log = cluster.root.join(format!("log-{}", said.len()));
        let mut env = env.to_vec();
        env.push(("TEST_STDERR", log.to_str().unwrap()));
        let (hub, url) = cluster.spawn_with(follower, Launch::Again, &env).await;
        cluster.hubs[follower] = hub;
        cluster.urls[follower] = url;
        cluster.wait_serving(follower).await;
        tokio::time::sleep(Duration::from_secs(2)).await;
        said.push(fs::read_to_string(&log).unwrap());
    }
    let traced = |text: &str| text.lines().any(|l| l.contains(" INFO ") && (l.contains("murmur") || l.contains("openraft")));
    assert!(traced(&said[0]), "with RUST_LOG=info: {}", said[0]);
    assert!(!said[1].lines().any(|l| l.contains(" INFO ")), "without it: {}", said[1]);
}


/// `yo-hub remove NAME` resolves the name to the member id and generation, removes by both and names them. Repeating
/// with them is safe (that admission is gone already, which is no error); the name is no member any more.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn operator_remove_names_the_member_id_and_a_repeat_by_id_is_safe() {
    let mut cluster = MurmCluster::start(false).await;
    cluster.three_voters().await;
    let leader = cluster.leader().await;
    let gone = (leader + 1) % 3;
    let st = cluster.status(gone);
    let (id, generation) = (st["member_id"].as_str().unwrap().to_owned(), st["generation"].as_str().unwrap().to_owned());
    cluster.kill(gone);
    let name = format!("hub-{gone}");
    let mut removed = cluster.try_command(leader, &["remove", &name]);
    for _ in 0..40 {
        if removed.0 == Some(0) {
            break;
        }
        tokio::time::sleep(Duration::from_millis(500)).await;
        removed = cluster.try_command(leader, &["remove", &name]);
    }
    assert_eq!(removed.1.trim(), format!("ok: removed {name} (member id {id}, generation {generation})"), "{removed:?}");
    let again = cluster.try_command(leader, &["remove", "--id", &id, "--generation", &generation]);
    assert!(again.0 == Some(0) && again.1.contains("is no member any more"), "{again:?}");
    let by_name = cluster.try_command(leader, &["remove", &name]);
    assert!(by_name.0 != Some(0) && by_name.2.contains("no member named"), "{by_name:?}");
}

/// `yo-hub status --json` names this node's member id, whether it is leaving, and the rows it still has to hand
/// over (null: no handover under way).
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn status_names_the_member_id_and_the_handover_left() {
    let cluster = MurmCluster::start(false).await;
    let st = cluster.status(0);
    assert!(st["member_id"].as_str().is_some_and(|id| id.parse::<u64>().is_ok()), "{st}");
    assert!(st["generation"].as_str().is_some_and(|g| g.parse::<u64>().is_ok()), "{st}");
    assert!(st["members"].as_array().unwrap().iter().all(|m| m["generation"].is_string()), "{st}");
    assert_eq!((st["leaving"].clone(), st["handover_pending"].clone()), (serde_json::json!(false), serde_json::Value::Null));
    assert!(st["members"].as_array().unwrap().iter().all(|m| m["member_id"].is_string()), "{st}");
}


/// `yo-hub status --json` says whether the mesh is safe to update (Murmur's upgrade blockers): not right after two
/// nodes joined, naming why. It reports sync from Murmur's own progress (applied, the leader's commit, how far behind,
/// when the leader was heard) and every member's `retired`.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn status_says_whether_an_update_is_safe_and_why_not() {
    let cluster = MurmCluster::start(false).await;
    let st = cluster.status(1);
    assert_eq!(st["upgrade"]["safe"], false, "{st}");
    let blockers = st["upgrade"]["blockers"].as_array().unwrap();
    assert!(blockers.iter().any(|b| b.as_str().unwrap().contains("joined less than 5 minutes ago")), "{st}");
    assert!(st["lag"].is_u64() && st["leader_heard_ms"].is_u64(), "{st}");
    assert!(st["sync"]["done"].as_u64().unwrap() > 0, "{st}");
    assert!(st["members"].as_array().unwrap().iter().all(|m| m["retired"] == false), "{st}");
}

/// A read barrier that fails (here: a follower whose leader and other voter are frozen) answers 503, and status names
/// why it failed, Murmur's reason.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_failed_read_barrier_is_503_and_status_names_its_reason() {
    let cluster = MurmCluster::start(false).await;
    cluster.three_voters().await;
    let leader = cluster.leader().await;
    let follower = (leader + 1) % 3;
    let others: Vec<usize> = (0..3).filter(|&i| i != follower).collect();
    for &i in &others {
        cluster.signal(i, "-STOP");
    }
    let made_up = [0xEE; 16];
    let delivery = deliver_status(&cluster.urls[follower], &made_up, &[0; 32]).await;
    let st = cluster.status(follower);
    for &i in &others {
        cluster.signal(i, "-CONT");
    }
    assert_eq!(delivery, 503);
    let reason = st["read_barrier_failed"]["reason"].as_str().unwrap_or_default().to_owned();
    assert!(!reason.is_empty() && st["read_barrier_failed"]["ago_ms"].is_u64(), "{st}");
    assert!(
        ["leader", "majority", "read point", "applying"].iter().any(|w| reason.contains(w)),
        "{reason}"
    );
}
