#!/usr/bin/env python3
"""Checks yo.oy-app.toml, Yo's [apps.yo] for Oy's oy.toml: python3 -I dev/check-app-section.py [FILE]

It parses, has only keys Oy's AppSection knows (Oy's config refuses others) and has what Yo's apps rely on.
Standard library only.
"""

import sys
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
# Oy's server/src/config.rs, AppSection and its tables (limits: any of its rates, not listed). The vault's rollout keys
# (vault_offer, vault_min_build, vault_enforce; OyIP 2.6) come with Oy's vault rollout: set them only with a pin of it.
# vault_reset (`oy vault reset` may delete the app's vaults, OyIP 2.6 "Made again") is for a test network's config
# only: known here, never true in the section Yo ships.
KNOWN = {
    "": {"disabled", "server_certificate", "zk_params", "min_build", "link", "vault", "vault_offer", "vault_min_build",
         "vault_enforce", "vault_reset", "group_send", "names", "limits", "totals", "retention", "push", "attestation"},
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
}
# A build of every app is the time it was made, YYYYMMDDHHMM: a smaller number would name every build there is.
FIRST_BUILD = 202001010000
# The most members of a group (OyIP 3.4), named in the section: every app takes 20, OyIP 100 at most.
GROUP_SIZE = range(20, 101)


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
    size = app.get("limits", {}).get("group_size")
    if type(size) is not int or size not in GROUP_SIZE:
        errors.append(f"limits.group_size must be {GROUP_SIZE[0]} to {GROUP_SIZE[-1]}, not {size!r}")
    for key in ("link", "vault", "vault_offer", "vault_enforce", "vault_reset"):
        if key in app and not isinstance(app[key], bool):
            errors.append(f"{key} must be true or false")
    # PLATFORM/BUILD each, as Oy reads YO_MIN_APP (Yo's platforms: ios, android, cli; YoIP 4.1).
    for key in ("min_build", "vault_min_build"):
        for item in app.get(key, []):
            platform, _, build = str(item).partition("/")
            if not (platform.isascii() and platform.isalpha() and platform.islower() and len(platform) <= 16) \
                    or not (build.isascii() and build.isdigit() and int(build) < 2**64):
                errors.append(f"{key}: {item!r} is not PLATFORM/BUILD")
    # [apps.yo.group_send]: PLATFORM = FIRST_BUILD each, as Oy's config::group_send validates it (1..i64::MAX - 1).
    if "group_send" in app:
        group_send = app["group_send"]
        if not isinstance(group_send, dict):
            errors.append("group_send must be a table of PLATFORM = BUILD")
        else:
            for platform, build in group_send.items():
                if not (platform.isascii() and platform.isalpha() and platform.islower() and len(platform) <= 16) \
                        or type(build) is not int or not (1 <= build < 2**63 - 2):
                    errors.append(f"group_send.{platform}: {build!r} is not a platform and a build")
                elif not FIRST_BUILD <= build < 10**12:
                    errors.append(f"group_send.{platform}: {build!r} is no build of Yo's, YYYYMMDDHHMM")
    if app.get("vault_reset") is True:
        errors.append("vault_reset is a test network's setting, never in the section Yo ships")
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
