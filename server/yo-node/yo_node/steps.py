"""The plans: lists of idempotent shell snippets, each run on one node over SSH.

A step's stdin is ("text", str), ("file", path), ("secret", name) or ("value", name): a secret comes from the
operator (never written to disk), a value from an earlier step's captured output. Nothing secret is ever part
of a command line.
"""

from __future__ import annotations

import shlex
from dataclasses import dataclass

from .config import KEYS, Node, Settings, hub_toml, murmur_toml, unit

SERVICE = "yo-hub"


@dataclass
class Step:
    phase: str
    title: str
    node: Node
    script: str = ""
    stdin: tuple[str, str] | None = None
    capture: str | None = None  # keep stdout under this name (in memory only)
    wait: str | None = None  # "online", "sync" or "media": poll the node's status until done


def q(s: str) -> str:
    return shlex.quote(s)


def mesh_cmd(n: Node, *args: str) -> str:
    """A command to the node's running hub (its Murmur admin socket), as the hub's user."""
    env = f"env YO_CONFIG={q(n.etc + '/hub.toml')} MURMUR_CONFIG={q(n.etc + '/murmur.toml')}"
    user = f"runuser -u {q(n.run_as)} -- " if n.run_as else ""
    return f"{user}{env} {q(n.bin)} " + " ".join(q(a) for a in args)


def status_script(n: Node) -> str:
    """One JSON line: {"healthy": bool, "status": <the hub's own `status --json`, or {}>}."""
    return f"""s=$({mesh_cmd(n, "status", "--json")} 2>/dev/null) || s='{{}}'
[ -n "$s" ] || s='{{}}'
h=false; curl --noproxy '*' -fsS --max-time 2 http://{n.listen}/ >/dev/null 2>&1 && h=true
printf '{{"healthy":%s,"status":%s}}\\n' "$h" "$s"
"""


def put(path: str, mode: str = "0640", group: str = "yo") -> str:
    return f"install -D -m {mode} -o root -g {group} /dev/stdin {q(path)}"


# --- add: a bare Ubuntu server, end to end -----------------------------------------------------------------------

def base(s: Settings, n: Node) -> list[Step]:
    packages = f"""export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get install -yq curl ca-certificates ufw unattended-upgrades jq
apt-get purge -yq snapd >/dev/null 2>&1 || true
timedatectl set-timezone {q(s.timezone)}
"""
    users = f"""id -u yo >/dev/null 2>&1 || useradd --system --home-dir {q(n.data)} --shell /usr/sbin/nologin yo
install -d -m 0755 {q(n.bin.rsplit('/', 1)[0])}
install -d -m 0750 -o root -g yo {q(n.etc)}
"""
    ssh = """cat > /etc/ssh/sshd_config.d/05-yo-node.conf <<'EOF'
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin prohibit-password
EOF
sshd -t && systemctl reload ssh
"""
    public = "ufw allow 22/tcp" if s.public_ssh else "ufw delete allow 22/tcp >/dev/null 2>&1 || true"
    firewall = f"""ufw default deny incoming
ufw default allow outgoing
ufw allow in on tailscale0
ufw allow 41641/udp
{public}
ufw --force enable
"""
    upgrades = f"""cat > /etc/apt/apt.conf.d/52yo-node <<'EOF'
Unattended-Upgrade::Origins-Pattern {{ "origin=*"; }};
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-Time "{n.reboot}";
EOF
printf 'APT::Periodic::Update-Package-Lists "1";\\nAPT::Periodic::Unattended-Upgrade "1";\\n' \\
  > /etc/apt/apt.conf.d/20auto-upgrades
systemctl enable --now unattended-upgrades
"""
    return [
        Step("base", "packages", n, packages),
        Step("base", "user yo and directories", n, users),
        Step("base", "SSH by key only", n, ssh),
        Step("base", "firewall: tailnet only", n, firewall),
        Step("base", f"unattended upgrades, reboot at {n.reboot}", n, upgrades),
    ]


def tailscale(s: Settings, n: Node) -> list[Step]:
    tags = f" --advertise-tags={q(s.tailscale_tags)}" if s.tailscale_tags else ""
    install = "command -v tailscale >/dev/null || curl -fsSL https://tailscale.com/install.sh | sh\n"
    up = f"""if tailscale status >/dev/null 2>&1; then echo "tailscale already up"; cat >/dev/null; exit 0; fi
f=$(mktemp -p /run); trap 'rm -f "$f"' EXIT
cat > "$f"
tailscale up --auth-key="file:$f" --hostname={q(n.id)}{tags}
"""
    return [
        Step("tailscale", "install", n, install),
        Step("tailscale", "up", n, up, stdin=("secret", "tailscale-auth-key")),
    ]


def node_files(s: Settings, n: Node, peers: list[Node], binary: str) -> list[Step]:
    return [
        Step("node", "hub binary", n, f"cat > {q(n.bin + '.new')}\nchmod 0755 {q(n.bin + '.new')}\n"
             f"mv -f {q(n.bin + '.new')} {q(n.bin)}\n", stdin=("file", binary)),
        Step("node", "hub.toml", n, put(f"{n.etc}/hub.toml"), stdin=("text", hub_toml(s, n))),
        Step("node", "murmur.toml", n, put(f"{n.etc}/murmur.toml"),
             stdin=("text", murmur_toml(s, n, peers))),
        Step("node", "systemd unit", n, put(f"/etc/systemd/system/{SERVICE}.service", "0644", "root")
             + f"\nsystemctl daemon-reload\nsystemctl enable {SERVICE}\n", stdin=("text", unit(n))),
    ]


def keys(src: Node, n: Node) -> list[Step]:
    """The hub's keys, from the existing node straight to the new one (held in memory, never on the operator's disk)."""
    out = []
    for k in KEYS:
        out.append(Step("node", f"read {k}", src, f"base64 -w0 {q(src.etc + '/' + k)}", capture=f"key:{k}"))
        out.append(Step("node", f"write {k}", n, f"base64 -d | {put(n.etc + '/' + k, '0600', 'root')}",
                        stdin=("value", f"key:{k}")))
    return out


# A lost or restored node never comes back: it is removed (`yo-hub remove NAME` on a member) and joins anew with a NEW
# key and an EMPTY data dir. The hub refuses the rest at start (exit 78); the join refuses it before asking for anything.
REFUSE_JOIN = "refused: {why}; remove the old member (yo-hub remove {id} on another node), delete {state} entirely " \
    "(node.key included) and add the node again"


def join(src: Node, n: Node) -> list[Step]:
    state = f"{n.data}/murmur"
    refuse = lambda why: q(REFUSE_JOIN.format(why=why, id=n.id, state=state))  # noqa: E731
    start = f"""for m in {q(state + '/restored-from-backup')} {q(n.data + '/restored-from-backup')}; do
  if [ -e "$m" ]; then echo {refuse("the data dir was restored from a backup")} >&2; cat >/dev/null; exit 78; fi
done
if [ -e {q(state + '/node.key')} ] && [ ! -e {q(state + '/synchronized.db')} ]; then
  echo {refuse("node.key without its data (a lost disk)")} >&2; cat >/dev/null; exit 78
fi
if [ -n "$(ls -A {q(state)} 2>/dev/null)" ]; then
  echo "already a member"; cat >/dev/null; systemctl start {SERVICE}; exit 0
fi
install -d -m 0700 /run/yo-node
umask 077; {{ printf 'YO_MURMUR_JOIN='; cat; echo; }} > /run/yo-node/join.env
systemctl restart {SERVICE}
"""
    return [
        Step("join", f"invite on {src.id}", src, mesh_cmd(src, "invite"), capture="invite"),
        Step("join", f"join on {n.id}", n, start, stdin=("value", "invite")),
        Step("online", "bring online", n, wait="online"),
        Step("online", "drop the used invite", n, "rm -f /run/yo-node/join.env\n"),
        Step("sync", "main sync", n, wait="sync"),
        Step("media", "media distribution", n, wait="media"),
    ]


def copies_no_data_dir(plan: list[Step], new: Node) -> list[Step]:
    """A node's Murmur state (its data dir, node.key in it) is its own: a copy is a second node with the same
    identity, or an older copy of the first. Refuses a plan with any step that reads another node's data dir or
    node.key, or that writes a node.key."""
    for st in plan:
        text = st.script + (st.stdin[1] if st.stdin and st.stdin[0] == "text" else "")
        if st.node.id != new.id and (st.node.data in text or "node.key" in text):
            raise ValueError(f"refused: step '{st.title}' on {st.node.id} would copy a node's Murmur state")
    if any("node.key" in k for k in KEYS):
        raise ValueError("refused: node.key is the node's own, never copied from another")
    return plan


def add_plan(s: Settings, src: Node, n: Node, binary: str) -> list[Step]:
    peers = [p for p in s.nodes if p.id != n.id] + [n]
    plan = base(s, n) + tailscale(s, n) + node_files(s, n, peers, binary) + keys(src, n) + join(src, n)
    return copies_no_data_dir(plan, n)


# --- update: one node at a time ----------------------------------------------------------------------------------

def upgrade_check(n: Node) -> Step:
    """Refuses (exit 1, the plan stops) unless the hub says the mesh is safe to update now (Murmur's upgrade blockers:
    a retired member, a recent removal or join, ...; "cannot tell" when the leader does not answer)."""
    check = f"""s=$({mesh_cmd(n, "status", "--json")}) || {{ echo "refused: no status from {n.id}" >&2; exit 1; }}
if [ "$(printf '%s' "$s" | jq -r '.upgrade.safe')" != true ]; then
  echo "refused: not safe to update now:" >&2
  printf '%s' "$s" | jq -r '.upgrade.blockers[]? // "the hub names no upgrade state (too old?)"' | sed 's/^/  /' >&2
  exit 1
fi
"""
    return Step("update", "safe to update (upgrade blockers)", n, check)


def update_plan(n: Node, binary: str, leave: bool = True) -> list[Step]:
    new = q(n.bin + ".new")
    steps = [upgrade_check(n)]
    steps.append(Step("update", "upload binary", n, f"cat > {new}\nchmod 0755 {new}\n", stdin=("file", binary)))
    # The running hub keeps its old file open; the swap first, so a restart by systemd after leave takes the new one.
    steps.append(Step("update", "swap binary", n, f"mv -f {new} {q(n.bin)}\n"))
    if leave:
        steps.append(Step("update", "leave: hand over leadership and stray copies", n, mesh_cmd(n, "leave")))
    steps += [
        Step("update", "restart", n, f"systemctl restart {SERVICE}\n"),
        Step("online", "wait healthy", n, wait="online"),
        Step("sync", "catch up", n, wait="sync"),
    ]
    return steps
