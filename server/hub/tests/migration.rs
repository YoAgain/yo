use rusqlite::{params, Connection};
use std::{fs, net::TcpListener, process::Command};

#[tokio::test]
async fn imports_schema_11_without_modifying_the_source() {
    let dir = tempfile::tempdir().unwrap();
    let old = dir.path().join("old.db");
    drop(yo_hub::db::Db::open(old.to_str().unwrap()).unwrap());
    let db = Connection::open(&old).unwrap();
    let user = [3u8; 16];
    let device = [5u8; 16];
    db.execute("INSERT INTO account(id,account_key,created_at) VALUES(?,zeroblob(32),1)", [user]).unwrap();
    db.execute("INSERT INTO account_device(id,user_id,device_key,auth_key,push_platform,push_token,created_at,last_seen_at) VALUES(?,?,zeroblob(32),zeroblob(32),0,x'',1,1)",params![device,user]).unwrap();
    db.execute("INSERT INTO account_prekey VALUES(?,2,14,x'01',x'')", [device]).unwrap();
    db.execute("INSERT INTO message(id,device_id,envelope,received_at) VALUES(42,?,x'01ff',1234)", [device]).unwrap();
    db.execute("INSERT INTO stat_minute VALUES('yo-in',1,2)", []).unwrap();
    db.execute("ALTER TABLE account_device ADD COLUMN old_mesh_hint TEXT", []).unwrap();
    db.execute("INSERT INTO support_report VALUES(?,?,1,123)", params![device, user]).unwrap();
    let blob = [7u8; 16];
    db.execute(
        "INSERT INTO message_blob(id,user_id,size,fetches_left,created_at) VALUES(?,?,4,2,123)",
        params![blob, user],
    )
    .unwrap();
    let files = dir.path().join("blobs/07");
    fs::create_dir_all(&files).unwrap();
    fs::write(files.join(format!("{}.123", "07".repeat(16))), [0, 1, 128, 255]).unwrap();
    drop(db);
    let before = fs::read(&old).unwrap();
    let dst = dir.path().join("new");
    let mut cfg: toml::Table = toml::from_str(include_str!("../murmur.toml")).unwrap();
    cfg["node"]["data_dir"] = "new".into();
    cfg["node"]["listen"] = TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().to_string().into();
    fs::write(dir.path().join("murmur.toml"), toml::to_string(&cfg).unwrap()).unwrap();
    let run = || {
        Command::new(env!("CARGO_BIN_EXE_yo-hub"))
            .env_clear()
            .current_dir(dir.path())
            .args(["migrate", "--from", "old.db"])
            .output()
            .unwrap()
    };
    let result = run();
    assert!(result.status.success(), "{}", String::from_utf8_lossy(&result.stderr));
    assert!(!run().status.success(), "never overwrite a completed import");
    assert_eq!(fs::read(old).unwrap(), before);
    let value =
        |file, sql| Connection::open(dst.join(file)).unwrap().query_row(sql, [], |r| r.get::<_, i64>(0)).unwrap();
    assert_eq!(value("stray.db", "SELECT count(*) FROM records WHERE id LIKE 'support_report%'"), 1);
    assert_eq!(value("stray.db", "SELECT count(*) FROM records WHERE id LIKE 'message_blob%'"), 1);
    assert_eq!(value("app.db", "SELECT id FROM account_prekey"), 14);
    assert_eq!(value("local.db", "SELECT n FROM stat_minute"), 2);
    assert_eq!(value("stray.db", "SELECT count(*) FROM records WHERE id='message'||char(0)||'42'"), 1);
    cfg["node"]["data_dir"] = dst.to_str().unwrap().into();
    let config = murmur::Config::from_toml(&toml::to_string(&cfg).unwrap()).unwrap();
    let node = murmur::Node::start(config).await.unwrap();
    let mut file = node.open_stray_file_from("message_blob", &"07".repeat(16), None).await.unwrap();
    let mut bytes = Vec::new();
    tokio::io::AsyncReadExt::read_to_end(&mut file, &mut bytes).await.unwrap();
    assert_eq!(bytes, [0, 1, 128, 255]);
    node.stop().await.unwrap();
}
