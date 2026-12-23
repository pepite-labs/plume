#!/usr/bin/env bash
# Builds the pinned Ghostscript (tools/bench/versions.env) from its source archive, natively, with the third-party
# libraries bundled in the archive and nothing from Homebrew, and installs it into <prefix> (bin/gs).
#
#   tools/bench/build-ghostscript.sh <work dir> <prefix>
#
# Ghostscript (GNU AGPL-3.0) is only a measurement reference for plume-bench: it runs as an external command in the
# bench workflow and is never linked with, bundled with or distributed by Plume. Needs macOS with Xcode. The work
# dir and the prefix should be outside the repository.
# shellcheck source-path=SCRIPTDIR
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
# shellcheck source=versions.env disable=SC1091  # followed with shellcheck -x
. "$here/versions.env"

if [ "$#" -ne 2 ]; then
  echo "usage: $0 <work dir> <prefix>" >&2
  exit 2
fi
mkdir -p "$1" "$2"
work="$(cd "$1" && pwd)"
prefix="$(cd "$2" && pwd)"
for dir in "$work" "$prefix"; do
  case "$dir/" in
    "$repo/"*) echo "error: $dir must be outside the repository" >&2; exit 2 ;;
  esac
done

fail() { echo "error: $*" >&2; exit 1; }

name="ghostscript-${GS_VERSION}"
archive="$work/$name.tar.xz"
url="https://github.com/ArtifexSoftware/ghostpdl-downloads/releases/download/${GS_TAG}/$name.tar.xz"
if [ ! -f "$archive" ]; then
  curl -fsSL --retry 3 -o "$archive.part" "$url"
  mv "$archive.part" "$archive"
fi
echo "${GS_SHA256}  $archive" | shasum -a 256 -c - || fail "checksum mismatch for $archive"

rm -rf "${work:?}/$name"
tar -xJf "$archive" -C "$work"
cd "$work/$name"

# No Homebrew: hide pkg-config and Homebrew's prefixes, so that configure uses the libraries bundled in the archive
# (zlib, libpng, libjpeg, FreeType, lcms2, OpenJPEG, jbig2dec, libtiff) and the macOS SDK only.
export PKG_CONFIG=/usr/bin/false
export PKG_CONFIG_PATH=""
export PATH="/usr/bin:/bin:/usr/sbin:/sbin"
./configure --prefix="$prefix" \
  --without-x --disable-cups --disable-gtk --disable-dbus --disable-fontconfig --disable-contrib \
  --without-tesseract --without-libpaper --without-libidn --without-ijs --without-pdftoraster --without-urf \
  --with-libiconv=native

make -j"$(sysctl -n hw.ncpu)"
make install

gs="$prefix/bin/gs"
[ -x "$gs" ] || fail "$gs was not installed"
echo "Ghostscript $("$gs" --version) installed in $prefix"
# Linked libraries: the macOS SDK only, never a Homebrew prefix.
otool -L "$gs"
if otool -L "$gs" | tail -n +2 | grep -E '/usr/local/|/opt/homebrew/'; then
  fail "$gs links a library outside the macOS SDK"
fi
