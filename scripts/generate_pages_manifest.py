import json
import os
from pathlib import Path

root = Path(__file__).resolve().parents[1]
docs = root / "docs"
docs.mkdir(parents=True, exist_ok=True)

owner = os.environ["GITHUB_REPOSITORY_OWNER"]
repo = os.environ["GITHUB_REPOSITORY"].split("/", 1)[1]
pages_base = f"https://{owner}.github.io/{repo}"

version = os.environ["RELEASE_VERSION"]
build_num = os.environ["RELEASE_BUILD"]
tag_name = os.environ["RELEASE_TAG"]
release_date = os.environ["RELEASE_DATE"]
download_url = os.environ["RELEASE_DOWNLOAD_URL"]
ipa_size = int(os.environ["RELEASE_SIZE"])
ipa_sha256 = os.environ["RELEASE_SHA256"]

apps_json = {
    "$schema": "https://github.com/SideStore/sidestore-source-types/raw/main/schema.json",
    "name": "CollaCast 16:9 Official Source",
    "identifier": "com.collacast.source",
    "sourceURL": f"{pages_base}/apps.json",
    "apps": [
        {
            "name": "CollaCast 16:9",
            "bundleIdentifier": "com.collacast.app",
            "developerName": "CollaCast Open Source",
            "subtitle": "عرض CollaNote الأصلي بنسبة 16:9 عبر AirPlay",
            "localizedDescription": "يبث نافذة CollaNote المعايرة بنسبة 16:9 محليًا عبر AirPlay دون خوادم خارجية ودون تعديل التلفزيون.",
            "iconURL": f"{pages_base}/icon.png",
            "tintColor": "#0ea5e9",
            "version": version,
            "versionDate": release_date,
            "downloadURL": download_url,
            "size": ipa_size,
            "permissions": [],
            "versions": [
                {
                    "version": version,
                    "date": release_date,
                    "downloadURL": download_url,
                    "size": ipa_size,
                    "minOSVersion": "16.0",
                }
            ],
        }
    ],
    "news": [],
}

release_meta = {
    "version": version,
    "build": build_num,
    "tag": tag_name,
    "date": release_date,
    "downloadURL": download_url,
    "size": ipa_size,
    "sha256": ipa_sha256,
    "pagesURL": f"{pages_base}/",
    "sourceURL": f"{pages_base}/apps.json",
}

(docs / "apps.json").write_text(json.dumps(apps_json, ensure_ascii=False, indent=2), encoding="utf-8")
(docs / "release-meta.json").write_text(json.dumps(release_meta, ensure_ascii=False, indent=2), encoding="utf-8")
print("Generated schema-compliant docs/apps.json and docs/release-meta.json for", pages_base)
