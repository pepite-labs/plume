# Test corpus — sources and licence

The PDF test corpus is **generated**, never committed. `make_corpus.py` writes it, with `manifest.json`, into a folder
outside the repository:

```
python -m pip install --require-hashes --only-binary :all: -r tools/corpus/requirements.txt
python -I tools/corpus/make_corpus.py --out <folder outside the repository> [--small]
python -I -m unittest discover -s tools/corpus/tests
```

## Where the content comes from

- **Every image is drawn procedurally by `make_corpus.py`** from one fixed seed (`random.Random(20261222)`):
  gradients, shapes, strokes and noise made with Pillow. No photograph, scan or other third-party picture is used.
- **No font is rasterised and none is embedded.** The « text » of the scans is glyph-like strokes; the real text uses
  the PDF base-14 font Helvetica by name, which every PDF reader supplies. The words are random syllables.
- `edge-cases.pdf`, `signed.pdf`, `unsigned-signature-field.pdf`, `smask-photo.pdf`, `damaged-xref.pdf` and
  `truncated.pdf` are written by `rawpdf.py`, a small standard-library PDF writer, for the objects reportlab cannot
  produce (odd colour spaces, masks, `/Decode` arrays, shared images, Form XObjects, a signature field) and for files
  damaged on purpose.
- `not-a-pdf.pdf` is seeded random bytes (`random.Random(20261222 + 1)`).
- reportlab runs with `invariant=1`. Two runs on the same machine give byte-identical files. Other platforms or
  library builds may give different bytes, so tests assert the manifest's expectations, not the hashes.

## Licence

The generator's output is the Plume authors' own work, dedicated to the public domain under
[CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/). The generator itself is part of Plume
(GPL-3.0-or-later). reportlab (BSD), Pillow (MIT-CMU) and charset-normalizer (MIT) are only used to generate the
corpus: see `requirements.txt`.

## The files

| File | Content | Exercises |
|---|---|---|
| `scan-colour-300dpi.pdf` | 3 A4 pages, 2480×3508 RGB « paper » with noise, glyph strokes, a stamp and a photo patch; JPEG q92 | downsampling a DCT image |
| `scan-grey-300dpi.pdf` | 3 pages, the same in grey (mode L), stored raw + Flate | Flate decoding, grey JPEG |
| `phone-photos.pdf` | 4 pages, 4032×3024 JPEG q90 « photos », fitted to A4 | the typical phone case |
| `mixed-text-photos.pdf` | 2 pages of Helvetica paragraphs, 3 photos of 3000 px per page, one RGBA image (an `/SMask`) | text kept, SMask left alone |
| `text-only.pdf` | 10 pages of text | already optimised |
| `vector-only.pdf` | 3 pages of shapes, curves and a bar chart, with titles | already optimised |
| `already-optimised.pdf` | a 700×1000 px JPEG q60 drawn at about 96 dpi | already optimised |
| `edge-cases.pdf` | 4 pages (see below) | the skip rules |
| `encrypted.pdf` | 1 page, encrypted with a user password | refused: password required |
| `signed.pdf` | 1 page with a signature field that has a value, `/SigFlags 3` (written by `rawpdf.py`; placeholder signature bytes, no certificate) | refused as signed |
| `unsigned-signature-field.pdf` | the same with an empty signature field (no `/V`) and `/SigFlags 1` | not signed: must not be refused |
| `smask-photo.pdf` | 3 pages, one 2000×1500 photo with a soft mask (8-bit DeviceGray, Flate) per page over a coloured page (written by `rawpdf.py`): a Flate RGB photo, a JPEG photo sharing its mask, a JPEG photo whose mask has `/Decode [1 0]` | soft masks downsampled with their image; a shared mask handled once; a mask outside the safe case kept (`softMasksKept`) |
| `restricted.pdf` | 1 page, encrypted with an empty user password and an owner password (printing allowed; changes, copying and annotations denied) | opens without a password, refused as restricted |
| `damaged-xref.pdf` | 2 pages, one 1000×750 Flate RGB photo each (written by `rawpdf.py`); every xref entry then points 7 bytes past its object (same length, valid syntax) | qpdf rebuilds the xref table while reading: compressed, and reported as repaired |
| `truncated.pdf` | the first 40 % of a 2-page photo document written by `rawpdf.py`: the cut falls in the image data, before the page tree, the catalog and the xref table | refused as unreadable, never a crash |
| `not-a-pdf.pdf` | 32 KiB of seeded random bytes | refused as unreadable |

`edge-cases.pdf`:

- **page 1**, one image per skip rule (all 128 px, above the 64-px minimum, so each has exactly one reason):
  - an Indexed 8-bit image;
  - a DeviceCMYK Flate image and a DeviceCMYK JPEG. The JPEG is Pillow's CMYK encoding (Adobe convention), so some
    viewers show it darker or inverted; it only has to be skipped;
  - a 1-bit `/ImageMask`;
  - a 16-bit RGB image;
  - a grey image with `/Decode [1 0]`;
  - an RGB image with a colour-key `/Mask` array;
  - a 32-px RGB image (below the minimum);
- **pages 2 and 3**, one RGB image shared by both pages;
- **page 3**, a Form XObject holding an image, and a Form XObject whose `/Resources` name itself (cycle test);
- **page 4**, no `/Resources` of its own: its image comes from the `/Resources` of the Pages node.

## `manifest.json`

The single source of truth for the Swift tests and the benchmark. For each file it gives:

- `kind`, `pages`, `has_text`, `images`, `bytes` and `sha256`;
- `expected`: the outcome per preset (`screen`, `email`, `highQuality`). An outcome is `compressed`,
  `alreadyOptimised`, `passwordRequired`, `restricted`, `signed`, `unreadable`, or `any` when the outcome is not
  asserted;
- for the photo files, `screen_max_ratio`: a provisional upper bound of output size divided by input size, with the
  qpdf+ImageIO engine and the Screen preset, on the full corpus only (`small: false`);
- for `edge-cases.pdf`: `edge_images` (name, pages, `eligible` or `skip` with its reason), `skip_counts` and
  `eligible_images`.
- for `damaged-xref.pdf`: `repaired: true` (the report must say so) and `xref_shift`; for `truncated.pdf`:
  `complete_bytes` (the size before the cut); `truncated.pdf` and `not-a-pdf.pdf` have `pages: 0`;
- for `smask-photo.pdf`: `smask_images` (images with a soft mask), `smask_masks` (distinct masks), `smask_shared`
  (masks used by more than one image) and `smask_resamplable` (masks in the safe case Plume downsamples).

`--small` makes the images 4 times smaller (same files, pages and objects; `already-optimised.pdf` is unchanged).
Use it for quick tests only.
