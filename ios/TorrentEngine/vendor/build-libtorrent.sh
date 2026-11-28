#!/bin/bash
# Builds libtorrent as a static XCFramework for iOS (device arm64 + simulator arm64).
# Run from this directory: ./build-libtorrent.sh
# Output: LibTorrent.xcframework/ (gitignored; each dev/CI machine builds it)
#
# Choices:
# - Boost headers-only (libtorrent >= 1.69 needs no compiled Boost libs).
# - No OpenSSL/GnuTLS: libtorrent falls back to built-in crypto. UDP + http
#   trackers, DHT, PEX and peer encryption all work; only https trackers and
#   SSL peers are off (v1 tradeoff, avoids a third native dependency).
# - LSD/UPnP/NAT-PMP are disabled at runtime in session settings (iOS has no
#   multicast entitlement on free provisioning) — see TorrentEngine.mm.
set -euo pipefail
cd "$(dirname "$0")"

# xcode-select on this Mac points at the CommandLineTools (no iOS SDK): prefer
# full Xcode when it exists. (Unconditional: the CLT has no iOS SDKs, so it can
# never be the right choice for this script.)
if [ -d /Applications/Xcode.app ]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

LIBTORRENT_VERSION="${LIBTORRENT_VERSION:-v2.0.11}"
BOOST_VERSION="${BOOST_VERSION:-1.87.0}"
IOS_CMAKE_TAG="${IOS_CMAKE_TAG:-4.6.1}"
DEPLOYMENT_TARGET="${DEPLOYMENT_TARGET:-18.0}"
JOBS="$(sysctl -n hw.ncpu)"

WORK="$PWD/build"
BOOST_DIRNAME="boost_${BOOST_VERSION//./_}"

need() { command -v "$1" >/dev/null || { echo "missing: $1" >&2; exit 1; }; }
need cmake
need ninja || true
need curl
need xcodebuild

mkdir -p "$WORK"
cd "$WORK"

if [ ! -d libtorrent-src ]; then
  echo "== downloading libtorrent $LIBTORRENT_VERSION"
  curl -fsSL -o libtorrent.tar.gz \
    "https://github.com/arvidn/libtorrent/releases/download/$LIBTORRENT_VERSION/libtorrent-rasterbar-${LIBTORRENT_VERSION#v}.tar.gz"
  mkdir -p libtorrent-src
  tar xzf libtorrent.tar.gz -C libtorrent-src --strip-components=1
fi

if [ ! -d "$BOOST_DIRNAME" ]; then
  echo "== downloading Boost $BOOST_VERSION headers"
  curl -fsSL -o boost.tar.gz \
    "https://archives.boost.io/release/$BOOST_VERSION/source/$BOOST_DIRNAME.tar.gz"
  tar xzf boost.tar.gz "$BOOST_DIRNAME/boost"
fi

if [ ! -f ios.toolchain.cmake ]; then
  echo "== downloading ios-cmake $IOS_CMAKE_TAG"
  curl -fsSL -o ios.toolchain.cmake \
    "https://raw.githubusercontent.com/leetal/ios-cmake/$IOS_CMAKE_TAG/ios.toolchain.cmake"
fi

build_slice() {
  local platform="$1" dir="$2"
  echo "== configuring libtorrent ($platform)"
  cmake -S "$WORK/libtorrent-src" -B "$dir" -G "Xcode" \
    -DCMAKE_TOOLCHAIN_FILE="$WORK/ios.toolchain.cmake" \
    -DPLATFORM="$platform" \
    -DDEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" \
    -DENABLE_BITCODE=OFF \
    -DBUILD_SHARED_LIBS=OFF \
    -Dbuild_tests=OFF -Dbuild_examples=OFF -Dbuild_tools=OFF \
    -Dpython-bindings=OFF \
    -DBOOST_ROOT="$WORK/$BOOST_DIRNAME" -DBoost_NO_BOOST_CMAKE=ON \
    -DCMAKE_DISABLE_FIND_PACKAGE_OpenSSL=TRUE \
    -DCMAKE_DISABLE_FIND_PACKAGE_GnuTLS=TRUE \
    -DCMAKE_DISABLE_FIND_PACKAGE_LibGcrypt=TRUE \
    -DCMAKE_BUILD_TYPE=Release
  echo "== building libtorrent ($platform)"
  cmake --build "$dir" --config Release --parallel "$JOBS"
  find "$dir" -name "libtorrent-rasterbar.a" -print
}

build_slice OS64 device
build_slice SIMULATORARM64 simulator

echo "== creating XCFramework"
DEVICE_LIB="$(find "$WORK/device" -name 'libtorrent-rasterbar.a' | head -n 1)"
SIM_LIB="$(find "$WORK/simulator" -name 'libtorrent-rasterbar.a' | head -n 1)"
[ -n "$DEVICE_LIB" ] && [ -n "$SIM_LIB" ] || { echo "static libs not found"; exit 1; }
rm -rf "$PWD/../LibTorrent.xcframework"
xcodebuild -create-xcframework \
  -library "$DEVICE_LIB" -headers "$WORK/libtorrent-src/include" \
  -library "$SIM_LIB" -headers "$WORK/libtorrent-src/include" \
  -output "$PWD/../LibTorrent.xcframework"

echo "OK: $PWD/../LibTorrent.xcframework"
ls -lh "$PWD/../LibTorrent.xcframework"
