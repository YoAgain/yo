#!/usr/bin/env bash
# dev/apple_notes.py on made-up apps: a good one passes, also with PNGs as Xcode writes them (a CgBI chunk before IHDR)
# and with ~iphone ones; what App Store Connect would mail about is named and stops the run.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
python3 -I - "${APPLE_NOTES:-$here/../dev/apple_notes.py}" <<'EOF'
import pathlib, plistlib, shutil, struct, subprocess, sys, tempfile, zlib

INTENTS = ["INSendMessageIntent", "INSearchForMessagesIntent"]


def png(size, cgbi=False):
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    return (b"\x89PNG\r\n\x1a\n" + (chunk(b"CgBI", b"\x50\x00\x20\x02") if cgbi else b"")
            + chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0)) + chunk(b"IEND", b""))


def app(at, cgbi=False, iphone=""):
    shutil.rmtree(at, ignore_errors=True)
    (at / "de.lproj").mkdir(parents=True)
    icons = lambda *files: {"CFBundleAlternateIcons": {"Plain": {"CFBundleIconFiles": list(files)}}}
    (at / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleName": "Yo", "CFBundleDevelopmentRegion": "en", "CFBundleLocalizations": ["en", "de"],
        "INIntentsSupported": INTENTS, "CFBundleIcons": icons("Plain"),
        "CFBundleIcons~ipad": icons("Plain-76x76", "Plain-83.5x83.5")}))
    for name, size in ((f"Plain@2x{iphone}", 120), (f"Plain@3x{iphone}", 180), ("Plain-76x76@2x~ipad", 152),
                       ("Plain-83.5x83.5@2x~ipad", 167)):
        (at / f"{name}.png").write_bytes(png(size, cgbi))
    phrases(at / "de.lproj", INTENTS)


def phrases(folder, intents):
    folder.mkdir(exist_ok=True)
    (folder / "AppIntentVocabulary.plist").write_bytes(plistlib.dumps(
        {"IntentPhrases": [{"IntentName": i, "IntentExamples": ["Lies meine Nachrichten in Yo vor"]} for i in intents]}))


failed = 0
with tempfile.TemporaryDirectory() as tmp:
    at = pathlib.Path(tmp) / "Yo.app"

    def check(what, *expected):
        global failed
        run = subprocess.run([sys.executable, "-I", sys.argv[1], str(at)], capture_output=True, text=True)
        said = [line for line in run.stdout.splitlines() if line.startswith("::error::")]
        ok = (run.returncode == (1 if expected else 0) and not run.stderr and len(said) == len(expected)
              and all(e in s for e, s in zip(expected, said)))
        print("ok  " if ok else "FAIL", what)
        if not ok:
            failed += 1
            print("    ", *(said or ["no notes"]), *run.stderr.splitlines()[-1:], sep="\n     ")

    app(at)
    check("a good app")
    app(at, cgbi=True)
    check("PNGs as Xcode writes them (CgBI)")
    app(at, iphone="~iphone")
    check("the iPhone's PNGs as ~iphone")
    app(at, iphone="~ipad")
    check("~ipad PNGs are none for the iPhone", "no 120x120 PNG for the iPhone", "no 180x180 PNG for the iPhone")
    app(at)
    (at / "Plain-76x76@2x~ipad.png").unlink()
    (at / "Plain-83.5x83.5@2x~ipad.png").write_bytes(png(167)[:20])
    check("an iPad PNG missing, one cut off", "no 152x152 PNG for the iPad", "no 167x167 PNG for the iPad")
    app(at)
    phrases(at / "de.lproj", INTENTS[:1])
    check("an intent without a phrase", f'no example phrase for {INTENTS[1]} in "de"')
    app(at)
    (at / "fr.lproj").mkdir()
    check("a new language without phrases", *(f'no example phrase for {i} in "fr"' for i in INTENTS))
    app(at)
    phrases(at, INTENTS)
    check("phrases at the root hide the German ones", "at the root hides")
sys.exit(1 if failed else 0)
EOF
