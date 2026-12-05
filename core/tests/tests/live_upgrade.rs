//! The iOS path against LIVE (ignored, by hand): the bindings, a state database, OHTTP and the pins as Hub.swift sets
//! them. YO_LIVE_PHASE=make (run from v1.0.2: two accounts, Yos both ways, the databases kept in YO_LIVE_DIR) or
//! open (run from 1.0.3-RC1: the databases opened, the app's start steps, Yos both ways).

use std::path::{Path, PathBuf};
use std::sync::Arc;
use yo::{HttpResult, HttpTransport, MessageKind, YoClient, YoEvent};
use yo_tests::{Disk, Http, Process};

const LIVE: &str = "https://hub.justyo.app";
const SWIFT: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/../../apps/ios/YoApp/Sources/YoApp/Shared/Hub.swift");

struct App(Arc<Http>);

impl HttpTransport for App {
    fn opened(&self, _: String, _: String, _: u16) {}

    fn request(&self, method: String, path: String, headers: Vec<yo::Header>, body: Vec<u8>) -> HttpResult {
        let headers: Vec<(String, String)> = headers.into_iter().map(|h| (h.name, h.value)).collect();
        match yo_core::Transport::request(self.0.as_ref(), &method, &path, &headers, &body) {
            Ok(r) => HttpResult { status: r.status, body: r.body, error: None, headers: Vec::new() },
            Err(e) => HttpResult { status: 0, body: Vec::new(), error: Some(e), headers: Vec::new() },
        }
    }
}

/// The quoted values after `"hub.justyo.app":` in each of Hub.swift's tables (keys, trustRoots, zkParams).
fn swift_values() -> Vec<Vec<String>> {
    let text = std::fs::read_to_string(SWIFT).unwrap();
    let mut tables = Vec::new();
    let mut rest = text.as_str();
    while let Some(at) = rest.find("\"hub.justyo.app\":") {
        rest = &rest[at + "\"hub.justyo.app\":".len()..];
        let end = rest.find("\n    \"dev.justyo.app\"").or_else(|| rest.find("\"dev.justyo.app\"")).unwrap();
        let chunk = &rest[..end];
        let values: Vec<String> = chunk
            .split('"')
            .enumerate()
            .filter(|(i, _)| i % 2 == 1)
            .map(|(_, s)| s.to_owned())
            .filter(|s| s.len() >= 40)
            .collect();
        tables.push(values);
    }
    tables
}

fn pin(client: &YoClient) {
    let t = swift_values();
    assert_eq!(t.len(), 3, "keys, trust roots, zk params");
    client.set_hub_keys(t[0].iter().map(|k| oyip::unb64(k).unwrap()).collect()).unwrap();
    client.set_trust_roots(t[1].iter().map(|k| oyip::unb64(k).unwrap()).collect()).unwrap();
    client.set_zk_params(oyip::unb64(&t[2][0]).unwrap()).unwrap();
}

fn app() -> Arc<App> {
    Arc::new(App(Http::new(LIVE.into())))
}

fn copy(from: &Path, to: &Path) {
    std::fs::create_dir_all(to).unwrap();
    for end in ["", "-wal", "-shm"] {
        let f = from.join(format!("state.sqlite{end}"));
        if f.exists() {
            std::fs::copy(&f, to.join(format!("state.sqlite{end}"))).unwrap();
        }
    }
}

fn yos(events: &[YoEvent], from: &str) -> usize {
    events.iter().filter(|e| matches!(e, YoEvent::Message { user, kind: MessageKind::Yo, .. } if user == from)).count()
}

fn drain(c: &YoClient) -> Vec<YoEvent> {
    let mut all = Vec::new();
    for _ in 0..6 {
        match c.sync(3) {
            Ok(more) if more.is_empty() && !all.is_empty() => break,
            Ok(more) => all.extend(more),
            Err(e) => {
                eprintln!("sync error: {e:?}");
                break;
            }
        }
    }
    all
}

#[test]
#[ignore]
fn live_upgrade() {
    let dir = PathBuf::from(std::env::var("YO_LIVE_DIR").unwrap());
    yo::use_hub(LIVE.into(), false);
    match std::env::var("YO_LIVE_PHASE").unwrap().as_str() {
        "make" => {
            let s = format!(
                "{}",
                std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs() % 1_000_000
            );
            let mut made = Vec::new();
            for who in ["a", "p"] {
                let disk = Disk::new();
                let name = format!("VTESTIOS{}{s}", who.to_uppercase());
                let c = YoClient::register_username_db(
                    app(),
                    disk.db(),
                    vec![7; 32],
                    Some(Process::new(&disk)),
                    name.clone(),
                    None,
                    None,
                    None,
                    None,
                    0,
                    String::new(),
                    None,
                )
                .unwrap();
                pin(&c);
                made.push((who, name, c, disk));
            }
            let (a, p) = (&made[0], &made[1]);
            a.2.send(yo::SendTarget::Contact { id: p.2.user_id() }, MessageKind::Yo).unwrap();
            println!("p got from a: {}", yos(&drain(&p.2), &a.2.user_id()));
            p.2.send(yo::SendTarget::Contact { id: a.2.user_id() }, MessageKind::Yo).unwrap();
            println!("a got from p: {}", yos(&drain(&a.2), &p.2.user_id()));
            for (who, name, c, disk) in &made {
                copy(disk.dir(), &dir.join(who));
                std::fs::write(dir.join(format!("{who}.name")), name).unwrap();
                std::fs::write(dir.join(format!("{who}.id")), c.user_id()).unwrap();
            }
        }
        "open" => {
            let id = |who: &str| std::fs::read_to_string(dir.join(format!("{who}.id"))).unwrap();
            let open = |who: &str| {
                let disk = Disk::new();
                copy(&dir.join(who), disk.dir());
                let c = YoClient::open_db(app(), disk.db(), vec![7; 32], false, Some(Process::new(&disk))).unwrap();
                pin(&c);
                (c, disk)
            };
            let (a, _da) = open("a");
            let (p, _dp) = open("p");
            println!("a opened: {:?} has_vault {}", a.username(), a.has_vault());
            println!("migrate: {:?}", a.migrate_to_vault(None).map(|m| format!("{m:?}")));
            println!("vault_sync: {:?}", a.vault_sync());
            println!("a -> p: {:?}", a.send(yo::SendTarget::Contact { id: id("p") }, MessageKind::Yo).map(|e| e.len()));
            println!("p got from a: {}", yos(&drain(&p), &a.user_id()));
            println!("p -> a: {:?}", p.send(yo::SendTarget::Contact { id: id("a") }, MessageKind::Yo).map(|e| e.len()));
            println!("a got from p: {}", yos(&drain(&a), &p.user_id()));
        }
        other => panic!("phase {other}"),
    }
}
