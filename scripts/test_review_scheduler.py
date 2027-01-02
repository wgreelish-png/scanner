"""Drive real worker shells through changes in simulated Mac load."""

import contextlib
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

import review_mac
from review_progress import progress
import review_scheduler as scheduler
import test_review_mac
from ui_review_capture import review_methods, screens


def reading(active, limit, high=False):
    return dict(allow=not high and active < limit, overloaded=high, recovered=not high, limit=limit,
                message="Busy" if high else "Ready", memory_free_gib=1 if high else 12,
                cpu_free=3 if high else 68, memory_gib=32, cores=12)


class SchedulerTests(unittest.TestCase):
    def drive_switch(self, devices, on_poll, capacity=reading):
        """Advance one sampling interval at a time and release workers at explicit checkpoints."""
        starts, done = [], set()
        with tempfile.TemporaryDirectory() as tmp, patch.object(scheduler, "time") as clock, \
                patch.object(scheduler.review_capacity, "assess", side_effect=capacity), \
                patch.object(scheduler.subprocess, "Popen") as spawn, contextlib.redirect_stdout(io.StringIO()):
            folder = Path(tmp)
            logs = folder / "logs"
            logs.mkdir()
            clock.monotonic.return_value = 0

            def worker(command, **kwargs):
                name, = command
                starts.append(name)
                return Mock(poll=lambda: 0 if name in done else None)

            def step(_):
                clock.monotonic.return_value += scheduler.SAMPLE_SECONDS
                self.assertLess(clock.sleep.call_count, 40, "Scheduler stalled")
                on_poll(folder, json.loads((logs / "scheduler.json").read_text()), done)

            spawn.side_effect = worker
            clock.sleep.side_effect = step
            exits = scheduler.schedule(folder, folder, devices, len(devices), lambda name, extra: ([name], {}))
            self.assertEqual(starts, devices)
            self.assertEqual(exits, dict.fromkeys(devices, 0))
            self.assertFalse(list(logs.glob("*.pause*")))

    def test_disable_during_probe_blocks_admission_then_auto_needs_fresh_readings(self):
        probes = held = 0
        marker = None

        def capacity(active, limit):
            nonlocal probes
            self.assertFalse(marker.exists(), "Manual serial mode should not probe capacity")
            probes += 1
            if probes == scheduler.ADMIT_SAMPLES and not held:
                marker.touch()  # Switching off while top is sampling must beat a pending launch.
            return reading(active, limit)

        def step(folder, status, done):
            nonlocal marker, probes, held
            marker = folder / "serial"
            if marker.exists():
                self.assertEqual(status["active"], ["large"])
                self.assertEqual(status["waiting"], ["compact"])
                if status["mode"] == "serial":
                    self.assertEqual(status["limit"], 1)
                    held += 1
                    if held == 5:
                        marker.unlink()
                        probes = 0
            elif "compact" in status["active"]:
                self.assertEqual(status["mode"], "auto")
                self.assertEqual(held, 5)
                self.assertGreaterEqual(probes, scheduler.ADMIT_SAMPLES)
                done.update(status["active"])

        self.drive_switch(["large", "compact"], step, capacity)

    def test_live_serial_parks_extras_and_finishes_each_phone_once_in_order(self):
        devices = ["large", "standard", "compact"]
        held = 0

        def step(folder, status, done):
            nonlocal held
            if status["mode"] == "auto":
                if status["active"] == devices:
                    (folder / "serial").touch()
                return
            self.assertEqual(status["limit"], 1)
            if not done:
                self.assertEqual(status["pausing"], devices[1:])
                # The primary exits before the last worker reaches a checkpoint.
                (folder / "logs/standard.paused").touch()
                done.add("large")
                return
            if not (folder / "logs/compact.paused").exists():
                self.assertEqual(status["paused"], ["standard"])
                self.assertEqual(status["pausing"], ["compact"])
                self.assertEqual(status["active"], ["compact"])
                (folder / "logs/compact.paused").touch()
                return
            self.assertEqual(status["active"], [devices[len(done)]])
            self.assertEqual(status["paused"], devices[len(done) + 1:])
            held += 1
            if held >= 5:  # Plenty of headroom cannot start a second phone while switched off.
                done.update(status["active"])

        self.drive_switch(devices, step)
        self.assertEqual(held, 6)

    def test_debounce_and_hysteresis(self):
        policy = scheduler.Admission()
        def observe(active, high=False, pending=False):
            return policy.decide(reading(active, 3, high), active, pending)
        self.assertEqual([observe(1), observe(1, True), observe(1), observe(1)],
                         ["hold", "hold", "hold", "add"])
        self.assertEqual([observe(2, True), observe(2), observe(2, True), observe(2, True)],
                         ["hold", "hold", "hold", "park"])
        # Recovery only counts after the extra phone has stopped.
        self.assertEqual([observe(1, pending=True), observe(1), observe(1), observe(1)],
                         ["hold", "hold", "hold", "add"])
        self.assertEqual([observe(1, True) for _ in range(4)], ["hold"] * 4)

    def test_missing_samples_park_extras_and_never_increase_concurrency(self):
        policy = scheduler.Admission()
        with patch.object(sys, "platform", "linux"):
            invalid = scheduler.review_capacity.assess(2, 3)
        self.assertEqual([policy.decide(invalid, 2, False) for _ in range(2)], ["hold", "park"])
        self.assertEqual([policy.decide(invalid, 1, False) for _ in range(4)], ["hold"] * 4)

    def test_explicit_cap_and_isolated_worker_environment(self):
        with contextlib.redirect_stderr(io.StringIO()):
            for cap in ("0", "4", "many"):
                with self.assertRaises(SystemExit):
                    review_mac.options(["full", "--max-parallel", cap])
        args = review_mac.options(["full", "--max-parallel", "1"])
        self.assertEqual(args.max_parallel, 1)
        root = Path("/tmp")
        env = {"SCANNER_REVIEW_EXTRA": "1"}
        _, primary = review_mac.device_command(env, root, "large", args, False)
        self.assertNotIn("SCANNER_REVIEW_EXTRA", primary)
        _, extra = review_mac.device_command({}, root, "standard", args, True)
        self.assertEqual(extra["SCANNER_REVIEW_EXTRA"], "1")

    def test_one_phone_still_runs_after_failure_and_ignores_load_when_serial(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(scheduler.review_capacity, "assess") as assess, \
                patch.object(scheduler, "POLL_SECONDS", .01), contextlib.redirect_stdout(io.StringIO()):
            folder = Path(tmp)
            (folder / "logs").mkdir()
            def command(name, extra):
                self.assertFalse(extra)
                return [sys.executable, "-c", "raise SystemExit(" + ("65" if name == "large" else "0") + ")"], {}
            exits = scheduler.schedule(folder, folder, ["large", "compact"], 1, command)
            self.assertEqual(exits, {"large": 65, "compact": 0})
            assess.assert_not_called()

    def test_build_diagnostics_reach_the_activity_log_before_cleanup_without_changing_exit_status(self):
        fixture = test_review_mac.MacReviewTests()
        fixture.setUp()
        self.addCleanup(fixture.doCleanups)
        tool = fixture.root / "bin/xcodebuild"
        tool.write_text(tool.read_text().replace('    print("Controlled build/test output")', '''
    print("/Users/test/Views/Setup.swift:8:12: error: missing argument")
    print("source excerpt")
    sys.exit(65)'''))
        args = review_mac.options(["tags", "--no-open"])
        folder = review_mac.new_directory(fixture.root, args)
        output = io.StringIO()
        with patch.object(scheduler, "POLL_SECONDS", .01), contextlib.redirect_stdout(output), \
                contextlib.redirect_stderr(output):
            code = review_mac.review(fixture.root, args, fixture.env, screens("tags"), directory=folder)
        text = output.getvalue()
        reason = "Setup.swift:8:12: error: missing argument"
        self.assertEqual(code, 1, text)
        self.assertIn("[standard] Device finished (exit 65).", text)
        self.assertLess(text.index("[standard] Xcode · " + reason), text.index("Dedicated UI simulator shutdown"))
        self.assertNotIn("source excerpt", text)
        details = (folder / "logs/standard.log").read_text()
        self.assertIn("source excerpt", details)
        row, = progress(args.devices, args.appearances, screens("tags"), text.splitlines(),
                        {"standard": details}, True)
        self.assertEqual(row["status"], "failed")
        self.assertEqual(row["errors"].count(reason), 1)

    def test_all_three_phones_back_off_then_resume_once_without_losing_work(self):
        fixture = test_review_mac.MacReviewTests()
        fixture.setUp()
        self.addCleanup(fixture.doCleanups)
        root = fixture.root
        env = dict(fixture.env, REVIEW_FAKE_RUNTIMES=json.dumps(fixture.fixture_runtimes("27.0")[:1]),
                   REVIEW_FAKE_SDK="27.0", REVIEW_FAKE_SCREENS=" ".join(screens("scanner")),
                   SCANNER_TEST_TIMEOUT_SECONDS="20")
        args = review_mac.options(["scanner", "--testers", "--ios", "27.0", "--no-open"])
        folder = review_mac.new_directory(root, args)
        env["FAKE_LOGS"] = str(folder / "logs")
        # Hold both extra workers in their first XCTest until the scheduler
        # detects high load. Their first captures must export BEFORE shutdown.
        tool = root / "bin/xcodebuild"
        source = tool.read_text().replace('    print("Controlled build/test output")', '''
    if args[0] == "test-without-building":
        logs = pathlib.Path(os.environ["FAKE_LOGS"])
        name = pathlib.Path(args[args.index("-derivedDataPath") + 1]).parent.name
        if name == "SimulatorReview":
            wait = logs / "allow-primary"
        elif any("testPhotoMatchAndReturnToCamera" in a for a in args):
            (logs / (name + ".first")).touch()
            wait = logs / (name + ".pause")
        else:
            wait = None
        if wait:
            deadline = time.monotonic() + 13
            while not wait.exists() and time.monotonic() < deadline:
                time.sleep(.02)
            if not wait.exists():
                sys.exit(88)
    print("Controlled build/test output")''')
        tool.write_text(source)
        observations = []
        logs = folder / "logs"
        stage = "start"
        def assess(active, limit):
            nonlocal stage
            observations.append(active)
            if stage == "start" and len(list(logs.glob("*.first"))) == 2:
                stage = "pressure"
            if stage == "pressure" and len(list(logs.glob("*.paused"))) == 2:
                for name in ("standard", "compact"):
                    path = folder / "captures" / name / "dark"
                    self.assertTrue((path / "11-camera.png").is_file())
                    self.assertFalse((path / "14-binder-page.png").exists())
                self.assertEqual(active, 1)
                stage = "recover"
            if stage == "recover" and not list(logs.glob("*.pause")):
                (logs / "allow-primary").touch()
                stage = "done"
            return reading(active, limit, high=stage == "pressure")
        output = io.StringIO()
        with patch.object(scheduler.review_capacity, "assess", side_effect=assess), \
                patch.object(scheduler, "POLL_SECONDS", .01), patch.object(scheduler, "SAMPLE_SECONDS", .04), \
                contextlib.redirect_stdout(output), contextlib.redirect_stderr(output):
            code = review_mac.review(root, args, env, screens("scanner"), directory=folder)
        log = output.getvalue()
        self.assertEqual(code, 0, log[-2500:])
        self.assertEqual(stage, "done")
        self.assertIn(3, observations)
        self.assertEqual(log.count("Paused after checkpoint"), 2)
        self.assertEqual(log.count("Resuming at checkpoint"), 2)
        self.assertEqual(log.count("Checkpoint dark · 3/5 captures"), 2)
        self.assertEqual(log.count("Checkpoint dark · 5/5 captures"), 2)
        self.assertEqual(json.loads((folder / "gallery/summary.json").read_text())["captures"], 15)
        calls = [json.loads(line)["args"] for line in fixture.events.read_text().splitlines()]
        builds = [a for a in calls if a[0] == "build-for-testing"]
        self.assertEqual(len({b[b.index("-derivedDataPath")+1] for b in builds}), 3)
        for method in review_methods("scanner"):
            self.assertEqual(sum("-only-testing:" + method in a for a in calls if a[0] == "test-without-building"), 3)
        self.assertEqual(sum(a[:2] == ["simctl", "shutdown"] for a in calls), 5)
        self.assertEqual(sum(a[:2] == ["simctl", "delete"] for a in calls), 3)
        self.assertEqual(sum(a[:2] == ["simctl", "bootstatus"] for a in calls), 5)
        self.assertFalse(list(logs.glob("*.pause*")))
        rows = progress(args.devices, args.appearances, screens("scanner"), log.splitlines(), {}, True)
        self.assertEqual([(r["status"], r["confirmed"]) for r in rows], [("passed", 5)] * 3)

    def test_busy_mac_promotes_parked_phone_when_primary_finishes(self):
        # Losing the first worker must never strand the second on a loaded Mac.
        with tempfile.TemporaryDirectory() as tmp, patch.object(scheduler, "SAMPLE_SECONDS", .025), \
                patch.object(scheduler, "POLL_SECONDS", .005), contextlib.redirect_stdout(io.StringIO()):
            folder = Path(tmp)
            (folder / "logs").mkdir()
            worker = """
from pathlib import Path
from time import monotonic, sleep
import sys
deadline = monotonic() + 5
ack, pause = Path("logs/compact.paused"), Path("logs/compact.pause")
def wait(condition):
    while not condition():
        if monotonic() >= deadline:
            sys.exit(99)
        sleep(.01)
if sys.argv[1] == 'primary':
    wait(ack.exists)
    sys.exit(65)
wait(pause.exists)
ack.touch()
wait(lambda: not pause.exists())
"""
            def command(name, extra):
                return [sys.executable, "-c", worker, "extra" if extra else "primary"], {}
            def capacity(active, limit):
                return reading(active, limit, active >= 2 or (folder / "logs/compact.paused").exists())
            with patch.object(scheduler.review_capacity, "assess", side_effect=capacity):
                results = scheduler.schedule(folder, folder, ["large", "compact"], 2, command)
            self.assertEqual(results, {"large": 65, "compact": 0})
            self.assertFalse(list((folder / "logs").glob("*.pause*")))
