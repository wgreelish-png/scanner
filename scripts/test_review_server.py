"""Exercise the dashboard with real HTTP, temporary local logs and no simulator."""

from http.client import HTTPConnection
from http.server import ThreadingHTTPServer
import contextlib
import errno
import fcntl
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

import review_background
import review_mac
import review_server


class DashboardTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = self.root = Path(temporary.name).resolve()
        self.cache = root / review_server.CACHE
        self.cache.mkdir(parents=True)
        (root / "scripts").mkdir()
        shutil.copy(Path(__file__).with_name("review_dashboard.html"), root / "scripts")
        self.run = review_mac.new_directory(root, review_mac.options(["tags"]))
        self.files = self.run / "logs"
        (self.cache / "latest").write_text(self.run.name)
        self.data = dict(started=time.time() - 30, devices=["standard"], appearances=["dark"],
                         expected=["30-price-tags"], status="running", scope="tags", audit=False)
        self.manifest = self.files / "run.json"
        self.manifest.write_text(json.dumps(self.data))
        self.log = self.files / "review.log"
        self.log.write_text("Starting the standard iPhone review.\nDedicated UI simulator: iPhone 14 Pro · iOS 27.0\n"
                            "Reviewing standard in dark mode\n")
        (self.files / "standard.log").write_text("--- Reviewing standard in dark mode ---\n"
                                                 "PokeDen review 30-price-tags saved\n")
        self.viewer = ThreadingHTTPServer(("127.0.0.1", 0), review_server.Handler)
        self.viewer.root = self.root
        self.addCleanup(self.viewer.server_close)
        threading.Thread(target=self.viewer.serve_forever, args=(0.02,), daemon=True).start()
        self.addCleanup(self.viewer.shutdown)

    def request(self, path, status=200, headers=None, method="GET", body=None):
        connection = HTTPConnection(*self.viewer.server_address, timeout=3)
        try:
            connection.request(method, path, headers=headers or {}, body=body)
            response = connection.getresponse()
            body = response.read()
            self.assertEqual(response.status, status, (path, body[:100]))
            return body
        finally:
            connection.close()

    def test_live_status_then_export_and_published_gallery(self):
        self.assertIn(b"/api/status", self.request("/"))
        with (self.cache / "review.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            state = json.loads(self.request("/api/status"))
            self.assertEqual(state["devices"]["standard"], "iPhone 14 Pro · iOS 27.0")
            self.assertEqual(state["rows"][0]["saved"], ["30-price-tags"])
            self.assertIsNone(state["rows"][0]["confirmed"])
            self.assertIsNone(state["archive"])
            self.assertEqual(self.request(state["log"]), self.log.read_bytes())
            self.assertIn(b"saved", self.request(state["logs"]["standard"]))
            png = self.run / "captures/standard/dark/30-price-tags.png"
            png.parent.mkdir(parents=True)
            png.write_bytes(b"capture")
            with self.log.open("a") as output:
                output.write("iPhone 14 Pro · iOS 27.0 · dark · 1/1 captures\n")
            live = json.loads(self.request("/api/status"))["rows"][0]
            self.assertEqual(live["confirmed"], 1)
            self.assertEqual(self.request(live["images"]["30-price-tags"]), b"capture")
        (self.run / "captures").rename(self.run / "gallery")
        (self.run / "complete").touch()
        self.assertEqual(self.request(live["images"]["30-price-tags"]), b"capture")
        (self.run / "gallery/index.html").write_text("gallery")
        (self.run / "PokeDen-UI-Review.zip").write_bytes(b"archive")
        with self.log.open("a") as output:
            output.write("ZIP      PokeDen-UI-Review.zip\n")
        self.manifest.write_text(json.dumps(dict(self.data, finished=time.time(), status="passed", exit_code=0)))
        final = json.loads(self.request("/api/status"))
        self.assertEqual(final["rows"][0]["status"], "passed")
        self.assertEqual(self.request(final["rows"][0]["images"]["30-price-tags"]), b"capture")
        self.assertEqual(self.request(final["gallery"]), b"gallery")
        self.assertEqual(self.request(final["archive"]), b"archive")

    def test_gallery_serves_diagnostic_links_but_rejects_unlisted_files_and_symlinks(self):
        directory = self.run / "gallery/diagnostics"
        prefix = f"/run/{self.run.name}/gallery/diagnostics/"
        for name, status in (("report.json", 200), ("summary.txt", 200), ("review.txt", 200),
                             ("standard.txt", 200), ("failures/standard/dark/ReviewSellerUITests.testBulkTag.png", 200),
                             ("run.json", 404), ("environment.txt", 404), ("standard.log", 404),
                             ("failures/standard/dark/other.png", 404)):
            file = directory / name
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_bytes(b"evidence")
            body = self.request(prefix + name, status)
            if status == 200:
                self.assertEqual(body, b"evidence")
        (directory / "compact.txt").symlink_to(self.log)
        self.request(prefix + "compact.txt", 404)

    def test_loopback_paths_and_disappeared_runner(self):
        result = json.loads(self.request("/api/status", headers={"Host": f"localhost:{self.viewer.server_port}"}))
        self.assertEqual(result["status"], "interrupted")
        self.assertEqual(result["rows"][0]["status"], "interrupted")
        self.request("/api/status", 403, {"Host": "outside.example"})
        self.request("/api/status", 403, {"Sec-Fetch-Site": "cross-site"})
        self.request("/", 404, method="POST")
        (self.files / "large.log").symlink_to(self.root / "scripts/review_dashboard.html")
        for suffix in ("logs/large.log", "logs/run.json", "logs/../logs/run.json", "%2e%2e/", "stop", ""):
            self.request(f"/run/{self.run.name}/{suffix}", 404)
        (self.cache / "latest").write_text("../")
        self.request("/api/status", 404)

    def test_phone_selection_first_launch_is_authenticated_and_pinned_to_prior_run(self):
        (self.cache / "latest").unlink()
        state = json.loads(self.request("/api/status"))
        self.assertEqual(state["status"], "idle")
        headers = {"Content-Type": "application/json", "Origin": f"http://127.0.0.1:{self.viewer.server_port}",
                   "X-Review-Token": state["launcher"]["token"]}
        request = dict(run="", scope="scanner", phones=["iPhone 13 mini@26.2", "iPhone 16 Pro@27.0"], parallel=False)
        def send(path, status, body, **extra):
            return json.loads(self.request("/api/" + path, status, {**headers, **extra}, "POST", json.dumps(body)))
        for path, body in (("phones", {"run": ""}), ("start", request)):
            send(path, 403, body, Origin="https://example.invalid")
            send(path, 403, body, **{"X-Review-Token": "bad"})
        with patch("review_server.subprocess.run", return_value=subprocess.CompletedProcess(
                [], 0, json.dumps({"standard": ["iPhone 16 Pro@27.0"]}), "")):
            choices = send("phones", 200, {"run": ""})
            self.assertEqual(choices["phones"]["standard"], ["iPhone 16 Pro@27.0"])
            self.assertEqual(choices["scopes"]["quick"], 150)
        with patch("review_background.start") as launch:
            for bad in (dict(scope="--kill"), dict(phones=[]), dict(phones=["--stop@27.0"]), dict(extra="x"),
                        dict(phones=["iPhone 14 Pro@27.0", "iPhone 16 Pro@27.0"]), dict(parallel=1),
                        dict(phones=["iPhone 16 Pro@27.0/.."])):
                send("start", 400, {**request, **bad})
            with (self.cache / "review.lock").open("a") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX)
                self.assertIsNone(json.loads(self.request("/api/status"))["launcher"])
                send("start", 409, request)
            (self.cache / "latest").write_text(self.run.name)
            send("start", 409, request)
            launch.assert_not_called()
            with patch("review_mac.options", side_effect=ValueError("I/O operation on closed file.")), \
                    contextlib.redirect_stderr(io.StringIO()) as log:
                failure = send("start", 409, {**request, "run": self.run.name})
            self.assertIn("dashboard.log", failure["message"])
            self.assertIn("I/O operation on closed file.", log.getvalue())
            launch.assert_not_called()
            send("start", 202, {**request, "run": self.run.name})
            args = launch.call_args.args[1]
            self.assertEqual((args.scope, args.devices, args.max_parallel), ("scanner", ("compact", "standard"), 1))
            self.assertEqual(list(args.phones.values()), request["phones"])
            self.assertTrue(launch.call_args.kwargs["from_dashboard"])

    def test_retry_is_run_scoped_and_only_replays_known_failures_in_the_original_scope(self):
        self.data.update(finished=time.time(), status="failed", exit_code=1)
        self.manifest.write_text(json.dumps(self.data))
        headers = {"Content-Type": "application/json", "Origin": f"http://127.0.0.1:{self.viewer.server_port}",
                   "X-Review-Token": review_server.CONTROL_TOKEN}

        def send(status, body=None, **extra):
            return json.loads(self.request("/api/retry", status, {**headers, **extra}, "POST",
                                           json.dumps(body or {"run": self.run.name})))

        path = self.files / "standard.log"
        with path.open("a") as log:
            for name, outcome in (("testGradedTag", "passed"), ("testBulkTag", "skipped"),
                                  ("testRetiredTest", "failed"), ("testListsAndSavedMarket", "failed")):
                log.write(f"Test Case '-[CardShowScannerUITests.ReviewSellerUITests {name}]' {outcome} (2 seconds).\n")
        with patch("review_background.start") as launch:
            self.assertNotIn("retry_count", json.loads(self.request("/api/status"))["launcher"])
            self.assertIn("No failed review tests", send(409)["message"])
            with path.open("a") as log:
                log.write("Test Case '-[CardShowScannerUITests.ReviewSellerUITests testBulkTag]' failed (1 second).\n" * 2)
            self.assertEqual(json.loads(self.request("/api/status"))["launcher"]["retry_count"], 1)
            send(403, Origin="https://example.invalid")
            send(403, **{"X-Review-Token": "wrong"})
            send(400, {"run": self.run.name, "methods": ["arbitrary"]})
            send(409, {"run": "stale"})
            with (self.cache / "review.lock").open("a") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX)
                send(409)
            launch.assert_not_called()
            send(202)
            args = launch.call_args.args[1]
            self.assertEqual(args.retry_methods, {"standard": {"dark": [
                "CardShowScannerUITests/ReviewSellerUITests/testBulkTag"]}})
            self.assertEqual(args.expected_by_row, {"standard": {"dark": ["124-bulk-tag"]}})
            self.assertEqual(args.phones, {"standard": "iPhone 14 Pro@27.0"})
            self.assertEqual(args.retry_of, self.run.name)
            self.assertTrue(launch.call_args.kwargs["from_dashboard"])

    def test_an_interrupted_retry_excludes_passes_and_retains_original_unfinished_failures(self):
        prefix = "CardShowScannerUITests/ReviewSellerUITests/"
        names = ["testBulkTag", "testGradedTag", "testSimulatedPrintOrder"]
        self.data.update(retry_of="previous", retry_methods={"standard": {"dark": [prefix + n for n in names]}})
        self.manifest.write_text(json.dumps(self.data))
        with (self.files / "standard.log").open("a") as log:
            log.write("Test Case '-[CardShowScannerUITests.ReviewSellerUITests testBulkTag]' passed (1 second).\n"
                      "Test Case '-[CardShowScannerUITests.ReviewSellerUITests testGradedTag]' failed (2 seconds).\n")
        self.assertEqual(review_server.snapshot(self.root)["launcher"]["retry_count"], 2)
        with patch("review_background.start") as launch:
            review_server.launch_review(self.root, self.run.name, ["--retry-failed", "--no-open"])
            methods = launch.call_args.args[1].retry_methods["standard"]["dark"]
            self.assertCountEqual(methods, [prefix + n for n in names[1:]])

    def test_retry_plan_supports_named_reviews_and_never_guesses_a_phone(self):
        self.manifest.write_text(json.dumps(dict(self.data, status="failed", finished=time.time())))
        with (self.files / "standard.log").open("a") as log:
            log.write("Test Case '-[CardShowScannerUITests.ReviewSellerUITests testGradedTag]' failed (1 second).\n")
        (self.cache / "latest").unlink()
        with patch.object(review_mac, "ROOT", self.root), contextlib.redirect_stdout(io.StringIO()) as out:
            self.assertEqual(review_mac.main(["--retry-failed", self.run.name, "--plan"]), 0)
            self.assertIn("testGradedTag", out.getvalue())
            self.assertIn("iPhone 14 Pro · iOS 27.0", out.getvalue())
            with self.assertRaisesRegex(RuntimeError, "Unknown background review"):
                review_mac.main(["--retry-failed", "../" + self.run.name, "--plan"])
            self.log.write_text("")
            with self.assertRaisesRegex(RuntimeError, "identify the original"):
                review_mac.main(["--retry-failed", self.run.name, "--plan"])
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            review_mac.options(["--retry-failed", "--phone", "iPhone 16 Pro"])

    def test_choose_phones_opens_without_an_existing_review_or_starting_a_job(self):
        (self.cache / "latest").unlink()
        with patch("review_background.show_dashboard") as show:
            self.assertEqual(review_background.control(self.root, review_mac.options(["--choose-phones"])), 0)
            show.assert_called_once_with(self.root, False, choose_phones=True)
        self.assertFalse((self.cache / "latest").exists())

    def enable_controls(self):
        lock = (self.cache / "review.lock").open("a")
        self.addCleanup(lock.close)
        fcntl.flock(lock, fcntl.LOCK_EX)
        self.data.update(devices=["standard", "large", "compact"], control_version=1)
        self.manifest.write_text(json.dumps(self.data))
        (self.files / "scheduler.json").write_text(json.dumps(dict(
            mode="auto", limit=2, active=["standard"], paused=["large"], waiting=["compact"])))
        controls = json.loads(self.request("/api/status"))["controls"]
        self.assertEqual(controls["jobs"], dict(all="ready", standard="ready", large="ready", compact="ready"))
        self.headers = {"Origin": f"http://127.0.0.1:{self.viewer.server_port}", "Sec-Fetch-Site": "same-origin",
                        "Content-Type": "application/json", "X-Review-Token": controls["token"]}
        self.payload = dict(run=controls["run"], target="all", action="stop")
        return lock

    def submit(self, status=202, **overrides):
        body = json.dumps(dict(self.payload, **overrides))
        return json.loads(self.request("/api/control", status, self.headers, "POST", body))["message"]

    def test_switch_is_scoped_to_this_live_multi_phone_review(self):
        self.enable_controls()
        self.manifest.write_text(json.dumps(dict(self.data, max_parallel=2)))

        def controls():
            return json.loads(self.request("/api/status"))["controls"]

        self.assertIs(controls()["parallel"], True)
        self.submit(409, action="serial", run="old")
        self.submit(400, action="serial", target="standard")
        self.assertFalse((self.run / "serial").exists())
        self.assertIn("off", self.submit(action="serial"))
        self.assertIs(controls()["parallel"], False)
        self.assertTrue((self.run / "serial").is_file())
        self.request(f"/run/{self.run.name}/serial", 404)
        self.submit(409, action="serial")
        self.assertEqual(set(controls()["jobs"].values()), {"ready"})
        self.assertIn("on", self.submit(action="auto"))
        self.assertIs(controls()["parallel"], True)
        self.assertFalse((self.run / "serial").exists())
        self.submit(409, action="auto")
        # A single available phone can remain after simulator discovery.
        (self.files / "scheduler.json").write_text('{"mode":"serial","limit":1,"active":["standard"]}')
        self.assertNotIn("parallel", controls())
        self.submit(409, action="serial")
        # Accept a choice during preflight before any worker has started.
        (self.files / "scheduler.json").unlink()
        self.submit(action="serial")
        self.submit(action="stop")
        self.assertNotIn("parallel", controls())
        self.submit(409, action="auto")

    def test_older_worker_single_device_and_hard_cap_cannot_enable_parallel_jobs(self):
        self.enable_controls()
        for state in (self.data, dict(self.data, max_parallel=1),
                      dict(self.data, devices=["standard"], max_parallel=3)):
            self.manifest.write_text(json.dumps(state))
            self.assertNotIn("parallel", json.loads(self.request("/api/status"))["controls"])
            self.submit(409, action="auto")
            self.submit(409, action="serial")
            self.assertFalse((self.run / "serial").exists())

    def test_isolated_phone_and_whole_review_controls_and_escalation(self):
        self.enable_controls()
        self.submit(409, target="compact", action="kill")
        for phone in self.data["devices"]:
            self.assertIn(phone, self.submit(target=phone))
            self.assertTrue((self.run / f"{phone}.stop").exists())
            self.submit(409, target=phone)
        self.assertFalse((self.run / "stop").exists())
        self.submit(target="large", action="kill")
        self.assertEqual(list(self.run.glob("*.kill")), [self.run / "large.kill"])
        jobs = json.loads(self.request("/api/status"))["controls"]["jobs"]
        self.assertEqual(jobs, dict(all="ready", standard="stopping", large="killing", compact="stopping"))
        self.submit(409, target="large")
        self.submit()
        self.assertEqual(json.loads(self.request("/api/status"))["controls"]["jobs"], {"all": "stopping"})
        self.submit(409, target="standard", action="kill")
        self.submit(action="kill")
        self.assertTrue((self.run / "kill").exists())
        self.assertEqual(json.loads(self.request("/api/status"))["controls"]["jobs"], {"all": "killing"})
        self.submit(409, action="kill")

    def test_reject_cross_origin_missing_token_bad_body_and_non_job_targets(self):
        self.enable_controls()
        body = json.dumps(self.payload)
        for change in [{"Host": "other.example"}, {"Origin": "https://other.example"}, {"Origin": "null"},
                       {"Sec-Fetch-Site": "cross-site"}, {"X-Review-Token": "wrong"}]:
            self.request("/api/control", 403, {**self.headers, **change}, "POST", body)
        for field in ["Origin", "X-Review-Token"]:
            self.request("/api/control", 403, {k: v for k, v in self.headers.items() if k != field}, "POST", body)
        self.request("/api/control", 400, {**self.headers, "Content-Type": "text/plain"}, "POST", body)
        self.request("/api/control?action=stop", 404, self.headers, "POST", body)
        self.request("/api/control", 404, self.headers)
        for invalid in ("", "{}", "{", "null", "[]", " " * 1025):
            self.request("/api/control", 400, self.headers, "POST", invalid)
        for invalid in (dict(target="../logs"), dict(target="123"), dict(target=False), dict(action="quit"),
                        dict(action="kill", pid=123), dict(action=["stop"])):
            self.submit(400, **invalid)
        self.assertEqual(list(self.run.iterdir()), [self.files])

    def test_stale_completed_unsupported_and_inactive_reviews_are_read_only(self):
        lock = self.enable_controls()
        self.submit(409, run="stale")
        (self.files / "scheduler.json").write_text('{"mode":"serial","limit":1,"active":["standard"]}')
        self.submit(409, target="large")
        for state in (dict(self.data, control_version=None), dict(self.data, finished=time.time(), status="passed")):
            self.manifest.write_text(json.dumps(state))
            self.assertIsNone(json.loads(self.request("/api/status"))["controls"])
            self.submit(409)
        self.manifest.write_text(json.dumps(self.data))
        lock.close()
        self.assertIsNone(json.loads(self.request("/api/status"))["controls"])
        self.submit(409)
        self.assertFalse((self.run / "stop").exists())

    def test_interleaved_dashboard_shows_live_capacity_and_partial_exports_only_while_running(self):
        self.data.update(devices=["standard", "compact", "large"], expected=["30-price-tags", "31-tag-layout"])
        self.manifest.write_text(json.dumps(self.data))
        self.log.write_text("[standard] Starting the standard iPhone review.\n[compact] Starting the compact iPhone review.\n"
                            "[standard] Dedicated UI simulator: iPhone 14 Pro · iOS 27.0\n"
                            "[compact] Dedicated UI simulator: iPhone 13 mini · iOS 26.2\n"
                            "[compact] Reviewing compact in dark mode\n[standard] Reviewing standard in dark mode\n"
                            "[standard] Checkpoint dark · 1/2 captures\n[standard] Paused after checkpoint\n")
        png = self.run / "captures/standard/dark/30-price-tags.png"
        png.parent.mkdir(parents=True)
        png.write_bytes(b"capture")
        sample = dict(mode="auto", limit=2, active=["compact"], paused=["standard"], pausing=[],
                      waiting=["large"], message="Waiting for more CPU", cpu_free=18.5,
                      cores=8, memory_free_gib=6.3, memory_gib=16)
        scheduler = self.files / "scheduler.json"
        scheduler.write_text(json.dumps(sample))
        with (self.cache / "review.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            state = json.loads(self.request("/api/status"))
            self.assertEqual(state["scheduler"], sample)
            self.assertEqual(state["devices"]["standard"], "iPhone 14 Pro · iOS 27.0")
            self.assertEqual(state["devices"]["compact"], "iPhone 13 mini · iOS 26.2")
            self.assertEqual([row["status"] for row in state["rows"]], ["running", "running", "queued"])
            self.assertEqual(self.request(state["rows"][0]["images"]["30-price-tags"]), b"capture")
            self.assertEqual(state["rows"][1]["images"], {})
            self.request(f"/run/{self.run.name}/logs/scheduler.json", 404)
            self.manifest.write_text(json.dumps(dict(self.data, status="interrupted", finished=time.time())))
            self.assertIsNone(json.loads(self.request("/api/status"))["scheduler"])
        self.manifest.write_text(json.dumps(self.data))
        self.assertIsNone(json.loads(self.request("/api/status"))["scheduler"])

    def test_missing_malformed_stale_or_cancelled_scheduler_keeps_dashboard_available(self):
        scheduler = self.files / "scheduler.json"
        with (self.cache / "review.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            for value in ("", "{", "[]", '{"mode":"auto","limit":2,"active":null}'):
                scheduler.write_text(value)
                self.assertIsNone(json.loads(self.request("/api/status"))["scheduler"])
            scheduler.write_text('{"mode":"serial","limit":1,"active":["standard"]}')
            prior = time.time() - review_server.SCHEDULER_MAX_AGE - 1
            os.utime(scheduler, (prior, prior))
            self.assertIsNone(json.loads(self.request("/api/status"))["scheduler"])
            scheduler.touch()
            self.assertEqual(json.loads(self.request("/api/status"))["scheduler"]["active"], ["standard"])
            (self.run / "stop").touch()
            self.assertIsNone(json.loads(self.request("/api/status"))["scheduler"])

    @staticmethod
    def fake_compile(command, **kwargs):
        bundle = Path(command[2]) / "Contents"
        bundle.mkdir(parents=True)
        (bundle / "Info.plist").touch()

    def test_app_quotes_checkout_and_refuses_to_overwrite(self):
        with patch.object(Path, "home", return_value=self.root), \
                patch("subprocess.run", side_effect=self.fake_compile) as compile_app:
            review_background.install_app(self.root / 'spaces & "quotes"')
            command = compile_app.call_args.args[0]
            self.assertEqual(command[0], "/usr/bin/osacompile")
            self.assertIn("quoted form of", command[-1])
            self.assertIn('set argumentsText to " --choose-phones"', command[-1])
            self.assertIn('set choices to {"Choose phones…"', command[-1])
            self.assertIn("Full review · One at a time", command[-1])
            self.assertIn('set argumentsText to " full --testers --ios 27.0"', command[-1])
            self.assertIn('set argumentsText to " full --testers --ios 27.0 --max-parallel 1"', command[-1])
            self.assertIn('set argumentsText to " quick"', command[-1])
            self.assertIn("--dashboard", command[-1])
            self.assertIn("--stop", command[-1])
            self.assertIn("Kill current review", command[-1])
            self.assertIn("--kill", command[-1])
            self.assertIn('buttons {"Cancel", "Kill"} default button "Cancel"', command[-1])
            self.assertTrue((self.root / "Applications/PokeDen Review.app/Contents/Info.plist").exists())
            with self.assertRaises(RuntimeError):
                review_background.install_app(self.root)
            self.assertEqual(compile_app.call_count, 1)

    def test_denied_osacompile_cleans_partial_bundle_and_retries_in_checkout(self):
        def compile_with_denial(command, **kwargs):
            self.fake_compile(command)
            if (self.root / "Applications") in Path(command[2]).parents:
                raise subprocess.CalledProcessError(1, command, stderr="osacompile: couldn't write to file: Permission denied")

        with patch.object(Path, "home", return_value=self.root), \
                patch("subprocess.run", side_effect=compile_with_denial) as compile_app:
            destination = review_background.install_app(self.root)
            self.assertEqual(destination, self.root / "PokeDen Review.app")
            self.assertTrue((destination / "Contents/Info.plist").is_file())
            self.assertEqual(compile_app.call_count, 2)
            self.assertEqual(list((self.root / "Applications").iterdir()), [])

    def test_denied_directory_creation_and_explicit_choice(self):
        original_mkdir = Path.mkdir

        def mkdir(path, *args, **kwargs):
            if path == self.root / "Applications":
                raise PermissionError(errno.EACCES, "No access")
            return original_mkdir(path, *args, **kwargs)

        with patch.object(Path, "home", return_value=self.root), patch.object(Path, "mkdir", mkdir), \
                patch("subprocess.run", side_effect=self.fake_compile):
            self.assertEqual(review_background.install_app(self.root), self.root / "PokeDen Review.app")
            with self.assertRaisesRegex(RuntimeError, "without installing"):
                review_background.install_app(self.root, self.root / "Applications")
            directory = self.root / "My apps"
            args = review_mac.options(["--install-app", "--app-dir", str(directory)])
            self.assertEqual(review_background.control(self.root, args), 0)
            self.assertTrue((directory / "PokeDen Review.app").is_dir())
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            review_mac.options(["--app-dir", "."])

    def test_compiler_errors_are_short_and_do_not_expose_the_applescript(self):
        for error, message in [(subprocess.CalledProcessError(1, ["set launcher"], stderr="Syntax error"), "Syntax error"),
                               (subprocess.TimeoutExpired(["set launcher"], 60), "timed out"),
                               (subprocess.CalledProcessError(1, ["set launcher"], stderr="Operation not permitted"),
                                "Cannot write")]:
            with self.subTest(message=message), patch("subprocess.run", side_effect=error) as compile_app, \
                    self.assertRaisesRegex(RuntimeError, message) as caught:
                review_background.install_app(self.root, self.root)
            self.assertNotIn("set launcher", str(caught.exception))
            self.assertEqual(compile_app.call_count, 1)
            self.assertFalse(list(self.root.glob(".pokeden-install-*")))

    def test_app_install_preserves_a_dangling_link(self):
        app = self.root / "PokeDen Review.app"
        app.symlink_to(self.root / "absent")
        with patch("subprocess.run") as compiler, self.assertRaisesRegex(RuntimeError, "already exists"):
            review_background.install_app(self.root, self.root)
        compiler.assert_not_called()
        self.assertTrue(app.is_symlink())
