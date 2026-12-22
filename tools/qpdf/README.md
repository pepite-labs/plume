# `tools/qpdf/` — the native qpdf library

Plume calls [qpdf](https://github.com/qpdf/qpdf) through its C API. `build-qpdf.sh` builds it from the pinned source
archives as a static library and packages it for the Swift package in `Engine/`:

```
tools/qpdf/build-qpdf.sh <work dir>     # on a Mac with Apple silicon, Xcode and CMake
```

- **Pins:** `versions.env` holds the qpdf and libjpeg-turbo versions with the SHA-256 of their release archives
  (qpdf: checked against the `.sha256` file of the upstream release; libjpeg-turbo: checked against the GitHub
  release asset digest, its `.sig` signature was not verified). The script refuses an archive whose checksum differs.
- **Build:** both libraries static, arm64 only, macOS 14.0 deployment target, Release. qpdf uses its native crypto
  provider only (`USE_IMPLICIT_CRYPTO=OFF`, `REQUIRE_CRYPTO_NATIVE=ON`): no OpenSSL or GnuTLS. zlib comes from the
  macOS SDK. Homebrew prefixes are ignored so that no other library is linked by accident.
- **Output:** `Engine/Vendor/CQPDF.xcframework` (one static library, `libplumeqpdf.a`, merging qpdf and libjpeg-turbo,
  with the qpdf headers and a `CQPDF` module map), plus `Engine/Vendor/licenses/` (licence texts copied from the
  verified archives) and `Engine/Vendor/VERSIONS.txt`. `Engine/Vendor/` is git-ignored; CI caches it, keyed on the
  files of this folder and the Xcode version.
- **Checks done by the script:** `lipo` (arm64 only), `otool` (`LC_BUILD_VERSION` minos 14.0), `nm` (qpdf C API and
  libjpeg symbols present).

The licence texts committed under `licenses/` must stay identical to the ones in the archives: CI compares the two
folders after every build. Versions, licences and checksums are listed in `THIRD-PARTY-NOTICES.txt`.
