#!/usr/bin/env bash
# The sign-in's recovery key field is a password to password managers (#61) and the keyboard changes nothing in it; the
# app claims the domain its saved passwords belong to. Linux or a Mac, sources only.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
exec python3 -I - "$here/../YoApp" <<'EOF'
import pathlib, plistlib, re, sys

app = pathlib.Path(sys.argv[1])
card = (app / "Sources/YoApp/Account/Onboarding.swift").read_text()
field = re.search(r"private var keyField: some View \{.*?TextField\((.*?)\n      if signingInBy", card, re.S)
assert field, "recovery-field: the key field not found (update this check)"
for trait in (".textContentType(.password)", ".textInputAutocapitalization(.never)", ".autocorrectionDisabled()",
              ".accessibilityLabel(ProductText.recoveryKey.english)"):
    assert trait in field.group(1), f"recovery-field: {trait} missing"
domains = plistlib.loads((app / "Entitlements.plist").read_bytes())["com.apple.developer.associated-domains"]
assert "webcredentials:justyo.app" in domains, "recovery-field: webcredentials:justyo.app missing"
print("recovery-field: ok")
EOF
