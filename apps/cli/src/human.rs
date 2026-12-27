//! Text for a person on a terminal: what each command's JSON says.

use serde_json::Value;

fn s(v: &Value) -> &str {
    v.as_str().unwrap_or("")
}

/// A bar's name as the app shows it: in capitals, `/` before a bot, `#` before a group.
pub fn bar_name(item: &Value) -> String {
    let name = s(&item["name"]).to_uppercase();
    yo_ui::line::bar_title(&name, s(&item["kind"]) == "group", item["bot"].as_bool().unwrap_or(false))
}

pub fn ago(ms: u64) -> String {
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64);
    let s = now.saturating_sub(ms) / 1000;
    match s {
        0..60 => "now".into(),
        60..3600 => format!("{} min ago", s / 60),
        3600..86400 => format!("{} h ago", s / 3600),
        _ => format!("{} d ago", s / 86400),
    }
}

/// When a device was last seen: the hub says it by the hour, so never "28 min ago".
fn seen(ms: u64) -> String {
    match ago(ms) {
        ago if ago == "now" || ago.contains("min") => "in the last hour".into(),
        ago => ago,
    }
}

/// A time ahead (Unix ms), as `ago` says one behind.
fn until(ms: u64) -> String {
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64);
    match ms.saturating_sub(now).div_ceil(60_000) {
        0..=1 => "in a minute".into(),
        m @ 2..60 => format!("in {m} min"),
        m => format!("in {} h", m.div_ceil(60)),
    }
}

/// An event for a person: who by `name` if it is known, none for the quiet ones.
pub fn event(value: &Value, name: Option<&str>) -> Option<String> {
    let who = |user: &Value| name.map_or_else(|| s(user).chars().take(8).collect(), str::to_owned).to_uppercase();
    let what = match s(&value["content"]) {
        "photo" => "Yo + photo",
        "video" => "Yo + video",
        _ => "Yo",
    };
    let group = value["group"].as_str().map(|g| format!(" in group:{g}")).unwrap_or_default();
    match s(&value["type"]) {
        "message" => Some(format!("{what} from {}{group}", who(&value["from"]))),
        "not_sent" => Some(format!("Not sent: {what} to {}{group} (yo help listen)", who(&value["user"]))),
        "missed" => Some(yo_ui::Text::YosMissing.get(yo_ui::Language::English).into()),
        "new_chat" => Some(format!("New chat: {}", who(&value["user"]))),
        "probe" | "connect" | "decline" | "disconnect" => Some(value.to_string()),
        _ => None,
    }
}

pub fn render(kind: &str, value: &Value) -> String {
    let list = |v: &Value| v.as_array().cloned().unwrap_or_default();
    match kind {
        "whoami" | "status" | "signup" | "signin" => {
            let mut out = match kind {
                "signup" => format!("{} ", paint(DIM, "Signed up")),
                "signin" => format!("{} ", paint(DIM, "Signed in")),
                _ => String::new(),
            };
            out += &paint(
                BOLD,
                &yo_ui::line::bar_title(&s(&value["username"]).to_uppercase(), false, value["bot"] == true),
            );
            let mut rows = vec![
                ("Device", device(&value["device"])),
                ("Hub", s(&value["hub"]).trim_start_matches("https://").to_owned()),
            ];
            if let Some(listening) = value["listening"].as_bool() {
                rows.push(("Listener", if listening { "running" } else { "stopped (yo listen starts it)" }.into()));
                rows.push((
                    "Friends",
                    format!("{} · Groups {} · Unsent {}", value["friends"], value["groups"], value["waiting"]),
                ));
            }
            for (label, text) in rows {
                out += &format!("\n  {}{text}", paint(DIM, &format!("{label:<10}")));
            }
            if kind == "signup" && value["bot"] == true {
                out += &format!("\n  {}", paint(DIM, "Bot account: people see / before the name. Can't be undone."));
            }
            if let Some(key) = value["recovery_key"].as_str() {
                out += &format!("\n\n  {}\n", paint(BOLD, "Recovery Key"));
                for row in group(key).split('-').collect::<Vec<_>>().chunks(4) {
                    out += &format!("\n    {}", paint(ACCENT, &row.join("  ")));
                }
                out += &format!(
                    "\n\n  {}",
                    paint(DIM, "Save it now, e.g. in a password manager. It may not be shown again.")
                );
            }
            if let Some(error) = value["recovery_error"].as_str() {
                out += &format!("\n  No Recovery Key yet ({error}): yo recovery rotate");
            }
            out
        }
        "friends-view" => {
            let items = list(value);
            if items.is_empty() {
                return format!("No friends yet: {} (try PING)", paint(BOLD, "yo friends add NAME"));
            }
            table(
                items
                    .iter()
                    .map(|i| {
                        let mut what = match (s(&i["kind"]), i["bot"] == true) {
                            ("group", _) => format!("group · {} members", i["members"]),
                            (_, true) => "bot".into(),
                            _ => "friend".into(),
                        };
                        if i["accepted"] == false {
                            what += " · invited (yo groups accept ID)";
                        }
                        if i["blocked"] == true {
                            what += " · blocked";
                        }
                        if i["gone"] == true {
                            what += " · account deleted (yo friends remove)";
                        }
                        vec![bar_name(i), what]
                    })
                    .collect(),
            )
        }
        "friends" | "contacts" => table(
            list(value)
                .iter()
                .map(|f| {
                    let name = f["handles"].get(0).or(f.get("name")).map(s).unwrap_or("").to_uppercase();
                    vec![name, s(&f["user"]).to_owned()]
                })
                .collect(),
        ),
        "requests" if value.get("requests").is_some() => {
            let mut out = format!(
                "Allow Yo Requests: {}",
                if value["requests_open"] == true {
                    paint(BOLD, "on")
                } else {
                    paint(BOLD, "off") + &paint(DIM, " (yo requests on)")
                }
            );
            let rows: Vec<Vec<String>> = list(&value["requests"])
                .iter()
                .map(|r| {
                    let name = s(&r["name"]);
                    vec![bar_name(r), format!("yo requests accept|decline|block {name}")]
                })
                .collect();
            if rows.is_empty() {
                out += &format!("\n  {}", paint(DIM, "None"));
            } else {
                out += &format!("\n{}", table(rows));
            }
            out
        }
        "requests" if value.get("requests_open").is_some() => {
            format!("Allow Yo Requests: {}", if value["requests_open"] == true { "on" } else { "off" })
        }
        "groups" if value["group"].is_string() => format!("Group created  group:{}", s(&value["group"])),
        "groups" if value["added"].is_array() => {
            let added = match list(&value["added"]).len() {
                0 => "In the group now".into(),
                1 => "Added 1 member".into(),
                n => format!("Added {n} members"),
            };
            value["note"].as_str().map_or(added.clone(), |note| format!("{added}\n{note}"))
        }
        "devices" if value["removed"].is_u64() => format!("Removed device {}", value["removed"]),
        "safety" => format!("Safety number  {}", s(&value["safety_number"])),
        "groups" if value.as_array().is_some_and(|all| all.iter().all(|g| g["left"] == true)) => {
            "No groups yet: yo groups create NAME MEMBER…".into()
        }
        "connections" if list(value).is_empty() => "No connected services".into(),
        "groups" if value.is_array() => list(value)
            .iter()
            .filter(|g| g["left"] != true)
            .map(|g| {
                let pending = if g["accepted"] == false { "  (invited: yo groups accept ID)" } else { "" };
                format!(
                    "  #{:<20} {} members  group:{}{pending}",
                    s(&g["name"]).to_uppercase(),
                    list(&g["members"]).len(),
                    s(&g["id"])
                )
            })
            .collect::<Vec<_>>()
            .join("\n"),
        "devices" => table(
            list(value)
                .iter()
                .map(|d| {
                    let this =
                        if d["this"] == true { "  ".to_owned() + &paint(ACCENT, "This device") } else { String::new() };
                    vec![
                        d["number"].to_string(),
                        s(&d["app"]).to_owned(),
                        s(&d["name"]).to_owned(),
                        d["created_at"]
                            .as_u64()
                            .filter(|at| *at > 0)
                            .map_or(String::new(), |at| format!("Linked {}", ago(at))),
                        format!("Last seen {}", seen(d["last_seen_at"].as_u64().unwrap_or(0))) + &this,
                    ]
                })
                .collect(),
        ),
        "connections" => list(value)
            .iter()
            .map(|c| {
                let states = [
                    ("ending", "disconnecting"),
                    ("refused", "refused"),
                    ("connected", "connected"),
                    ("waiting", "connecting"),
                ];
                let state = states.iter().find(|(key, _)| c[*key] == true).map_or("disconnected", |(_, word)| word);
                format!("  {:<20} {state}", s(&c["name"]))
            })
            .collect::<Vec<_>>()
            .join("\n"),
        "recovery" => {
            let once = if value["shown_once"] == true { "\nSave it now: it is not shown again." } else { "" };
            format!("Recovery Key  {}{once}", group(s(&value["recovery_key"])))
        }
        "whois" => format!(
            "{}  {}",
            yo_ui::line::bar_title(&s(&value["username"]).to_uppercase(), false, value["bot"] == true),
            s(&value["user"])
        ),
        "block" | "unblock" => if value["blocked"] == true { "Blocked" } else { "Unblocked" }.into(),
        "stateless" => {
            format!("Stateless: {}", if value["stateless"] == true { "on" } else { "off (yo stateless on)" })
        }
        "vault" => if value["vault"] == true { "The account has a vault" } else { "The account has no vault" }.into(),
        "sync" => {
            let lines: Vec<String> = list(value)
                .iter()
                .filter_map(|e| {
                    let text = event(e, e["from_name"].as_str())?;
                    Some(match e["sent_at_ms"].as_u64() {
                        Some(at) => format!("{text}  {}", paint(DIM, &ago(at))),
                        None => text,
                    })
                })
                .collect();
            if lines.is_empty() {
                "Nothing new".into()
            } else {
                lines.join("\n")
            }
        }
        "add" => format!("Added {}", s(&value["username"]).to_uppercase()),
        "remove" => "Removed".into(),
        "signout" => if value["signed_out"] == true { "Signed out" } else { "Cancelled" }.into(),
        "profiles" => list(value)
            .iter()
            .map(|p| format!("{:<16} {}", p["profile"].as_str().unwrap_or("(default)"), s(&p["state"])))
            .collect::<Vec<_>>()
            .join("\n"),
        "version" => format!(
            "yo {} (core {}, protocol {})",
            s(&value["version"]),
            s(&value["core_version"]),
            value["protocol_version"]
        ),
        "probe" => format!("PING answered in {} ms", value["ms"]),
        "doctor" => list(&value["checks"])
            .iter()
            .map(|c| {
                format!("  {} {:<14} {}", if c["ok"] == true { "ok " } else { "!! " }, s(&c["check"]), s(&c["detail"]))
            })
            .collect::<Vec<_>>()
            .join("\n"),
        k if k.starts_with("send ") && value["sent"] == false => format!(
            "Not sent yet → {}: {} (goes out by itself{})",
            k[5..].trim_start_matches('@').to_uppercase(),
            s(&value["waiting"]).replace('_', " "),
            value["retry_at_ms"].as_u64().map(|at| format!(", next try {}", until(at))).unwrap_or_default()
        ),
        k if k.starts_with("send ") => format!("Sent Yo! → {}", k[5..].trim_start_matches('@').to_uppercase()),
        _ => match value {
            Value::Object(o) if o.len() == 1 && o.values().all(|v| v == &Value::Bool(true)) => "Done".into(),
            Value::Array(a) if a.is_empty() => "Nothing".into(),
            other => serde_json::to_string_pretty(other).unwrap_or_default(),
        },
    }
}

const BOLD: &str = "1";
const DIM: &str = "2";
const ACCENT: &str = "1;35";

/// Text in an SGR style, on a terminal with colour; as it is otherwise.
pub fn paint(code: &str, text: &str) -> String {
    use std::io::IsTerminal;
    if crate::mode().color && !crate::mode().json && std::io::stdout().is_terminal() {
        format!("\x1b[{code}m{text}\x1b[0m")
    } else {
        text.to_owned()
    }
}

/// Rows in aligned columns: the first bold, the last dim, the ones between plain.
fn table(rows: Vec<Vec<String>>) -> String {
    let columns = rows.iter().map(Vec::len).max().unwrap_or(0);
    let widths: Vec<usize> = (0..columns)
        .map(|c| rows.iter().filter_map(|r| r.get(c)).map(|t| t.chars().count()).max().unwrap_or(0))
        .collect();
    rows.iter()
        .map(|row| {
            let cells: Vec<String> = row
                .iter()
                .enumerate()
                .map(|(c, text)| {
                    let last = c + 1 == row.len();
                    let padded = if last { text.clone() } else { format!("{text:<w$}", w = widths[c]) };
                    match c {
                        0 => paint(BOLD, &padded),
                        _ if last && columns > 1 => paint(DIM, &padded),
                        _ => padded,
                    }
                })
                .collect();
            format!("  {}", cells.join("   "))
        })
        .collect::<Vec<_>>()
        .join("\n")
}

/// A device id as a short hex.
pub fn device(v: &Value) -> String {
    let bytes = v.as_array().cloned().unwrap_or_default();
    bytes.iter().take(4).filter_map(Value::as_u64).map(|b| format!("{b:02x}")).collect()
}

/// The recovery key in groups of four.
fn group(key: &str) -> String {
    key.as_bytes().chunks(4).map(|c| String::from_utf8_lossy(c).to_uppercase()).collect::<Vec<_>>().join("-")
}

/// Completions of the first word.
pub fn completion(shell: &str, verbs: &[&str]) -> String {
    let words: Vec<&str> = verbs.iter().copied().filter(|v| !v.contains('-') || *v == "echo-probe").collect();
    let words = words.join(" ") + " --profile --state --hub --json";
    match shell {
        "bash" => format!("complete -W \"{words}\" yo"),
        "zsh" => format!("#compdef yo\n_arguments '1:command:({words})'"),
        "fish" => format!("complete -c yo -f -n __fish_use_subcommand -a \"{words}\""),
        _ => "usage: yo completion bash|zsh|fish".into(),
    }
}

#[cfg(test)]
mod tests {
    use super::render;
    use serde_json::json;

    /// A command of a list's name that changes something says what it did, not that the list is empty.
    #[test]
    fn a_change_says_what_it_did() {
        assert_eq!(render("groups", &json!({ "group": "ab12" })), "Group created  group:ab12");
        assert_eq!(render("groups", &json!({ "ok": true })), "Done");
        assert!(render("groups", &json!([])).starts_with("No groups yet"));
        assert_eq!(render("devices", &json!({ "removed": 2 })), "Removed device 2");
        assert_eq!(render("safety", &json!({ "user": "u", "safety_number": "1 2" })), "Safety number  1 2");
        assert!(render("recovery", &json!({ "recovery_key": "ab", "shown_once": true })).contains("not shown again"));
    }

    /// What the help promises: text on a terminal, for these too.
    #[test]
    fn no_answer_is_json_on_a_terminal() {
        assert_eq!(render("block", &json!({ "blocked": true })), "Blocked");
        assert_eq!(render("unblock", &json!({ "blocked": false })), "Unblocked");
        assert_eq!(render("stateless", &json!({ "stateless": true })), "Stateless: on");
        assert!(render("stateless", &json!({ "stateless": false })).starts_with("Stateless: off"));
        assert_eq!(render("vault", &json!({ "vault": false, "doors": [] })), "The account has no vault");
        assert_eq!(render("sync", &json!([])), "Nothing new");
        assert_eq!(render("sync", &json!([{ "type": "profile", "user": "5811d23b0b" }])), "Nothing new");
        let events = json!([
            { "type": "message", "from": "5811d23b0b", "from_name": "ping", "content": "yo", "group": null },
            { "type": "message", "from": "5811d23b0b", "content": "photo", "group": "ab12" },
            { "type": "not_sent", "user": "5811d23b0b", "from_name": "ping", "content": "yo", "group": null },
        ]);
        let said = "Yo from PING\nYo + photo from 5811D23B in group:ab12\nNot sent: Yo to PING (yo help listen)";
        assert_eq!(render("sync", &events), said);
    }

    /// The hub says it by the hour: the device in use is not "28 min ago".
    #[test]
    fn a_device_is_seen_by_the_hour() {
        let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis() as u64;
        let shown = |ago: u64| render("devices", &json!([{ "number": 1, "last_seen_at": now - ago * 60_000 }]));
        assert!(shown(0).contains("Last seen in the last hour") && shown(28).contains("Last seen in the last hour"));
        assert!(shown(125).contains("Last seen 2 h ago"));
    }

    /// Two computers used today: when each was linked, and the name the account's vault has.
    #[test]
    fn devices_of_one_kind_are_told_apart() {
        let device = |number: u8, name: Option<&str>, linked: u64| json!({ "number": number, "this": number == 1, "app": "cli/1", "name": name, "created_at": linked, "last_seen_at": 1 });
        let shown = render("devices", &json!([device(1, None, 86_400_000), device(2, Some("WORK"), 0)]));
        let lines: Vec<&str> = shown.lines().collect();
        assert!(lines[0].contains("Linked ") && lines[0].contains("This device"), "{shown}");
        assert!(lines[1].contains("WORK") && !lines[1].contains("Linked"), "{shown}");
    }

    /// A service that said no, or that goes, is not "connecting".
    #[test]
    fn a_service_says_its_state() {
        let states = [
            ("waiting", "connecting"),
            ("connected", "connected"),
            ("refused", "refused"),
            ("ending", "disconnecting"),
        ];
        for (key, word) in states {
            let line = render("connections", &json!([{ "name": "ifttt", key: true }]));
            assert!(line.ends_with(&format!(" {word}")), "{key}: {line}");
        }
    }
}
