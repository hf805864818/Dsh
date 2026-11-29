#!/usr/bin/env python3
"""Build the DSH Go host-helper .deb without dpkg-deb.

The package carries one self-contained Mach-O (arm64 + arm64e) and three
maintainer scripts. There is no Python dependency: on a RootHide bootstrap the
daemon's PATH has no python3, which is why the 1.0.x script package never
started.

Layout, for a RootHide/rootless bootstrap:
  /Library/DSHGoHostHelper/dshgo-hosthelper -> <jbroot>/Library/DSHGoHostHelper/dshgo-hosthelper
  /Library/LaunchDaemons/<pkg>.plist -> written by postinst (also the real path)

Everything is deterministic (fixed mtime, uid/gid 0), so the same inputs give
the same archive.
"""
import io
import os
import sys
import tarfile

HERE = os.path.dirname(os.path.abspath(__file__))
VERSION = "1.1.5"
PKG = "com.dshgo.hosthelper"
ARCH = "iphoneos-arm64"
BINARY = os.path.join(HERE, "hosthelper")
OUT = os.path.join(HERE, "dshgo-helper_%s_%s.deb" % (VERSION, ARCH))

CONTROL = """Package: %s
Name: DSH Go Host Helper
Version: %s
Architecture: %s
Maintainer: hf805864818
Author: DSH Go
Section: Tweaks
Priority: optional
Installed-Size: %d
Description: Root Unix-socket helper for DSH Go full access.
 The helper runs as a LaunchDaemon outside the App sandbox and serves host
 file and process operations over a Unix socket inside the DSH Go container.
 It is a self-contained Mach-O binary and does not need python3.
"""


def add(tar, name, data, mode=0o644):
    info = tarfile.TarInfo(name)
    info.size = len(data)
    info.mode = mode
    info.uid = 0
    info.gid = 0
    info.uname = "root"
    info.gname = "wheel"
    info.mtime = 0
    tar.addfile(info, io.BytesIO(data))


def add_dir(tar, name, mode=0o755):
    info = tarfile.TarInfo(name)
    info.type = tarfile.DIRTYPE
    info.mode = mode
    info.uid = 0
    info.gid = 0
    info.uname = "root"
    info.gname = "wheel"
    info.mtime = 0
    tar.addfile(info)


def tar_gz(entries):
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w:gz", compresslevel=9, format=tarfile.GNU_FORMAT) as tar:
        for item in entries:
            if item[1] is None:
                add_dir(tar, item[0], item[2] if len(item) > 2 else 0o755)
            else:
                add(tar, item[0], item[1], item[2] if len(item) > 2 else 0o644)
    return buffer.getvalue()


def ar_member(name, data):
    header = "%-16s%-12d%-6d%-6d%-8o%-10d`\n" % (name, 0, 0, 0, 0o100644, len(data))
    member = header.encode("ascii") + data
    if len(data) % 2:
        member += b"\n"
    return member


def script(name):
    with open(os.path.join(HERE, name), "rb") as handle:
        return handle.read()


def main():
    if not os.path.isfile(BINARY):
        sys.exit("missing signed binary: %s (run build-helper.sh first)" % BINARY)
    with open(BINARY, "rb") as handle:
        binary = handle.read()
    installed_kb = (len(binary) + 1023) // 1024
    # Rootless convention: /var/jb/... so RootHidePatcher recognises the
    # package as rootless and strips the prefix instead of rewriting it to
    # ./rootfs/... (the read-only real root).
    data_tar = tar_gz([
        ("./var/", None, 0o755),
        ("./var/jb/", None, 0o755),
        ("./var/jb/Library/", None, 0o755),
        ("./var/jb/Library/DSHGoHostHelper/", None, 0o755),
        ("./var/jb/Library/DSHGoHostHelper/dshgo-hosthelper", binary, 0o755),
    ])
    control_tar = tar_gz([
        ("./control", (CONTROL % (PKG, VERSION, ARCH, installed_kb)).encode(), 0o644),
        ("./postinst", script("postinst.sh"), 0o755),
        ("./prerm", script("prerm.sh"), 0o755),
        ("./postrm", script("postrm.sh"), 0o755),
    ])
    deb = b"!<arch>\n"
    deb += ar_member("debian-binary", b"2.0\n")
    deb += ar_member("control.tar.gz", control_tar)
    deb += ar_member("data.tar.gz", data_tar)
    with open(OUT, "wb") as handle:
        handle.write(deb)
    print(OUT)
    print("size", len(deb))
    print("binary", len(binary), "bytes")


if __name__ == "__main__":
    main()
