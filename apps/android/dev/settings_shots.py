#!/usr/bin/env python3
"""settings_shots.py SERIAL OUT [CODE ...]: every Settings page in each of Settings' languages (#39) on an emulator
or phone with a debug build signed in (adb -s SERIAL). The language is set as Android's per-app language
(`cmd locale set-app-locales`, as Look › Language does), each page opened anew from the list by its words in that
language (res/values-<code>/settings.xml), photographed into OUT/<page>-<code>.png. A debug build logs every Settings
row whose title or value takes a second line or is cut (tag YoSettingsFit): those are reported and the run fails.
YO_SHOTS_PAGES=look,status takes only those pages."""

import os
import pathlib
import re
import subprocess
import sys
import time
import xml.etree.ElementTree as ET

APP = os.environ.get("YO_APP_ID", "app.justyo.android.dev")
RES = pathlib.Path(__file__).resolve().parent.parent / "app/src/main/res"
# Each page: the steps from the list, a step a string's name in settings.xml (its text, or the content description
# with "desc:"), or "card" (the profile card, by the account's name).
PAGES = {
    "settings": [],
    "look": ["md_look"],
    "language": ["md_look", "settings_language"],
    "devices": ["md_devices"],
    "services": ["services_title"],
    "add-device": ["md_devices", "md_add_device"],
    "account": ["card"],
    "security": ["card", "md_security"],
    "recovery-help": ["card", "md_security", "desc:how_recovery_works"],
    "recovery-key": ["card", "md_security", "settings_recovery_key"],
    "passkeys": ["card", "md_security", "passkeys_title"],
    "contacts": ["card", "ui_contacts"],
    "blocked": ["card", "ui_blocked"],
    "sign-out": ["card", "ui_sign_out"],
    "delete": ["card", "settings_delete_your_account"],
    "about": ["md_about"],
    "status": ["md_about", "ui_status"],
    "identity": ["md_about", "ui_status", "ui_identity"],
    "legal": ["md_about", "about_and_licenses"],
    "feedback": ["md_about", "md_feedback"],
}


def strings(code: str) -> dict[str, str]:
    folder = "values" if code == "en" else "values-" + code.replace("-", "-r")
    out = {}
    for element in ET.parse(RES / folder / "settings.xml").getroot():
        if element.tag == "string":
            text = "".join(element.itertext()).strip('"')
            out[element.get("name")] = re.sub(r"\\(.)", r"\1", text)
    return out


class Device:
    def __init__(self, serial: str):
        self.serial = serial

    def adb(self, *args: str, binary: bool = False):
        out = subprocess.run(["adb", "-s", self.serial, *args], capture_output=True)
        return out.stdout if binary else out.stdout.decode(errors="replace")

    def nodes(self) -> list[dict]:
        for _ in range(3):
            self.adb("shell", "uiautomator", "dump", "/sdcard/ui.xml")
            text = self.adb("shell", "cat", "/sdcard/ui.xml")
            if "<hierarchy" in text:
                break
            time.sleep(1)
        found = []
        for node in ET.fromstring(text[text.index("<hierarchy"):]).iter("node"):
            x1, y1, x2, y2 = map(int, re.findall(r"\d+", node.get("bounds", "[0,0][0,0]")))
            found.append({"text": node.get("text", ""), "desc": node.get("content-desc", ""),
                          "class": node.get("class", ""), "center": ((x1 + x2) // 2, (y1 + y2) // 2)})
        return found

    def tap_text(self, text: str, desc: bool = False, contains: bool = False) -> bool:
        for attempt in range(10):
            if attempt in (3, 6):  # below the fold of a small phone: scroll up and look again
                self.adb("shell", "input", "swipe", "540", "1500", "540", "700", "300")
                time.sleep(1)
            for node in self.nodes():
                value = node["desc"] if desc else node["text"]
                if value == text or (contains and text in value):
                    self.adb("shell", "input", "tap", *map(str, node["center"]))
                    time.sleep(1.5)
                    return True
            time.sleep(1)
        return False

    def start(self) -> None:
        self.adb("shell", "am", "force-stop", APP)
        self.adb("shell", "monkey", "-p", APP, "-c", "android.intent.category.LAUNCHER", "1")
        time.sleep(4)


def main() -> int:
    serial, out = sys.argv[1:3]
    codes = sys.argv[3:] or ["en", "de", "fr", "ja", "ru", "es", "pt-BR", "it", "ko", "el"]
    pathlib.Path(out).mkdir(parents=True, exist_ok=True)
    device = Device(serial)
    for scale in ["window_animation_scale", "transition_animation_scale", "animator_duration_scale"]:
        device.adb("shell", "settings", "put", "global", scale, "0")
    account = os.environ.get("YO_SHOTS_ACCOUNT", "ANNA")
    found: list[str] = []
    only = os.environ.get("YO_SHOTS_PAGES", "").split(",") if os.environ.get("YO_SHOTS_PAGES") else None
    for code in codes:
        device.adb("shell", "cmd", "locale", "set-app-locales", APP, "--locales", code)  # English chosen, not Auto
        words = strings(code)
        for page, steps in PAGES.items():
            if only and page not in only:
                continue
            device.start()
            device.adb("logcat", "-c")
            ok = device.tap_text("Settings", desc=True, contains=True)  # the list's settings button (the list stays English)
            for step in steps:
                if not ok:
                    break
                if step == "card":
                    ok = device.tap_text(account)
                elif step.startswith("desc:"):
                    ok = device.tap_text(words[step[5:]], desc=True)
                else:
                    ok = device.tap_text(words[step], contains=step == "settings_delete_your_account")
            if not ok:
                found.append(f"{page} {code}: not reached")
                continue
            time.sleep(1)
            (pathlib.Path(out) / f"{page}-{code}.png").write_bytes(device.adb("exec-out", "screencap", "-p", binary=True))
            for line in device.adb("logcat", "-d", "-s", "YoSettingsFit:W").splitlines():
                if "YoSettingsFit" in line:
                    found.append(f"{page} {code}: {line.split('YoSettingsFit', 1)[1].lstrip(': ')}")
            print(f"{page} {code}: done", flush=True)
    device.adb("shell", "cmd", "locale", "set-app-locales", APP, "--locales", "")
    found = sorted(set(found))
    print("\n".join(found) or "No Settings text wraps or is cut.")
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
