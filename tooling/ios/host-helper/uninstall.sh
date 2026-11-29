#!/bin/sh
# Remove the DSH Go root helper installed by install.sh or the .deb.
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

if [ -n "$JB" ]; then
    rm -f "$JB/Library/LaunchDaemons/$PKG.plist"
    rm -f "$JB/Library/DSHGoHostHelper/dshgo-hosthelper"
    rmdir "$JB/Library/DSHGoHostHelper" 2>/dev/null || true
    rm -f "$JB/var/log/dshgo-hosthelper.log"
fi

for base in /var/mobile/Containers/Data/Application /private/var/mobile/Containers/Data/Application; do
    [ -d "$base" ] || continue
    for d in "$base"/*; do
        [ -d "$d" ] || continue
        rm -f "$d/dshgo-helper.sock"
    done
done

echo "removed $PKG"
