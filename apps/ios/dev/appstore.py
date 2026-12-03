#!/usr/bin/env python3
"""A stable release (x.y.z, no -RC): the App Store version x.y.z with a TestFlight build of its release candidate,
"What's New" from the repo, released automatically after approval, submitted for App Review.

usage: appstore.py [--dry-run] OAD_TOOLS_DIR VERSION BUILD NOTES_DIR    (ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_PATH)

VERSION: 1.0.1 (CFBundleShortVersionString); BUILD: the build number ship.sh gave the upload (CFBundleVersion), or
"latest" for App Store Connect's newest processed, unexpired build of VERSION.
NOTES_DIR/VERSION.txt is "What's New" for every localization of the version; NOTES_DIR/VERSION.<locale>.txt
(VERSION.de-DE.txt) replaces it for that one. The version is made when App Store Connect has none of that number
(its localizations, as App Store Connect copies them, from the version before); one already in review or released is
an error. App Review information (contact, demo account) comes from the version before when the new one has none.
--dry-run: only reads, and says what it would do; a build not uploaded is no error then."""
import pathlib
import sys
import time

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

# The App Store version, made when missing; the latest one before it for App Review information.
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


# App Review information: the version before's when this one has none.
detail = review_detail(version) if version else None
if detail:
    print(f"App Review information: demo account {detail['attributes'].get('demoAccountName')}")
else:
    old = review_detail(before["id"]) if before else None
    if not old:
        sys.exit("::error::no App Review information on this version or the one before: fill it in App Store Connect")
    attributes = {k: old["attributes"].get(k) for k in REVIEW_FIELDS if old["attributes"].get(k) is not None}
    print(f"App Review information from {before['attributes']['versionString']}: "
          f"demo account {attributes.get('demoAccountName')}")
    write("POST", "/v1/appStoreReviewDetails",
          {"data": {"type": "appStoreReviewDetails", "attributes": attributes,
                    "relationships": {"appStoreVersion": asc.rel("appStoreVersions", version)}}},
          "copy the App Review information")

# The build on the version, then the review submission.
write("PATCH", f"/v1/appStoreVersions/{version}/relationships/build", {"data": {"type": "builds", "id": build}},
      f"put build {BUILD} on {VERSION}")
open_ = get(f"/v1/reviewSubmissions?filter[app]={app}&filter[platform]=IOS"
            f"&filter[state]=READY_FOR_REVIEW,WAITING_FOR_REVIEW,IN_REVIEW,UNRESOLVED_ISSUES")["data"]
busy = [s for s in open_ if s["attributes"]["state"] != "READY_FOR_REVIEW"]
if busy:
    sys.exit(f"::error::a review submission is {busy[0]['attributes']['state']} already: nothing submitted")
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
