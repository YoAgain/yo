#!/usr/bin/env python3
"""The pins Dependabot cannot follow, against their upstream: python3 -I dev/watch-pins.py [--apply]

Prints one line per pin: `ok`, `auto` (behind; --apply rewrites it) or `manual` (behind, with what keeps it from a
mechanical bump). Run weekly by .github/workflows/watch-pins.yml: one pull request "Pins behind upstream" with the
`auto` bumps and this report as its body. Every pin lives outside .github/workflows (a workflow's GITHUB_TOKEN may not
change workflow files): the workflows' tools in .github/pins.env. The table in AGENTS.md (Dependencies) lists every
pin and its watcher. Standard library only.
"""

import functools
import json
import os
import re
import subprocess
import sys
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
UA = {"User-Agent": "yo-watch-pins (github.com/YoAgain/yo)"}
OY = "https://github.com/chriopter/Oy"
SEMVER_TAG = re.compile(r"v(\d+)\.(\d+)\.(\d+)")


@functools.cache
def get(url):
    headers = dict(UA)
    if url.startswith("https://api.github.com/") and os.environ.get("GH_TOKEN"):
        headers["Authorization"] = f"Bearer {os.environ['GH_TOKEN']}"  # the runner's shared address is rate-limited
    with urllib.request.urlopen(urllib.request.Request(url, headers=headers), timeout=60) as r:
        return r.read().decode()


def remote(url, *refs):
    out = subprocess.run(["git", "ls-remote", url, *refs], capture_output=True, text=True, check=True).stdout
    return [line.split("\t") for line in out.splitlines()]


@functools.cache
def newest_tag(url):
    tags = [ref.removeprefix("refs/tags/") for _, ref in remote(url, "refs/tags/v*")]
    tags = [t for t in tags if SEMVER_TAG.fullmatch(t)]
    return max(tags, key=lambda t: tuple(map(int, SEMVER_TAG.fullmatch(t).groups())))


def head(url, branch="main"):
    return remote(url, f"refs/heads/{branch}")[0][0]


def oy_libsignal():
    """libsignal follows Oy: the tag Oy's newest release builds with, so Yo links one libsignal."""
    toml = get(f"https://raw.githubusercontent.com/chriopter/Oy/{newest_tag(OY)}/Cargo.toml")
    return re.search(r'git = "https://github.com/signalapp/libsignal", tag = "(v[0-9.]+)"', toml).group(1)


@functools.cache
def rust_stable():
    return re.search(r'\[pkg\.rustc\]\nversion = "([0-9.]+) ', get("https://static.rust-lang.org/dist/channel-rust-stable.toml")).group(1)


def rust_nightly():
    return "nightly-" + re.search(r'^date = "([0-9-]+)"', get("https://static.rust-lang.org/dist/channel-rust-nightly.toml"), re.M).group(1)


def crate(name):
    return json.loads(get(f"https://crates.io/api/v1/crates/{name}"))["crate"]["max_stable_version"]


@functools.cache
def android_repo():
    return get("https://dl.google.com/android/repository/repository2-3.xml")


def android(prefix):
    """The newest stable package `prefix<version>` of Google's SDK repository (channel 0, no previews)."""
    found = []
    for path, body in re.findall(r'<remotePackage path="([^"]+)">(.*?)</remotePackage>', android_repo(), re.S):
        version = path.removeprefix(prefix)
        if path.startswith(prefix) and re.fullmatch(r"[0-9.]+", version) and 'ref="channel-0"' in body:
            found.append(version)
    return max(found, key=lambda v: tuple(map(int, v.split("."))))


def cmdline_tools():
    newest = android("cmdline-tools;")
    body = re.search(rf'<remotePackage path="cmdline-tools;{re.escape(newest)}">(.*?)</remotePackage>', android_repo(), re.S).group(1)
    return re.search(r"commandlinetools-linux-(\d+)_latest\.zip", body).group(1)


def temurin(major):
    data = json.loads(get(f"https://api.adoptium.net/v3/assets/latest/{major}/hotspot?architecture=x64&image_type=jdk&os=linux"))
    return data[0]["release_name"]


def github_release(repo, prefix=""):
    releases = json.loads(get(f"https://api.github.com/repos/{repo}/releases?per_page=50"))
    tags = [r["tag_name"] for r in releases if not r["prerelease"] and not r["draft"] and r["tag_name"].startswith(prefix)]
    return tags[0].removeprefix(prefix)


def zig():
    """Zig's newest release (its download index; GitHub has tags only)."""
    versions = [v for v in json.loads(get("https://ziglang.org/download/index.json")) if re.fullmatch(r"\d+\.\d+\.\d+", v)]
    return max(versions, key=lambda v: tuple(map(int, v.split("."))))


def xcode():
    """The newest Xcode of GitHub's xcode-27 runner image (its table: version, build, path; betas left out)."""
    readme = get("https://raw.githubusercontent.com/actions/runner-images/main/images/macos/xcode-27-arm64-Readme.md")
    versions = re.findall(r"^\| ([0-9.]+)(?: \(default\))? +\| \w+ +\| /Applications/Xcode", readme, re.M)
    return max(versions, key=lambda v: tuple(map(int, v.split("."))))


TOOLCHAIN = 'channel = "([0-9.]+)"'
BOOTSTRAP = "apps/android/dev/bootstrap.sh"
PINS_ENV = ".github/pins.env"
CHECKSUM = "its sha256 in the same file"
# (name, file, regex whose group 1 is the pinned value, newest(), None = bumped by --apply, else why a person bumps it)
PINS = [
    ("Oy", "Cargo.toml", r'git = "https://github.com/chriopter/Oy", tag = "(v[0-9.]+)"', lambda: newest_tag(OY), None),
    ("libsignal (Oy's)", "Cargo.toml", r'git = "https://github.com/signalapp/libsignal", tag = "(v[0-9.]+)"', oy_libsignal, None),
    ("Rust", "rust-toolchain.toml", TOOLCHAIN, rust_stable, None),
    ("Rust image", "dev/Dockerfile", r"FROM rust:([0-9.]+)-slim", rust_stable, None),
    ("Rust image", "dev/Dockerfile.fuzz", r"FROM yo-rust:([0-9.]+)", rust_stable, None),
    ("Rust image", "dev/cargo", r"image=yo-rust:([0-9.]+)", rust_stable, None),
    ("Rust nightly (fuzz)", PINS_ENV, r"^RUST_NIGHTLY=(nightly-[0-9-]+)$", rust_nightly, None),
    ("Rust nightly (fuzz)", "dev/Dockerfile.fuzz", r"toolchain install (nightly-[0-9-]+)", rust_nightly, None),
    ("Rust nightly (fuzz)", "dev/fuzz", r"cargo \+(nightly-[0-9-]+)", rust_nightly, None),
    ("cargo-fuzz", PINS_ENV, r"^CARGO_FUZZ_VERSION=([0-9.]+)$", lambda: crate("cargo-fuzz"), None),
    ("cargo-fuzz", "dev/Dockerfile.fuzz", r"cargo-fuzz --version ([0-9.]+)", lambda: crate("cargo-fuzz"), None),
    ("cargo-ndk", BOOTSTRAP, r"cargo-ndk --version ([0-9.]+)", lambda: crate("cargo-ndk"), None),
    ("Android NDK", BOOTSTRAP, r"'ndk;([0-9.]+)'", lambda: android("ndk;"), None),
    ("Android build-tools", BOOTSTRAP, r"'build-tools;([0-9.]+)'", lambda: android("build-tools;"), "also in android.yml"),
    ("Android platform", BOOTSTRAP, r"'platforms;android-([0-9.]+)'", lambda: android("platforms;android-"), None),
    ("Android command-line tools", BOOTSTRAP, r"commandlinetools-linux-(\d+)_latest", cmdline_tools, CHECKSUM),
    ("JDK (Temurin 25 LTS)", BOOTSTRAP, r"^jdk=(jdk-25[0-9.+]+)$", lambda: temurin(25), CHECKSUM),
    ("Xcode (xcode-27 image, newest)", PINS_ENV, r"^XCODE_VERSION=([0-9.]+)$", xcode, None),
    ("xtool", PINS_ENV, r"^XTOOL_VERSION=([0-9.]+)$", lambda: github_release("xtool-org/xtool"), None),
    ("apple-codesign", PINS_ENV, r"^APPLE_CODESIGN_VERSION=([0-9.]+)$",
     lambda: github_release("indygreg/apple-platform-rs", "apple-codesign/"), None),
    ("zig (CLI, musl)", PINS_ENV, r"^ZIG_VERSION=([0-9.]+)$", zig, None),
    ("cargo-zigbuild (CLI)", PINS_ENV, r"^CARGO_ZIGBUILD_VERSION=([0-9.]+)$", lambda: crate("cargo-zigbuild"), None),
    ("omarchy-apple-dev", PINS_ENV, r"^OAD_COMMIT=([0-9a-f]{40})$",
     lambda: head("https://github.com/joshuaswarren/omarchy-apple-dev"), None),
]


def main():
    apply = "--apply" in sys.argv
    for name, file, pattern, newest, held in PINS:
        path = ROOT / file
        text = path.read_text()
        pinned = set(re.findall(pattern, text, re.M))
        if len(pinned) != 1:
            sys.exit(f"watch-pins: {name}: expected one pinned value in {file}, found {sorted(pinned)}")
        old = pinned.pop()
        try:
            new = newest()
        except Exception as e:  # one upstream down: say so, check the rest
            print(f"manual {name} {old} -> ? ({file}: upstream not read: {e})")
            continue
        if old == new:
            print(f"ok {name} {old}")
            continue
        if held:
            print(f"manual {name} {old} -> {new} ({file}: {held})")
            continue
        print(f"auto {name} {old} -> {new} ({file})")
        if apply:
            path.write_text(re.sub(pattern, lambda m: m.group(0).replace(old, new), text, flags=re.M))


if __name__ == "__main__":
    main()
