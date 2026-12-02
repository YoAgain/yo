"""The operator's local config (never in the repo) and the two files each server gets.

Lookup: --config, $YO_NODE_CONFIG, ./yo-node.toml, ~/.config/yo-node/config.toml.
"""

from __future__ import annotations

import os
import re
import tomllib
from dataclasses import dataclass, field
from pathlib import Path

HERE = Path(__file__).resolve().parent
# The repo's table list (server/hub/murmur.toml); only its [tables.*] part is used.
TABLES = HERE.parents[1] / "hub" / "murmur.toml"

# hub.example.toml's defaults; the local config overrides any of them.
LIMITS = {"accounts_per_ip_per_day": 10, "new_contacts_per_day": 20, "storage_per_user": 1 << 30}
MODULES = {"mail": True, "push": False, "attestation": False, "support": False, "diag": False, "killswitch": False}
# The hub's key files: copied from an existing node, passed to the hub as systemd credentials.
KEYS = {"hub.key": "YO_HUB_KEY_FILE", "server.cert": "YO_SERVER_CERT_FILE", "zk.params": "YO_ZK_PARAMS_FILE",
        "ohttp.key": "YO_OHTTP_KEY_FILE"}


@dataclass
class Node:
    id: str
    zone: str
    ssh: str  # user@host, or "local" for the dev cluster on this machine
    mesh: str = ""  # host:port the other nodes dial; default "<id>:<mesh_port>" (MagicDNS)
    listen: str = "127.0.0.1:8080"
    mesh_listen: str = ""  # default 0.0.0.0:<mesh_port>; the firewall keeps it to the tailnet
    reboot: str = ""  # HH:MM local time; default staggered by position, so nodes never reboot together
    etc: str = "/etc/yo"
    data: str = "/var/lib/yo"
    bin: str = "/opt/yo/yo-hub"
    run_as: str = "yo"  # "" runs mesh commands as the SSH user (dev cluster)

    @property
    def sudo(self) -> bool:
        """Remote steps need root: sudo unless the login is root (or the local dev cluster)."""
        return self.ssh != "local" and "@" in self.ssh and not self.ssh.startswith("root@")


@dataclass
class Settings:
    nodes: list[Node] = field(default_factory=list)
    mesh_port: int = 7400
    voters: int = 3
    binary: str = "target/release/yo-hub"
    tables: str = str(TABLES)
    timezone: str = "UTC"
    tailscale_tags: str = ""  # e.g. "tag:yo-node"
    public_ssh: bool = True  # False: SSH only over the tailnet once it is up
    limits: dict = field(default_factory=lambda: dict(LIMITS))
    modules: dict = field(default_factory=lambda: dict(MODULES))

    def node(self, ident: str) -> Node:
        for n in self.nodes:
            if ident in (n.id, n.ssh):
                return n
        raise SystemExit(f"yo-node: no node {ident!r} in the config")


ID = re.compile(r"^hub-([0-9]|[1-9][0-9]{1,2}|10[01][0-9]|102[0-3])$")
HHMM = re.compile(r"^([01][0-9]|2[0-3]):[0-5][0-9]$")


def config_path(arg: str | None) -> Path | None:
    if arg:
        return Path(arg).expanduser() if Path(arg).expanduser().is_file() else None
    for p in (os.environ.get("YO_NODE_CONFIG"), "yo-node.toml", "~/.config/yo-node/config.toml"):
        if p and Path(p).expanduser().is_file():
            return Path(p).expanduser()
    return None


def load(arg: str | None = None) -> Settings:
    path = config_path(arg)
    if arg and not path:
        raise SystemExit(f"yo-node: {arg}: not found")
    return parse(tomllib.loads(path.read_text()) if path else {})


def parse(raw: dict) -> Settings:
    raw = dict(raw)
    nodes = [Node(**n) for n in raw.pop("node", [])]
    s = Settings(**{k: v for k, v in raw.items() if k not in ("limits", "modules")})
    s.limits.update(raw.get("limits", {}))
    s.modules.update(raw.get("modules", {}))
    for n in nodes:
        fill(s, n, len(s.nodes))
        s.nodes.append(n)
    return s


def fill(s: Settings, n: Node, index: int) -> Node:
    """Check a node and set its derived defaults; `index` is its place in the mesh."""
    if not ID.match(n.id):
        raise SystemExit(f"yo-node: node id {n.id!r}: expected hub-0 to hub-1023")
    if not re.match(r"^[a-z0-9-]+$", n.zone):
        raise SystemExit(f"yo-node: {n.id}: zone {n.zone!r}: lowercase letters, digits, dashes")
    n.mesh = n.mesh or f"{n.id}:{s.mesh_port}"
    n.mesh_listen = n.mesh_listen or f"0.0.0.0:{s.mesh_port}"
    if not n.reboot:
        minutes = (3 * 60 + 20 * index) % (24 * 60)  # 03:00, 03:20, 03:40, ...
        n.reboot = f"{minutes // 60:02d}:{minutes % 60:02d}"
    if not HHMM.match(n.reboot):
        raise SystemExit(f"yo-node: {n.id}: reboot {n.reboot!r}: expected HH:MM")
    return n


def toml_value(v) -> str:
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, int):
        return str(v)
    if isinstance(v, str):
        return '"' + v.replace("\\", "\\\\").replace('"', '\\"') + '"'
    if isinstance(v, list):
        return "[" + ", ".join(toml_value(x) for x in v) + "]"
    raise TypeError(f"no TOML for {v!r}")


def hub_toml(s: Settings, n: Node) -> str:
    """hub.toml: Yo only (listen, limits, modules)."""
    out = ["# Written by yo-node; beside murmur.toml.", f"listen = {toml_value(n.listen)}", "", "[limits]"]
    out += [f"{k} = {toml_value(v)}" for k, v in s.limits.items()]
    for module, on in s.modules.items():
        out += ["", f"[{module}]", f"enabled = {toml_value(bool(on))}"]
    return "\n".join(out) + "\n"


def tables(path: str) -> str:
    text = Path(path).read_text()
    start = text.find("[tables.")
    if start < 0:
        raise SystemExit(f"yo-node: {path}: no [tables.*]")
    # Keep a comment line directly above the first table.
    head = text[:start].rstrip("\n").rsplit("\n", 1)
    if len(head) == 2 and head[1].startswith("#"):
        start -= len(head[1]) + 1
    return text[start:].strip("\n") + "\n"


def murmur_toml(s: Settings, n: Node, peers: list[Node]) -> str:
    """murmur.toml: [node] for this server, [cluster] with the others as seeds, then the shared tables."""
    node = {
        "id": n.id,
        "zone": n.zone,
        "listen": n.mesh_listen,
        "data_dir": f"{n.data}/murmur",
        "key": "node.key",
    }
    seeds = [p.mesh for p in peers if p.id != n.id]
    out = ["# Written by yo-node; only [node] differs between servers.", "[node]"]
    out += [f"{k} = {toml_value(v)}" for k, v in node.items()]
    out += ["", "[cluster]", f"voters = {s.voters}", f"seeds = {toml_value(seeds)}", ""]
    return "\n".join(out) + "\n" + tables(s.tables)


def unit(n: Node) -> str:
    """The systemd unit: the hub as user yo, keys as credentials, state in StateDirectory."""
    creds = "\n".join(f"LoadCredential={k}:{n.etc}/{k}" for k in KEYS)
    env = " ".join(f"{var}=%d/{k}" for k, var in KEYS.items())
    return f"""[Unit]
Description=Yo hub, a Murmur node (yo-node)
After=network-online.target tailscaled.service
Wants=network-online.target

[Service]
User={n.run_as or "root"}
ExecStart={n.bin} --config {n.etc}/hub.toml
EnvironmentFile=-/run/yo-node/join.env
Environment=YO_DB={n.data}/yo-hub.sqlite YO_BLOB_DIR={n.data}/blobs
Environment={env}
{creds}
StateDirectory=yo
UMask=0077
Restart=always
RestartSec=2
# 78: Murmur refused this node for good (an older copy of its data dir, removed, a key whose disk is gone). Starting
# again asks the mesh the same every two seconds; the operator has to act (journalctl says what).
RestartPreventExitStatus=78
TimeoutStopSec=60
LimitNOFILE=65536
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
RestrictNamespaces=yes
LockPersonality=yes
MemoryDenyWriteExecute=yes
SystemCallArchitectures=native
SystemCallFilter=@system-service

[Install]
WantedBy=multi-user.target
"""
