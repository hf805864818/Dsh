#!/usr/bin/env python3
"""Build the DSH Go host-helper .deb without dpkg-deb.

The package contains only scripts: the helper itself is Python and the deb
carries hosthelper.py.  Everything is deterministic (fixed mtime, uid/gid 0)
so the same source always produces the same archive.
"""
import io
import os
import sys
import tarfile

HERE = os.path.dirname(os.path.abspath(__file__))
VERSION = "1.0.1"
PKG = "com.dshgo.hosthelper"
ARCH = "all"
OUT = os.path.join(HERE, "dshgo-helper_%s_%s.deb" % (VERSION, ARCH))

DETECT_PYTHON = r'''
detect_python() {
  for candidate in "$JBROOT/usr/bin/python3" /usr/bin/python3 /usr/local/bin/python3; do
    if [ -x "$candidate" ]; then echo "$candidate"; return 0; fi
  done
  for candidate in /var/containers/Bundle/Application/*/*.app/PythonRuntime/python3; do
    if [ -x "$candidate" ]; then echo "$candidate"; return 0; fi
  done
  return 1
}
'''

CONTROL = """Package: %s
Name: DSH Go Host Helper
Version: %s
Architecture: %s
Maintainer: hf805864818
Author: DSH Go
Section: Tweaks
Depends: firmware (>= 15.0)
Description: Root Unix-socket helper for DSH Go full access.
 The helper runs as a LaunchDaemon outside the App sandbox and serves file
 and process operations over a Unix socket inside the DSH Go container.
""" % (PKG, VERSION, ARCH)

POSTINST = r'''#!/bin/sh
set -e
JBROOT="${JBROOT:-}"
if [ -z "$JBROOT" ]; then
  if [ -d /var/jb/Library ]; then
    JBROOT=/var/jb
  else
    JBROOT="$(ls -d /var/containers/Bundle/Application/.jbroot-* 2>/dev/null | head -n 1 || true)"
  fi
fi
DEST=/var/mobile/Documents/DSHGoHostHelper
mkdir -p "$DEST"
''' + DETECT_PYTHON + r'''
PY="$(detect_python || true)"
if [ -z "$PY" ]; then
  cat > "$DEST/INSTALL_FAILED.txt" <<TXT
DSH Go host helper was not started: no python3 found.

Install python3 from your jailbreak repo (Sileo: search "python3"),
then run the installer again. The App falls back to the sandboxed
build until the helper is running.
TXT
  echo "dshgo-hosthelper: python3 not found, daemon not loaded" >&2
  exit 1
fi

cat > "$DEST/run.sh" <<EOF
#!/bin/sh
exec "$PY" "$DEST/hosthelper.py"
EOF
chmod 755 "$DEST/run.sh"

if [ -z "$JBROOT" ] || [ ! -d "$JBROOT/Library/LaunchDaemons" ]; then
  echo "dshgo-hosthelper: LaunchDaemons directory not found (JBROOT=$JBROOT)" >&2
  exit 1
fi

PLIST="$JBROOT/Library/LaunchDaemons/com.dshgo.hosthelper.plist"
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.dshgo.hosthelper</string>
  <key>ProgramArguments</key>
  <array><string>$DEST/run.sh</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>/tmp/dshgo-helper.out</string>
  <key>StandardErrorPath</key><string>/tmp/dshgo-helper.err</string>
  <key>UserName</key><string>root</string>
</dict>
</plist>
EOF
chown 0:0 "$PLIST"
chmod 644 "$PLIST"
"$JBROOT/usr/bin/launchctl" unload "$PLIST" 2>/dev/null || true
"$JBROOT/usr/bin/launchctl" load -w "$PLIST" || true
"$JBROOT/usr/bin/launchctl" kickstart -k system/com.dshgo.hosthelper || true
echo "dshgo-hosthelper: installed, interpreter $PY"
exit 0
'''

PRERM = r'''#!/bin/sh
JBROOT="${JBROOT:-}"
if [ -z "$JBROOT" ]; then
  if [ -d /var/jb/Library ]; then
    JBROOT=/var/jb
  else
    JBROOT="$(ls -d /var/containers/Bundle/Application/.jbroot-* 2>/dev/null | head -n 1 || true)"
  fi
fi
if [ -n "$JBROOT" ]; then
  "$JBROOT/usr/bin/launchctl" unload "$JBROOT/Library/LaunchDaemons/com.dshgo.hosthelper.plist" 2>/dev/null || true
fi
exit 0
'''

POSTRM = r'''#!/bin/sh
JBROOT="${JBROOT:-}"
if [ -z "$JBROOT" ]; then
  if [ -d /var/jb/Library ]; then
    JBROOT=/var/jb
  else
    JBROOT="$(ls -d /var/containers/Bundle/Application/.jbroot-* 2>/dev/null | head -n 1 || true)"
  fi
fi
if [ "$1" = "remove" ] || [ "$1" = "purge" ]; then
  if [ -n "$JBROOT" ]; then
    rm -f "$JBROOT/Library/LaunchDaemons/com.dshgo.hosthelper.plist"
  fi
  rm -rf /var/mobile/Documents/DSHGoHostHelper
fi
exit 0
'''


def add_bytes(tar, name, data, mode=0o644):
    info = tarfile.TarInfo(name)
    info.size = len(data)
    info.mode = mode
    info.uid = 0
    info.gid = 0
    info.uname = "root"
    info.gname = "wheel"
    info.mtime = 0
    tar.addfile(info, io.BytesIO(data))


def tar_gz(entries):
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w:gz", compresslevel=9, format=tarfile.GNU_FORMAT) as tar:
        for name, data, mode in entries:
            add_bytes(tar, name, data, mode)
    return buffer.getvalue()


def ar_member(name, data):
    header = "%-16s%-12d%-6d%-6d%-8o%-10d`\n" % (name, 0, 0, 0, 0o100644, len(data))
    member = header.encode("ascii") + data
    if len(data) % 2:
        member += b"\n"
    return member


def main():
    source = os.path.join(HERE, "hosthelper.py")
    with open(source, "rb") as handle:
        helper = handle.read()
    data_tar = tar_gz([
        ("./var/mobile/Documents/DSHGoHostHelper/hosthelper.py", helper, 0o644),
    ])
    control_tar = tar_gz([
        ("./control", CONTROL.encode(), 0o644),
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


if __name__ == "__main__":
    main()
