"""Exercise real launch, lock inheritance and shutdown against a fake Apple toolchain."""

import contextlib
import fcntl
from http.client import HTTPConnection
import json
import os
from pathlib import Path
import select
import shutil
import subprocess
import sys
import time
import unittest
from unittest.mock import patch
import zipfile

import review_server
import review_mac
import test_review_mac
from ui_review_capture import screens


# Use a separate parent so losing its session, pipes and lock descriptor is real.
# Noninteractive shells can leave SIGINT ignored in their children.
LAUNCH = """
import signal, sys
import review_background, review_mac
signal.signal(signal.SIGINT, signal.SIG_IGN)
sys.platform = "darwin"
review_background.show_dashboard = lambda root, no_open: print("Viewer requested")
sys.exit(review_mac.main())
"""


class BackgroundReviewTests(unittest.TestCase):
    def setUp(self):
        fixture = test_review_mac.MacReviewTests()
        self.addCleanup(fixture.doCleanups)
        fixture.setUp()
        self.root = fixture.root.resolve()
        self.env = dict(fixture.env, SCANNER_TEST_TIMEOUT_SECONDS="12")
        self.events = fixture.events
        scripts = self.root / "scripts"
        for name in ("review_background.py", "review_progress.py", "review_server.py"):
            shutil.copyfile(Path(__file__).parent / name, scripts / name)
        # Only the temporary checkout bypasses Xcode discovery in the detached worker.
        with (scripts / "review_mac.py").open("a") as stub:
            stub.write("""
def mac_environment():
    assert os.getsid(0) == os.getpid()
    assert os.path.samefile(0, os.devnull)
    print("Worker stderr", file=sys.stderr)
    return os.environ.copy()
""")
        self.addCleanup(self.stop_if_needed)

    def launch(self, *args, expected=0):
        result = subprocess.run([sys.executable, "-c", LAUNCH, *args], cwd=self.root / "scripts",
                                env=self.env, text=True, capture_output=True, timeout=8)
        self.assertEqual(result.returncode, expected, result.stderr)
        return result

    def wait_for(self, predicate):
        deadline = time.monotonic() + 15
        while not predicate():
            if time.monotonic() >= deadline:
                self.fail("Timed out waiting for the detached review")
            time.sleep(.05)

    def stop_if_needed(self):
        if review_server.active(self.root):
            (review_server.latest(self.root) / "stop").touch()
            self.wait_for(lambda: not review_server.active(self.root))

    def test_success_after_parent_exit_routes_both_streams_to_the_run(self):
        parent = self.launch("tags", "--appearance", "both")
        folder = review_server.latest(self.root)
        self.assertIn("Viewer requested", parent.stdout)
        self.assertIn(str(folder / "logs/review.log"), parent.stdout)
        self.assertNotIn("Starting the standard", parent.stdout)
        self.assertNotIn("Worker stderr", parent.stderr)
        self.wait_for(lambda: not review_server.active(self.root))
        log = (folder / "logs/review.log").read_text()
        self.assertIn("Worker stderr", log)
        self.assertIn("Starting the standard", log)
        self.assertIn("Controlled build/test output", (folder / "logs/standard.log").read_text())
        state = review_server.snapshot(self.root)
        self.assertEqual((state["status"], state["exit_code"]), ("passed", 0), log)
        self.assertEqual([row["confirmed"] for row in state["rows"]], [len(screens("tags"))] * 2)
        self.assertTrue(state["archive"] and state["gallery"])

    def test_dashboard_starts_only_the_picked_pair_and_reopens_picker_after_completion(self):
        self.env.update(REVIEW_FAKE_RUNTIMES=json.dumps(
            test_review_mac.MacReviewTests().fixture_runtimes("27.0")), REVIEW_FAKE_SDK="27.0")
        selected = "iPhone 13 mini@26.2"
        with patch.dict(os.environ, self.env):
            inventory = review_server.list_phones(self.root, "")
            self.assertIn(selected, inventory["phones"]["compact"])
            review_server.start_review(self.root, "", "tags", [selected], False)
        self.wait_for(lambda: not review_server.active(self.root))
        status = review_server.snapshot(self.root)
        folder = review_server.latest(self.root)
        self.assertEqual(status["status"], "passed", (folder / "logs/review.log").read_text())
        self.assertEqual(status["devices"], {"compact": "iPhone 13 mini · iOS 26.2"})
        self.assertEqual(status["launcher"]["run"], folder.name)
        self.assertEqual(status["rows"][0]["confirmed"], len(screens("tags")))
        with self.assertRaises(RuntimeError):
            review_server.start_review(self.root, "", "tags", [selected], False)

    def test_retry_rebuilds_before_running_only_each_phones_failed_appearances_and_preserves_source(self):
        original = review_mac.new_directory(self.root, review_mac.options(["full"]))
        logs = original / "logs"
        (self.root / review_server.CACHE / "latest").write_text(original.name)
        (logs / "run.json").write_text(json.dumps(dict(
            scope="full", started=time.time() - 100, finished=time.time(), status="failed", max_parallel=1,
            devices=["compact", "standard", "large"], appearances=["light", "dark"], audit=True,
            expected=sorted(screens("full")))))
        (logs / "review.log").write_text("Binder screenshots use the vintage replay.\n"
            "[compact] Dedicated UI simulator: iPhone 13 mini · iOS 27.0\n"
            "[standard] Dedicated UI simulator: iPhone 14 Pro · iOS 27.0\n"
            "[large] Dedicated UI simulator: iPhone 17 Pro Max · iOS 27.0\n")
        (logs / "compact.log").write_text(
            "--- Reviewing compact in light mode ---\n"
            "Test Case '-[CardShowScannerUITests.ReviewSellerUITests testBulkTag]' failed (2 seconds).\n"
            "--- Reviewing compact in dark mode ---\n"
            "Test Case '-[CardShowScannerUITests.ReviewExplorerUITests testDownloadSize]' failed (1 second).\n"
            "Test Case '-[CardShowScannerUITests.ReviewSellerUITests testBulkTag]' passed (2 seconds).\n")
        (logs / "standard.log").write_text(
            "--- Reviewing standard in dark mode ---\n"
            "Test Case '-[CardShowScannerUITests.ReviewExplorerUITests testUnavailableDownloadSize]' failed (1 second).\n")
        (logs / "large.log").write_text(
            "--- Reviewing large in light mode ---\n"
            "Test Case '-[CardShowScannerUITests.ReviewSellerUITests testBulkTag]' passed (2 seconds).\n")
        before = {p: p.read_bytes() for p in logs.iterdir()}
        self.env.update(REVIEW_FAKE_RUNTIMES=json.dumps(
            test_review_mac.MacReviewTests().fixture_runtimes("27.0")), REVIEW_FAKE_SDK="27.0",
            REVIEW_FAKE_SCREENS="06-download-size 07-download-unknown 124-bulk-tag")
        self.assertEqual(review_server.snapshot(self.root)["launcher"]["retry_count"], 3)
        with patch.dict(os.environ, self.env):
            review_server.launch_review(self.root, original.name, ["--retry-failed", "--no-open"])
        self.wait_for(lambda: not review_server.active(self.root))
        retry = review_server.latest(self.root)
        status = review_server.snapshot(self.root)
        self.assertEqual(status["status"], "passed", (retry / "logs/review.log").read_text())
        self.assertEqual(status["retry_of"], original.name)
        self.assertEqual(status["binder_page"], "vintage")
        self.assertEqual(status["phones"], {"compact": "iPhone 13 mini@27.0", "standard": "iPhone 14 Pro@27.0"})
        self.assertEqual(status["max_parallel"], 1)
        self.assertNotIn("retry_count", status["launcher"])
        self.assertEqual([(r["device"], r["appearance"], r["confirmed"]) for r in status["rows"]],
                         [("compact", "light", 1), ("compact", "dark", 1), ("standard", "dark", 1)])
        self.assertEqual(json.loads((retry / "gallery/summary.json").read_text())["captures"], 3)
        with zipfile.ZipFile(retry / "PokeDen-UI-Review.zip") as archive:
            report = json.loads(archive.read("diagnostics/report.json"))
            self.assertEqual(report["settings"]["retry_of"], original.name)
            self.assertEqual([(r["device"], r["appearance"], t["name"], t["missing"])
                              for r in report["rows"] for t in r["tests"]],
                             [("compact", "light", "ReviewSellerUITests.testBulkTag", []),
                              ("compact", "dark", "ReviewExplorerUITests.testDownloadSize", []),
                              ("standard", "dark", "ReviewExplorerUITests.testUnavailableDownloadSize", [])])
        self.assertEqual({p: p.read_bytes() for p in logs.iterdir()}, before)
        self.assertNotEqual(retry, original)
        calls = [json.loads(s) for s in self.events.read_text().splitlines()]
        steps = [c for c in calls if c["tool"] == "xcodebuild"]
        self.assertEqual([c["args"][0] for c in steps],
                         ["build-for-testing", "test-without-building", "test-without-building",
                          "build-for-testing", "test-without-building"])
        self.assertEqual([[a.split("/")[-1] for a in c["args"] if a.startswith("-only-testing:")]
                          for c in steps if c["args"][0] == "test-without-building"],
                         [["testBulkTag"], ["testDownloadSize"], ["testUnavailableDownloadSize"]])
        self.assertTrue(all(c["skipAudits"] is None for c in steps))

    def test_failed_retry_build_keeps_the_selection_until_it_can_be_tested(self):
        self.env.update(REVIEW_FAKE_RUNTIMES=json.dumps(
            test_review_mac.MacReviewTests().fixture_runtimes("27.0")), REVIEW_FAKE_SDK="27.0",
            SCANNER_FAIL_ACTION="build-for-testing")
        self.launch("tags", "--phone", "iPhone 13 mini@27.0")
        self.wait_for(lambda: not review_server.active(self.root))
        self.assertNotIn("retry_count", review_server.snapshot(self.root)["launcher"])
        with (review_server.latest(self.root) / "logs/compact.log").open("a") as log:
            log.write("--- Reviewing compact in dark mode ---\n"
                      "Test Case '-[CardShowScannerUITests.ReviewSellerUITests testBulkTag]' failed (2 seconds).\n")
        self.launch("--retry-failed")
        self.wait_for(lambda: not review_server.active(self.root))
        status = review_server.snapshot(self.root)
        self.assertEqual(status["status"], "failed")
        self.assertEqual(status["launcher"]["retry_count"], 1)
        self.assertEqual([c["args"][0] for c in map(json.loads, self.events.read_text().splitlines())
                          if c["tool"] == "xcodebuild"], ["build-for-testing", "build-for-testing"])
        self.env.pop("SCANNER_FAIL_ACTION")
        self.launch("--retry-failed")
        self.wait_for(lambda: not review_server.active(self.root))
        status = review_server.snapshot(self.root)
        self.assertEqual(status["status"], "passed", status["tail"])
        self.assertEqual(status["rows"][0]["confirmed"], 1)
        self.assertNotIn("retry_count", status["launcher"])

    def test_detached_dashboard_launches_quick_mini_after_releasing_port_pipe(self):
        # Exercise the actual server after its startup handshake. Make the
        # Python 3.14 argparse terminal probe run on older CI interpreters too.
        server = """
import os, sys, review_mac, review_server
original = review_mac.options
def probe(argv):
    os.isatty(sys.stdout.fileno())
    return original(argv)
review_mac.options = probe
review_server.serve(review_server.ROOT, port=0)
"""
        self.env.update(REVIEW_FAKE_RUNTIMES=json.dumps(
            test_review_mac.MacReviewTests().fixture_runtimes("27.0")), REVIEW_FAKE_SDK="27.0",
            REVIEW_FAKE_SCREENS=" ".join(screens("quick")))
        # The temporary checkout contains no photo fixtures. Use the regular saved replay.
        with (self.root / "scripts/check_binder_photos.py").open("a") as stub:
            stub.write("\ndef review_check(root): return False\n")
        with subprocess.Popen([sys.executable, "-u", "-c", server], cwd=self.root / "scripts",
                              env=self.env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              start_new_session=True) as viewer:
            try:
                self.assertTrue(select.select([viewer.stdout], [], [], 8)[0])
                port = int(viewer.stdout.readline())
                self.assertTrue(select.select([viewer.stdout], [], [], 3)[0], "Launcher pipe still open")
                self.assertEqual(viewer.stdout.read(1), b"")
                with contextlib.closing(HTTPConnection("127.0.0.1", port, timeout=8)) as client:
                    client.request("GET", "/api/status")
                    launcher = json.loads(client.getresponse().read())["launcher"]
                    payload = dict(run=launcher["run"], scope="quick", phones=["iPhone 13 mini@27.0"], parallel=False)
                    client.request("POST", "/api/start", json.dumps(payload), headers={
                        "Origin": f"http://127.0.0.1:{port}", "X-Review-Token": launcher["token"],
                        "Content-Type": "application/json"})
                    response = client.getresponse()
                    self.assertEqual(response.status, 202, response.read())
                self.wait_for(lambda: not review_server.active(self.root))
                status = review_server.snapshot(self.root)
                self.assertEqual(status["status"], "passed", status["tail"])
                self.assertEqual(status["devices"], {"compact": "iPhone 13 mini · iOS 27.0"})
                self.assertEqual(status["rows"][0]["confirmed"], 150)
            finally:
                viewer.terminate()

    def test_lock_survives_parent_then_stop_interrupts_and_cleans_up(self):
        self.env["SCANNER_HANG_ACTION"] = "test-without-building"
        self.launch("tags", "--no-open")
        self.wait_for(lambda: self.events.exists() and "test-without-building" in self.events.read_text())
        self.assertTrue(review_server.active(self.root))
        self.assertEqual(review_server.snapshot(self.root)["status"], "running")
        self.assertIn("Another local review", self.launch("tags", expected=1).stderr)
        self.assertIn("Stop requested", self.launch("--stop").stdout)
        self.wait_for(lambda: not review_server.active(self.root))
        state = review_server.snapshot(self.root)
        self.assertEqual((state["status"], state["exit_code"]), ("interrupted", 130))
        actions = [json.loads(line)["args"][:2] for line in self.events.read_text().splitlines()]
        self.assertEqual(actions[-2:], [["simctl", "shutdown"], ["simctl", "delete"]])
        self.assertIn("No active background review", self.launch("--stop", expected=1).stderr)

    def launch_parked_review(self):
        # Keep one phone in xcodebuild, one parked at a checkpoint and one
        # queued until we issue a control request against this specific run.
        with (self.root / "scripts/review_mac.py").open("a") as stub:
            stub.write("""
import review_scheduler as scheduler
scheduler.SAMPLE_SECONDS = .04
scheduler.POLL_SECONDS = .01
def simulated_load(active, limit):
    return dict(allow=active == 1, overloaded=active > 1, recovered=Path("recovered").exists(), limit=2,
                cpu_free=3, memory_free_gib=1, memory_gib=16, cores=8, message="Busy")
scheduler.review_capacity.assess = simulated_load
""")
        # Report TERM only in the primary. Its stubborn child inherits the
        # ignored signal and a lock that stays held if either survives.
        tool = self.root / "bin/xcodebuild"
        tool.write_text(tool.read_text().replace("    time.sleep(60)", """
    if os.environ.get("SCANNER_REVIEW_EXTRA") != "1":
        import fcntl, signal, subprocess
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        root = pathlib.Path(os.environ["RUNNER_TEMP"])
        with (root / "owned.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)"], pass_fds=(lock.fileno(),))
            def graceful_exit(*_):
                (root / "primary.terminated").touch()
                sys.exit(143)
            signal.signal(signal.SIGTERM, graceful_exit)
            (root / "primary.ready").touch()
            time.sleep(30)
"""))
        self.env.update(SCANNER_HANG_ACTION="test-without-building", SCANNER_TEST_TIMEOUT_SECONDS="30")
        self.env.update(REVIEW_FAKE_RUNTIMES=json.dumps(
            test_review_mac.MacReviewTests().fixture_runtimes("27.0")[:1]), REVIEW_FAKE_SDK="27.0")
        self.launch("tags", "--testers", "--ios", "27.0", "--max-parallel", "2", "--no-open")
        folder = review_server.latest(self.root)
        def parked():
            sample = review_server.snapshot(self.root)["scheduler"]
            return sample and sample["paused"] == ["standard"] and (self.root / "primary.ready").exists()
        self.wait_for(parked)
        sample = review_server.snapshot(self.root)["scheduler"]
        self.assertEqual(sample["active"], ["large"])
        self.assertEqual(sample["waiting"], ["compact"])
        return folder

    def wait_for_partial_review(self, folder, action, created=2):
        self.wait_for(lambda: not review_server.active(self.root))
        self.assertEqual((self.root / "primary.terminated").exists(), action == "stop")
        with (self.root / "owned.lock").open("r+") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        self.assertFalse((folder / "complete").exists())
        self.assertFalse(list((folder / "logs").glob("*.pause*")))
        actions = [json.loads(line)["args"][:2] for line in self.events.read_text().splitlines()]
        self.assertEqual(actions.count(["simctl", "create"]), created)
        self.assertEqual(actions.count(["simctl", "delete"]), created)
        state = review_server.snapshot(self.root)
        self.assertIsNone(state["scheduler"])
        self.assertNotEqual(state["exit_code"], 0)
        return state

    def test_stop_cleans_up_running_and_parked_simulators(self):
        folder = self.launch_parked_review()
        self.launch("--stop")
        state = self.wait_for_partial_review(folder, "stop")
        self.assertEqual((state["status"], state["exit_code"]), ("interrupted", 130))

    def test_kill_all_ends_stubborn_command_and_parked_phone_without_starting_queue(self):
        folder = self.launch_parked_review()
        self.assertIn("Kill requested", self.launch("--kill").stdout)
        state = self.wait_for_partial_review(folder, "kill")
        self.assertEqual((state["status"], state["exit_code"]), ("interrupted", 137))

    def test_stop_parked_worker_frees_its_slot_without_ending_primary(self):
        folder = self.launch_parked_review()
        (folder / "standard.stop").touch()
        (self.root / "recovered").touch()

        def replaced():
            sample = review_server.snapshot(self.root)["scheduler"]
            return sample and sample["active"] == ["large"] and sample["paused"] == ["compact"]

        self.wait_for(replaced)
        (folder / "kill").touch()
        state = self.wait_for_partial_review(folder, "kill", created=3)
        self.assertEqual(state["exit_code"], 137)

    def check_individual_cancellation(self, action):
        folder = self.launch_parked_review()
        (folder / "compact.stop").touch()
        (folder / ("large." + action)).touch()
        state = self.wait_for_partial_review(folder, action)
        self.assertEqual(state["status"], "interrupted")
        self.assertIn("cancelled", state["message"])
        rows = {row["device"]: row for row in state["rows"]}
        self.assertEqual(rows["large"]["status"], "interrupted")
        self.assertEqual(rows["compact"]["status"], "skipped")
        self.assertEqual((rows["standard"]["status"], rows["standard"]["confirmed"]), ("passed", len(screens("tags"))))
        self.assertTrue(state["archive"] and state["gallery"])
        summary = json.loads((folder / "gallery/summary.json").read_text())
        self.assertEqual(summary["captures"], len(screens("tags")))
        self.assertIn("Cancelled phone jobs", summary["warnings"][0])
        self.assertNotIn("Missing", str(summary["warnings"]))

    def test_stop_one_phone_skips_cancelled_queue_and_resumes_parked_phone(self):
        self.check_individual_cancellation("stop")

    def test_kill_one_phone_skips_cancelled_queue_and_resumes_parked_phone(self):
        self.check_individual_cancellation("kill")

    def test_kill_during_preflight_closes_the_review_without_starting_a_phone(self):
        self.env["SCANNER_HANG_SIMCTL"] = "list"
        self.launch("tags", "--testers", "--no-open")
        self.wait_for(lambda: self.events.exists() and "list" in self.events.read_text())
        self.launch("--kill")
        self.wait_for(lambda: not review_server.active(self.root))
        state = review_server.snapshot(self.root)
        self.assertEqual((state["status"], state["exit_code"]), ("interrupted", 137))
        self.assertNotIn("create", self.events.read_text())
        folder = review_server.latest(self.root)
        self.assertEqual(state["archive"], f"/run/{folder.name}/PokeDen-UI-Review.zip")
        with zipfile.ZipFile(folder / "PokeDen-UI-Review.zip") as archive:
            report = json.loads(archive.read("diagnostics/report.json"))
            self.assertEqual((report["status"], report["exit_code"], report["captures"]), ("interrupted", 137, 0))
            self.assertIn(b"Review killed.", archive.read("diagnostics/review.txt"))
