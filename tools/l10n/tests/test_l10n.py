"""Unit tests for check_strings.py and check_drift.py — run: python -I -m unittest discover -s tools/l10n/tests (from
the repository root). Each test writes a small catalog (and .stringsdata files) in a temporary folder and runs the
script as a subprocess, as CI does."""
import json
import os
import subprocess
import sys
import tempfile
import unittest

TOOLS = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, TOOLS)

import check_strings  # noqa: E402  (after the path change)


def unit(value, state="translated"):
    return {"stringUnit": {"state": state, "value": value}}


def plural(one, other, state="translated"):
    return {"variations": {"plural": {"one": unit(one, state), "other": unit(other, state)}}}


def run(script, *args):
    return subprocess.run([sys.executable, "-I", "-X", "utf8", os.path.join(TOOLS, script), *args],
                          capture_output=True, text=True, encoding="utf-8")


class Folder(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = self._tmp.name

    def tearDown(self):
        self._tmp.cleanup()

    def write_json(self, relative, data):
        path = os.path.join(self.tmp, relative)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as handle:
            json.dump(data, handle, ensure_ascii=False)
        return path

    def catalog(self, strings, relative="App/Localizable.xcstrings"):
        return self.write_json(relative, {"sourceLanguage": "en", "strings": strings, "version": "1.0"})


class CheckStringsTest(Folder):
    GOOD = {
        "Cancel": {"localizations": {"fr": unit("Annuler"), "nl": unit("Annuleren")}},
        "Saved as “%@”.": {"localizations": {"fr": unit("Enregistré sous « %@ »."),
                                              "nl": unit("Opgeslagen als ‘%@’.")}},
        "%@ → %@": {"localizations": {"fr": unit("%2$@ ← %1$@"), "nl": unit("%@ → %@")}},
        "100%% done, %lld files": {"localizations": {"fr": unit("100 %% fait, %lld fichiers"),
                                                     "nl": unit("100%% klaar, %lld bestanden")}},
        "%lld compressed": {"localizations": {
            "en": plural("%lld compressed", "%lld compressed"),
            "fr": plural("%lld compressé", "%lld compressés"),
            "nl": plural("%lld gecomprimeerd", "%lld gecomprimeerd")}},
        "Internal": {"shouldTranslate": False},
    }

    def check(self, strings, *extra):
        self.catalog(strings)
        return run("check_strings.py", os.path.join(self.tmp, "App"), *extra)

    def test_good_catalog_passes(self):
        result = self.check(self.GOOD)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("6 key(s)", result.stdout)

    def test_missing_language(self):
        strings = dict(self.GOOD, Open={"localizations": {"fr": unit("Ouvrir")}})
        result = self.check(strings)
        self.assertEqual(result.returncode, 1)
        self.assertIn("«Open»: nl: missing", result.stdout)

    def test_missing_source_entry_is_allowed_but_other_languages_are_not(self):
        result = self.check({"Open": {}})
        self.assertEqual(result.returncode, 1)
        self.assertIn("«Open»: fr: missing", result.stdout)
        self.assertNotIn("en: missing", result.stdout)

    def test_state_must_be_translated(self):
        strings = dict(self.GOOD, Open={"localizations": {"fr": unit("Ouvrir", "new"), "nl": unit("Openen")}})
        result = self.check(strings)
        self.assertEqual(result.returncode, 1)
        self.assertIn("fr: state 'new'", result.stdout)

    def test_needs_review_fails_in_any_language(self):
        strings = dict(self.GOOD, Open={"localizations": {"fr": unit("Ouvrir"), "nl": unit("Openen"),
                                                           "de": unit("Öffnen", "needs_review")}})
        result = self.check(strings)
        self.assertEqual(result.returncode, 1)
        self.assertIn("de: needs_review", result.stdout)

    def test_needs_review_in_a_plural_form(self):
        strings = dict(self.GOOD)
        strings["%lld cancelled"] = {"localizations": {
            "en": plural("%lld cancelled", "%lld cancelled"),
            "fr": {"variations": {"plural": {"one": unit("%lld annulé", "needs_review"),
                                             "other": unit("%lld annulés")}}},
            "nl": plural("%lld geannuleerd", "%lld geannuleerd")}}
        result = self.check(strings)
        self.assertEqual(result.returncode, 1)
        self.assertIn("fr/plural.one: needs_review", result.stdout)

    def test_plural_needed_where_source_has_one(self):
        strings = dict(self.GOOD)
        strings["%lld cancelled"] = {"localizations": {"en": plural("%lld cancelled", "%lld cancelled"),
                                                       "fr": unit("%lld annulé(s)"),
                                                       "nl": plural("%lld geannuleerd", "%lld geannuleerd")}}
        result = self.check(strings)
        self.assertEqual(result.returncode, 1)
        self.assertIn("fr: no plural variations", result.stdout)

    def test_plural_needs_other(self):
        strings = dict(self.GOOD)
        strings["%lld cancelled"] = {"localizations": {
            "en": plural("%lld cancelled", "%lld cancelled"),
            "fr": {"variations": {"plural": {"one": unit("%lld annulé")}}},
            "nl": plural("%lld geannuleerd", "%lld geannuleerd")}}
        result = self.check(strings)
        self.assertEqual(result.returncode, 1)
        self.assertIn("without « other »", result.stdout)

    def test_specifier_mismatch(self):
        cases = {"lost argument": "Enregistré.", "other type": "Enregistré sous %lld.",
                 "extra argument": "Enregistré sous %@ et %@."}
        for name, value in cases.items():
            with self.subTest(name):
                strings = dict(self.GOOD)
                strings["Saved as “%@”."] = {"localizations": {"fr": unit(value),
                                                                "nl": unit("Opgeslagen als ‘%@’.")}}
                result = self.check(strings)
                self.assertEqual(result.returncode, 1, value)
                self.assertIn("format specifiers", result.stdout)

    def test_specifier_mismatch_in_plural_form(self):
        strings = dict(self.GOOD)
        strings["%lld compressed"] = {"localizations": {
            "en": plural("%lld compressed", "%lld compressed"),
            "fr": plural("%lld compressé", "%@ compressés"),
            "nl": plural("%lld gecomprimeerd", "%lld gecomprimeerd")}}
        result = self.check(strings)
        self.assertEqual(result.returncode, 1)
        self.assertIn("fr/plural.other: format specifiers", result.stdout)

    def test_empty_value(self):
        strings = dict(self.GOOD, Open={"localizations": {"fr": unit(" "), "nl": unit("Openen")}})
        result = self.check(strings)
        self.assertEqual(result.returncode, 1)
        self.assertIn("fr: empty value", result.stdout)

    def test_no_catalog_fails(self):
        os.makedirs(os.path.join(self.tmp, "App"))
        result = run("check_strings.py", os.path.join(self.tmp, "App"))
        self.assertEqual(result.returncode, 1)
        self.assertIn("no *.xcstrings file found", result.stdout)

    def test_every_catalog_under_root_is_checked(self):
        self.catalog(self.GOOD)
        self.catalog({"Help": {"localizations": {"fr": unit("Aide")}}}, relative="App/Sub/Other.xcstrings")
        result = run("check_strings.py", os.path.join(self.tmp, "App"))
        self.assertEqual(result.returncode, 1)
        self.assertIn("Other.xcstrings: «Help»: nl: missing", result.stdout)

    def test_languages_option(self):
        result = self.check(self.GOOD, "--languages", "en,fr,nl,de")
        self.assertEqual(result.returncode, 1)
        self.assertIn("de: missing", result.stdout)

    def test_specifiers(self):
        self.assertEqual(check_strings.specifiers("%@ %lld %%"), {(1, "@"): 1, (2, "lld"): 1})
        self.assertEqual(check_strings.specifiers("%2$@ %1$@"), check_strings.specifiers("%@ %@"))
        self.assertNotEqual(check_strings.specifiers("%1$@ %1$@"), check_strings.specifiers("%@ %@"))
        self.assertEqual(check_strings.specifiers("%.2f %#@files@"), {(1, "f"): 1, ("sub", "files"): 1})
        self.assertEqual(check_strings.specifiers("100 %"), {})
        self.assertEqual(check_strings.specifiers("50 % de réduction"), {})
        self.assertEqual(check_strings.specifiers("50\u00a0% de %@"), {(1, "@"): 1})

    def test_french_percent_followed_by_a_space_passes(self):
        strings = dict(self.GOOD, **{"Up to 50% smaller": {"localizations": {
            "fr": unit("Jusqu’à 50 % de moins"), "nl": unit("Tot 50% kleiner")}}})
        result = self.check(strings)
        self.assertEqual(result.returncode, 0, result.stdout)

    def test_the_app_catalog_passes(self):
        root = os.path.dirname(os.path.dirname(TOOLS))
        result = run("check_strings.py", os.path.join(root, "App"))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("3 catalog(s)", result.stdout)    # InfoPlist, Localizable and ServicesMenu


class ServicesMenuTest(unittest.TestCase):
    """The Services entry of App/Info.plist (product decision P11) and its translations in ServicesMenu.xcstrings,
    which Xcode compiles to the ServicesMenu.strings that macOS reads for the menu."""

    def setUp(self):
        import plistlib
        app = os.path.join(os.path.dirname(os.path.dirname(TOOLS)), "App")
        with open(os.path.join(app, "Info.plist"), "rb") as handle:
            self.info = plistlib.load(handle)
        with open(os.path.join(app, "ServicesMenu.xcstrings"), encoding="utf-8") as handle:
            self.catalog = json.load(handle)
        with open(os.path.join(app, "InfoPlist.xcstrings"), encoding="utf-8") as handle:
            self.info_catalog = json.load(handle)

    def test_services_entry(self):
        services = self.info["NSServices"]
        self.assertEqual(len(services), 1)
        entry = services[0]
        self.assertEqual(entry["NSMenuItem"], {"default": "Compress with Plume"})
        self.assertEqual(entry["NSMessage"], "compressFiles")
        self.assertEqual(entry["NSPortName"], "Plume")
        self.assertEqual(entry["NSSendFileTypes"], ["com.adobe.pdf"])
        self.assertEqual(entry["NSRequiredContext"], {})     # without it, the entry is never shown
        self.assertTrue(entry["NSIconName"])

    def test_document_types_and_languages(self):
        self.assertEqual(self.info["CFBundleDocumentTypes"], [{
            "CFBundleTypeName": "PDF document", "CFBundleTypeRole": "Viewer", "LSHandlerRank": "Alternate",
            "LSItemContentTypes": ["com.adobe.pdf"]}])
        self.assertEqual(self.info["CFBundleDevelopmentRegion"], "en")
        self.assertEqual(self.info["CFBundleLocalizations"], ["en", "fr", "nl"])

    def test_menu_name_translated(self):
        key = self.info["NSServices"][0]["NSMenuItem"]["default"]
        self.assertEqual(self.catalog["sourceLanguage"], "en")
        localizations = self.catalog["strings"][key]["localizations"]
        values = {language: localizations[language]["stringUnit"]["value"] for language in ("en", "fr", "nl")}
        self.assertEqual(values, {"en": "Compress with Plume", "fr": "Compresser avec Plume",
                                  "nl": "Comprimeren met Plume"})

    def test_document_type_name_translated(self):
        # CFBundleTypeName's value is its key in InfoPlist.strings (compiled from InfoPlist.xcstrings).
        key = self.info["CFBundleDocumentTypes"][0]["CFBundleTypeName"]
        self.assertEqual(self.info_catalog["sourceLanguage"], "en")
        localizations = self.info_catalog["strings"][key]["localizations"]
        values = {language: localizations[language]["stringUnit"]["value"] for language in ("en", "fr", "nl")}
        self.assertEqual(values, {"en": "PDF document", "fr": "Document PDF", "nl": "PDF-document"})


class CheckDriftTest(Folder):
    def stringsdata(self, target, name, keys, table="Localizable"):
        relative = f"dd/Build/Intermediates.noindex/Plume.build/Debug/{target}.build/Objects-normal/x86_64/{name}"
        return self.write_json(relative, {"source": f"/src/{name.split('.')[0]}.swift", "version": 1,
                                          "tables": {table: [{"key": key, "comment": ""} for key in keys]}})

    def drift(self):
        return run("check_drift.py", "--catalog", os.path.join(self.tmp, "App/Localizable.xcstrings"),
                   "--build-root", os.path.join(self.tmp, "dd/Build/Intermediates.noindex"), "--target", "Plume")

    def test_no_drift(self):
        self.catalog({"Open…": {}, "Cancel": {}, "Unused": {}})
        self.stringsdata("Plume", "ContentView.stringsdata", ["Open…", "Cancel"])
        result = self.drift()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("«Unused»", result.stdout)  # listed, not a failure

    def test_missing_key_fails(self):
        self.catalog({"Open…": {}})
        self.stringsdata("Plume", "ContentView.stringsdata", ["Open…", "Attempt %lld"])
        result = self.drift()
        self.assertEqual(result.returncode, 1)
        self.assertIn("«Attempt %lld» (ContentView.swift)", result.stdout)

    def test_other_targets_and_tables_are_ignored(self):
        self.catalog({"Open…": {}})
        self.stringsdata("Plume", "ContentView.stringsdata", ["Open…"])
        self.stringsdata("PlumeUITests", "PlumeUITests.stringsdata", ["Only in the tests"])
        self.stringsdata("Plume", "Menu.stringsdata", ["Other table"], table="ServicesMenu")
        result = self.drift()
        self.assertEqual(result.returncode, 0, result.stdout)

    def test_no_stringsdata_fails_clearly(self):
        self.catalog({"Open…": {}})
        os.makedirs(os.path.join(self.tmp, "dd/Build/Intermediates.noindex"))
        result = self.drift()
        self.assertEqual(result.returncode, 1)
        self.assertIn("no .stringsdata file of target 'Plume'", result.stdout)

    def test_missing_build_root_fails_clearly(self):
        self.catalog({"Open…": {}})
        result = self.drift()
        self.assertEqual(result.returncode, 1)
        self.assertIn("is not a folder", result.stdout)

    def test_unknown_format_fails(self):
        self.catalog({"Open…": {}})
        self.write_json("dd/Build/Intermediates.noindex/Plume.build/Objects-normal/arm64/X.stringsdata",
                        {"strings": ["Open…"]})
        result = self.drift()
        self.assertEqual(result.returncode, 1)
        self.assertIn("unknown .stringsdata format", result.stdout)

    def test_no_key_at_all_fails(self):
        self.catalog({"Open…": {}})
        self.stringsdata("Plume", "Empty.stringsdata", [])
        result = self.drift()
        self.assertEqual(result.returncode, 1)
        self.assertIn("no key in table", result.stdout)


if __name__ == "__main__":
    unittest.main()
