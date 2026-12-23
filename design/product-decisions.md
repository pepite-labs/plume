# Plume — product decisions

Plume is a small, open-source (GPL-3.0-or-later) macOS app that makes PDF files lighter. It is meant for people who
send or archive photo-heavy and scanned PDFs that are read on screen or sent by e-mail, and it is aimed at
non-technical users. Published under the `pepite-labs` GitHub organisation: repository `pepite-labs/plume`, project page
`https://pepite-labs.github.io/plume/`. Developed with the help of Claude (Anthropic).

Decisions taken on 2026-12-22. Amended 2026-12-23 by the maintainer (P6, P7, P11 and the milestones: M1 becomes
the test build, with French and Dutch).

| # | Decision | Notes |
|---|----------|-------|
| P1 | **Name: Plume** (« light as a feather »). Repo `plume`, bundle ID `io.github.pepite-labs.plume`. | « Plume PDF » as a display name if needed to avoid confusion with other apps. |
| P2 | **Platform: macOS 14 Sonoma or later, Apple silicon.** | Apple silicon only: macOS 27 dropped Intel, and a single architecture keeps the build simple. |
| P3 | **Built without a Mac.** Development on Windows; build, tests, UI tests and screenshots run on GitHub Actions macOS runners. Acceptance testing on a real Apple-silicon Mac by early testers at each milestone. | Xcode project generated from text with XcodeGen (`project.yml`). While GitHub's Apple-silicon runners are short of capacity, the blocking CI job runs the tests on an Intel runner and cross-compiles the arm64 app; a native arm64 run is kept as a non-blocking job. |
| P4 | **Engine: qpdf (Apache-2.0) + ImageIO/vImage.** Image objects are downsampled and re-encoded as JPEG; text, vectors, links and forms are kept. Then lossless clean-up. | Behind a `PdfCompressionEngine` protocol. M0 measures PDFKit, qpdf+ImageIO and Ghostscript on the same corpus to confirm. Ghostscript (AGPL) only considered after v1. |
| P5 | **Never larger, never overwrite.** Output `name (compressed).pdf` next to the original. If the saving is below about 5 %, the original is kept and the app says the file is already optimised. | Images that are already efficient (1-bit, JBIG2, CCITT, masks) are left alone. Encrypted, signed and PDF/A files get a clear message. |
| P6 | **Presets aimed at screen reading.** « Screen » is the default (about 144 dpi, JPEG about 0.7). « E-mail » is stronger. « High quality » is gentler. **A « target size » mode (« Fit under 10 / 20 / 25 / N MB ») comes in M1.** | Main use: scans, phone photos and photo-heavy PDFs read on screen, sent by e-mail. When the size cannot be reached without too much quality loss, nothing is saved and the app gives the smallest acceptable size; a file already under the size is not rewritten. |
| P7 | **Languages: English, French and Dutch, all three in M1.** | String Catalog (`.xcstrings`); sizes and numbers formatted per locale. The output suffix follows the app language: « (compressed) », « (compressé) », « (gecomprimeerd) ». |
| P8 | **Fully offline.** No telemetry, no automatic update check; new versions are downloaded by hand. | No network entitlement. |
| P9 | **Signing: not for M1.** Test builds are unsigned (« Open Anyway » in System Settings). The Apple Developer Program ($99/yr: Developer ID + notarization) is to be decided before the public release (M2). | Without notarization: no official Homebrew cask, and Gatekeeper friction for every user. |
| P10 | **No Mac App Store.** Distribution as a DMG on GitHub Releases with SHA-256 checksums. | Sandbox and GPL constraints. |
| P11 | **Finder entry « Compress with Plume » in M1, as a Services entry** (it works with an app that is not signed by Apple; it may be listed under « Quick Actions » or « Services »). Plume also opens PDFs from « Open With » and from a drop on its Dock icon. | A real Quick Action (Action extension) needs a properly signed app: only after the signing decision (P9). |
| P12 | **Org site root** (`pepite-labs.github.io`, which now redirects to Pépite): to be decided at M2. | |
| P13 | **Same way of working as Pépite:** planner → implementer → reviewer agents, one commit per iteration, AI assistance disclosed, an automated publication check (export gate) before every push, no push without the maintainer's agreement. | |

## Milestones

- **M0 — spike:** repo, XcodeGen, CI on macOS runners, qpdf arm64 xcframework, engine comparison on a generated
  corpus (CC0 / public domain), engine decision.
- **M1 — test build (English, French, Dutch):** one window with a queue of PDFs (drag-and-drop or Open…), three
  presets and a « target size » mode, before/after sizes, never-larger rule, cancel, clear refusals (password,
  restrictions, signature, damaged or unreadable file), the Finder Services entry, an icon, an unsigned DMG and a
  project page. Unsigned test build for early testers, then their feedback.
- **M2 — beta:** testers' feedback, accessibility audit, signing decision, GitHub Release, PDF/A notice, decision on
  the org site root.
- **M3 — v1.0:** own Homebrew tap if notarized, a Finder Quick Action (Action extension) if the app is signed.
