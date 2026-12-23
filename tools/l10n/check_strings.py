"""Checks the String Catalogs (*.xcstrings) of the app: every key translated in every language (product decision P7).

Usage: python -I tools/l10n/check_strings.py [--languages en,fr,nl] ROOT

For every *.xcstrings file under ROOT and every key of it (except keys marked « shouldTranslate: false »):

- each language has a localisation whose units are all in state « translated » with a non-empty value; the source
  language may have none (the key itself is then its text);
- where the source language has plural variations, every other language has them too, with an « other » form;
- the format specifiers of each unit match those of the source text as multisets (« %@ », « %lld », « %1$@ »…;
  « %2$@ %1$@ » matches « %@ %@ », a positional specifier counting as the argument it names);
- no unit anywhere is in state « needs_review ».

Exits 0 when every catalog passes, 1 with the list of failures otherwise (also when ROOT holds no catalog).
Standard library only.
"""
import argparse
import collections
import json
import os
import re
import sys

DEFAULT_LANGUAGES = ("en", "fr", "nl")

# printf-style specifiers as Foundation reads them, plus « %#@name@ » substitutions; « %% » is a literal percent.
# The space flag is left out on purpose: « % » followed by a space is French typography (« 50 % de »), not « % d ».
SPECIFIER = re.compile(
    r"%(?:%|#@(?P<sub>\w+)@|(?:(?P<pos>\d+)\$)?[-+#0']*(?:\d+|\*)?(?:\.(?:\d+|\*))?"
    r"(?P<len>hh|h|ll|l|q|z|t|j|L)?(?P<conv>[@dDiuUxXoOfFeEgGcCsSpaA]))")


def specifiers(text):
    """The specifiers of `text` as a multiset of (argument number, type); « %% » is not one."""
    found = collections.Counter()
    sequential = 0
    for match in SPECIFIER.finditer(text):
        if match.group(0) == "%%":
            continue
        if match.group("sub"):
            found[("sub", match.group("sub"))] += 1
            continue
        kind = (match.group("len") or "") + match.group("conv")
        if match.group("pos"):
            number = int(match.group("pos"))
        else:
            sequential += 1
            number = sequential
        found[(number, kind)] += 1
    return found


def show(counter):
    items = []
    for (number, kind), count in sorted(counter.items(), key=lambda item: str(item[0])):
        token = f"%#@{kind}@" if number == "sub" else f"%{number}${kind}"
        items.extend([token] * count)
    return "[" + ", ".join(items) + "]"


def units(localization, path=()):
    """Every (path, stringUnit) of one language's localisation: its own unit and those of its variations (plural,
    device, nested) and substitutions."""
    if not isinstance(localization, dict):
        return
    unit = localization.get("stringUnit")
    if unit is not None:
        yield path, unit
    for kind, cases in (localization.get("variations") or {}).items():
        if isinstance(cases, dict):
            for case, nested in cases.items():
                yield from units(nested, path + (f"{kind}.{case}",))
    for name, substitution in (localization.get("substitutions") or {}).items():
        yield from units(substitution, path + (f"substitution.{name}",))


def check_catalog(path, languages):
    """The failures of one catalog, as strings."""
    failures = []
    try:
        with open(path, encoding="utf-8") as handle:
            catalog = json.load(handle)
    except (OSError, ValueError) as error:
        return [f"{path}: cannot read the catalog: {error}"]
    source = catalog.get("sourceLanguage", "en")
    strings = catalog.get("strings")
    if not isinstance(strings, dict):
        return [f"{path}: no « strings » object"]

    for key, entry in strings.items():
        where = f"{path}: «{key}»"
        if not isinstance(entry, dict):
            failures.append(f"{where}: not an object")
            continue
        localizations = entry.get("localizations") or {}

        # No unit in state needs_review, in any language (also those not checked below).
        for language, localization in localizations.items():
            for unit_path, unit in units(localization):
                if isinstance(unit, dict) and unit.get("state") == "needs_review":
                    failures.append(f"{where}: {language}{'/' + '/'.join(unit_path) if unit_path else ''}: "
                                    f"needs_review")

        if entry.get("shouldTranslate") is False:
            continue

        source_localization = localizations.get(source)
        source_units = dict(units(source_localization)) if source_localization else {(): {"value": key}}
        source_plural = isinstance(source_localization, dict) and "plural" in (
            source_localization.get("variations") or {})

        for language in languages:
            localization = localizations.get(language)
            if localization is None:
                if language != source:
                    failures.append(f"{where}: {language}: missing")
                continue
            found = list(units(localization))
            if not found:
                failures.append(f"{where}: {language}: no text")
                continue
            if language != source and source_plural:
                plural = (localization.get("variations") or {}).get("plural")
                if not isinstance(plural, dict):
                    failures.append(f"{where}: {language}: no plural variations ({source} has them)")
                elif "other" not in plural:
                    failures.append(f"{where}: {language}: plural variations without « other »")
            for unit_path, unit in found:
                label = f"{language}{'/' + '/'.join(unit_path) if unit_path else ''}"
                if not isinstance(unit, dict):
                    failures.append(f"{where}: {label}: not an object")
                    continue
                state = unit.get("state")
                if state != "translated" and state != "needs_review":  # needs_review reported above
                    failures.append(f"{where}: {label}: state {state!r}, expected 'translated'")
                value = unit.get("value")
                if not isinstance(value, str) or not value.strip():
                    failures.append(f"{where}: {label}: empty value")
                    continue
                reference = reference_text(source_units, unit_path, key)
                expected, actual = specifiers(reference), specifiers(value)
                if expected != actual:
                    failures.append(f"{where}: {label}: format specifiers {show(actual)}, expected "
                                    f"{show(expected)} as in «{reference}»")
    return failures


def reference_text(source_units, unit_path, key):
    """The source text that a unit at `unit_path` translates: the source unit at the same path, else the source's
    « other » form of the same variation, else its plain unit, else the key."""
    for candidate in (unit_path, other_form(unit_path), ()):
        unit = source_units.get(candidate)
        if isinstance(unit, dict) and isinstance(unit.get("value"), str):
            return unit["value"]
    if source_units:
        # The source has only variations and the unit has none: compare with its « other » plural form.
        for path, unit in source_units.items():
            if path and path[-1] == "plural.other" and isinstance(unit, dict) and isinstance(unit.get("value"), str):
                return unit["value"]
    return key


def other_form(unit_path):
    if unit_path and "." in unit_path[-1]:
        kind = unit_path[-1].split(".", 1)[0]
        return unit_path[:-1] + (f"{kind}.other",)
    return unit_path


def find_catalogs(root):
    found = []
    for folder, folders, files in os.walk(root):
        folders.sort()
        found.extend(os.path.join(folder, name) for name in sorted(files) if name.endswith(".xcstrings"))
    return found


def main(argv=None):
    parser = argparse.ArgumentParser(description="Check the app's String Catalogs (*.xcstrings).")
    parser.add_argument("root", help="folder searched for *.xcstrings files (for example App)")
    parser.add_argument("--languages", default=",".join(DEFAULT_LANGUAGES),
                        help="languages every key needs, comma-separated (default: en,fr,nl)")
    args = parser.parse_args(argv)
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(errors="backslashreplace")  # a Windows console may not encode « → »
    languages = [language.strip() for language in args.languages.split(",") if language.strip()]

    catalogs = find_catalogs(args.root)
    failures = []
    if not catalogs:
        failures.append(f"{args.root}: no *.xcstrings file found")
    keys = 0
    for catalog in catalogs:
        failures.extend(check_catalog(catalog, languages))
        try:
            with open(catalog, encoding="utf-8") as handle:
                keys += len(json.load(handle).get("strings") or {})
        except (OSError, ValueError, AttributeError):
            pass
    if failures:
        print(f"{len(failures)} failure(s):")
        for failure in failures:
            print(f"  {failure}")
        return 1
    print(f"OK: {len(catalogs)} catalog(s), {keys} key(s), languages {', '.join(languages)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
