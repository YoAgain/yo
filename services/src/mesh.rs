//! The executor on an Oy mesh (Oy spec 4.5): when Oy runs it (`OY_SVC_SOCKET`), every node runs one, each a linked
//! device of the account. A Yo is answered by the instance that claims it: the claim first, then the script, then the
//! claim marked done, and only then the answer sent, so no Yo is answered twice. An instance without an account links
//! itself through its node, and approves the others'.

use serde_json::{json, Value};
use std::io::{Read, Write};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::Duration;

/// The socket, when Oy runs this executor.
pub fn socket() -> Option<PathBuf> {
    std::env::var_os("OY_SVC_SOCKET").filter(|s| !s.is_empty()).map(PathBuf::from)
}

/// One request (HTTP/1.1, one per connection): the status and the JSON answer.
fn call(socket: &Path, method: &str, path: &str, body: Option<&Value>) -> Result<(u16, Value), String> {
    let mut stream = UnixStream::connect(socket).map_err(|e| e.to_string())?;
    stream.set_read_timeout(Some(Duration::from_secs(90))).map_err(|e| e.to_string())?;
    let body = body.map(Value::to_string).unwrap_or_default();
    let head = format!(
        "{method} {path} HTTP/1.1\r\nhost: oy\r\nconnection: close\r\ncontent-type: application/json\r\ncontent-length: {}\r\n\r\n",
        body.len()
    );
    stream.write_all(format!("{head}{body}").as_bytes()).map_err(|e| e.to_string())?;
    let mut answer = Vec::new();
    stream.take(1 << 20).read_to_end(&mut answer).map_err(|e| e.to_string())?;
    let text = String::from_utf8_lossy(&answer);
    let (head, rest) = text.split_once("\r\n\r\n").ok_or("an answer without a head")?;
    let status = head.split(' ').nth(1).and_then(|s| s.parse().ok()).ok_or("an answer without a status")?;
    let value = serde_json::from_str(rest.trim()).unwrap_or(Value::Null);
    Ok((status, value))
}

/// `call`, asked again while Oy cannot answer (it restarts, the mesh has no leader).
fn ask(socket: &Path, method: &str, path: &str, body: Option<&Value>) -> (u16, Value) {
    loop {
        match call(socket, method, path, body) {
            Ok((503, _)) | Err(_) => std::thread::sleep(Duration::from_millis(500)),
            Ok(answer) => return answer,
        }
    }
}

/// The claim of a Yo, until it is decided: the round this instance holds, or None (another did it, or it is too old).
pub fn claim(socket: &Path, id: &str) -> Option<i64> {
    loop {
        let (status, answer) = ask(socket, "POST", "/claim", Some(&json!({ "id": id })));
        match status {
            200 if answer["done"] == true => return None,
            200 => return answer["round"].as_i64(),
            202 => {
                std::thread::sleep(Duration::from_millis(answer["retry_ms"].as_u64().unwrap_or(500).clamp(50, 1000)))
            }
            _ => return None,
        }
    }
}

/// Runs `work` while the claim's round is renewed every 10 s (Oy holds a claim 30 s without a renewal).
pub fn renewing<T>(socket: &Path, id: &str, round: i64, work: impl FnOnce() -> T) -> T {
    let (stop, stopped) = std::sync::mpsc::channel::<()>();
    std::thread::scope(|scope| {
        scope.spawn(move || {
            while let Err(std::sync::mpsc::RecvTimeoutError::Timeout) = stopped.recv_timeout(Duration::from_secs(10)) {
                if ask(socket, "POST", "/claim/renew", Some(&json!({ "id": id, "round": round }))).0 == 409 {
                    return; // taken over: its done will say so
                }
            }
        });
        let out = work();
        drop(stop);
        out
    })
}

/// The claim marked done before the answer goes: false when another instance's round took it over.
pub fn done(socket: &Path, id: &str, round: i64) -> bool {
    ask(socket, "POST", "/claim/done", Some(&json!({ "id": id, "round": round }))).0 == 204
}

/// No account in `state` yet: linked through this node (`yo signin --link`, its code offered to the mesh), as a new
/// device of the account. Waits until it is.
pub fn link(socket: &Path, yo: &Path, state: &Path) -> Result<(), String> {
    let mut child = Command::new(yo)
        .args(["signin", "--link"])
        .env("YO_STATE", state)
        .env("YO_JSON", "1")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .spawn()
        .map_err(|e| format!("yo: {e}"))?;
    let mut out = child.stdout.take().ok_or("yo: no output")?;
    let mut line = Vec::new();
    let mut byte = [0u8; 1];
    while out.read(&mut byte).map_err(|e| e.to_string())? == 1 && byte[0] != b'\n' {
        line.push(byte[0]);
    }
    let code = serde_json::from_slice::<Value>(&line).ok().and_then(|v| v["link"].as_str().map(str::to_owned));
    let code = code.ok_or("yo signin --link: no link")?;
    if ask(socket, "POST", "/link", Some(&json!({ "code": code }))).0 != 204 {
        let _ = child.kill();
        return Err("Oy did not take the link".into());
    }
    eprintln!("no account here: waiting to be linked by another instance");
    let status = child.wait().map_err(|e| e.to_string())?;
    status.success().then_some(()).ok_or_else(|| format!("yo signin --link: {status}"))
}

/// This instance is that device of the account (`oy service list` shows it).
pub fn linked(socket: &Path, device: u64) {
    ask(socket, "POST", "/instance", Some(&json!({ "device": device })));
}

/// Approves, without a tap, the link codes the mesh's other instances offer (Oy spec 4.5): runs until the process ends.
pub fn approve(socket: &Path, approve: impl Fn(&str) -> bool) -> ! {
    loop {
        let (status, answer) = ask(socket, "POST", "/link-approve?wait=20", None);
        if let Some(code) = answer["code"].as_str().filter(|_| status == 200) {
            match approve(code) {
                true => eprintln!("approved a new instance"),
                false => eprintln!("a link was not approved (taken already, or expired)"),
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use serde_json::json;
    use std::io::{Read, Write};

    /// A socket that answers each connection with the next canned answer, and keeps what was asked.
    fn oy(answers: Vec<&'static str>) -> (std::path::PathBuf, std::thread::JoinHandle<Vec<String>>) {
        let path = std::env::temp_dir().join(format!("oy-svc-{}-{}.sock", std::process::id(), answers.len()));
        let _ = std::fs::remove_file(&path);
        let listener = std::os::unix::net::UnixListener::bind(&path).unwrap();
        let asked = std::thread::spawn(move || {
            let mut asked = Vec::new();
            for answer in answers {
                let (mut stream, _) = listener.accept().unwrap();
                let mut buf = [0u8; 4096];
                let n = stream.read(&mut buf).unwrap();
                asked.push(String::from_utf8_lossy(&buf[..n]).into_owned());
                stream.write_all(answer.as_bytes()).unwrap();
            }
            asked
        });
        (path, asked)
    }

    #[test]
    fn a_claim_waits_out_another_s_hold_and_learns_it_was_done() {
        let (path, asked) = oy(vec![
            "HTTP/1.1 202 Accepted\r\ncontent-length: 15\r\n\r\n{\"retry_ms\":50}",
            "HTTP/1.1 409 Conflict\r\ncontent-length: 13\r\n\r\n{\"done\":true}",
        ]);
        assert_eq!(super::claim(&path, "ab"), None);
        let asked = asked.join().unwrap();
        assert!(asked[0].starts_with("POST /claim HTTP/1.1") && asked[0].ends_with(&json!({"id": "ab"}).to_string()));
        assert_eq!(asked.len(), 2);
    }

    #[test]
    fn a_held_claim_gives_its_round_and_done_is_204_only() {
        let (path, asked) = oy(vec![
            "HTTP/1.1 200 OK\r\ncontent-length: 26\r\n\r\n{\"round\":2,\"until\":12345}",
            "HTTP/1.1 204 No Content\r\n\r\n",
            "HTTP/1.1 409 Conflict\r\ncontent-length: 13\r\n\r\n{\"lost\":true}",
        ]);
        assert_eq!(super::claim(&path, "cd"), Some(2));
        assert!(super::done(&path, "cd", 2));
        assert!(!super::done(&path, "cd", 2), "another round took it over: nothing is sent");
        assert!(asked.join().unwrap()[1].contains("\"round\":2"));
    }
}
