#!/usr/bin/env python3
"""Sets "What to Test" of one TestFlight build, in English and German; changes nothing else.

    testers_notes.py OAD_TOOLS_DIR BUILD    (NOTES_EN, NOTES_DE; ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_PATH)"""
import os
import sys

sys.path.insert(0, sys.argv[1])
import asc  # noqa: E402  (omarchy-apple-dev/tools/asc.py)

BUNDLE, BUILD = "app.justyo.ios", sys.argv[2]
notes = {"en-US": os.environ["NOTES_EN"].strip(), "de-DE": os.environ["NOTES_DE"].strip()}
for locale, text in notes.items():
    if not 0 < len(text) <= 4000:
        sys.exit(f"{locale}: {len(text)} characters, TestFlight takes 1 to 4000")

app = asc.call("GET", f"/v1/apps?filter[bundleId]={BUNDLE}")["data"][0]["id"]
builds = asc.call("GET", f"/v1/builds?filter[app]={app}&filter[version]={BUILD}")["data"]
if len(builds) != 1:
    sys.exit(f"build {BUILD}: {len(builds)} found")
build = builds[0]["id"]
path = f"/v1/builds/{build}/betaBuildLocalizations"
there = {loc["attributes"]["locale"]: loc["id"] for loc in asc.call("GET", path)["data"]}
for locale, text in notes.items():
    data = {"type": "betaBuildLocalizations", "attributes": {"whatsNew": text}}
    if locale in there:
        asc.call("PATCH", f"/v1/betaBuildLocalizations/{there[locale]}", {"data": {**data, "id": there[locale]}})
    else:
        data["attributes"]["locale"] = locale
        data["relationships"] = {"build": {"data": {"type": "builds", "id": build}}}
        asc.call("POST", "/v1/betaBuildLocalizations", {"data": data})
now = {loc["attributes"]["locale"]: (loc["attributes"].get("whatsNew") or "").strip() for loc in asc.call("GET", path)["data"]}
for locale, text in notes.items():
    if now.get(locale) != text:
        sys.exit(f"build {BUILD}, {locale}: not as sent")
    print(f"build {BUILD}, {locale}: {len(text)} characters")
