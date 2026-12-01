"""yo-node add | update | status. The TUI on a terminal; --plain for scripts, --dry-run prints every command."""

from __future__ import annotations

import argparse
import getpass
import json
import os
import sys
from pathlib import Path

from . import config, run, steps

AUTH_KEY_ENV = ("YO_NODE_TS_AUTHKEY", "TS_AUTHKEY")


def auth_key() -> str | None:
    return next((os.environ[k] for k in AUTH_KEY_ENV if os.environ.get(k)), None)


def new_node(s: config.Settings, ssh: str, ident: str, zone: str) -> config.Node:
    """The node to add: its entry in the config if there is one (a re-run), else a new one from the flags."""
    for n in s.nodes:
        if n.id == ident:
            if n.ssh != ssh:
                raise SystemExit(f"yo-node: {ident} already exists in the config with another SSH login")
            return n
    return config.fill(s, config.Node(id=ident, zone=zone, ssh=ssh), len(s.nodes))


def snippet(n: config.Node) -> str:
    return (f'[[node]]\nid = "{n.id}"\nzone = "{n.zone}"\nssh = "{n.ssh}"\nmesh = "{n.mesh}"\n'
            f'reboot = "{n.reboot}"\n')


def use_tui(a) -> bool:
    if a.plain or a.dry_run or not sys.stdout.isatty():
        return False
    try:
        import textual  # noqa: F401
    except ImportError:
        print("yo-node: textual not installed; plain output", file=sys.stderr)
        return False
    return True


def binary(s: config.Settings, a) -> str:
    path = a.binary or s.binary
    if not a.dry_run and not Path(path).is_file():
        raise SystemExit(f"yo-node: binary {path}: not found (--binary)")
    return path


def cmd_add(s: config.Settings, a) -> int:
    if use_tui(a):
        from .tui import AddApp
        return AddApp(s, a, binary(s, a)).run() or 0
    missing = [f for f in ("source", "ssh", "id", "zone") if not getattr(a, f)]
    if missing:
        raise SystemExit("yo-node add: missing " + ", ".join("--" + ("from" if f == "source" else f) for f in missing))
    src, n = s.node(a.source), new_node(s, a.ssh, a.id, a.zone)
    plan = steps.add_plan(s, src, n, binary(s, a))
    secrets = {}
    if not a.dry_run:
        secrets["tailscale-auth-key"] = auth_key() or getpass.getpass("Tailscale auth key: ")
    run.Runner(secrets, dry_run=a.dry_run, timeout=a.timeout).run(plan)
    if not a.dry_run:
        print(f"\n{n.id} is in the mesh. Add it to your yo-node config:\n\n{snippet(n)}")
    return 0


def targets(s: config.Settings, a) -> list[config.Node]:
    if a.all:
        return list(s.nodes)
    if not a.nodes:
        raise SystemExit("yo-node update: name nodes or --all")
    return [s.node(x) for x in a.nodes]


def cmd_update(s: config.Settings, a) -> int:
    if not a.dry_run:  # `leave` is final, a node that left does not come back by itself: --all could end the mesh
        raise SystemExit("yo-node update: blocked, it can take every hub out of the mesh; only --dry-run works")
    nodes, path = targets(s, a), binary(s, a)
    plans = [steps.update_plan(n, path, leave=not a.skip_leave) for n in nodes]
    if use_tui(a):
        from .tui import RunApp
        return RunApp(s, [st for p in plans for st in p], f"update {', '.join(n.id for n in nodes)}").run() or 0
    runner = run.Runner(dry_run=a.dry_run, timeout=a.timeout)
    for plan in plans:  # rolling: the next node only once this one is healthy and caught up
        runner.run(plan)
    return 0


def cmd_status(s: config.Settings, a) -> int:
    if not s.nodes:
        raise SystemExit("yo-node: no nodes in the config")
    if a.watch and use_tui(a):
        from .tui import RunApp
        return RunApp(s, [], "status").run() or 0
    rows = [run.row(n) for n in s.nodes]
    print(json.dumps(rows, indent=2) if a.json else run.table(rows))
    return 0 if all(r["reachable"] and r["healthy"] for r in rows) else 1


def parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog="yo-node", description="Provision, update and watch Yo servers.")
    p.add_argument("--config", help="local config (default: $YO_NODE_CONFIG, ./yo-node.toml, "
                                    "~/.config/yo-node/config.toml)")
    sub = p.add_subparsers(dest="command", required=True)

    def common(q):
        q.add_argument("--dry-run", action="store_true", help="print every command, run nothing")
        q.add_argument("--plain", action="store_true", help="no TUI: lines on stdout")
        q.add_argument("--timeout", type=float, default=3600, help="seconds per step or wait (default 3600)")

    add = sub.add_parser("add", help="provision a bare Ubuntu server and join it to the mesh")
    add.add_argument("--from", dest="source", help="an existing node: its id or SSH login from the config")
    add.add_argument("--ssh", help="SSH login of the new server, e.g. root@192.0.2.10")
    add.add_argument("--id", help="node id of the new server, hub-0 to hub-1023")
    add.add_argument("--zone", help="failure zone of the new server, e.g. eu")
    add.add_argument("--binary", help="the yo-hub binary to install")
    common(add)

    up = sub.add_parser("update", help="rolling update: leave, replace binary, restart, wait healthy")
    up.add_argument("nodes", nargs="*", help="node ids (in this order)")
    up.add_argument("--all", action="store_true", help="every node in the config, one after the other")
    up.add_argument("--binary", help="the yo-hub binary to install")
    up.add_argument("--skip-leave", action="store_true", help="for a node that is down: no leave first")
    common(up)

    st = sub.add_parser("status", help="table of nodes: reachable, ping, Raft role, sync lag")
    st.add_argument("--json", action="store_true")
    st.add_argument("--watch", action="store_true", help="refresh in the TUI")
    st.add_argument("--plain", action="store_true", help=argparse.SUPPRESS)
    st.set_defaults(dry_run=False)
    return p


def main(argv: list[str] | None = None) -> int:
    a = parser().parse_args(argv)
    s = config.load(a.config)
    try:
        return {"add": cmd_add, "update": cmd_update, "status": cmd_status}[a.command](s, a)
    except run.Failed as e:
        print(f"yo-node: failed: {e}", file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        return 130


if __name__ == "__main__":
    sys.exit(main())
