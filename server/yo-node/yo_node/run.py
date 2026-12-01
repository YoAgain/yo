"""Runs a plan: each step over SSH (or locally for the dev cluster), or printed with --dry-run."""

from __future__ import annotations

import json
import re
import shlex
import subprocess
import time
from pathlib import Path

from .config import Node
from .steps import Step, status_script

SSH = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "StrictHostKeyChecking=accept-new",
       "-o", "ControlMaster=auto", "-o", "ControlPath=~/.ssh/yo-node-%C", "-o", "ControlPersist=120"]


class Failed(Exception):
    pass


def argv(n: Node, script: str) -> list[str]:
    if n.ssh == "local":
        return ["bash", "-c", "set -eu\n" + script]
    remote = ("sudo -n " if n.sudo else "") + "bash -c " + shlex.quote("set -eu\n" + script)
    return SSH + [n.ssh, remote]


class Printer:
    """The plain observer: lines on stdout (also the TUI's fallback without a terminal)."""

    def step(self, step: Step, state: str) -> None:
        if state != "run":
            print(f"[{state:>4}] {step.phase}: {step.title} ({step.node.id})", flush=True)

    def log(self, text: str) -> None:
        print("       " + text, flush=True)

    def progress(self, kind: str, done: int, total: int) -> None:
        print(f"       {kind}: {done}/{total}", flush=True)

    def countdown(self, seconds: int) -> None:
        print(f"       media distribution in {seconds} s", flush=True)


class Runner:
    def __init__(self, secrets: dict[str, str] | None = None, dry_run: bool = False, observer=None,
                 poll: float = 2.0, timeout: float = 3600.0, out=print):
        self.secrets = secrets or {}
        self.values: dict[str, str] = {}
        self.dry_run = dry_run
        self.obs = observer or Printer()
        self.poll = poll
        self.timeout = timeout
        self.out = out

    def run(self, steps: list[Step]) -> None:
        for step in steps:
            if self.dry_run:
                self.show(step)
                continue
            self.obs.step(step, "run")
            try:
                if step.wait:
                    self.wait(step)
                else:
                    self.execute(step)
            except Failed as e:
                self.obs.step(step, "fail")
                self.obs.log(str(e))
                raise
            self.obs.step(step, "ok")

    # --- dry run ---

    def show(self, step: Step) -> None:
        n = step.node
        where = "locally" if n.ssh == "local" else f"ssh {n.ssh}" + (" (sudo)" if n.sudo else "")
        self.out(f"# [{step.phase}] {step.title} -- {n.id}, {where}")
        if step.wait:
            self.out(f"# wait until {step.wait}: every {self.poll:g} s, at most {self.timeout:g} s, poll:")
            script = status_script(n)
        else:
            script = step.script
        self.out(script.rstrip("\n"))
        if step.stdin:
            kind, value = step.stdin
            if kind == "text":
                self.out("# stdin:\n" + "\n".join("#   " + line for line in value.splitlines()))
            else:
                what = {"file": "local file", "secret": "secret from the operator, not shown",
                        "value": "from an earlier step, not shown"}[kind]
                self.out(f"# stdin: {value} ({what})")
        if step.capture:
            self.out(f"# output kept in memory as {step.capture}")
            self.values[step.capture] = f"<{step.capture}>"
        self.out("")

    # --- real run ---

    def stdin(self, step: Step) -> bytes | None:
        if not step.stdin:
            return None
        kind, value = step.stdin
        if kind == "text":
            return value.encode()
        if kind == "file":
            return Path(value).read_bytes()
        source = self.secrets if kind == "secret" else self.values
        if value not in source:
            raise Failed(f"missing {kind} {value}")
        return source[value].encode()

    def execute(self, step: Step) -> str:
        try:
            r = subprocess.run(argv(step.node, step.script), input=self.stdin(step), capture_output=True,
                               timeout=self.timeout)
        except subprocess.TimeoutExpired:
            raise Failed(f"{step.node.id}: timed out") from None
        out = r.stdout.decode(errors="replace")
        if r.returncode != 0:
            tail = r.stderr.decode(errors="replace").strip().splitlines()[-5:]
            raise Failed(f"{step.node.id}: exit {r.returncode}: " + " | ".join(tail))
        if step.capture:
            self.values[step.capture] = out.strip()  # tokens and keys: never logged
        else:
            for line in out.strip().splitlines()[-3:]:
                self.obs.log(line)
        return out

    def wait(self, step: Step) -> None:
        end = time.monotonic() + self.timeout
        while True:
            st = probe(step.node)
            if done(step.wait, st, self.obs):
                return
            if time.monotonic() > end:
                raise Failed(f"{step.node.id}: not {step.wait} after {self.timeout:g} s")
            time.sleep(self.poll)


def done(kind: str, st: dict, obs) -> bool:
    """Whether a wait is over, given a probe; reports progress on the way."""
    hub = st.get("status") or {}
    if kind == "online":
        return bool(st.get("healthy")) and hub.get("role", "follower") in ("leader", "follower")
    if kind == "sync":
        sync = hub.get("sync")
        if sync is None:  # a hub without the counters: its lag is all there is
            return hub.get("lag", 0) == 0
        obs.progress("sync", sync.get("done", 0), sync.get("total", 0))
        return sync.get("done", 0) >= sync.get("total", 0)
    if kind == "media":
        media = hub.get("media")
        if media is None:
            return True
        if media.get("starts_in", 0) > 0:
            obs.countdown(int(media["starts_in"]))
            return False
        obs.progress("media", media.get("done", 0), media.get("total", 0))
        return media.get("done", 0) >= media.get("total", 0)
    raise ValueError(kind)


def probe(n: Node) -> dict:
    """The node's status line; {"reachable": False} when SSH or the script fails."""
    try:
        r = subprocess.run(argv(n, status_script(n)), capture_output=True, timeout=20)
        st = json.loads(r.stdout.decode().strip().splitlines()[-1]) if r.returncode == 0 else None
    except (subprocess.TimeoutExpired, json.JSONDecodeError, IndexError):
        st = None
    return {"reachable": False} if st is None else {"reachable": True, **st}


def ping(n: Node) -> float | None:
    """Round trip in ms from here to the node's mesh address, or None."""
    host = "127.0.0.1" if n.ssh == "local" else n.mesh.rsplit(":", 1)[0]
    try:
        r = subprocess.run(["ping", "-c1", "-W1", host], capture_output=True, text=True, timeout=5)
    except (OSError, subprocess.TimeoutExpired):
        return None
    m = re.search(r"time=([0-9.]+)", r.stdout)
    return float(m.group(1)) if m else None


def row(n: Node) -> dict:
    """One line of the node table."""
    st = probe(n)
    hub = st.get("status") or {}
    sync = hub.get("sync") or {}
    return {
        "id": n.id,
        "zone": n.zone,
        "ping": ping(n),
        "reachable": st["reachable"],
        "healthy": st.get("healthy", False),
        "role": hub.get("role", "?"),
        "lag": hub.get("lag", "?"),
        "sync": f"{sync['done']}/{sync['total']}" if "total" in sync else "",
    }


def table(rows: list[dict]) -> str:
    head = ["node", "zone", "ping", "reach", "health", "role", "lag", "sync"]
    lines = [[r["id"], r["zone"], f"{r['ping']:.1f} ms" if r["ping"] is not None else "-",
              "yes" if r["reachable"] else "NO", "ok" if r["healthy"] else "down", str(r["role"]), str(r["lag"]),
              r["sync"]] for r in rows]
    widths = [max(len(x) for x in col) for col in zip(head, *lines)]
    return "\n".join("  ".join(c.ljust(w) for c, w in zip(line, widths)).rstrip() for line in [head, *lines])
