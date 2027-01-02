"""Replay representative run_ios_tests.sh and XCTest output without Apple tooling."""

import unittest

from review_progress import build_errors, progress


class ProgressTests(unittest.TestCase):
    def replay(self, runner, details="", finished=False):
        return progress(["large"], ["light", "dark"], {"01-setup", "10-scan-home"},
                        runner.splitlines(), {"large": details}, finished)

    def test_retry_tracks_only_requested_appearances_and_their_own_screens(self):
        expected = {"06-download-size", "124-bulk-tag", "125-print-from-list"}
        plan = {"compact": {"dark": ["124-bulk-tag", "125-print-from-list"]},
                "large": {"light": ["06-download-size"]}}
        lines = """[compact] Starting the compact iPhone review.
[compact] Building UI tests
[large] Starting the large iPhone review.
[compact] Reviewing compact in dark mode
[large] Reviewing large in light mode
[compact] Xcode · 15s of 1500s · 12,345 log bytes · 0s since log growth · 06-download-size saved
[compact] Checkpoint dark · 1/2 captures
[large] iPhone · iOS 27.0 · light · 1/1 captures
[large] Device finished (exit 0).""".splitlines()
        logs = {"compact": """--- Reviewing compact in light mode ---
PokeDen review 125-print-from-list saved
--- Reviewing compact in dark mode ---
PokeDen review 124-bulk-tag saved
PokeDen review 06-download-size saved"""}
        devices, appearances = ["compact", "standard", "large"], ["light", "dark"]
        compact, large = progress(devices, appearances, expected, lines, logs, False, expected_by_row=plan)
        self.assertEqual((compact["device"], compact["appearance"]), ("compact", "dark"))
        self.assertEqual(compact["expected"], plan["compact"]["dark"])
        self.assertEqual(compact["saved"], ["124-bulk-tag"])
        self.assertEqual((compact["status"], compact["confirmed"]), ("running", 1))
        self.assertTrue(compact["checkpoint"])
        self.assertEqual((large["device"], large["appearance"]), ("large", "light"))
        self.assertEqual(large["expected"], ["06-download-size"])
        self.assertEqual(large["status"], "passed")
        lines.extend(["[compact] Missing or incomplete captures: 125-print-from-list, 06-download-size",
                      "[compact] iPhone · iOS 27.0 · dark · 1/2 captures"])
        compact, large = progress(devices, appearances, expected, lines, logs, True, expected_by_row=plan)
        self.assertEqual((compact["status"], large["status"]), ("failed", "passed"))
        self.assertEqual(compact["missing"], ["125-print-from-list"])

    def test_retry_export_failure_scopes_missing_screens_to_one_appearance(self):
        plan = {"large": {"light": ["01-setup"], "dark": ["10-scan-home"]}}
        lines = ["Reviewing large in light mode", "iPhone · iOS 27.0 · light · 1/1 captures",
                 "Reviewing large in dark mode",
                 "::error title=Scanner test runner::Exporting large dark attachments failed after 0s (exit 64)."]
        light, dark = progress(["large"], ["light", "dark"], {"01-setup", "10-scan-home"},
                               lines, {}, True, expected_by_row=plan)
        self.assertEqual((light["status"], dark["status"]), ("passed", "failed"))
        self.assertEqual(dark["missing"], ["10-scan-home"])

    def test_three_digit_steps_and_extended_suites_keep_their_identity(self):
        details = """--- Reviewing large in light mode ---
Test Case '-[App.ReviewExplorerUITests testResearchHistory]' passed (3.456 seconds).
Test Case '-[App.ReviewShowUITests testManualInventoryCheck]' started.
PokeDen review 158-count-remaining saved"""
        row, = progress(["large"], ["light"], {"158-count-remaining"},
                        ["Reviewing large in light mode"], {"large": details}, False)
        self.assertNotIn("expected", row)
        self.assertEqual(row["saved"], ["158-count-remaining"])
        self.assertEqual([test["name"] for test in row["tests"]], [
            "ReviewExplorerUITests.testResearchHistory", "ReviewShowUITests.testManualInventoryCheck"])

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

    def test_archived_build_failure_shows_only_this_phones_first_distinct_diagnostics(self):
        lines = """[large] Starting the large iPhone review.
[compact] Starting the compact iPhone review.
[compact] Building UI tests
[compact] ::error title=Scanner test runner::Building UI tests failed after 9s (exit 65). See logs/compact.log for progress.
[compact] Dedicated UI simulator shutdown completed.
[compact] Device finished (exit 65).""".splitlines()
        details = """SwiftCompile normal arm64 /Users/test/Scanner App/Setup.swift
ld: warning: duplicate libraries
/Users/test/Scanner App/Setup.swift:21:13: \x1b[31merror:\x1b[0m cannot find 'profile' in scope
    let account = profile
/Users/test/Scanner App/Setup.swift:21:13: error: cannot find 'profile' in scope
error: missing input
ld: framework 'MissingKit' not found
clang: error: linker command failed with exit code 1
** TEST BUILD FAILED **"""
        rows = progress(["large", "compact"], ["dark"], ["01-setup"], lines,
                        {"large": "error: wrong phone", "compact": details}, True)
        self.assertEqual(rows[0]["errors"], [])
        self.assertEqual(rows[1]["errors"], ["Building UI tests failed after 9s (exit 65).",
                                           "Setup.swift:21:13: error: cannot find 'profile' in scope",
                                           "error: missing input", "ld: framework 'MissingKit' not found"])

    def test_build_diagnostics_bound_messages_skip_xctest_and_fall_back_to_the_failing_command(self):
        path = "/Users/test/Documents/" + "nested/" * 45 + "DeviceMetricReports.swiftdeps"
        denied = f"<unknown>:0: error: error opening '{path}' for output: {path}: Operation not permitted"
        self.assertEqual(build_errors([denied]), [
            "<unknown>:0: error: error opening 'DeviceMetricReports.swiftdeps' for output: Operation not permitted"])
        command = "Command CodeSign failed with a nonzero exit code"
        self.assertEqual(build_errors([command, "--- Reviewing large in dark mode ---", "error: assertion"]), [command])
        reason = "xcodebuild: error: no matching destination"
        self.assertEqual(build_errors([command, reason]), [reason])
        self.assertEqual(len(build_errors(["fatal error: " + "x" * 800])[0]), 400)

    def test_interleaved_phases_captures_timeout_and_device_exit_are_isolated(self):
        lines = """[large] Starting the large iPhone review.
[compact] Starting the compact iPhone review.
[large] Reviewing large in light mode
[compact] Building UI tests
[large] Xcode · 75s of 1500s · 1,233 log bytes · 6s since log growth · 01-setup saved
[compact] Xcode · 30s of 1800s · 12,345 log bytes · 0s since log growth
[large] Checking large light screenshots
[large] iPhone · iOS 27.0 · light · 1/1 captures
[compact] Reviewing compact in light mode
[large] Reviewing large in dark mode
[compact] ::error title=Scanner test runner::Reviewing compact in light mode timed out after 122s (exit 124).
[large] Xcode · 45s of 1500s · 2,323 log bytes · 17s since log growth
[compact] ::error title=Scanner test runner::Exporting compact light attachments failed after 0s (exit 64).
[compact] Device finished (exit 124).""".splitlines()
        rows = progress(["large", "compact", "standard"], ["light", "dark"], ["01-setup"], lines, {}, False)
        self.assertEqual([r["status"] for r in rows], ["passed", "running", "timeout", "skipped", "queued", "queued"])
        self.assertEqual([r["elapsed"] for r in rows], [75, 45, 122, 0, 0, 0])
        self.assertEqual(rows[1]["idle"], 17)
        self.assertEqual(rows[1]["errors"], [])
        self.assertEqual(len(rows[2]["errors"]), 2)
        self.assertEqual(rows[2]["missing"], ["01-setup"])
        self.assertEqual(rows[0]["saved"], ["01-setup"])

    def test_checkpoints_publish_images_without_completing_or_inventing_missing_screens(self):
        runner = """[large] Reviewing large in light mode
[large] Checkpoint light · 1/2 captures
[large] Paused after checkpoint"""
        details = """--- Reviewing large in light mode ---
PokeDen review 01-setup saved
Test Suite 'Selected tests' passed at 12:00:07."""
        light, dark = self.replay(runner, details)
        self.assertEqual((light["status"], light["confirmed"], light["missing"]), ("running", 1, []))
        self.assertIsNone(dark["confirmed"])
        self.assertEqual(self.replay(runner, details, True)[0]["status"], "interrupted")
        runner += """
[large] Resuming at checkpoint
[large] Checkpoint dark · 0/2 captures
[large] Checkpoint light · 2/2 captures"""
        self.assertEqual(self.replay(runner)[0]["status"], "running")
        runner += """
[large] Checking large light screenshots
[large] iPhone · iOS 27.0 · light · 2/2 captures
[large] Reviewing large in dark mode"""
        light, dark = self.replay(runner)
        self.assertEqual((light["status"], dark["status"]), ("passed", "running"))
        self.assertNotIn("checkpoint", light)

    def test_unexpected_exit_and_global_stop_close_each_running_phone(self):
        lines = ["[large] Starting the large iPhone review.", "[standard] Starting the standard iPhone review.",
                 "[large] Device finished (exit 1).", "[compact] Reviewing compact in light mode",
                 "Review stopped."]
        rows = progress(["large", "standard", "compact"], ["light", "dark"], ["01-setup"], lines, {}, False)
        self.assertEqual([r["status"] for r in rows],
                         ["failed", "skipped", "interrupted", "skipped", "interrupted", "skipped"])
        self.assertEqual(rows[0]["errors"], ["Device finished (exit 1)."])

    def test_extra_phone_heartbeat_carries_time_across_checkpoints(self):
        light, _ = self.replay("""[large] Reviewing large in light mode
[large] Checkpoint light · 1/2 captures
[large] Testing CardShowScannerUITests/ReviewWorkflowUITests/testNext · 31s used
[large] Xcode · 15s of 1469s · 12,345 log bytes · 0s since log growth""")
        self.assertEqual(light["elapsed"], 46)
        self.assertEqual(light["confirmed"], 1)
        self.assertEqual(light["stage"], "ReviewWorkflowUITests.testNext")
