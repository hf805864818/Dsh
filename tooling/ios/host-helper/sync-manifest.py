#!/usr/bin/env python3
"""Point the market manifest at the .deb version that build-deb.py produces.

The App has no bundled copy of the helper: 「获取」 reads
market/host-packages.json, downloads the URL it names, and hands the file to
Sileo. So the manifest has to name the deb that is actually on the release.

This rewrites only `version`, `url` and `updatedAt` (text-based, so the rest of
the hand-written JSON keeps its formatting) in both copies of the manifest.
Run by .github/workflows/publish-helper-deb.yml before the deb is uploaded.
"""
import datetime
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
BUILD = os.path.join(HERE, "build-deb.py")
MANIFESTS = [
    os.path.join(REPO, "market", "host-packages.json"),
    os.path.join(REPO, "app", "assets", "helper", "host-packages.json"),
]
URL = (
    "https://github.com/hf805864818/Dsh/releases/download/dshgo-helper-v1/"
    "dshgo-helper_{version}_iphoneos-arm64.deb"
)


def version():
    with open(BUILD, "r", encoding="utf-8") as handle:
        match = re.search(r'^VERSION\s*=\s*"([^"]+)"', handle.read(), re.MULTILINE)
    if not match:
        sys.exit("VERSION not found in build-deb.py")
    return match.group(1)


def sync(path, current):
    with open(path, "r", encoding="utf-8") as handle:
        text = handle.read()
    stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    replacements = (
        (r'("version":\s*")[^"]+(")', rf"\g<1>{current}\g<2>"),
        (r'("url":\s*")[^"]+(")', rf"\g<1>{URL.format(version=current)}\g<2>"),
        (r'("updatedAt":\s*")[^"]+(")', rf"\g<1>{stamp}\g<2>"),
    )
    for pattern, replacement in replacements:
        text = re.sub(pattern, replacement, text, count=1)
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(text)
    print(f"{os.path.relpath(path, REPO)} -> {current}")


def main():
    current = version()
    for path in MANIFESTS:
        sync(path, current)
    return 0


if __name__ == "__main__":
    sys.exit(main())
