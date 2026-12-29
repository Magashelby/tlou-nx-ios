#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"

NCPU="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
MEM_GB="$(( $(sysctl -n hw.memsize 2>/dev/null || echo 8589934592) / 1073741824 ))"
SAFE_JOBS="$(( MEM_GB / 2 ))"
[ "$SAFE_JOBS" -ge 1 ] || SAFE_JOBS=1
[ "$SAFE_JOBS" -le "$NCPU" ] || SAFE_JOBS="$NCPU"
JOBS="${JOBS:-$SAFE_JOBS}"

if [ ! -d "$ROOT/out/spirv-cross-src" ] || [ ! -f "$ROOT/out/spirv-cross-ios/libspirv-cross-msl.a" ] || [ ! -f "$ROOT/out/shader-ios/build.ninja" ]; then
  JOBS="$NCPU" bash "$ROOT/tools/ios/build_deps.sh"
else
  echo "==> Incrementally updating gcn_recompiler for iOS..."
  ninja -C "$ROOT/out/shader-ios" -j "$NCPU" gcn_recompiler || JOBS="$NCPU" bash "$ROOT/tools/ios/build_deps.sh"
fi

echo "==> Configuring Ninja for iOS..."
python3 "$ROOT/tools/configure.py" ios ${CONFIGURE_ARGS:-}

echo "==> Compiling tlou-ios (JOBS=$JOBS, NCPU=$NCPU, RAM=${MEM_GB}GB)..."
ninja -C "$ROOT/out/ios" -j "$JOBS"

APP_NAME="tlou-ios"
STAGE="$ROOT/out/ios/stage"
APP_DIR="$STAGE/Payload/${APP_NAME}.app"
rm -rf "$STAGE"
mkdir -p "$APP_DIR"

cp "$ROOT/out/ios/tlou-ios" "$APP_DIR/$APP_NAME"
chmod +x "$APP_DIR/$APP_NAME"
cp "$ROOT/tools/ios/Info.plist" "$APP_DIR/Info.plist"

if [ -f "$ROOT/generated/image.bin" ]; then
  cp "$ROOT/generated/image.bin" "$APP_DIR/image.bin"
fi
if [ -f "$ROOT/generated/edits.bin" ]; then
  cp "$ROOT/generated/edits.bin" "$APP_DIR/edits.bin"
fi

# Ad-hoc sign with memory/VA entitlements (ready for TrollStore / re-signing via Sideloadly / SideStore).
if command -v ldid >/dev/null 2>&1; then
  ldid -S"$ROOT/tools/ios/entitlements.plist" "$APP_DIR/$APP_NAME"
elif command -v codesign >/dev/null 2>&1; then
  codesign --force --sign - --entitlements "$ROOT/tools/ios/entitlements.plist" "$APP_DIR"
fi

IPA_OUT="$ROOT/out/ios/${APP_NAME}.ipa"
rm -f "$IPA_OUT"
(cd "$STAGE" && zip -qry "$IPA_OUT" Payload)
echo "==> Built IPA: $IPA_OUT"
ls -lh "$IPA_OUT"
