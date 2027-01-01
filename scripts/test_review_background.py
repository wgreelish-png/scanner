"""Exercise real launch, lock inheritance and shutdown against a fake Apple toolchain."""

import json
from pathlib import Path
import shutil
import subprocess
import sys
import time
import unittest

import review_server
import test_review_mac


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
        self.assertEqual([row["confirmed"] for row in state["rows"]], [6, 6])
        self.assertTrue(state["archive"] and state["gallery"])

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


    def test_stop_cleans_up_running_and_parked_simulators(self):
        # The first phone stays inside xcodebuild. The second reaches the
        # checkpoint immediately after building and stays parked until Stop.
        with (self.root / "scripts/review_mac.py").open("a") as stub:
            stub.write("""
import review_scheduler as scheduler
scheduler.SAMPLE_SECONDS = .04
scheduler.POLL_SECONDS = .01
def simulated_load(active, limit):
    return dict(allow=active == 1, overloaded=active > 1, recovered=False, limit=2,
                cpu_free=3, memory_free_gib=1, memory_gib=16, cores=8, message="Busy")
scheduler.review_capacity.assess = simulated_load
""")
        self.env.update(SCANNER_HANG_ACTION="test-without-building", SCANNER_TEST_TIMEOUT_SECONDS="30")
        self.env.update(REVIEW_FAKE_RUNTIMES=json.dumps(
            test_review_mac.MacReviewTests().fixture_runtimes("27.0")[:1]), REVIEW_FAKE_SDK="27.0")
        self.launch("tags", "--testers", "--ios", "27.0", "--max-parallel", "2", "--no-open")
        folder = review_server.latest(self.root)
        def parked():
            sample = review_server.snapshot(self.root)["scheduler"]
            return sample and len(sample["paused"]) == 1
        self.wait_for(parked)
        sample = review_server.snapshot(self.root)["scheduler"]
        self.assertEqual(len(sample["active"]), 1)
        self.assertEqual(len(sample["waiting"]), 1)
        self.launch("--stop")
        self.wait_for(lambda: not review_server.active(self.root))
        state = review_server.snapshot(self.root)
        self.assertEqual((state["status"], state["exit_code"]), ("interrupted", 130))
        self.assertIsNone(state["scheduler"])
        self.assertFalse(list((folder / "logs").glob("*.pause*")))
        actions = [json.loads(line)["args"][:2] for line in self.events.read_text().splitlines()]
        self.assertEqual(actions.count(["simctl", "delete"]), 2)
        self.assertEqual(actions.count(["simctl", "create"]), 2)
