#!/bin/sh
# Install the root Unix-socket host helper on a RootHide/rootless jailbreak.
# Run as root after installing DSH Go:
#   sh tooling/ios/host-helper/install.sh
set -e
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
JBROOT="$(ls -d /var/containers/Bundle/Application/.jbroot-* 2>/dev/null | head -n 1)"
[ -n "$JBROOT" ] || JBROOT=/var/jb
DEST=/var/mobile/Documents/DSHGoHostHelper
mkdir -p "$DEST"
cat "$ROOT/tooling/ios/host-helper/hosthelper.py" > "$DEST/hosthelper.py"
PY="$(command -v python3 || true)"
[ -n "$PY" ] || { echo "python3 not found" >&2; exit 1; }
PLIST="$JBROOT/Library/LaunchDaemons/com.dshgo.hosthelper.plist"
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.dshgo.hosthelper</string>
  <key>ProgramArguments</key>
  <array>
    <string>$PY</string>
    <string>$DEST/hosthelper.py</string>
  </array>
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
echo "installed $DEST/hosthelper.py and $PLIST"
