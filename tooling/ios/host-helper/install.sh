#!/bin/sh
# Install the DSH Go root helper without dpkg (Filza / NewTerm / SSH).
# Run as root from the directory that contains dshgo-hosthelper:
#   sh install.sh
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
if [ "$(id -u)" != "0" ]; then
    echo "install.sh must run as root" >&2
    exit 1
fi

JB=""
for d in /private/var/containers/Bundle/Application/.jbroot-* \
         /var/containers/Bundle/Application/.jbroot-* \
         /var/jb; do
    if [ -d "$d/Library/LaunchDaemons" ]; then JB="$d"; break; fi
done
if [ -z "$JB" ]; then
    echo "no RootHide/rootless bootstrap found" >&2
    exit 1
fi

SRC="$HERE/dshgo-hosthelper"
if [ ! -x "$SRC" ]; then
    echo "missing $SRC (keep it next to install.sh)" >&2
    exit 1
fi

mkdir -p "$JB/Library/DSHGoHostHelper" "$JB/Library/LaunchDaemons" "$JB/var/log"
cp "$SRC" "$JB/Library/DSHGoHostHelper/dshgo-hosthelper"
chmod 755 "$JB/Library/DSHGoHostHelper/dshgo-hosthelper"
chown 0:0 "$JB/Library/DSHGoHostHelper/dshgo-hosthelper" 2>/dev/null || true

PKG=com.dshgo.hosthelper
PLIST="$JB/Library/LaunchDaemons/$PKG.plist"
cat >"$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$PKG</string>
  <key>ProgramArguments</key><array><string>$JB/Library/DSHGoHostHelper/dshgo-hosthelper</string></array>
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
chmod 644 "$PLIST"
chown 0:0 "$PLIST" 2>/dev/null || true

LCTL=""
for l in /bin/launchctl /usr/bin/launchctl "$JB/bin/launchctl" "$JB/usr/bin/launchctl"; do
    if [ -x "$l" ]; then LCTL="$l"; break; fi
done
[ -n "$LCTL" ] || { echo "launchctl not found" >&2; exit 1; }

for d in system user/501; do
    "$LCTL" bootout "$d/$PKG" >/dev/null 2>&1 || true
done
if ! "$LCTL" bootstrap system "$PLIST" 2>/dev/null; then
    "$LCTL" bootstrap user/501 "$PLIST" 2>/dev/null || "$LCTL" load -w "$PLIST" || true
fi
for d in system user/501; do
    "$LCTL" enable "$d/$PKG" >/dev/null 2>&1 || true
    "$LCTL" kickstart -k "$d/$PKG" >/dev/null 2>&1 || true
done

Running=0
for _ in 1 2 3 4 5 6 7 8 9 10; do
    for d in system user/501; do
        case "$("$LCTL" print "$d/$PKG" 2>/dev/null)" in
            *"state = running"*) Running=1; break ;;
        esac
    done
    [ "$Running" = 1 ] && break
    sleep 1 2>/dev/null || true
done

echo "installed $JB/Library/DSHGoHostHelper/dshgo-hosthelper"
if [ "$Running" = 1 ]; then
    echo "daemon $PKG is running"
else
    echo "daemon $PKG is not running yet; check $JB/var/log/dshgo-hosthelper.log"
fi
