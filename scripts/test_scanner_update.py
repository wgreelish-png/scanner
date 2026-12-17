import csv
from contextlib import redirect_stdout
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
from urllib.parse import urlsplit
import zipfile

import scanner_update as updater


PATH = "/newscanplus/assets/js/app/variants/pokemon.js"
OTHER = "/newscanplus/assets/js/core/frame.js"
NEW = b"export const release = 2;\n"
OLD = b"export const release = 1;\n"
HOST = "tcgtracking.com"


def row(path=PATH, data=NEW, watch=False, version="2", host=HOST):
    hashed = updater.digest(data)
    if watch:
        return dict(host=host, path=path, v=version, observation="requested", verification="retrieved",
                    http_status="200", saved_file=f"scanner/{host}/v-{version}{path}", bytes=len(data), sha256=hashed)
    return dict(original_public_url=f"https://{host}{path}?v={version}", archive_path=host + path,
                version_parameter_v=version, size_bytes=len(data), http_status="200", sha256=hashed)


class ScannerUpdateTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.runtime = Path(self.temp.name) / "runtime"
        self.zip = Path(self.temp.name) / "capture.zip"
        self.pin_file(PATH, "variants/pokemon")
        self.pin_file(OTHER, "frames", upstream_sha256=updater.digest(NEW), adaptation="Local hook")

    def pin_file(self, path, feature, **extra):
        file = self.runtime / path[1:]
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_bytes(OLD)
        manifest = self.runtime / "manifest.json"
        document = json.loads(manifest.read_bytes()) if manifest.exists() else {"source":"synthetic", "files":[]}
        document["files"].append(dict(path=path, feature=feature, url=f"https://{HOST}{path}?v=1",
                                      sha256=updater.digest(OLD), bytes=len(OLD), **extra))
        manifest.write_text(json.dumps(document))

    def capture(self, entries, extra_members=()):
        stream = io.StringIO(newline="")
        writer = csv.DictWriter(stream, entries[0][0].keys())
        writer.writeheader()
        with zipfile.ZipFile(self.zip, "w") as archive:
            for record, data in entries:
                writer.writerow(record)
                member = record.get("archive_path", record.get("saved_file"))
                if data is not None:
                    archive.writestr(member, data)
            archive.writestr("manifest.csv", stream.getvalue())
            for name in extra_members:
                archive.writestr(name, b"")

    def review(self, **options):
        output = io.StringIO()
        with redirect_stdout(output):
            updater.review(self.zip, self.runtime, **options)
        return output.getvalue()

    def test_dry_run_by_feature_and_single_path_apply_for_both_formats(self):
        for watch in (False, True):
            with self.subTest(watch=watch):
                data = NEW if not watch else b"export const release = 3;"
                record = row(data=data, watch=watch, version="3" if watch else "2")
                self.capture([(record, data)])
                file = self.runtime / PATH[1:]
                before = file.read_bytes()
                report = self.review(feature="variants/pokemon")
                self.assertIn("CHANGED  " + PATH, report)
                self.assertNotIn(OTHER, report)
                self.assertEqual(file.read_bytes(), before)
                self.review(path=PATH, apply=True)
                self.assertEqual(file.read_bytes(), data)
                manifest = json.loads((self.runtime / "manifest.json").read_bytes())
                pin = manifest["files"][0]
                self.assertEqual((pin["sha256"], pin["bytes"]), (updater.digest(data), len(data)))
                self.assertEqual(urlsplit(pin["url"]).query, "v=" + ("3" if watch else "2"))
                self.assertEqual(pin["feature"], "variants/pokemon")
                self.assertEqual((self.runtime / OTHER[1:]).read_bytes(), OLD)
                self.assertIn("UNCHANGED", self.review(path=PATH))

    def test_adapted_pins_compare_upstream_hash_and_refuse_even_if_capture_matches(self):
        self.capture([(row(OTHER), NEW)])
        self.assertIn(f"UNCHANGED (adapted, manual review)  {OTHER}", self.review())
        for field in ("adaptation", "upstream_sha256"):
            with self.subTest(field=field):
                manifest = self.runtime / "manifest.json"
                original = manifest.read_bytes()
                doc = json.loads(original)
                del doc["files"][1][field]
                manifest.write_text(json.dumps(doc))
                with self.assertRaisesRegex(ValueError, "unadapted"):
                    self.review(path=OTHER, apply=True)
                self.assertEqual((self.runtime / OTHER[1:]).read_bytes(), OLD)
                manifest.write_bytes(original)

    def test_unpinned_and_missing_or_metadata_only_never_update(self):
        unknown = "/newscanplus/assets/js/new.js"
        report_only = dict(row(OTHER, watch=True), saved_file="", verification="listed", http_status="", sha256="", bytes="")
        self.capture([(row(unknown, watch=True), NEW), (report_only, None)])
        report = self.review()
        self.assertIn("UNPINNED (review only)", report)
        self.assertIn("NOT CAPTURED  " + PATH, report)
        self.assertIn("OBSERVED WITHOUT BYTES", report)
        for options in ({}, {"path":unknown}, {"path":PATH}, {"feature":"variants/pokemon"}):
            with self.subTest(options=options), self.assertRaises(ValueError):
                self.review(apply=True, **options)
        self.assertFalse((self.runtime / unknown[1:]).exists())

    def test_wrong_bytes_unsafe_names_forged_origin_and_html_do_not_touch_pins(self):
        for record, data, extra in [
            (dict(row(), sha256="f"*64), NEW, ()),
            (dict(row(), size_bytes=1), NEW, ()),
            (dict(row(), archive_path="../escape.js"), NEW, ()),
            (row(watch=True), NEW, ("/outside.js",)),
            (dict(row(), original_public_url="https://foreign.invalid" + PATH), NEW, ()),
            (dict(row(watch=True), saved_file="scanner/" + HOST + "/v-2" + OTHER), NEW, ()),
            (dict(row(), content_type="text/html"), NEW, ()),
            (dict(row(watch=True), observation="declared"), NEW, ()),
            (dict(row(watch=True), verification="listed"), NEW, ()),
            (row(data=b"<html>"), b"<html>", ()),
        ]:
            with self.subTest(record=record):
                self.capture([(record, data)], extra)
                with self.assertRaises(ValueError):
                    self.review(path=PATH, apply=True)
                self.assertEqual((self.runtime / PATH[1:]).read_bytes(), OLD)

    def test_multiple_versions_dirty_file_or_local_symlink_never_overwrite(self):
        self.capture([(row(watch=True), NEW), (row(watch=True, version="3", data=OLD), OLD)])
        self.assertIn("MULTIPLE CAPTURES", self.review())
        with self.assertRaises(ValueError):
            self.review(path=PATH, apply=True)
        self.capture([(row(), NEW)])
        local = self.runtime / PATH[1:]
        local.write_bytes(b"local edit")
        with self.assertRaisesRegex(ValueError, "Local file differs"):
            self.review(path=PATH, apply=True)
        external = Path(self.temp.name) / "external.js"
        external.write_bytes(OLD)
        local.unlink()
        local.symlink_to(external)
        with self.assertRaisesRegex(ValueError, "Unsafe"):
            self.review(path=PATH, apply=True)
        self.assertEqual(external.read_bytes(), OLD)

    def test_equal_version_aliases_preserve_pinned_url_and_reject_a_forged_alias(self):
        second = row(watch=True, version="1")
        self.capture([(row(watch=True), NEW), (second, NEW)])
        self.review(path=PATH, apply=True)
        updated = json.loads((self.runtime / "manifest.json").read_bytes())
        self.assertTrue(updated["files"][0]["url"].endswith("?v=1"))
        self.capture([(row(watch=True), NEW), (second, b"!" * len(NEW))])
        with self.assertRaisesRegex(ValueError, "SHA-256"):
            self.review(path=PATH, apply=True)

    def test_manifest_failure_rolls_back_the_single_file(self):
        self.capture([(row(), NEW)])
        replace_file = updater.replace_file
        before = (self.runtime / "manifest.json").read_bytes()
        def fail_manifest(path, data):
            if path.name == "manifest.json":
                raise OSError("simulated manifest write failure")
            replace_file(path, data)
        with patch.object(updater, "replace_file", fail_manifest), self.assertRaises(OSError):
            self.review(path=PATH, apply=True)
        self.assertEqual((self.runtime / PATH[1:]).read_bytes(), OLD)
        self.assertEqual((self.runtime / "manifest.json").read_bytes(), before)
        self.assertFalse((self.runtime / ".scanner-update.lock").exists())


if __name__ == "__main__":
    unittest.main()
