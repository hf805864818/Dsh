#!/usr/bin/env bash
# Builds the N-API owner separately from the iSH C kernel.
# build-guest-addon.sh iphoneos|iphonesimulator OUTPUT_DIR
# Produces unsigned DshGuestBridge.framework beside DshGuest.framework.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SDK="${1:?iphoneos or iphonesimulator}"
OUT="${2:?output directory}"
[[ $# == 2 ]] || { printf 'usage: build-guest-addon.sh SDK OUTPUT_DIR\n' >&2; exit 2; }
case "$SDK" in
  iphoneos) TARGET=arm64-apple-ios15.0; SLICE=ios-arm64; PLATFORM=iPhoneOS ;;
  iphonesimulator) TARGET=arm64-apple-ios15.0-simulator; SLICE=ios-arm64-simulator; PLATFORM=iPhoneSimulator ;;
  *) printf 'Unsupported SDK: %s\n' "$SDK" >&2; exit 2 ;;
esac
ENGINE="$ROOT/app/ios/Engine"
NATIVE="$ROOT/runtime/ios/guest/native"
NODE="$ENGINE/NodeMobile.xcframework/$SLICE"
[[ -f "$NODE/NodeMobile.framework/NodeMobile" && -f "$ENGINE/include/node/node_api.h" ]] || {
  printf 'Run tooling/ios/prepare-engine.sh first (matching NodeMobile SDK slice required)\n' >&2
  exit 1
}
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
# Serialise builds into the same output directory: the Xcode embed phase, engine
# smoke and a second Archive can target the same SDK, and a concurrent rm/compile
# used to race a reader that was linking or copying the same frameworks.
acquire_build_lock() { # $1: directory to lock; sets BUILD_LOCK
  BUILD_LOCK="$1.lock"
  if mkdir "$BUILD_LOCK" 2>/dev/null; then
    return 0
  fi
  printf 'Waiting for another build using %s to finish...\n' "$1" >&2
  waited=0
  while :; do
    if mkdir "$BUILD_LOCK" 2>/dev/null; then
      return 0
    fi
    age=$(( $(date +%s) - $(stat -f %m "$BUILD_LOCK" 2>/dev/null || echo "$(date +%s)") ))
    if [ "$age" -gt 10800 ]; then
      # Only an atomic rename may steal a stale lock; two waiters racing to
      # delete the directory outright could free it while a builder is live.
      trash="${BUILD_LOCK}.stale.$$"
      if mv "$BUILD_LOCK" "$trash" 2>/dev/null; then
        rm -rf "$trash"
        continue
      fi
    fi
    sleep 5
    waited=$((waited + 5))
    if [ "$waited" -ge 3600 ]; then
      printf 'Timed out waiting for %s\n' "$BUILD_LOCK" >&2
      return 1
    fi
  done
}
release_build_lock() {
  if [ -n "${BUILD_LOCK:-}" ]; then rm -rf "$BUILD_LOCK"; fi
}
acquire_build_lock "$OUT"
cleanup() {
  if [ -n "${WORK:-}" ]; then rm -rf "$WORK"; fi
  release_build_lock
}
trap cleanup EXIT
# This verifies the kernel receipt, sources and SDK before linking the owner.
# build-ish does not call this script: callers explicitly build both products.
"$ROOT/tooling/ios/build-ish.sh" "$SDK" "$OUT"
FRAMEWORK="$OUT/DshGuestBridge.framework"
SYSROOT="$(xcrun --sdk "$SDK" --show-sdk-path)"
CLANGXX="$(xcrun --sdk "$SDK" --find clang++)"
RECEIPT="$OUT/.guest-addon-build"
# The kernel has its own verified receipt. Cover every input used to link its
# N-API owner as well, and verify the products before reusing them.
IDENTITY="$(
  {
    printf '%s\n' "$TARGET" "$SDK" "$SYSROOT"
    cat "$ROOT/tooling/ios/build-guest-addon.sh" "$ROOT/runtime/ios/host/activity_clock_api.h" \
      "$NODE/NodeMobile.framework/NodeMobile" "$OUT/DshGuest.framework/DshGuest"
    find "$NATIVE" "$ENGINE/include/node" -type f | LC_ALL=C sort | while IFS= read -r file; do
      printf '%s\n' "${file#$ENGINE/}"
      cat "$file"
    done
    xcodebuild -version
    xcrun --sdk "$SDK" --show-sdk-version
    "$CLANGXX" --version
  } | shasum -a 256 | cut -d' ' -f1
)"
products() {
  (cd "$OUT" && shasum -a 256 DshGuestBridge.framework/DshGuestBridge DshGuestBridge.framework/Info.plist)
}
if [[ -s "$FRAMEWORK/DshGuestBridge" && -s "$FRAMEWORK/Info.plist" &&
      -f "$RECEIPT" && "$(head -n 1 "$RECEIPT")" == "$IDENTITY" &&
      "$(tail -n +2 "$RECEIPT")" == "$(products)" ]]; then
  printf 'Restored verified unsigned %s\n' "$FRAMEWORK"
  exit 0
fi
WORK="$(mktemp -d "$OUT/.guest-addon.XXXXXX")"
mkdir -p "$WORK/DshGuestBridge.framework"
"$CLANGXX" -target "$TARGET" -isysroot "$SYSROOT" -std=c++20 -stdlib=libc++ \
  -O2 -g0 -fPIC -fvisibility=hidden -fexceptions -frtti -DNAPI_VERSION=8 -DNODE_GYP_MODULE_NAME=dsh_guest_bridge \
  -I"$ENGINE/include/node" -I"$NATIVE" "$NATIVE/guest_addon.cc" \
  -dynamiclib -F"$NODE" -framework NodeMobile -F"$OUT" -framework DshGuest \
  -Wl,-rpath,@loader_path/.. -Wl,-rpath,@executable_path/Frameworks \
  -install_name @rpath/DshGuestBridge.framework/DshGuestBridge \
  -o "$WORK/DshGuestBridge.framework/DshGuestBridge"
python3 - "$WORK/DshGuestBridge.framework/Info.plist" "$PLATFORM" <<'PY'
import pathlib, plistlib, sys
pathlib.Path(sys.argv[1]).write_bytes(plistlib.dumps(dict(
    CFBundleExecutable='DshGuestBridge',
    CFBundleIdentifier='io.github.ccch1mneyyy.dshgo.guestbridge',
    CFBundleName='DshGuestBridge', CFBundlePackageType='FMWK',
    CFBundleShortVersionString='1.0', CFBundleVersion='1',
    MinimumOSVersion='15.0', CFBundleSupportedPlatforms=[sys.argv[2]])))
PY
{
  printf '%s\n' "$IDENTITY"
  (cd "$WORK" && shasum -a 256 DshGuestBridge.framework/DshGuestBridge DshGuestBridge.framework/Info.plist)
} >"$WORK/receipt"
rm -rf "$FRAMEWORK"
mv "$WORK/DshGuestBridge.framework" "$FRAMEWORK"
mv "$WORK/receipt" "$RECEIPT"
printf 'Built unsigned %s\n' "$FRAMEWORK"
