# `tools/qpdf/` — the native qpdf library

Plume calls [qpdf](https://github.com/qpdf/qpdf) through its C API. `build-qpdf.sh` builds it from the pinned source
archives as a static library and packages it for the Swift package in `Engine/`:

```
tools/qpdf/build-qpdf.sh <work dir> [arm64] [x86_64]     # on a Mac with Xcode and CMake
```

Without architectures, it builds arm64 and x86_64 on an Intel Mac and arm64 on Apple silicon. The shipped app is
arm64 only (product decision P2); the x86_64 slice lets continuous integration run the tests natively on Intel
runners while Apple-silicon runners are short of capacity.

- **Pins:** `versions.env` holds the qpdf and libjpeg-turbo versions with the SHA-256 of their release archives
  (qpdf: checked against the `.sha256` file of the upstream release; libjpeg-turbo: checked against the GitHub
  release asset digest, its `.sig` signature was not verified). The script refuses an archive whose checksum differs.
- **Build:** both libraries static, macOS 14.0 deployment target, Release, built once per architecture (a
  non-native slice is cross-compiled) and merged with `lipo`. The arm64 slice requires libjpeg-turbo's Neon SIMD
  code; the x86_64 slice is built without SIMD (tests only, never shipped), so no assembler is needed. qpdf uses its
  native crypto provider only (`USE_IMPLICIT_CRYPTO=OFF`, `REQUIRE_CRYPTO_NATIVE=ON`): no OpenSSL or GnuTLS. zlib
  comes from the macOS SDK. Homebrew prefixes are ignored so that no other library is linked by accident.
- **Output:** `Engine/Vendor/CQPDF.xcframework` (one static library, `libplumeqpdf.a`, merging qpdf and
  libjpeg-turbo, universal when several architectures are built, with the qpdf headers and a `CQPDF` module map),
  plus `Engine/Vendor/licenses/` (licence texts copied from the verified archives) and `Engine/Vendor/VERSIONS.txt`.
  `Engine/Vendor/` is git-ignored; CI caches it, keyed on `build-qpdf.sh`, `versions.env`, the architectures, the
  runner and the Xcode version.
- **Checks done by the script:** `lipo` (exactly the requested architectures), and for each slice `otool`
  (`LC_BUILD_VERSION` minos 14.0) and `nm` (qpdf C API and libjpeg symbols present).

The licence texts committed under `licenses/` must stay identical to the ones in the archives: CI compares the two
folders after every build. Versions, licences and checksums are listed in `THIRD-PARTY-NOTICES.txt`.
