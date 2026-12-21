#!/usr/bin/env python3
"""Interop: Yo main's CLI (OLD) and this branch's CLI (NEW) on one local Oy server, both directions.

Usage: interop.py [--mesh] [--workdir DIR] OY_BIN NEW_YO_BIN OLD_YO_BIN [MURMUR_TOML]

One `oy` on localhost (standalone SQLite; with --mesh a one-node Murmur mesh from Oy's server/murmur.toml), keys made
by oy's own tools and pinned in both CLIs (trust root, zk params, ML-KEM-1024 OHTTP key config). For old->new and
new->old: register, add friend, Yo, photo (the server's blob: byte for byte the sealed one the Yo names, and it opens to
the photo sent; a second one fetched and acknowledged by the receiving CLI), group create + group Yo, recovery-key sign-in on a fresh device with the other CLI (backup
restore) and a Yo from the restored device. One line per check, a JSON summary last; exit 1 on any failure.
Nothing leaves localhost."""

import argparse
import atexit
import base64
import hashlib
import json
import os
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path

RESULTS = []


def check(ok, what, detail=""):
    RESULTS.append({"check": what, "ok": bool(ok), **({"detail": detail} if detail and not ok else {})})
    print(f"{'ok  ' if ok else 'FAIL'} {what}{'' if ok or not detail else ': ' + detail}", flush=True)
    return bool(ok)


def port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def run(cmd, env=None, cwd=None, input=None):
    r = subprocess.run([str(c) for c in cmd], env=env, cwd=cwd, capture_output=True, text=True, input=input)
    if r.returncode != 0:
        raise SystemExit(f"command failed ({r.returncode}): {cmd}\n{r.stdout}\n{r.stderr}")
    return r


def wait_http(url, timeout=60, proc=None):
    end = time.time() + timeout
    while time.time() < end and (proc is None or proc.poll() is None):
        try:
            urllib.request.urlopen(url, timeout=2).read()
            return True
        except urllib.error.HTTPError:
            return True
        except Exception:
            time.sleep(0.2)
    return False


# A 1x1 baseline JPEG without metadata (what `send --photo` takes as it is).
JPEG = bytes.fromhex(
    "ffd8ffdb004300080606070605080707070909080a0c140d0c0b0b0c1912130f141d1a1f1e1d1a1c1c20242e2720222c231c1c2837"
    "292c30313434341f27393d38323c2e333432ffc0000b080001000101011100ffc4001f000001050101010101010000000000000000"
    "0102030405060708090a0bffc400b5100002010303020403050504040000017d01020300041105122131410613516107227114328191"
    "a1082342b1c11552d1f02433627282090a161718191a25262728292a3435363738393a434445464748494a535455565758595a6364"
    "65666768696a737475767778797a838485868788898a92939495969798999aa2a3a4a5a6a7a8a9aab2b3b4b5b6b7b8b9bac2c3c4c5"
    "c6c7c8c9cad2d3d4d5d6d7d8d9dae1e2e3e4e5e6e7e8e9eaf1f2f3f4f5f6f7f8f9faffda0008010100003f00fbd3ffd9")


# ---- ChaCha20-Poly1305 (RFC 8439), to open a photo's blob as the receiving app does (oyip::seal::media) ----

def _rotl(v, c):
    return ((v << c) & 0xFFFFFFFF) | (v >> (32 - c))


def _chacha_block(key, counter, nonce):
    s = [0x61707865, 0x3320646E, 0x79622D32, 0x6B206574, *struct.unpack("<8L", key), counter,
         *struct.unpack("<3L", nonce)]
    x = list(s)

    def qr(a, b, c, d):
        x[a] = (x[a] + x[b]) & 0xFFFFFFFF; x[d] = _rotl(x[d] ^ x[a], 16)
        x[c] = (x[c] + x[d]) & 0xFFFFFFFF; x[b] = _rotl(x[b] ^ x[c], 12)
        x[a] = (x[a] + x[b]) & 0xFFFFFFFF; x[d] = _rotl(x[d] ^ x[a], 8)
        x[c] = (x[c] + x[d]) & 0xFFFFFFFF; x[b] = _rotl(x[b] ^ x[c], 7)

    for _ in range(10):
        qr(0, 4, 8, 12); qr(1, 5, 9, 13); qr(2, 6, 10, 14); qr(3, 7, 11, 15)
        qr(0, 5, 10, 15); qr(1, 6, 11, 12); qr(2, 7, 8, 13); qr(3, 4, 9, 14)
    return struct.pack("<16L", *((a + b) & 0xFFFFFFFF for a, b in zip(x, s)))


def _poly1305(key, msg):
    r = int.from_bytes(key[:16], "little") & 0x0FFFFFFC0FFFFFFC0FFFFFFC0FFFFFFF
    s = int.from_bytes(key[16:], "little")
    p, acc = (1 << 130) - 5, 0
    for i in range(0, len(msg), 16):
        acc = (acc + int.from_bytes(msg[i:i + 16] + b"\x01", "little")) * r % p
    return ((acc + s) % (1 << 128)).to_bytes(16, "little")


def chacha20poly1305_open(key, nonce, sealed):
    ct, tag = sealed[:-16], sealed[-16:]
    pad = lambda b: b + b"\x00" * (-len(b) % 16)
    mac = _poly1305(_chacha_block(key, 0, nonce)[:32], pad(ct) + struct.pack("<QQ", 0, len(ct)))
    if mac != tag:
        return None
    out = bytearray()
    for i in range(0, len(ct), 64):
        out += bytes(a ^ b for a, b in zip(ct[i:i + 64], _chacha_block(key, 1 + i // 64, nonce)))
    return bytes(out)


def unb64(text):
    return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))


def media_ref(ref):
    """`send --media`'s reference (apps/cli/src/commands.rs media_ref): kind, duration, id, key, sha256, size, w, h."""
    b = unb64(ref)
    if len(b) != 93:
        return None
    return {"kind": b[0], "id": b[5:21], "key": b[21:53], "sha256": b[53:85],
            "size": struct.unpack("<L", b[85:89])[0]}


# ---- the server and the CLIs ----

class Keys:
    """A server's keys, made by oy's own tools; the public halves pinned in every CLI."""

    def __init__(self, oy, d):
        self.d = d
        d.mkdir(parents=True)
        tool = lambda *a: run([oy, *a], cwd=d).stdout.strip()
        self.root = tool("trust-root", "new", "root.key")
        tool("trust-root", "server", "root.key", "1", "server.cert")
        self.zk = tool("zk", "new", "zk.params")
        tool("ohttp", "new", "ohttp-pq.key", "3")
        self.ohttp = tool("ohttp", "public", "ohttp-pq.key", "3", "--mlkem1024")

    def server_env(self):
        return {"YO_SERVER_CERT_FILE": str(self.d / "server.cert"), "YO_ZK_PARAMS_FILE": str(self.d / "zk.params"),
                "YO_OHTTP_PQ_KEY_FILE": str(self.d / "ohttp-pq.key"),
                "YO_LIMITS": "unlimited", "PATH": os.environ.get("PATH", "/usr/bin")}


class Cli:
    """One CLI binary on one device directory, pinned to the server's keys, JSON out."""

    def __init__(self, label, binary, work, keys, url):
        self.label, self.binary, self.keys, self.url = label, binary, keys, url
        self.state = work / "devices" / label
        self.home = work / "home" / label
        self.home.mkdir(parents=True)

    def env(self):
        return {"YO_STATE": str(self.state), "YO_HUB": self.url, "YO_TRUST_ROOTS": self.keys.root,
                "YO_ZK_PARAMS": self.keys.zk, "YO_OHTTP_KEYS": self.keys.ohttp, "YO_JSON": "1", "NO_COLOR": "1", "HOME": str(self.home), "PATH": os.environ.get("PATH", "/usr/bin")}

    def __call__(self, *args, input=None):
        """(ok, parsed output): one JSON value, or a list of them for several lines."""
        r = subprocess.run([str(self.binary), *map(str, args)], env=self.env(), capture_output=True, text=True,
                           input=input, timeout=120)
        out = r.stdout.strip() or r.stderr.strip()
        try:
            value = json.loads(out) if out and "\n" not in out else [json.loads(l) for l in out.splitlines() if l]
        except json.JSONDecodeError:
            value = out
        if r.returncode != 0:
            print(f"     ({self.label}: yo {' '.join(map(str, args))} -> {r.returncode}: {out[:300]})", flush=True)
        return r.returncode == 0, value

    def events(self, wait=5, *args):
        ok, value = self("sync", "--wait", wait, *args)
        if not ok:
            return []
        if isinstance(value, dict):
            value = value.get("events", [value])
        return [e for e in value if isinstance(e, dict)] if isinstance(value, list) else []


def messages(events, sender, content=None, group=None):
    return [e for e in events if e.get("type") == "message" and e.get("from") == sender
            and (content is None or e.get("content") == content) and (group is None or e.get("group") == group)]


def start_server(oy, keys, work, mesh, murmur_toml):
    d = work / "oy"
    d.mkdir()
    http_port = port()
    env = {**keys.server_env(), "YO_LISTEN": f"127.0.0.1:{http_port}", "YO_DB": str(d / "oy.sqlite"),
           "YO_BLOB_DIR": str(d / "blobs"), "YO_ADMIN_TOKEN": "interop-admin"}
    if mesh:
        template = Path(murmur_toml).read_text()
        tables = template[template.index("[tables."):]
        pin = run([oy, "operator-key", "new", str(work / "operator.key")]).stdout.strip()
        (d / "murmur.toml").write_text(
            f'[node]\nid = "hub-1"\nzone = "hub-1"\nlisten = "127.0.0.1:{port()}"\ndata_dir = "data"\n'
            f'key = "node.key"\n\n[cluster]\nmesh = "interop"\noperator_keys = {json.dumps([pin])}\nvoters = 1\n'
            f'seeds = []\n\n{tables}')
        env.update({"MURMUR_CONFIG": str(d / "murmur.toml"), "YO_MURMUR_NEW_MESH": "1"})
    log = open(work / "oy.log", "w")
    proc = subprocess.Popen([str(oy)], env=env, cwd=d, stdout=log, stderr=log)
    atexit.register(lambda: proc.poll() is None and proc.kill())
    return proc, f"http://127.0.0.1:{http_port}"


def stored(work):
    """The server's blobs, by file."""
    return {p: p.read_bytes() for p in (work / "oy" / "blobs").rglob("*") if p.is_file()}


def direction(tag, a_cli, b_cli, keys, work, url, run_id):
    """`a` (one CLI) to `b` (the other): friends, Yo, photo, group, and a's account restored on b's CLI."""
    print(f"== {tag}", flush=True)
    A = Cli(f"{tag}-sender", a_cli[1], work, keys, url)
    B = Cli(f"{tag}-receiver", b_cli[1], work, keys, url)
    C = Cli(f"{tag}-third", a_cli[1], work, keys, url)
    # 12 to 16 characters (a human's name, no bot): e.g. OnSender12345 for old->new.
    names = {c: f"{tag[0].upper()}{tag[4]}{c.label.split('-')[-1].title()}{run_id}" for c in (A, B, C)}
    ids = {}
    for c in (A, B, C):
        ok, out = c("signup", names[c], "--human")
        ids[c] = out.get("user") if ok and isinstance(out, dict) else None
        cli = a_cli[0] if c is not B else b_cli[0]
        check(ok and ids[c], f"{tag}: register with the {cli} CLI ({names[c]})", str(out)[:200])
    if not all(ids.values()):
        return
    ok1, _ = A("friends", "add", names[B])
    ok2, _ = B("friends", "add", names[A])
    ok3, _ = C("friends", "add", names[B])
    ok4, _ = B("friends", "add", names[C])
    check(ok1 and ok2 and ok3 and ok4, f"{tag}: add friend (each side)")
    B.events(1)

    ok, _ = A("send", names[B])
    got = messages(B.events(), ids[A], "yo")
    check(ok and got, f"{tag}: Yo arrives", f"sent {ok}, got {got}")

    photo = work / "photo.jpg"
    photo.write_bytes(JPEG)
    ok, _ = A("send", names[B], "--photo", photo)
    got = messages(B.events(), ids[A], "photo")
    ref = media_ref(((got[0].get("media") or {}).get("ref") or "")) if got else None
    check(ok and got and ref, f"{tag}: photo arrives (with its media reference)", f"sent {ok}, got {got}")
    if ref:
        # The server gives a blob only by a ticket asked for inside OHTTP: looked at on its disk instead.
        body = next((b for b in stored(work).values() if hashlib.sha256(b).digest() == ref["sha256"]), b"")
        check(len(body) == ref["size"], f"{tag}: the server's blob is byte for byte the one the Yo names ({len(body)} "
              "bytes)", f"{len(body)} bytes, want {ref['size']}")
        plain = chacha20poly1305_open(ref["key"], b"\x00" * 12, body) if body else None
        check(plain == JPEG, f"{tag}: the blob opens to the photo sent, byte for byte",
              f"opened {plain is not None}, {len(plain or b'')} bytes vs {len(JPEG)}")
        before = set(stored(work))
        ok, _ = A("send", names[B], "--photo", photo)
        new = set(stored(work)) - before
        got = messages(B.events(5, "--drain-media"), ids[A], "photo")
        check(ok and got and new and not new & set(stored(work)),
              f"{tag}: a photo's blob fetched and acknowledged by the {b_cli[0]} CLI (gone from the server)",
              f"sent {ok}, got {got}, stored {new}")

    ok, group = A("groups", "create", f"Interop {tag}", names[B], names[C])
    gid = (group.get("id") or group.get("group")) if ok and isinstance(group, dict) else None
    check(gid, f"{tag}: group created", str(group)[:200])
    if gid:
        for member in (B, C):
            member.events(1)
            member("groups", "accept", gid)
        A.events(1)
        ok, _ = A("send", f"group:{gid}")
        got_b = messages(B.events(), ids[A], "yo", gid)
        got_c = messages(C.events(), ids[A], "yo", gid)
        check(ok and got_b and got_c, f"{tag}: group Yo arrives at both members",
              f"sent {ok}, {b_cli[0]} {len(got_b)}, {a_cli[0]} {len(got_c)}")

    ok, recovery = A("recovery", "show")
    key = recovery.get("recovery_key") if ok and isinstance(recovery, dict) else None
    check(key, f"{tag}: recovery key shown ({a_cli[0]} CLI)", str(recovery)[:200])
    if key:
        R = Cli(f"{tag}-restored", b_cli[1], work, keys, url)
        ok, out = R("signin", "--recovery-key", key, input=key + "\n")
        restored = ok and isinstance(out, dict) and (out.get("user") == ids[A] or out.get("username") == names[A])
        check(restored, f"{tag}: {a_cli[0]} account signed in by recovery key on a fresh {b_cli[0]} device",
              str(out)[:300])
        if restored:
            ok, _ = R("send", names[B])
            got = messages(B.events(), ids[A], "yo")
            check(ok and got, f"{tag}: Yo from the restored device arrives", f"sent {ok}, got {got}")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--mesh", action="store_true", help="oy on a one-node Murmur mesh (needs MURMUR_TOML)")
    ap.add_argument("--workdir", help="keep everything here (default: a new temporary directory, removed after a "
                    "pass; with --mesh keep the path short: the node's unix socket must fit SUN_LEN)")
    ap.add_argument("oy")
    ap.add_argument("new_yo")
    ap.add_argument("old_yo")
    ap.add_argument("murmur_toml", nargs="?")
    args = ap.parse_args()
    if args.mesh and not args.murmur_toml:
        ap.error("--mesh needs MURMUR_TOML (Oy's server/murmur.toml)")
    for b in (args.oy, args.new_yo, args.old_yo):
        if not os.access(b, os.X_OK):
            ap.error(f"not an executable: {b}")
    work = Path(args.workdir) if args.workdir else Path(tempfile.mkdtemp(prefix="yo-interop-"))
    if work.exists() and args.workdir:
        shutil.rmtree(work)
    work.mkdir(parents=True, exist_ok=True)
    keys = Keys(args.oy, work / "keys")
    proc, url = start_server(args.oy, keys, work, args.mesh, args.murmur_toml)
    if not check(wait_http(url + "/", 120, proc), f"oy serves at {url} ({'mesh' if args.mesh else 'standalone'})",
                 (work / "oy.log").read_text()[-500:]):
        finish(work, args, url)
    run_id = f"{int(time.time()) % 100000:05d}"
    new, old = ("new", Path(args.new_yo)), ("old", Path(args.old_yo))
    for tag, a, b in (("old-new", old, new), ("new-old", new, old)):
        try:
            direction(tag, a, b, keys, work, url, run_id)
        except subprocess.TimeoutExpired as e:
            check(False, f"{tag}: a CLI command finished", str(e))
    proc.send_signal(signal.SIGTERM)
    try:
        proc.wait(timeout=30)
    except subprocess.TimeoutExpired:
        proc.kill()
    finish(work, args, url)


def finish(work, args, url):
    failed = [r["check"] for r in RESULTS if not r["ok"]]
    print(json.dumps({"ok": not failed, "checks": len(RESULTS), "passed": len(RESULTS) - len(failed),
                      "failed": failed, "server": url, "mode": "mesh" if args.mesh else "standalone",
                      "oy": str(args.oy), "new": str(args.new_yo), "old": str(args.old_yo), "workdir": str(work)}),
          flush=True)
    if not args.workdir and not failed:
        shutil.rmtree(work, ignore_errors=True)
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
