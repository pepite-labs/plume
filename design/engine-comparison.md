# Plume — engine comparison (M0)

Status: **to be filled from the first bench run.** No decision is recorded yet; product decision P4 (qpdf + ImageIO)
stands until then.

## Method

The `bench` workflow (`.github/workflows/bench.yml`, on a macOS Intel runner, `macos-26-intel`, non-blocking)
generates the synthetic corpus (`tools/corpus/`, see its `SOURCES.md`) and runs `plume-bench` (`Engine/Sources/plume-bench/`):

- **qpdf-imageio**, with each preset (Screen, E-mail, High quality): Plume's engine;
- **pdfkit**: `PDFDocument.write(to:withOptions:)` with `.saveImagesAsJPEGOption` and
  `.optimizeImagesForScreenOption` (no presets);
- **qpdf-lossless**: the lossless clean-up alone (object streams, Flate recompression);
- **ghostscript** 10.08.1 `/ebook` and `/screen`: a reference only, built in the workflow from the pinned source
  archive (`tools/bench/build-ghostscript.sh`, bundled libraries), run as an external command, never linked or
  shipped.

Measured per file and engine: size before and after and their ratio, pages kept, text kept (PDFKit's text of every
page), PSNR of page 1 against the original (rendered at 144 dpi, box-averaged to 72 dpi), time (Intel runner,
not Apple silicon), and the engine's per-image counts. The workflow uploads `comparison.md` and `comparison.csv` as
the `comparison` artifact.

## Results

Filled from the first bench run.

## Decision

Filled from the first bench run: the engine for M1 and the preset values (dpi, JPEG quality), then the corpus test
thresholds tightened to the measured values minus a margin.
