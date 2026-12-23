#!/usr/bin/env python3
"""What App Store Connect only mails about after an upload, checked on the finished app before it (testflight.yml).

usage: apple_notes.py YoApp.app

- 90892: every alternate icon as loose PNGs of the exact sizes Info.plist's entry points to: 120 and 180 px on the
  iPhone (one that actool compiled may have its CFBundleIconName instead), 152 and 167 px on the iPad.
- 90626: example phrases (<language>.lproj/AppIntentVocabulary.plist, the development language's at the root) for every
  SiriKit intent, in every language the bundle has, each naming the app.
"""
import pathlib
import plistlib
import struct
import sys

IPHONE, IPAD = (120, 180), (152, 167)


def load(path):
    return plistlib.loads(path.read_bytes())


def png_size(path):
    head = path.read_bytes()[:33]
    at = head.find(b"IHDR")  # Xcode's own PNGs have a CgBI chunk before it
    return struct.unpack(">II", head[at + 4:at + 12]) if at > 0 else None


def icons(app, info):
    notes = []
    alternates = {key: info.get(key, {}).get("CFBundleAlternateIcons", {}) for key in ("CFBundleIcons", "CFBundleIcons~ipad")}
    names = sorted(set().union(*alternates.values()))
    if not names:
        return ["no CFBundleAlternateIcons in Info.plist: the icon cannot be switched"]
    for key, sizes, device in (("CFBundleIcons", IPHONE, "iPhone"), ("CFBundleIcons~ipad", IPAD, "iPad")):
        for name in names:
            entry = alternates[key].get(name)
            if entry is None:
                notes.append(f"90892: {name} is not in {key}")
                continue
            found = {png_size(p) for f in entry.get("CFBundleIconFiles", [])
                     for scale in ("", "@2x", "@3x") for idiom in ("", "~ipad")
                     if (p := app / f"{f}{scale}{idiom}.png").is_file()}
            compiled = entry.get("CFBundleIconName")
            print(f"{device} {name}: catalog {compiled}, PNGs {sorted(s[0] for s in found if s)}")
            if device == "iPhone" and compiled and not found:
                continue
            notes += [f"90892: {name} has no {s}x{s} PNG for the {device} in {key}" for s in sizes if (s, s) not in found]
    return notes


def phrases(bundle, info):
    attributes = info.get("NSExtension", {}).get("NSExtensionAttributes", {})
    intents = info.get("INIntentsSupported", []) + attributes.get("IntentsSupported", [])
    if not intents:
        return []
    notes = []
    app_name = info.get("CFBundleDisplayName") or info["CFBundleName"]
    languages = {p.stem for p in bundle.glob("*.lproj")} | set(info.get("CFBundleLocalizations", []))
    development = info.get("CFBundleDevelopmentRegion", "en")
    languages = sorted((languages | {development}) - {"Base"})
    for language in languages:
        path = bundle / f"{language}.lproj" / "AppIntentVocabulary.plist"
        if language == development and not path.is_file() and not path.parent.is_dir():
            path = bundle / path.name
        listed = load(path).get("IntentPhrases", []) if path.is_file() else []
        examples = {p["IntentName"]: p.get("IntentExamples", []) for p in listed}
        print(f"{bundle.name} {language}: {examples}")
        for intent in intents:
            if not examples.get(intent):
                notes.append(f'90626: {bundle.name} has no example phrase for {intent} in "{language}"')
            notes += [f'90626: {bundle.name}, {language}: "{e}" does not name {app_name}'
                      for e in examples.get(intent, []) if app_name not in e.split()]
    return notes


def main():
    app = pathlib.Path(sys.argv[1])
    notes = icons(app, load(app / "Info.plist"))
    for plist in [app / "Info.plist", *sorted(app.glob("**/*.appex/Info.plist")), *sorted(app.glob("Watch/*.app/Info.plist"))]:
        notes += phrases(plist.parent, load(plist))
    for note in notes:
        print(f"::error::{note}")
    print(f"apple_notes.py: {len(notes)} notes to expect from App Store Connect")
    sys.exit(1 if notes else 0)


main()
