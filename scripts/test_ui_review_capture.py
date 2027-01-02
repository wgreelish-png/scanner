import contextlib
import io
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from PIL import Image, PngImagePlugin

from prepare_ui_simulator import select_device
from ui_review_capture import (APPEARANCES, FOCUSED, REVIEW_MODELS, attachments, coverage,
                               export, main, method_screens, review_methods, review_targets, screens,
                               selected_methods, selected_screens)
from ui_review_gallery import AREAS, build_gallery, screen_area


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

    def test_focused_methods_cover_all_walkthroughs_and_quick_retains_the_full_screen_set(self):
        self.assertEqual(screens("quick"), screens())
        self.assertEqual(review_targets("quick"), review_targets("full"))
        self.assertEqual(review_targets("full"), ["CardShowScannerUITests/ReviewSellerUITests",
                                                   "CardShowScannerUITests/ReviewWorkflowUITests",
                                                   "CardShowScannerUITests/ReviewShowUITests",
                                                   "CardShowScannerUITests/ReviewExplorerUITests"])
        covered = set()
        for scope in FOCUSED:
            with self.subTest(scope=scope):
                targets = review_targets(scope)
                self.assertEqual(len(targets), len(set(targets)))
                for target in targets:
                    self.assertRegex(target, r"^CardShowScannerUITests/Review(Seller|Workflow|Show|Explorer)UITests/test\w+$")
                covered.update(screens(scope))
        self.assertEqual(covered, screens())
        self.assertEqual(screens("binder"), {"14-binder-page", "15-binder-next"})
        self.assertEqual(screens("scanner") - screens("binder"), {"11-camera", "12-confirm-match", "13-camera-return"})
        self.assertEqual(screens("tags"), {s for s in screens() if screen_area(s) == "Price tags"})
        with self.assertRaises(ValueError):
            review_targets("CardShowScannerTests")
        with patch.dict(FOCUSED, tags=("ReviewSellerUITests/testMissingMethod",)):
            with self.assertRaisesRegex(ValueError, "Missing review method"):
                screens("tags")

    def test_cli_lists_only_requested_methods_and_exports_only_their_screens(self):
        with patch("sys.argv", ["capture", "targets", "tags"]), contextlib.redirect_stdout(io.StringIO()) as out:
            self.assertEqual(main(), 0)
        self.assertEqual(out.getvalue().splitlines(), review_targets("tags"))
        selection = self.root / "selection.json"
        selection.write_text(json.dumps(dict(device="compact", model=REVIEW_MODELS["compact"][0], os="18.5")))
        Image.new("RGB", (3, 4), "blue").save(self.source / "a.png")
        (self.source / "b").write_text(json.dumps({"slug": "92-quick-feedback", "title": "Feedback", "issues": []}))
        self.manifest([("a.png", "pokeden-92-quick-feedback.png"), ("b", "pokeden-92-quick-feedback.json"),
                       ("unrelated", "pokeden-01-setup.png")])
        argv = ["capture", "export", str(self.source), str(selection), "dark", str(self.captures),
                "--scope", "feedback"]
        with patch("sys.argv", argv), contextlib.redirect_stdout(io.StringIO()) as out, contextlib.redirect_stderr(io.StringIO()) as err:
            self.assertEqual(main(), 1)
        self.assertIn(f'1/{len(screens("feedback"))} captures', out.getvalue())
        self.assertIn("173-feedback-preview", err.getvalue())
        self.assertEqual({p.stem for p in self.captures.rglob("*.png")}, {"92-quick-feedback"})
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            missing = export(self.source, self.captures, json.loads(selection.read_text()), "light", "local",
                             scope="binder")
        self.assertEqual(missing, ["14-binder-page", "15-binder-next"])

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

    def test_retry_keeps_every_capture_of_five_failed_methods_without_expanding_to_their_suites(self):
        targets = ["CardShowScannerUITests/ReviewExplorerUITests/" + name for name in
                   ("testDownloadSize", "testUnavailableDownloadSize", "testHelpAndPrivacy",
                    "testWebsiteInventoryLocations")]
        targets.append("CardShowScannerUITests/ReviewSellerUITests/testBulkTag")
        with patch.dict(os.environ, SCANNER_REVIEW_RETRY=json.dumps({"dark": targets})):
            self.assertEqual(list(selected_methods("quick", "dark")), targets)
            self.assertEqual(selected_screens("quick", "dark"), {
                "06-download-size", "07-download-unknown", "99-diagnostics", "171-about",
                "185-website-locations", "186-website-folder", "187-website-search",
                "188-website-signin", "124-bulk-tag",
            })
            self.assertEqual(len(screens("quick")), 150)

    def test_retry_rejects_empty_malformed_broad_stale_and_wrong_scope_requests(self):
        photo, binder = review_methods("scanner")
        for raw in ("", "invalid", "null", "[]", "{}", f'{{"dark":["{photo}"],"dark":["{binder}"]}}',
                    *(json.dumps({"dark": names}) for names in (
                        [], photo, [None], ["--skip-testing"], ["../bad"], [photo, photo], [photo + "Removed"],
                        [photo, review_targets("full")[0]], [review_methods("tags")[0]])),
                    json.dumps({"other": [photo]}), json.dumps({"light": [binder], "dark": []})):
            with self.subTest(raw=raw), patch.dict(os.environ, SCANNER_REVIEW_RETRY=raw):
                with self.assertRaises(ValueError):
                    self.run_capture("targets", "scanner", "--appearances", "dark")
        with patch.dict(os.environ, SCANNER_REVIEW_RETRY=json.dumps({"light": [photo]})):
            with self.assertRaisesRegex(ValueError, "appearances"):
                self.run_capture("targets", "scanner", "--appearances", "light", "dark")
            with self.assertRaisesRegex(ValueError, "No retry methods"):
                selected_methods("scanner", "dark")

    def test_retry_builds_union_but_each_appearance_selects_its_own_methods(self):
        photo, binder = review_methods("scanner")
        args = ["targets", "scanner", "--appearances", "light", "dark"]
        with patch.dict(os.environ, SCANNER_REVIEW_RETRY=json.dumps({"light": [binder], "dark": [photo, binder]})):
            self.assertEqual(self.run_capture(*args), (0, binder + "\n" + photo, ""))
            self.assertEqual(self.run_capture(*args, "--for-appearance", "light"), (0, binder, ""))
            self.assertEqual(self.run_capture(*args, "--for-appearance", "dark"), (0, photo + "\n" + binder, ""))

    def test_method_selection_is_an_exact_partition_of_every_scope(self):
        full = review_methods("full")
        self.assertGreaterEqual(len(full), 68)
        identifiers = [int(slug.split("-", 1)[0]) for slug in screens()]
        self.assertEqual(len(identifiers), len(set(identifiers)))
        self.assertCountEqual(identifiers, [step for values in AREAS.values() for step in values])
        files = (Path(__file__).resolve().parents[1] / "UITests").glob("*UITests.swift")
        self.assertEqual({file.stem for file in files if "reviewCapture(app," in file.read_text()},
                         {name.split("/")[-1] for name in review_targets("full")})
        self.assertEqual(review_methods("quick"), full)
        self.assertEqual(set(full), {target for scope in FOCUSED for target in review_targets(scope)})
        for scope in ("full", "quick", *FOCUSED):
            with self.subTest(scope=scope):
                plan = method_screens(scope)
                if scope in FOCUSED:
                    self.assertEqual(list(plan), review_targets(scope))
                self.assertCountEqual([slug for group in plan.values() for slug in group], screens(scope))
                with patch("sys.argv", ["capture", "methods", scope]), contextlib.redirect_stdout(io.StringIO()) as out:
                    self.assertEqual(main(), 0)
                self.assertEqual(out.getvalue().splitlines(), list(plan))
        with patch("ui_review_capture.screens", return_value={"99-unassigned"}):
            with self.assertRaisesRegex(ValueError, "do not cover"):
                review_methods("full")

    def prepared_scanner(self):
        selection = self.root / "selection.json"
        selection.write_text(json.dumps(dict(device="compact", model="iPhone 13 mini", os="27.0")))
        files = []
        for slug in screens("scanner"):
            Image.new("RGB", (2, 3), "blue").save(self.source / (slug + ".png"))
            (self.source / (slug + ".json")).write_text(json.dumps(dict(slug=slug, title=slug, issues=[])))
            files.extend((slug + ext, "pokeden-" + slug + ext) for ext in (".png", ".json"))
        self.manifest(files)
        return [str(selection), "light", str(self.captures), "--scope", "scanner"]

    def run_capture(self, *options):
        with patch("sys.argv", ["capture", *options]), contextlib.redirect_stdout(io.StringIO()) as out, \
             contextlib.redirect_stderr(io.StringIO()) as err:
            code = main()
        return code, out.getvalue().strip(), err.getvalue().strip()

    def test_named_failure_image_is_metadata_free_and_does_not_replace_required_captures(self):
        args = self.prepared_scanner()
        method = "ReviewSellerUITests.testBulkTag"
        info = PngImagePlugin.PngInfo()
        info.add_text("Comment", "private metadata")
        Image.new("RGB", (5, 4), "purple").save(self.source / "opaque", format="PNG", pnginfo=info)
        self.manifest([("opaque", f"pokeden-failure-{method}.png_0_ABC-123.png"),
                       ("opaque", "Screenshot_0_1.png"), ("opaque", "pokeden-failure-Unknown.testBulkTag.png"),
                       ("opaque", "pokeden-failure-ReviewSellerUITests.testRemoved.png"),
                       ("opaque", "pokeden-failure-ReviewSellerUITests.testBulkTag.png.txt")])
        code, summary, missing = self.run_capture("export", str(self.source), args[0], "dark", args[2])
        self.assertEqual((code, summary), (1, f"iPhone 13 mini · iOS 27.0 · dark · 0/{len(screens())} captures"))
        self.assertIn("124-bulk-tag", missing)
        path = self.captures / "failures/compact/dark" / (method + ".png")
        self.assertEqual([p for p in self.captures.rglob("*") if p.is_file()], [path])
        self.assertNotIn(b"private metadata", path.read_bytes())
        with Image.open(path) as image:
            self.assertEqual((image.size, image.getpixel((0, 0))), ((5, 4), (128, 0, 128)))

    def test_failure_images_follow_each_checkpoint_and_retry_selection(self):
        args = self.prepared_scanner()
        photo, binder = review_methods("scanner")
        photo_name, binder_name, other = [target.split("/", 1)[1].replace("/", ".")
                                         for target in (photo, binder, review_methods("tags")[0])]
        manifest = json.loads((self.source / "manifest.json").read_text())
        manifest[0]["attachments"].extend(
            dict(exportedFileName="11-camera.png", suggestedHumanReadableName=f"pokeden-failure-{name}.png")
            for name in (photo_name, binder_name, other))
        (self.source / "manifest.json").write_text(json.dumps(manifest))
        self.assertEqual(self.run_capture("export", str(self.source), *args, "--method", photo),
                         (0, "Checkpoint light · 3/5 captures", ""))
        with patch.dict(os.environ, SCANNER_REVIEW_RETRY=json.dumps({"dark": [binder]})):
            self.assertEqual(self.run_capture("export", str(self.source), args[0], "dark", *args[2:]),
                             (0, "iPhone 13 mini · iOS 27.0 · dark · 2/2 captures", ""))
        folder = self.captures / "failures/compact"
        self.assertEqual({path.relative_to(folder).as_posix() for path in folder.rglob("*.png")},
                         {f"light/{photo_name}.png", f"dark/{binder_name}.png"})

    def test_optional_failure_exports_reject_unsafe_files_and_do_not_follow_output_links(self):
        args = self.prepared_scanner()
        photo = "pokeden-failure-ReviewWorkflowUITests.testPhotoMatchAndReturnToCamera.png"
        original = json.loads((self.source / "manifest.json").read_text())
        (self.source / "linked.png").symlink_to(self.source / "11-camera.png")
        (self.source / "bad.png").write_bytes(b"\x89PNG\r\n\x1a\nsecret log")
        (self.root / "outside.png").write_bytes((self.source / "11-camera.png").read_bytes())
        for index, filename in enumerate(("linked.png", "../outside.png", "bad.png", "unknown.png", "11-camera.png")):
            with self.subTest(filename=filename):
                original[0]["attachments"].append(dict(exportedFileName=filename, suggestedHumanReadableName=photo))
                (self.source / "manifest.json").write_text(json.dumps(original))
                original[0]["attachments"].pop()
                output = self.root / str(index)
                output.mkdir()
                if filename == "11-camera.png":
                    (output / "failures").symlink_to(self.source)
                result = self.run_capture("export", str(self.source), *args[:2], str(output), *args[3:])
                self.assertEqual(result, (0, "iPhone 13 mini · iOS 27.0 · light · 5/5 captures", ""))
                self.assertEqual(len(list(output.rglob("*.png"))), 5)
                self.assertFalse((self.source / "compact").exists())

    def test_retry_exports_and_verifies_only_selected_primary_and_checkpoint_captures(self):
        light = self.prepared_scanner()
        dark = [light[0], "dark", *light[2:]]
        photo, binder = review_methods("scanner")
        with patch.dict(os.environ, SCANNER_REVIEW_RETRY=json.dumps({"light": [binder], "dark": [photo]})):
            self.assertEqual(self.run_capture("export", str(self.source), *light),
                             (0, "iPhone 13 mini · iOS 27.0 · light · 2/2 captures", ""))
            self.assertFalse((self.captures / "compact/light/11-camera.png").exists())
            with self.assertRaisesRegex(ValueError, "not in the selected review scope"):
                self.run_capture("export", str(self.source), *dark, "--method", binder)
            self.assertEqual(self.run_capture("export", str(self.source), *dark, "--method", photo),
                             (0, "Checkpoint dark · 3/3 captures", ""))
            self.assertEqual(self.run_capture("finish", *dark),
                             (0, "iPhone 13 mini · iOS 27.0 · dark · 3/3 captures", ""))
            (self.captures / "compact/dark/11-camera.png").unlink()
            self.assertEqual(self.run_capture("finish", *dark),
                             (1, "iPhone 13 mini · iOS 27.0 · dark · 2/3 captures",
                              "Missing or incomplete captures: 11-camera"))

    def test_incremental_export_keeps_completed_tests_and_verifies_cumulative_results(self):
        args = self.prepared_scanner()
        photo, binder = review_methods("scanner")
        command = ["export", str(self.source), *args, "--method"]
        folder = self.captures / "compact/light"
        self.assertEqual(self.run_capture(*command, photo), (0, "Checkpoint light · 3/5 captures", ""))
        self.assertFalse((folder / "14-binder-page.png").exists())
        self.assertEqual(self.run_capture("finish", *args),
                         (1, "iPhone 13 mini · iOS 27.0 · light · 3/5 captures",
                          "Missing or incomplete captures: 14-binder-page, 15-binder-next"))
        original = (folder / "11-camera.png").read_bytes()
        with self.assertRaises(FileExistsError):
            self.run_capture(*command, photo)
        self.assertEqual(self.run_capture(*command, binder), (0, "Checkpoint light · 5/5 captures", ""))
        self.assertEqual((folder / "11-camera.png").read_bytes(), original)
        self.assertEqual(self.run_capture("finish", *args), (0, "iPhone 13 mini · iOS 27.0 · light · 5/5 captures", ""))
        (folder / "11-camera.png").write_bytes(b"truncated")
        (folder / "12-confirm-match.json").write_text("[]")
        (folder / "14-binder-page.png").unlink()
        (folder / "14-binder-page.png").symlink_to(self.source / "14-binder-page.png")
        code, summary, reason = self.run_capture("finish", *args)
        self.assertEqual(code, 1)
        self.assertIn("2/5 captures", summary)
        self.assertEqual(reason, "Missing or incomplete captures: 11-camera, 12-confirm-match, 14-binder-page")

    def test_checkpoint_rejects_foreign_targets_symlinks_and_partial_results(self):
        args = self.prepared_scanner()
        photo, binder = review_methods("scanner")
        command = ["export", str(self.source), *args, "--method"]
        for name in ("../bad", review_methods("count")[0], review_targets("full")[0]):
            with self.assertRaisesRegex(ValueError, "not in the selected review scope"):
                self.run_capture(*command, name)
        self.captures.mkdir()
        link = self.captures / "compact"
        link.symlink_to(self.source)
        with self.assertRaisesRegex(ValueError, "Invalid capture destination"):
            self.run_capture(*command, photo)
        link.unlink()
        (self.source / "11-camera.json").write_text("{}")
        code, summary, error = self.run_capture(*command, photo)
        self.assertEqual((code, summary), (1, "Checkpoint light · 2/5 captures"))
        self.assertIn("11-camera", error)
        self.assertNotIn("Missing or incomplete captures:", error)
        self.assertEqual(self.run_capture(*command, binder), (0, "Checkpoint light · 4/5 captures", ""))
        self.assertEqual(self.run_capture("finish", *args)[2], "Missing or incomplete captures: 11-camera")

    def test_all_six_variants_required_even_when_other_screens_are_present(self):
        self.assertGreaterEqual(len(screens()), 150)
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
        self.assertEqual(build_gallery(self.captures, gallery)["captures"], len(screens()) * 6)
        with patch.dict(os.environ, GITHUB_STEP_SUMMARY=str(self.root / "summary")), \
             contextlib.redirect_stdout(io.StringIO()):
            self.assertTrue(coverage(gallery))
            (gallery / "compact/dark/01-setup.png").unlink()
            self.assertFalse(coverage(gallery))
        self.assertIn(f"compact | dark | {len(screens()) - 1}/{len(screens())} | 01-setup", (gallery / "coverage.md").read_text())
