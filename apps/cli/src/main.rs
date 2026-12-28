//! yo: a Yo account on the command line. On a terminal it speaks to a person (text, `yo tui`); piped or with
//! `--json` every command prints one JSON value and `yo listen` one JSON line per event. Bots drive it (README.md).
//!
//!   yo [--profile NAME] [--state DIR] [--hub URL] [--network NAME] [--trust-root KEY]… [--zk-params PARAMS]
//!      [--ohttp-key CONFIG]… [--json] [--quiet] [--no-color] COMMAND …
//!
//! Every request goes wrapped (Oblivious HTTP, spec 4.1) to the hub's pinned OHTTP key.
//!
//! One process owns a state directory at a time. While `yo listen` runs, the other commands go to it over the
//! directory's control socket and run there, on its client; otherwise they open the directory themselves.

mod account;
mod commands;
mod fetch;
mod human;
mod jpeg;
mod listen;
mod once;
mod pins;
mod quic;
mod serve;
mod signin;
mod svc;
mod tui;

use account::{Config, Open};
use serde_json::{json, Value};
use std::io::{BufRead, BufReader, IsTerminal, Read, Write};
use std::os::unix::net::UnixStream;
use std::sync::OnceLock;
use std::time::{Duration, Instant};

/// Exit codes: 0 done; 1 failed (`retryable` says whether later may work); 2 usage; 3 this device is gone for good
/// (`410`: replaced by another, or the name released): stop; 4 nothing registered in the directory; 5 the hub did
/// not accept this device's signature (`401`: a clock still off after a reboot, or a hub reset): try again later; 6 a
/// command that changes something gave no answer, and whether it was carried out cannot be told (`"outcome":
/// "unknown"`): never run again by itself.
pub const FAILED: i32 = 1;
pub const USAGE: i32 = 2;
pub const GONE: i32 = 3;
pub const NOT_REGISTERED: i32 = 4;
pub const UNAUTHORIZED: i32 = 5;
pub const UNKNOWN: i32 = 6;

/// How long a command waits for a directory another command has (a listener answers at once).
const BUSY_WAIT: Duration = Duration::from_secs(30);

/// The release (build.rs: the tag, else version.properties), e.g. 1.0.0-RC47.
pub const VERSION: &str = env!("YO_VERSION");

pub const HELP: &str = "Yo from your terminal: send Yos, keep friends, run bots.

USAGE
  yo <command> [flags]
  yo NAME                 Send NAME a Yo
  yo tui                  Open the app (also bare yo on a terminal)

CORE COMMANDS
  send       Send a Yo to a friend, user ID or group:ID (--photo JPEG)
  friends    Friends and groups; friends add|remove NAME
  groups     Groups: create, rename, add, remove, leave, accept
  requests   Yo Requests: accept|decline|block NAME; on|off allows them or not
  block      Block someone; unblock NAME undoes it
  whois      Look up a name
  listen     Receive Yos until stopped, as JSON lines when piped
  sync       Receive once (--wait S), also inbox

ACCOUNT
  signup     New account: signup NAME, a bot unless --human
  signin     Sign in: --recovery-key, or --link (QR code)
  signout    Sign out: this device leaves the account, which stays
  link       Add a device to this account: paste the link it shows
  status     Account, device, hub and listener (also whoami)
  profiles   Accounts kept as profiles (--profile NAME)
  devices    Devices; devices remove N
  recovery   Recovery Key: show, or rotate for a new one
  vault      The account's encrypted vault, if the hub keeps one
  safety     Safety number with NAME, to compare with theirs
  bot        bot on: mark this account as a bot, for good
  stateless  stateless on: keep no friend list, for good (see BOTS)

BOTS
  The normal CLI is fine for bots with few contacts. For bots that answer many
  people, use --stateless (yo signin --link --stateless, or yo stateless on):
  no friend list, nothing kept per person.

SERVICES
  services   Services: connect, decline, disconnect

SYSTEM
  tui         Open the app
  commands    All commands, one per line (JSON when piped)
  doctor      Check the setup and the account
  probe       Yo PING and time the answer
  serve       The accounts of a node's services in one process (Oy)
  completion  Tab completion: completion bash|zsh|fish
  version     Show the version

HELP TOPICS
  output       Text on a terminal, JSON when piped
  exit-codes   What each exit code means
  environment  Environment variables

FLAGS
  -j, --json          JSON output (also when piped, or YO_JSON=1)
  -q, --quiet         No output on success
      --no-color      No color (or NO_COLOR)
      --profile NAME  Another account, by a name you choose (YO_PROFILE)
      --state DIR     Account folder (YO_STATE); wins over --profile
      --hub URL       Hub (YO_HUB; default https://hub.justyo.app)
      --network NAME  The hub's public host, if --hub is another address
                      of it (YO_NETWORK)
      --trust-root K…, --zk-params P, --ohttp-key C…
                      Keys to pin (built in for known hubs)
  -h, --help          Show help
  -V, --version       Show the version

EXAMPLES
  $ yo anna
  $ yo tui
  $ yo status --profile work
  $ yo friends add PING
  $ yo listen --json | jq

LEARN MORE
  yo commands          All commands
  yo help <topic>      A help topic
  yo <command> --help  Help for a command";

/// Help text styled as hey's on a terminal with colour: headings in the accent, examples in italics.
fn styled(text: &str) -> String {
    use std::io::IsTerminal;
    if !mode().color || !std::io::stdout().is_terminal() {
        return text.to_owned();
    }
    text.lines()
        .map(|line| {
            let heading = !line.is_empty() && !line.starts_with(' ') && line == line.to_uppercase();
            if heading {
                format!("\x1b[1;35m{line}\x1b[0m")
            } else if let Some(example) = line.strip_prefix("  $ ") {
                format!("  \x1b[2m$\x1b[0m \x1b[3m{example}\x1b[0m")
            } else if let Some((cmd, rest)) = line.strip_prefix("  ").and_then(|l| l.split_once("  ")) {
                format!("  \x1b[1m{cmd}\x1b[0m  {rest}")
            } else {
                line.to_owned()
            }
        })
        .collect::<Vec<_>>()
        .join("\n")
}

/// How each command is called, a line per form. None for what only Yo itself calls.
fn usage(name: &str) -> Option<&'static str> {
    Some(match name {
        "send" => {
            "yo send NAME|USER|group:ID [--photo JPEG]
yo send NAME|USER|group:ID --media -
yo send NAME|USER [--photo JPEG | --media -] --as-request

--media -     Passes a photo or video on: its reference (\"ref\", from
              yo listen) on stdin.
--as-request  After yo listen said \"not_sent\": sends the Yo to them as a
              request, with whatever else still waits for them. Yo's
              server then sees who it is from, which it never does
              otherwise. Only for one person, not for a group. An agent
              or script uses it only when the person asked for exactly
              this, never by itself.

If nothing here looked for an hour, it first sees whether a friend asks for a
Yo again. What else came waits for yo sync or yo listen."
        }
        "friends" => "yo friends [list]\nyo friends add|remove NAME",
        "groups" => {
            "yo groups [list]
yo groups create NAME MEMBER…
yo groups rename ID NAME
yo groups add|remove ID MEMBER…
yo groups leave|accept ID

ID as yo groups shows it (group:ID), or without the group: before it.
A group takes as many members as the hub says. add: whoever can go in
does; the others are named with the reason (JSON: \"not_added\":
group_full, blocked, outdated, failed). Nobody added: an error."
        }
        "requests" => "yo requests [list]\nyo requests accept|decline|block NAME\nyo requests on|off",
        "block" | "unblock" => "yo block NAME\nyo unblock NAME",
        "whois" => "yo whois NAME",
        "listen" => {
            "yo listen [--manual-ack] [--drain-media]

\"missed\" says once that some Yos are missing here: this device was off for a
long time, or too many new people wrote at once. Whose is not known.

--manual-ack   What it gave comes again after a restart, until yo ack.
--drain-media  For a bot that needs no photos: each is fetched and thrown
               away, never opened.

\"not_sent\" says that a Yo was given up and did not arrive: their key had
changed and the new one never came. No reason is known. To send it all the
same: yo send NAME --as-request (see yo help send first, as Yo's server
then sees who it is from; an agent asks the person)."
        }
        "sync" | "inbox" => {
            "yo sync [--wait S] [--drain-media]
yo inbox

--wait S       Waits up to S seconds for a Yo.
--drain-media  For a bot that needs no photos: each is fetched and thrown
               away, never opened.

\"missed\" says once that some Yos are missing here: this device was off for a
long time, or too many new people wrote at once. Whose is not known."
        }
        "ack" => "yo ack",
        "signup" => {
            "yo signup NAME [--human]

--human  A person's account. Without it people see / before the name, and
         a bot can't become a person later.

The hub says how short a name may be."
        }
        "register" => "yo register NAME [--human] [--force]",
        "signin" => {
            "yo signin --recovery-key [--stateless]   (asks for the key)
yo signin --link [--stateless]

--link       Shows a QR code and a link for a device you are signed in on.
--stateless  Keep no friend list: for a bot that answers many people."
        }
        "signout" => {
            "yo signout [--yes [--local]]

--yes    Without asking.
--local  Only the files here, when the hub can't be reached: the device
         stays in the account.

The account's files here are deleted. The account itself stays, also when
this was its only device. To delete it, sign in to the app with your
Recovery Key and choose Delete Account there."
        }
        "link" => "yo link [LINK]\n\nIt asks before the new device gets access.",
        "status" => "yo status",
        "whoami" => "yo whoami",
        "profiles" => "yo profiles",
        "devices" => "yo devices [list]\nyo devices remove N",
        "recovery" => "yo recovery [show]\nyo recovery rotate\n\nrotate: the old one stops working.",
        "vault" => "yo vault\nyo vault migrate\nyo vault sync",
        "safety" => "yo safety NAME",
        "bot" => "yo bot on",
        "stateless" => "yo stateless\nyo stateless on",
        "services" => {
            "yo services [list]\nyo services connect|decline SERVICE CODE\nyo services disconnect SERVICE\n\
             yo services answer USER connected|refused|ended CODE"
        }
        "tui" => "yo tui",
        "commands" => "yo commands",
        "doctor" => "yo doctor",
        "probe" => "yo probe [--timeout-ms N]",
        "serve" => "yo serve SOCKET --root DIR",
        "completion" => "yo completion bash|zsh|fish",
        "version" => "yo version",
        _ => return None,
    })
}

/// The help of one command: its line of the help, if it has one, and how it is called.
fn command_help(name: &str) -> Option<String> {
    let usage = usage(name)?.replace('\n', "\n  ");
    let line = HELP.lines().find(|l| l.strip_prefix("  ").is_some_and(|l| l.split_whitespace().next() == Some(name)));
    // The commands the help names only beside another one.
    let beside = match name {
        "unblock" => "Undo a block\n\n",
        "whoami" => "The account and this device, as yo status without the counts\n\n",
        "inbox" => "Receive once, as yo sync\n\n",
        "ack" => "Confirm what yo listen --manual-ack gave, so it does not come again\n\n",
        _ => "",
    };
    let short = line.map_or(beside.to_owned(), |l| format!("{}\n\n", l.trim_start().trim_start_matches(name).trim()));
    Some(format!("{short}USAGE\n  {usage}\n\nLEARN MORE\n  yo help             All commands\n  yo commands         One command per line"))
}

/// What a command given wrongly says: where its help is.
pub fn wrong_usage(name: &str) -> String {
    match command_help(name) {
        Some(_) => format!("wrong usage: see yo help {name}"),
        None => "wrong usage: see yo help".into(),
    }
}

/// `yo commands`: every command with what it does, from the help.
fn commands_list() -> Vec<(String, String, String)> {
    let mut group = String::new();
    let mut out = Vec::new();
    for line in HELP.lines() {
        if !line.is_empty() && !line.starts_with(' ') && line == line.to_uppercase() {
            group = line.trim_end_matches(" COMMANDS").to_lowercase();
            continue;
        }
        if !matches!(group.as_str(), "core" | "account" | "services" | "system") {
            continue;
        }
        if let Some((name, short)) = line.trim_start().split_once(' ') {
            out.push((group.clone(), name.to_owned(), short.trim().to_owned()));
        }
    }
    out
}

const HELP_OUTPUT: &str = "Output: text on a terminal. Piped, with --json or YO_JSON=1: one JSON value per
command on stdout, errors as {\"error\",\"retryable\"} on stderr.

yo listen prints one JSON line per event:
  {\"type\":\"ready\",\"user\",\"username\"}
  {\"type\":\"message\",\"from\",\"group\",\"reply_to\",\"sent_at_ms\",
   \"content\":\"yo|photo|video\",\"media\"}
  {\"type\":\"not_sent\",\"user\",\"group\",\"sent_at_ms\",\"content\",\"media\"}
   given up, did not arrive: see yo help listen
  {\"type\":\"missed\"}  some Yos are missing here: see yo help listen
  {\"type\":\"new_chat|profile|identity_changed|group_changed|device_added|
   connection_changed|sent|probe|connect|decline|disconnect\",...}

Some answers:
  friends: [{user,name,handles,blocked}]
  send:    {sent, waiting, retry_at_ms}
  add:     {user,username}
  status:  {user,username,device,bot,hub,listening,...}";

const HELP_EXIT: &str = "Exit codes:
  0    Done
  1    Failed (see retryable)
  2    Wrong usage
  3    Device removed for good: stop
  4    No account
  5    Hub refused the signature: try again later
  6    No answer, it may have been done or not (\"outcome\": \"unknown\"):
       look before you run it again
  130  Stopped (Ctrl-C)";

const HELP_ENV: &str = "Environment (a flag wins over its variable):
  YO_PROFILE, YO_STATE  The account, as --profile and --state
  YO_HUB, YO_NETWORK    The hub, as --hub and --network
  YO_TRUST_ROOTS, YO_ZK_PARAMS, YO_OHTTP_KEYS
                        Keys to pin, several with commas (one YO_ZK_PARAMS)
  YO_JSON=1             JSON output, as --json
  NO_COLOR              No color, as --no-color
  YO_HTTP3=0            HTTP/2 only
  YO_SMALL_ENVELOPES=1  Smaller envelopes; the receiver's app must know them
  YO_RECOVERY_LOOKUPS   Lookups a day for people with a new phone (default 10;
                        more for a busy bot)
  YO_TIMING=1           Timing notes on stderr";

/// The words that are commands: anything else as the first word is a friend to send a Yo to.
const VERBS: &[&str] = &[
    "register",
    "signup",
    "signin",
    "signout",
    "profiles",
    "link",
    "whoami",
    "status",
    "friends",
    "contacts",
    "whois",
    "add",
    "remove",
    "send",
    "requests",
    "groups",
    "listen",
    "sync",
    "inbox",
    "ack",
    "echo-probe",
    "bot",
    "stateless",
    "connections",
    "disconnect",
    "service-answer",
    "connect",
    "decline",
    "services",
    "probe",
    "block",
    "unblock",
    "devices",
    "recovery",
    "vault",
    "safety",
    "tui",
    "doctor",
    "completion",
    "version",
    "help",
    "commands",
    "friends-view",
    "link-approve",
    "svc",
    "serve",
];

/// How this run prints.
pub struct Mode {
    pub json: bool,
    pub quiet: bool,
    pub color: bool,
}

static MODE: OnceLock<Mode> = OnceLock::new();

pub fn mode() -> &'static Mode {
    MODE.get_or_init(|| Mode { json: true, quiet: false, color: false })
}

/// A command that did not work: its exit code and why, for stderr as JSON.
#[derive(Debug)]
pub struct Failure {
    pub code: i32,
    pub error: String,
    pub retryable: bool,
}

impl Failure {
    pub fn new(error: impl Into<String>) -> Failure {
        Failure { code: FAILED, error: error.into(), retryable: false }
    }

    pub fn usage(error: impl Into<String>) -> Failure {
        Failure { code: USAGE, error: error.into(), retryable: false }
    }

    pub fn not_registered() -> Failure {
        Failure { code: NOT_REGISTERED, error: "no account here: yo signup NAME or yo signin".into(), retryable: false }
    }

    pub fn json(&self) -> Value {
        let mut out = json!({ "error": self.error, "retryable": self.retryable });
        if self.code == UNKNOWN {
            out["outcome"] = json!("unknown");
        }
        out
    }

    /// As `json` gave it.
    pub fn from_json(code: i32, out: &Value) -> Failure {
        Failure {
            code,
            error: out["error"].as_str().unwrap_or("failed").to_owned(),
            retryable: out["retryable"].as_bool().unwrap_or(false),
        }
    }
}

impl From<yo_core::Error> for Failure {
    fn from(error: yo_core::Error) -> Failure {
        let code = if gone(&error) {
            GONE
        } else if unauthorized(&error) {
            UNAUTHORIZED
        } else {
            FAILED
        };
        Failure { code, error: reason(&error), retryable: yo_core::retryable(&error) || unauthorized(&error) }
    }
}

/// `410`: replaced, or the name released. The only answer that stops a bot for good.
pub fn gone(error: &yo_core::Error) -> bool {
    matches!(error, yo_core::Error::Replaced)
}

/// Message shown when the hub removed this device as dormant beside another device in use (410 `inactive`).
pub const REMOVED_INACTIVE: &str =
    "This device was removed because it wasn't used for a long time. Link it again from your other device.";

/// `401`: the hub did not take this device's signature. A clock far off (before NTP after a reboot) or a hub
/// restarting gives it too, so it is never final: later, again.
pub fn unauthorized(error: &yo_core::Error) -> bool {
    matches!(error, yo_core::Error::Refused(401))
}

/// An error for the output, without text that came from outside (libsignal's reasons).
pub fn reason(error: &yo_core::Error) -> String {
    match error {
        yo_core::Error::Session(_) => "session".into(),
        yo_core::Error::Clock => "this computer's clock is off".into(),
        yo_core::Error::Protocol("format") => {
            "not a Yo name: letters, digits, _ and emoji, up to 16 characters, not starting with _".into()
        }
        yo_core::Error::Protocol("sending to oneself" | "oneself") => "that's you".into(),
        yo_core::Error::Protocol(what @ ("no such group" | "not in this group" | "no vault")) => (*what).into(),
        other => other.to_string(),
    }
}

fn main() {
    // Keep created files (control socket, SQLite -wal/-shm, temp files) private to the user.
    unsafe {
        libc::umask(0o077);
    }
    let mut args: Vec<String> = std::env::args().skip(1).collect();
    let env_json = std::env::var("YO_JSON").is_ok_and(|v| v.trim() == "1");
    // `yo serve` speaks JSON only.
    let serving = args.iter().find(|a| !a.starts_with('-')).is_some_and(|a| a == "serve");
    let mut take = |flags: &[&str]| {
        let before = args.len();
        args.retain(|a| !flags.contains(&a.as_str()));
        args.len() != before
    };
    let json = take(&["-j", "--json"]) || env_json || serving || !std::io::stdout().is_terminal();
    let quiet = take(&["-q", "--quiet"]);
    let no_color = take(&["--no-color"]) || std::env::var_os("NO_COLOR").is_some();
    let tui = take(&["--tui"]);
    let _ = MODE.set(Mode { json, quiet, color: !no_color });
    if take(&["--help"]) || take(&["-h"]) {
        let word = args.iter().find(|a| !a.starts_with('-') && VERBS.contains(&a.as_str()));
        let text = word.and_then(|w| command_help(w)).unwrap_or_else(|| HELP.to_owned());
        println!("{}", styled(&text));
        std::process::exit(0);
    }
    // Alone only: anywhere else it may be a value (a group's name).
    if matches!(args.as_slice(), [flag] if flag == "--version" || flag == "-V") {
        std::process::exit(version());
    }
    // `yo tui --state DIR`: the flags after `tui` count as before it.
    if let Some(at) = args
        .iter()
        .position(|a| !a.starts_with('-'))
        .filter(|&i| args[i] == "tui" && (i == 0 || !args[i - 1].starts_with("--")))
    {
        args.remove(at);
        args.push("tui".into());
        let tail = args.split_off(at);
        let (flags, words): (Vec<String>, Vec<String>) = tail.into_iter().partition(|a| a != "tui");
        args.extend(flags);
        args.extend(words);
    }
    let args = flags_first(args);
    let parsed = Config::parse(&args);
    let (config, command) = match parsed {
        Ok(parsed) => parsed,
        Err(failure) => std::process::exit(print("", Err(failure))),
    };
    let mut globals: Vec<String> = args[..args.len() - command.len()].to_vec();
    let given = globals.len();
    while let Some(at) = globals.iter().step_by(2).position(|flag| flag == account::HUB_KEY) {
        globals.drain(2 * at..2 * at + 2);
    }
    if globals.len() < given {
        eprintln!("yo: --hub-key is no longer needed and ignored");
    }
    let interactive = std::io::stdin().is_terminal() && std::io::stdout().is_terminal();
    if tui || command.first().is_some_and(|c| c == "tui") || (command.is_empty() && interactive) {
        // Its screen in a pipe or a file is of no use, and without a terminal for the keys it cannot start.
        let keys = || std::io::stdin().is_terminal() || std::fs::File::open("/dev/tty").is_ok();
        if !std::io::stdout().is_terminal() || !keys() {
            std::process::exit(print("", Err(Failure::usage("yo tui needs a terminal; see yo commands"))));
        }
        std::process::exit(tui::run(&config, &globals));
    }
    if command.is_empty() {
        println!("{}", styled(HELP));
        std::process::exit(if command.is_empty() { USAGE } else { 0 });
    }
    let code = match media_from_stdin(command) {
        Ok(command) => dispatch(&config, &command),
        Err(failure) => print("", Err(failure)),
    };
    std::process::exit(code);
}

/// The flags of the account and its hub at the end of a command (`yo status --profile work`), put before it, where
/// `Config::parse` reads them. Only whole pairs at the very end, and never where a value stands: a group may be named
/// "--hub", a photo's file too.
fn flags_first(mut args: Vec<String>) -> Vec<String> {
    let mut at = 0;
    while args.get(at).is_some_and(|a| a.starts_with("--")) {
        at += 2;
    }
    let word = |i: usize| args.get(i).map(String::as_str);
    let first = match (word(at), word(at + 1)) {
        (None | Some("serve" | "svc"), _) => return args,
        (Some("groups"), Some("create")) => at + 3,
        (Some("groups"), Some("rename")) => at + 4,
        _ => at + 1,
    };
    let mut end = args.len();
    while end >= first + 2
        && account::FLAGS.contains(&args[end - 2].as_str())
        && !args[end - 1].starts_with("--")
        && !matches!(args[end - 3].as_str(), "--photo" | "--media")
    {
        end -= 2;
    }
    let flags = args.split_off(end);
    args.splice(at..at, flags);
    args
}

/// `send … --media -`: the reference read from stdin, never from the arguments, which every local user can read
/// (it holds the blob's id and key). The command goes on with it, here or in the listener (its private socket).
fn media_from_stdin(command: &[String]) -> Result<Vec<String>, Failure> {
    let mut command = command.to_vec();
    let at = command.iter().position(|a| a == "--media").filter(|_| command.first().is_some_and(|c| c == "send"));
    if let Some(i) = at.map(|i| i + 1) {
        if command.get(i).map(String::as_str) != Some("-") {
            return Err(Failure::usage("--media -: pass the media reference on stdin, not as an argument"));
        }
        let mut line = String::new();
        std::io::stdin()
            .lock()
            .take(4096)
            .read_line(&mut line)
            .map_err(|_| Failure::usage("--media -: nothing on stdin"))?;
        command[i] = line.trim().to_owned();
    }
    Ok(command)
}

/// Prints what a command gave (stdout) or why it failed (stderr), and its exit code: JSON, or text for a person.
pub fn print(kind: &str, outcome: Result<Value, Failure>) -> i32 {
    let mode = mode();
    match outcome {
        Ok(_) if mode.quiet => 0,
        Ok(value) if mode.json => {
            println!("{value}");
            0
        }
        Ok(value) => {
            let text = human::render(kind, &value);
            if !text.is_empty() {
                println!("{text}");
            }
            0
        }
        Err(failure) if mode.json => {
            eprintln!("{}", failure.json());
            failure.code
        }
        Err(failure) => {
            eprintln!("error: {}", failure.error);
            failure.code
        }
    }
}

/// A word that names someone to send a Yo to.
fn is_target(word: &str) -> bool {
    word.starts_with(yo_core::shared::GROUP_PREFIX)
        || (!word.starts_with('-')
            && !word.is_empty()
            && word.trim_start_matches('@').chars().all(|c| c.is_alphanumeric() || "_.-".contains(c)))
}

/// A send's `--as-request`, wherever it stands but as the name of a file, taken out: whether it was there.
fn without_as_request(mut args: Vec<&str>) -> (Vec<&str>, bool) {
    let sends = args.first().is_some_and(|c| *c == "send" || !VERBS.contains(c) && is_target(c));
    let at = (1..args.len()).find(|&i| sends && args[i] == commands::AS_REQUEST && args[i - 1] != "--photo");
    if let Some(at) = at {
        args.remove(at);
    }
    (args, at.is_some())
}

/// The commands of v1 (`friends add`, `services list`, `yo NAME`) as the verbs a listener runs (the old ones, which
/// stay for bots); the account and system commands here.
fn dispatch(config: &Config, command: &[String]) -> i32 {
    let human = !mode().json;
    // `signin … --stateless`: the account runs stateless on this device once signed in (a bot answering many).
    let stateless = command.first().is_some_and(|c| c == "signin") && command.iter().any(|w| w == "--stateless");
    let args: Vec<&str> = command.iter().map(String::as_str).filter(|w| !(stateless && *w == "--stateless")).collect();
    let words = |w: &[&str]| -> Vec<String> { w.iter().map(|s| s.to_string()).collect() };
    let (args, as_request) = without_as_request(args);
    let internal: Vec<String> = match args.as_slice() {
        ["help", "output"] => return text(HELP_OUTPUT),
        ["help", "exit-codes"] => return text(HELP_EXIT),
        ["help", "environment"] => return text(HELP_ENV),
        ["help", name] if command_help(name).is_some() => return text(&command_help(name).unwrap_or_default()),
        ["help"] => return text(HELP),
        ["help", topic, ..] => return print("", Err(Failure::usage(format!("no help topic {topic}; see yo help")))),
        ["commands"] if human => {
            let list = commands_list();
            let width = list.iter().map(|c| c.1.len()).max().unwrap_or(0);
            let mut group = String::new();
            for (g, name, short) in &list {
                if *g != group {
                    if !group.is_empty() {
                        println!();
                    }
                    println!("{}", styled(&g.to_uppercase()));
                    group = g.clone();
                }
                println!("  {}  {}", human::paint("1", &format!("{name:<width$}")), human::paint("2", short));
            }
            return 0;
        }
        ["commands"] => {
            let list: Vec<Value> =
                commands_list().into_iter().map(|(g, n, s)| json!({ "group": g, "name": n, "short": s })).collect();
            return print("commands", Ok(json!(list)));
        }
        ["profiles"] => return print("profiles", Ok(profiles())),
        ["version"] => return version(),
        ["completion", shell @ ("bash" | "zsh" | "fish")] => return text(&human::completion(shell, VERBS)),
        ["completion", ..] => return print("", Err(Failure::usage("usage: yo completion bash|zsh|fish"))),
        ["doctor"] => return print("doctor", Ok(doctor(config))),
        // The service socket of an Oy mesh (svc.rs): no account needed.
        ["svc", rest @ ..] => return print("", svc::command(rest)),
        // The accounts of a node's services, in one process (serve.rs).
        ["serve", rest @ ..] => return serve::serve(&words(rest)),
        ["register", rest @ ..] => return signup(config, rest, false),
        ["signup", rest @ ..] => return signup(config, rest, true),
        ["signout"] | ["signout", "--yes"] | ["signout", "--yes", "--local"] => {
            if args.len() == 1 {
                if !std::io::stdin().is_terminal() || !std::io::stdout().is_terminal() {
                    return print("", Err(Failure::usage("not on a terminal: use yo signout --yes")));
                }
                eprintln!("{} [y/N]", account::SIGNOUT_PROMPT);
                let mut answer = String::new();
                if let Err(e) = std::io::stdin().read_line(&mut answer) {
                    return print("", Err(Failure::new(e.to_string())));
                }
                if !answer.trim().eq_ignore_ascii_case("y") {
                    return print("signout", Ok(json!({"signed_out": false})));
                }
            }
            let local = args.contains(&"--local");
            return print("signout", account::signout_everywhere(config, local).map(|()| json!({"signed_out": true})));
        }
        ["signout", ..] => return print("", Err(Failure::usage("usage: yo signout [--yes [--local]]"))),
        ["signin", "--recovery-key", key @ ..] => {
            let key = match key {
                [key] => key.to_string(),
                _ => match signin::read_secret("Recovery Key: ") {
                    Ok(key) => key,
                    Err(failure) => return print("", Err(failure)),
                },
            };
            return print("signin", stateless_after(config, signin::recovery(config, &key), stateless));
        }
        ["signin", "--link"] => return print("signin", stateless_after(config, signin::link_cli(config), stateless)),
        ["signin", ..] => {
            return print("", Err(Failure::usage("usage: yo signin --recovery-key | --link [--stateless]")))
        }
        ["recovery"] | ["recovery", "show"] if !account::has_account(config) => {
            return print("", Err(Failure::not_registered()))
        }
        ["link", text @ ..] => match signin::confirm_link(text.first().copied()) {
            Ok(text) => return print("link-approve", signin::approve_link(config, &text)),
            Err(failure) => return print("", Err(failure)),
        },
        ["friends"] | ["friends", "list"] if human => words(&["friends-view"]),
        ["friends", "list"] => words(&["friends"]),
        ["friends", "add", name] => words(&["add", name]),
        ["friends", "remove", name] => words(&["remove", name]),
        ["requests"] if human => words(&["requests", "list"]),
        ["services"] | ["services", "list"] => words(&["connections"]),
        ["services", "answer", rest @ ..] => [vec!["service-answer".to_string()], words(rest)].concat(),
        ["services", rest @ ..] => words(rest),
        ["inbox"] => words(&["sync"]),
        // The photo first: the name after it.
        ["send", flag @ ("--photo" | "--media"), value, to, rest @ ..] => {
            [words(&["send", to, flag, value]), words(rest)].concat()
        }
        [name, rest @ ..] if !VERBS.contains(name) && is_target(name) => {
            [vec!["send".to_string(), name.to_string()], words(rest)].concat()
        }
        _ if as_request => words(&args),
        _ => command.to_vec(),
    };
    let internal = if as_request { [internal, words(&[commands::AS_REQUEST])].concat() } else { internal };
    let kind = internal.first().cloned().unwrap_or_default();
    if kind == "listen" {
        return listen_or_print(config, &internal);
    }
    if kind == "sync" {
        let events = execute(config, &internal);
        let missed = events.as_ref().is_ok_and(|e| e.as_array().is_some_and(|e| e.contains(&commands::missed())));
        let code = print("sync", if human { events.map(|events| named(config, events)).map_err(busy) } else { events });
        // Said now, never before it was: a sync that ended until here says it again.
        if missed && !mode().quiet {
            let _ = execute(config, &["missed-said".into()]);
        }
        return code;
    }
    let shown = match kind.as_str() {
        "send" => format!("send {}", internal.get(1).map(String::as_str).unwrap_or("")),
        _ => kind.clone(),
    };
    print(&shown, execute(config, &internal))
}

/// A sync the hub gave nothing for now, for a person; in JSON it stays "refused: 429".
fn busy(failure: Failure) -> Failure {
    match failure.error == yo_core::Error::InboxBusy.to_string() {
        true => Failure { error: "Yo's server is busy: try again in a minute. Nothing is lost.".into(), ..failure },
        false => failure,
    }
}

/// A sync's events for a person: each with the name of whom it is from or to.
fn named(config: &Config, mut events: Value) -> Value {
    let contacts = execute(config, &["contacts".into()]).unwrap_or_default();
    for event in events.as_array_mut().into_iter().flatten() {
        let user = event["from"].as_str().or(event["user"].as_str()).unwrap_or("").to_owned();
        let contact = contacts.as_array().into_iter().flatten().find(|c| c["user"] == user.as_str());
        let name = contact.and_then(|c| c["handles"][0].as_str().or(c["name"].as_str()));
        event["from_name"] = json!(name);
    }
    events
}

/// A sign-in that asked for `--stateless`: the account set so here, once signed in.
fn stateless_after(config: &Config, signed: Result<Value, Failure>, stateless: bool) -> Result<Value, Failure> {
    let mut signed = signed?;
    if stateless {
        execute(config, &["stateless".to_owned(), "on".to_owned()])?;
        signed["stateless"] = json!(true);
    }
    Ok(signed)
}

fn text(text: &str) -> i32 {
    println!("{}", styled(text));
    0
}

fn version() -> i32 {
    print(
        "version",
        Ok(json!({ "version": VERSION, "core_version": yo_core::VERSION, "protocol_version": oyip::VERSION })),
    )
}

/// `yo listen`: the directory's listener, here.
fn listen_or_print(config: &Config, command: &[String]) -> i32 {
    let started = Instant::now();
    loop {
        match account::open(config) {
            Ok(Open::Opened(opened)) => return listen::listen(config, *opened, &command[1..]),
            Ok(Open::Busy) if UnixStream::connect(config.control()).is_ok() => {
                return print("", Err(Failure::new("yo listen is already running for this account")));
            }
            Ok(Open::Busy) if started.elapsed() > BUSY_WAIT => {
                return print(
                    "",
                    Err(Failure { retryable: true, ..Failure::new("busy: another yo command is using this account") }),
                )
            }
            Ok(Open::Busy) => std::thread::sleep(Duration::from_millis(50)),
            Err(failure) => return print("", Err(failure)),
        }
    }
}

/// A command on the account: here, or in the listener that has the directory.
pub fn execute(config: &Config, command: &[String]) -> Result<Value, Failure> {
    command.first().ok_or_else(|| Failure::usage(HELP))?;
    fetch::before(config, command);
    let mut started = Instant::now();
    let id = once::needs_id(command).then(once::new_id).transpose()?;
    // Whether a listener had it and gave no answer.
    let mut handed = false;
    let answered = |outcome, handed| if handed { once::already_so(command, outcome) } else { outcome };
    loop {
        match account::open(config)? {
            Open::Opened(opened) => {
                let client = std::sync::Mutex::new(opened.client);
                let id = id.as_deref();
                let context = commands::Context { client: &client, config, listening: false, id, emit: &|_| {} };
                return answered(once::run(&context, command), handed);
            }
            Open::Busy => match forward(config, id.as_deref(), command) {
                Forwarded::Answer(outcome) => return answered(outcome, handed),
                Forwarded::NotTaken => {}
                // Again, under its id if it needs one: with its time to wait anew, however long the listener had it.
                Forwarded::NoAnswer => {
                    if !std::mem::replace(&mut handed, true) {
                        started = Instant::now();
                    }
                }
                // A listener of before ids. What went to one that knows them already is not given to it.
                Forwarded::NoIds if handed => return Err(once::unknown()),
                Forwarded::NoIds => match forward(config, None, command) {
                    Forwarded::Answer(outcome) => return outcome,
                    Forwarded::NotTaken => {}
                    Forwarded::NoAnswer | Forwarded::NoIds => return Err(once::unknown()),
                },
            },
        }
        if started.elapsed() > BUSY_WAIT && handed && id.is_some() {
            return Err(once::unknown());
        }
        if started.elapsed() > BUSY_WAIT {
            return Err(Failure { retryable: true, ..Failure::new("busy: another yo command is using this account") });
        }
        std::thread::sleep(Duration::from_millis(50));
    }
}

/// The one name of a sign-up and its flags, on either side of it; none for anything else.
fn name_and_flags<'a>(rest: &[&'a str]) -> Option<(&'a str, Vec<&'a str>)> {
    let (flags, names): (Vec<&str>, Vec<&str>) = rest.iter().partition(|w| w.starts_with('-'));
    let known = flags.iter().all(|f| matches!(*f, "--force" | "--bot" | "--human"));
    match names[..] {
        [name] if known => Some((name, flags)),
        _ => None,
    }
}

/// `signup NAME [--human] [--force]` (and `register`, the bots' verb, which makes no backup): the account, marked
/// as a bot unless `--human`; `signup` then makes its backup under a new recovery key, shown once.
fn signup(config: &Config, rest: &[&str], backup: bool) -> i32 {
    let Some((username, flags)) = name_and_flags(rest) else {
        let usage = usage(if backup { "signup" } else { "register" }).unwrap_or_default();
        return print("", Err(Failure::usage(format!("usage: {usage}"))));
    };
    // `register` (the bots' verb) leaves it all to the hub's registration.
    if let Err(failure) = if backup { name_ok(config, username) } else { Ok(()) } {
        return print("", Err(failure));
    }
    let force = flags.contains(&"--force");
    let human = flags.contains(&"--human");
    print("signup", signup_run(config, username, human, force, backup))
}

/// A name in the form of spec 2.2, checked here before the hub is asked.
pub fn name_form_ok(name: &str) -> Result<(), Failure> {
    match oyip::net::handle::check_username_form(name) {
        Ok(_) => Ok(()),
        Err(_) => Err(Failure::usage("name: letters, digits, _ and emoji, up to 16 characters, not starting with _")),
    }
}

/// The fewest characters the hub takes for a new name from this client (its `Yo-Name-Min` on a name check; the CLI
/// is never attested), or None when it does not say.
pub fn name_min(config: &Config, name: &str) -> Option<usize> {
    let transport = account::transport(config).ok()?;
    let check = yo_core::Client::username_check(&*transport, name, None).ok()?;
    check.name_min.map(|min| min as usize)
}

/// A name the hub may take: its form, and as long as the hub asks. Without an answer the hub's registration decides.
pub fn name_ok(config: &Config, name: &str) -> Result<(), Failure> {
    name_form_ok(name)?;
    match name_min(config, name) {
        Some(min) if oyip::net::handle::username_len(name) < min => {
            Err(Failure::usage(format!("name too short: {min}+ characters")))
        }
        _ => Ok(()),
    }
}

pub fn signup_run(config: &Config, username: &str, human: bool, force: bool, backup: bool) -> Result<Value, Failure> {
    let started = Instant::now();
    loop {
        match account::register(config, username, force)? {
            Open::Opened(opened) => {
                let client = std::sync::Mutex::new(opened.client);
                let context = commands::Context { client: &client, config, listening: false, id: None, emit: &|_| {} };
                if !human {
                    // Registered already: say so, so the marker is set again rather than the name lost.
                    if let Err(failure) = commands::run(&context, &["bot".into(), "on".into()]) {
                        let error = format!(
                            "signed up as {username}, not marked as a bot yet ({}): run yo bot on",
                            failure.error
                        );
                        return Err(Failure { retryable: true, ..Failure::new(error) });
                    }
                }
                let mut out = commands::whoami(&context, false)?;
                if backup && account::read_file(config, "recovery").is_none() {
                    match commands::rotate_recovery(&context) {
                        Ok(made) => out["recovery_key"] = made["recovery_key"].clone(),
                        Err(failure) => out["recovery_error"] = json!(failure.error),
                    }
                }
                return Ok(out);
            }
            Open::Busy if started.elapsed() > BUSY_WAIT => {
                return Err(Failure {
                    retryable: true,
                    ..Failure::new("busy: another yo command is using this account")
                })
            }
            Open::Busy => std::thread::sleep(Duration::from_millis(50)),
        }
    }
}

/// `yo profiles`: the default account's directory and each profile's (`--profile NAME`).
fn profiles() -> Value {
    let Some(base) = account::default_state() else { return json!([]) };
    let mut list = vec![json!({ "profile": null, "state": base })];
    let mut names: Vec<String> = std::fs::read_dir(format!("{base}/profiles"))
        .into_iter()
        .flatten()
        .flatten()
        .filter(|e| e.path().is_dir())
        .map(|e| e.file_name().to_string_lossy().into_owned())
        .collect();
    names.sort();
    list.extend(names.into_iter().map(|n| json!({ "profile": n, "state": format!("{base}/profiles/{n}") })));
    json!(list)
}

/// What may be wrong: the directory, the pins, the account, a listener.
fn doctor(config: &Config) -> Value {
    let hub = config.hub.clone().unwrap_or_default();
    let ohttp = !config.ohttp_keys.is_empty() || !yo_core::ohttp::pinned(&hub).is_empty();
    let status = execute(config, &["status".into()]);
    let check = |name: &str, ok: bool, detail: String| json!({ "check": name, "ok": ok, "detail": detail });
    let checks = vec![
        check("state", config.state.is_dir(), config.state.display().to_string()),
        check("hub", !hub.is_empty(), hub.clone()),
        check("ohttp", ohttp, if ohttp { "on" } else { "no key for this hub (--ohttp-key)" }.into()),
        check("trust roots", !config.trust_roots.is_empty(), format!("{} pinned", config.trust_roots.len())),
        check("group params", config.zk_params.is_some(), String::new()),
        match &status {
            Ok(s) => check("account", true, s["username"].as_str().unwrap_or("?").to_owned()),
            Err(f) => check("account", false, f.error.clone()),
        },
        match status.as_ref().is_ok_and(|s| s["listening"] == json!(true)) {
            true => check("listener", true, "running".into()),
            false => check("listener", false, "not running: start yo listen or yo tui".into()),
        },
    ];
    json!({ "checks": checks })
}

/// What became of a command given to a listener.
pub enum Forwarded {
    Answer(Result<Value, Failure>),
    /// No listener took it.
    NotTaken,
    /// One took it and ended, or its answer cannot be read: it may have been carried out.
    NoAnswer,
    /// The listener knows no ids (one of before): it did nothing.
    NoIds,
}

/// Runs the command in the listener that has the directory, if one answers: with its id, or its words alone.
pub fn forward(config: &Config, id: Option<&str>, command: &[String]) -> Forwarded {
    let Ok(stream) = UnixStream::connect(config.control()) else { return Forwarded::NotTaken };
    let request = match id {
        Some(id) => json!({ "id": id, "command": command }),
        None => json!(command),
    };
    let _ = (&stream).write_all(format!("{request}\n").as_bytes());
    let mut line = String::new();
    let read = BufReader::new(&stream).read_line(&mut line);
    let Some(answer) = read.ok().and_then(|_| serde_json::from_str::<Value>(&line).ok()) else {
        return Forwarded::NoAnswer;
    };
    let code = answer["code"].as_i64().unwrap_or(FAILED as i64) as i32;
    let out = answer["out"].clone();
    // A listener of before reads a request with an id as none of its commands.
    if id.is_some() && code == USAGE && out["error"].as_str().is_some_and(|e| e.starts_with("not here: ")) {
        return Forwarded::NoIds;
    }
    Forwarded::Answer(if code == 0 { Ok(out) } else { Err(Failure::from_json(code, &out)) })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Only a device gone for good stops a bot (3); a `401` (a clock off after a reboot) is tried again (5).
    #[test]
    fn only_a_replaced_device_is_final() {
        let gone = Failure::from(yo_core::Error::Replaced);
        assert_eq!(gone.code, GONE);
        let refused = Failure::from(yo_core::Error::Refused(401));
        assert_eq!((refused.code, refused.retryable), (UNAUTHORIZED, true));
        let busy = Failure::from(yo_core::Error::Refused(503));
        assert_eq!((busy.code, busy.retryable), (FAILED, true));
        assert!(!Failure::from(yo_core::Error::Refused(404)).retryable);
    }

    #[test]
    fn errors_are_words_for_a_person() {
        assert!(reason(&yo_core::Error::Protocol("format")).starts_with("not a Yo name: "));
        assert_eq!(reason(&yo_core::Error::Protocol("no such group")), "no such group");
        assert_eq!(wrong_usage("send"), "wrong usage: see yo help send");
        assert_eq!(wrong_usage("connect"), "wrong usage: see yo help");
    }

    #[test]
    fn every_command_of_the_help_says_how_it_is_called() {
        for (_, name, short) in commands_list() {
            let help = command_help(&name).unwrap_or_else(|| panic!("no usage: {name}"));
            assert!(help.contains(&short) && help.contains(&format!("\n  yo {name}")), "{help}");
            assert!(!help.contains(&format!("yo {name} …")), "{help}");
        }
        assert!(command_help("signup").unwrap().contains("  yo signup NAME [--human]\n"));
        assert!(command_help("svc").is_none());
    }

    /// A terminal is 80 columns wide unless someone made it wider.
    #[test]
    fn every_help_fits_80_columns() {
        let mut texts: Vec<String> = [HELP, HELP_OUTPUT, HELP_EXIT, HELP_ENV].map(str::to_owned).into();
        texts.extend(VERBS.iter().filter_map(|name| command_help(name)));
        texts.extend(commands_list().into_iter().map(|(_, name, short)| format!("  {name:<10}  {short}")));
        for line in texts.iter().flat_map(|text| text.lines()) {
            assert!(line.chars().count() <= 80, "{line}");
        }
    }

    #[test]
    fn a_command_named_beside_another_says_what_it_does_too() {
        for name in ["unblock", "whoami", "inbox", "ack"] {
            assert!(!command_help(name).unwrap().starts_with("USAGE"), "{name}");
        }
        for (name, flag) in [("listen", "--manual-ack "), ("listen", "--drain-media "), ("signout", "--local ")] {
            assert!(command_help(name).unwrap().contains(&format!("\n  {flag}")), "{name} {flag}");
        }
        assert!(command_help("signout").unwrap().contains("The account itself stays"));
    }

    #[test]
    fn the_accounts_flags_may_follow_the_command() {
        let first = |line: &str| flags_first(line.split(' ').map(str::to_owned).collect()).join(" ");
        for (typed, read) in [
            ("status --profile work", "--profile work status"),
            ("anna --profile work", "--profile work anna"),
            ("send anna --photo x.jpg --state d --hub h", "--state d --hub h send anna --photo x.jpg"),
            ("--hub h status --state d", "--hub h --state d status"),
            ("groups create WG anna --profile work", "--profile work groups create WG anna"),
            ("--profile work status", "--profile work status"),
        ] {
            assert_eq!(first(typed), read);
        }
        // Where a name or a file stands, or in the middle, they are what they were.
        for typed in [
            "status",
            "groups create --profile anna",
            "groups rename ab12 --hub",
            "send anna --photo --state",
            "send --state --photo x.jpg",
            "whois --state",
            "whois --state --hub",
            "status --profile",
            "serve s --root d --state x",
            "--profile work",
        ] {
            assert_eq!(first(typed), typed);
        }
    }

    #[test]
    fn a_sign_up_takes_its_flags_on_either_side_of_the_name() {
        for words in [["--human", "anna"], ["anna", "--human"]] {
            assert_eq!(name_and_flags(&words), Some(("anna", vec!["--human"])));
        }
        assert_eq!(name_and_flags(&["--force", "anna", "--human"]), Some(("anna", vec!["--force", "--human"])));
        assert_eq!(name_and_flags(&["anna"]), Some(("anna", vec![])));
        for wrong in [&[][..], &["--human"], &["anna", "ben"], &["anna", "--humn"]] {
            assert_eq!(name_and_flags(wrong), None, "{wrong:?}");
        }
    }

    #[test]
    fn a_send_takes_as_request_anywhere_and_no_other_command_does() {
        for words in ["send anna --as-request", "send --as-request anna", "anna --as-request"] {
            let (rest, asked) = without_as_request(words.split(' ').collect());
            assert!(asked && !rest.contains(&"--as-request") && rest.contains(&"anna"), "{words}");
        }
        let photo = without_as_request(vec!["send", "--as-request", "--photo", "x.jpg", "anna"]);
        assert_eq!(photo, (vec!["send", "--photo", "x.jpg", "anna"], true));
        for words in
            [vec!["send", "anna"], vec!["send", "anna", "--photo", "--as-request"], vec!["add", "--as-request"]]
        {
            assert_eq!(without_as_request(words.clone()), (words, false));
        }
        let help = command_help("send").unwrap();
        assert!(
            help.contains("server then sees who it is from") && help.contains("only when the person asked"),
            "{help}"
        );
        assert!(command_help("listen").unwrap().contains("--as-request"));
    }

    #[test]
    fn a_friend_is_a_target_a_flag_is_not() {
        assert!(is_target("anna") && is_target("@anna") && is_target("group:ab12") && is_target("ROBOTER_01"));
        assert!(!is_target("--photo") && !is_target("a b"));
    }
}
