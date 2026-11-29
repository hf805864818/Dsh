#!/bin/sh
set -u
PKG=com.dshgo.hosthelper
JB=""
for d in /private/var/containers/Bundle/Application/.jbroot-* \
         /var/containers/Bundle/Application/.jbroot-* \
         /var/jb; do
    if [ -d "$d/Library/LaunchDaemons" ]; then JB="$d"; break; fi
done
if [ "${1:-}" = "remove" ] || [ "${1:-}" = "purge" ]; then
    rm -f "/Library/LaunchDaemons/$PKG.plist" 2>/dev/null || true
    if [ -n "$JB" ]; then
        rm -f "$JB/Library/LaunchDaemons/$PKG.plist" 2>/dev/null || true
        rm -f "$JB/var/log/dshgo-hosthelper.log" 2>/dev/null || true
        rm -f "$JB/Library/DSHGoHostHelper/dshgo-hosthelper" 2>/dev/null || true
        rmdir "$JB/Library/DSHGoHostHelper" 2>/dev/null || true
    fi
    # The daemon's SIGTERM handler unlinks every socket it created. This is a
    # best-effort cleanup for a daemon that died before it could do that.
    for base in /var/mobile/Containers/Data/Application /private/var/mobile/Containers/Data/Application; do
        [ -d "$base" ] || continue
        for d in "$base"/*; do
            [ -d "$d" ] || continue
            rm -f "$d/dshgo-helper.sock" 2>/dev/null || true
        done
    done
fi
exit 0
