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
from ui_review_capture import review_targets, screens


class MacReviewTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="PokeDen reviews ")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        for directory in ("scripts", "UITests", "bin"):
            (self.root / directory).mkdir()
        self.cache = self.root / ".build/SimulatorReview"
        self.cache.mkdir(parents=True)
        self.runs = self.root / "ReviewGallery"
        for filename in ["prepare_ui_simulator.py", "process_budget.py", "ui_review_capture.py",
                         "review_mac.py", "ui_review_gallery.py", "run_ios_tests.sh"]:
            shutil.copyfile(Path(__file__).parent / filename, self.root / "scripts" / filename)
        for suite in ("ReviewSellerUITests.swift", "ReviewWorkflowUITests.swift"):
            shutil.copyfile(review_mac.ROOT / "UITests" / suite, self.root / "UITests" / suite)
        shutil.copy(review_mac.ROOT / "review.command", self.root)
        for name in ["xcrun", "xcodebuild"]:
            executable = self.root / "bin" / name
            executable.write_text("#!" + sys.executable + "\n" + FAKE_TOOL)
            executable.chmod(0o755)
        self.events = self.root / "events"
        image = self.root / "test.png"
        Image.new("RGB", (4, 5), "green").save(image)
        self.env = dict(os.environ, PATH=str(self.root / "bin") + os.pathsep + os.environ["PATH"],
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
        self.assertIn("6 screenshots", result.stdout)
        self.assertIn("35-print-order", result.stdout)
        self.assertFalse(self.events.exists())
        self.assertFalse(self.runs.exists())

    def test_focused_run_reuses_only_the_build_cache_and_keeps_logs_out_of_zip(self):
        (self.root / "NativeTests.log").write_text("unrelated")
        first = self.invoke("tags")
        entitlements = self.cache / "ScannerSimulatorTests.entitlements"
        stamp = entitlements.stat().st_mtime_ns
        second = self.invoke("tags")
        self.assertEqual(stamp, entitlements.stat().st_mtime_ns)
        self.assertTrue((first / "complete").is_file())
        self.assertTrue((second / "complete").is_file())
        self.assertEqual((self.root / "NativeTests.log").read_text(), "unrelated")
        self.assertTrue((second / "logs/standard.log").is_file())
        summary = json.loads((second / "gallery/summary.json").read_text())
        self.assertEqual((summary["captures"], summary["compared"], summary["audited"]), (6, 6, False))
        with zipfile.ZipFile(second / "PokeDen-UI-Review.zip") as archive:
            names = archive.namelist()
            self.assertIn("index.html", names)
            self.assertIn("standard/dark/35-print-order.png", names)
            self.assertFalse(any("log" in name or "xcresult" in name for name in names))
        calls = [json.loads(s) for s in self.events.read_text().splitlines()]
        builds = [c for c in calls if c["tool"] == "xcodebuild"]
        self.assertEqual([c["args"][0] for c in builds], ["build-for-testing", "test-without-building"] * 2)
        for call in builds:
            args = call["args"]
            self.assertEqual(args[args.index("-derivedDataPath") + 1], str(self.cache / "ScannerUITestBuild"))
            self.assertIn("POKEDEN_FEEDBACK_HOST=", args)
            self.assertEqual(call["skipAudits"], "1")
            self.assertEqual([a for a in args if a.startswith("-only-testing:")],
                             ["-only-testing:" + target for target in review_targets("tags")])
        self.assertEqual([c["args"][-1] for c in calls if c["args"][:2] == ["simctl", "ui"]], ["dark"] * 2)
        self.assertEqual(sum(c["args"][:2] == ["simctl", "delete"] for c in calls), 2)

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
