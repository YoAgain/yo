#!/usr/bin/env python3
"""Settings in every language (#39): fails when a Settings text is not translated.

Only Settings is translated; the list, its controls, the camera, sending, sign-up and notifications stay English, and
"Yo" never changes, nor does the page's name "Services". Checked for iOS and Android:

1. Every Settings key is in every language, not empty, with the same placeholders, and no language has a key Settings
   no longer uses. iOS: the keys are the English of `tr("…")`/`trKey("…")` in the Settings sources (and the core's
   words Settings shows through `tr(ProductText.….english)` and the Status word); each language is
   apps/ios/YoApp/Resources/Settings/<code>.strings. Android: res/values/settings.xml has the keys, each
   res/values-<code>/settings.xml the language. Both platforms have the same languages.
2. No English left in a Settings source outside the localization: a literal that reads as UI text fails unless it is
   in ALLOWED (terms kept in every language, names), and on Android a Settings screen takes its strings from
   settings.xml only (the core's strings.xml stays English and untranslated).
   A text that counts (iOS `tr("…", one: "…", count: n)`, Android <plurals>) has every form its language needs (FORMS).
3. A translation much longer than its English fails (the rows have one line; shorten rather than wrap): wider than
   1.6 × the English + 8 columns (CJK counts two; the 8 lets "Add" be "Hinzufügen"), for English up to 40 characters; longer texts (footers, messages,
   which wrap anyway) only warn.

`--keys ios|android` prints the keys (English) for translators. Run by the Test and Android workflows.
"""

import pathlib
import re
import sys
import unicodedata
import xml.etree.ElementTree as ET

ROOT = pathlib.Path(__file__).resolve().parent.parent
IOS = ROOT / "apps/ios/YoApp"
ANDROID = ROOT / "apps/android/app/src/main"
CORE_UI = ROOT / "core/ui/src"

# Settings' sources. iOS: every file in Settings/ (but the measuring pages of dev builds) and these account pages;
# Android: these files. A region between "settings-l10n: off" and "settings-l10n: on", or a line marked
# "l10n: core", is the core's (English) and not looked at.
IOS_DEV_ONLY = {"Hitches.swift", "PerfProbe.swift"}
IOS_SCOPE = [p for p in sorted((IOS / "Sources/YoApp/Settings").glob("*.swift")) if p.name not in IOS_DEV_ONLY] + [
    IOS / f"Sources/YoApp/Account/{name}.swift"
    for name in ["AccountPage", "AccountRecovery", "AccountSync", "Blocked", "Contacts", "DeviceLimit", "Devices", "PasskeysPage", "RemovedDevices", "SecureName",
                 "Services"]
] + [IOS / "Sources/YoApp/App/NotSentYetNotice.swift",  # a notification, in every language
     IOS / "Sources/YoApp/Account/ReplacedNote.swift"]
ANDROID_SCOPE = [ANDROID / f"java/app/justyo/android/{name}.kt" for name in ["Profile", "Devices", "PasskeysPage", "Services", "RoundTrip", "SettingsLanguage", "QrScanner"]]

# Kept as they are in every language: "Yo" and the words with it, product and technical names Apple's and Google's
# own settings keep in English, legal names. A literal made of these (and punctuation, numbers) is not UI text.
ALLOWED = {
    "Yo", "Yo!", "Just Yo", "Yodentity", "OHTTP", "UnifiedPush", "Yo by Or Arbel", "Operated by Christopher Eller",
    "iPhone", "Android", "Apple Watch", "Wear OS", "Linux", "Computer", "Crash", "Negative", "Original",
    "OG2014", "Lilac2015", "IconStandard", "PING",
}
UI_CALLS = re.compile(
    r"\b(?:Text|Label|Button|Toggle|Section|LabeledContent|Link|TextField|SecureField|Picker|Menu|"
    r"ContentUnavailableView|StatusRow|SecurityRow|PublicKeyRow|Setting|Note|RecoveryLink|Toast\.makeText)\(\s*$"
    r"|\.(?:navigationTitle|alert|confirmationDialog|accessibilityLabel|accessibilityHint|problemAlert)\(\s*$"
    r"|\b(?:title|value|message|label|footer|header|supporting|problem|text|line|step|button)\s*[:=]\s*$"
)
# A literal right after one of these is a key, symbol, path, page name or format, not words for people.
NOT_UI_BEFORE = re.compile(
    r"(accessibilityIdentifier\(|systemName:|systemImage:|hitchScene\(|forResource:|withExtension:|forKey:|"
    r"subdirectory:|\.task\(id:|startsWith\(|removePrefix\(|hasPrefix\(|dropFirst\(|contains\(|assets\.open\(|"
    r"\.tag\(|ofPattern\(|open\(|page ==|shown ==|afterAuth ==|setOf\(|listOf\(|\(name ==|toUri\(|"
    r"Intent\(|getString\(|Log\.\w\(|print\(|scene = .*\?\? )\s*$"
)
# A literal right before this is a key of a `when` (Android's page names, never shown).
NOT_UI_AFTER = re.compile(r"^\s*->")
# Lines that are about the app's own records or Android's page names (the settings' navigation), never shown.
NOT_UI_LINE = re.compile(r"(\bLog\.\w\(|\bprint\(|HalfPages|DeviceTrail|\bpage in setOf\(|\btrail\b|UserDefaults|Diagnostics|HitchMonitor|payload\[|row\[|putBoolean|createTempFile|File\(|ExitCount|R\.font|uniffi\.)")
LIMIT_RATIO, LIMIT_SLACK, LIMIT_CHARS = 1.6, 8, 40
# "Yo" as a word of its own (CJK letters around it count as a border).
YO = re.compile(r"(?<![A-Za-z])Yo(?![A-Za-z])")
# The page's name, in a title or a path ("Settings › Services"): the same in every language. A "service" in the ordinary
# sense is written small in the English and translated.
SERVICES = re.compile(r"(?<![A-Za-z])Services(?![A-Za-z])")

# The forms a number takes in each language (iOS: Settings/Plural.swift's rules; "other" is the key's own line, the rest
# "key|form"). Android's lint wants "many" (millions) for some too.
FORMS = {"en": {"one", "other"}, "de": {"one", "other"}, "el": {"one", "other"}, "es": {"one", "other"}, "fr": {"one", "other"},
         "it": {"one", "other"}, "ja": {"other"}, "ko": {"other"}, "pt-BR": {"one", "other"}, "ru": {"one", "few", "many", "other"}}
ANDROID_MANY = {"es", "fr", "it", "pt-BR"}
COUNTED = re.compile(r'\btr\(\s*"((?:[^"\\]|\\.)*)",\s*one:\s*"((?:[^"\\]|\\.)*)"')

problems: list[str] = []
warnings: list[str] = []


def fail(text: str) -> None:
    problems.append(text)


def width(text: str) -> int:
    return sum(2 if unicodedata.east_asian_width(c) in "WF" else 1 for c in text)


def placeholders(text: str, android: bool) -> set[tuple[int, str]]:
    """The values a text takes: (position, type); a value may be used more than once, or in another order. A format
    the apps do not use (%f, %x, a stray %) is (0, the token), so it never matches the English."""
    known = r"%(?:\d+\$)?(?:[sd]|@|lld|ld)|%%" if android else r"%(?:\d+\$)?(?:@|lld|ld|d)|%%"
    strays = {(0, token) for token in re.findall(r"%\S{0,4}", re.sub(known, "", text))}
    found = re.findall(r"%(?:(\d+)\$)?([sd]|@|lld|ld)" if android else r"%(?:(\d+)\$)?(@|lld|ld|d)", text)
    return {(int(position) if position else index, kind) for index, (position, kind) in enumerate(found, 1)} | strays


def check_length(where: str, english: str, value: str) -> None:
    if width(value) <= LIMIT_RATIO * width(english) + LIMIT_SLACK:
        return
    say = f"{where}: “{value}” is much longer than “{english}” ({width(value)} vs {width(english)} columns): shorten it"
    (fail if len(english) <= LIMIT_CHARS else warnings.append)(say)


# Swift and Kotlin sources: their lines without comments, and their string literals with what stands before each.

def code_lines(path: pathlib.Path):
    on = True
    block = False
    for number, line in enumerate(path.read_text().splitlines(), 1):
        if "settings-l10n: off" in line:
            on = False
        elif "settings-l10n: on" in line:
            on = True
        if not on or "l10n: core" in line:
            continue
        out, i, string = [], 0, False
        while i < len(line):
            if block:
                end = line.find("*/", i)
                if end < 0:
                    i = len(line)
                    break
                block, i = False, end + 2
                continue
            c = line[i]
            if string:
                out.append(c)
                if c == "\\":
                    out.append(line[i + 1:i + 2])
                    i += 2
                    continue
                if c == '"':
                    string = False
            elif line.startswith("//", i):
                break
            elif line.startswith("/*", i):
                block, i = True, i + 2
                continue
            else:
                out.append(c)
                if c == '"':
                    string = True
            i += 1
        yield number, "".join(out)


LITERAL = re.compile(r'"((?:[^"\\]|\\.)*)"')


def unescape(text: str) -> str:
    return re.sub(r"\\(.)", lambda m: {"n": "\n", "t": "\t"}.get(m.group(1), m.group(1)), text)


def ui_text(text: str) -> bool:
    """Whether a literal reads as words for people (not a key, symbol, path or format of values)."""
    # Interpolated values are not words; a literal cut at a quote inside one ends there.
    text = re.sub(r"\\\((?:[^()]|\([^()]*\))*\)|\$\{[^}]*\}|\$\w+", "", text)
    text = re.sub(r"\\\(.*", "", text)
    text = unescape(text)
    words = text.strip(" .,:;·…?!-()")
    if not re.search(r"[A-Za-z]", words) or words in ALLOWED or text in ALLOWED:
        return False
    if " " not in words and (not words[:1].isupper() or re.search(r"[._/@%]", words) or not words[1:].islower()):
        return False
    return True


# iOS

def ios_counted() -> dict[str, str]:
    """Texts that count: the English for many and for 1."""
    counted: dict[str, str] = {}
    for path in IOS_SCOPE:
        source = "\n".join(line for _, line in code_lines(path))
        for many, one in COUNTED.findall(source):
            counted[unescape(many)] = unescape(one)
            if placeholders(unescape(many), False) != {(1, "lld")} or placeholders(unescape(one), False) != {(1, "lld")}:
                fail(f"{path.relative_to(ROOT)}: “{many}” counts: it and its “one” take a single %lld")
    return counted


def core_english() -> dict[str, str]:
    """The core's ProductText cases (Swift's lower camel case) and their English."""
    source = (CORE_UI / "lib.rs").read_text()
    return {name[0].lower() + name[1:]: english
            for name, english in re.findall(r'^\s*(\w+) => \("((?:[^"\\]|\\.)*)", "', source, re.M)}


def core_status_words() -> list[str]:
    return re.findall(r'word\("([^"]+)", "', (CORE_UI / "status.rs").read_text())


def ios_keys() -> dict[str, str]:
    """Every key and where it is first used."""
    keys: dict[str, str] = {}
    product = core_english()
    for path in IOS_SCOPE:
        rel = path.relative_to(ROOT)
        for number, line in code_lines(path):
            for m in re.finditer(r'\b(?:tr|trKey)\(\s*"((?:[^"\\]|\\.)*)"', line):
                keys.setdefault(unescape(m.group(1)), f"{rel}:{number}")
            for m in re.finditer(r"\btr\(\s*\(?([^()]*(?:\([^()]*\))?[^()]*)\)?\.english\)", line):
                for case in re.findall(r"(?:ProductText)?\.(\w+)", m.group(1)):
                    if case == "english":
                        continue
                    if case not in product:
                        fail(f"{rel}:{number}: ProductText.{case} is not in core/ui/src/lib.rs")
                    else:
                        keys.setdefault(product[case], f"{rel}:{number}")
            if "tr(result.word)" in line:
                for word in core_status_words():
                    keys.setdefault(word, f"{rel}:{number} (core status word)")
            for m in LITERAL.finditer(line):
                before = line[:m.start()]
                if re.search(r"\b(?:tr|trKey)\(\s*$|\bone:\s*$", before) or NOT_UI_BEFORE.search(before) or NOT_UI_LINE.search(line):
                    continue
                if ui_text(m.group(1)):
                    fail(f"{rel}:{number}: English in Settings outside tr(): \"{m.group(1)}\"")
    return keys


def read_strings(path: pathlib.Path) -> dict[str, str]:
    text = re.sub(r"/\*.*?\*/", "", path.read_text(encoding="utf-8"), flags=re.S)
    text = re.sub(r"^\s*//.*$", "", text, flags=re.M)
    pairs = re.findall(r'"((?:[^"\\]|\\.)*)"\s*=\s*"((?:[^"\\]|\\.)*)"\s*;', text)
    rest = re.sub(r'"((?:[^"\\]|\\.)*)"\s*=\s*"((?:[^"\\]|\\.)*)"\s*;', "", text).strip()
    if rest:
        fail(f"{path.relative_to(ROOT)}: not a key = value line: {rest[:80]!r}")
    table: dict[str, str] = {}
    for key, value in pairs:
        key, value = unescape(key), unescape(value)
        if key in table:
            fail(f"{path.relative_to(ROOT)}: “{key}” twice")
        table[key] = value
    return table


def check_ios() -> set[str]:
    keys = ios_keys()
    counted = ios_counted()
    for key, where in keys.items():
        if re.search(r"%lld (?:days|passkeys)\b", key) and key not in counted:
            fail(f"{where}: “{key}” counts: give tr() its one: and count:")
    languages = set()
    for path in sorted((IOS / "Resources/Settings").glob("*.strings")):
        code = path.stem
        languages.add(code)
        table = read_strings(path)
        rel = path.relative_to(ROOT)
        for key, where in keys.items():
            value = table.get(key)
            if value is None or not value.strip():
                fail(f"{rel}: missing “{key}” (used at {where})")
                continue
            if placeholders(key, False) != placeholders(value, False):
                fail(f"{rel}: “{value}” has other placeholders than “{key}”")
            if re.search(YO, key) and not re.search(YO, value):
                fail(f"{rel}: “{value}” lost the word Yo of “{key}”")
            if re.search(SERVICES, key) and not re.search(SERVICES, value):
                fail(f"{rel}: “{value}” translates the name Services of “{key}”")
            check_length(f"{rel}", key, value)
        if code not in FORMS:
            fail(f"{rel}: “{code}” has no plural forms in FORMS and Plural.swift")
        forms = {f"{key}|{form}": key for key in counted for form in FORMS.get(code, set()) - {"other"}}
        for form, key in forms.items():
            value = table.get(form)
            if value is None or not value.strip():
                fail(f"{rel}: missing “{form}”")
                continue
            if placeholders(key, False) != placeholders(value, False):
                fail(f"{rel}: “{form}” has other placeholders than “{key}”")
            check_length(f"{rel}", key, value)
        for key in sorted(set(table) - set(keys) - set(forms)):
            fail(f"{rel}: “{key}” is no longer used in Settings: remove it")
    return languages


# Android

def android_strings(path: pathlib.Path) -> dict[str, object]:
    """name → text (a string) or {quantity: text} (plurals)."""
    out: dict[str, object] = {}
    for element in ET.parse(path).getroot():
        name = element.get("name")
        if element.tag == "string":
            out[name] = "".join(element.itertext())
        elif element.tag == "plurals":
            out[name] = {item.get("quantity"): "".join(item.itertext()) for item in element}
    return out


def android_text(value: str) -> str:
    return re.sub(r"\\(.)", lambda m: {"n": "\n"}.get(m.group(1), m.group(1)), value.strip('"'))


def check_android() -> set[str]:
    res = ANDROID / "res"
    english = android_strings(res / "values/settings.xml")
    core = android_strings(res / "values/strings.xml")
    for name in sorted(set(english) & set(core)):
        fail(f"res/values: “{name}” is in both settings.xml and strings.xml")
    for path in res.glob("values-*/strings.xml"):
        fail(f"{path.relative_to(ROOT)}: the core's strings stay English (only settings.xml is translated)")
    for path in ANDROID_SCOPE:
        rel = path.relative_to(ROOT)
        for number, line in code_lines(path):
            for kind, name in re.findall(r"(?<!android\.)\bR\.(string|plurals)\.(\w+)", line):
                if name not in english and name not in ANDROID_CORE_ALLOWED:
                    fail(f"{rel}:{number}: R.{kind}.{name} is the core's English: give Settings its own string in settings.xml")
            if re.search(r"\bcopy\((?:uniffi\.yo\.)?ProductText\.", line):
                fail(f"{rel}:{number}: the core's English (copy(ProductText…)): give Settings its own string in settings.xml")
            for m in LITERAL.finditer(line):
                before = line[:m.start()]
                after = line[m.end():]
                if NOT_UI_BEFORE.search(before) or NOT_UI_AFTER.search(after) or NOT_UI_LINE.search(line) \
                        or not UI_CALLS.search(before) and " " not in m.group(1):
                    continue
                if ui_text(m.group(1)):
                    fail(f"{rel}:{number}: English in Settings outside settings.xml: \"{m.group(1)}\"")
    languages = set()
    for path in sorted(res.glob("values-*/settings.xml")):
        code = path.parent.name.removeprefix("values-").replace("-r", "-")
        languages.add(code)
        table = android_strings(path)
        rel = path.relative_to(ROOT)
        for name, value in english.items():
            got = table.get(name)
            if got is None:
                fail(f"{rel}: missing “{name}”")
                continue
            if isinstance(value, str):
                pairs = [(value, got)]
            elif not isinstance(got, dict) or "other" not in got:
                pairs = [(value.get("other", ""), "")]
            else:  # every quantity the language has, each against the English "other" (its values, its length)
                pairs = [(value["other"], text) for text in got.values()]
            if isinstance(value, dict) and isinstance(got, dict):
                want = FORMS.get(code, set()) | ({"many"} if code in ANDROID_MANY else set())
                if set(got) != want:
                    fail(f"{rel}: “{name}” has the forms {sorted(got)}, {code} needs {sorted(want)}")
            for en, tr in pairs:
                if not isinstance(tr, str) or not tr.strip():
                    fail(f"{rel}: “{name}” is empty or not of its kind")
                    continue
                if placeholders(en, True) != placeholders(tr, True):
                    fail(f"{rel}: “{name}” has other placeholders than the English")
                if re.search(YO, en) and not re.search(YO, tr):
                    fail(f"{rel}: “{name}” lost the word Yo")
                if re.search(SERVICES, en) and not re.search(SERVICES, tr):
                    fail(f"{rel}: “{name}” (“{tr}”) translates the name Services")
                check_length(f"{rel} {name}", android_text(en), android_text(tr))
        for name in sorted(set(table) - set(english)):
            fail(f"{rel}: “{name}” is not in values/settings.xml: remove it")
    return languages


# The core's strings a Settings screen may use as they are: none are words (formats of values, or the platform's own).
ANDROID_CORE_ALLOWED = {"settings_title", "icon_default", "icon_negative", "icon_original", "icon_og2014",
                        "icon_lilac2015", "ui_yo_recovery_key_for", "ui_yo_recovery_key_txt", "ui_yo_recovery_key_png",
                        "ui_use_this_recovery_key_to_sign_in_to_yo_on_a_new_phone", "ui_keep_it_safe_and_don_t_share_it",
                        "ui_qr_code", "generic_failure", "code_share_picture", "code_copy_link", "code_wants",
                        "recovery_share", "code_wants_to_yo", "code_share_text", "share_your_code",
                        "ui_recovery_key_missing", "ui_couldn_t_save_the_recovery_key"}


def main() -> int:
    if sys.argv[1:2] == ["--keys"]:
        if sys.argv[2:3] == ["ios"]:
            for key in ios_keys():
                print(key)
        else:
            for name, value in android_strings(ANDROID / "res/values/settings.xml").items():
                print(f"{name}\t{value}")
        return 0
    ios = check_ios()
    android = check_android()
    if ios != android:
        fail(f"iOS has {sorted(ios)}, Android {sorted(android)}: the same languages on both")
    for text in warnings:
        print(f"warning: {text}")
    for text in problems:
        print(f"error: {text}")
    if problems:
        print(f"{len(problems)} problem(s) in Settings' languages (#39).")
        return 1
    print(f"Settings in English and {', '.join(sorted(ios))}: every key, no English left, no line too long.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
