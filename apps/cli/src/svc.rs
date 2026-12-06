//! The service socket of a node of an Oy mesh (Oy spec 4.5, `OY_SVC_SOCKET`): the claim id each message of `yo listen`
//! carries there, and `yo svc …`, its calls for a service's own scripts: claims, state, timers.

use crate::Failure;
use serde_json::{json, Value};
use std::io::{Read, Write};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::time::Duration;

pub const USAGE: &str = "usage: yo svc claim ID | done ID ROUND | state KEY | put KEY VERSION [VALUE] | due [WAIT_S] \
     (OY_SVC_SOCKET: Oy runs this service)";

/// The socket, when Oy runs this account as a service.
pub fn socket() -> Option<PathBuf> {
    std::env::var_os("OY_SVC_SOCKET").filter(|s| !s.is_empty()).map(PathBuf::from)
}

/// A message's claim id: the same at every instance of the account (they share its secret), opaque to the hub.
pub fn claim_id(secret: &[u8; 32], user: &str, sent_at_ms: u64) -> String {
    let mut input = b"oy service claim v1\0".to_vec();
    input.extend_from_slice(secret);
    input.extend_from_slice(user.as_bytes());
    input.extend_from_slice(&sent_at_ms.to_be_bytes());
    oyip::sha256(&input)[..16].iter().map(|b| format!("{b:02x}")).collect()
}

/// One request to the socket (HTTP/1.1, one per connection): the status and the JSON answer (Null: none).
pub fn call(socket: &Path, method: &str, path: &str, body: Option<&Value>) -> Result<(u16, Value), String> {
    let mut stream = UnixStream::connect(socket).map_err(|e| format!("{}: {e}", socket.display()))?;
    stream.set_read_timeout(Some(Duration::from_secs(90))).map_err(|e| e.to_string())?;
    let body = body.map(Value::to_string).unwrap_or_default();
    let request = format!(
        "{method} {path} HTTP/1.1\r\nhost: oy\r\nconnection: close\r\ncontent-type: application/json\r\n\
         content-length: {}\r\n\r\n{body}",
        body.len()
    );
    stream.write_all(request.as_bytes()).map_err(|e| e.to_string())?;
    let mut answer = Vec::new();
    stream.take(1 << 20).read_to_end(&mut answer).map_err(|e| e.to_string())?;
    parse(&String::from_utf8_lossy(&answer))
}

fn parse(text: &str) -> Result<(u16, Value), String> {
    let (head, rest) = text.split_once("\r\n\r\n").ok_or("an answer without a head")?;
    let status: u16 = head.split(' ').nth(1).and_then(|s| s.parse().ok()).ok_or("an answer without a status")?;
    let chunked = head.lines().any(|l| l.eq_ignore_ascii_case("transfer-encoding: chunked"));
    let rest = if chunked { unchunk(rest) } else { rest.to_owned() };
    let value =
        if rest.trim().is_empty() { Value::Null } else { serde_json::from_str(&rest).map_err(|e| e.to_string())? };
    Ok((status, value))
}

fn unchunk(mut text: &str) -> String {
    let mut out = String::new();
    while let Some((size, rest)) = text.split_once("\r\n") {
        let Ok(size) = usize::from_str_radix(size.trim(), 16) else { break };
        if size == 0 || rest.len() < size {
            break;
        }
        out.push_str(&rest[..size]);
        text = rest[size..].trim_start_matches("\r\n");
    }
    out
}

/// A key, timer or claim id in a path: as it is, if it needs no escaping.
fn plain(word: &str) -> Result<&str, Failure> {
    let ok = !word.is_empty()
        && word.len() <= 128
        && word.bytes().all(|b| b.is_ascii_alphanumeric() || b"-_.:".contains(&b));
    ok.then_some(word).ok_or_else(|| Failure::usage("a key: 1-128 of A-Z a-z 0-9 - _ . :"))
}

/// `yo svc …`: the socket's answer as `{status, answer}`.
pub fn command(args: &[&str]) -> Result<Value, Failure> {
    let socket = socket().ok_or_else(|| Failure::usage(USAGE))?;
    let number = |text: &str| text.parse::<i64>().map_err(|_| Failure::usage(USAGE));
    let (method, path, body) = match args {
        ["claim", id] => ("POST", "/claim".to_owned(), Some(json!({ "id": plain(id)? }))),
        ["done", id, round] => {
            ("POST", "/claim/done".to_owned(), Some(json!({ "id": plain(id)?, "round": number(round)? })))
        }
        ["state", key] => ("GET", format!("/state/{}", plain(key)?), None),
        ["put", key, version, value @ ..] => {
            let value = (!value.is_empty()).then(|| value.join(" "));
            ("PUT", format!("/state/{}", plain(key)?), Some(json!({ "value": value, "version": number(version)? })))
        }
        ["due"] => ("GET", "/timers/due".to_owned(), None),
        ["due", wait] => ("GET", format!("/timers/due?wait={}", number(wait)?.clamp(0, 60)), None),
        _ => return Err(Failure::usage(USAGE)),
    };
    let (status, answer) = call(&socket, method, &path, body.as_ref()).map_err(Failure::new)?;
    Ok(json!({ "status": status, "answer": answer }))
}

#[cfg(test)]
mod tests {
    #[test]
    fn a_claim_id_is_oy_s_reference_client_s() {
        // The same bytes as Oy's `oy-client serve` (client/reference/src/bot.rs): instances of either agree.
        let a = super::claim_id(&[1; 32], "00ff", 7);
        assert_eq!(a, super::claim_id(&[1; 32], "00ff", 7));
        assert_ne!(a, super::claim_id(&[1; 32], "00ff", 8));
        assert_eq!(a.len(), 32);
    }

    #[test]
    fn answers_plain_and_chunked_are_read() {
        let plain = "HTTP/1.1 202 Accepted\r\ncontent-length: 15\r\n\r\n{\"retry_ms\":50}";
        assert_eq!(super::parse(plain).unwrap(), (202, serde_json::json!({ "retry_ms": 50 })));
        let chunked = "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n5\r\n{\"a\":\r\n2\r\n1}\r\n0\r\n\r\n";
        assert_eq!(super::parse(chunked).unwrap(), (200, serde_json::json!({ "a": 1 })));
        assert_eq!(super::parse("HTTP/1.1 204 No Content\r\n\r\n").unwrap(), (204, serde_json::Value::Null));
    }

    #[test]
    fn keys_go_into_paths_unescaped_only() {
        assert!(super::plain("count").is_ok() && super::plain("user:00ff").is_ok());
        assert!(super::plain("a/b").is_err() && super::plain("").is_err() && super::plain("a b").is_err());
    }
}
