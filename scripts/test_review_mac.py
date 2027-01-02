"""Exercise the local launcher, real shell runner and export with isolated fake Apple tools."""

import contextlib
import fcntl
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

from PIL import Image

import review_mac
from test_ui_runner_flow import FAKE_TOOL
from ui_review_capture import SUITES, review_targets, screens


class MacReviewTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="PokeDen reviews ")
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name).resolve()
        self.root = self.home / "Documents/scanner"
        self.root.mkdir(parents=True)
        for directory in ("scripts", "UITests", "bin"):
            (self.root / directory).mkdir()
        self.cache = self.root / ".build/SimulatorReview"
        self.cache.mkdir(parents=True)
        self.runs = self.root / "ReviewGallery"
        # This temporary checkout simulates the Apple toolchain only. The
        # binder suite runs the full recognition check against the real photos.
        recognition = patch("check_binder_photos.review_check")
        self.binder_check = recognition.start()
        self.addCleanup(recognition.stop)
        for filename in ["check_binder_photos.py", "check_simulator_coverage.py", "prepare_ui_simulator.py",
                         "process_budget.py", "ui_review_capture.py", "review_progress.py",
                         "review_mac.py", "review_retry.py", "review_diagnostics.py", "review_scheduler.py",
                         "review_capacity.py", "review_steps.py",
                         "ui_review_gallery.py", "run_ios_tests.sh"]:
            shutil.copyfile(Path(__file__).parent / filename, self.root / "scripts" / filename)
        for suite in SUITES:
            name = suite + ".swift"
            shutil.copyfile(review_mac.ROOT / "UITests" / name, self.root / "UITests" / name)
        shutil.copy(review_mac.ROOT / "review.command", self.root)
        for name in ["xcrun", "xcodebuild"]:
            executable = self.root / "bin" / name
            executable.write_text("#!" + sys.executable + "\n" + FAKE_TOOL)
            executable.chmod(0o755)
        self.events = self.root / "events"
        image = self.root / "test.png"
        Image.new("RGB", (4, 5), "green").save(image)
        self.env = dict(os.environ, HOME=str(self.home), PATH=str(self.root / "bin") + os.pathsep + os.environ["PATH"],
                        RUNNER_TEMP=str(self.root), SCANNER_EVENT_LOG=str(self.events),
                        REVIEW_FAKE_PNG=str(image), REVIEW_FAKE_SCREENS=" ".join(screens("tags")))

    def invoke(self, *arguments, expected_status=0):
        args = review_mac.options([*arguments, "--no-open"])
        original = set(self.runs.glob("*"))
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            status = review_mac.review(self.root, args, self.env.copy(), screens(args.scope))
        self.assertEqual(status, expected_status)
        folder, = set(self.runs.glob("*")) - original
        return folder

    def test_defaults_and_plan_from_outside_checkout_need_no_xcode(self):
        quick = review_mac.options([])
        self.assertEqual((quick.scope, quick.devices, quick.appearances, quick.audit),
                         ("quick", ("standard",), ("dark",), False))
        full = review_mac.options(["full"])
        self.assertEqual((len(full.devices), len(full.appearances), full.audit), (3, 2, True))
        result = subprocess.run(["/bin/bash", str(self.root / "review.command"), "tags", "--plan"],
                                cwd=self.root.parent, env=self.env, check=True, capture_output=True, text=True)
        self.assertIn(f"{len(screens('tags'))} screenshots", result.stdout)
        self.assertIn("35-print-order", result.stdout)
        self.assertFalse(self.events.exists())
        self.assertFalse(self.runs.exists())

    def test_local_edit_warning_does_not_block_the_requested_plan(self):
        subprocess.run(["git", "init", "-q"], cwd=self.root, check=True)
        subprocess.run(["git", "add", "UITests"], cwd=self.root, check=True)
        subprocess.run(["git", "-c", "user.name=Reviewer", "-c", "user.email=review@example.invalid",
                        "commit", "-qm", "Walkthroughs"], cwd=self.root, check=True)
        (self.root / "CardShowScanner").mkdir()
        (self.root / "CardShowScanner/PriceView.swift").touch()
        result = subprocess.run(["/bin/bash", str(self.root / "review.command"), "tags", "--plan"],
                                cwd=self.root.parent, env=self.env, check=True, capture_output=True, text=True)
        self.assertIn("Update simulator coverage in UITests/", result.stderr)
        self.assertIn("35-print-order", result.stdout)
        self.assertFalse(self.events.exists())

    def fixture_runtimes(self, large_os="27.2.1"):
        def runtime(version, *names):
            return {"identifier": "com.apple.CoreSimulator.SimRuntime.iOS-" + version.replace(".", "-"),
                    "version": version, "isAvailable": True,
                    "supportedDeviceTypes": [
                        {"name": name, "identifier": "com.apple.CoreSimulator.SimDeviceType." + name.replace(" ", "-")}
                        for name in names]}
        return [runtime(large_os, "iPhone 17 Pro Max", "iPhone 14 Pro", "iPhone 13 mini"),
                runtime("26.2", "iPhone 13 mini")]

    def test_tester_plan_and_preflight_do_not_build_or_create_phones(self):
        args = ["scanner", "--testers"]
        with contextlib.redirect_stdout(io.StringIO()) as output:
            self.assertEqual(review_mac.main([*args, "--plan"]), 0)
        self.assertIn("15 screenshots", output.getvalue())
        self.assertIn("iPhone 13 mini · iOS 26.2", output.getvalue())
        self.env.update(REVIEW_FAKE_RUNTIMES=json.dumps(self.fixture_runtimes("27.2")), REVIEW_FAKE_SDK="27.2")
        with patch.object(review_mac, "mac_environment", return_value=self.env), \
             patch.dict(os.environ, self.env), contextlib.redirect_stdout(io.StringIO()) as output, \
             contextlib.redirect_stderr(io.StringIO()) as errors:
            self.assertEqual(review_mac.main([*args, "--check"]), 1)
            self.assertEqual(errors.getvalue().count("27.2.1 unavailable"), 2)
            self.assertEqual(review_mac.main([*args, "--check", "--allow-patch-fallback"]), 0)
            self.assertIn("iPhone 14 Pro · iOS 27.2 (patch fallback", output.getvalue())
        self.assert_discovery_only()

    def test_tester_review_creates_the_three_requested_pairs_and_labels_the_archive(self):
        self.env.update(REVIEW_FAKE_RUNTIMES=json.dumps(self.fixture_runtimes()), REVIEW_FAKE_SDK="27.2")
        folder = self.invoke("tags", "--testers")
        self.assert_tester_archive(folder, [("large", "iPhone 17 Pro Max", "27.2.1"),
                                            ("standard", "iPhone 14 Pro", "27.2.1"),
                                            ("compact", "iPhone 13 mini", "26.2")])

    def test_phone_picker_pins_only_the_selected_models_and_versions(self):
        self.env.update(REVIEW_FAKE_RUNTIMES=json.dumps(self.fixture_runtimes("27.0")), REVIEW_FAKE_SDK="27.0")
        args = ["tags", "--phone", "iPhone 17 Pro Max@27.0", "--phone", "iPhone 13 mini@26.2"]
        plan = review_mac.options(args)
        self.assertEqual(plan.devices, ("compact", "large"))
        self.assertEqual(review_mac.review_key(plan), review_mac.review_key(review_mac.options(
            ["tags", "--phone", "iPhone 13 mini@26.2", "--phone", "iPhone 17 Pro Max@27.0"])))
        self.assertNotEqual(review_mac.review_key(plan), review_mac.review_key(review_mac.options(
            [*args[:-1], "iPhone 13 mini@27.0"])))
        folder = self.invoke(*args, "--max-parallel", "1")
        self.assert_tester_archive(folder, [("compact", "iPhone 13 mini", "26.2"), ("large", "iPhone 17 Pro Max", "27.0")])
        self.assertFalse((folder / "logs/standard.log").exists())

    def test_phone_selection_cannot_mix_profiles_or_overwrite_a_size(self):
        for extra in (["--phone", "iPhone 14 Pro"], ["--testers"], ["--device", "large"],
                      ["--phone", "iPhone 13 mini@bad"], ["--phone", "iPad"]):
            with self.subTest(extra=extra), contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                review_mac.options(["--phone", "iPhone 16 Pro", *extra])

    def test_unavailable_exact_phone_never_builds_an_alternative(self):
        with patch.object(review_mac, "mac_environment", return_value=self.env), patch.dict(os.environ, self.env), \
                patch.object(review_mac, "ROOT", self.root), contextlib.redirect_stdout(io.StringIO()), \
                contextlib.redirect_stderr(io.StringIO()) as errors:
            self.assertEqual(review_mac.main(["quick", "--phone", "iPhone 16 Pro@27.0", "--foreground"]), 1)
        self.assertIn("iPhone 16 Pro · iOS 27.0 unavailable", errors.getvalue())
        self.assert_discovery_only()

    def test_explicit_ios_keeps_all_three_models_and_records_the_actual_runtime(self):
        self.env.update(REVIEW_FAKE_RUNTIMES=json.dumps(self.fixture_runtimes("27.0")[:1]), REVIEW_FAKE_SDK="27.0")
        args = ["--testers", "--ios", "27.0"]
        expected = [("large", "iPhone 17 Pro Max", "27.0"), ("standard", "iPhone 14 Pro", "27.0"),
                    ("compact", "iPhone 13 mini", "27.0")]
        for flag in ("--plan", "--check"):
            with patch.object(review_mac, "mac_environment", return_value=self.env), \
                 patch.dict(os.environ, self.env), contextlib.redirect_stdout(io.StringIO()) as output:
                self.assertEqual(review_mac.main(["full", *args, flag]), 0)
            for _, model, version in expected:
                self.assertIn(f"{model} · iOS {version}", output.getvalue())
        self.assert_tester_archive(self.invoke("tags", *args), expected)

    def test_no_compatible_tester_pairs_stops_before_build_or_empty_gallery(self):
        self.env.update(REVIEW_FAKE_RUNTIMES=json.dumps(self.fixture_runtimes("27.0")[:1]), REVIEW_FAKE_SDK="27.0")
        output = io.StringIO()
        with patch.object(review_mac, "ROOT", self.root), patch.dict(os.environ, self.env), \
             patch.object(review_mac, "mac_environment", return_value=self.env), \
             contextlib.redirect_stdout(output), contextlib.redirect_stderr(output):
            self.assertEqual(review_mac.main(["full", "--testers", "--allow-patch-fallback", "--foreground"]), 1)
        self.assertIn("27.0", output.getvalue())
        self.assertNotIn("Missing 01-setup", output.getvalue())
        self.assert_discovery_only()

    def assert_discovery_only(self):
        self.assertFalse(self.runs.exists())
        for call in map(json.loads, self.events.read_text().splitlines()):
            self.assertEqual(call["tool"], "xcrun")
            self.assertIn(call["args"][:2], [["simctl", "list"], ["--sdk", "iphonesimulator"]])

    def test_ios_override_requires_testers_and_one_valid_exact_version(self):
        for args in (["--ios", "27.0"], ["--testers", "--ios", "27.0", "--allow-patch-fallback"],
                     ["--testers", "--ios", "27.x"], ["--testers", "--ios", "../27.0"]):
            with self.subTest(args=args), contextlib.redirect_stderr(io.StringIO()):
                with self.assertRaises(SystemExit) as raised:
                    review_mac.options(args)
                self.assertEqual(raised.exception.code, 2)

    def assert_tester_archive(self, folder, expected):
        calls = [json.loads(line)["args"] for line in self.events.read_text().splitlines()]
        creates = [args[-2:] for args in calls if args[:2] == ["simctl", "create"]]
        self.assertEqual(creates, [["com.apple.CoreSimulator.SimDeviceType." + model.replace(" ", "-"),
                                    "com.apple.CoreSimulator.SimRuntime.iOS-" + version.replace(".", "-")]
                                   for _, model, version in expected])
        self.assertEqual(sum(args[:2] == ["simctl", "delete"] for args in calls), len(expected))
        self.assertTrue((folder / "complete").exists())
        with zipfile.ZipFile(folder / "PokeDen-UI-Review.zip") as archive:
            self.assertEqual(json.loads(archive.read("summary.json"))["captures"], len(expected) * len(screens("tags")))
            for size, model, version in expected:
                row = json.loads(archive.read(f"{size}/dark/35-print-order.json"))
                self.assertEqual((row["model"], row["os"]), (model, version))

    def test_missing_tester_versions_keep_successful_phone_as_partial_review(self):
        self.env.update(REVIEW_FAKE_RUNTIMES=json.dumps(self.fixture_runtimes("27.2")), REVIEW_FAKE_SDK="27.2")
        folder = self.invoke("tags", "--testers", expected_status=1)
        self.assertFalse((folder / "complete").exists())
        self.assertEqual(json.loads((folder / "gallery/summary.json").read_text())["captures"], len(screens("tags")))
        folder = self.invoke("tags", "--testers", "--device", "standard", "--allow-patch-fallback")
        row = json.loads((folder / "gallery/standard/dark/35-print-order.json").read_text())
        self.assertEqual((row["model"], row["os"]), ("iPhone 14 Pro", "27.2"))

    def test_focused_run_reuses_only_the_build_cache_and_keeps_raw_logs_out_of_zip(self):
        (self.root / "NativeTests.log").write_text("unrelated")
        old_cache = self.cache / "ScannerUITestBuild"
        old_cache.write_text("previous build")
        first = self.invoke("tags")
        cache, = (self.home / "Library/Caches/PokeDen").glob("*/SimulatorReview")
        self.assertFalse(cache.is_relative_to(self.root))
        entitlements = cache / "ScannerSimulatorTests.entitlements"
        stamp = entitlements.stat().st_mtime_ns
        second = self.invoke("tags")
        self.assertEqual(stamp, entitlements.stat().st_mtime_ns)
        self.assertTrue((first / "complete").is_file())
        self.assertTrue((second / "complete").is_file())
        self.assertEqual((self.root / "NativeTests.log").read_text(), "unrelated")
        self.assertEqual(old_cache.read_text(), "previous build")
        self.assertTrue((second / "logs/standard.log").is_file())
        summary = json.loads((second / "gallery/summary.json").read_text())
        self.assertEqual((summary["captures"], summary["compared"], summary["audited"]), (len(screens("tags")), len(screens("tags")), False))
        with zipfile.ZipFile(second / "PokeDen-UI-Review.zip") as archive:
            names = archive.namelist()
            self.assertIn("index.html", names)
            self.assertIn("standard/dark/35-print-order.png", names)
            self.assertFalse(any("log" in name or "xcresult" in name for name in names))
            self.assertIn(b"diagnostics/summary.txt", archive.read("index.html"))
            report = json.loads(archive.read("diagnostics/report.json"))
            self.assertEqual((report["status"], report["settings"]["scope"]), ("passed", "tags"))
            self.assertEqual(report["rows"][0]["missing"], [])
            self.assertEqual(report["phones"]["standard"]["model"], "iPhone 16 Pro")
            self.assertIn(b"Reviewing standard in dark mode", archive.read("diagnostics/standard.txt"))
        calls = [json.loads(s) for s in self.events.read_text().splitlines()]
        builds = [c for c in calls if c["tool"] == "xcodebuild"]
        self.assertEqual([c["args"][0] for c in builds], ["build-for-testing", "test-without-building"] * 2)
        for call in builds:
            args = call["args"]
            self.assertEqual(args[args.index("-derivedDataPath") + 1], str(cache / "ScannerUITestBuild"))
            self.assertIn("POKEDEN_FEEDBACK_HOST=", args)
            self.assertEqual(call["skipAudits"], "1")
            self.assertEqual([a for a in args if a.startswith("-only-testing:")],
                             ["-only-testing:" + target for target in review_targets("tags")])
        self.assertEqual([c["args"][-1] for c in calls if c["args"][:2] == ["simctl", "ui"]], ["dark"] * 2)
        self.assertEqual(sum(c["args"][:2] == ["simctl", "delete"] for c in calls), 2)

    def test_failed_build_keeps_the_error_visible_instead_of_listing_every_missing_screen(self):
        self.env["SCANNER_FAIL_ACTION"] = "build-for-testing"
        with contextlib.redirect_stdout(io.StringIO()) as out, contextlib.redirect_stderr(io.StringIO()) as err:
            result = review_mac.review(self.root, review_mac.options(["quick"]), self.env, screens("quick"))
        self.assertEqual(result, 1)
        self.assertIn("Building UI tests failed", out.getvalue())
        self.assertIn("0/150 screenshots", out.getvalue())
        self.assertNotIn("Missing 01-setup", out.getvalue())
        self.assertNotIn("Settings → Components", err.getvalue())
        folder, = self.runs.iterdir()
        self.assertFalse((folder / "complete").exists())
        with zipfile.ZipFile(folder / "PokeDen-UI-Review.zip") as archive:
            report = json.loads(archive.read("diagnostics/report.json"))
            self.assertEqual((report["status"], report["captures"]), ("failed", 0))
            self.assertEqual(report["phones"]["standard"]["exit_code"], 19)
            self.assertEqual(report["totals"].get("failed", 0), 0)
            summary = archive.read("diagnostics/summary.txt")
            self.assertIn(b"DeviceMetricReports.swiftdeps", summary)
            self.assertIn(b"Operation not permitted", summary)
            self.assertNotIn(b"private-builder", summary)

    def test_single_card_recognition_is_distinct_from_a_successful_photo_replay(self):
        self.env["REVIEW_FAKE_SCREENS"] = " ".join(screens("photo"))
        for ran, status in ((True, "passed"), (False, "skipped")):
            with self.subTest(ran=ran):
                self.binder_check.reset_mock()
                self.binder_check.return_value = ran
                folder = self.invoke("photo")
                self.binder_check.assert_called_once_with(self.root)
                summary = json.loads((folder / "gallery/summary.json").read_text())
                self.assertEqual(summary["recognition"], status)
                self.assertEqual(summary["captures"], len(screens("photo")))
                self.assertTrue((folder / "gallery/standard/dark/160-retake-match.png").is_file())

    def test_recognition_failure_keeps_screenshots_but_rejects_the_baseline(self):
        self.env["REVIEW_FAKE_SCREENS"] = " ".join(screens("binder"))
        self.binder_check.side_effect = ValueError("wrong pocket")
        folder = self.invoke("binder", expected_status=1)
        self.binder_check.assert_called_once_with(self.root)
        summary = json.loads((folder / "gallery/summary.json").read_text())
        self.assertEqual(summary["captures"], 2)
        self.assertIn("Binder photo recognition", str(summary["warnings"]))
        self.assertEqual(summary["recognition"], "failed")
        self.assertFalse((folder / "complete").exists())

    def test_partial_audited_gallery_survives_failed_tests_and_cannot_become_a_baseline(self):
        self.env.update(SCANNER_FAIL_ACTION="test-without-building", REVIEW_FAKE_SCREENS="14-binder-page",
                        TEST_RUNNER_POKEDEN_REVIEW_SKIP_AUDITS="1")
        folder = self.invoke("binder", "--appearance", "both", "--audit", expected_status=1)
        summary = json.loads((folder / "gallery/summary.json").read_text())
        self.assertTrue(summary["audited"])
        self.assertEqual(summary["captures"], 2)
        self.assertIn("15-binder-next", str(summary["warnings"]))
        self.assertIn("exit 19", str(summary["warnings"]))
        self.assertFalse((folder / "complete").exists())
        self.assertTrue((folder / "PokeDen-UI-Review.zip").is_file())
        for call in map(json.loads, self.events.read_text().splitlines()):
            if call["tool"] == "xcodebuild":
                self.assertIsNone(call["skipAudits"])

    def test_concurrent_review_cannot_modify_cache(self):
        with (self.cache / "review.lock").open("a") as lock, patch.object(review_mac, "ROOT", self.root), \
             patch.object(review_mac, "mac_environment", return_value=self.env), contextlib.redirect_stdout(io.StringIO()):
            fcntl.flock(lock, fcntl.LOCK_EX)
            with self.assertRaisesRegex(RuntimeError, "Another local review"):
                review_mac.main(["scanner"])
        self.assertFalse(self.events.exists())

    def test_skip_verbose_diagnostics_only_on_supported_local_test_actions(self):
        version = subprocess.CompletedProcess([], 0, "Xcode 27.0\n")
        help_text = subprocess.CompletedProcess([], 0, b"-collect-test-diagnostics on-failure|never")
        with patch.object(sys, "platform", "darwin"), patch.dict(os.environ, SCANNER_REVIEW_DIAGNOSTICS="0"), \
             patch("subprocess.run", side_effect=[version, help_text, version,
                                                   subprocess.CompletedProcess([], 0, b""), version]):
            os.environ.pop("SCANNER_UI_IDLE_TIMEOUT_SECONDS", None)
            local = review_mac.mac_environment()
            self.assertEqual(local["SCANNER_SKIP_VERBOSE_DIAGNOSTICS"], "1")
            self.assertGreater(int(local["SCANNER_UI_IDLE_TIMEOUT_SECONDS"]), 600)
            os.environ["SCANNER_UI_IDLE_TIMEOUT_SECONDS"] = "210"
            older = review_mac.mac_environment()
            self.assertNotIn("SCANNER_SKIP_VERBOSE_DIAGNOSTICS", older)
            self.assertEqual(older["SCANNER_UI_IDLE_TIMEOUT_SECONDS"], "210")
            os.environ["SCANNER_REVIEW_DIAGNOSTICS"] = "1"
            self.assertNotIn("SCANNER_SKIP_VERBOSE_DIAGNOSTICS", review_mac.mac_environment())
        self.env["SCANNER_SKIP_VERBOSE_DIAGNOSTICS"] = "1"
        self.invoke("tags")
        calls = [json.loads(line) for line in self.events.read_text().splitlines()]
        build, test = [c["args"] for c in calls if c["tool"] == "xcodebuild"]
        self.assertNotIn("-collect-test-diagnostics", build)
        self.assertEqual(test[test.index("-collect-test-diagnostics") + 1], "never")
