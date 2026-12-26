#!/usr/bin/env python3
"""settings_shots.py DRIVE_DIR UDID OUT [CODE ...] | --check OUT [CODE ...]: every Settings page in each of Settings' languages (#39), on a
Simulator with Yo Dev signed in and the driver running (dev/sim.sh drive NAME DRIVE_DIR). Each page is opened anew
from the list (the language from the launch arguments, as Look › Language keeps it), photographed into
OUT/<page>-<code>.png, and its texts measured (the driver's `fit`): a text on one line in English that takes more
lines in another language, or needs more width than it has, is reported, and the run fails (English: this run's, else
OUT/<page>-en.json from an earlier one). The smallest iPhone
(iPhone SE, 375 pt) shows it first. YO_SHOTS_ENV passes the app's environment (K:V,K2:V2), e.g. the hub; YO_SHOTS_PAGES=look,status only those pages."""

from __future__ import annotations  # the Mac's python3 (3.9)

import json
import os
import pathlib
import shutil
import subprocess
import sys
import time

HERE = pathlib.Path(__file__).resolve().parent
OPEN = ["Settings"]  # the list's settings button (its label; the list stays English)
# A step: "#ID" taps the element with that accessibility identifier, "^" scrolls the page up (rows below the fold of
# the small iPhone), a word the button with that label.
ACCOUNT = OPEN + ["#settings.account"]
SECURITY = ACCOUNT + ["#account.security"]
ABOUT = OPEN + ["#settings.about"]
STATUS = ABOUT + ["#help.status"]
DEVICES = OPEN + ["#settings.devices"]
LOOK = OPEN + ["#settings.look"]
PAGES = {
    "settings": OPEN,
    "look": LOOK,
    "language": LOOK + ["#look.language"],
    "devices": DEVICES,
    "services": OPEN + ["#settings.services"],
    "add-device": DEVICES + ["#devices.add"],
    "account": ACCOUNT,
    "security": SECURITY,
    "recovery-help": SECURITY + ["#security.howRecoveryWorks"],
    "recovery-key": SECURITY + ["#security.recoveryKey"],
    "passkeys": SECURITY + ["#security.passkeys"],
    "contacts": ACCOUNT + ["#account.contacts"],
    "blocked": ACCOUNT + ["#account.blocked"],
    "sign-out": ACCOUNT + ["#account.signOut"],
    "delete": ACCOUNT + ["#account.delete"],
    "about": ABOUT,
    "status": STATUS,
    "identity": STATUS + ["^", "^", "#status.identity"],
    "legal": ABOUT + ["^", "#about.licenses"],
    "feedback": ABOUT + ["^", "#about.feedback"],
}


def drive(d: str, *args: str, timeout: int = 60) -> dict:
    out = subprocess.run([sys.executable, str(HERE / "drive.py"), d, *args], capture_output=True, text=True,
                         env={**os.environ, "DRIVE_TIMEOUT": str(timeout)})
    last = out.stdout.strip().splitlines()[-1] if out.stdout.strip() else "{}"
    try:
        return json.loads(last)
    except ValueError:
        return {"ok": False, "error": out.stdout + out.stderr}


def open_page(d: str, code: str, steps: list[str]) -> bool:
    env = os.environ.get("YO_SHOTS_ENV", "")
    drive(d, "launch", f"args=-settings.language,{code}", *([f"env={env}"] if env else []))
    time.sleep(3)
    for step in steps:
        if step == "^":
            drive(d, "drag", "x=187", "y=560", "x2=187", "y2=160", "velocity=1500")  # the page on top, a finger up
            time.sleep(1)
            continue
        target = [f"id={step[1:]}"] if step.startswith("#") else [f"label={step}", "type=button"]
        answer = drive(d, "tap", *target, "timeout=10")
        if not answer.get("ok"):
            print(f"  could not tap {step}: {answer.get('error', answer)}")
            return False
        time.sleep(1.5)
    return True


def lines_and_width(base: dict, other: dict) -> str | None:
    """What is wrong with `other` against its English `base`: None, "wraps" or "cut".

    Wraps: a text on one line in English (at most 24 pt high: body text or smaller) that is at least 1.4 times as high
    in the other language. Cut: a text that already takes a whole row (250 pt or more) and still needs a fifth more
    than that on one line (the system font at 17 pt; SwiftUI cuts it or shrinks it). Only texts: a button's label
    joins its row's words and badges, an icon button's is not shown."""
    bx, by, bw, bh = base["frame"]
    ox, oy, ow, oh = other["frame"]
    if base["type"] != 48 or bh <= 0:
        return None
    if bh <= 24 and oh >= bh * 1.4:
        return "wraps"
    if ow >= 250 and other["need17"] > ow * 1.2 and base["need17"] <= bw * 1.2:
        return "cut"
    return None


def check(out: str, codes: list[str]) -> list[str]:
    """The texts of an earlier run in OUT against its English."""
    found = []
    for page in PAGES:
        try:
            base = json.load(open(f"{out}/{page}-en.json"))
        except OSError:
            continue
        for code in codes:
            try:
                texts = json.load(open(f"{out}/{page}-{code}.json"))
            except OSError:
                found.append(f"{page} {code}: not reached")
                continue
            for b, t in zip(base, texts):
                if b["type"] == t["type"] and (problem := lines_and_width(b, t)):
                    found.append(f"{page} {code}: “{t['label']}” {problem} (English “{b['label']}”)")
    return found


def main() -> int:
    if sys.argv[1:2] == ["--check"]:  # settings_shots.py --check OUT [CODE ...]: an earlier run's texts again
        found = check(sys.argv[2], sys.argv[3:] or ["de", "fr", "ja", "ru", "es", "pt-BR", "it", "ko", "el"])
        print("\n".join(found) or "No Settings text wraps or is cut.")
        return 1 if found else 0
    d, udid, out = sys.argv[1:4]
    codes = sys.argv[4:] or ["en", "de", "fr", "ja", "ru", "es", "pt-BR", "it", "ko", "el"]
    pathlib.Path(out).mkdir(parents=True, exist_ok=True)
    subprocess.run(["xcrun", "simctl", "status_bar", udid, "override", "--time", "9:41", "--batteryState", "charged",
                    "--batteryLevel", "100", "--cellularBars", "4", "--wifiBars", "3"], check=False)
    found: list[str] = []
    english: dict[str, list] = {}
    only = os.environ.get("YO_SHOTS_PAGES", "").split(",") if os.environ.get("YO_SHOTS_PAGES") else None
    for code in codes:
        for page, steps in PAGES.items():
            if only and page not in only:
                continue
            if not open_page(d, code, steps):
                found.append(f"{page} {code}: not reached")
                continue
            time.sleep(1)
            shot = f"/tmp/yo-l10n-{page}-{code}.png"  # simctl writes only where the Simulator may
            try:  # a Simulator that hangs must not hold the run (and the Mac) for long
                subprocess.run(["xcrun", "simctl", "io", udid, "screenshot", shot], capture_output=True, timeout=20)
            except subprocess.TimeoutExpired:
                found.append(f"{page} {code}: no screenshot")
            if os.path.exists(shot):
                shutil.move(shot, f"{out}/{page}-{code}.png")
            texts = drive(d, "fit").get("texts")
            if not texts:
                found.append(f"{page} {code}: not measured")
                continue
            json.dump(texts, open(f"{out}/{page}-{code}.json", "w"), ensure_ascii=False, indent=0)
            if code == "en":
                english[page] = texts
                continue
            base = english.get(page)
            if base is None and os.path.exists(f"{out}/{page}-en.json"):  # English from an earlier run into OUT
                base = english[page] = json.load(open(f"{out}/{page}-en.json"))
            base = base or []
            if not base:
                found.append(f"{page} {code}: no English to compare with")
            elif len(base) != len(texts):
                print(f"  {page} {code}: {len(texts)} texts, English {len(base)}: compared by order where they match")
            for b, t in zip(base, texts):
                if b["type"] != t["type"]:
                    continue
                problem = lines_and_width(b, t)
                if problem:
                    found.append(f"{page} {code}: “{t['label']}” {problem} (English “{b['label']}”)")
            print(f"{page} {code}: done")
    print("\n".join(found) or "No Settings text wraps or is cut.")
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
