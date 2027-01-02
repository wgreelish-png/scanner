import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
import zipfile

from PIL import Image, PngImagePlugin

import review_diagnostics as diagnostics
from review_mac import options, save_archive
from ui_review_capture import screens
from ui_review_gallery import build_gallery


NAME = "ReviewSellerUITests.testBulkTag"
CASE = "-[CardShowScannerUITests.ReviewSellerUITests testBulkTag]"
FAILURE = f"failures/compact/dark/{NAME}.png"
SELECTION = {"device": "compact", "model": "iPhone 13 mini", "os": "27.0"}
LOG = f"""--- Reviewing compact in dark mode ---
Test Case '{CASE}' started.
PokeDen review 124-bulk-tag saved
    t =  1.24s Tap "quantity" Button
/Users/somebody/scanner/ReviewSellerUITests.swift:502: error: {CASE} : XCTAssertEqual failed 31 vs 3
    Button, identifier: "quantity"
    Other, label: "somebody@example.org"
    StaticText, label: "https://example.org/private"
    TextField, label: "API_KEY=hidden value"
unrelated app output must stay local
Test Case '{CASE}' failed (27.734 seconds).
"""


class DiagnosticTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.gallery = self.root / "gallery"
        self.source = self.root / "captures"
        self.source.mkdir()
        self.logs = self.root / "logs"
        self.logs.mkdir()

    def failure(self, source):
        path = source / FAILURE
        path.parent.mkdir(parents=True)
        metadata = PngImagePlugin.PngInfo()
        metadata.add_text("private", "hidden value")
        Image.new("RGB", (4, 4), "red").save(path, pnginfo=metadata)

    def local(self, log):
        args = options(["tags", "--phone", "iPhone 13 mini@27.0"])
        (self.logs / "compact.log").write_text(log)
        (self.logs / "compact.selection.json").write_text(json.dumps(SELECTION))
        (self.logs / "review.log").write_text("[compact] Building UI tests failed after 9s (exit 65).\n"
                                              "export PRIVATE_STUFF=hidden value\nXcode 27.0 Authorization: hidden value\n")
        summary = build_gallery(self.source, self.gallery, expected=screens(args.scope), devices=args.devices,
                                appearances=args.appearances, audited=False, local=True)
        diagnostics.local_gallery(self.root, args, summary, 1, {"compact": 65}, "abc123+local", "Xcode 27.0", 52)
        return json.loads((self.gallery / "diagnostics/report.json").read_text())

    def test_failed_after_capture_keeps_both_images_and_only_filtered_evidence(self):
        self.failure(self.source)
        data = dict(**SELECTION, slug="124-bulk-tag", appearance="dark", title="Bulk tag", commit="abc123", issues=[])
        (self.source / "124-bulk-tag.json").write_text(json.dumps(data))
        Image.new("RGB", (4, 4), "blue").save(self.source / "124-bulk-tag.png")
        report = self.local(LOG)
        self.assertEqual(report["captures"], 1)
        self.assertEqual(report["phones"]["compact"]["model"], SELECTION["model"])
        self.assertEqual(report["settings"]["revision"], "abc123+local")
        self.assertEqual(report["totals"]["failed"], 1)
        self.assertGreater(report["totals"]["unreported"], 0)
        row, = report["rows"]
        test = next(t for t in row["tests"] if t["name"] == NAME)
        self.assertEqual(test["captured"], row["saved"])
        self.assertEqual(test["captured"], ["124-bulk-tag"])
        self.assertFalse(test["missing"])
        self.assertEqual(test["failure_image"], FAILURE)
        self.assertEqual(test["duration"], 27.734)
        self.assertIn("ReviewSellerUITests.swift:502", test["error"])
        (self.gallery / "surprise.json").write_text("hidden value")
        (self.gallery / "diagnostics/raw.log").write_text("hidden value")
        (self.gallery / "diagnostics/large.txt").symlink_to(self.logs / "compact.log")
        (self.gallery / "comparison").symlink_to(self.source)
        path = self.root / "review.zip"
        save_archive(self.gallery, path)
        with zipfile.ZipFile(path) as bundle:
            self.assertIsNone(bundle.testzip())
            for filename in ("index.html", "diagnostics/summary.txt", "diagnostics/review.txt",
                             "diagnostics/report.json", "diagnostics/" + FAILURE, "compact/dark/124-bulk-tag.png"):
                self.assertIn(filename, bundle.namelist())
            self.assertNotIn("diagnostics/large.txt", bundle.namelist())
            self.assertIn(("diagnostics/" + FAILURE).encode(), bundle.read("index.html"))
            self.assertIn(b'Button, identifier: "quantity"', bundle.read("diagnostics/compact.txt"))
            self.assertIn(b'Tap "quantity"', bundle.read("diagnostics/compact.txt"))
            for entry in bundle.namelist():
                for forbidden in (b"/Users/", b"somebody", b"example.org", b"hidden value", b"unrelated app output"):
                    self.assertNotIn(forbidden, bundle.read(entry), entry)

    def test_build_error_without_any_capture_keeps_filename_and_os_reason(self):
        file = "/Users/somebody/My Mac/DerivedData/DeviceMetricReports.swiftdeps"
        report = self.local(f"<unknown>:0: error: error opening '{file}' for output: {file}: Operation not permitted")
        self.assertFalse(report["captures"])
        self.assertEqual(set(report["totals"]), {"unreported"})
        text = (self.gallery / "diagnostics/summary.txt").read_text()
        self.assertIn("No completed XCTest results", text)
        self.assertIn("DeviceMetricReports.swiftdeps", text)
        self.assertIn("Operation not permitted", text)
        self.assertNotIn("somebody", text)

    def test_interrupted_test_retains_recent_actions_even_without_a_failure_line(self):
        steps = [f"t = {i}.50s Find the button" for i in range(55)]
        for end in ([], ["Command made no log progress for 120s"], ["Lost connection to the test process"]):
            events = diagnostics.evidence([f"Test Case '{CASE}' started.", *steps, *end])
            self.assertEqual(events, [f"Test Case '{CASE}' started.", *steps[-35:], *end])
        message = "UI simulator boot failed: unavailable runtime"
        self.assertEqual(diagnostics.evidence([message]), [message])
        self.assertEqual(diagnostics.runner_events(["[compact] " + message]), ["[compact] " + message])

    def test_filter_before_truncating_compiler_errors(self):
        events = diagnostics.evidence(["swiftc: error: -I/Users/somebody/path -F/Volumes/drive",
                                       "error: " + "a" * 500 + "API_KEY=" + "b" * 500,
                                       "ld: framework missing", "fatal error: /var/folders/cache: no such file"])
        self.assertIn("ld: framework missing", events)
        self.assertIn("no such file", events[-1])
        for secret in ("somebody", "Volumes", "bbbb", "/var/folders"):
            self.assertNotIn(secret, str(events))

    def test_hosted_gallery_uses_each_phone_record_without_copying_raw_artifacts(self):
        folder = self.source / "review-captures-compact"
        self.failure(folder)
        (self.logs / "selection.json").write_text(json.dumps(SELECTION))
        log = self.logs / "NativeTests.log"
        log.write_text(LOG)
        with patch("review_diagnostics.subprocess.check_output", return_value="Xcode 27.0\nBuild version 1"):
            diagnostics.hosted_phone("compact", folder, self.logs, log, 65)
        self.assertNotIn("hidden value", (folder / "review-compact.json").read_text())
        damaged = self.source / "review-captures-large"
        damaged.mkdir()
        (damaged / "review-large.json").write_text('{"events":[null, "unrelated app output"]}')
        summary = build_gallery(self.source, self.gallery, expected=screens("full"))
        diagnostics.hosted_gallery(self.source, self.gallery, summary)
        report = json.loads((self.gallery / "diagnostics/report.json").read_text())
        self.assertEqual(report["phones"]["compact"]["exit_code"], 65)
        self.assertTrue((self.gallery / "diagnostics" / FAILURE).is_file())
        self.assertEqual(len(report["rows"]), 6)
        self.assertEqual(report["totals"]["failed"], 1)
        self.assertFalse(report["phones"]["large"]["evidence_available"])
        self.assertFalse(report["phones"]["standard"]["evidence_available"])
