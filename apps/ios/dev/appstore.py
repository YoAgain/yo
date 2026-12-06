#!/usr/bin/env python3
"""A stable release (x.y.z, no -RC): the App Store version x.y.z with a TestFlight build of its release candidate,
"What's New" from the repo, released automatically after approval, submitted for App Review.

usage: appstore.py [--dry-run] OAD_TOOLS_DIR VERSION BUILD NOTES_DIR    (ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_PATH)

VERSION: 1.0.1 (CFBundleShortVersionString); BUILD: the build number ship.sh gave the upload (CFBundleVersion), or
"latest" for App Store Connect's newest processed, unexpired build of VERSION.
NOTES_DIR/VERSION.txt is "What's New" for every localization of the version; NOTES_DIR/VERSION.<locale>.txt
(VERSION.de-DE.txt) replaces it for that one. The version is made when App Store Connect has none of that number
(its localizations, as App Store Connect copies them, from the version before); one already in review or released is
an error. A submission of another version still waiting for (or in) App Review is withdrawn first (developer rejected),
and an unreleased version of another number (App Store Connect keeps one unreleased version) becomes this one. Never a
phased release: any on the version is removed, so it goes to everyone on approval. App Review information is written in full every time from YO_APP_REVIEW (JSON: contactFirstName,
contactLastName, contactPhone, contactEmail, demoAccountName, demoAccountPassword, notes), sign-in required, with
YO_APP_REVIEW_QR_B64 (the demo account's recovery key as a QR code, PNG) attached; read back before submitting.
--dry-run: only reads, and says what it would do; a build not uploaded is no error then."""
import base64
import hashlib
import json
import os
import pathlib
import sys
import time
import urllib.request

args = sys.argv[1:]
dry = args[:1] == ["--dry-run"]
if dry:
    args = args[1:]
if len(args) != 4:
    sys.exit(__doc__)
tools, VERSION, BUILD, notes_dir = args
sys.path.insert(0, tools)
import asc  # noqa: E402  (omarchy-apple-dev/tools/asc.py)

BUNDLE = "app.justyo.ios"
WAIT_S, EVERY_S = 60 * 60, 30
# States in which a version still takes a build, its texts and a submission.
EDITABLE = {"PREPARE_FOR_SUBMISSION", "DEVELOPER_REJECTED", "REJECTED", "METADATA_REJECTED", "INVALID_BINARY"}
REVIEW_FIELDS = ("contactFirstName", "contactLastName", "contactPhone", "contactEmail", "demoAccountName",
                 "demoAccountPassword", "demoAccountRequired", "notes")


def get(path, tries=6):
    """GET, again after a pause when App Store Connect answers 5xx (UNEXPECTED_ERROR comes and goes)."""
    for attempt in range(tries):
        try:
            return asc.call("GET", path)
        except SystemExit as e:  # asc.die
            if ": HTTP 5" not in str(e) or attempt == tries - 1:
                raise
            print(f"{str(e).splitlines()[0]}; again in {EVERY_S} s", flush=True)
            time.sleep(EVERY_S)


def write(method, path, body=None, what=""):
    if dry:
        print(f"dry run: would {what or method + ' ' + path}")
        return {}
    return asc.call(method, path, body)


notes = pathlib.Path(notes_dir)
default_notes = notes / f"{VERSION}.txt"
if not default_notes.is_file() or not default_notes.read_text().strip():
    sys.exit(f"::error::no What's New for {VERSION}: {default_notes} is missing or empty")

app = get(f"/v1/apps?filter[bundleId]={BUNDLE}")["data"][0]["id"]

# The build, once App Store Connect has processed it.
deadline = time.time() + WAIT_S
while True:
    if BUILD == "latest":
        builds = [b for b in get(f"/v1/builds?filter[app]={app}&filter[preReleaseVersion.version]={VERSION}"
                                 f"&filter[processingState]=VALID&filter[expired]=false&sort=-uploadedDate&limit=1")["data"]]
        if builds:
            BUILD = builds[0]["attributes"]["version"]
            print(f"newest build of {VERSION}: {BUILD}")
    else:
        builds = get(f"/v1/builds?filter[app]={app}&filter[version]={BUILD}"
                     f"&filter[preReleaseVersion.version]={VERSION}&limit=1")["data"]
    state = builds[0]["attributes"]["processingState"] if builds else "not uploaded"
    print(f"build {VERSION} ({BUILD}): {state}", flush=True)
    if state == "VALID":
        build = builds[0]["id"]
        break
    if BUILD == "latest":
        sys.exit(f"::error::no processed TestFlight build of {VERSION}: release a candidate first")
    if dry:
        build = None
        break
    if state in ("FAILED", "INVALID"):
        sys.exit(f"::error::build {VERSION} ({BUILD}) is {state}")
    if time.time() > deadline:
        sys.exit(f"::error::build {VERSION} ({BUILD}) still {state} after {WAIT_S // 60} min; run again by hand")
    time.sleep(EVERY_S)

# A submission of another version waiting for or in App Review: withdrawn, so this version takes its place.
def version_of(submission):
    items = get(f"/v1/reviewSubmissions/{submission}/items?include=appStoreVersion")
    found = [i["attributes"]["versionString"] for i in items.get("included", []) if i["type"] == "appStoreVersions"]
    return found[0] if found else None


withdrawn = set()
waiting = get(f"/v1/reviewSubmissions?filter[app]={app}&filter[platform]=IOS"
              f"&filter[state]=WAITING_FOR_REVIEW,IN_REVIEW,UNRESOLVED_ISSUES,READY_FOR_REVIEW")["data"]
for submission in waiting:
    other = version_of(submission["id"])
    if other == VERSION:
        continue
    print(f"review submission {submission['id']} ({other}): {submission['attributes']['state']}")
    write("PATCH", f"/v1/reviewSubmissions/{submission['id']}",
          {"data": {"type": "reviewSubmissions", "id": submission["id"], "attributes": {"canceled": True}}},
          f"withdraw {other} from App Review")
    withdrawn.add(submission["id"])
    while not dry:
        state = get(f"/v1/reviewSubmissions/{submission['id']}")["data"]["attributes"]["state"]
        print(f"review submission {submission['id']}: {state}", flush=True)
        if state in ("COMPLETE", "CANCELED"):
            break
        if time.time() > deadline:
            sys.exit(f"::error::{other} still {state} after the wait; run again by hand")
        time.sleep(EVERY_S)

# The App Store version, made when missing; the latest one before it for App Review information.
versions = get(f"/v1/apps/{app}/appStoreVersions?filter[platform]=IOS&limit=50")["data"]
mine = [v for v in versions if v["attributes"]["versionString"] == VERSION]
unreleased = [v for v in versions if v["attributes"]["versionString"] != VERSION
              and v["attributes"].get("appStoreState") in EDITABLE]
if not mine and unreleased:
    old = unreleased[0]
    print(f"App Store version {old['attributes']['versionString']}: {old['attributes'].get('appStoreState')}, "
          f"becomes {VERSION}")
    write("PATCH", f"/v1/appStoreVersions/{old['id']}",
          {"data": {"type": "appStoreVersions", "id": old["id"], "attributes": {"versionString": VERSION}}},
          f"renumber {old['attributes']['versionString']} as {VERSION}")
    if not dry:
        versions = get(f"/v1/apps/{app}/appStoreVersions?filter[platform]=IOS&limit=50")["data"]
        mine = [v for v in versions if v["attributes"]["versionString"] == VERSION]
before = next((v for v in versions if v["attributes"]["versionString"] != VERSION), None)
if mine:
    version = mine[0]["id"]
    state = mine[0]["attributes"].get("appStoreState")
    print(f"App Store version {VERSION}: {state}")
    if state not in EDITABLE:
        sys.exit(f"::error::App Store version {VERSION} is {state}: nothing to submit")
    write("PATCH", f"/v1/appStoreVersions/{version}",
          {"data": {"type": "appStoreVersions", "id": version, "attributes": {"releaseType": "AFTER_APPROVAL"}}},
          f"set {VERSION} to release after approval")
else:
    print(f"App Store version {VERSION}: none yet")
    made = write("POST", "/v1/appStoreVersions",
                 {"data": {"type": "appStoreVersions",
                           "attributes": {"platform": "IOS", "versionString": VERSION, "releaseType": "AFTER_APPROVAL"},
                           "relationships": {"app": asc.rel("apps", app)}}},
                 f"make App Store version {VERSION} (released after approval)")
    version = made.get("data", {}).get("id")

# Never a phased release (the owner's rule): one on the version is removed.
if version:
    phased = get(f"/v1/appStoreVersions/{version}/appStoreVersionPhasedRelease").get("data")
    if phased:
        write("DELETE", f"/v1/appStoreVersionPhasedReleases/{phased['id']}", what="remove the phased release")
    else:
        print("phased release: none (everyone on approval)")

# What's New, each localization.
locales = get(f"/v1/appStoreVersions/{version}/appStoreVersionLocalizations")["data"] if version else []
if not locales and before:  # a version still to make copies the one before's localizations
    locales = get(f"/v1/appStoreVersions/{before['id']}/appStoreVersionLocalizations")["data"]
for loc in locales:
    locale = loc["attributes"]["locale"]
    own = notes / f"{VERSION}.{locale}.txt"
    text = (own if own.is_file() else default_notes).read_text().strip()
    if len(text) > 4000:
        sys.exit(f"::error::What's New for {locale} is {len(text)} characters (at most 4000)")
    print(f"What's New {locale} ({own.name if own.is_file() else default_notes.name}): {text.splitlines()[0]} …")
    if version:
        write("PATCH", f"/v1/appStoreVersionLocalizations/{loc['id']}",
              {"data": {"type": "appStoreVersionLocalizations", "id": loc["id"], "attributes": {"whatsNew": text}}},
              f"set What's New {locale}")
    else:
        print(f"dry run: would set What's New {locale} on the new version")
if not locales:
    sys.exit(f"::error::App Store version {VERSION} has no localizations")


def review_detail(version_id):
    """The version's App Review information, None when it has none (App Store Connect answers 404 or null)."""
    try:
        return get(f"/v1/appStoreVersions/{version_id}/appStoreReviewDetail").get("data")
    except SystemExit as e:
        if ": HTTP 404" in str(e):
            return None
        raise


REVIEW_QR_NAME = "recovery-key-qr.png"


def review_info():
    """YO_APP_REVIEW: every field App Review needs, or an error naming what is missing (values never printed)."""
    raw = os.environ.get("YO_APP_REVIEW", "")
    if not raw:
        if dry:
            print("dry run: YO_APP_REVIEW is not set: a real run stops here")
            return {k: "?" for k in REVIEW_FIELDS if k != "demoAccountRequired"}
        sys.exit("::error::YO_APP_REVIEW (App Review information) is not set: nothing submitted")
    review = json.loads(raw)
    missing = [k for k in REVIEW_FIELDS if k != "demoAccountRequired" and not str(review.get(k) or "").strip()]
    if missing:
        sys.exit(f"::error::YO_APP_REVIEW lacks {', '.join(missing)}: nothing submitted")
    if "Sign In" not in review["notes"] or review["demoAccountName"] not in review["notes"]:
        sys.exit("::error::YO_APP_REVIEW's notes do not say how to sign in to the demo account: nothing submitted")
    if len(review["notes"]) > 4000:
        sys.exit(f"::error::App Review notes are {len(review['notes'])} characters, App Store Connect takes 4000")
    return review


def review_qr():
    raw = os.environ.get("YO_APP_REVIEW_QR_B64", "")
    if not raw:
        if dry:
            print("dry run: YO_APP_REVIEW_QR_B64 is not set: a real run stops here")
            return b""
        sys.exit("::error::YO_APP_REVIEW_QR_B64 (the demo account's recovery key as a QR code) is not set")
    return base64.b64decode(raw)


def attach_qr(detail_id, png):
    """The recovery key's QR code attached to the review information, once (same name and checksum: kept)."""
    checksum = hashlib.md5(png).hexdigest()
    if detail_id:
        have = get(f"/v1/appStoreReviewDetails/{detail_id}/appStoreReviewAttachments"
                   "?fields[appStoreReviewAttachments]=fileName,sourceFileChecksum,assetDeliveryState")["data"]
        if any(a["attributes"]["fileName"] == REVIEW_QR_NAME and a["attributes"].get("sourceFileChecksum") == checksum
               for a in have):
            print(f"App Review attachment {REVIEW_QR_NAME}: there already")
            return
    if dry or not detail_id:
        print(f"dry run: would attach {REVIEW_QR_NAME} ({len(png)} bytes) to the App Review information")
        return
    made = asc.call("POST", "/v1/appStoreReviewAttachments",
                    {"data": {"type": "appStoreReviewAttachments",
                              "attributes": {"fileName": REVIEW_QR_NAME, "fileSize": len(png)},
                              "relationships": {"appStoreReviewDetail": asc.rel("appStoreReviewDetails", detail_id)}}})
    attachment = made["data"]["id"]
    for op in made["data"]["attributes"]["uploadOperations"]:
        part = png[op["offset"]:op["offset"] + op["length"]]
        headers = {h["name"]: h["value"] for h in op.get("requestHeaders") or []}
        urllib.request.urlopen(urllib.request.Request(op["url"], data=part, method=op["method"], headers=headers))
    asc.call("PATCH", f"/v1/appStoreReviewAttachments/{attachment}",
             {"data": {"type": "appStoreReviewAttachments", "id": attachment,
                       "attributes": {"uploaded": True, "sourceFileChecksum": checksum}}})
    print(f"App Review attachment {REVIEW_QR_NAME}: uploaded")


def check_review(detail_id, attributes):
    """Read back: every field as written and the QR code attached, or no submission."""
    now = get(f"/v1/appStoreReviewDetails/{detail_id}")["data"]["attributes"]
    def same(a, b):
        return a == b or (isinstance(a, str) and isinstance(b, str)
                          and a.replace("\r\n", "\n").strip() == b.replace("\r\n", "\n").strip())
    wrong = [k for k, v in attributes.items() if not same(now.get(k), v)]
    if wrong:
        sys.exit(f"::error::App Review information not as written: {', '.join(wrong)}: nothing submitted")
    names = [a["attributes"]["fileName"] for a in get(
        f"/v1/appStoreReviewDetails/{detail_id}/appStoreReviewAttachments?fields[appStoreReviewAttachments]=fileName")["data"]]
    if REVIEW_QR_NAME not in names:
        sys.exit(f"::error::{REVIEW_QR_NAME} is not attached to the App Review information: nothing submitted")
    print("App Review information checked: all fields as written, sign-in required, QR code attached")


# App Review information, complete on every submission so App Review can sign in at once: written in full from
# YO_APP_REVIEW (JSON: contact, demo account AppleReviewYo with its recovery key as the password, the notes with the
# sign-in steps and what to test; a secret, never in the repo or the log), sign-in required, and the recovery key as
# a QR code attached (YO_APP_REVIEW_QR_B64, a PNG). Without them nothing is submitted.
review = review_info()
detail = review_detail(version) if version else None
attributes = {**{k: review[k] for k in REVIEW_FIELDS if k in review}, "demoAccountRequired": True}
if detail:
    write("PATCH", f"/v1/appStoreReviewDetails/{detail['id']}",
          {"data": {"type": "appStoreReviewDetails", "id": detail["id"], "attributes": attributes}},
          "write the App Review information in full")
else:
    detail = write("POST", "/v1/appStoreReviewDetails",
                   {"data": {"type": "appStoreReviewDetails", "attributes": attributes,
                             "relationships": {"appStoreVersion": asc.rel("appStoreVersions", version)}}},
                   "write the App Review information in full").get("data")
print(f"App Review information: demo account {review['demoAccountName']}, sign-in required, notes "
      f"{len(review['notes'])} characters")
attach_qr(detail["id"] if detail else None, review_qr())
if detail and not dry:
    check_review(detail["id"], attributes)

# The build on the version, then the review submission.
write("PATCH", f"/v1/appStoreVersions/{version}/relationships/build", {"data": {"type": "builds", "id": build}},
      f"put build {BUILD} on {VERSION}")
open_ = get(f"/v1/reviewSubmissions?filter[app]={app}&filter[platform]=IOS"
            f"&filter[state]=READY_FOR_REVIEW,WAITING_FOR_REVIEW,IN_REVIEW,UNRESOLVED_ISSUES")["data"]
busy = [s for s in open_ if s["attributes"]["state"] != "READY_FOR_REVIEW" and s["id"] not in withdrawn]
if busy:
    sys.exit(f"::error::a review submission is {busy[0]['attributes']['state']} already: nothing submitted")
open_ = [s for s in open_ if s["id"] not in withdrawn]
if open_:
    submission = open_[0]["id"]
    print(f"review submission {submission}: ready, reused")
else:
    submission = write("POST", "/v1/reviewSubmissions",
                       {"data": {"type": "reviewSubmissions", "attributes": {"platform": "IOS"},
                                 "relationships": {"app": asc.rel("apps", app)}}},
                       "open a review submission").get("data", {}).get("id")
write("POST", "/v1/reviewSubmissionItems",
      {"data": {"type": "reviewSubmissionItems",
                "relationships": {"reviewSubmission": asc.rel("reviewSubmissions", submission),
                                  "appStoreVersion": asc.rel("appStoreVersions", version)}}},
      f"add {VERSION} to the review submission")
write("PATCH", f"/v1/reviewSubmissions/{submission}",
      {"data": {"type": "reviewSubmissions", "id": submission, "attributes": {"submitted": True}}},
      f"submit {VERSION} ({BUILD}) for App Review")
print(f"{'dry run: ' if dry else ''}{VERSION} ({BUILD}) {'would be ' if dry else ''}submitted for App Review, "
      "released after approval")
