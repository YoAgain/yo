#!/usr/bin/env python3
"""Reads Yo's App Store listing and prints a summary; GET only, changes nothing.

    appstore_report.py OAD_TOOLS_DIR    (ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_PATH)"""
import sys

sys.path.insert(0, sys.argv[1])
import asc  # noqa: E402

BUNDLE = "app.justyo.ios"
app = asc.call("GET", f"/v1/apps?filter[bundleId]={BUNDLE}")["data"][0]
print(f"app: primary locale {app['attributes'].get('primaryLocale')}")
infos = asc.call("GET", f"/v1/apps/{app['id']}/appInfos")["data"]
for info in infos[:1]:
    a = info["attributes"]
    print(f"app info: state {a.get('appStoreState') or a.get('state')}, age rating {a.get('appStoreAgeRating')}")
    for loc in asc.call("GET", f"/v1/appInfos/{info['id']}/appInfoLocalizations")["data"]:
        la = loc["attributes"]
        print(f"- {la['locale']}: name {la.get('name')!r}, subtitle {la.get('subtitle')!r}, privacy policy "
              f"{la.get('privacyPolicyUrl')}")
versions = asc.call("GET", f"/v1/apps/{app['id']}/appStoreVersions?filter[platform]=IOS&limit=3")["data"]
for v in versions:
    va = v["attributes"]
    print(f"version {va['versionString']}: {va.get('appStoreState')}, release {va.get('releaseType')}")
version = next((v for v in versions if v["attributes"].get("appStoreState") == "READY_FOR_SALE"), versions[0])
print(f"listing of {version['attributes']['versionString']}:")
for loc in asc.call("GET", f"/v1/appStoreVersions/{version['id']}/appStoreVersionLocalizations")["data"]:
    la = loc["attributes"]
    sets = asc.call("GET", f"/v1/appStoreVersionLocalizations/{loc['id']}/appScreenshotSets")["data"]
    shots = []
    for s in sets:
        n = len(asc.call("GET", f"/v1/appScreenshotSets/{s['id']}/appScreenshots")["data"])
        shots.append(f"{s['attributes']['screenshotDisplayType']} {n}")
    print(f"- {la['locale']}: description {len(la.get('description') or '')} chars, keywords "
          f"{len(la.get('keywords') or '')} chars, promotional text {len(la.get('promotionalText') or '')} chars")
    print("  screenshots: " + ", ".join(shots))
