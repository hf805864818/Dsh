#!/usr/bin/env bash
# Compiles the engine's native pieces against the prepared NodeMobile.
#
#   tooling/ios/build-engine-native.sh iphoneos|iphonesimulator OUTPUT_DIR [extra compiler flags]
#
# Writes DshNodeHost.framework, DshFlock.framework and DshRequireBuiltin.framework
# to OUTPUT_DIR, unsigned. The iOS-specialized loader opens each framework executable.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
ENGINE="$ROOT/app/ios/Engine"
SDK="${1:?iphoneos or iphonesimulator}"
OUT="${2:?output directory}"
shift 2
[[ -f "$ENGINE/.ready" ]] || { printf 'Run tooling/ios/prepare-engine.sh first\n' >&2; exit 1; }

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
MIN_IOS=15.0
case "$SDK" in
  iphoneos) TARGET="arm64-apple-ios$MIN_IOS"; SLICE=ios-arm64 ;;
  iphonesimulator) TARGET="arm64-apple-ios$MIN_IOS-simulator"; SLICE=ios-arm64-simulator ;;
  *) printf 'Unknown SDK: %s\n' "$SDK" >&2; exit 1 ;;
esac
SYSROOT="$(xcrun --sdk "$SDK" --show-sdk-path)"
CLANG="$(xcrun --sdk "$SDK" --find clang)"
CLANGXX="$(xcrun --sdk "$SDK" --find clang++)"
FRAMEWORKS="$ENGINE/NodeMobile.xcframework/$SLICE"
[[ -d "$FRAMEWORKS/NodeMobile.framework" ]] || { printf 'NodeMobile has no %s slice\n' "$SLICE" >&2; exit 1; }

COMMON=(-target "$TARGET" -isysroot "$SYSROOT" -O2 -g0 -fPIC -fvisibility=hidden "-I$ENGINE/include/node")
LINK=(-dynamiclib "-F$FRAMEWORKS" -framework NodeMobile -Wl,-rpath,@loader_path -Wl,-rpath,@loader_path/..
  -Wl,-rpath,@executable_path/Frameworks)

mkdir -p "$OUT"
acquire_build_lock "$OUT"
cleanup() {
  if [ -n "${WORK:-}" ]; then rm -rf "$WORK"; fi
  release_build_lock
}
trap cleanup EXIT
# Compile into a private directory and publish atomically: a reader must never
# see a half-written framework even when this build dies midway.
WORK="$(mktemp -d "$OUT/.work.XXXXXX")"
rm -f "$OUT/libdsh_flock.so" "$OUT/libdsh_require_builtin.so"
for name in DshFlock DshRequireBuiltin; do
  mkdir -p "$WORK/$name.framework"
done
HOST_CORE="$ROOT/app/ohos/entry/src/main/cpp"
HOST_RUNTIME="$ROOT/runtime/ohos/host"
FRAMEWORK="$WORK/DshNodeHost.framework"
rm -rf "$FRAMEWORK"
mkdir -p "$FRAMEWORK"
cp "$ROOT/runtime/ios/host/worker-preload.cjs" "$FRAMEWORK/worker-preload.cjs"
"$CLANGXX" "${COMMON[@]}" -std=c++20 -stdlib=libc++ -fexceptions -frtti -DNAPI_VERSION=8 -DDSH_IOS_HOST \
  "-I$ENGINE/include" "-I$HOST_CORE" "-I$HOST_RUNTIME" "$@" \
  "$ROOT/runtime/ios/host/node_runner.cc" "$ROOT/runtime/ios/host/ios_host.cc" \
  "$ROOT/runtime/ios/host/phone_binding.cc" "$ROOT/runtime/ios/host/image_binding.cc" \
  "$ROOT/runtime/ios/host/host_fs_binding.cc" \
  "$HOST_RUNTIME/publication_binding.cc" "$HOST_CORE/host_core.cpp" \
  "${LINK[@]}" -framework ImageIO -framework CoreGraphics -framework CoreFoundation \
  -install_name @rpath/DshNodeHost.framework/DshNodeHost \
  -o "$FRAMEWORK/DshNodeHost"
cat >"$FRAMEWORK/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>DshNodeHost</string>
  <key>CFBundleIdentifier</key><string>io.github.ccch1mneyyy.dshgo.nodehost</string>
  <key>CFBundleName</key><string>DshNodeHost</string>
  <key>CFBundlePackageType</key><string>FMWK</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>MinimumOSVersion</key><string>$MIN_IOS</string>
</dict></plist>
PLIST

"$CLANG" "${COMMON[@]}" -std=c11 -DNAPI_VERSION=8 "$ENGINE/addons/flock/flock.c" \
  "${LINK[@]}" -install_name @rpath/DshFlock.framework/DshFlock -o "$WORK/DshFlock.framework/DshFlock"

# The same units and defines as upstream's binding.gyp for its napi backend
# (runtime/ohos/native/loader/build-loader.py), against the same pinned commit.
LOADER="$ENGINE/addons/require-builtin"
SOURCES=()
while IFS= read -r line; do SOURCES+=("$LOADER/$line"); done < <(
  /usr/bin/python3 -c '
import json, sys
target = json.load(open(sys.argv[1]))["targets"][0]
for name in target["sources"] + target["conditions"][0][2]["sources"]:
    print(name)
' "$LOADER/binding.gyp")
"$CLANGXX" "${COMMON[@]}" -std=c++17 -stdlib=libc++ -fno-exceptions -pthread \
  -DNAPI_VERSION=9 -DNARB_BACKEND=1 -DNARB_PRODUCT=1 -DNODE_ADDON_API_DISABLE_CPP_EXCEPTIONS \
  -DNODE_GYP_MODULE_NAME=require_builtin "-I$ENGINE/addons/node-addon-api" \
  "${SOURCES[@]}" "${LINK[@]}" -install_name @rpath/DshRequireBuiltin.framework/DshRequireBuiltin -o "$WORK/DshRequireBuiltin.framework/DshRequireBuiltin"

for name in DshFlock DshRequireBuiltin; do
  case "$name" in
    DshFlock) bundle_id=io.github.ccch1mneyyy.dshgo.flock ;;
    DshRequireBuiltin) bundle_id=io.github.ccch1mneyyy.dshgo.requirebuiltin ;;
  esac
  cat >"$WORK/$name.framework/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>$name</string>
  <key>CFBundleIdentifier</key><string>$bundle_id</string>
  <key>CFBundleName</key><string>$name</string>
  <key>CFBundlePackageType</key><string>FMWK</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>MinimumOSVersion</key><string>$MIN_IOS</string>
</dict></plist>
PLIST
done

# Publish only complete products; per-framework replace keeps the .inputs stamp
# and the guest/ products beside them untouched.
for name in DshNodeHost DshFlock DshRequireBuiltin; do
  rm -rf "$OUT/$name.framework"
  mv "$WORK/$name.framework" "$OUT/$name.framework"
done
rm -rf "$WORK"
