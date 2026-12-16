"""Describe the signed packages and their verification files in a Release."""

import argparse
import hashlib
import json
from pathlib import Path
import re


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("tag")
    parser.add_argument("apk", type=Path)
    parser.add_argument("ipk", type=Path)
    parser.add_argument("public_key", type=Path)
    parser.add_argument("--compat", type=Path)
    args = parser.parse_args()

    name = "luci-app-xboxdownload-openwrt"
    match = re.fullmatch(rf"{name}-([0-9]+\.[0-9]+\.[0-9]+-r[0-9]+)\.apk", args.apk.name)
    if not match:
        parser.error("Expected a versioned Xbox Download Helper APK")
    version = match[1]
    if args.ipk.name != f"{name}_{version}_all.ipk":
        parser.error("APK and IPK must have the same version")
    if args.tag not in (f"v{version}", f"v{version.rsplit('-r', 1)[0]}"):
        parser.error("Release tag does not match the package version")
    if args.public_key.name != "xboxdownload-openwrt-release.pem":
        parser.error("Expected the Xbox Download Helper public key")

    assets = []
    signature = args.ipk.with_suffix(".ipk.sig")
    paths = [args.apk, args.ipk, signature, args.public_key]
    if args.compat:
        if args.compat.name != f"{name}-compat_{version}_all.ipk":
            parser.error("LuCI compatibility IPK must match the main package")
        paths.extend([args.compat, args.compat.with_suffix(".ipk.sig")])
    for path in paths:
        try:
            content = path.read_bytes()
        except OSError as error:
            parser.error(str(error))
        if not content:
            parser.error(f"Empty Release asset: {path.name}")
        assets.append({
            "name": path.name,
            "state": "uploaded",
            "size": len(content),
            "digest": "sha256:" + hashlib.sha256(content).hexdigest(),
        })
    print(json.dumps({"schema": 1, "tag_name": args.tag, "assets": assets}, indent=2))


if __name__ == "__main__":
    main()
