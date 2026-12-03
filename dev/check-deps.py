#!/usr/bin/env python3
"""What may not be committed (CI, test.yml): python3 -I dev/check-deps.py

1. No `[patch]` in a Cargo.toml or in .cargo/config.toml: dev/oy-local.sh is for local work and writes an ignored file.
2. Oy, as Cargo.lock has it, is a commit a tag of github.com/chriopter/Oy names (needs the network).

Standard library only.
"""

import re
import subprocess
import sys
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
OY = "https://github.com/chriopter/Oy"


def tracked(*patterns):
    out = subprocess.run(["git", "-C", str(ROOT), "ls-files", "-z", *patterns], capture_output=True, check=True)
    return [ROOT / name.decode() for name in out.stdout.split(b"\0") if name]


def locked(lock):
    """{crate: commit or None} for Oy's crates in a Cargo.lock; None: not from Oy's git (a path)."""
    found = {}
    for package in tomllib.loads(lock.read_text()).get("package", []):
        if package["name"] in ("oyip", "oy-client", "oy-hub"):
            source = package.get("source", "")
            match = re.fullmatch(rf"git\+{re.escape(OY)}(?:\.git)?(?:\?[^#]*)?#([0-9a-f]{{40}})", source)
            found[package["name"]] = match.group(1) if match else None
    return found


def main():
    errors = []
    for manifest in tracked("Cargo.toml", "*/Cargo.toml", ".cargo/config.toml"):
        if "patch" in tomllib.loads(manifest.read_text()):
            errors.append(f"{manifest.relative_to(ROOT)}: a [patch] table is committed")

    commits = {}
    for lock in tracked("Cargo.lock", "*/Cargo.lock"):
        name = lock.relative_to(ROOT)
        crates = locked(lock)
        if name == Path("Cargo.lock") and not crates:
            errors.append(f"{name}: no Oy crate in it")
        for crate, commit in crates.items():
            if commit is None:
                errors.append(f"{name}: {crate} is not locked to a commit of {OY}")
            else:
                commits.setdefault(commit, []).append(f"{name}: {crate}")

    if commits:
        out = subprocess.run(["git", "ls-remote", "--tags", OY], capture_output=True, text=True, check=True).stdout
        tagged = {line.split("\t")[0] for line in out.splitlines()}
        for commit, where in commits.items():
            if commit not in tagged:
                errors.append(f"Oy {commit[:10]} is no tagged commit ({', '.join(where)})")

    for error in errors:
        print(f"::error::{error}")
    if errors:
        sys.exit(1)
    print(f"no [patch]; Oy at {', '.join(c[:10] for c in commits)}, tagged")


if __name__ == "__main__":
    main()
