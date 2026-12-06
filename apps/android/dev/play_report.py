#!/usr/bin/env python3
"""Reads Yo's Google Play store listing and prints a summary; changes nothing (an edit is opened, read, deleted, never
committed).

    play_report.py SERVICE_ACCOUNT_JSON

Needs google-auth and requests. Data safety, content rating, target audience and app access have no read API: they are
said to be checked in the Play Console."""
import json
import sys

from google.auth.transport.requests import AuthorizedSession
from google.oauth2 import service_account

PACKAGE = "app.justyo.android"
API = f"https://androidpublisher.googleapis.com/androidpublisher/v3/applications/{PACKAGE}"
TYPES = ["icon", "featureGraphic", "phoneScreenshots", "sevenInchScreenshots", "tenInchScreenshots", "tvScreenshots",
         "wearScreenshots"]


def main(key):
    credentials = service_account.Credentials.from_service_account_file(
        key, scopes=["https://www.googleapis.com/auth/androidpublisher"])
    session = AuthorizedSession(credentials)

    def get(path):
        r = session.get(f"{API}{path}")
        return r.json() if r.ok else {"error": r.status_code}

    edit = session.post(f"{API}/edits").json()["id"]
    try:
        details = get(f"/edits/{edit}/details")
        print(f"details: default language {details.get('defaultLanguage')}, contact email set "
              f"{bool(details.get('contactEmail'))}, website {details.get('contactWebsite')}, phone set "
              f"{bool(details.get('contactPhone'))}")
        listings = get(f"/edits/{edit}/listings").get("listings", [])
        print(f"listings: {len(listings)} language(s)")
        for listing in listings:
            lang = listing["language"]
            print(f"- {lang}: title {listing.get('title')!r} ({len(listing.get('title') or '')}), short "
                  f"{len(listing.get('shortDescription') or '')} chars, full {len(listing.get('fullDescription') or '')} "
                  f"chars, video {bool(listing.get('video'))}")
            print(f"  short: {listing.get('shortDescription')!r}")
            print("  TITLE " + json.dumps(listing.get("title")))
            print("  SHORT " + json.dumps(listing.get("shortDescription")))
            print("  FULL " + json.dumps(listing.get("fullDescription")))
            counts = []
            for kind in TYPES:
                images = get(f"/edits/{edit}/listings/{lang}/{kind}").get("images", [])
                counts.append(f"{kind} {len(images)}")
                for image in images:
                    print(f"  IMAGE {kind} {image.get('sha256')} {image.get('url')}")
            print("  images: " + ", ".join(counts))
        for track in ["production", "beta", "alpha", "internal"]:
            t = get(f"/edits/{edit}/tracks/{track}")
            releases = [(r.get("name"), r.get("status"), r.get("versionCodes"), r.get("userFraction"))
                        for r in t.get("releases", [])] if "error" not in t else t
            print(f"track {track}: {releases}")
    finally:
        session.delete(f"{API}/edits/{edit}")
        print("edit deleted, nothing committed")
    print("not readable by API (check in the Play Console, App content): data safety, content rating, target audience, "
          "privacy policy, app access (review account), ads, news app, government app")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    main(sys.argv[1])
