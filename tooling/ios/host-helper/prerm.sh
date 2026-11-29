#!/bin/sh
set -u
PKG=com.dshgo.hosthelper
JB=""
for d in /private/var/containers/Bundle/Application/.jbroot-* \
         /var/containers/Bundle/Application/.jbroot-* \
         /var/jb; do
    if [ -d "$d/Library/LaunchDaemons" ]; then JB="$d"; break; fi
done
for l in /bin/launchctl /usr/bin/launchctl ${JB:+"$JB/bin/launchctl"} ${JB:+"$JB/usr/bin/launchctl"}; do
    if [ -x "$l" ]; then
        for domain in system user/501; do
            "$l" bootout "$domain/$PKG" >/dev/null 2>&1 || true
        done
    fi
done
exit 0
