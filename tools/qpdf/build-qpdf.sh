#!/usr/bin/env bash
# Builds the pinned qpdf and libjpeg-turbo (tools/qpdf/versions.env) as static libraries for macOS 14.0, one build per
# architecture, merges the slices with lipo and packages them as Engine/Vendor/CQPDF.xcframework (one universal
# static library), with a Clang module map for the qpdf C API.
#
#   tools/qpdf/build-qpdf.sh <work dir> [arch ...]      arch: arm64 and/or x86_64
#
# Default architectures: arm64 and x86_64 on an Intel Mac (so that tests run natively there while the shipped app
# stays arm64 only), arm64 on Apple silicon. A non-native slice is cross-compiled. Each architecture is a separate
# build (libjpeg-turbo's assembly code cannot be built for several architectures at once): the arm64 slice requires
# libjpeg-turbo's Neon SIMD code; the x86_64 slice is built without SIMD (tests only, never shipped).
# Needs macOS with Xcode and CMake. The work dir (downloads, sources, build trees) should be outside the repository.
# qpdf uses its native crypto provider only; zlib comes from the macOS SDK and is not shipped. The licence texts are
# copied from the verified archives into Engine/Vendor/licenses; CI compares them with the committed copies under
# licenses/.
# shellcheck source-path=SCRIPTDIR
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
# shellcheck source=versions.env disable=SC1091  # followed with shellcheck -x
. "$here/versions.env"

if [ "$#" -lt 1 ]; then
  echo "usage: $0 <work dir> [arm64] [x86_64]" >&2
  exit 2
fi
mkdir -p "$1"
work="$(cd "$1" && pwd)"
case "$work/" in
  "$repo/"*) echo "error: the work dir must be outside the repository" >&2; exit 2 ;;
esac
shift

host="$(uname -m)"
if [ "$#" -gt 0 ]; then
  archs=("$@")
elif [ "$host" = x86_64 ]; then
  archs=(arm64 x86_64)
else
  archs=(arm64)
fi
for arch in "${archs[@]}"; do
  case "$arch" in
    arm64 | x86_64) ;;
    *) echo "error: unsupported architecture: $arch" >&2; exit 2 ;;
  esac
done

min_macos=14.0
jobs="$(sysctl -n hw.ncpu)"
vendor="$repo/Engine/Vendor"
src="$work/src"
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
jpeg_releases="https://github.com/libjpeg-turbo/libjpeg-turbo/releases/download"
fetch "$jpeg_releases/$JPEG_VERSION/libjpeg-turbo-$JPEG_VERSION.tar.gz" \
  "libjpeg-turbo-$JPEG_VERSION.tar.gz" "$JPEG_SHA256"

rm -rf "$src" "$stage" "$work"/prefix-* "$work"/build-jpeg-* "$work"/build-qpdf-*
mkdir -p "$src" "$stage/lib" "$stage/include"
tar -xzf "$work/qpdf-$QPDF_VERSION.tar.gz" -C "$src"
tar -xzf "$work/libjpeg-turbo-$JPEG_VERSION.tar.gz" -C "$src"
qpdf_src="$src/qpdf-$QPDF_VERSION"
jpeg_src="$src/libjpeg-turbo-$JPEG_VERSION"

# build_slice <arch>: libjpeg-turbo then qpdf for one architecture, merged into $stage/lib/libplumeqpdf-<arch>.a.
build_slice() {
  local arch="$1"
  local prefix="$work/prefix-$arch"
  # Common CMake settings: one architecture, macOS 14.0, Release, and never a Homebrew library by accident.
  local common=(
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
  if [ "$arch" != "$host" ]; then
    # Cross-compiling: CMake must not try to run the binaries it builds (libjpeg-turbo's try_run).
    common+=(
      -DCMAKE_SYSTEM_NAME=Darwin
      -DCMAKE_SYSTEM_VERSION="$(uname -r)"
      -DCMAKE_SYSTEM_PROCESSOR="$arch"
    )
  fi

  local simd=(-DREQUIRE_SIMD=ON)
  if [ "$arch" = x86_64 ]; then
    # The x86_64 slice is for tests only and never shipped: no SIMD, so no NASM is needed.
    simd=(-DWITH_SIMD=OFF)
  fi

  echo "== libjpeg-turbo $JPEG_VERSION ($arch, static)"
  cmake -S "$jpeg_src" -B "$work/build-jpeg-$arch" "${common[@]}" "${simd[@]}" \
    -DENABLE_SHARED=OFF -DENABLE_STATIC=ON \
    -DWITH_TURBOJPEG=OFF -DWITH_TOOLS=OFF -DWITH_TESTS=OFF
  cmake --build "$work/build-jpeg-$arch" -j "$jobs"
  cmake --install "$work/build-jpeg-$arch"
  [ -f "$prefix/lib/libjpeg.a" ] || fail "libjpeg.a ($arch) was not installed"

  echo "== qpdf $QPDF_VERSION ($arch, static, native crypto only)"
  # pkg-config, if present, may only see our libjpeg: no Homebrew zlib, libjpeg or OpenSSL.
  PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig" PKG_CONFIG_PATH="" \
  cmake -S "$qpdf_src" -B "$work/build-qpdf-$arch" "${common[@]}" \
    -DBUILD_SHARED_LIBS=OFF -DBUILD_STATIC_LIBS=ON \
    -DUSE_IMPLICIT_CRYPTO=OFF -DREQUIRE_CRYPTO_NATIVE=ON \
    -DBUILD_DOC=OFF -DINSTALL_MANUAL=OFF -DINSTALL_EXAMPLES=OFF \
    -DINSTALL_PKGCONFIG=OFF -DINSTALL_CMAKE_PACKAGE=OFF \
    -DSTATIC_JPEG=ON -DLIBJPEG_H_PATH="$prefix/include" -DLIBJPEG_LIB_PATH="$prefix/lib/libjpeg.a"
  # zlib.h and libz come from the SDK (CMAKE_OSX_SYSROOT), found by qpdf's own find_path / find_library.
  # Only the library and the command-line tool (handy for --job-json-help and debugging); no tests or examples.
  cmake --build "$work/build-qpdf-$arch" --target libqpdf qpdf -j "$jobs"
  if [ "$arch" = "$host" ]; then
    "$work/build-qpdf-$arch/qpdf/qpdf" --version
  fi

  local libqpdf
  libqpdf="$(find "$work/build-qpdf-$arch" -name libqpdf.a -type f -print -quit)"
  [ -n "$libqpdf" ] || fail "libqpdf.a ($arch) not found in the build tree"
  xcrun libtool -static -o "$stage/lib/libplumeqpdf-$arch.a" "$libqpdf" "$prefix/lib/libjpeg.a"
}

slices=()
for arch in "${archs[@]}"; do
  build_slice "$arch"
  slices+=("$stage/lib/libplumeqpdf-$arch.a")
done

echo "== Merging and packaging (${archs[*]})"
lib="$stage/lib/libplumeqpdf.a"
if [ "${#slices[@]}" -eq 1 ]; then
  cp "${slices[0]}" "$lib"
else
  lipo -create -output "$lib" "${slices[@]}"
fi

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
expected="$(printf '%s\n' "${archs[@]}" | sort | tr '\n' ' ')"
found="$(lipo -archs "$lib" | tr ' ' '\n' | sort | tr '\n' ' ')"
echo "architectures: $found"
[ "$found" = "$expected" ] || fail "unexpected architectures in $lib: $found (expected $expected)"
for arch in "${archs[@]}"; do
  otool -arch "$arch" -l "$lib" > "$work/otool-$arch.txt"
  minos="$(awk '/LC_BUILD_VERSION/ { f = 1 } f && $1 == "minos" { print $2; f = 0 }' "$work/otool-$arch.txt" \
    | sort -u | tr '\n' ' ')"
  echo "minos ($arch): $minos"
  [ "$minos" = "$min_macos " ] || fail "unexpected deployment targets ($arch): $minos"
  nm -arch "$arch" -g "$lib" > "$work/nm-$arch.txt" 2> /dev/null || true
  for symbol in _qpdf_read _qpdfjob_run_from_json _jpeg_CreateDecompress; do
    grep -q " T $symbol\$" "$work/nm-$arch.txt" || fail "$symbol missing from the $arch slice"
  done
done

rm -rf "$vendor/CQPDF.xcframework" "$vendor/licenses"
mkdir -p "$vendor/licenses/qpdf" "$vendor/licenses/libjpeg-turbo"
xcodebuild -create-xcframework -library "$lib" -headers "$stage/include" -output "$vendor/CQPDF.xcframework"

cp "$qpdf_src/LICENSE.txt" "$qpdf_src/NOTICE.md" "$vendor/licenses/qpdf/"
cp "$jpeg_src/LICENSE.md" "$jpeg_src/README.ijg" "$vendor/licenses/libjpeg-turbo/"
{
  echo "qpdf $QPDF_VERSION sha256 $QPDF_SHA256"
  echo "libjpeg-turbo $JPEG_VERSION sha256 $JPEG_SHA256"
  echo "archs ${archs[*]}, macOS $min_macos, $(xcodebuild -version | sed -n 1p)"
} > "$vendor/VERSIONS.txt"

echo "== Done: $vendor/CQPDF.xcframework"
cat "$vendor/VERSIONS.txt"
