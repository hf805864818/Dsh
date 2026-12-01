#!/usr/bin/env python3
"""Verify the root helper .deb and the manifest that ships it.

The App no longer carries a copy of the .deb: the market card downloads it
from the GitHub release (direct first, then the proxy prefixes). So the checks
are:

* the deb next to this script matches the source version and is laid out the
  way RootHide expects;
* market/host-packages.json points at that exact file name / version, and its
  bundled copy is byte-identical;
* no bundled .deb creeps back into app/assets, and the four proxy prefixes are
  still in host_packages.dart.

Runs on the Ubuntu build job; needs no clang, ldid or Apple SDK.
"""
import gzip
import hashlib
import io
import json
import os
import re
import sys
import tarfile

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
MANIFEST = os.path.join(REPO, "market", "host-packages.json")
MANIFEST_ASSET = os.path.join(REPO, "app", "assets", "helper", "host-packages.json")
BUNDLED_DEB = os.path.join(REPO, "app", "assets", "helper", "dshgo-helper.deb")
HOST_PACKAGES = os.path.join(REPO, "app", "lib", "state", "host_packages.dart")
MARKET_TAB = os.path.join(REPO, "app", "lib", "ui", "plugins", "market_tab.dart")
BUILD = os.path.join(HERE, "build-deb.py")
SOURCE = os.path.join(HERE, "hosthelper.c")
BINARY = os.path.join(HERE, "hosthelper")
POSTINST = os.path.join(HERE, "postinst.sh")

PROXIES = [
    "https://ghfast.top/",
    "https://gh-proxy.com/",
    "https://gh-proxy.org/",
    "https://ghproxy.net/",
]

PROBLEMS = []


def fail(message):
    PROBLEMS.append(message)


def read_text(path):
    with open(path, "r", encoding="utf-8") as handle:
        return handle.read()


def version_from(pattern, text, label):
    match = re.search(pattern, text, re.MULTILINE)
    if not match:
        fail(f"{label}: version not found")
        return None
    return match.group(1)


def ar_members(raw):
    if not raw.startswith(b"!<arch>\n"):
        fail("not an ar archive")
        return
    pos = 8
    while pos + 60 <= len(raw):
        header = raw[pos:pos + 60]
        pos += 60
        name = header[:16].decode("ascii", "replace").strip()
        try:
            size = int(header[48:58].decode("ascii").strip())
        except ValueError:
            fail(f"{name}: bad ar size field")
            return
        data = raw[pos:pos + size]
        pos += size + (size % 2)
        yield name, data


def tar_entries(blob, label):
    if not blob:
        fail(f"{label}: missing")
        return
    if not blob.startswith(b"\x1f\x8b"):
        fail(f"{label}: not gzip (rebuild with build-deb.py)")
        return
    with tarfile.open(fileobj=io.BytesIO(gzip.decompress(blob)), mode="r:") as archive:
        for member in archive.getmembers():
            payload = archive.extractfile(member).read() if member.isfile() else b""
            yield member, payload


def check_manifest(version):
    file_name = f"dshgo-helper_{version}_iphoneos-arm64.deb"
    try:
        manifest = json.loads(read_text(MANIFEST))
    except Exception as error:  # noqa: BLE001 - report and keep going
        fail(f"manifest unreadable: {error}")
        return
    packages = manifest.get("packages") or []
    helper = next((item for item in packages if item.get("package") == "com.dshgo.hosthelper"), None)
    if helper is None:
        fail("manifest has no com.dshgo.hosthelper entry")
        return
    if helper.get("version") != version:
        fail(f"manifest version {helper.get('version')} != deb version {version}")
    url = helper.get("url") or ""
    if not url.endswith("/" + file_name):
        fail(f"manifest url does not point at {file_name}: {url}")
    if not url.startswith("https://github.com/"):
        fail(f"manifest url is not a GitHub release url: {url}")
    if helper.get("mirrors"):
        fail("manifest hardcodes mirrors; proxies are built from the url at runtime")
    try:
        if open(MANIFEST, "rb").read() != open(MANIFEST_ASSET, "rb").read():
            fail("app/assets/helper/host-packages.json differs from market/host-packages.json")
    except OSError as error:
        fail(f"bundled manifest unreadable: {error}")


def check_no_bundle():
    if os.path.isfile(BUNDLED_DEB):
        fail("app/assets still contains a bundled .deb; the market must download it from the release")
    text = read_text(HOST_PACKAGES)
    if "dshgo-helper.deb" in text:
        fail("host_packages.dart still references a bundled deb")
    for proxy in PROXIES:
        if proxy not in text:
            fail(f"host_packages.dart is missing proxy {proxy}")
    market_text = read_text(MARKET_TAB)
    if "rootBundle" in market_text:
        fail("market_tab.dart still falls back to a bundled asset")


def main():
    build_text = read_text(BUILD)
    source_text = read_text(SOURCE)
    postinst_text = read_text(POSTINST)

    build_version = version_from(r'^VERSION\s*=\s*"([^"]+)"', build_text, "build-deb.py")
    source_version = version_from(r'^#define\s+VERSION\s+"([^"]+)"', source_text, "hosthelper.c")
    if build_version and source_version and build_version != source_version:
        fail(f"version drift: build-deb.py {build_version} != hosthelper.c {source_version}")
    version = build_version or source_version
    if not version:
        return report()

    tool_deb = os.path.join(HERE, f"dshgo-helper_{version}_iphoneos-arm64.deb")
    if not os.path.isfile(tool_deb):
        fail(f"tool deb missing: {tool_deb}")
    check_no_bundle()
    check_manifest(version)
    if PROBLEMS:
        return report()

    tool = open(tool_deb, "rb").read()
    tool_sha = hashlib.sha256(tool).hexdigest()

    control_blob = data_blob = None
    for name, blob in ar_members(tool):
        if name == "control.tar.gz":
            control_blob = blob
        elif name == "data.tar.gz":
            data_blob = blob
    if control_blob is None:
        fail("control.tar.gz missing")
    if data_blob is None:
        fail("data.tar.gz missing")
    if PROBLEMS:
        return report()

    control = ""
    for member, payload in tar_entries(control_blob, "control.tar.gz"):
        if member.name.endswith("control"):
            control = payload.decode("utf-8", "replace")
    if f"Version: {version}" not in control:
        fail(f"control Version is not {version}")
    if "Architecture: iphoneos-arm64" not in control:
        fail("control Architecture is not iphoneos-arm64")

    expected = "./var/jb/Library/DSHGoHostHelper/dshgo-hosthelper"
    found = None
    for member, payload in tar_entries(data_blob, "data.tar.gz"):
        name = member.name
        if name.startswith("./rootfs"):
            fail(f"data path would hit the read-only real root: {name}")
        if name in ("./usr/libexec/dshgo-hosthelper", "./Library/DSHGoHostHelper/dshgo-hosthelper"):
            fail(f"data path is not rootless: {name}")
        if name == expected:
            found = (member, payload)
    if not found:
        fail(f"data path missing: {expected}")
    else:
        member, payload = found
        if (member.mode & 0o777) != 0o755:
            fail(f"binary mode is {oct(member.mode & 0o777)}, not 0755")
        if version.encode() not in payload:
            fail(f"binary does not contain version {version}")
        try:
            if payload != open(BINARY, "rb").read():
                fail("deb binary differs from the rebuilt hosthelper")
        except OSError as error:
            fail(f"rebuilt hosthelper unreadable: {error}")

    if "${JB#/rootfs}" not in postinst_text:
        fail("postinst does not strip /rootfs")
    if 'BIN="$JB/Library/DSHGoHostHelper/dshgo-hosthelper"' not in postinst_text:
        fail("postinst does not point BIN at the real Library path")
    if "<key>ProgramArguments</key><array><string>$BIN</string></array>" not in postinst_text:
        fail("postinst plist does not use the normalized BIN")
    if "user/501" not in postinst_text:
        fail("postinst does not bootstrap user/501")

    if not PROBLEMS:
        print(f"helper package ok: version {version}")
        print(f"  deb sha256 {tool_sha}")
        print(f"  deb data {expected}")
        print("  market: direct url + proxies " + ", ".join(p.strip("/") for p in PROXIES))
    return report()


def report():
    if PROBLEMS:
        for problem in PROBLEMS:
            print("FAIL: " + problem, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
