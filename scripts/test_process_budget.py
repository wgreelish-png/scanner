"""Portable real-process regressions for deadlines and cancellation ownership."""
import contextlib
import io
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import unittest
import process_budget


class ProcessBudgetTests(unittest.TestCase):
    def test_validation(self):
        for value in (0, -1, 'nan', 'inf', 86401):
            with self.assertRaises(ValueError):
                process_budget.seconds(value)

    def test_exit_status(self):
        result = process_budget.run([sys.executable, '-c', 'raise SystemExit(19)'], timeout=2)
        self.assertEqual(result.returncode, 19)

    def test_inherited_output_pipe_is_bounded(self):
        code = 'import subprocess,sys; subprocess.Popen([sys.executable,"-c","import time; time.sleep(60)"])'
        start = time.monotonic()
        with self.assertRaises(subprocess.TimeoutExpired):
            process_budget.run([sys.executable, '-c', code], timeout=.2, capture_output=True)
        self.assertLess(time.monotonic() - start, 3)

    def test_silent_command_times_out_and_keeps_its_log(self):
        code = 'import time; print("Test case started", flush=True); time.sleep(60)'
        with tempfile.TemporaryFile(mode='w+') as log:
            start = time.monotonic()
            with self.assertRaises(process_budget.OutputStalled):
                process_budget.run([sys.executable, '-c', code], timeout=6, idle_timeout=1,
                                   stdout=log, stderr=subprocess.STDOUT)
            self.assertLess(time.monotonic() - start, 5)
            log.seek(0)
            self.assertEqual(log.read(), 'Test case started\n')

    def test_log_progress_renews_idle_but_not_total_budget(self):
        worker = 'import time;\nfor index in range({iterations}):\n print(index, flush=True); time.sleep(.1)'
        with tempfile.TemporaryFile(mode='w+') as log:
            result = process_budget.run([sys.executable, '-c', worker.format(iterations=12)],
                                        timeout=5, idle_timeout=1, stdout=log, stderr=subprocess.STDOUT)
            self.assertEqual(result.returncode, 0)
            log.seek(0)
            self.assertEqual(log.read().splitlines(), [str(index) for index in range(12)])

            with self.assertRaises(subprocess.TimeoutExpired) as timed_out:
                process_budget.run([sys.executable, '-c', worker.format(iterations=600)],
                                   timeout=1.25, idle_timeout=1, stdout=log, stderr=subprocess.STDOUT)
            self.assertNotIsInstance(timed_out.exception, process_budget.OutputStalled)

    def test_live_progress_is_bounded_and_never_echoes_raw_log_text(self):
        with tempfile.TemporaryFile(mode="w+") as log, contextlib.redirect_stdout(io.StringIO()) as reports:
            log.write("PokeDen review 20-my-lists saved\n")
            log.flush()
            with self.assertRaises(subprocess.TimeoutExpired) as timed_out:
                process_budget.run([sys.executable, "-c",
                    'import time; print("SwiftCompile secret/path", flush=True); time.sleep(60)'],
                    timeout=1.5, progress_seconds=.1, stdout=log, stderr=subprocess.STDOUT)
            self.assertNotIsInstance(timed_out.exception, process_budget.OutputStalled)
            self.assertIn("SwiftCompile", reports.getvalue())
            self.assertIn("since log growth", reports.getvalue())
            self.assertNotIn("secret/path", reports.getvalue())
            self.assertNotIn("20-my-lists", reports.getvalue())
            log.seek(0)
            self.assertEqual(log.read().splitlines(), ["PokeDen review 20-my-lists saved", "SwiftCompile secret/path"])

    def test_reporting_never_renews_the_xctest_idle_limit(self):
        with tempfile.TemporaryFile(mode="w+") as log, contextlib.redirect_stdout(io.StringIO()) as reports:
            with self.assertRaises(process_budget.OutputStalled):
                process_budget.run([sys.executable, "-c",
                    'import time; print("PokeDen review 14-binder-page audit", flush=True); time.sleep(60)'],
                    timeout=6, idle_timeout=1.5, progress_seconds=.1, stdout=log, stderr=subprocess.STDOUT)
            self.assertIn("14-binder-page audit", reports.getvalue())

    def test_signals_kill_only_owned_children(self):
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / 'ready'
            survivor = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)'])
            try:
                for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
                    marker.unlink(missing_ok=True)
                    code = ('import signal,time,pathlib; signal.signal(signal.SIGTERM,signal.SIG_IGN); '
                            f'pathlib.Path({str(marker)!r}).write_text("ready"); time.sleep(60)')
                    runner = subprocess.Popen([sys.executable, str(Path(process_budget.__file__)),
                                               '--seconds', '60', '--', sys.executable, '-c', code])
                    try:
                        deadline = time.monotonic() + 3
                        while not marker.exists() and time.monotonic() < deadline:
                            time.sleep(.01)
                        self.assertTrue(marker.exists())
                        runner.send_signal(sig)
                        self.assertEqual(runner.wait(timeout=3), 128 + sig)
                        self.assertIsNone(survivor.poll())
                    finally:
                        if runner.poll() is None:
                            runner.kill(); runner.wait()
            finally:
                survivor.kill(); survivor.wait()

    def test_force_request_interrupts_grace_only_for_the_selected_review_job(self):
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            child = """
import pathlib, signal, time
signal.signal(signal.SIGTERM, lambda *_: pathlib.Path('received').touch())
pathlib.Path('ready').touch()
time.sleep(30)
"""
            for force in ("large.kill", "kill"):
                with self.subTest(force=force):
                    (folder / "standard.kill").touch()
                    runner = subprocess.Popen(
                        [sys.executable, str(Path(process_budget.__file__).resolve()), "--seconds", "15", "--",
                         sys.executable, "-c", child], cwd=folder,
                        env=dict(os.environ, SCANNER_REVIEW_KILL_FILE=str(folder / "large.kill")))
                    try:
                        for marker in ("ready", "received"):
                            deadline = time.monotonic() + 3
                            while not (folder / marker).exists() and time.monotonic() < deadline:
                                time.sleep(.01)
                            self.assertTrue((folder / marker).exists())
                            if marker == "ready":
                                runner.terminate()
                        with self.assertRaises(subprocess.TimeoutExpired):
                            runner.wait(timeout=.15)
                        (folder / force).touch()
                        self.assertEqual(runner.wait(timeout=2), 143)
                    finally:
                        if runner.poll() is None:
                            (folder / force).touch()
                            runner.terminate()
                            runner.wait(timeout=6)
                        for name in ("ready", "received", force):
                            (folder / name).unlink(missing_ok=True)


if __name__ == '__main__':
    unittest.main()
