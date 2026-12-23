#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# © 2026 The Plume authors.
"""Build the project page (https://pepite-labs.github.io/plume/) into a folder. Run with ``python -I``.

    python -I tools/site/build_site.py --screens DIR --out DIR [--replace]

1. copies ``site/`` (index.html in English, fr/ and nl/, style.css) into the output folder;
2. draws ``icon.svg``, ``favicon.png`` and ``apple-touch-icon.png`` there with ``tools/icon/make_icon.py --site``
   (Pillow, from tools/corpus/requirements.txt);
3. copies three UI-test screenshots from ``--screens``, the folder that ``xcrun xcresulttool export attachments``
   wrote (the ``ui-screenshots`` artifact of the ci workflow): ``screenshot.png`` from the attachment named
   ``queue-results`` (else ``main-window``), ``screenshot-fr.png`` from ``main-window-fr`` and ``screenshot-nl.png``
   from ``main-window-nl``. The attachments are found through the folder's ``manifest.json``: each attachment has a
   ``suggestedHumanReadableName`` such as ``queue-results_0_<UUID>.png`` and an ``exportedFileName``. When a name
   appears more than once (a retried test), the latest attachment not associated with a failure wins.

Each page's ``<img>`` of a screenshot gets ``width`` and ``height`` from the PNG header (its aspect ratio, so that the
page does not jump while it loads). The screenshots and icons are generated, never committed. Run ``tools/site/check_site.py`` on the output afterwards.
The output folder must be new or empty; ``--replace`` first deletes an existing one that holds an ``index.html``.
Exits 0 on success, 1 with a message otherwise. Standard library only (make_icon.py needs Pillow).
"""
import argparse
import json
import os
import re
import shutil
import struct
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
SITE = os.path.join(REPO, "site")
MAKE_ICON = os.path.join(REPO, "tools", "icon", "make_icon.py")

# Output file -> the attachment names to use, in order of preference.
SCREENSHOTS = {
    "screenshot.png": ("queue-results", "main-window"),
    "screenshot-fr.png": ("main-window-fr",),
    "screenshot-nl.png": ("main-window-nl",),
}

PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"
# « <name>_<n>_<UUID>.png », as XCTest names a kept attachment; also a plain « <name>.png ».
ATTACHMENT_NAME = re.compile(r"^(?P<name>.+?)(?:_\d+_[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12})?\.png$")


class BuildError(Exception):
    pass


def attachment_name(suggested):
    """The name given to XCTAttachment for « <name>_0_<UUID>.png » (or « <name>.png »); None for other files."""
    match = ATTACHMENT_NAME.match(suggested or "")
    return match.group("name") if match else None


def screenshots_from_manifest(screens):
    """{attachment name: path of its exported PNG} from ``screens/manifest.json``."""
    manifest_path = os.path.join(screens, "manifest.json")
    try:
        with open(manifest_path, encoding="utf-8") as handle:
            manifest = json.load(handle)
    except (OSError, ValueError) as error:
        raise BuildError(f"cannot read {manifest_path}: {error}") from error
    if not isinstance(manifest, list):
        raise BuildError(f"{manifest_path}: expected a list of tests")
    best = {}   # name -> (rank, path); a higher rank wins
    for test in manifest:
        for attachment in (test.get("attachments") or []) if isinstance(test, dict) else []:
            if not isinstance(attachment, dict):
                continue
            name = attachment_name(attachment.get("suggestedHumanReadableName"))
            exported = attachment.get("exportedFileName")
            if not name or not isinstance(exported, str) or os.path.basename(exported) != exported:
                continue
            path = os.path.join(screens, exported)
            if not os.path.isfile(path):
                continue
            timestamp = attachment.get("timestamp")
            rank = (not attachment.get("isAssociatedWithFailure", False),
                    timestamp if isinstance(timestamp, (int, float)) else 0)
            if name not in best or rank > best[name][0]:
                best[name] = (rank, path)
    return {name: path for name, (_, path) in best.items()}


def png_size(path):
    """(width, height) from the IHDR chunk of a PNG file."""
    with open(path, "rb") as handle:
        header = handle.read(24)
    if len(header) < 24 or header[:8] != PNG_SIGNATURE or header[12:16] != b"IHDR":
        raise BuildError(f"{path} is not a PNG file")
    return struct.unpack(">II", header[16:24])


def size_screenshot_images(out):
    """Adds width and height to every <img> whose src is one of the screenshots (an existing width or height is
    an error: the sources leave them out)."""
    sizes = {name: png_size(os.path.join(out, name)) for name in SCREENSHOTS}
    tag = re.compile(r'<img\s[^>]*?src="(?:\.\./)?(?P<name>screenshot(?:-[a-z]+)?\.png)"[^>]*>')
    for folder, _, files in os.walk(out):
        for file_name in files:
            if not file_name.endswith(".html"):
                continue
            path = os.path.join(folder, file_name)
            with open(path, encoding="utf-8") as handle:
                text = handle.read()

            def add_size(match):
                name = match.group("name")
                if name not in sizes:
                    raise BuildError(f"{path}: unknown screenshot {name}")
                if re.search(r"\s(?:width|height)=", match.group(0)):
                    raise BuildError(f"{path}: the <img> of {name} already has a width or height")
                width, height = sizes[name]
                return match.group(0)[:-1].rstrip() + f' width="{width}" height="{height}">'

            sized = tag.sub(add_size, text)
            if sized != text:
                with open(path, "w", encoding="utf-8", newline="\n") as handle:
                    handle.write(sized)


def copy_screenshots(screens, out):
    found = screenshots_from_manifest(screens)
    missing = []
    for target, names in SCREENSHOTS.items():
        source = next((found[name] for name in names if name in found), None)
        if source is None:
            missing.append(f"{target} (attachment {' or '.join(names)})")
            continue
        png_size(source)   # a PNG, or BuildError
        shutil.copyfile(source, os.path.join(out, target))
        print(f"{target} <- {os.path.basename(source)}")
    if missing:
        raise BuildError("screenshots missing from " + screens + ": " + ", ".join(missing)
                         + " (the ui-screenshots artifact of a successful ci run)")


def is_inside(path, folder):
    """True when `path` is `folder` or below it (False across Windows drives)."""
    path, folder = os.path.abspath(path), os.path.abspath(folder)
    try:
        return os.path.commonpath([path, folder]) == folder
    except ValueError:
        return False


def prepare_output(out, replace):
    if os.path.exists(out):
        if not os.path.isdir(out):
            raise BuildError(f"{out} exists and is not a folder")
        if os.listdir(out):
            if not replace:
                raise BuildError(f"{out} is not empty (use --replace)")
            if not os.path.isfile(os.path.join(out, "index.html")):
                raise BuildError(f"{out} does not look like a built site (no index.html): not deleted")
            shutil.rmtree(out)
    os.makedirs(out, exist_ok=True)


def build(screens, out, replace=False, site=SITE):
    if not os.path.isfile(os.path.join(site, "index.html")):
        raise BuildError(f"{site}/index.html not found")
    if not os.path.isdir(screens):
        raise BuildError(f"{screens} is not a folder")
    out = os.path.abspath(out)
    if is_inside(out, site):
        raise BuildError("the output folder must not be inside site/")
    prepare_output(out, replace)
    shutil.copytree(site, out, dirs_exist_ok=True)
    result = subprocess.run([sys.executable, "-I", MAKE_ICON, "--site", out], capture_output=True, text=True)
    if result.returncode != 0:
        raise BuildError("make_icon.py failed:\n" + result.stdout + result.stderr)
    print(result.stdout.strip())
    copy_screenshots(screens, out)
    size_screenshot_images(out)
    return out


def main(argv=None):
    parser = argparse.ArgumentParser(description="Build Plume's project page.")
    parser.add_argument("--screens", required=True,
                        help="folder of exported UI-test attachments, with manifest.json (ui-screenshots artifact)")
    parser.add_argument("--out", required=True, help="output folder (new or empty)")
    parser.add_argument("--replace", action="store_true", help="delete an existing built site in --out first")
    args = parser.parse_args(argv)
    try:
        out = build(args.screens, args.out, args.replace)
    except BuildError as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    print(f"site built in {out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
