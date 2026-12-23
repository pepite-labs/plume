# SPDX-License-Identifier: GPL-3.0-or-later
"""Unit tests for build_site.py and check_site.py — run from the repository root:

    python -I -m unittest discover -s tools/site/tests

The build tests need Pillow (tools/corpus/requirements.txt, for make_icon.py) and are skipped without it; the
check tests need only the standard library. Everything is written into throw-away folders outside the repository."""
import importlib.util
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
TOOL = os.path.dirname(HERE)
REPO = os.path.dirname(os.path.dirname(TOOL))
BUILD = os.path.join(TOOL, "build_site.py")
CHECK = os.path.join(TOOL, "check_site.py")
HAS_PILLOW = importlib.util.find_spec("PIL") is not None

UUID = "0123ABCD-4567-89EF-0123-456789ABCDEF"


def run(script, *args):
    return subprocess.run([sys.executable, "-I", script, *args], capture_output=True, text=True,
                          encoding="utf-8")


def png(width=4, height=3, grey=128):
    """A small valid greyscale PNG, without Pillow."""
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)
    rows = b"".join(b"\x00" + bytes([grey]) * width for _ in range(height))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 0, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))


def write_screens(folder, attachments):
    """attachments: [(attachment name, exported file name, associated with failure, timestamp)]; writes the PNGs and
    a manifest.json shaped like ``xcresulttool export attachments`` output."""
    os.makedirs(folder, exist_ok=True)
    entries = []
    for index, (name, exported, failure, timestamp) in enumerate(attachments):
        with open(os.path.join(folder, exported), "wb") as handle:
            handle.write(png(grey=index * 10 % 256))
        entries.append({"configurationName": "Test Scheme Action", "deviceName": "My Mac",
                        "exportedFileName": exported, "isAssociatedWithFailure": failure,
                        "suggestedHumanReadableName": f"{name}_0_{UUID}.png", "timestamp": timestamp})
    entries.append({"exportedFileName": "AAAA.mp4", "isAssociatedWithFailure": False,
                    "suggestedHumanReadableName": "Screen Recording.mp4", "timestamp": 1.0})
    manifest = [{"attachments": entries, "testIdentifier": "PlumeUITests/testQueue()"}]
    with open(os.path.join(folder, "manifest.json"), "w", encoding="utf-8") as handle:
        json.dump(manifest, handle)


ALL_SCREENS = [("queue-results", "Q.png", False, 10.0), ("main-window", "M.png", False, 5.0),
               ("main-window-fr", "F.png", False, 6.0), ("main-window-nl", "N.png", False, 7.0)]


class Folder(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="plume-site-test-")
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)


@unittest.skipUnless(HAS_PILLOW, "Pillow is needed by make_icon.py")
class BuildSiteTest(Folder):
    def build(self, attachments, *extra):
        screens = os.path.join(self.tmp, "screens")
        write_screens(screens, attachments)
        out = os.path.join(self.tmp, "out")
        return out, run(BUILD, "--screens", screens, "--out", out, *extra)

    def test_built_site_passes_the_check(self):
        out, result = self.build(ALL_SCREENS)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        for name in ("index.html", "style.css", "fr/index.html", "nl/index.html", "icon.svg", "favicon.png",
                     "apple-touch-icon.png", "screenshot.png", "screenshot-fr.png", "screenshot-nl.png"):
            self.assertTrue(os.path.isfile(os.path.join(out, name)), name)
        check = run(CHECK, out)
        self.assertEqual(check.returncode, 0, check.stdout + check.stderr)
        self.assertIn("3 page(s)", check.stdout)
        # The screenshots' <img> carry the PNG size (4 x 3, see png()).
        for rel, name in (("index.html", "screenshot.png"), ("fr/index.html", "screenshot-fr.png"),
                          ("nl/index.html", "screenshot-nl.png")):
            with open(os.path.join(out, rel), encoding="utf-8") as handle:
                text = handle.read()
            self.assertRegex(text, r'src="(?:\.\./)?' + re.escape(name) + r'"[^>]*width="4" height="3">', rel)

    def test_queue_results_preferred_then_main_window(self):
        out, result = self.build(ALL_SCREENS)
        self.assertEqual(result.returncode, 0, result.stderr)
        with open(os.path.join(out, "screenshot.png"), "rb") as a, \
                open(os.path.join(self.tmp, "screens", "Q.png"), "rb") as b:
            self.assertEqual(a.read(), b.read())

        shutil.rmtree(self.tmp)
        os.makedirs(self.tmp)
        out, result = self.build(ALL_SCREENS[1:])
        self.assertEqual(result.returncode, 0, result.stderr)
        with open(os.path.join(out, "screenshot.png"), "rb") as a, \
                open(os.path.join(self.tmp, "screens", "M.png"), "rb") as b:
            self.assertEqual(a.read(), b.read())

    def test_retried_test_latest_passing_attachment_wins(self):
        attachments = ALL_SCREENS + [("main-window-fr", "F-old.png", False, 1.0),
                                     ("main-window-fr", "F-failed.png", True, 99.0)]
        out, result = self.build(attachments)
        self.assertEqual(result.returncode, 0, result.stderr)
        with open(os.path.join(out, "screenshot-fr.png"), "rb") as a, \
                open(os.path.join(self.tmp, "screens", "F.png"), "rb") as b:
            self.assertEqual(a.read(), b.read())

    def test_missing_screenshot_fails(self):
        out, result = self.build([s for s in ALL_SCREENS if s[0] != "main-window-nl"])
        self.assertEqual(result.returncode, 1)
        self.assertIn("screenshot-nl.png", result.stderr)

    def test_refuses_a_non_empty_folder_without_replace(self):
        out = os.path.join(self.tmp, "out")
        os.makedirs(out)
        with open(os.path.join(out, "keep.txt"), "w", encoding="utf-8") as handle:
            handle.write("x")
        _, result = self.build(ALL_SCREENS)
        self.assertEqual(result.returncode, 1)
        self.assertIn("not empty", result.stderr)
        _, result = self.build(ALL_SCREENS, "--replace")
        self.assertEqual(result.returncode, 1)          # not a built site: never deleted
        self.assertTrue(os.path.isfile(os.path.join(out, "keep.txt")))


class AttachmentNameTest(unittest.TestCase):
    def test_names(self):
        spec = importlib.util.spec_from_file_location("build_site", BUILD)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        self.assertEqual(module.attachment_name(f"queue-results_0_{UUID}.png"), "queue-results")
        self.assertEqual(module.attachment_name(f"main-window-fr_1_{UUID}.png"), "main-window-fr")
        self.assertEqual(module.attachment_name("target-size.png"), "target-size")
        self.assertIsNone(module.attachment_name("Synthesized Event 2026-12-23 at 06.30.35 AM"))
        self.assertIsNone(module.attachment_name(f"Spindump_0_{UUID}.txt"))


PAGE = """<!DOCTYPE html>
<html lang="{lang}">
<head>
  <meta charset="utf-8">
  <title>t</title>
  <link rel="alternate" hreflang="en" href="{en}">
  <link rel="alternate" hreflang="fr" href="{fr}">
  <link rel="alternate" hreflang="nl" href="{nl}">
  <link rel="stylesheet" href="{up}style.css">
</head>
<body>
  <main id="main">
    <p><a href="#main">top</a> <a href="https://example.org/">out</a></p>
    <img src="{up}pic.png" alt="">
    {extra}
  </main>
</body>
</html>
"""


class CheckSiteTest(Folder):
    def write(self, rel, text):
        path = os.path.join(self.tmp, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(text)

    def make_site(self, extra=None, lang=None, css="body { color: black; }\n"):
        extra = extra or {}
        lang = lang or {}
        self.write("index.html", PAGE.format(lang=lang.get("en", "en"), en="./", fr="fr/", nl="nl/", up="",
                                             extra=extra.get("en", "")))
        for code in ("fr", "nl"):
            self.write(f"{code}/index.html",
                       PAGE.format(lang=lang.get(code, code), en="../", fr="../fr/", nl="../nl/", up="../",
                                   extra=extra.get(code, "")))
        self.write("style.css", css)
        with open(os.path.join(self.tmp, "pic.png"), "wb") as handle:
            handle.write(png())

    def check(self):
        return run(CHECK, self.tmp)

    def assertProblem(self, fragment):
        result = self.check()
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn(fragment, result.stdout)

    def test_good_site_passes(self):
        self.make_site()
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_unbalanced_tags(self):
        self.make_site(extra={"fr": "<div><p>x</div>"})
        self.assertProblem("</div> closes <p>")

    def test_unclosed_element(self):
        self.make_site(extra={"nl": "<section>"})
        self.assertProblem("</main> closes <section>")
        self.write("extra.html", '<!DOCTYPE html>\n<html lang="en">\n<head><title>x</title></head>\n<body><div>\n')
        self.assertProblem("<div> is never closed")

    def test_missing_image(self):
        self.make_site(extra={"en": '<img src="missing.png" alt="">'})
        self.assertProblem("'missing.png' does not resolve")

    def test_missing_page_link_and_anchor(self):
        self.make_site(extra={"en": '<a href="fr/#nowhere">x</a> <a href="de/">y</a>'})
        result = self.check()
        self.assertEqual(result.returncode, 1)
        self.assertIn("no id 'nowhere'", result.stdout)
        self.assertIn("'de/' does not resolve", result.stdout)

    def test_image_without_alt(self):
        self.make_site(extra={"nl": '<img src="../pic.png">'})
        self.assertProblem("<img> without alt")

    def test_http_link(self):
        self.make_site(extra={"en": '<a href="http://example.org/">x</a>'})
        self.assertProblem("http:// link")

    def test_external_stylesheet_and_picture(self):
        self.make_site(extra={"fr": '<img src="https://example.org/a.png" alt="">',
                              "nl": '<link rel="stylesheet" href="https://example.org/a.css">'})
        result = self.check()
        self.assertEqual(result.returncode, 1)
        self.assertIn("external src on <img>", result.stdout)
        self.assertIn("external href on <link>", result.stdout)

    def test_no_script_at_all(self):
        self.make_site(extra={"en": "<script>let a = 1;</script>", "fr": '<p onclick="x()">x</p>'})
        result = self.check()
        self.assertEqual(result.returncode, 1)
        self.assertIn("<script>", result.stdout)
        self.assertIn("event attribute onclick", result.stdout)

    def test_link_outside_the_site(self):
        self.make_site(extra={"fr": '<a href="../../secret.html">x</a>'})
        self.assertProblem("points outside the site")

    def test_missing_language(self):
        self.make_site()
        shutil.rmtree(os.path.join(self.tmp, "nl"))
        result = self.check()
        self.assertEqual(result.returncode, 1)
        self.assertIn("missing (the nl page)", result.stdout)

    def test_wrong_lang(self):
        self.make_site(lang={"fr": "en"})
        self.assertProblem("expected 'fr'")

    def test_missing_lang(self):
        self.make_site()
        self.write("extra.html", "<!DOCTYPE html>\n<html>\n<head><title>x</title></head>\n<body></body>\n</html>\n")
        self.assertProblem("<html> has no lang")

    def test_css_external_url_and_import(self):
        self.make_site(css='@import "x.css";\nbody { background: url(https://example.org/a.png); }\n')
        result = self.check()
        self.assertEqual(result.returncode, 1)
        self.assertIn("@import", result.stdout)
        self.assertIn("external url(", result.stdout)

    def test_the_repository_site_sources_are_balanced(self):
        # The sources alone (without the generated icons and screenshots): only the structure is checked here.
        spec = importlib.util.spec_from_file_location("check_site", CHECK)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        for rel in ("site/index.html", "site/fr/index.html", "site/nl/index.html"):
            page = module.parse(os.path.join(REPO, rel))
            self.assertEqual(page.problems, [], rel)
            self.assertEqual(page.lang, {"site": "en"}.get(os.path.dirname(rel), os.path.basename(
                os.path.dirname(rel))), rel)


if __name__ == "__main__":
    unittest.main()
