#!/bin/sh
# Build and sign the host helper as a fat arm64/arm64e Mach-O.
#
# Works with an Xcode toolchain (macOS CI) and with the on-device Codex/Theos
# runtime (no Xcode). The result is what build-deb.py packages.
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
OUT="${OUT:-$HERE/hosthelper}"
TMP="/tmp/dshgo-helper-build.$$"
LDDIR="/tmp/dshgo-helper-ld.$$"
mkdir -p "$TMP" "$LDDIR"
trap 'rm -rf "$TMP" "$LDDIR"' EXIT INT TERM

find_first() {
    for candidate in "$@"; do
        [ -n "$candidate" ] || continue
        if [ -x "$candidate" ]; then echo "$candidate"; return 0; fi
    done
    return 1
}

CLANG="${CLANG:-}"
if [ -z "$CLANG" ]; then
    CLANG=$(find_first "$(command -v clang 2>/dev/null || true)" \
        /var/containers/Bundle/Application/*/CodexApp.app/ManagedRuntimes/ollvm/bin/clang \
        /var/containers/Bundle/Application/*/CodexApp.app/TheosRuntime/usr/bin/clang-16 2>/dev/null || true)
fi
[ -n "$CLANG" ] || { echo "clang not found; set CLANG=/path/to/clang" >&2; exit 1; }

SDKROOT="${SDKROOT:-}"
if [ -z "$SDKROOT" ] && command -v xcrun >/dev/null 2>&1; then
    SDKROOT=$(xcrun --sdk iphoneos --show-sdk-path 2>/dev/null || true)
fi
if [ -z "$SDKROOT" ]; then
    for candidate in /var/containers/Bundle/Application/*/CodexApp.app/TheosRuntime/theos/sdks/iPhoneOS*.sdk \
                     /var/containers/Bundle/Application/*/CodexApp.app/TheosRuntime/usr/share/SDKs/iPhoneOS.sdk; do
        if [ -d "$candidate" ]; then SDKROOT="$candidate"; fi
    done
fi
[ -n "$SDKROOT" ] || { echo "iOS SDK not found; set SDKROOT" >&2; exit 1; }

LDID="${LDID:-}"
if [ -z "$LDID" ]; then
    LDID=$(find_first "$(command -v ldid 2>/dev/null || true)" \
        /var/containers/Bundle/Application/*/CodexApp.app/TheosRuntime/usr/bin/ldid \
        /var/containers/Bundle/Application/.jbroot-*/usr/bin/ldid 2>/dev/null || true)
fi
[ -n "$LDID" ] || { echo "ldid not found; set LDID=/path/to/ldid" >&2; exit 1; }

LIPO="${LIPO:-}"
if [ -z "$LIPO" ]; then
    LIPO=$(find_first "$(command -v lipo 2>/dev/null || true)" \
        /var/containers/Bundle/Application/*/CodexApp.app/TheosRuntime/usr/bin/lipo 2>/dev/null || true)
fi
[ -n "$LIPO" ] || { echo "lipo not found; set LIPO=/path/to/lipo" >&2; exit 1; }

# On-device clang has no default sysroot and does not know where ld64 lives.
BFLAGS=""
if ! command -v xcrun >/dev/null 2>&1; then
    for candidate in /var/containers/Bundle/Application/*/CodexApp.app/TheosRuntime/usr/bin/ld64 \
                     /var/containers/Bundle/Application/*/CodexApp.app/TheosRuntime/usr/bin/ld; do
        if [ -x "$candidate" ]; then
            ln -sf "$candidate" "$LDDIR/ld"
            BFLAGS="-B $LDDIR"
            break
        fi
    done
fi

COMMON="-isysroot $SDKROOT -O2 -Wall -Wextra -Wno-unused-parameter"

# shellcheck disable=SC2086
"$CLANG" $BFLAGS -target arm64-apple-ios15.0 $COMMON "$HERE/hosthelper.c" -o "$TMP/arm64"
# shellcheck disable=SC2086
"$CLANG" $BFLAGS -target arm64e-apple-ios15.0 $COMMON "$HERE/hosthelper.c" -o "$TMP/arm64e"
"$LIPO" -create "$TMP/arm64" "$TMP/arm64e" -output "$OUT"
"$LDID" -S"$HERE/hosthelper.entitlements" "$OUT"
echo "built $OUT"
"$LIPO" -info "$OUT"
