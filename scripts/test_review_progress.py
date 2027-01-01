"""Replay representative run_ios_tests.sh and XCTest output without Apple tooling."""

import unittest

from review_progress import progress


class ProgressTests(unittest.TestCase):
    def replay(self, runner, details="", finished=False):
        return progress(["large"], ["light", "dark"], {"01-setup", "10-scan-home"},
                        runner.splitlines(), {"large": details}, finished)

    def test_live_heartbeat_and_detailed_evidence_do_not_double_count(self):
        runner = """Starting the large iPhone review.
Building UI tests
Xcode · 15s of 1800s · 1,383 log bytes · 0s since log growth
Reviewing large in light mode
Xcode · 45s of 1500s · 29,333 log bytes · 1s since log growth · 01-setup saved
Xcode · 60s of 1500s · 29,333 log bytes · 16s since log growth · 01-setup saved"""
        details = """PokeDen review 10-scan-home saved
--- Reviewing large in light mode ---
Test Case '-[App.ReviewWorkflowUITests testSetup]' started.
PokeDen review 01-setup saved
PokeDen review 99-unrelated saved
PokeDen review 10-scan-home audit"""
        light, dark = self.replay(runner, details)
        self.assertEqual((light["status"], dark["status"]), ("running", "queued"))
        self.assertEqual((light["elapsed"], light["idle"]), (60, 16))
        self.assertEqual(light["saved"], ["01-setup"])
        self.assertIsNone(light["confirmed"])
        self.assertEqual(light["tests"][0]["status"], "running")
        self.assertEqual(dark["tests"], [])

    def test_appearance_boundaries_failure_with_all_screens_and_partial_export(self):
        runner = """Reviewing large in light mode
::error title=Scanner test runner::Reviewing large in light mode failed after 124s (exit 65). See /tmp/run.log for progress.
Exporting large light attachments
Checking large light screenshots
iPhone · iOS 27.0 · light · 2/2 captures
Setting large appearance to dark
Reviewing large in dark mode
Checking large dark screenshots
Missing or incomplete captures: 10-scan-home
iPhone · iOS 27.0 · dark · 1/2 captures"""
        details = """--- Reviewing large in light mode ---
Test Case '-[App.ReviewSellerUITests testTags]' started.
/private/test/Tags.swift:7: error: -[App.ReviewSellerUITests testTags] : Missing control
Test Case '-[App.ReviewSellerUITests testTags]' failed (5.234 seconds).
--- Reviewing large in dark mode ---
Test Case '-[App.ReviewSellerUITests testTags]' passed (6.001 seconds)."""
        light, dark = self.replay(runner, details, True)
        self.assertEqual((light["status"], dark["status"]), ("failed", "failed"))
        self.assertEqual((light["confirmed"], dark["confirmed"]), (2, 1))
        self.assertEqual(light["elapsed"], 124)
        self.assertEqual(light["tests"], [dict(name="ReviewSellerUITests.testTags", status="failed",
                                               duration=5.234, error="Tags.swift:7 · Missing control")])
        self.assertEqual(dark["tests"][0]["status"], "passed")
        self.assertEqual(dark["missing"], ["10-scan-home"])

    def test_wait_for_results_and_preserve_original_timeout_after_export_failure(self):
        runner = """Reviewing large in light mode
Xcode · 900s of 1500s · 182,549 log bytes · 584s since log growth · Test Suite"""
        details = """--- Reviewing large in light mode ---
PokeDen review 01-setup saved
Test Suite 'Selected tests' failed at 12:00:07."""
        light, _ = self.replay(runner, details)
        self.assertIn("waiting for Xcode", light["stage"])
        self.assertEqual(light["status"], "running")
        runner += """
Command made no log progress for 600 seconds: xcodebuild
::error title=Scanner test runner::Reviewing large in light mode timed out after 916s (exit 124).
Exporting large light attachments
Error: Failed to create a new result bundle reader, underlying error: Info.plist does not exist
::error title=Scanner test runner::Exporting large light attachments failed after 0s (exit 64).
Reviewing large in dark mode"""
        light, dark = self.replay(runner, details)
        self.assertEqual((light["status"], dark["status"]), ("timeout", "running"))
        self.assertEqual((light["idle"], light["elapsed"]), (600, 916))
        self.assertEqual(light["confirmed"], 0)
        self.assertEqual(light["saved"], ["01-setup"])
        self.assertEqual(light["missing"], ["01-setup", "10-scan-home"])
        self.assertIsNone(dark["confirmed"])
        self.assertIn("Info.plist", " ".join(light["errors"]))
        self.assertIn("exit 124", " ".join(light["errors"]))
        self.assertIn("exit 64", " ".join(light["errors"]))

    def test_success_interruption_and_unavailable_are_distinct(self):
        lines = ["Reviewing large in light mode", "iPhone · iOS 27.0 · light · 1/1 captures",
                 "Reviewing large in dark mode"]
        log = "--- Reviewing large in dark mode ---\nTest Case '-[App.ReviewSellerUITests testTags]' started."
        rows = progress(["large", "compact", "standard"], ["light", "dark"], ["01-setup"],
                        lines, {"large": log}, True, {"compact"})
        self.assertEqual([row["status"] for row in rows], ["passed", "interrupted"] + ["skipped"] * 4)
        self.assertEqual(rows[1]["tests"][0]["status"], "interrupted")
        self.assertIn("unavailable", rows[2]["stage"])

    def test_failed_build_skips_remaining_appearances_for_one_device(self):
        lines = ["Starting the large iPhone review.", "Building UI tests",
                 "::error title=Scanner test runner::Building UI tests failed after 1s (exit 65).",
                 "Starting the compact iPhone review."]
        rows = progress(["large", "compact"], ["light", "dark"], ["01-setup"], lines, {}, False)
        self.assertEqual([row["status"] for row in rows], ["failed", "skipped", "running", "queued"])
