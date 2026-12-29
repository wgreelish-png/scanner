import contextlib
import io
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from PIL import Image

from prepare_ui_simulator import select_device
from ui_review_capture import APPEARANCES, REVIEW_MODELS, attachments, coverage, export, screens
from ui_review_gallery import build_gallery


class ReviewCaptureTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.source = self.root / "export"
        self.source.mkdir()
        self.captures = self.root / "captures"

    def test_selects_supported_model_even_without_a_preexisting_compact_simulator(self):
        runtime = "com.apple.CoreSimulator.SimRuntime.iOS-18-5"
        types = [{"name": model, "identifier": "com.apple.CoreSimulator.SimDeviceType." + suffix}
                 for model, suffix in [("iPhone SE (3rd generation)", "iPhone-SE-3rd-generation"),
                                       ("iPhone 16 Pro Max", "iPhone-16-Pro-Max"),
                                       ("iPhone 16 Pro", "iPhone-16-Pro")]]
        specs = {"runtimes": [{"version": "18.5", "isAvailable": True, "identifier": runtime,
                               "supportedDeviceTypes": types}]}
        for size, index in (("compact", 0), ("large", 1), ("standard", 2)):
            self.assertEqual(select_device({}, specs, "18.5", size).device_type, types[index]["identifier"])
        with self.assertRaises(ValueError):
            select_device({}, specs, "18.4", "compact")
        types.pop(0)
        with self.assertRaises(ValueError):
            select_device({}, specs, "18.5", "compact")

    def manifest(self, files):
        (self.source / "manifest.json").write_text(json.dumps([{"testIdentifier": "walkthrough",
            "attachments": [{"exportedFileName": filename, "suggestedHumanReadableName": name}
                            for filename, name in files]}]))

    def test_xcode_names_metadata_and_missing_screens(self):
        Image.new("RGB", (3, 4), "blue").save(self.source / "a.png")
        (self.source / "b").write_text(json.dumps({"slug": "01-setup", "title": "Test", "issues": [],
                                                  "device": "large", "commit": "wrong"}))
        self.manifest([("a.png", "pokeden-01-setup.png_0_example.png"), ("b", "pokeden-01-setup_1_example.json"),
                       ("not-in-gallery", "Screenshot_0_1.png"), ("unknown", "pokeden-99-unknown.json")])
        device = dict(device="compact", model=REVIEW_MODELS["compact"][0], os="18.5")
        with patch("ui_review_capture.screens", return_value={"01-setup", "02-absent"}), \
             contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(export(self.source, self.captures, device, "light", "sha"), ["02-absent"])
            with self.assertRaises(FileExistsError):
                export(self.source, self.captures, device, "light", "next")
        meta = json.loads((self.captures / "compact/light/01-setup.json").read_text())
        self.assertEqual((meta["device"], meta["commit"]), ("compact", "sha"))
        self.assertEqual(len(list(self.captures.rglob("*.png"))), 1)

    def test_rejects_traversal_duplicates_and_linked_attachments(self):
        outside = self.root / "outside"
        outside.write_text("data")
        (self.source / "link").symlink_to(outside)
        (self.source / "a").write_text("text")
        for names in (["../outside"], ["link"], ["a", "a"]):
            self.manifest([(name, "pokeden-01-setup.json") for name in names])
            with self.assertRaises(ValueError):
                attachments(self.source, {"01-setup"})

    def test_all_six_variants_required_even_when_other_screens_are_present(self):
        self.assertEqual(len(screens()), 40)
        for device, models in REVIEW_MODELS.items():
            for appearance in APPEARANCES:
                folder = self.captures / device / appearance
                folder.mkdir(parents=True)
                for slug in screens():
                    Image.new("RGB", (2, 2), "white").save(folder / (slug + ".png"))
                    (folder / (slug + ".json")).write_text(json.dumps(
                        dict(slug=slug, title=slug, model=models[0], device=device,
                             appearance=appearance, os="18.5", commit="abc", issues=[])))
        gallery = self.root / "gallery"
        self.assertEqual(build_gallery(self.captures, gallery)["captures"], 240)
        with patch.dict(os.environ, GITHUB_STEP_SUMMARY=str(self.root / "summary")), \
             contextlib.redirect_stdout(io.StringIO()):
            self.assertTrue(coverage(gallery))
            (gallery / "compact/dark/01-setup.png").unlink()
            self.assertFalse(coverage(gallery))
        self.assertIn("compact | dark | 39/40 | 01-setup", (gallery / "coverage.md").read_text())
