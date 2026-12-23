"""Catalog drift check: keys the Swift compiler extracted from the app's code but its String Catalog lacks.

Usage: python -I tools/l10n/check_drift.py --catalog App/Localizable.xcstrings --build-root DIR [--target Plume]
                                           [--table Localizable]

With SWIFT_EMIT_LOC_STRINGS, every Swift file of a target gives a « .stringsdata » file in the build's intermediates
(…/<target>.build/Objects-normal/<arch>/<file>.stringsdata): JSON with « tables », each a list of entries with a
« key ». This script reads those of `target` (the files whose nearest « *.build » folder is « <target>.build »,
so not those of the UI tests or of the packages), collects the keys of `table`, and fails when one is missing from the
catalog. Keys of the catalog that the code no longer uses are listed, without failing (Xcode marks them stale).

Exits 0 when no key is missing; 1 when keys are missing, when no .stringsdata file of the target is found (did the
Debug build run, with this derived-data folder?), when none holds a key, or when a file has an unknown format.
Standard library only.
"""
import argparse
import json
import os
import sys


def target_of(path):
    """The name of the nearest « X.build » folder above `path` (X), or None."""
    folder = os.path.dirname(os.path.abspath(path))
    while True:
        name = os.path.basename(folder)
        if name.endswith(".build"):
            return name[: -len(".build")]
        parent = os.path.dirname(folder)
        if parent == folder:
            return None
        folder = parent


def find_stringsdata(root, target):
    found = []
    for folder, folders, files in os.walk(root):
        folders.sort()
        for name in sorted(files):
            if name.endswith(".stringsdata"):
                path = os.path.join(folder, name)
                if target_of(path) == target:
                    found.append(path)
    return found


def extracted_keys(paths, table):
    """{key: [source file, …]} over `paths`, and the list of format problems."""
    keys = {}
    problems = []
    for path in paths:
        try:
            with open(path, encoding="utf-8") as handle:
                data = json.load(handle)
        except (OSError, ValueError) as error:
            problems.append(f"{path}: not readable as JSON ({error})")
            continue
        tables = data.get("tables") if isinstance(data, dict) else None
        if not isinstance(tables, dict):
            top = sorted(data) if isinstance(data, dict) else type(data).__name__
            problems.append(f"{path}: unknown .stringsdata format, no « tables » object (top level: {top})")
            continue
        source = data.get("source") or path
        for entry in tables.get(table) or []:
            if not isinstance(entry, dict) or not isinstance(entry.get("key"), str):
                problems.append(f"{path}: an entry of table {table!r} has no « key »: {entry!r}"[:300])
                continue
            keys.setdefault(entry["key"], []).append(os.path.basename(str(source)))
    return keys, problems


def main(argv=None):
    parser = argparse.ArgumentParser(description="Keys extracted from the code but missing from the catalog.")
    parser.add_argument("--catalog", required=True, help="the String Catalog, for example App/Localizable.xcstrings")
    parser.add_argument("--build-root", required=True,
                        help="folder searched for .stringsdata files (the build's Intermediates.noindex)")
    parser.add_argument("--target", default="Plume", help="the app target (default: Plume)")
    parser.add_argument("--table", default="Localizable", help="the strings table (default: Localizable)")
    args = parser.parse_args(argv)
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(errors="backslashreplace")  # a Windows console may not encode « → »

    try:
        with open(args.catalog, encoding="utf-8") as handle:
            catalog_keys = set((json.load(handle).get("strings") or {}).keys())
    except (OSError, ValueError, AttributeError) as error:
        print(f"FAIL: cannot read the catalog {args.catalog}: {error}")
        return 1

    if not os.path.isdir(args.build_root):
        print(f"FAIL: {args.build_root} is not a folder: did the Debug build run with this derived-data path?")
        return 1
    paths = find_stringsdata(args.build_root, args.target)
    if not paths:
        print(f"FAIL: no .stringsdata file of target {args.target!r} under {args.build_root} "
              f"(SWIFT_EMIT_LOC_STRINGS off, or the Debug build did not run there)")
        return 1

    keys, problems = extracted_keys(paths, args.table)
    if problems:
        print(f"FAIL: {len(problems)} unreadable .stringsdata file(s) or entries:")
        for problem in problems:
            print(f"  {problem}")
        return 1
    if not keys:
        print(f"FAIL: {len(paths)} .stringsdata file(s) of {args.target!r}, but no key in table {args.table!r}")
        return 1

    missing = sorted(set(keys) - catalog_keys)
    unused = sorted(catalog_keys - set(keys))
    if unused:
        print(f"Note: {len(unused)} catalog key(s) not extracted from the code (stale or used another way):")
        for key in unused:
            print(f"  «{key}»")
    if missing:
        print(f"FAIL: {len(missing)} key(s) in the code but not in {args.catalog}:")
        for key in missing:
            print(f"  «{key}» ({', '.join(sorted(set(keys[key])))})")
        return 1
    print(f"OK: {len(keys)} key(s) extracted from {len(paths)} file(s) of {args.target!r}, all in {args.catalog}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
