#!/usr/bin/env bash
# Builds the pinned qpdf and libjpeg-turbo (tools/qpdf/versions.env) as static arm64 libraries for macOS 14.0 and
# packages them as Engine/Vendor/CQPDF.xcframework, with a Clang module map for the qpdf C API.
#
#   tools/qpdf/build-qpdf.sh <work dir>
#
# Needs macOS on Apple silicon with Xcode and CMake. The work dir (downloads, sources, build trees) should be outside
# the repository. qpdf uses its native crypto provider only; zlib comes from the macOS SDK and is not shipped.
# The licence texts are copied from the verified archives into Engine/Vendor/licenses; CI compares them with the
# committed copies under licenses/.
# shellcheck source-path=SCRIPTDIR
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
# shellcheck source=versions.env disable=SC1091  # followed with shellcheck -x
. "$here/versions.env"

if [ "$#" -ne 1 ]; then
  echo "usage: $0 <work dir>" >&2
  exit 2
fi
mkdir -p "$1"
work="$(cd "$1" && pwd)"
case "$work/" in
  "$repo/"*) echo "error: the work dir must be outside the repository" >&2; exit 2 ;;
esac

arch=arm64
min_macos=14.0
jobs="$(sysctl -n hw.ncpu)"
vendor="$repo/Engine/Vendor"
src="$work/src"
prefix="$work/prefix"
stage="$work/stage"
sdk="$(xcrun --sdk macosx --show-sdk-path)"

fail() { echo "error: $*" >&2; exit 1; }

# fetch <url> <file> <sha256>: download once into the work dir, then always verify.
fetch() {
  local url="$1" file="$2" sum="$3"
  if [ ! -f "$work/$file" ]; then
    curl -fsSL --retry 3 -o "$work/$file.part" "$url"
    mv "$work/$file.part" "$work/$file"
  fi
  echo "$sum  $work/$file" | shasum -a 256 -c - || fail "checksum mismatch for $file"
}

echo "== Downloading and verifying the pinned sources"
fetch "https://github.com/qpdf/qpdf/releases/download/v$QPDF_VERSION/qpdf-$QPDF_VERSION.tar.gz" \
  "qpdf-$QPDF_VERSION.tar.gz" "$QPDF_SHA256"
fetch "https://github.com/libjpeg-turbo/libjpeg-turbo/releases/download/$JPEG_VERSION/libjpeg-turbo-$JPEG_VERSION.tar.gz" \
  "libjpeg-turbo-$JPEG_VERSION.tar.gz" "$JPEG_SHA256"

rm -rf "$src" "$prefix" "$stage" "$work/build-jpeg" "$work/build-qpdf"
mkdir -p "$src" "$prefix" "$stage/lib" "$stage/include"
tar -xzf "$work/qpdf-$QPDF_VERSION.tar.gz" -C "$src"
tar -xzf "$work/libjpeg-turbo-$JPEG_VERSION.tar.gz" -C "$src"
qpdf_src="$src/qpdf-$QPDF_VERSION"
jpeg_src="$src/libjpeg-turbo-$JPEG_VERSION"

# Common CMake settings: arm64 only, macOS 14.0, Release, and never pick up a Homebrew library by accident.
common=(
  -DCMAKE_BUILD_TYPE=Release
  -DCMAKE_OSX_ARCHITECTURES="$arch"
  -DCMAKE_OSX_DEPLOYMENT_TARGET="$min_macos"
  -DCMAKE_OSX_SYSROOT="$sdk"
  -DCMAKE_INSTALL_PREFIX="$prefix"
  -DCMAKE_INSTALL_LIBDIR=lib
  -DCMAKE_POSITION_INDEPENDENT_CODE=ON
  -DCMAKE_FIND_FRAMEWORK=NEVER
  -DCMAKE_IGNORE_PREFIX_PATH="/opt/homebrew;/usr/local"
)

echo "== libjpeg-turbo $JPEG_VERSION (static, NEON SIMD)"
cmake -S "$jpeg_src" -B "$work/build-jpeg" "${common[@]}" \
  -DENABLE_SHARED=OFF -DENABLE_STATIC=ON -DREQUIRE_SIMD=ON \
  -DWITH_TURBOJPEG=OFF -DWITH_TOOLS=OFF -DWITH_TESTS=OFF
cmake --build "$work/build-jpeg" -j "$jobs"
cmake --install "$work/build-jpeg"
[ -f "$prefix/lib/libjpeg.a" ] || fail "libjpeg.a was not installed"

echo "== qpdf $QPDF_VERSION (static, native crypto only)"
# pkg-config, if present, may only see our libjpeg: no Homebrew zlib, libjpeg or OpenSSL.
PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig" PKG_CONFIG_PATH="" \
cmake -S "$qpdf_src" -B "$work/build-qpdf" "${common[@]}" \
  -DBUILD_SHARED_LIBS=OFF -DBUILD_STATIC_LIBS=ON \
  -DUSE_IMPLICIT_CRYPTO=OFF -DREQUIRE_CRYPTO_NATIVE=ON \
  -DBUILD_DOC=OFF -DINSTALL_MANUAL=OFF -DINSTALL_EXAMPLES=OFF \
  -DINSTALL_PKGCONFIG=OFF -DINSTALL_CMAKE_PACKAGE=OFF \
  -DSTATIC_JPEG=ON -DLIBJPEG_H_PATH="$prefix/include" -DLIBJPEG_LIB_PATH="$prefix/lib/libjpeg.a"
# zlib.h and libz come from the SDK (CMAKE_OSX_SYSROOT), found by qpdf's own find_path / find_library.
# Only the library and the command-line tool (handy for --job-json-help and debugging); no tests or examples.
cmake --build "$work/build-qpdf" --target libqpdf qpdf -j "$jobs"
"$work/build-qpdf/qpdf/qpdf" --version

libqpdf="$(find "$work/build-qpdf" -name libqpdf.a -type f -print -quit)"
[ -n "$libqpdf" ] || fail "libqpdf.a not found in the build tree"

echo "== Merging and packaging"
lib="$stage/lib/libplumeqpdf.a"
xcrun libtool -static -o "$lib" "$libqpdf" "$prefix/lib/libjpeg.a"

mkdir -p "$stage/include/qpdf"
cp "$qpdf_src"/include/qpdf/*.h "$qpdf_src"/include/qpdf/*.hh "$stage/include/qpdf/"
cat > "$stage/include/module.modulemap" <<'MODULEMAP'
module CQPDF {
    header "qpdf/qpdf-c.h"
    header "qpdf/qpdfjob-c.h"
    link "c++"
    link "z"
    export *
}
MODULEMAP

echo "== Checks"
archs="$(lipo -archs "$lib")"
[ "$archs" = "$arch" ] || fail "unexpected architectures in $lib: $archs"
otool -l "$lib" > "$work/otool.txt"
minos="$(awk '/LC_BUILD_VERSION/ { f = 1 } f && $1 == "minos" { print $2; f = 0 }' "$work/otool.txt" | sort -u | tr '\n' ' ')"
echo "minos: $minos"
[ "$minos" = "$min_macos " ] || fail "unexpected deployment targets: $minos"
nm -g "$lib" > "$work/nm.txt" 2> /dev/null || true
grep -q ' T _qpdf_read$' "$work/nm.txt" || fail "_qpdf_read missing from $lib"
grep -q ' T _qpdfjob_run_from_json$' "$work/nm.txt" || fail "_qpdfjob_run_from_json missing from $lib"
grep -q ' T _jpeg_CreateDecompress$' "$work/nm.txt" || fail "_jpeg_CreateDecompress missing from $lib"

rm -rf "$vendor/CQPDF.xcframework" "$vendor/licenses"
mkdir -p "$vendor/licenses/qpdf" "$vendor/licenses/libjpeg-turbo"
xcodebuild -create-xcframework -library "$lib" -headers "$stage/include" -output "$vendor/CQPDF.xcframework"

cp "$qpdf_src/LICENSE.txt" "$qpdf_src/NOTICE.md" "$vendor/licenses/qpdf/"
cp "$jpeg_src/LICENSE.md" "$jpeg_src/README.ijg" "$vendor/licenses/libjpeg-turbo/"
{
  echo "qpdf $QPDF_VERSION sha256 $QPDF_SHA256"
  echo "libjpeg-turbo $JPEG_VERSION sha256 $JPEG_SHA256"
  echo "arch $arch, macOS $min_macos, $(xcodebuild -version | sed -n 1p)"
} > "$vendor/VERSIONS.txt"

echo "== Done: $vendor/CQPDF.xcframework"
cat "$vendor/VERSIONS.txt"
