#!/usr/bin/env python3
"""Checks yo.oy-app.toml, Yo's [apps.yo] for Oy's oy.toml: python3 -I dev/check-app-section.py [FILE]

It parses, has only keys Oy's AppSection knows (Oy's config refuses others) and has what Yo's apps rely on.
Standard library only.
"""

import sys
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
# Oy's server/src/config.rs, AppSection and its tables (limits: any of its rates, not listed).
KNOWN = {
    "": {"disabled", "server_certificate", "zk_params", "min_build", "link",
         "names", "limits", "totals", "retention", "push", "attestation"},
    "names": {"min", "attest", "min_attested", "min_unattested"},
    "totals": {"accounts", "blob_bytes"},
    "retention": {"envelope_days", "blob_days"},
    "push": {"enabled", "apns_key_file", "apns_key_id", "apns_team_id", "apns_topic", "fcm_service_account_file",
             "unifiedpush", "alert", "sound", "category", "data_key"},
    "attestation": {"enabled", "play_decrypt_key_file", "play_verify_key_file", "play_package", "apple_app_ids",
                    "apple_development"},
}
# What the released apps expect.
WANTED = {
    "push": {"apns_topic": "app.justyo.ios", "alert": "You may have received a Yo", "sound": "yo.caf",
             "category": "yo", "data_key": "yo"},
    "attestation": {"play_package": "app.justyo.android"},
    "limits": {"group_size": 20},
}


def main():
    path = Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / "yo.oy-app.toml"
    doc = tomllib.loads(path.read_text())
    errors = []
    if set(doc) != {"apps"} or set(doc["apps"]) != {"yo"}:
        sys.exit(f"{path.name}: exactly one table, [apps.yo]")
    app = doc["apps"]["yo"]
    for table, known in KNOWN.items():
        values = app.get(table, {}) if table else app
        for key in sorted(set(values) - known):
            errors.append(f"unknown key {table + '.' if table else ''}{key}")
    for table, wanted in WANTED.items():
        for key, value in wanted.items():
            if app.get(table, {}).get(key) != value:
                errors.append(f"{table}.{key} must be {value!r}")
    push = app.get("push", {})
    if push.get("enabled") is not True:
        errors.append("push.enabled must be true")
    for key in ("apns_key_file", "fcm_service_account_file"):
        if not push.get(key):
            errors.append(f"push.{key} is missing")
    for error in errors:
        print(f"::error::{path.name}: {error}")
    if errors:
        sys.exit(1)
    print(f"{path.name}: ok")


if __name__ == "__main__":
    main()
