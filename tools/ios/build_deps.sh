#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"

JOBS="${JOBS:-$(sysctl -n hw.ncpu 2>/dev/null || echo 4)}"
IOS_DEPLOY="${IOS_DEPLOY:-17.4}"
IOS_SDK="${IOS_SDK:-$(xcrun --sdk iphoneos --show-sdk-path)}"
SC_SRC="$ROOT/out/spirv-cross-src"
SC_BUILD="$ROOT/out/spirv-cross-ios"
GCN_BUILD="$ROOT/out/shader-ios"

if [ ! -d "$SC_SRC/.git" ]; then
  echo "==> Cloning KhronosGroup/SPIRV-Cross..."
  git clone --depth 1 https://github.com/KhronosGroup/SPIRV-Cross.git "$SC_SRC"
fi

if [ ! -f "$SC_BUILD/libspirv-cross-msl.a" ]; then
  echo "==> Building SPIRV-Cross for iOS (arm64, iOS $IOS_DEPLOY, SDK=$IOS_SDK)..."
  cmake -G Ninja -S "$SC_SRC" -B "$SC_BUILD" \
    -DCMAKE_SYSTEM_NAME=iOS \
    -DCMAKE_OSX_SYSROOT="$IOS_SDK" \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$IOS_DEPLOY" \
    -DCMAKE_C_FLAGS="-target arm64-apple-ios${IOS_DEPLOY}" \
    -DCMAKE_CXX_FLAGS="-target arm64-apple-ios${IOS_DEPLOY}" \
    -DCMAKE_BUILD_TYPE=Release \
    -DSPIRV_CROSS_CLI=OFF \
    -DSPIRV_CROSS_ENABLE_TESTS=OFF \
    -DSPIRV_CROSS_ENABLE_HLSL=OFF \
    -DSPIRV_CROSS_ENABLE_CPP=OFF \
    -DSPIRV_CROSS_ENABLE_REFLECT=OFF \
    -DSPIRV_CROSS_ENABLE_C_API=OFF \
    -DSPIRV_CROSS_ENABLE_UTIL=OFF \
    -DSPIRV_CROSS_ENABLE_GLSL=ON \
    -DSPIRV_CROSS_ENABLE_MSL=ON

  ninja -C "$SC_BUILD" -j "$JOBS" spirv-cross-core spirv-cross-glsl spirv-cross-msl
else
  echo "==> Using cached SPIRV-Cross in $SC_BUILD"
fi

echo "==> Building gcn_recompiler for iOS (arm64, iOS $IOS_DEPLOY, SDK=$IOS_SDK)..."
cmake -G Ninja -S "$ROOT/base/third_party/gcn-recompiler" -B "$GCN_BUILD" \
  -DCMAKE_SYSTEM_NAME=iOS \
  -DCMAKE_OSX_SYSROOT="$IOS_SDK" \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET="$IOS_DEPLOY" \
  -DCMAKE_C_FLAGS="-target arm64-apple-ios${IOS_DEPLOY}" \
  -DCMAKE_CXX_FLAGS="-target arm64-apple-ios${IOS_DEPLOY}" \
  -DCMAKE_BUILD_TYPE=Release \
  -DGCN_BUILD_TOOLS=OFF \
  -DGCN_BUILD_MSL=ON \
  -DGCN_SPIRV_CROSS_DIR="$SC_SRC"

ninja -C "$GCN_BUILD" -j "$JOBS" gcn_recompiler
echo "==> iOS dependencies ready in $SC_BUILD and $GCN_BUILD"
