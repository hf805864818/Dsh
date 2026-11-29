#!/usr/bin/env python3
"""Build the DSH Go host-helper .deb without dpkg-deb.

The package carries one self-contained Mach-O (arm64 + arm64e) and three
maintainer scripts. There is no Python dependency: on a RootHide bootstrap the
daemon's PATH has no python3, which is why the 1.0.x script package never
started.

Layout, for a RootHide/rootless bootstrap:
  /usr/libexec/dshgo-hosthelper      -> <jbroot>/usr/libexec/dshgo-hosthelper
  /Library/LaunchDaemons/<pkg>.plist -> written by postinst into <jbroot>

Everything is deterministic (fixed mtime, uid/gid 0), so the same inputs give
the same archive.
"""
import io
import os
import sys
import tarfile

HERE = os.path.dirname(os.path.abspath(__file__))
VERSION = "1.1.0"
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

POSTINST = r'''#!/bin/sh
# RootHide / rootless installer. dpkg unpacks data relative to the bootstrap,
# so /usr/libexec/dshgo-hosthelper lands in <jbroot>/usr/libexec. launchd needs
# the real <jbroot> path in ProgramArguments; /var/jb and /Library are not the
# directories it reads on RootHide.
set -u
PKG=com.dshgo.hosthelper
LOG=/tmp/dshgo-hosthelper-install.log
log() {
    echo "[dshgo-hosthelper] $*" 2>/dev/null || true
    echo "[dshgo-hosthelper] $*" >>"$LOG" 2>/dev/null || true
}

JB=""
for d in /private/var/containers/Bundle/Application/.jbroot-* \
         /var/containers/Bundle/Application/.jbroot-* \
         /var/jb; do
    if [ -d "$d/Library/LaunchDaemons" ]; then JB="$d"; break; fi
done
if [ -z "$JB" ]; then
    log "ERROR: no RootHide/rootless bootstrap found"
    exit 1
fi

BIN="$JB/usr/libexec/dshgo-hosthelper"
if [ ! -x "$BIN" ]; then
    BIN=/usr/libexec/dshgo-hosthelper
fi
if [ ! -x "$BIN" ]; then
    log "ERROR: helper binary missing at $JB/usr/libexec/dshgo-hosthelper"
    exit 1
fi

mkdir -p "$JB/Library/LaunchDaemons" "$JB/var/log" 2>/dev/null || true
PLIST="$JB/Library/LaunchDaemons/$PKG.plist"
cat >"$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$PKG</string>
  <key>ProgramArguments</key><array><string>$BIN</string></array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>HOME</key><string>/var/root</string>
    <key>PATH</key><string>$JB/usr/local/bin:$JB/usr/bin:$JB/bin:$JB/usr/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>5</integer>
  <key>ProcessType</key><string>Background</string>
  <key>StandardOutPath</key><string>$JB/var/log/dshgo-hosthelper.log</string>
  <key>StandardErrorPath</key><string>$JB/var/log/dshgo-hosthelper.log</string>
  <key>UserName</key><string>root</string>
</dict>
</plist>
EOF
chown 0:0 "$PLIST" 2>/dev/null || true
chmod 644 "$PLIST" 2>/dev/null || true

LCTL=""
for l in /usr/bin/launchctl /bin/launchctl "$JB/usr/bin/launchctl" "$JB/bin/launchctl"; do
    if [ -x "$l" ]; then LCTL="$l"; break; fi
done
if [ -z "$LCTL" ]; then
    log "ERROR: launchctl not found"
    exit 1
fi

"$LCTL" bootout system/$PKG >/dev/null 2>&1 || true
"$LCTL" bootout user/501/$PKG >/dev/null 2>&1 || true
if ! "$LCTL" bootstrap system "$PLIST" >>"$LOG" 2>&1; then
    "$LCTL" load -w "$PLIST" >>"$LOG" 2>&1 || true
fi
"$LCTL" enable system/$PKG >>"$LOG" 2>&1 || true
"$LCTL" kickstart -k system/$PKG >>"$LOG" 2>&1 || true

SLEEP=""
for s in "$JB/usr/bin/sleep" /usr/bin/sleep /bin/sleep; do
    if [ -x "$s" ]; then SLEEP="$s"; break; fi
done

RUNNING=0
for _ in 1 2 3 4 5 6 7 8 9 10; do
    case "$("$LCTL" print system/$PKG 2>/dev/null)" in
        *"state = running"*) RUNNING=1; break ;;
    esac
    if [ -n "$SLEEP" ]; then "$SLEEP" 1 2>/dev/null || true; fi
done

if [ "$RUNNING" = 1 ]; then
    log "daemon running: $BIN"
else
    log "WARNING: com.dshgo.hosthelper is not running; see /tmp/dshgo-helper.log"
fi
exit 0
'''

PRERM = r'''#!/bin/sh
set -u
PKG=com.dshgo.hosthelper
JB=""
for d in /private/var/containers/Bundle/Application/.jbroot-* \
         /var/containers/Bundle/Application/.jbroot-* \
         /var/jb; do
    if [ -d "$d/Library/LaunchDaemons" ]; then JB="$d"; break; fi
done
for l in /usr/bin/launchctl /bin/launchctl ${JB:+"$JB/usr/bin/launchctl"} ${JB:+"$JB/bin/launchctl"}; do
    if [ -x "$l" ]; then
        "$l" bootout system/$PKG >/dev/null 2>&1 || true
        "$l" bootout user/501/$PKG >/dev/null 2>&1 || true
    fi
done
exit 0
'''

POSTRM = r'''#!/bin/sh
set -u
PKG=com.dshgo.hosthelper
JB=""
for d in /private/var/containers/Bundle/Application/.jbroot-* \
         /var/containers/Bundle/Application/.jbroot-* \
         /var/jb; do
    if [ -d "$d/Library/LaunchDaemons" ]; then JB="$d"; break; fi
done
if [ "$1" = "remove" ] || [ "$1" = "purge" ]; then
    if [ -n "$JB" ]; then
        rm -f "$JB/Library/LaunchDaemons/$PKG.plist" 2>/dev/null || true
        rm -f "$JB/var/log/dshgo-hosthelper.log" 2>/dev/null || true
    fi
    # A killed daemon leaves the socket behind; the App treats it as "installed".
    for base in /var/mobile/Containers/Data/Application /private/var/mobile/Containers/Data/Application; do
        [ -d "$base" ] || continue
        for d in "$base"/*; do
            [ -d "$d" ] || continue
            rm -f "$d/dshgo-helper.sock" 2>/dev/null || true
        done
    done
fi
exit 0
'''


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


def main():
    if not os.path.isfile(BINARY):
        sys.exit("missing signed binary: %s (run build-helper.sh first)" % BINARY)
    with open(BINARY, "rb") as handle:
        binary = handle.read()
    installed_kb = (len(binary) + 1023) // 1024
    data_tar = tar_gz([
        ("./usr/", None, 0o755),
        ("./usr/libexec/", None, 0o755),
        ("./usr/libexec/dshgo-hosthelper", binary, 0o755),
    ])
    control_tar = tar_gz([
        ("./control", (CONTROL % (PKG, VERSION, ARCH, installed_kb)).encode(), 0o644),
        ("./postinst", POSTINST.encode(), 0o755),
        ("./prerm", PRERM.encode(), 0o755),
        ("./postrm", POSTRM.encode(), 0o755),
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
