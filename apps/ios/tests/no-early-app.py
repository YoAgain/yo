"""No `UIApplication.shared` before iOS has made the app: python3 -I apps/ios/tests/no-early-app.py [DIR]

SwiftUI runs an App's `init` (and its stored properties) before UIApplicationMain; UIApplication.shared is nil there, and
one kept from it answers every ask with 0 for good: no background time, no state. Red: any use directly in such an init
or property (a closure in it runs later and may ask), and one kept in a name anywhere (ask it at each use).
"""
import pathlib
import re
import sys

ROOT = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else pathlib.Path(__file__).resolve().parents[1]
ASK = re.compile(r"UIApplication\s*\.\s*shared\b")
KEPT = re.compile(r"(?:\b(?:let|var)\s+\w+[^=\n]*|\b[\w.]+\s*)=\s*UIApplication\s*\.\s*shared\s*(?=[\n;,}])")


def bare(text):
    """Comments blanked, and strings but for what they interpolate; the lines stay."""
    text = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m[0]), text, flags=re.S)
    return re.sub(r"(?<!:)//[^\n]*", "", text)


def early(text):
    """Offsets that run while the app's struct is made: its properties' values and its init, outside closures."""
    for app in re.finditer(r"\bstruct\s+\w+\s*:\s*(?:\w+\s*,\s*)*(?:SwiftUI\.)?App\b[^{]*\{", text):
        depth, inits, at = 1, None, app.end()
        while depth and at < len(text):
            c = text[at]
            if c == "{":
                depth += 1
                if depth == 2 and re.search(r"\binit\s*\([^{}]*$", text[max(app.end(), at - 200):at]):
                    inits = depth
            elif c == "}":
                depth -= 1
                if inits and depth < inits:
                    inits = None
            elif depth == 1 or depth == inits:
                yield at
            at += 1


bad = []
for path in sorted(ROOT.rglob("*.swift")):
    if {"build", ".build", "tests", "dev"} & set(path.relative_to(ROOT).parts):
        continue
    text = bare(path.read_text())
    asks = [m.start() for m in ASK.finditer(text)]
    if not asks:
        continue
    first = set(early(text))
    found = {a for a in asks if a in first} | {m.end() for m in KEPT.finditer(text)}
    bad += [f"{path}:{text.count(chr(10), 0, a) + 1}" for a in sorted(found)]
if bad:
    sys.exit("UIApplication.shared kept, or asked before the app is there:\n" + "\n".join(bad))
print("no early UIApplication.shared")
