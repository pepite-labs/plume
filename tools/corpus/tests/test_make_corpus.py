"""Unit tests for make_corpus.py and rawpdf.py — run from the repository root, with reportlab and Pillow installed
(tools/corpus/requirements.txt):

    python -I -m unittest discover -s tools/corpus/tests

The corpus is generated twice with --small into throw-away folders outside the repository."""
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
TOOL = os.path.dirname(HERE)
SCRIPT = os.path.join(TOOL, "make_corpus.py")
sys.path.insert(0, TOOL)
import rawpdf  # noqa: E402

PAGE = re.compile(rb"/Type\s*/Page(?![A-Za-z])")
EXPECTED_FILES = {"scan-colour-300dpi.pdf", "scan-grey-300dpi.pdf", "phone-photos.pdf", "mixed-text-photos.pdf",
                  "text-only.pdf", "vector-only.pdf", "already-optimised.pdf", "edge-cases.pdf", "encrypted.pdf",
                  "signed.pdf", "unsigned-signature-field.pdf", "smask-photo.pdf", "restricted.pdf",
                  "damaged-xref.pdf", "truncated.pdf", "not-a-pdf.pdf"}
UNREADABLE = {"truncated.pdf", "not-a-pdf.pdf"}                       # not complete PDF files on purpose
XREF_ENTRY = re.compile(rb"^(\d{10}) 00000 n $", re.M)


def generate(out):
    r = subprocess.run([sys.executable, "-I", SCRIPT, "--out", out, "--small"], capture_output=True, text=True)
    if r.returncode != 0:
        raise AssertionError(r.stdout + r.stderr)
    with open(os.path.join(out, "manifest.json"), encoding="utf-8") as f:
        return json.load(f)


def digests(folder):
    out = {}
    for n in sorted(os.listdir(folder)):
        if n.endswith(".pdf"):
            with open(os.path.join(folder, n), "rb") as f:
                out[n] = hashlib.sha256(f.read()).hexdigest()
    return out


class CorpusTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.mkdtemp(prefix="plume-corpus-test-")
        cls.a, cls.b = os.path.join(cls.tmp, "a"), os.path.join(cls.tmp, "b")
        cls.manifest = generate(cls.a)
        generate(cls.b)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def read(self, name):
        with open(os.path.join(self.a, name), "rb") as f:
            return f.read()

    def test_manifest_lists_every_file_with_its_expectations(self):
        m = self.manifest
        self.assertTrue(m["small"])
        self.assertEqual(m["seed"], 20261222)
        self.assertEqual(set(m["files"]), EXPECTED_FILES)
        self.assertEqual(set(n for n in os.listdir(self.a) if n.endswith(".pdf")), EXPECTED_FILES)
        for name, e in m["files"].items():
            for key in ("kind", "pages", "has_text", "images", "expected", "bytes", "sha256"):
                self.assertIn(key, e, name)
            self.assertEqual(set(e["expected"]), set(m["presets"]), name)
            self.assertTrue(set(e["expected"].values()) <= set(m["outcomes"]), name)
            self.assertEqual(e["bytes"], os.path.getsize(os.path.join(self.a, name)), name)
        f = m["files"]
        for name in ("scan-colour-300dpi.pdf", "scan-grey-300dpi.pdf", "phone-photos.pdf", "mixed-text-photos.pdf"):
            self.assertEqual(set(f[name]["expected"].values()), {"compressed"}, name)
            self.assertGreater(f[name]["screen_max_ratio"], 0)
        for name in ("text-only.pdf", "vector-only.pdf", "already-optimised.pdf"):
            self.assertEqual(set(f[name]["expected"].values()), {"alreadyOptimised"}, name)
        self.assertEqual(set(f["encrypted.pdf"]["expected"].values()), {"passwordRequired"})
        self.assertEqual(set(f["restricted.pdf"]["expected"].values()), {"restricted"})
        self.assertEqual(set(f["signed.pdf"]["expected"].values()), {"signed"})
        self.assertEqual(set(f["damaged-xref.pdf"]["expected"].values()), {"compressed"})
        self.assertIs(f["damaged-xref.pdf"]["repaired"], True)
        self.assertEqual([n for n, e in f.items() if e.get("repaired")], ["damaged-xref.pdf"])
        for name in UNREADABLE:
            self.assertEqual(set(f[name]["expected"].values()), {"unreadable"}, name)
        self.assertEqual(set(f["unsigned-signature-field.pdf"]["expected"].values()), {"any"})
        self.assertTrue(f["mixed-text-photos.pdf"]["has_text"])
        self.assertFalse(f["phone-photos.pdf"]["has_text"])

    def test_files_are_pdfs_with_the_announced_page_count(self):
        for name, e in self.manifest["files"].items():
            if name in UNREADABLE:
                continue
            data = self.read(name)
            self.assertTrue(data.startswith(b"%PDF-"), name)
            self.assertIn(b"%%EOF", data[-32:], name)
            self.assertEqual(len(PAGE.findall(data)), e["pages"], name)
            self.assertNotIn(b"ASCII85Decode", data, name)                # no filter chain from reportlab

    def test_image_encodings(self):
        self.assertEqual(self.read("phone-photos.pdf").count(b"/DCTDecode"), 4)
        self.assertEqual(self.read("scan-colour-300dpi.pdf").count(b"/DCTDecode"), 3)
        self.assertEqual(self.read("scan-grey-300dpi.pdf").count(b"/DCTDecode"), 0)  # grey scans are Flate
        self.assertIn(b"/DeviceGray", self.read("scan-grey-300dpi.pdf"))
        self.assertIn(b"/SMask", self.read("mixed-text-photos.pdf"))
        self.assertIn(b"/Encrypt", self.read("encrypted.pdf"))
        self.assertNotIn(b"/Encrypt", self.read("text-only.pdf"))
        self.assertIn(b"/Helvetica", self.read("text-only.pdf"))
        self.assertNotIn(b"/FontFile", self.read("text-only.pdf"))         # base-14 font, not embedded

    def test_signed_file_has_a_signature_field_with_a_value(self):
        data = self.read("signed.pdf")
        self.assertIn(b"/SigFlags 3", data)
        self.assertRegex(data, rb"/FT /Sig [^\n]*/V \d+ 0 R")
        self.assertIn(b"/Type /Sig", data)
        self.assertNotIn(b"/Encrypt", data)

    def test_unsigned_signature_field_has_no_value(self):
        data = self.read("unsigned-signature-field.pdf")
        self.assertIn(b"/SigFlags 1", data)
        self.assertIn(b"/FT /Sig", data)
        self.assertNotRegex(data, rb"/FT /Sig [^\n]*/V ")
        self.assertNotIn(b"/Type /Sig", data)

    def test_restricted_file_is_encrypted_without_a_user_password(self):
        data = self.read("restricted.pdf")
        self.assertIn(b"/Encrypt", data)
        e = self.manifest["files"]["restricted.pdf"]
        self.assertNotIn("user_password", e)
        self.assertEqual(e["owner_password"], "plume-owner")
        # The permissions word /P must deny modifying (bit 4) and copying (bit 5) but allow printing (bit 3).
        p = int(re.search(rb"/P (-?\d+)", data).group(1))
        self.assertTrue(p & (1 << 2))
        self.assertFalse(p & (1 << 3))
        self.assertFalse(p & (1 << 4))

    def test_damaged_xref_entries_all_miss_their_objects_by_the_shift(self):
        data = self.read("damaged-xref.pdf")
        shift = self.manifest["files"]["damaged-xref.pdf"]["xref_shift"]
        self.assertGreater(shift, 0)
        start = int(re.search(rb"startxref\n(\d+)\n%%EOF\n\Z", data).group(1))
        self.assertTrue(data[start:].startswith(b"xref\n"))                # the table itself is where it says
        offsets = [int(m) for m in XREF_ENTRY.findall(data[start:])]
        self.assertGreater(len(offsets), 5)
        for i, off in enumerate(offsets, 1):
            self.assertFalse(data[off:].startswith(b"%d 0 obj" % i), i)
            self.assertTrue(data[off - shift:].startswith(b"%d 0 obj\n" % i), i)
        self.assertEqual(data.count(b"/Subtype /Image"), 2)

    def test_truncated_file_stops_before_the_page_tree(self):
        data = self.read("truncated.pdf")
        e = self.manifest["files"]["truncated.pdf"]
        self.assertTrue(data.startswith(b"%PDF-"))
        self.assertEqual(len(data), int(e["complete_bytes"] * 0.4))
        for token in (b"/Catalog", b"/Type /Pages", b"/Type /Page", b"xref", b"trailer", b"startxref", b"%%EOF"):
            self.assertNotIn(token, data, token)

    def test_not_a_pdf_is_random_bytes(self):
        data = self.read("not-a-pdf.pdf")
        self.assertEqual(len(data), 32768)
        self.assertNotIn(b"%PDF-", data)
        self.assertNotIn(b"trailer", data)

    def test_edge_cases_hold_one_image_per_skip_rule(self):
        e = self.manifest["files"]["edge-cases.pdf"]
        want = {r: 1 for r in self.manifest["skip_reasons"]}
        want["cmyk"] = 2                                                   # a Flate one and a JPEG one
        self.assertEqual(e["skip_counts"], want)
        self.assertEqual(e["eligible_images"], 3)                          # shared, in-form, inherited
        shared = [i for i in e["edge_images"] if i["name"] == "shared"][0]
        self.assertEqual(shared["pages"], [2, 3])
        data = self.read("edge-cases.pdf")
        for token in (b"/Indexed", b"/DeviceCMYK", b"/ImageMask true", b"/BitsPerComponent 16", b"/Decode [1 0]",
                      b"/Mask [200 255 200 255 200 255]", b"/Subtype /Form"):
            self.assertIn(token, data, token)
        m = re.search(rb"(\d+) 0 obj\n<<[^\n]*/Resources <</XObject <</Self (\d+) 0 R>>>>", data)
        self.assertIsNotNone(m, "the self-referencing Form")
        self.assertEqual(m.group(1), m.group(2))
        pages = re.findall(rb"<</Type /Page /Parent \d+ 0 R /MediaBox \[0 0 595 842\] /Contents \d+ 0 R( /Resources)?",
                           data)
        self.assertEqual(pages.count(b""), 1)                              # one page inherits /Resources

    def test_smask_photo_has_a_shared_mask_and_a_kept_mask(self):
        e = self.manifest["files"]["smask-photo.pdf"]
        self.assertEqual(set(e["expected"].values()), {"compressed"})
        self.assertEqual((e["images"], e["smask_images"], e["smask_masks"]), (3, 3, 2))
        data = self.read("smask-photo.pdf")
        objects = dict(re.findall(rb"(\d+) 0 obj\n(<<.*?>>)\nstream\n", data))
        masks = re.findall(rb"/SMask (\d+) 0 R", data)
        self.assertEqual(len(masks), 3)
        self.assertEqual(len(set(masks)), 2)                               # page 1 and page 2 share one
        shared = max(set(masks), key=masks.count)
        self.assertEqual(masks.count(shared), 2)
        w, h = e["image_px"]
        for num in set(masks):
            d = objects[num]
            for token in (b"/Subtype /Image", b"/ColorSpace /DeviceGray", b"/BitsPerComponent 8",
                          b"/Filter /FlateDecode", b"/Width %d" % w, b"/Height %d" % h):
                self.assertIn(token, d, (num, token))
            self.assertNotIn(b"/Matte", d)
            self.assertEqual(b"/Decode [1 0]" in d, num != shared, num)    # the unshared one is kept
        self.assertEqual(data.count(b"/DCTDecode"), 2)
        self.assertEqual(data.count(b"/ColorSpace /DeviceRGB"), 3)

    def test_two_runs_give_the_same_bytes_on_the_same_machine(self):
        self.maxDiff = None
        self.assertEqual(digests(self.a), digests(self.b))

    def test_out_inside_a_git_working_tree_is_refused(self):
        repo = os.path.join(self.tmp, "repo")
        os.makedirs(repo)
        subprocess.run(["git", "init", "-q"], cwd=repo, check=True)
        r = subprocess.run([sys.executable, "-I", SCRIPT, "--out", os.path.join(repo, "corpus"), "--small"],
                           capture_output=True, text=True)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("inside a git working tree", r.stderr)
        self.assertFalse(os.path.exists(os.path.join(repo, "corpus")))


class InsideRepoTest(unittest.TestCase):
    def test_a_git_entry_above_is_found_without_git(self):
        import make_corpus
        from unittest import mock
        with tempfile.TemporaryDirectory() as d:
            os.makedirs(os.path.join(d, "repo", ".git"))
            os.makedirs(os.path.join(d, "plain"))
            with mock.patch.object(make_corpus.subprocess, "run", side_effect=FileNotFoundError("git")):
                self.assertTrue(make_corpus.inside_repo(os.path.join(d, "repo", "a", "b")))
                self.assertFalse(make_corpus.inside_repo(os.path.join(d, "plain", "out")))


class ShiftXrefTest(unittest.TestCase):
    def test_only_in_use_entries_move(self):
        import make_corpus
        data = (b"%PDF-1.7\n1 0 obj\n<<>>\nendobj\nxref\n0 2\n0000000000 65535 f \n0000000009 00000 n \n"
                b"trailer\n<</Size 2>>\nstartxref\n29\n%%EOF\n")
        self.assertEqual(data[29:34], b"xref\n")
        out = make_corpus.shift_xref(data, 7)
        self.assertEqual(len(out), len(data))
        self.assertIn(b"0000000000 65535 f \n0000000016 00000 n \ntrailer", out)


class RawPdfTest(unittest.TestCase):
    def test_xref_offsets_point_at_their_objects(self):
        w = rawpdf.Writer()
        pages = w.reserve()
        content = w.add_stream(b"0 0 1 rg 10 10 50 50 re f")
        page = w.add({"Type": rawpdf.Name("Page"), "Parent": pages, "MediaBox": [0, 0, 100, 100],
                      "Contents": content})
        w.add({"Type": rawpdf.Name("Pages"), "Kids": [page], "Count": 1}, ref=pages)
        root = w.add({"Type": rawpdf.Name("Catalog"), "Pages": pages})
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "t.pdf")
            w.write(path, root)
            with open(path, "rb") as f:
                data = f.read()
        start = int(re.search(rb"startxref\n(\d+)\n%%EOF\n\Z", data).group(1))
        self.assertTrue(data[start:].startswith(b"xref\n0 5\n"))
        entries = data[start:].split(b"\n")[3:7]
        for i, line in enumerate(entries, 1):
            off = int(line[:10])
            self.assertTrue(data[off:].startswith(b"%d 0 obj\n" % i), i)
        self.assertIn(b"/Size 5 /Root 4 0 R", data)

    def test_serialise_values_and_unwritten_reservation(self):
        self.assertEqual(rawpdf.serialise({"A": [1, 2.5, True, None, rawpdf.Name("N"), "a(b)"]}),
                         "<</A [1 2.5 true null /N (a\\(b\\))]>>")
        w = rawpdf.Writer()
        w.reserve()
        with self.assertRaises(ValueError):
            w.write(os.devnull, rawpdf.Ref(1))


if __name__ == "__main__":
    unittest.main()
