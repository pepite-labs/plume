#!/usr/bin/env python3
"""Generate Plume's synthetic PDF test corpus (see SOURCES.md). Run with ``python -I``.

    python -I tools/corpus/make_corpus.py --out <dir outside any git working tree> [--small]

Everything is procedural and seeded (``random.Random(20261222)``); reportlab runs with ``invariant=1``. No font is
rasterised: the « text » of the scans is glyph-like strokes; real text uses the base-14 Helvetica, not embedded.
The script writes ``manifest.json`` next to the PDFs: the single source of truth for the Swift tests and the bench
(kind, pages, text, expected outcome per preset, provisional thresholds, the edge-case images and their skip reasons).

``--small`` divides the image sizes by 4 (same files, same pages, same objects): for quick tests. Ratio thresholds
apply to the full corpus only (``manifest["small"]``).
"""
import argparse
import hashlib
import io
import json
import os
import random
import subprocess
import sys
import time

from PIL import Image, ImageChops, ImageDraw, ImageFilter
from reportlab import rl_config
from reportlab.lib.pagesizes import A4
from reportlab.lib.utils import ImageReader
from reportlab.pdfgen import canvas

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))   # python -I does not add the script folder
import rawpdf  # noqa: E402
from rawpdf import Name, Raw  # noqa: E402

SEED = 20261222
PRESETS = ("screen", "email", "highQuality")
SKIP_REASONS = ("indexed", "cmyk", "imageMask", "bitsPerComponent16", "decode", "colorKeyMask", "small")
rl_config.useA85 = 0                       # Flate only: an ASCII85 + Flate chain would be a « filter chain » skip


# ---------------------------------------------------------------- helpers
def has_git_ancestor(path):
    """True when ``path`` or one of its ancestors holds a ``.git`` entry (folder or file)."""
    d = os.path.abspath(path)
    while True:
        if os.path.exists(os.path.join(d, ".git")):
            return True
        parent = os.path.dirname(d)
        if parent == d:
            return False
        d = parent


def inside_repo(path):
    d = os.path.abspath(path)
    while not os.path.exists(d):
        d = os.path.dirname(d)
    try:
        r = subprocess.run(("git", "rev-parse", "--is-inside-work-tree"), cwd=d, capture_output=True)
    except OSError:                                  # git missing: refuse when a .git entry is found above
        return has_git_ancestor(d)
    return (r.returncode == 0 and r.stdout.strip() == b"true") or has_git_ancestor(d)


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def new_canvas(path):
    return canvas.Canvas(path, pagesize=A4, invariant=1, pageCompression=1)


def jpeg_bytes(img, quality):
    b = io.BytesIO()
    img.save(b, "JPEG", quality=quality, optimize=False, progressive=False, subsampling=0 if quality >= 90 else 2)
    return b.getvalue()


class Gen:
    """All randomness flows from one seeded generator, in a fixed order."""

    def __init__(self, scale):
        self.rng = random.Random(SEED)
        self.scale = scale

    def px(self, n):
        return max(16, int(n / self.scale))

    def noise_tile(self, size, amplitude, mode="L"):
        """A noise tile centred on 128, from the seeded generator (Pillow's own noise is not seeded)."""
        bands = 1 if mode == "L" else 3
        span = 2 * amplitude + 1
        data = bytes(128 - amplitude + b % span for b in self.rng.randbytes(size * size * bands))
        return Image.frombytes(mode, (size, size), data)

    def tiled(self, tile, w, h):
        out = Image.new(tile.mode, (w, h))
        for y in range(0, h, tile.height):
            for x in range(0, w, tile.width):
                out.paste(tile, (x, y))
        return out

    def add_noise(self, img, amplitude):
        """img + noise - 128, clipped: fine grain that JPEG and Flate cannot fully remove."""
        n = self.tiled(self.noise_tile(241, amplitude, img.mode), img.width, img.height)
        return ImageChops.add(img, n, scale=1.0, offset=-128)

    def colour(self, lo=0, hi=255):
        return tuple(self.rng.randint(lo, hi) for _ in range(3))

    def photo(self, w, h):
        """A « photo »: three rotated gradients as R, G, B, soft shapes, a blur, then fine noise."""
        chans = []
        for _ in range(3):
            g = Image.linear_gradient("L").rotate(self.rng.uniform(0, 360), resample=Image.BICUBIC, expand=False)
            chans.append(g.resize((w, h), Image.BICUBIC))
        img = Image.merge("RGB", chans)
        d = ImageDraw.Draw(img)
        for _ in range(14):
            x0, y0 = self.rng.randint(-w // 4, w), self.rng.randint(-h // 4, h)
            x1, y1 = x0 + self.rng.randint(w // 10, w // 2), y0 + self.rng.randint(h // 10, h // 2)
            if self.rng.random() < 0.5:
                d.ellipse((x0, y0, x1, y1), fill=self.colour())
            else:
                pts = [(self.rng.randint(x0, x1), self.rng.randint(y0, y1)) for _ in range(5)]
                d.polygon(pts, fill=self.colour())
        img = img.filter(ImageFilter.GaussianBlur(radius=max(1, w // 300)))
        d = ImageDraw.Draw(img)
        for _ in range(40):                                        # sharp detail: twigs, edges
            x, y = self.rng.randint(0, w), self.rng.randint(0, h)
            d.line([(x, y), (x + self.rng.randint(-w // 8, w // 8), y + self.rng.randint(-h // 8, h // 8))],
                   fill=self.colour(0, 90), width=max(1, w // 800))
        return self.add_noise(img, 10)

    def glyph_rows(self, img, box, ink, size):
        """Rows of glyph-like strokes (no font): words of 2–9 « letters » of 2–4 segments each."""
        d = ImageDraw.Draw(img)
        x0, y0, x1, y1 = box
        line_h = int(size * 1.6)
        y = y0
        width = max(1, size // 9)
        while y + size < y1:
            x = x0
            line_end = x1 - self.rng.randint(0, (x1 - x0) // 5)
            while x + size < line_end:
                for _ in range(self.rng.randint(2, 9)):
                    gx, gy = x, y
                    pts = [(gx + self.rng.randint(0, size // 2), gy + self.rng.randint(0, size))
                           for _ in range(self.rng.randint(3, 5))]
                    d.line(pts, fill=ink, width=width)
                    x += int(size * 0.6)
                x += size
            y += line_h
            if self.rng.random() < 0.15:
                y += line_h                                         # paragraph gap

    def scan_page(self, w, h, mode):
        paper = (246, 244, 236) if mode == "RGB" else 244
        img = Image.new(mode, (w, h), paper)
        m = w // 12
        ink = (40, 42, 60) if mode == "RGB" else 45
        size = max(6, w // 95)
        self.glyph_rows(img, (m, m, w - m, h - m), ink, size)
        d = ImageDraw.Draw(img)
        if mode == "RGB":                                           # a stamp and a photo patch
            cx, cy, r = int(w * 0.72), int(h * 0.82), w // 10
            for k in range(3):
                d.ellipse((cx - r + k, cy - r + k, cx + r - k, cy + r - k), outline=(40, 70, 170))
            self.glyph_rows(img, (cx - r // 2, cy - r // 4, cx + r // 2, cy + r // 4), (40, 70, 170), max(4, r // 8))
            patch = self.photo(w // 3, w // 4)
            img.paste(patch, (m, int(h * 0.55)))
        img = img.filter(ImageFilter.GaussianBlur(radius=0.6))
        return self.add_noise(img, 6)

    def words(self, n):
        syll = ["la", "mi", "to", "ne", "ru", "sa", "pe", "lo", "ka", "di", "ver", "plu", "mon", "tar", "sel", "bri",
                "ga", "fo", "ni", "que", "an", "or", "es", "il"]
        out = []
        for _ in range(n):
            out.append("".join(self.rng.choice(syll) for _ in range(self.rng.randint(1, 4))))
        return out

    def paragraph(self, c, x, y, width, lines, size=10):
        c.setFont("Helvetica", size)
        for _ in range(lines):
            line, words = "", self.words(30)
            for w in words:
                if c.stringWidth(line + " " + w, "Helvetica", size) > width:
                    break
                line = (line + " " + w).strip()
            c.drawString(x, y, line[:1].upper() + line[1:])
            y -= size * 1.35
        return y

    def jpeg_file(self, img, quality):
        """An ImageReader over JPEG bytes: reportlab copies them as is (/DCTDecode). In memory, not a file: reportlab
        names an image after its file path, which would make the output depend on the folder."""
        return ImageReader(io.BytesIO(jpeg_bytes(img, quality)))


# ---------------------------------------------------------------- the files
def fit(c, src, w_px, h_px, margin=28):
    pw, ph = A4
    s = min((pw - 2 * margin) / w_px, (ph - 2 * margin) / h_px)
    w, h = w_px * s, h_px * s
    c.drawImage(src, (pw - w) / 2, (ph - h) / 2, w, h)


def scan_colour(g, path):
    c = new_canvas(path)
    w, h = g.px(2480), g.px(3508)
    for _ in range(3):
        c.drawImage(g.jpeg_file(g.scan_page(w, h, "RGB"), 92), 0, 0, *A4)
        c.showPage()
    c.save()
    return {"kind": "scan", "pages": 3, "has_text": False, "images": 3, "image_px": [w, h],
            "expected": {p: "compressed" for p in PRESETS}, "screen_max_ratio": 0.40}


def scan_grey(g, path):
    c = new_canvas(path)
    w, h = g.px(2480), g.px(3508)
    for _ in range(3):
        c.drawImage(ImageReader(g.scan_page(w, h, "L")), 0, 0, *A4)   # a PIL image: raw + Flate
        c.showPage()
    c.save()
    return {"kind": "scan", "pages": 3, "has_text": False, "images": 3, "image_px": [w, h],
            "expected": {p: "compressed" for p in PRESETS}, "screen_max_ratio": 0.35}


def phone_photos(g, path):
    c = new_canvas(path)
    w, h = g.px(4032), g.px(3024)
    for _ in range(4):
        fit(c, g.jpeg_file(g.photo(w, h), 90), w, h)
        c.showPage()
    c.save()
    return {"kind": "photos", "pages": 4, "has_text": False, "images": 4, "image_px": [w, h],
            "expected": {p: "compressed" for p in PRESETS}, "screen_max_ratio": 0.25}


def mixed(g, path):
    c = new_canvas(path)
    pw, ph = A4
    s = g.px(3000)
    pages = 2
    for p in range(pages):
        y = g.paragraph(c, 50, ph - 60, pw - 100, 8)
        for k in range(3):
            iw, ih = s, int(s * 0.75)
            src = g.jpeg_file(g.photo(iw, ih), 90)
            bw = (pw - 100 - 20) / 3
            c.drawImage(src, 50 + k * (bw + 10), y - bw * 0.75 - 10, bw, bw * 0.75)
        y = g.paragraph(c, 50, y - bw * 0.75 - 40, pw - 100, 12)
        if p == 0:                                              # one RGBA image: an /SMask
            a = g.photo(g.px(1200), g.px(900)).convert("RGBA")
            alpha = Image.radial_gradient("L").resize(a.size).point(lambda v: 255 - v)
            a.putalpha(alpha)
            c.drawImage(ImageReader(a), 150, 60, 300, 225, mask="auto")
        c.showPage()
    c.save()
    return {"kind": "mixed", "pages": pages, "has_text": True, "images": 3 * pages + 1, "smask_images": 1,
            "image_px": [s, int(s * 0.75)], "expected": {p: "compressed" for p in PRESETS},
            "screen_max_ratio": 0.55}


def text_only(g, path):
    c = new_canvas(path)
    pw, ph = A4
    for i in range(10):
        c.setFont("Helvetica-Bold", 16)
        c.drawString(50, ph - 60, "Chapter %d" % (i + 1))
        y = ph - 90
        while y > 80:
            y = g.paragraph(c, 50, y, pw - 100, 6) - 10
        c.showPage()
    c.save()
    return {"kind": "text", "pages": 10, "has_text": True, "images": 0,
            "expected": {p: "alreadyOptimised" for p in PRESETS}}


def vector_only(g, path):
    c = new_canvas(path)
    pw, ph = A4
    for page in range(3):
        c.setFont("Helvetica-Bold", 14)
        c.drawString(50, ph - 50, "Figure %d" % (page + 1))
        bars = [g.rng.randint(20, 300) for _ in range(12)]          # a bar chart
        for i, v in enumerate(bars):
            c.setFillColorRGB(*[x / 255 for x in g.colour(40, 220)])
            c.rect(60 + i * 38, 420, 28, v, stroke=0, fill=1)
        c.setStrokeColorRGB(0, 0, 0)
        c.line(55, 420, 530, 420)
        c.line(55, 420, 55, 740)
        p = c.beginPath()                                           # a curve and shapes
        p.moveTo(60, 200)
        for i in range(10):
            p.curveTo(80 + i * 45, g.rng.randint(100, 380), 100 + i * 45, g.rng.randint(100, 380), 105 + i * 45, 200)
        c.drawPath(p, stroke=1, fill=0)
        for _ in range(8):
            c.setFillColorRGB(*[x / 255 for x in g.colour(80, 250)], alpha=0.6)
            c.circle(g.rng.randint(80, 520), g.rng.randint(60, 380), g.rng.randint(10, 50), stroke=1, fill=1)
        c.showPage()
    c.save()
    return {"kind": "vector", "pages": 3, "has_text": True, "images": 0,
            "expected": {p: "alreadyOptimised" for p in PRESETS}}


def already_optimised(g, path):
    """A 700×1000 px JPEG q60 drawn 525×750 pt: about 96 dpi, under every preset's target, so nothing to gain."""
    c = new_canvas(path)
    pw, ph = A4
    w, h = 700, 1000                                                # not scaled by --small: the dpi is the point
    c.drawImage(g.jpeg_file(g.photo(w, h), 60), (pw - 525) / 2, (ph - 750) / 2, 525, 750)
    c.showPage()
    c.save()
    return {"kind": "optimised", "pages": 1, "has_text": False, "images": 1, "image_px": [w, h],
            "expected": {p: "alreadyOptimised" for p in PRESETS}}


def encrypted(g, path):
    """Encrypted with a user password: Plume refuses it, the file needs a password (P5)."""
    from reportlab.lib import pdfencrypt
    enc = pdfencrypt.StandardEncryption("plume-test", ownerPassword="plume-owner", strength=128)
    c = canvas.Canvas(path, pagesize=A4, invariant=1, pageCompression=1, encrypt=enc)
    g.paragraph(c, 50, A4[1] - 60, A4[0] - 100, 10)
    c.showPage()
    c.save()
    return {"kind": "encrypted", "pages": 1, "has_text": True, "images": 0, "user_password": "plume-test",
            "expected": {p: "passwordRequired" for p in PRESETS}}


def signature_document(path, signed):
    """A one-page document with a signature field, written by rawpdf.py. ``signed``: the field has a value (a
    signature dictionary with placeholder bytes, no real certificate) and /SigFlags is 3; otherwise the field is empty
    (not signed yet) and /SigFlags is 1, which only says that a signature field exists."""
    W = rawpdf.Writer()
    font = W.add({"Type": Name("Font"), "Subtype": Name("Type1"), "BaseFont": Name("Helvetica"),
                  "Encoding": Name("WinAnsiEncoding")})
    pages_root = W.reserve()
    page_ref = W.reserve()
    field_dict = {"Type": Name("Annot"), "Subtype": Name("Widget"), "FT": Name("Sig"), "T": "Signature1",
                  "Rect": [0, 0, 0, 0], "F": 132, "P": page_ref}
    if signed:
        field_dict["V"] = W.add({"Type": Name("Sig"), "Filter": Name("Adobe.PPKLite"),
                                 "SubFilter": Name("adbe.pkcs7.detached"), "ByteRange": [0, 0, 0, 0],
                                 "Contents": Raw("<" + "00" * 64 + ">")})
    field = W.add(field_dict)
    title = "a signed document" if signed else "an empty signature field"
    text = "BT /F1 12 Tf 50 780 Td (Plume corpus: %s) Tj ET\n" % title
    content = W.add_stream(text.encode("latin-1"))
    W.add({"Type": Name("Page"), "Parent": pages_root, "MediaBox": [0, 0, 595, 842], "Contents": content,
           "Resources": {"Font": {"F1": font}}, "Annots": [field]}, ref=page_ref)
    W.add({"Type": Name("Pages"), "Kids": [page_ref], "Count": 1}, ref=pages_root)
    root = W.add({"Type": Name("Catalog"), "Pages": pages_root,
                  "AcroForm": {"Fields": [field], "SigFlags": 3 if signed else 1}})
    W.write(path, root)


def signed(g, path):
    """Signed: Plume refuses it, since rewriting the file would invalidate the signature (P5)."""
    signature_document(path, signed=True)
    return {"kind": "signed", "pages": 1, "has_text": True, "images": 0,
            "expected": {p: "signed" for p in PRESETS}}


def unsigned_field(g, path):
    """An empty signature field with /SigFlags 1: not signed, so it must NOT be refused (any outcome but an error)."""
    signature_document(path, signed=False)
    return {"kind": "unsignedField", "pages": 1, "has_text": True, "images": 0,
            "expected": {p: "any" for p in PRESETS}}


def edge_cases(g, path):
    """Written by rawpdf.py: one object per skip rule, a shared image, a Form holding an image, a Form that references
    itself, and a page that inherits its /Resources from the Pages node."""
    W = rawpdf.Writer()
    s = 128                                                         # above the 64-px minimum, so each skip has
    images = []                                                     # exactly its own reason

    def rgb(w, h):
        return g.photo(w, h).tobytes()

    def img(name, data, d, compress=True, pages=(), expect="eligible", reason=None):
        d = dict({"Type": Name("XObject"), "Subtype": Name("Image")}, **d)
        ref = W.add_stream(data, d, compress=compress)
        images.append({"name": name, "pages": list(pages), "expect": expect, "reason": reason})
        return ref

    # page 1: one image per skip rule
    pal = bytes(v for _ in range(256) for v in g.colour())
    idx = img("indexed", bytes(g.rng.randrange(256) for _ in range(s * s)),
              {"Width": s, "Height": s, "BitsPerComponent": 8,
               "ColorSpace": [Name("Indexed"), Name("DeviceRGB"), 255, Raw("<" + pal.hex() + ">")]},
              pages=[1], expect="skip", reason="indexed")
    cmyk_img = g.photo(s, s).convert("CMYK")
    cmyk_flate = img("cmyk-flate", cmyk_img.tobytes(),
                     {"Width": s, "Height": s, "BitsPerComponent": 8, "ColorSpace": Name("DeviceCMYK")},
                     pages=[1], expect="skip", reason="cmyk")
    cmyk_jpeg = img("cmyk-jpeg", jpeg_bytes(cmyk_img, 85),
                    {"Width": s, "Height": s, "BitsPerComponent": 8, "ColorSpace": Name("DeviceCMYK"),
                     "Filter": Name("DCTDecode")}, compress=False, pages=[1], expect="skip", reason="cmyk")
    mask_bits = Image.new("1", (s, s), 1)
    ImageDraw.Draw(mask_bits).ellipse((8, 8, s - 8, s - 8), fill=0)
    imask = img("image-mask", mask_bits.tobytes(),
                {"Width": s, "Height": s, "ImageMask": True, "BitsPerComponent": 1},
                pages=[1], expect="skip", reason="imageMask")
    raw8 = rgb(s, s)
    raw16 = bytes(b for v in raw8 for b in (v, v))                  # 16-bit big endian: high byte, low byte
    bpc16 = img("rgb-16bit", raw16, {"Width": s, "Height": s, "BitsPerComponent": 16, "ColorSpace": Name("DeviceRGB")},
                pages=[1], expect="skip", reason="bitsPerComponent16")
    dec = img("decode-array", g.photo(s, s).convert("L").tobytes(),
              {"Width": s, "Height": s, "BitsPerComponent": 8, "ColorSpace": Name("DeviceGray"), "Decode": [1, 0]},
              pages=[1], expect="skip", reason="decode")
    ckey = img("colour-key-mask", rgb(s, s),
               {"Width": s, "Height": s, "BitsPerComponent": 8, "ColorSpace": Name("DeviceRGB"),
                "Mask": [200, 255, 200, 255, 200, 255]}, pages=[1], expect="skip", reason="colorKeyMask")
    small = img("small-32px", rgb(32, 32),
                {"Width": 32, "Height": 32, "BitsPerComponent": 8, "ColorSpace": Name("DeviceRGB")},
                pages=[1], expect="skip", reason="small")
    font = W.add({"Type": Name("Font"), "Subtype": Name("Type1"), "BaseFont": Name("Helvetica"),
                  "Encoding": Name("WinAnsiEncoding")})

    # page 2 and 3: a shared image; page 3: a Form with an image, a Form that names itself
    shared = img("shared", rgb(s * 2, s * 2),
                 {"Width": s * 2, "Height": s * 2, "BitsPerComponent": 8, "ColorSpace": Name("DeviceRGB")},
                 pages=[2, 3])
    in_form = img("in-form", rgb(s, s),
                  {"Width": s, "Height": s, "BitsPerComponent": 8, "ColorSpace": Name("DeviceRGB")}, pages=[3])
    form = W.add_stream(b"q 200 0 0 200 0 0 cm /Im0 Do Q",
                        {"Type": Name("XObject"), "Subtype": Name("Form"), "BBox": [0, 0, 200, 200],
                         "Resources": {"XObject": {"Im0": in_form}}})
    selfref = W.reserve()
    W.add_stream(b"0 0 1 rg 0 0 50 50 re f",                       # never draws itself: only the reference cycles
                 {"Type": Name("XObject"), "Subtype": Name("Form"), "BBox": [0, 0, 50, 50],
                  "Resources": {"XObject": {"Self": selfref}}}, ref=selfref)
    # page 4: no /Resources of its own (inherited from the Pages node)
    inherited = img("inherited-resources", rgb(s, s),
                    {"Width": s, "Height": s, "BitsPerComponent": 8, "ColorSpace": Name("DeviceRGB")}, pages=[4])

    def label(text, x, y):
        t = text.replace("\\", "\\\\").replace("(", "\\(").replace(")", "\\)")
        return "BT /F1 9 Tf %d %d Td (%s) Tj ET\n" % (x, y, t)

    def place(name, x, y, w=120, h=120):
        return "q %d 0 0 %d %d %d cm /%s Do Q\n" % (w, h, x, y, name)

    p1 = [("Idx", idx, "Indexed"), ("Cm", cmyk_flate, "DeviceCMYK Flate"), ("Cj", cmyk_jpeg, "DeviceCMYK JPEG"),
          ("Msk", imask, "1-bit ImageMask"), ("B16", bpc16, "16-bit RGB"), ("Dec", dec, "Decode [1 0]"),
          ("Ck", ckey, "colour-key Mask"), ("Sm", small, "32 px")]
    content, xo = [label("Plume corpus: edge cases (one image per skip rule)", 50, 800)], {}
    for i, (n, ref, text) in enumerate(p1):
        x, y = 50 + (i % 3) * 170, 620 - (i // 3) * 190
        content.append("0.8 0.2 0.2 rg\n" if n == "Msk" else "")
        content.append(place(n, x, y))
        content.append("0 0 0 rg\n" + label(text, x, y - 14))
        xo[n] = ref
    pages_root = W.reserve()
    page_refs = []

    def page(stream, resources=None):
        c = W.add_stream(stream.encode("latin-1"))
        d = {"Type": Name("Page"), "Parent": pages_root, "MediaBox": [0, 0, 595, 842], "Contents": c}
        if resources is not None:
            d["Resources"] = resources
        page_refs.append(W.add(d))

    page("".join(content), {"Font": {"F1": font}, "XObject": xo})
    page(label("Shared image (also on page 3)", 50, 800) + place("Sh", 50, 400, 400, 400),
         {"Font": {"F1": font}, "XObject": {"Sh": shared}})
    page(label("Shared image, a Form holding an image, a Form that names itself", 50, 800) +
         place("Sh", 50, 500, 250, 250) + "q 1 0 0 1 320 500 cm /Fm Do Q\n" + "q 1 0 0 1 50 300 cm /Fs Do Q\n",
         {"Font": {"F1": font}, "XObject": {"Sh": shared, "Fm": form, "Fs": selfref}})
    page(label("Resources inherited from the Pages node", 50, 800) + place("In", 50, 400, 300, 300))
    W.add({"Type": Name("Pages"), "Kids": page_refs, "Count": len(page_refs),
           "Resources": {"Font": {"F1": font}, "XObject": {"In": inherited}}}, ref=pages_root)
    root = W.add({"Type": Name("Catalog"), "Pages": pages_root})
    W.write(path, root)
    counts = {r: sum(1 for i in images if i["reason"] == r) for r in SKIP_REASONS}
    return {"kind": "edge", "pages": 4, "has_text": True, "images": len(images), "edge_images": images,
            "skip_counts": counts, "eligible_images": sum(1 for i in images if i["expect"] == "eligible"),
            "form_cycle": True, "expected": {p: "any" for p in PRESETS}}


def smask_photo(g, path):
    """Written by rawpdf.py: three photos with soft masks (/SMask, 8-bit DeviceGray, Flate) over a coloured page, one
    per page. Page 1: a Flate RGB photo (like a PNG with alpha); page 2: a JPEG photo that shares page 1's mask (the
    mask must be handled once); page 3: a JPEG photo whose mask has /Decode [1 0], outside the one case Plume
    resamples (kept at its size: `softMasksKept`). Added after the other files, so their bytes do not change."""
    W = rawpdf.Writer()
    w, h = g.px(2000), g.px(1500)
    font = W.add({"Type": Name("Font"), "Subtype": Name("Type1"), "BaseFont": Name("Helvetica"),
                  "Encoding": Name("WinAnsiEncoding")})

    def alpha():
        """Opaque in the middle, fading out towards the edges, with a few soft shapes: smooth, as masks usually are."""
        a = Image.radial_gradient("L").resize((w, h), Image.BICUBIC).point(lambda v: 255 - min(255, v * 2 // 3))
        d = ImageDraw.Draw(a)
        for _ in range(5):
            x0, y0 = g.rng.randint(0, w), g.rng.randint(0, h)
            d.ellipse((x0, y0, x0 + w // 6, y0 + h // 6), fill=g.rng.randint(0, 120))
        return a.filter(ImageFilter.GaussianBlur(radius=max(1, w // 200))).tobytes()

    def mask(extra=None):
        d = {"Type": Name("XObject"), "Subtype": Name("Image"), "Width": w, "Height": h, "BitsPerComponent": 8,
             "ColorSpace": Name("DeviceGray")}
        d.update(extra or {})
        return W.add_stream(alpha(), d)

    def image(photo, smask, jpeg):
        d = {"Type": Name("XObject"), "Subtype": Name("Image"), "Width": w, "Height": h, "BitsPerComponent": 8,
             "ColorSpace": Name("DeviceRGB"), "SMask": smask}
        if jpeg:
            d["Filter"] = Name("DCTDecode")
            return W.add_stream(jpeg_bytes(photo, 90), d, compress=False)
        return W.add_stream(photo.tobytes(), d)

    shared = mask()
    kept = mask({"Decode": [1, 0]})
    images = [("a Flate photo with a soft mask", image(g.photo(w, h), shared, jpeg=False)),
              ("a JPEG photo sharing that soft mask", image(g.photo(w, h), shared, jpeg=True)),
              ("a soft mask with /Decode, kept at its size", image(g.photo(w, h), kept, jpeg=True))]
    pages_root = W.reserve()
    page_refs = []
    for text, ref in images:
        t = ("Plume corpus: " + text).replace("\\", "\\\\").replace("(", "\\(").replace(")", "\\)")
        stream = ("0.85 0.55 0.2 rg 0 0 595 842 re f\n0.2 0.35 0.7 rg 60 120 475 180 re f\n"
                  "q 535 0 0 401 30 220 cm /Im0 Do Q\n0 0 0 rg BT /F1 12 Tf 50 790 Td (%s) Tj ET\n" % t)
        content = W.add_stream(stream.encode("latin-1"))
        page_refs.append(W.add({"Type": Name("Page"), "Parent": pages_root, "MediaBox": [0, 0, 595, 842],
                                "Contents": content, "Resources": {"Font": {"F1": font}, "XObject": {"Im0": ref}}}))
    W.add({"Type": Name("Pages"), "Kids": page_refs, "Count": len(page_refs)}, ref=pages_root)
    root = W.add({"Type": Name("Catalog"), "Pages": pages_root})
    W.write(path, root)
    return {"kind": "smask", "pages": 3, "has_text": True, "images": 3, "image_px": [w, h],
            "smask_images": 3, "smask_masks": 2, "smask_shared": 1, "smask_resamplable": 1,
            "expected": {p: "compressed" for p in PRESETS}, "screen_max_ratio": 0.40}


# ---------------------------------------------------------------- refusals and damaged files (M1)
# Added after the files above, so their bytes do not change: they only draw from the seeded generator once every
# earlier file is written.

def restricted(g, path):
    """Encrypted with an empty user password and an owner password with restrictions: it opens without a password, but
    its author restricted changes. Plume leaves it as it is (P5)."""
    from reportlab.lib import pdfencrypt
    enc = pdfencrypt.StandardEncryption("", ownerPassword="plume-owner", canPrint=1, canModify=0, canCopy=0,
                                        canAnnotate=0, strength=128)
    c = canvas.Canvas(path, pagesize=A4, invariant=1, pageCompression=1, encrypt=enc)
    g.paragraph(c, 50, A4[1] - 60, A4[0] - 100, 10)
    c.showPage()
    c.save()
    return {"kind": "restricted", "pages": 1, "has_text": True, "images": 0, "owner_password": "plume-owner",
            "expected": {p: "restricted" for p in PRESETS}}


def photo_document(g, pages, w, h):
    """A rawpdf.Writer holding ``pages`` pages, each with one Flate RGB photo of w×h px over a coloured band and no
    text; the images are written first and the page tree and catalog last."""
    W = rawpdf.Writer()
    photos = [W.add_stream(g.photo(w, h).tobytes(), {"Type": Name("XObject"), "Subtype": Name("Image"), "Width": w,
                                                     "Height": h, "BitsPerComponent": 8,
                                                     "ColorSpace": Name("DeviceRGB")}) for _ in range(pages)]
    pages_root = W.reserve()
    page_refs = []
    for ref in photos:
        content = W.add_stream(b"0.2 0.35 0.7 rg 0 0 595 120 re f\nq 535 0 0 401 30 220 cm /Im0 Do Q\n")
        page_refs.append(W.add({"Type": Name("Page"), "Parent": pages_root, "MediaBox": [0, 0, 595, 842],
                                "Contents": content, "Resources": {"XObject": {"Im0": ref}}}))
    W.add({"Type": Name("Pages"), "Kids": page_refs, "Count": len(page_refs)}, ref=pages_root)
    root = W.add({"Type": Name("Catalog"), "Pages": pages_root})
    return W, root


XREF_SHIFT = 7


def shift_xref(data, shift):
    """``data`` with every in-use entry of its (single, classic) xref table moved ``shift`` bytes further: the table
    still parses, but no entry points at its object any more."""
    start = int(data[data.rindex(b"startxref\n") + len(b"startxref\n"):].split(b"\n", 1)[0])
    head, table = data[:start], data[start:]
    end = table.index(b"trailer\n")
    lines = table[:end].split(b"\n")
    for i, line in enumerate(lines):
        if len(line) == 19 and line.endswith(b" 00000 n "):            # 20-byte entries with their "\n"
            lines[i] = b"%010d 00000 n " % (int(line[:10]) + shift)
    return head + b"\n".join(lines) + table[end:]


def damaged_xref(g, path):
    """A valid two-page photo document whose xref entries all point 7 bytes past their objects (same length, valid
    syntax): qpdf rebuilds the table while reading it and warns, so the file is compressed and reported as repaired.
    No text: the original is damaged, so its text extraction is not a reference."""
    w, h = g.px(1000), g.px(750)
    W, root = photo_document(g, 2, w, h)
    W.write(path, root)
    with open(path, "rb") as f:
        data = f.read()
    with open(path, "wb") as f:
        f.write(shift_xref(data, XREF_SHIFT))
    return {"kind": "damaged", "pages": 2, "has_text": False, "images": 2, "image_px": [w, h], "repaired": True,
            "xref_shift": XREF_SHIFT, "expected": {p: "compressed" for p in PRESETS}}


TRUNCATED_FRACTION = 0.4


def truncated(g, path):
    """The first 40 % of a valid two-page photo document written by rawpdf.py: the cut falls in the image data, before
    the page tree, the catalog and the xref table, so the file cannot be repaired. Plume must refuse it as unreadable,
    never crash."""
    w, h = g.px(800), g.px(600)
    W, root = photo_document(g, 2, w, h)
    W.write(path, root)
    with open(path, "rb") as f:
        data = f.read()
    with open(path, "wb") as f:
        f.write(data[:int(len(data) * TRUNCATED_FRACTION)])
    return {"kind": "truncated", "pages": 0, "has_text": False, "images": 0, "complete_bytes": len(data),
            "expected": {p: "unreadable" for p in PRESETS}}


def not_a_pdf(g, path):
    """32 KiB of seeded random bytes under a .pdf name (its own generator, SEED + 1): refused as unreadable."""
    data = random.Random(SEED + 1).randbytes(32768)
    assert b"%PDF-" not in data
    with open(path, "wb") as f:
        f.write(data)
    return {"kind": "notPdf", "pages": 0, "has_text": False, "images": 0,
            "expected": {p: "unreadable" for p in PRESETS}}


FILES = (("scan-colour-300dpi.pdf", scan_colour), ("scan-grey-300dpi.pdf", scan_grey),
         ("phone-photos.pdf", phone_photos), ("mixed-text-photos.pdf", mixed), ("text-only.pdf", text_only),
         ("vector-only.pdf", vector_only), ("already-optimised.pdf", already_optimised),
         ("edge-cases.pdf", edge_cases), ("encrypted.pdf", encrypted), ("signed.pdf", signed),
         ("unsigned-signature-field.pdf", unsigned_field), ("smask-photo.pdf", smask_photo),
         ("restricted.pdf", restricted), ("damaged-xref.pdf", damaged_xref), ("truncated.pdf", truncated),
         ("not-a-pdf.pdf", not_a_pdf))


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--out", required=True, help="output folder (outside any git working tree)")
    ap.add_argument("--small", action="store_true", help="images 4 times smaller, for quick tests")
    a = ap.parse_args(argv)
    out = os.path.abspath(a.out)
    if inside_repo(out):
        raise SystemExit("--out must not be inside a git working tree (generated PDFs are never committed)")
    os.makedirs(out, exist_ok=True)
    g = Gen(4 if a.small else 1)
    t0 = time.time()
    files = {}
    for name, fn in FILES:
        path = os.path.join(out, name)
        entry = fn(g, path)
        entry["bytes"] = os.path.getsize(path)
        entry["sha256"] = sha256(path)
        files[name] = entry
    manifest = {"generator": "tools/corpus/make_corpus.py", "seed": SEED, "small": a.small,
                "presets": list(PRESETS), "skip_reasons": list(SKIP_REASONS),
                "outcomes": ["compressed", "alreadyOptimised", "passwordRequired", "restricted", "signed",
                             "unreadable", "any"],
                "thresholds_note": "screen_max_ratio = provisional upper bound of bytes_out / bytes_in with the "
                                   "qpdf+ImageIO engine and the Screen preset; full corpus only (small = false)",
                "python": sys.version.split()[0], "files": files}
    with open(os.path.join(out, "manifest.json"), "w", encoding="utf-8", newline="\n") as f:
        json.dump(manifest, f, indent=2, sort_keys=True)
        f.write("\n")
    total = sum(e["bytes"] for e in files.values())
    print("corpus: %d files, %.1f MB, %.1f s -> %s" % (len(files), total / 1e6, time.time() - t0, out))
    return 0


if __name__ == "__main__":
    sys.exit(main())
