"""Preview one public Poki Beta in AltStore Classic. No publishing."""

import hashlib
import json
import plistlib
import re
import sys
from pathlib import Path
from zipfile import ZipFile


def source(release, ipa):
    tag = release["tag_name"]
    match = re.fullmatch(r"app-(\d+\.\d+\.\d+)-beta\.\d+", tag)
    if not match or release["draft"] or not release["prerelease"] or not release["published_at"]:
        raise ValueError("Expected a published app Beta")
    version = match[1]
    asset, = [a for a in release["assets"] if a["name"].endswith(".ipa")]
    filename = re.fullmatch(rf"Poki-external-{re.escape(version)}-(\d+)\.ipa", asset["name"])
    if not filename or ipa.name != asset["name"] or ipa.stat().st_size != asset["size"]:
        raise ValueError("Expected the matching numeric-build external IPA")
    digest = hashlib.sha256()
    with ipa.open("rb") as f:
        while chunk := f.read(1024 * 1024):
            digest.update(chunk)
    if "sha256:" + digest.hexdigest() != asset["digest"]:
        raise ValueError("Release asset checksum mismatch")

    bundle = "nz.zheha.poki"
    root = "Payload/Poki.app/"
    expected = {root + "Info.plist": bundle,
                root + "PlugIns/PokiWidgets.appex/Info.plist": bundle + ".widgets"}
    privacy = {}
    with ZipFile(ipa) as z:
        paths = [p for p in z.namelist() if p.endswith((".app/Info.plist", ".appex/Info.plist"))]
        if sorted(paths) != sorted(expected):
            raise ValueError("Review permissions for changed app or extension layout")
        for path, identifier in expected.items():
            info = plistlib.loads(z.read(path))
            if (info["CFBundleIdentifier"], info["CFBundleShortVersionString"],
                    info["CFBundleVersion"]) != (identifier, version, filename[1]):
                raise ValueError(f"Release does not match {path}")
            if identifier == bundle:
                minimum = info["MinimumOSVersion"]
            privacy.update({k: v for k, v in info.items() if k.endswith("UsageDescription")})

    repo = "JosssphZhou/poki"
    return {
        "name": "Poki Beta",
        "apps": [{
            "name": "Poki",
            "bundleIdentifier": bundle,
            "developerName": "Poki",
            "localizedDescription": "Poki for iPhone. Phone automation requires a separate local connection. Refresh this installation with AltServer.",
            "iconURL": f"https://raw.githubusercontent.com/{repo}/{tag}/docs/images/poki-app-icon.png",
            "versions": [{
                "version": version,
                "buildVersion": filename[1],
                "date": release["published_at"],
                "downloadURL": f"https://github.com/{repo}/releases/download/{tag}/{ipa.name}",
                "size": asset["size"],
                "minOSVersion": minimum,
            }],
            "appPermissions": {
                "entitlements": ["com.apple.security.application-groups"],
                "privacy": privacy,
            },
        }],
        "news": [],
    }


if __name__ == "__main__":
    print(json.dumps(source(json.loads(Path(sys.argv[1]).read_text()), Path(sys.argv[2])), indent=2))
