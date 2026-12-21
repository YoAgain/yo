#!/usr/bin/env python3
"""An app from before 1.1 in a group past 20 (core/SPEC.md 3.4): it knows 20 members only, and stays in all the same.

Usage: old-group.py [--members N] [--workdir DIR] [--x25519] OY_BIN NEW_YO_BIN OLD_YO_BIN NODE_TOML

One `oy` on localhost (a one-node mesh; NODE_TOML: Oy's server/tests/fixtures/node.toml) whose groups take 50, the rest of
its limits its defaults. A new CLI's group of 20 with two old ones in it grows to N (default 25) with a third old one added.
Checked: every old one receives every Yo and sends to everyone, each CLI command a fresh process on the saved state (a
restart); after the hub itself restarted too; its refused rename, remove and leave change nothing on either side, and it
still sends and receives after them. Then the same state opened by the new CLI (the update): it sends and receives,
renames, removes and leaves, and the others see it.

Two more old ones are strangers to everyone and invited once the group is past 20: one accepts, one declines. Checked: what
they see, whose Yos arrive, that the no is refused until the update. One line per check; exit 1 on any failure. Nothing
leaves localhost.

--x25519: the old one is from before the ML-KEM OHTTP key (1.0.0-RC46) and is pinned to the hub's X25519 key."""

import argparse
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from copy import copy
from pathlib import Path

from interop import RESULTS, Cli, Keys, check, messages, port, run, wait_http

SIZE = 50


class Hub:
    def __init__(self, oy, node_toml, work):
        self.oy, self.dir, self.keys = oy, work / "oy", Keys(oy, work / "keys")
        self.dir.mkdir()
        run([oy, "ohttp", "new", self.keys.d / "ohttp.key", "1"])
        self.x25519 = copy(self.keys)
        self.x25519.ohttp = run([oy, "ohttp", "public", self.keys.d / "ohttp.key", "1"]).stdout.strip()
        listen = f"127.0.0.1:{port()}"
        self.url = f"http://{listen}"
        (self.dir / "oy.toml").write_text(
            f'listen = "{listen}"\n[mail]\nenabled = true\n[apps.yo]\nlink = true\n'
            f"[apps.yo.limits]\ngroup_size = {SIZE}\naccounts_per_ip_per_day = 1000\n")
        run([oy, "test-keys", self.dir / "yo"], cwd=self.dir)
        for name in ("server.cert", "zk.params"):
            shutil.copyfile(self.keys.d / name, self.dir / "yo" / name)
        pin = run([oy, "operator-key", "new", work / "operator.key"]).stdout.strip()
        text = Path(node_toml).read_text().replace("127.0.0.1:7400", f"127.0.0.1:{port()}")
        (self.dir / "murmur.toml").write_text(text.replace("operator_keys = []", f"operator_keys = {json.dumps([pin])}"))
        self.start({"YO_MURMUR_NEW_MESH": "1"})

    def start(self, more=()):
        # Behind a proxy that names every client's address, a request without one is the server's own: the limits by
        # address do not count (every CLI here has the same one), all others do.
        env = {"PATH": os.environ.get("PATH", "/usr/bin"), "YO_OHTTP_PQ_KEY_FILE": str(self.keys.d / "ohttp-pq.key"),
               "YO_OHTTP_KEY_FILE": str(self.keys.d / "ohttp.key"),
               "YO_BLOB_MIN_FREE_MB": "0", "YO_TRUST_CLOUDFLARE": "1", **dict(more)}
        log = open(self.dir / "oy.log", "a")
        self.proc = subprocess.Popen([str(self.oy), "--config", "oy.toml"], env=env, cwd=self.dir, stdout=log, stderr=log)
        if not wait_http(self.url + "/", 60, self.proc):
            raise SystemExit("oy never served: " + (self.dir / "oy.log").read_text()[-800:])

    def stop(self):
        self.proc.send_signal(signal.SIGTERM)
        self.proc.wait(timeout=60)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--members", type=int, default=25)
    ap.add_argument("--workdir")
    ap.add_argument("--x25519", action="store_true")
    for name in ("oy", "new_yo", "old_yo", "node_toml"):
        ap.add_argument(name)
    args = ap.parse_args()
    work = Path(args.workdir or tempfile.mkdtemp(prefix="yo-old-group-")).resolve()
    work.mkdir(parents=True, exist_ok=True)
    pool = ThreadPoolExecutor(8)
    hub = Hub(Path(args.oy).resolve(), args.node_toml, work)
    try:
        ok = scenario(hub, args, work, pool)
    finally:
        hub.stop()
    failed = [r["check"] for r in RESULTS if not r["ok"]]
    print(json.dumps({"ok": ok and not failed, "checks": len(RESULTS), "failed": failed}))
    if not failed and not args.workdir:
        shutil.rmtree(work)
    sys.exit(bool(failed))


def scenario(hub, args, work, pool):
    cli = lambda label, binary: Cli(label, Path(binary).resolve(), work, hub.keys, hub.url)
    new = [cli(f"new{i:02}", args.new_yo) for i in range(args.members - 5)]
    joined, asked, late = old = [cli(f"old{name}", args.old_yo) for name in ("joined", "asked", "late")]
    for c in old:
        c.keys = hub.x25519 if args.x25519 else hub.keys
    yes, no = invited = [cli(f"old{name}", args.old_yo) for name in ("yes", "no")]
    for c in invited:
        c.keys = hub.x25519 if args.x25519 else hub.keys
    everyone, maker, ids = new + old, new[0], {}

    def signup(c):
        ok, out = c("signup", f"{c.label.upper()}GROUPS", "--human")
        ids[c] = out.get("user") if ok else None

    list(pool.map(signup, everyone + invited))
    if not check(all(ids.get(c) for c in everyone + invited), f"{len(everyone + invited)} accounts"):
        return False
    # Friends of the maker, as a group's members are. `asked` stays a stranger's: it is asked first.
    friends = [c for c in everyone[1:] if c is not asked]
    list(pool.map(lambda c: c("friends", "add", ids[maker]), friends))
    maker.events(1)
    for c in friends:
        maker("friends", "add", ids[c])
    maker.events(1)
    list(pool.map(lambda c: c.events(1), friends))

    def rounds(who, times=2):
        for _ in range(times):
            list(pool.map(lambda c: c.events(1), who))

    def view(c):
        ok, out = c("groups")
        found = [g for g in (out if isinstance(out, list) else [out]) if isinstance(g, dict) and g.get("id") == gid]
        return found[0] if found else {}

    def spread(sender, members, what):
        ok, out = sender("send", f"group:{gid}")
        others = [c for c in members if c is not sender]
        got = {c: 0 for c in others}
        for _ in range(4):
            for c, events in zip(others, pool.map(lambda c: c.events(1), others)):
                got[c] += len(messages(events, ids[sender], None, gid))
            if all(got.values()):
                break
        missing = [c.label for c, n in got.items() if n != 1]
        check(ok and not missing, f"{what}: once at each of the {len(others)} others", f"sent {ok} {out}, not at {missing}")

    def all_send(members, when):
        spread(maker, members, f"{when}: a new one's Yo")
        for c in old:
            spread(c, members, f"{when}: {c.label}'s Yo")

    first = new[:18] + [joined, asked]
    ok, made = maker("groups", "create", "BIG", *[ids[c] for c in first[1:]])
    gid = made.get("group") if ok else None
    if not check(gid, "a group of 20 with two old ones", str(made)):
        return False
    rounds(first)
    list(pool.map(lambda c: c("groups", "accept", gid), first[1:]))
    rounds(first)
    ok, out = maker("groups", "add", gid, *[ids[c] for c in everyone if c not in first])
    check(ok, f"grown to {len(everyone)}, a third old one added", str(out))
    rounds(everyone)
    list(pool.map(lambda c: c("groups", "accept", gid), [c for c in everyone if c not in first]))
    rounds(everyone)
    sizes = {c.label: len(view(c).get("members", [])) for c in everyone}
    check(set(sizes.values()) == {len(everyone)}, "everyone sees everyone", str(sizes))
    all_send(everyone, "past 20")
    hub.stop()
    hub.start()
    all_send(everyone, "the hub restarted")

    for c in old:
        for change in (("rename", gid, "OLDNAME"), ("remove", gid, ids[new[5]]), ("leave", gid)):
            ok, out = c("groups", *change)
            said = str(out.get("error", "")) if isinstance(out, dict) else str(out)
            check(not ok and "20 members at most" in said and out.get("retryable") is False,
                  f"{c.label}: {change[0]} refused, for good", str(out))
    rounds(everyone)
    for c in (*old, maker):
        g = view(c)
        check((len(g.get("members", [])), g.get("name"), g.get("left")) == (len(everyone), "BIG", False),
              f"{c.label}: the group as it was", str(g))
    all_send(everyone, "after the refusals")

    # Strangers to everyone, invited past 20: a request each.
    ok, out = maker("groups", "add", gid, ids[yes], ids[no])
    check(ok, "two more old ones invited, past 20", str(out))
    full = everyone + invited
    rounds(full)

    def stands(c, accepted):
        g = view(c)
        return (g.get("accepted"), g.get("left"), len(g.get("members", []))) == (accepted, False, len(full))

    for c in invited:
        check(stands(c, False), f"{c.label}: sees the request, with all {len(full)}", str(view(c)))
    ok, out = yes("groups", "accept", gid)
    check(ok and stands(yes, True), "its yes is taken", str(out))
    ok, out = no("groups", "leave", gid)
    check(not ok and "20 members at most" in str(out) and stands(no, False),
          "its no is refused, for good: the request stays", str(out))
    rounds(full)
    spread(maker, full, "a new one's Yo to the invited too")
    spread(yes, full, "the one that accepted sends")
    spread(yes, full, "the one that accepted sends again")

    for c in old:
        c.binary, c.keys = maker.binary, maker.keys
    all_send(everyone, "updated, the same state")
    ok, out = joined("groups", "rename", gid, "RENAMED")
    check(ok, "updated: renames", str(out))
    ok, out = asked("groups", "remove", gid, ids[new[5]])
    check(ok, "updated: removes", str(out))
    ok, out = late("groups", "leave", gid)
    check(ok, "updated: leaves", str(out))
    for c in invited:
        c.binary, c.keys = maker.binary, maker.keys
    rounds(invited)
    ok, out = no("groups", "leave", gid)
    check(ok, "updated: its no is taken", str(out))
    rest = [c for c in full if c not in (new[5], late, no)]
    rounds(rest)
    spread(maker, rest, "after it")
    spread(yes, rest, "after it, the one that accepted")
    rounds(full)
    for c in (new[5], late, no):
        check(view(c).get("left", True), f"{c.label}: out")
    seen = {c.label: (len(view(c).get("members", [])), view(c).get("name")) for c in rest}
    check(set(seen.values()) == {(len(rest), "RENAMED")}, "the others see it", str(seen))
    return True


if __name__ == "__main__":
    main()
