#!/usr/bin/env python3
"""Verify the root helper package shipped as an App asset matches its source.

Runs on the Ubuntu build job; needs no clang, ldid or Apple SDK. It catches the
drift that matters for the IPA: a rebuilt source with a stale committed deb, a
deb whose data path RootHidePatcher would rewrite to /rootfs, or a postinst
that writes /rootfs into the LaunchDaemon.
"""
import gzip
import hashlib
import io
import os
import re
import sys
import tarfile

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
APP_ASSET = os.path.join(REPO, "app", "assets", "helper", "dshgo-helper.deb")
MARKET = os.path.join(REPO, "app", "lib", "ui", "plugins", "market_tab.dart")
BUILD = os.path.join(HERE, "build-deb.py")
SOURCE = os.path.join(HERE, "hosthelper.c")
POSTINST = os.path.join(HERE, "postinst.sh")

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


def main():
    build_text = read_text(BUILD)
    source_text = read_text(SOURCE)
    postinst_text = read_text(POSTINST)
    market_text = read_text(MARKET)

    build_version = version_from(r'^VERSION\s*=\s*"([^"]+)"', build_text, "build-deb.py")
    source_version = version_from(r'^#define\s+VERSION\s+"([^"]+)"', source_text, "hosthelper.c")
    if build_version and source_version and build_version != source_version:
        fail(f"version drift: build-deb.py {build_version} != hosthelper.c {source_version}")
    version = build_version or source_version
    if not version:
        return report()

    tool_deb = os.path.join(HERE, f"dshgo-helper_{version}_iphoneos-arm64.deb")
    for path, label in ((APP_ASSET, "app asset"), (tool_deb, "tool deb")):
        if not os.path.isfile(path):
            fail(f"{label} missing: {path}")
    if PROBLEMS:
        return report()

    asset = open(APP_ASSET, "rb").read()
    tool = open(tool_deb, "rb").read()
    asset_sha = hashlib.sha256(asset).hexdigest()
    tool_sha = hashlib.sha256(tool).hexdigest()
    if asset_sha != tool_sha:
        fail(f"asset drift: app={asset_sha} tool={tool_sha}")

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

    if "${JB#/rootfs}" not in postinst_text:
        fail("postinst does not strip /rootfs")
    if 'BIN="$JB/Library/DSHGoHostHelper/dshgo-hosthelper"' not in postinst_text:
        fail("postinst does not point BIN at the real Library path")
    if "<key>ProgramArguments</key><array><string>$BIN</string></array>" not in postinst_text:
        fail("postinst plist does not use the normalized BIN")
    if "user/501" not in postinst_text:
        fail("postinst does not bootstrap user/501")

    if f"dshgo-helper_{version}_iphoneos-arm64.deb" not in market_text:
        fail("market_tab.dart fallback URL does not point at this version")

    if not PROBLEMS:
        print(f"helper package ok: version {version}")
        print(f"  asset sha256 {asset_sha}")
        print(f"  deb data {expected}")
    return report()


def report():
    if PROBLEMS:
        for problem in PROBLEMS:
            print("FAIL: " + problem, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
