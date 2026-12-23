# SPDX-License-Identifier: GPL-3.0-or-later
"""Unit tests for make_icon.py — run from the repository root, with Pillow installed (tools/corpus/requirements.txt):

    python -I -m unittest discover -s tools/icon/tests

The icon is generated once into a throw-away folder outside the repository."""
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ElementTree

import PIL
from PIL import Image

HERE = os.path.dirname(os.path.abspath(__file__))
TOOL = os.path.dirname(HERE)
REPO = os.path.dirname(os.path.dirname(TOOL))
SCRIPT = os.path.join(TOOL, "make_icon.py")
COMMITTED_CONTENTS = os.path.join(REPO, "App", "Assets.xcassets", "AppIcon.appiconset", "Contents.json")

# SHA-256 of the pixels of every generated PNG (see `pixel_digest`), per Pillow version: the pinned Pillow of
# tools/corpus/requirements.txt. Another Pillow may round the LANCZOS filter differently, so the check is skipped
# there; update the value when the pin changes (python -I tools/icon/tests/test_make_icon.py --digest).
EXPECTED_PIXELS_SHA256 = {
    "13.0.0": "cc2b8b7e9f013ae73869578446b1a9e5e3be3063f9e55ca3a7c51ecc53a31d5b",
}


def generate(out):
    appiconset, site = os.path.join(out, "AppIcon.appiconset"), os.path.join(out, "site")
    r = subprocess.run([sys.executable, "-I", SCRIPT, "--appiconset", appiconset, "--site", site],
                       capture_output=True, text=True)
    if r.returncode != 0:
        raise AssertionError(r.stdout + r.stderr)
    return appiconset, site


def pixel_digest(appiconset, site):
    """The SHA-256 of the name, size, mode and raw pixels of each PNG, in name order: independent of how zlib
    compresses the file."""
    digest = hashlib.sha256()
    for folder in (appiconset, site):
        for name in sorted(os.listdir(folder)):
            if not name.endswith(".png"):
                continue
            with Image.open(os.path.join(folder, name)) as image:
                image.load()
                digest.update(f"{name}|{image.size[0]}x{image.size[1]}|{image.mode}|".encode())
                digest.update(image.tobytes())
    return digest.hexdigest()


class IconTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.mkdtemp(prefix="plume-icon-test-")
        cls.appiconset, cls.site = generate(cls.tmp)
        with open(os.path.join(cls.appiconset, "Contents.json"), encoding="utf-8") as handle:
            cls.contents = json.load(handle)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def test_every_appicon_size(self):
        expected = {(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)}
        found = set()
        for entry in self.contents["images"]:
            self.assertEqual(entry["idiom"], "mac")
            points = int(entry["size"].split("x")[0])
            scale = int(entry["scale"].rstrip("x"))
            found.add((points, scale))
            with Image.open(os.path.join(self.appiconset, entry["filename"])) as image:
                self.assertEqual(image.size, (points * scale, points * scale), entry["filename"])
                self.assertEqual(image.mode, "RGBA", entry["filename"])
        self.assertEqual(found, expected)
        pngs = sorted(name for name in os.listdir(self.appiconset) if name.endswith(".png"))
        self.assertEqual(pngs, sorted(entry["filename"] for entry in self.contents["images"]))

    def test_transparent_corners_opaque_body(self):
        for entry in self.contents["images"]:
            with Image.open(os.path.join(self.appiconset, entry["filename"])) as image:
                n = image.size[0]
                alpha = image.getchannel("A")
                for corner in ((0, 0), (n - 1, 0), (0, n - 1), (n - 1, n - 1)):
                    self.assertEqual(alpha.getpixel(corner), 0, f"{entry['filename']} corner {corner}")
                # The body (and the page on it) is opaque in the middle.
                self.assertEqual(alpha.getpixel((n // 2, n // 2)), 255, entry["filename"])
                # The grid's margins: at 100/1024 of the side from the edge, on the middle line, nothing is drawn
                # but the shadow, which stays faint.
                if n >= 128:
                    self.assertLess(alpha.getpixel((n * 40 // 1024, n // 2)), 64, entry["filename"])

    def test_contents_json_matches_the_committed_one(self):
        with open(os.path.join(self.appiconset, "Contents.json"), encoding="utf-8") as handle:
            generated = handle.read()
        with open(COMMITTED_CONTENTS, encoding="utf-8") as handle:
            committed = handle.read()
        self.assertEqual(generated, committed, "run tools/icon/make_icon.py and commit Contents.json")

    def test_site_files(self):
        with Image.open(os.path.join(self.site, "favicon.png")) as image:
            self.assertEqual(image.size, (32, 32))
            self.assertEqual(image.getchannel("A").getpixel((0, 0)), 0)
        with Image.open(os.path.join(self.site, "apple-touch-icon.png")) as image:
            self.assertEqual(image.size, (180, 180))
            self.assertEqual(image.mode, "RGB")          # full bleed, opaque: iOS rounds the corners itself
        root = ElementTree.parse(os.path.join(self.site, "icon.svg")).getroot()
        self.assertEqual(root.tag, "{http://www.w3.org/2000/svg}svg")
        self.assertEqual(root.get("viewBox"), "0 0 1024 1024")
        paths = root.iter("{http://www.w3.org/2000/svg}path")
        self.assertGreaterEqual(sum(1 for path in paths if " C" in path.get("d", "")), 5)

    def test_stable_pixels(self):
        expected = EXPECTED_PIXELS_SHA256.get(PIL.__version__)
        if expected is None:
            self.skipTest(f"no recorded digest for Pillow {PIL.__version__}")
        self.assertEqual(pixel_digest(self.appiconset, self.site), expected)


if __name__ == "__main__":
    if sys.argv[1:] == ["--digest"]:
        tmp = tempfile.mkdtemp(prefix="plume-icon-digest-")
        try:
            print(PIL.__version__, pixel_digest(*generate(tmp)))
        finally:
            shutil.rmtree(tmp, ignore_errors=True)
    else:
        unittest.main()
