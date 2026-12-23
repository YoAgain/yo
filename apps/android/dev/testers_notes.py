#!/usr/bin/env python3
"""Sets the release notes of a release candidate on Google Play's internal track, in English and German; its builds, its
status and every other release stay as they are.

    testers_notes.py SERVICE_ACCOUNT_JSON VERSION    (NOTES_EN, NOTES_DE)

Needs google-auth and requests."""
import os
import re
import sys

from google.auth.transport.requests import AuthorizedSession
from google.oauth2 import service_account

PACKAGE, TRACK = "app.justyo.android", "internal"
API = f"https://androidpublisher.googleapis.com/androidpublisher/v3/applications/{PACKAGE}"


class Refused(Exception):
    pass


def main(key, version):
    notes = [{"language": "en-US", "text": os.environ["NOTES_EN"].strip()},
             {"language": "de-DE", "text": os.environ["NOTES_DE"].strip()}]
    for note in notes:
        if not 0 < len(note["text"].encode()) <= 500:
            sys.exit(f"{note['language']}: {len(note['text'].encode())} bytes, 1 to 500 are allowed")
    session = AuthorizedSession(service_account.Credentials.from_service_account_file(
        key, scopes=["https://www.googleapis.com/auth/androidpublisher"]))

    def check(response):
        if not response.ok:
            raise Refused(f"{response.request.method} {response.url.split('?')[0]}: {response.status_code} {response.text}")
        return response.json()

    def attempt(listed_only):
        edit = f"{API}/edits/{check(session.post(f'{API}/edits'))['id']}"
        try:
            given = notes
            if listed_only:  # the languages the store listing has
                listed = {x["language"] for x in check(session.get(f"{edit}/listings")).get("listings", [])}
                given = [n for n in notes if n["language"] in listed]
                if not given:
                    raise Refused(f"the listing has none of the notes' languages: {sorted(listed)}")
            track = check(session.get(f"{edit}/tracks/{TRACK}"))
            # Play names a release after its build's version name
            mine = [r for r in track.get("releases", [])
                    if re.search(rf"(?<![\w.-]){re.escape(version)}(?![\w.-])", r.get("name", ""))]
            if len(mine) != 1:
                sys.exit(f"{TRACK}: {len(mine)} releases of {version} among {[r.get('name') for r in track.get('releases', [])]}")
            mine[0]["releaseNotes"] = given
            check(session.put(f"{edit}/tracks/{TRACK}", json={"track": TRACK, "releases": track["releases"]}))
            try:
                check(session.post(f"{edit}:commit"))
            except Refused as err:
                if "changesNotSentForReview" not in str(err):
                    raise
                check(session.post(f"{edit}:commit", params={"changesNotSentForReview": "true"}))
                print("committed with changesNotSentForReview=true; submit in Play Console")
        except BaseException:
            session.delete(edit)  # nothing of it stays
            raise
        print(f"{TRACK}, {mine[0]['name']} {mine[0].get('versionCodes')}: notes in {', '.join(n['language'] for n in given)}")

    try:
        attempt(False)
    except Refused as error:
        print(f"refused: {error}\nagain with the languages of the store listing only")
        try:
            attempt(True)
        except Refused as again:
            sys.exit(str(again))


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    main(*sys.argv[1:])
