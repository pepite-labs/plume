#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# © 2026 The Plume authors.
"""Check a built project page (tools/site/build_site.py output) before it is deployed. Run with ``python -I``.

    python -I tools/site/check_site.py DIR [--languages en,fr,nl]

Checks:

- every ``*.html`` file parses with ``html.parser`` and its tags are balanced (void elements excepted; every other
  element, ``<p>`` and ``<li>`` included, is closed explicitly);
- one page per language: ``index.html`` for the first language, ``<lang>/index.html`` for the others, each with
  ``<html lang="…">`` set to that language, and ``<link rel="alternate" hreflang="…">`` to every language; every other
  page has a ``lang`` too;
- every ``<img>`` has an ``alt`` attribute (empty for a decorative picture);
- no JavaScript: no ``<script>`` element and no ``on…`` event attribute;
- no ``http://`` link anywhere; ``<link>``, ``<img>`` and every other ``src`` are relative (no external stylesheet,
  font, icon, picture or frame); only ``<a href>`` may leave the site, over https;
- every relative link and picture resolves to a file inside DIR (a folder link to its ``index.html``), and every
  ``#fragment`` names an ``id`` of the target page;
- the stylesheets (``*.css``): no ``@import``, every ``url(…)`` relative and resolving.

Exits 0 when the site passes, 1 with the list of problems otherwise. Standard library only.
"""
import argparse
import html.parser
import os
import re
import sys
from urllib.parse import unquote, urlsplit

DEFAULT_LANGUAGES = ("en", "fr", "nl")
VOID = {"area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "source", "track", "wbr"}
URL_ATTRIBUTES = {"href", "src", "srcset", "poster", "data", "action", "formaction", "cite", "background"}
CSS_URL = re.compile(r"url\(\s*(['\"]?)(?P<url>[^'\")]*)\1\s*\)", re.IGNORECASE)


class Page(html.parser.HTMLParser):
    """Collects the problems of the tag structure, the ids, the lang and the links of one page."""

    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.stack = []        # [(tag, line)]
        self.problems = []
        self.ids = set()
        self.lang = None
        self.links = []        # [(tag, attribute, value, line)]
        self.alternates = {}   # hreflang -> href

    def handle_starttag(self, tag, attrs):
        line = self.getpos()[0]
        attributes = dict(attrs)
        if tag == "html":
            self.lang = attributes.get("lang")
        if attributes.get("id"):
            if attributes["id"] in self.ids:
                self.problems.append(f"line {line}: duplicate id {attributes['id']!r}")
            self.ids.add(attributes["id"])
        if tag == "img" and "alt" not in attributes:
            self.problems.append(f"line {line}: <img> without alt (use alt=\"\" for a decorative picture)")
        if tag == "script":
            self.problems.append(f"line {line}: <script> (the site has no JavaScript)")
        for name, value in attrs:
            if name.startswith("on"):
                self.problems.append(f"line {line}: event attribute {name} on <{tag}> (no JavaScript)")
            if name in URL_ATTRIBUTES and value is not None:
                if name == "srcset":
                    for candidate in value.split(","):
                        parts = candidate.split()
                        if parts:
                            self.links.append((tag, name, parts[0], line))
                else:
                    self.links.append((tag, name, value, line))
        if tag == "link" and (attributes.get("rel") or "").lower() == "alternate" and attributes.get("hreflang"):
            self.alternates[attributes["hreflang"]] = attributes.get("href")
        if tag not in VOID:
            self.stack.append((tag, line))

    def handle_startendtag(self, tag, attrs):
        self.handle_starttag(tag, attrs)
        if tag not in VOID:
            self.stack.pop()   # « <x/> » closes itself

    def handle_endtag(self, tag):
        line = self.getpos()[0]
        if tag in VOID:
            self.problems.append(f"line {line}: end tag </{tag}> of a void element")
            return
        if not self.stack:
            self.problems.append(f"line {line}: </{tag}> without an open element")
            return
        open_tag, open_line = self.stack[-1]
        if open_tag != tag:
            self.problems.append(f"line {line}: </{tag}> closes <{open_tag}> of line {open_line}")
            # Recover: pop up to the matching element if there is one, else ignore the end tag.
            for index in range(len(self.stack) - 1, -1, -1):
                if self.stack[index][0] == tag:
                    del self.stack[index:]
                    break
            return
        self.stack.pop()

    def finish(self):
        self.close()
        for tag, line in self.stack:
            self.problems.append(f"line {line}: <{tag}> is never closed")
        self.stack = []


def parse(path):
    page = Page()
    try:
        with open(path, encoding="utf-8") as handle:
            text = handle.read()
    except (OSError, UnicodeDecodeError) as error:
        page.problems.append(f"cannot read: {error}")
        return page
    page.feed(text)
    page.finish()
    return page


def resolve(root, base_file, url):
    """(path of the file a relative URL points to, fragment), or (None, reason) when it leaves ``root``."""
    parts = urlsplit(url)
    path = unquote(parts.path)
    if path == "":
        target = base_file
    else:
        if path.startswith("/"):
            return None, "absolute path (use a relative link: the site lives under /plume/)"
        target = os.path.normpath(os.path.join(os.path.dirname(base_file), path))
        if path.endswith("/") or os.path.isdir(target):
            target = os.path.join(target, "index.html")
    root = os.path.abspath(root)
    try:
        inside = os.path.commonpath([root, os.path.abspath(target)]) == root
    except ValueError:   # another Windows drive
        inside = False
    if not inside:
        return None, "points outside the site"
    return target, parts.fragment


def check_url(root, page_file, tag, attribute, url, pages, problems, where):
    parts = urlsplit(url)
    scheme = parts.scheme.lower()
    if scheme == "http":
        problems.append(f"{where}: http:// link {url!r} (use https)")
        return
    if scheme or parts.netloc:
        if tag == "a" and attribute == "href" and scheme == "https":
            return
        problems.append(f"{where}: external {attribute} on <{tag}>: {url!r} (only links may leave the site, "
                        "over https)")
        return
    target, fragment = resolve(root, page_file, url)
    if target is None:
        problems.append(f"{where}: {url!r}: {fragment}")
        return
    if not os.path.isfile(target):
        problems.append(f"{where}: {url!r} does not resolve ({os.path.relpath(target, root)} is missing)")
        return
    if fragment and target.endswith(".html"):
        ids = pages[target].ids if target in pages else parse(target).ids
        if fragment not in ids:
            problems.append(f"{where}: {url!r}: no id {fragment!r} in {os.path.relpath(target, root)}")


def check_css(root, path, problems):
    rel = os.path.relpath(path, root)
    with open(path, encoding="utf-8") as handle:
        text = handle.read()
    if re.search(r"@import\b", text, re.IGNORECASE):
        problems.append(f"{rel}: @import (no external or chained stylesheet)")
    for match in CSS_URL.finditer(text):
        url = match.group("url").strip()
        line = text.count("\n", 0, match.start()) + 1
        parts = urlsplit(url)
        if parts.scheme.lower() == "data":
            continue
        if parts.scheme or parts.netloc:
            problems.append(f"{rel}:{line}: external url({url})")
            continue
        target, reason = resolve(root, path, url)
        if target is None:
            problems.append(f"{rel}:{line}: url({url}): {reason}")
        elif not os.path.isfile(target):
            problems.append(f"{rel}:{line}: url({url}) does not resolve")


def check_site(root, languages=DEFAULT_LANGUAGES):
    """The problems of the built site under ``root``, as strings; also the page count and link count."""
    problems = []
    root = os.path.abspath(root)
    if not os.path.isdir(root):
        return [f"{root}: not a folder"], 0, 0
    html_files, css_files = [], []
    for folder, folders, files in os.walk(root):
        folders.sort()
        for name in sorted(files):
            if name.endswith(".html"):
                html_files.append(os.path.join(folder, name))
            elif name.endswith(".css"):
                css_files.append(os.path.join(folder, name))

    pages = {path: parse(path) for path in html_files}
    for path, page in pages.items():
        rel = os.path.relpath(path, root)
        problems.extend(f"{rel}: {problem}" for problem in page.problems)
        if not page.lang:
            problems.append(f"{rel}: <html> has no lang")

    # One page per language, lang set to it, and hreflang alternates to every language.
    expected = {os.path.join(root, "index.html"): languages[0]}
    for language in languages[1:]:
        expected[os.path.join(root, language, "index.html")] = language
    for path, language in expected.items():
        rel = os.path.relpath(path, root)
        if path not in pages:
            problems.append(f"{rel}: missing (the {language} page)")
            continue
        page = pages[path]
        if page.lang != language:
            problems.append(f"{rel}: <html lang={page.lang!r}>, expected {language!r}")
        for other in languages:
            href = page.alternates.get(other)
            if href is None:
                problems.append(f"{rel}: no <link rel=\"alternate\" hreflang=\"{other}\">")
                continue
            target, _ = resolve(root, path, href)
            wanted = [p for p, lang in expected.items() if lang == other][0]
            if target is None or os.path.normpath(target) != os.path.normpath(wanted):
                problems.append(f"{rel}: hreflang {other} points to {href!r}, not to the {other} page")

    links = 0
    for path, page in pages.items():
        rel = os.path.relpath(path, root)
        for tag, attribute, url, line in page.links:
            links += 1
            check_url(root, path, tag, attribute, url, pages, problems, f"{rel}:{line}")
    for path in css_files:
        check_css(root, path, problems)
    return problems, len(pages), links


def main(argv=None):
    parser = argparse.ArgumentParser(description="Check Plume's built project page.")
    parser.add_argument("root", help="the built site (build_site.py --out)")
    parser.add_argument("--languages", default=",".join(DEFAULT_LANGUAGES),
                        help="languages, the first one at the root (default: en,fr,nl)")
    args = parser.parse_args(argv)
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(errors="backslashreplace")
    languages = [language.strip() for language in args.languages.split(",") if language.strip()]
    if not languages:
        parser.error("--languages is empty")
    problems, page_count, link_count = check_site(args.root, languages)
    if problems:
        print(f"{len(problems)} problem(s):")
        for problem in problems:
            print(f"  {problem}")
        return 1
    print(f"OK: {page_count} page(s), {link_count} link(s), languages {', '.join(languages)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
