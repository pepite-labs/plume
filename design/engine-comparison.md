# Plume — engine comparison (M0)

Status: **decided (2026-12-23).** Plume uses the qpdf + ImageIO engine (`QPDFImageEngine`), which confirms product
decision P4. The presets stay as they are.

## Environment of the reference run

The reference is `bench` workflow run 51321548320 (commit 0a7f773, 2026-12-23):

- runner: `macos-26`, arm64 (image macos26 20261215.0569.1), macOS 26.7.3 (25G342);
- qpdf 12.4.4, linked into Plume;
- Ghostscript 10.08.1, from Homebrew on that runner, run as an external command (a reference only);
- corpus: the 11 generated files of `tools/corpus/` (full size; see its `SOURCES.md`).

`.github/workflows/bench.yml` now runs only by hand (`workflow_dispatch`), on `macos-26-intel`. There it builds
Ghostscript 10.08.1 from the pinned source archive (`tools/bench/build-ghostscript.sh`), since Homebrew has no Intel
bottles any more.

## Method

`plume-bench` (`Engine/Sources/plume-bench/`) runs these engines on every corpus file:

- **qpdf-imageio**, with each preset (Screen, E-mail, High quality): Plume's engine;
- **pdfkit**: `PDFDocument.write(to:withOptions:)` with `.saveImagesAsJPEGOption` and
  `.optimizeImagesForScreenOption` (no presets);
- **qpdf-lossless**: the lossless clean-up alone (object streams, Flate recompression);
- **ghostscript** `/ebook` and `/screen`: a reference only, never linked or shipped.

It measures, per file and engine:

- size before and after, and their ratio;
- pages kept;
- text kept: PDFKit's text of every page, white space collapsed;
- PSNR of page 1 against the original, rendered by Core Graphics at 144 dpi and box-averaged 2 × 2 to 72 dpi;
- time, and the engine's per-image counts.

A file counts as « compressed » only when it is at least 5 % smaller, as in the app. Timings come from a shared CI
virtual machine: compare them between engines only. The full tables are in the run's `comparison` artifact
(`comparison.md`, `comparison.csv`).

## Results

### Totals (9 files measured; the encrypted and the signed file are refused)

| engine | preset | bytes in | bytes out | ratio | compressed | text kept | min PSNR (dB) | time (ms) |
|---|---|---:|---:|---:|---:|---|---:|---:|
| qpdf-imageio | screen | 49.56 MB | 6.49 MB | 0.131 | 7 | 5/5 | 42.9 | 1679 |
| qpdf-imageio | email | 49.56 MB | 2.40 MB | 0.048 | 7 | 5/5 | 32.5 | 1277 |
| qpdf-imageio | highQuality | 49.56 MB | 16.23 MB | 0.327 | 7 | 5/5 | 38.1 | 2435 |
| pdfkit | - | 49.56 MB | 5.91 MB | 0.119 | 5 | 5/5 | 18.0 | 1519 |
| qpdf-lossless | - | 49.56 MB | 49.55 MB | 1.000 | 2 | 5/5 | inf | 754 |
| ghostscript | /ebook | 49.56 MB | 2.15 MB | 0.043 | 6 | 5/5 | 37.1 | 5023 |
| ghostscript | /screen | 49.56 MB | 0.93 MB | 0.019 | 6 | 5/5 | 22.5 | 5056 |

### qpdf-imageio, Screen preset, per file

| file | bytes in | bytes out | ratio | PSNR p1 (dB) | images recoded / skipped | outcome |
|---|---:|---:|---:|---:|---|---|
| phone-photos.pdf | 16.63 MB | 0.89 MB | 0.054 | 50.2 | 4 / 0 | compressed |
| mixed-text-photos.pdf | 17.36 MB | 1.98 MB | 0.114 | 52.3 | 7 / 0 | compressed |
| scan-colour-300dpi.pdf | 9.37 MB | 1.60 MB | 0.170 | 42.9 | 3 / 0 | compressed |
| scan-grey-300dpi.pdf | 5.61 MB | 1.69 MB | 0.300 | 50.2 | 3 / 0 | compressed |
| edge-cases.pdf | 0.50 MB | 0.26 MB | 0.517 | inf | 3 / 8 (each skip rule) | compressed |
| text-only.pdf | 0.03 MB | 0.03 MB | 0.916 | inf | – | compressed (lossless clean-up) |
| vector-only.pdf | 0.01 MB | 0.00 MB | 0.798 | inf | – | compressed (lossless clean-up) |
| already-optimised.pdf | 0.05 MB | 0.05 MB | 0.992 | inf | 0 / 1 (`resolutionOK`) | already optimised |
| unsigned-signature-field.pdf | 0.00 MB | 0.00 MB | 0.981 | inf | – | already optimised (accepted) |
| encrypted.pdf | | | | | | refused: encrypted |
| signed.pdf | | | | | | refused: signed |

For comparison, the other two presets on the photo and scan files: E-mail ratios 0.014–0.112 (PSNR ≥ 32.5 dB) and
High quality ratios 0.176–0.641 (PSNR ≥ 38.1 dB).

## Decision

**Engine: `QPDFImageEngine` (qpdf + ImageIO).**

- Pages and text are kept on every file, with every preset.
- Minimum PSNR: 42.9 dB with Screen, 32.5 dB with E-mail, 38.1 dB with High quality.
- It never produces a larger file. Files with nothing to gain come out less than 5 % smaller (within 2 % on this corpus) and are reported as
  already optimised.
- Encrypted and signed files are refused; a file with an empty signature field is accepted.
- qpdf is Apache-2.0, which is compatible with Plume's GPL-3.0-or-later.

**PDFKit: not used.**

- Its image quality is uneven: the PSNR is 18.0 dB on edge-cases.pdf and 27.1 dB on mixed-text-photos.pdf.
- It makes files without images larger: text-only ×1.5, vector-only ×2.2, the form file ×11.
- It has no quality or resolution setting.

**Ghostscript: a reference only, never bundled.**

- Its licence is AGPL-3.0.
- It rewrites the whole PDF rather than only the images.
- It is about 3× slower on the same corpus (about 5.0 s against 1.7 s for Screen).
- /ebook gives about the size of our E-mail preset (ratio 0.043 against 0.048) with a better PSNR (37.1 dB against
  32.5). This sets a target for M1: a stronger option or a target-size mode.

**Presets: unchanged.**

| Preset | Max dpi | JPEG quality |
|---|---:|---:|
| Screen (default) | 144 | 0.70 |
| E-mail | 96 | 0.55 |
| High quality | 200 | 0.82 |

- Screen already saves 87 % on the whole corpus, with a large PSNR margin (minimum 42.9 dB).
- 144 dpi keeps pages sharp on Retina screens at their usual reading size, which is the main use (P6).
- E-mail and High quality sit clearly below and above Screen in size on every photo and scan file.

The corpus test thresholds (`Engine/Tests/PlumeEngineTests/CorpusTests.swift`) are set from this run, with a margin:

- Screen ratio: phone-photos ≤ 0.25, scan-colour ≤ 0.30, scan-grey ≤ 0.45, mixed-text-photos ≤ 0.20;
- PSNR: Screen ≥ 35 dB, E-mail ≥ 27 dB, High quality ≥ 32 dB.

## Measurement anomaly (M1 follow-up)

On scan-colour-300dpi.pdf, High quality scores a lower PSNR than Screen (38.1 against 42.9 dB), although it keeps
more pixels and a higher JPEG quality. This is probably an artefact of comparing at 72 dpi: 200 dpi images are
resampled by a non-integer factor, 144 dpi ones by exactly 2. It is probably not a quality loss: High quality also scores below Screen on the other photo and scan files. In M1, compare at the
images' native resolution, or use SSIM.

## M1 metric (SSIM at 300 dpi)

From M1, `plume-bench` and the corpus tests also compare page 1 rendered at 300 dpi, without any filter
(`PDFInspector.fidelity`):

- `ssim300`: mean SSIM (Wang et al., 2004) of the luma (ITU-R BT.601), 8 × 8 windows every 4 pixels, uniform
  weights, C1 = (0.01 × 255)², C2 = (0.03 × 255)²; 1 means identical;
- `psnr300`: PSNR over R, G and B at the same resolution.

At 300 dpi every preset's images are drawn at or above their own resolution, so the score no longer depends on a
non-integer resampling. The 72-dpi PSNR column stays, for continuity with the M0 numbers above. A corpus test
requires High quality ≥ Screen ≥ E-mail in SSIM on phone-photos, scan-colour, scan-grey and mixed-text-photos.

The same iteration downsamples soft masks with their image (in the safe case: 8-bit DeviceGray, Flate or
unfiltered, no /Decode other than [0 1], no /Matte, and only when the result is smaller; others are counted as
`softMasksKept`), removes any ICC profile ImageIO may embed in the re-encoded JPEGs (the image dictionary's
/ColorSpace governs: ISO 32000-1, 8.9.5), and adds `smask-photo.pdf` to the corpus. The tables above are from M0; the next bench run gives the new numbers.

## Target size (M1)

The « Fit under N MB » mode (product decision P6, `Engine/Sources/PlumeEngine/TargetSize.swift`) runs the engine with
the steps of a fixed ladder, from the gentlest to the strongest (max dpi / JPEG quality):

| step | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 (floor) |
|---|---|---|---|---|---|---|---|---|
| dpi / quality | 200 / 0.82 | 170 / 0.76 | 144 / 0.70 | 120 / 0.62 | 96 / 0.55 | 96 / 0.45 | 84 / 0.42 | 72 / 0.40 |

Steps 1, 3 and 5 are the High quality, Screen and E-mail presets.

- A step fits when its result is at most the target and at least 5 % smaller than the original (P5).
- A binary search finds the gentlest fitting step. Sizes are not always monotone, so it then tries once the nearest
  gentler step it has not tried yet. On this ladder that makes at most 4 attempts (a cap of 5 is enforced).
- Only the winner is saved, under the usual « (compressed) » name, and never over an existing file.
- If the original is already under the target, nothing is written.
- If even the floor does not fit, nothing is saved, and the app gives the smallest acceptable size.

The floor (`TargetSize.floor`, 72 dpi / 0.40) is provisional: floor to be confirmed by a bench run (target-ratio
columns). `plume-bench --target-ratios 0.10,0.05,0.04,0.03` (as `bench.yml` runs it) adds:

- a `step-…` row for every ladder step, with its SSIM300;
- a « Target size » section: the chosen step, the size, SSIM300 and the attempts at each ratio of each file's size;
- a table of SSIM300 per ladder step and file, next to Ghostscript /ebook on the same files.

The floor should be the strongest step whose SSIM300 stays close to /ebook's on the photo and scan files.
