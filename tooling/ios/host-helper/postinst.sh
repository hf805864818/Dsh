#!/bin/sh
# RootHide runs maintainer scripts with "/" = the bootstrap. The plist path
# that works there is /Library/LaunchDaemons (which is <jbroot>/Library/... in
# the real view); ProgramArguments still needs the real <jbroot> path because
# launchd runs outside the bootstrap. Writing only the real path is what made
# the previous package fail on some bootstraps.
set -u
PKG=com.dshgo.hosthelper
LOG=/tmp/dshgo-hosthelper-install.log
log() {
    echo "[dshgo-hosthelper] $*" 2>/dev/null || true
    echo "[dshgo-hosthelper] $*" >>"$LOG" 2>/dev/null || true
}

JB_RAW=""
for d in /private/var/containers/Bundle/Application/.jbroot-* \
         /var/containers/Bundle/Application/.jbroot-* \
         /var/jb; do
    if [ -d "$d/Library/LaunchDaemons" ]; then JB_RAW="$d"; break; fi
done
if [ -z "$JB_RAW" ]; then
    log "ERROR: no RootHide/rootless bootstrap found"
    exit 1
fi

# Relaxin/RootHide maintainer scripts see the real root at /rootfs. launchd
# runs in the real view, where /rootfs does not exist, so ProgramArguments
# must use the real path. Keep the raw path for checks inside this view.
JB="$JB_RAW"
case "$JB" in
    /rootfs/*) JB="${JB#/rootfs}" ;;
esac
log "bootstrap raw=$JB_RAW real=$JB"

BIN="$JB/Library/DSHGoHostHelper/dshgo-hosthelper"
BIN_CHECK="$JB_RAW/Library/DSHGoHostHelper/dshgo-hosthelper"
if [ ! -x "$BIN_CHECK" ] && [ -x "/rootfs$JB/Library/DSHGoHostHelper/dshgo-hosthelper" ]; then
    BIN_CHECK="/rootfs$JB/Library/DSHGoHostHelper/dshgo-hosthelper"
fi
if [ ! -x "$BIN_CHECK" ] && [ -x "$JB_RAW/var/jb/Library/DSHGoHostHelper/dshgo-hosthelper" ]; then
    BIN="$JB/var/jb/Library/DSHGoHostHelper/dshgo-hosthelper"
    BIN_CHECK="$JB_RAW/var/jb/Library/DSHGoHostHelper/dshgo-hosthelper"
fi
if [ ! -x "$BIN_CHECK" ]; then
    chmod 755 "$BIN_CHECK" 2>/dev/null || true
fi
if [ ! -x "$BIN_CHECK" ]; then
    log "ERROR: helper binary missing (real=$BIN check=$BIN_CHECK)"
    exit 1
fi

mkdir -p "$JB_RAW/var/log" "$JB/var/log" /var/log 2>/dev/null || true

write_plist() {
    plist="$1"
    mkdir -p "$(dirname "$plist")" 2>/dev/null || return 1
    cat >"$plist" <<EOF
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
    chown 0:0 "$plist" 2>/dev/null || true
    chmod 644 "$plist" 2>/dev/null || true
    return 0
}

PLISTS=""
for p in "/Library/LaunchDaemons/$PKG.plist" "$JB_RAW/Library/LaunchDaemons/$PKG.plist"; do
    if write_plist "$p"; then PLISTS="$PLISTS $p"; fi
done

LCTL=""
for l in /bin/launchctl /usr/bin/launchctl "$JB/bin/launchctl" "$JB/usr/bin/launchctl"; do
    if [ -x "$l" ]; then LCTL="$l"; break; fi
done
if [ -z "$LCTL" ]; then
    log "ERROR: launchctl not found"
    exit 1
fi

for d in system user/501; do
    "$LCTL" bootout "$d/$PKG" >/dev/null 2>&1 || true
done

REGISTERED=0
for p in $PLISTS; do
    [ -f "$p" ] || continue
    log "try $p"
    if "$LCTL" bootstrap system "$p" >>"$LOG" 2>&1; then REGISTERED=1; break; fi
    if "$LCTL" bootstrap user/501 "$p" >>"$LOG" 2>&1; then REGISTERED=1; break; fi
    if "$LCTL" load -w "$p" >>"$LOG" 2>&1; then REGISTERED=1; break; fi
done

for d in system user/501; do
    "$LCTL" enable "$d/$PKG" >>"$LOG" 2>&1 || true
    "$LCTL" kickstart -k "$d/$PKG" >>"$LOG" 2>&1 || true
done

SLEEP=""
for s in /bin/sleep /usr/bin/sleep "$JB/usr/bin/sleep"; do
    if [ -x "$s" ]; then SLEEP="$s"; break; fi
done

RUNNING=0
for _ in 1 2 3 4 5 6 7 8 9 10; do
    for d in system user/501; do
        case "$("$LCTL" print "$d/$PKG" 2>/dev/null)" in
            *"state = running"*) RUNNING=1; break ;;
        esac
    done
    if [ "$RUNNING" = 1 ]; then break; fi
    if [ -n "$SLEEP" ]; then "$SLEEP" 1 2>/dev/null || true; fi
done

if [ "$RUNNING" = 1 ]; then
    log "daemon running: $BIN"
elif [ "$REGISTERED" = 1 ]; then
    log "WARNING: registered but not running yet; see $JB/var/log/dshgo-hosthelper.log"
else
    log "WARNING: could not register com.dshgo.hosthelper; see $LOG"
fi
exit 0
