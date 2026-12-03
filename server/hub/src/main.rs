//! yo-hub: reads its configuration from the environment and serves.
//!
//!   YO_LISTEN             address, default 127.0.0.1:8080 (behind a Cloudflare Tunnel); a socket from systemd
//!                         (LISTEN_FDS, `yo-hub.socket`) goes first. Relay default 127.0.0.1:8090, comma-separated
//!                         for several
//!   YO_DB                 SQLite file, default yo-hub.sqlite
//!   YO_TRUST_CLOUDFLARE   1: take the client address from CF-Connecting-IP
//!   YO_ROBOT_RANGES       ADDRESS/BITS, comma-separated: test robots, whose support messages, reports and
//!                         diagnostics are answered 204 and dropped; default Firebase Test Lab's (config::ROBOT_RANGES)
//!   YO_APPLE_APP_IDS      TEAMID.bundle.id, comma-separated: apps that may make passkeys for this hub's domain
//!   YO_ATTEST             1: measure device attestation; off by default
//!   YO_NAME_ATTEST        on: new names 4+ with attestation in Register, 12+ without; off (default): YO_NAME_MIN
//!   YO_PLAY_INTEGRITY_DECRYPT_KEY, YO_PLAY_INTEGRITY_VERIFY_KEY, YO_PLAY_PACKAGE (see README)
//!   YO_APNS_KEY_FILE, YO_APNS_KEY_ID, YO_APNS_TEAM_ID, YO_APNS_TOPIC
//!   YO_FCM_SERVICE_ACCOUNT_FILE, YO_ASSET_LINKS_FILE
//!   YO_RESERVED_FILE      deprecated: accepted but ignored; names live in the database.
//!   YO_BLOB_DIR           photos and videos (spec 4.3), one file each; default `blobs` beside YO_DB. Not for the
//!                         database's backup: blobs are fleeting.
//!   YO_BLOB_BUDGET_MB     all blobs together at most, default 16384 (16 GiB); uploads beyond are refused (507)
//!   YO_BLOB_MIN_FREE_MB   uploads are refused while the disk has less free, default 4096 (4 GiB)
//!   YO_HUB_KEY_FILE       required: the hub's Curve25519 private key (32 bytes, `yo-hub hub-key new`), which signs
//!                         answers handing out keys (spec 4.1, XEdDSA); its public half is pinned in the apps
//!   YO_SERVER_CERT_FILE   required: the server key and its certificate by the trust root (spec 4.1), which sign the
//!                         devices' sender certificates; the trust root's public key is pinned in the apps
//!   YO_OHTTP_KEY_FILE     optional: 32 bytes of key material for the OHTTP key (spec 4.1), key id
//!                         YO_OHTTP_KEY_ID (default 1); YO_OHTTP_SPARE_FILE and YO_OHTTP_SPARE_KEY_ID (default 2)
//!                         the spare. Without, /v1/ohttp is off. Its key config is pinned in the apps.
//!   YO_DIRECT_GONE        1: after the OHTTP cutoff the direct YoIP routes answer 426 (apps before it update)
//!   YO_ZK_PARAMS_FILE     required: the zkgroup ServerSecretParams of its groups (spec 3.4); their public half is
//!                         pinned in the apps
//!
//! Sender-certificate keys (Signal's: a trust root kept offline, a server certificate on the hub):
//!   yo-hub trust-root new ROOT_FILE                     a new trust root (its private key, 32 bytes, 0600); prints
//!                                                       its public key, base64url, for the apps
//!   yo-hub trust-root server ROOT_FILE KEY_ID OUT_FILE  a new server key with its certificate by that root: the hub's
//!                                                       YO_SERVER_CERT_FILE (0600)
//!
//! The hub key (signed answers, spec 4.1):
//!   yo-hub hub-key new FILE                             a new hub key (its private key, 32 bytes, 0600): the hub's
//!                                                       YO_HUB_KEY_FILE; prints its public key, base64url, for the apps
//!   yo-hub hub-key public FILE                          prints it again
//!
//! Group keys (Signal's zkgroup server params, spec 3.4):
//!   yo-hub zk new FILE                                  new ServerSecretParams (0600), the hub's YO_ZK_PARAMS_FILE;
//!                                                       prints the public params, base64url, for the apps
//!   yo-hub zk public FILE                               prints them again
//!
//! OHTTP keys (spec 4.1):
//!   yo-hub ohttp new FILE KEY_ID                        new key material (32 bytes, 0600), YO_OHTTP_KEY_FILE or
//!                                                       YO_OHTTP_SPARE_FILE; prints its key config, base64url, to pin
//!   yo-hub ohttp public FILE KEY_ID                     prints it again

use std::sync::Arc;
use yo_hub::config::{
    parse_min_app, parse_ranges, read_hub_key, ApnsConfig, BlobConfig, Config, FcmConfig, Limits, ROBOT_RANGES,
};
use yo_hub::{push, Hub};
use yoip::b64;

fn var(name: &str) -> Option<String> {
    std::env::var(name).ok().filter(|v| !v.is_empty())
}

fn file(name: &str) -> Result<Option<String>, String> {
    var(name).map(|path| std::fs::read_to_string(&path).map_err(|e| format!("{name}: {e}"))).transpose()
}

/// A variable's value as `T`, if `valid`; `default` when unset.
fn parsed<T: std::str::FromStr>(name: &str, default: T, valid: fn(&T) -> bool, what: &str) -> Result<T, String> {
    var(name).map_or(Ok(default), |text| text.parse().ok().filter(valid).ok_or(format!("{name}: {what}")))
}

fn megabytes(name: &str, default: u64) -> Result<u64, String> {
    let bytes = |mb: String| mb.parse::<u64>().ok()?.checked_mul(1024 * 1024);
    var(name).map_or(Ok(default), |mb| bytes(mb).ok_or(format!("{name}: a number of MiB")))
}

fn hub_config_path(arg: Option<&str>) -> Option<std::path::PathBuf> {
    arg.map(str::to_owned)
        .or_else(|| var("YO_CONFIG"))
        .map(std::path::PathBuf::from)
        .map(|p| if p.is_dir() { p.join("hub.toml") } else { p })
        .or_else(|| std::path::Path::new("hub.toml").is_file().then(|| "hub.toml".into()))
}

fn node_config_path(hub: Option<&std::path::Path>) -> Option<std::path::PathBuf> {
    hub.map(|p| p.with_file_name("murmur.toml")).or_else(|| var("MURMUR_CONFIG").map(Into::into))
}

fn config(config_arg: Option<&str>) -> Result<(Config, String), String> {
    let path = hub_config_path(config_arg);
    let file_config = path
        .as_ref()
        .map(|path| {
            let raw = std::fs::read_to_string(path).map_err(|e| format!("{}: {e}", path.display()))?;
            toml::from_str::<yo_hub::config::HubConfigFile>(&raw).map_err(|e| format!("{}: {e}", path.display()))
        })
        .transpose()?;
    let base = path.as_deref().and_then(|p| p.parent()).unwrap_or(std::path::Path::new("."));
    let node_config = node_config_path(path.as_deref()).map(|config| yo_hub::config::MurmurConfig {
        config,
        join: var("YO_MURMUR_JOIN"),
        new_mesh: var("YO_MURMUR_NEW_MESH").as_deref() == Some("1"),
    });
    let credential = |env: &str, name: &str| var(env).map(std::path::PathBuf::from).unwrap_or_else(|| base.join(name));
    let push = file_config.as_ref().map(|c| c.push.clone()).unwrap_or_default();
    let push_enabled = file_config.is_none() || push.enabled;
    let read_setting = |path: &std::path::Path| {
        std::fs::read_to_string(base.join(path)).map_err(|e| format!("{}: {e}", path.display()))
    };
    let push_file = |path: Option<&std::path::Path>, env: &str| {
        if !push_enabled {
            return Ok(None);
        }
        match path {
            Some(path) => read_setting(path).map(Some),
            None => file(env),
        }
    };
    let setting = |value: Option<String>, env: &str| value.or_else(|| var(env)).ok_or_else(|| format!("missing {env}"));
    let apns = match push_file(push.apns_key_file.as_deref(), "YO_APNS_KEY_FILE")? {
        Some(key_pem) => Some(ApnsConfig {
            key_pem,
            key_id: setting(push.apns_key_id, "YO_APNS_KEY_ID")?,
            team_id: setting(push.apns_team_id, "YO_APNS_TEAM_ID")?,
            topic: setting(push.apns_topic, "YO_APNS_TOPIC")?,
        }),
        None => None,
    };
    let fcm = push_file(push.fcm_service_account_file.as_deref(), "YO_FCM_SERVICE_ACCOUNT_FILE")?
        .map(|service_account_json| FcmConfig { service_account_json });
    let db_path = var("YO_DB").unwrap_or_else(|| "yo-hub.sqlite".into());
    let blobs = BlobConfig {
        dir: var("YO_BLOB_DIR").map(Into::into).unwrap_or_else(|| {
            let db = std::path::Path::new(&db_path);
            db.parent().unwrap_or(std::path::Path::new(".")).join("blobs")
        }),
        budget_bytes: megabytes("YO_BLOB_BUDGET_MB", BlobConfig::DEFAULT_BUDGET_BYTES)?,
        min_free_bytes: megabytes("YO_BLOB_MIN_FREE_MB", BlobConfig::DEFAULT_MIN_FREE_BYTES)?,
    };
    if var("YO_RESERVED_FILE").is_some() {
        eprintln!("yo-hub: YO_RESERVED_FILE is deprecated and ignored; manage reserved names through admin");
    }
    let attest =
        file_config.as_ref().map_or_else(|| var("YO_ATTEST").as_deref() == Some("1"), |c| c.attestation.enabled);
    let attestation = file_config.as_ref().map(|c| c.attestation.clone()).unwrap_or_default();
    let play_key = |path, env| {
        if !attest {
            return Ok(None);
        }
        match path {
            Some(path) => read_setting(path).map(|text| Some(text.trim().to_owned())),
            None => Ok(var(env)),
        }
    };
    let play_keys = match (
        play_key(attestation.play_decrypt_key_file.as_deref(), "YO_PLAY_INTEGRITY_DECRYPT_KEY")?,
        play_key(attestation.play_verify_key_file.as_deref(), "YO_PLAY_INTEGRITY_VERIFY_KEY")?,
    ) {
        (Some(decrypt), Some(verify)) if attest => {
            use base64::{engine::general_purpose::STANDARD, Engine};
            let decrypt = STANDARD
                .decode(decrypt)
                .ok()
                .and_then(|v| v.try_into().ok())
                .ok_or("invalid YO_PLAY_INTEGRITY_DECRYPT_KEY")?;
            let verify = STANDARD.decode(verify).map_err(|_| "invalid YO_PLAY_INTEGRITY_VERIFY_KEY")?;
            use aws_lc_rs::signature::{ParsedPublicKey, ECDSA_P256_SHA256_FIXED};
            if verify.first() != Some(&0x30) {
                return Err("YO_PLAY_INTEGRITY_VERIFY_KEY: expected DER SubjectPublicKeyInfo".into());
            }
            ParsedPublicKey::new(&ECDSA_P256_SHA256_FIXED, &verify)
                .map_err(|_| "invalid YO_PLAY_INTEGRITY_VERIFY_KEY")?;
            Some(yo_hub::config::PlayKeys { decrypt, verify })
        }
        _ => None,
    };
    if attest && play_keys.is_none() {
        eprintln!("yo-hub: Play Integrity keys not configured; Android attestation unjudged");
    }
    let mut defaults =
        if var("YO_LIMITS").as_deref() == Some("unlimited") { Limits::unlimited() } else { Limits::default() };
    if let Some(c) = &file_config {
        if let Some(n) = c.limits.accounts_per_ip_per_day {
            defaults.accounts_per_ip_per_day = n;
        }
        if let Some(n) = c.limits.new_contacts_per_day {
            defaults.request_recipients_per_sender = n.into();
        }
        if let Some(n) = c.limits.storage_per_user {
            defaults.blob_bytes_stored_per_user = n;
        }
    }
    let config = Config {
        mail_enabled: file_config.as_ref().is_none_or(|c| c.mail.enabled),
        diag_enabled: file_config.as_ref().is_none_or(|c| c.diag.enabled),
        support_enabled: file_config.as_ref().is_none_or(|c| c.support.enabled),
        push_enabled,
        killswitch_enabled: file_config.as_ref().is_some_and(|c| c.killswitch.enabled),
        add_devices: var("YO_ADD_DEVICES").as_deref() == Some("1"),
        admin_token: var("YO_ADMIN_TOKEN"),
        db_path,
        murmur: node_config,
        reserved: Vec::new(), // the names live in the database, added through the admin page
        trust_cloudflare: var("YO_TRUST_CLOUDFLARE").as_deref() == Some("1"),
        robot_ranges: parse_ranges(&var("YO_ROBOT_RANGES").unwrap_or_else(|| ROBOT_RANGES.to_owned()))?,
        attest,
        play_keys,
        play_package: attestation
            .play_package
            .or_else(|| var("YO_PLAY_PACKAGE"))
            .unwrap_or_else(|| "app.justyo.android".into()),
        apple_app_ids: var("YO_APPLE_APP_IDS")
            .map(|ids| ids.split(',').map(|id| id.trim().to_string()).filter(|id| !id.is_empty()).collect())
            .unwrap_or_default(),
        asset_links: file("YO_ASSET_LINKS_FILE")?
            .map(|file| serde_json::from_str(&file).map_err(|error| format!("YO_ASSET_LINKS_FILE: {error}")))
            .transpose()?,
        limits: defaults,
        apns,
        fcm,
        blobs,
        min_app: var("YO_MIN_APP").map(|text| parse_min_app(&text)).transpose()?.unwrap_or_default(),
        name_attest: var("YO_NAME_ATTEST").as_deref() == Some("on"),
        name_min: parsed("YO_NAME_MIN", yo_hub::config::NAME_MIN, |n| (1..=16).contains(n), "1 to 16")?,
        hub_key: read_hub_key(credential("YO_HUB_KEY_FILE", "hub.key").to_str().ok_or("invalid key path")?)?,
        server_certificate: std::fs::read(credential("YO_SERVER_CERT_FILE", "server.cert"))
            .map_err(|e| format!("server certificate: {e}"))?,
        zk_params: std::fs::read(credential("YO_ZK_PARAMS_FILE", "zk.params"))
            .map_err(|e| format!("zk params: {e}"))?,
        ohttp_keys: ohttp_keys()?,
        direct_gone: var("YO_DIRECT_GONE").is_some_and(|v| v.trim() == "1"),
        bots: var("YO_BOT_ACCOUNTS").map(|text| yo_hub::config::parse_bots(&text)).transpose()?.unwrap_or_default(),
    };
    Ok((
        config,
        file_config.and_then(|c| c.listen).or_else(|| var("YO_LISTEN")).unwrap_or_else(|| "127.0.0.1:8080".into()),
    ))
}

/// The OHTTP keys (`Config::ohttp_keys`): current, then spare; each optional.
fn ohttp_keys() -> Result<Vec<(u8, [u8; 32])>, String> {
    let var = |name: &str| std::env::var(name).ok().filter(|v| !v.trim().is_empty());
    let mut keys = Vec::new();
    for (file, id, default) in
        [("YO_OHTTP_KEY_FILE", "YO_OHTTP_KEY_ID", 1u8), ("YO_OHTTP_SPARE_FILE", "YO_OHTTP_SPARE_KEY_ID", 2)]
    {
        let Some(path) = var(file) else { continue };
        let id = match var(id) {
            Some(text) => text.trim().parse().map_err(|_| format!("{id}: 0 to 255"))?,
            None => default,
        };
        keys.push((id, read_hub_key(&path)?));
    }
    if keys.len() == 2 && keys[0].0 == keys[1].0 {
        return Err("YO_OHTTP_KEY_ID and YO_OHTTP_SPARE_KEY_ID must differ".into());
    }
    Ok(keys)
}

/// Writes a new file readable by its owner alone, never over one that is there; prints the public half, base64url.
fn write_new(path: &str, bytes: &[u8], public: Option<&[u8]>) -> Result<(), String> {
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;
    let mut file = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(path)
        .map_err(|e| format!("{path}: {e}"))?;
    file.write_all(bytes).and_then(|()| file.sync_all()).map_err(|e| format!("{path}: {e}"))?;
    if let Some(public) = public {
        println!("{}", b64(public));
    }
    Ok(())
}

/// `yo-hub trust-root …`, `yo-hub hub-key …`, `yo-hub zk …` (see above).
fn tool(args: &[String]) -> Result<(), String> {
    let read = |file: &str| std::fs::read(file).map_err(|e| format!("{file}: {e}"));
    match args.iter().map(String::as_str).collect::<Vec<_>>()[..] {
        ["trust-root", "new", root] => {
            let (private, public) = yo_hub::certificate::new_root();
            write_new(root, &private, Some(&public))
        }
        ["trust-root", "server", root, key_id, out] => {
            let key_id = key_id.parse::<u32>().map_err(|_| "KEY_ID: a number".to_string())?;
            write_new(out, &yo_hub::certificate::server_file(&read(root)?, key_id)?, None)
        }
        ["hub-key", "new", file] => {
            let (private, public) = yo_hub::config::new_hub_key();
            write_new(file, &private, Some(&public))
        }
        ["hub-key", "public", file] => {
            println!("{}", b64(&yo_hub::config::hub_public_key(&read_hub_key(file)?)));
            Ok(())
        }
        ["zk", "new", file] => {
            let (secret, public) = yo_hub::groups::new_params();
            write_new(file, &secret, Some(&public))
        }
        ["zk", "public", file] => {
            println!("{}", b64(yo_hub::groups::Zk::from_bytes(&read(file)?)?.public()));
            Ok(())
        }
        ["ohttp", "new", file, id] => {
            let id = id.parse().map_err(|_| "KEY_ID: 0 to 255")?;
            let mut ikm = [0u8; 32];
            getrandom::fill(&mut ikm).map_err(|e| e.to_string())?;
            let public = yo_hub::ohttp::key_config(id, &ikm)?;
            write_new(file, &ikm, Some(&public))
        }
        ["ohttp", "public", file, id] => {
            let id = id.parse().map_err(|_| "KEY_ID: 0 to 255")?;
            println!("{}", b64(&yo_hub::ohttp::key_config(id, &read_hub_key(file)?)?));
            Ok(())
        }
        ["test-keys", dir] => {
            let dir = std::path::Path::new(dir);
            std::fs::create_dir_all(dir).map_err(|e| format!("{}: {e}", dir.display()))?;
            for (name, data) in [
                ("hub.key", yo_hub::config::TEST_HUB_KEY.as_slice()),
                ("server.cert", &yo_hub::certificate::test_file()),
                ("zk.params", &yo_hub::groups::test_params()),
                ("ohttp.key", yo_hub::config::TEST_OHTTP_KEY.as_slice()),
            ] {
                let p = dir.join(name);
                if !p.exists() {
                    write_new(p.to_str().ok_or("non-utf8 path")?, data, None)?;
                }
            }
            Ok(())
        }
        ["ohttp", ..] => Err("usage: yo-hub ohttp new FILE KEY_ID | yo-hub ohttp public FILE KEY_ID".into()),
        ["trust-root", ..] => {
            Err("usage: yo-hub trust-root new ROOT_FILE | yo-hub trust-root server ROOT_FILE KEY_ID OUT_FILE".into())
        }
        ["hub-key", ..] => Err("usage: yo-hub hub-key new FILE | yo-hub hub-key public FILE".into()),
        _ => Err("usage: yo-hub zk new FILE | yo-hub zk public FILE".into()),
    }
}

fn or_exit<T>(result: Result<T, String>) -> T {
    result.unwrap_or_else(|error| {
        eprintln!("yo-hub: {error}");
        std::process::exit(2)
    })
}

/// The listening socket systemd hands over (socket activation, `yo-hub.socket`): fd 3 when LISTEN_FDS is 1 and
/// LISTEN_PID names this process or its parent (Litestream runs the live hub with `-exec` and passes the fd on).
/// None without one: the hub binds YO_LISTEN itself.
fn from_systemd() -> Result<Option<tokio::net::TcpListener>, String> {
    use std::os::fd::FromRawFd;
    let pid = std::env::var("LISTEN_PID").ok().and_then(|pid| pid.parse::<u32>().ok());
    let fds = std::env::var("LISTEN_FDS").ok().and_then(|fds| fds.parse::<u32>().ok());
    let ours = pid.is_some_and(|pid| pid == std::process::id() || pid == std::os::unix::process::parent_id());
    if !ours || fds.is_none_or(|fds| fds == 0) {
        return Ok(None);
    }
    if fds != Some(1) {
        return Err(format!("systemd passed {} sockets, the hub takes one", fds.unwrap_or(0)));
    }
    // SAFETY: under the socket activation protocol fd 3 is a listening socket systemd opened for this process, owned
    // by nobody else here; it is taken once, at start.
    let listener = unsafe { std::net::TcpListener::from_raw_fd(3) };
    listener.set_nonblocking(true).map_err(|error| format!("socket from systemd: {error}"))?;
    tokio::net::TcpListener::from_std(listener).map(Some).map_err(|error| format!("socket from systemd: {error}"))
}

async fn shutdown_signal() {
    let mut term = or_exit(
        tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()).map_err(|error| error.to_string()),
    );
    tokio::select! {
        _ = tokio::signal::ctrl_c() => {}
        _ = term.recv() => {}
    }
    eprintln!("yo-hub: stopping");
}

/// What `yo-hub --version` prints: the hub's version, and the git revisions of yo and of the Murmur it was built with
/// (build.rs; "-dirty" for a tree with changes).
fn version() -> String {
    format!(
        "yo-hub {} (yo {}) murmur {}",
        env!("CARGO_PKG_VERSION"),
        env!("YO_HUB_REV"),
        env!("YO_MURMUR_REV")
    )
}

/// Murmur's and openraft's own log lines (leader changes, elections) to stderr, as `RUST_LOG` asks (default `warn`:
/// the output stays as it was). Timestamped unless `YO_LOG_TIME=0` (journald stamps lines itself).
fn tracing() {
    use tracing_subscriber::EnvFilter;
    let filter = EnvFilter::try_from_default_env().unwrap_or_else(|_| EnvFilter::new("warn"));
    let fmt = tracing_subscriber::fmt()
        .with_env_filter(filter)
        .with_writer(std::io::stderr)
        .with_ansi(std::io::IsTerminal::is_terminal(&std::io::stderr()));
    let installed = if var("YO_LOG_TIME").as_deref() == Some("0") {
        fmt.without_time().try_init()
    } else {
        fmt.try_init()
    };
    if let Err(error) = installed {
        eprintln!("yo-hub: no log subscriber: {error}");
    }
}

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.first().is_some_and(|s| s == "--version" || s == "version") {
        println!("{}", version());
        return;
    }
    tracing();
    if args.first().is_some_and(|s| s == "migrate") {
        let [_, flag, path] = args.as_slice() else {
            return or_exit(Err("usage: yo-hub migrate --from old.db".into()));
        };
        if flag != "--from" {
            return or_exit(Err("usage: yo-hub migrate --from old.db".into()));
        }
        let source = std::path::Path::new(path);
        let node = var("MURMUR_CONFIG").unwrap_or_else(|| "murmur.toml".into());
        let blobs = var("YO_BLOB_DIR").map(Into::into).unwrap_or_else(|| source.with_file_name("blobs"));
        return or_exit(yo_hub::migration::migrate(source, node.as_ref(), &blobs).map_err(|e| e.to_string()));
    }
    if args
        .first()
        .is_some_and(|command| ["hub-key", "zk", "trust-root", "ohttp", "test-keys"].contains(&command.as_str()))
    {
        return or_exit(tool(&args));
    }
    if let Some((command, args)) =
        args.split_first().filter(|(cmd, _)| matches!(cmd.as_str(), "invite" | "leave" | "remove" | "status"))
    {
        const USAGE: &str = "usage: yo-hub {invite|leave|remove NODE|remove --id ID --generation G|status --json} [--config DIR]";
        // The command as the running hub takes it, and what is left for `--config`.
        let (sent, args): (Vec<&str>, Option<&[String]>) = match (command.as_str(), args) {
            ("status", [flag, rest @ ..]) if flag == "--json" => (vec!["status"], Some(rest)),
            ("status", _) => (vec![], None),
            ("remove", [flag, id, gflag, generation, rest @ ..]) if flag == "--id" && gflag == "--generation" => {
                (vec!["remove-id", id.as_str(), generation.as_str()], Some(rest))
            }
            ("remove", [node, rest @ ..]) if !node.starts_with("--") => (vec!["remove", node.as_str()], Some(rest)),
            ("remove", _) => (vec![], None),
            (command, args) => (vec![command], Some(args)),
        };
        let config_arg = match args {
            Some([]) => None,
            Some([flag, path]) if flag == "--config" => Some(path.as_str()),
            _ => return or_exit(Err(USAGE.into())),
        };
        let path = or_exit(
            node_config_path(hub_config_path(config_arg).as_deref())
                .ok_or_else(|| "missing Murmur config".to_owned()),
        );
        let reply = or_exit(yo_hub::ops::request(&sent, &path).await.map_err(|e| e.to_string()));
        println!("{reply}");
        return;
    }
    let config_arg = match args.as_slice() {
        [flag, path] if flag == "--config" => Some(path.as_str()),
        [] => None,
        _ => return or_exit(Err("usage: yo-hub [--config hub.toml]".into())),
    };
    let (config, listen) = or_exit(config(config_arg));
    let admin = match &config.murmur {
        Some(cfg) => Some(or_exit(yo_hub::ops::Admin::bind(&cfg.config).await.map_err(|e| e.to_string()))),
        None => None,
    };
    let trust_cloudflare = config.trust_cloudflare;
    let hub = Hub::open(config, Arc::new(push::Https::default())).unwrap_or_else(|failure| {
        eprintln!("yo-hub: {}", failure.message);
        // Refused for good: 78, which the units do not restart (`RestartPreventExitStatus=78`); starting again
        // would only ask the mesh the same question every two seconds.
        if failure.for_good {
            eprintln!("yo-hub: not restarting: this node needs the operator (see the message above)");
            std::process::exit(78)
        }
        std::process::exit(2)
    });
    if let Some(admin) = &admin {
        admin.serving();
    }
    // Once per data dir: the file stays, and the variable often stays in the unit. Asking again on every start
    // would fail at `write_new` (exit 2, restarted every two seconds for good).
    if let Some(path) = var("YO_MURMUR_INVITE_FILE").filter(|path| !std::path::Path::new(path).exists()) {
        let node = or_exit(hub.murmur().ok_or_else(|| "invite requires MURMUR_CONFIG".to_owned()));
        let token = or_exit(node.invite().await.map_err(|err| err.to_string()));
        or_exit(write_new(&path, token.as_bytes(), None));
    }
    let listener = match or_exit(from_systemd()) {
        Some(listener) => {
            eprintln!("yo-hub: listening on the socket from systemd");
            listener
        }
        None => {
            let listener =
                or_exit(tokio::net::TcpListener::bind(&listen).await.map_err(|error| format!("{listen}: {error}")));
            eprintln!("yo-hub: listening on {listen}");
            listener
        }
    };
    if trust_cloudflare && !listener.local_addr().is_ok_and(|a| a.ip().is_loopback()) {
        // CF-Connecting-IP is believed: whoever reaches this address without Cloudflare names any address it likes
        // and passes every per-address limit.
        eprintln!("yo-hub: YO_TRUST_CLOUDFLARE with {listen}, not a loopback address: only cloudflared may reach it");
    }
    let running = hub.clone();
    let left = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let leaving = left.clone();
    let result = hub
        .serve(listener, async move {
            if let Some(admin) = admin {
                tokio::select! {
                    _ = shutdown_signal() => {}
                    result = admin.serve(&running) => match result {
                        Ok(()) => leaving.store(true, std::sync::atomic::Ordering::SeqCst),
                        Err(e) => eprintln!("yo-hub: admin socket: {e}"),
                    }
                }
            } else {
                shutdown_signal().await;
            }
        })
        .await;
    if let Err(error) = result {
        eprintln!("yo-hub: {error}");
        std::process::exit(yo_hub::exit_status(&error, 1));
    }
    if left.load(std::sync::atomic::Ordering::SeqCst) {
        // Like a removed node: starting again cannot serve (Murmur refuses it), so 78, which the units do not
        // restart; 0 would be restarted by `Restart=always` only to be refused.
        eprintln!("yo-hub: this node left the mesh; it serves again only after joining with a new token");
        std::process::exit(78);
    }
}
