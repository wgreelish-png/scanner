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

    def request(self, path, status=200, headers=None, method="GET"):
        connection = HTTPConnection(*self.viewer.server_address, timeout=3)
        try:
            connection.request(method, path, headers=headers or {})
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

    def test_read_only_loopback_paths_and_disappeared_runner(self):
        result = json.loads(self.request("/api/status", headers={"Host": f"localhost:{self.viewer.server_port}"}))
        self.assertEqual(result["status"], "interrupted")
        self.assertEqual(result["rows"][0]["status"], "interrupted")
        self.request("/api/status", 403, {"Host": "outside.example"})
        self.request("/api/status", 403, {"Sec-Fetch-Site": "cross-site"})
        self.request("/", 501, method="POST")
        (self.files / "large.log").symlink_to(self.root / "scripts/review_dashboard.html")
        for suffix in ("logs/large.log", "logs/run.json", "logs/../logs/run.json", "%2e%2e/", "stop", ""):
            self.request(f"/run/{self.run.name}/{suffix}", 404)
        (self.cache / "latest").write_text("../")
        self.request("/api/status", 404)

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
            self.assertIn("full --testers --ios 27.0", command[-1])
            self.assertIn("--dashboard", command[-1])
            self.assertIn("--stop", command[-1])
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
