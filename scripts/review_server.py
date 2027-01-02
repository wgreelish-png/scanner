"""Loopback dashboard and run-scoped controls for the latest detached review."""

from __future__ import annotations

import fcntl
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import math
import os
from pathlib import Path
import re
import secrets
import shutil
import subprocess
import sys
import time
import traceback
from urllib.parse import urlsplit

import review_retry
from review_diagnostics import DIAGNOSTIC
from review_progress import progress, runner_line
from ui_review_capture import SCOPES, screens

ROOT = Path(__file__).resolve().parents[1]
PORT = 8765
CACHE = Path(".build/SimulatorReview")
VIEWER_IDLE = 3600
SCHEDULER_MAX_AGE = 90
CONTROL_TOKEN = secrets.token_urlsafe(32)
PHONES = ("compact", "standard", "large")
LOG_NAME = r"logs/(?:review|compact|standard|large)\.log"
SCREEN = r"(?:compact|standard|large)/(?:light|dark)/[0-9]{2,3}-[a-z0-9-]+\.png"
ARTIFACT = re.compile(rf"{LOG_NAME}|captures/{SCREEN}|gallery/(?:index\.html|{DIAGNOSTIC}|(?:comparison/)?{SCREEN})|PokeDen-UI-Review\.zip")
TYPES = {".log": "text/plain; charset=utf-8", ".png": "image/png", ".html": "text/html; charset=utf-8",
         ".txt": "text/plain; charset=utf-8", ".json": "application/json; charset=utf-8",
         ".zip": "application/zip"}


def saved_run(root, name):
    if re.fullmatch(r"[0-9]{8}-[0-9]{6}-[A-Za-z0-9_.-]+", name):
        folder = root / "ReviewGallery" / name
        if folder.resolve() == folder and regular(folder, "logs/run.json"):
            return folder
    raise RuntimeError("Unknown background review. Use its folder name from ReviewGallery.")


def latest(root):
    try:
        return saved_run(root, (root / CACHE / "latest").read_text().strip())
    except FileNotFoundError:
        pass
    raise RuntimeError("No saved background review. Start one with ./review.command.")


def active(root):
    with (root / CACHE / "review.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_SH | fcntl.LOCK_NB)
        except BlockingIOError:
            return True
    return False


def regular(folder, relative):
    path = folder / relative
    return path.is_file() and path.resolve() == path


def scheduler_snapshot(folder, devices):
    """Capacity data is optional. Never let an old or invalid sample hide test results."""
    path = folder / "logs/scheduler.json"
    try:
        if (folder / "stop").exists() or (folder / "kill").exists() or not regular(folder, "logs/scheduler.json"):
            return None
        if time.time() - path.stat().st_mtime > SCHEDULER_MAX_AGE:
            return None
        sample = json.loads(path.read_text())
        if not isinstance(sample, dict) or sample.get("mode") not in ("auto", "serial"):
            return None
        if type(sample.get("limit")) is not int or sample["limit"] < 1:
            return None
        result = dict(mode=sample["mode"], limit=sample["limit"], message=str(sample.get("message", ""))[:400])
        for key in ("active", "waiting", "paused", "pausing"):
            values = sample.get(key, [])
            if not isinstance(values, list):
                return None
            result[key] = [device for device in devices if device in values]
        for key in ("cpu_free", "memory_free_gib", "memory_gib", "cores"):
            value = sample.get(key)
            result[key] = value if type(value) in (int, float) and math.isfinite(value) else None
        return result
    except (OSError, ValueError, OverflowError):
        return None


def read_manifest(folder):
    if not regular(folder, "logs/run.json"):
        raise ValueError("Invalid review manifest")
    return json.loads((folder / "logs/run.json").read_text())


def controls(folder, state, scheduler):
    # The dashboard may have been reopened over an older worker or saved run.
    if state.get("control_version") != 1 or state.get("finished") or state.get("status") != "running":
        return None

    def requested(prefix):
        if (folder / (prefix + "kill")).exists():
            return "killing"
        if (folder / (prefix + "stop")).exists():
            return "stopping"
        return "ready"

    jobs = {"all": requested("")}
    if scheduler and jobs["all"] == "ready":
        for name in scheduler["active"] + scheduler["paused"] + scheduler["waiting"]:
            if name in PHONES:
                jobs[name] = requested(name + ".")
        if len(jobs) == 1:  # All phone jobs finished. Leave packaging alone.
            return None
    result = dict(run=folder.name, jobs=jobs, token=CONTROL_TOKEN)
    # Only new workers watch this run's scheduling preference. An explicit
    # --max-parallel 1 remains a hard ceiling, even after a dashboard refresh.
    remaining = len(jobs) - 1 if scheduler else len(state["devices"])
    if jobs["all"] == "ready" and state.get("max_parallel") in (2, 3) and remaining > 1:
        result["parallel"] = not (folder / "serial").exists()
    return result


def request_control(root, run, target, action):
    # A delayed confirmation must never apply to the next review. Resolve the
    # path from the checkout, never from a browser-supplied path or process ID.
    if (target not in ("all", *PHONES) or action not in ("stop", "kill", "serial", "auto")
            or (action in ("serial", "auto") and target != "all")):
        raise ValueError("Unknown job or action.")
    folder = latest(root)
    if run != folder.name or not active(root):
        raise RuntimeError("That review is no longer active. Refresh the page.")
    state = read_manifest(folder)
    scheduler = scheduler_snapshot(folder, state["devices"])
    available = controls(folder, state, scheduler)
    current = available and available["jobs"].get(target)
    if current != "ready" and not (current == "stopping" and action == "kill"):
        raise RuntimeError("This job has already changed. Check the latest status.")
    if action in ("serial", "auto"):
        if "parallel" not in available:
            raise RuntimeError("This review does not support changing parallel testing.")
        preference = folder / "serial"
        try:
            if action == "serial":
                preference.touch(exist_ok=False)
                return "Parallel testing off for this review. Extra phones pause at the next checkpoint."
            preference.unlink()
            return "Parallel testing on for this review. Additional phones start when resources allow."
        except (FileExistsError, FileNotFoundError):
            raise RuntimeError("Parallel testing already changed. Check the latest setting.") from None
    if action == "kill" and scheduler and target in scheduler["waiting"]:
        raise RuntimeError("This phone is queued. Use Stop to remove it.")
    marker = action if target == "all" else f"{target}.{action}"
    try:
        (folder / marker).touch(exist_ok=False)
    except FileExistsError:
        raise RuntimeError("A request for this job is already pending.") from None
    label = "the entire review" if target == "all" else f"the {target} iPhone"
    return f"{action.title()} requested for {label}."


def latest_name(root):
    return latest(root).name if (root / CACHE / "latest").exists() else ""


def list_phones(root, run):
    if active(root) or latest_name(root) != run:
        raise RuntimeError("The review changed. Reopen Choose phones after it finishes.")
    # Run discovery outside the HTTP thread. The bounded simctl runner uses signal handlers.
    result = subprocess.run([sys.executable, "scripts/prepare_ui_simulator.py", "phones"], cwd=root,
                            capture_output=True, text=True, errors="replace", timeout=640)
    if result.returncode:
        raise RuntimeError((result.stderr.strip() or "Could not list Xcode simulators.").splitlines()[0][:500])
    return dict(phones=json.loads(result.stdout), scopes={scope: len(screens(scope)) for scope in SCOPES})


def start_review(root, run, scope, phones, parallel):
    import review_mac

    if (scope not in SCOPES or type(parallel) is not bool or not isinstance(phones, list)
            or not 1 <= len(phones) <= len(PHONES)
            or not all(isinstance(p, str) and "@" in p for p in phones)):
        raise ValueError
    # Only known model/runtime pairs reach argparse. No free-form command or paths from the page.
    selected = review_mac.chosen_phones(phones)
    argv = [scope, "--no-open", "--max-parallel", "3" if parallel else "1"]
    for phone in selected.values():
        argv.extend(["--phone", phone])
    return launch_review(root, run, argv)


def launch_review(root, run, argv):
    import review_background
    import review_mac

    try:
        args = review_mac.options(argv)
        with (root / CACHE / "review.lock").open("a") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise RuntimeError("A review is already running in this checkout.") from None
            if latest_name(root) != run:
                raise RuntimeError("The review changed. Refresh the dashboard.")
            if args.retry_failed is not None:
                review_mac.prepare_retry(root, args)
            review_background.start(root, args, argv, lock, from_dashboard=True)
    except (ValueError, OSError, SystemExit) as exc:
        # The request already passed validation. Keep launcher failures separate
        # from malformed phone selections and record details only on this Mac.
        traceback.print_exc()
        raise RuntimeError("Could not start the review. See .build/SimulatorReview/dashboard.log for details.") from exc
    return "Review started."


def read_results(folder, *, running):
    """Read the same XCTest records for a retry and the live dashboard."""
    state = read_manifest(folder)
    if not state.get("finished") and not running:
        # A shutdown or forced exit may have left only the logs.
        state.update(status="interrupted", message="Runner exited before writing a final result.",
                     finished=(folder / "logs/review.log").stat().st_mtime)
    finished = bool(state.get("finished"))
    devices = {d: d.title() + " iPhone" for d in state["devices"]}
    state["elapsed"] = max(0, int(state.get("finished", time.time()) - state["started"]))
    logs = {}
    for device in ("review", *devices):
        path = f"logs/{device}.log"
        if re.fullmatch(LOG_NAME, path) and regular(folder, path):
            logs[device] = (folder / path).read_text(encoding="utf-8", errors="replace")
    lines = logs.pop("review", "").splitlines()
    current = None
    unavailable = []
    for raw in lines:
        device, line = runner_line(raw)
        if match := re.fullmatch(r"Binder screenshots use the (\w+) replay\.", line):
            state.setdefault("binder_page", match[1])
        elif line.startswith("Unavailable simulators: "):
            unavailable = line.split(": ", 1)[1].split(", ")
        elif device is None and line.startswith("Starting the "):
            current = line.split(" ")[2]
        elif (device or current) in devices and line.startswith("Dedicated UI simulator: "):
            devices[device or current] = line.split(": ", 1)[1]
        elif match := re.match(r"(?:Target )?(large|compact|standard) · (iPhone .+? · iOS [\d.]+)", line):
            if match[1] in devices:
                devices[match[1]] = match[2]
    rows = progress(devices, state["appearances"], state["expected"], lines, logs, finished, unavailable,
                    expected_by_row=state.get("expected_by_row"))
    state.update(devices=devices, rows=rows)
    return state, lines, logs


def snapshot(root):
    if not (root / CACHE / "latest").exists():
        return dict(status="idle", launcher=None if active(root) else dict(run="", token=CONTROL_TOKEN))
    folder = latest(root)
    prefix = f"/run/{folder.name}/"
    state, lines, logs = read_results(folder, running=active(root))
    finished = bool(state.get("finished"))
    devices, rows = state["devices"], state["rows"]
    state["scheduler"] = None if finished or state["status"] != "running" else scheduler_snapshot(folder, devices)
    state["controls"] = controls(folder, state, state["scheduler"])
    state["launcher"] = dict(run=folder.name, token=CONTROL_TOKEN) if finished and not active(root) else None
    if state["launcher"]:
        try:
            count = review_retry.count(review_retry.remaining(state))
            if count:
                state["launcher"]["retry_count"] = count
        except (OSError, ValueError, TypeError, KeyError):
            # An incomplete checkout must not prevent viewing saved results.
            pass
    published = finished and regular(folder, "gallery/index.html")
    for row in rows:
        side = f"{row['device']}/{row['appearance']}"
        base = "gallery" if published else "captures"
        row["images"] = {}
        if row["confirmed"] is not None or finished:
            expected = row.get("expected", state["expected"])
            for slug in expected:
                relative = f"{base}/{side}/{slug}.png"
                if ARTIFACT.fullmatch(relative) and regular(folder, relative):
                    row["images"][slug] = prefix + relative
            if published and row["confirmed"] is not None and len(row["images"]) < row["confirmed"]:
                row.update(status="failed", stage="Incomplete gallery", confirmed=len(row["images"]),
                           missing=sorted(set(expected) - row["images"].keys()))
    archive = "PokeDen-UI-Review.zip"
    state.update(log=prefix + "logs/review.log",
                 logs={d: prefix + f"logs/{d}.log" for d in logs},
                 tail=[line[:800] for line in lines[-100:] if line.strip()],
                 gallery=prefix + "gallery/index.html" if published else None,
                 archive=prefix + archive if finished and regular(folder, archive) and
                         any(line.startswith("ZIP      ") for line in lines) else None)
    return state


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def setup(self):
        super().setup()
        self.connection.settimeout(10)

    def headers_for(self, mime, size, status=200):
        self.send_response(status)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(size))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "same-origin")
        self.send_header("Cross-Origin-Resource-Policy", "same-origin")
        self.send_header("Content-Security-Policy", "default-src 'none'; connect-src 'self'; "
                         "style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src 'self' data:; "
                         "frame-ancestors 'none'; base-uri 'none'; form-action 'none'")
        self.end_headers()

    def local_host(self):
        port = self.server.server_port
        hosts = self.headers.get_all("Host", [])
        if len(hosts) == 1 and hosts[0].lower() in (f"127.0.0.1:{port}", f"localhost:{port}"):
            return hosts[0].lower()

    def json_reply(self, status, body):
        data = json.dumps(body).encode()
        self.headers_for("application/json; charset=utf-8", len(data), status)
        self.wfile.write(data)

    def reply(self, status, message):
        self.json_reply(status, dict(message=message))

    def do_POST(self):
        if self.path not in ("/api/control", "/api/phones", "/api/start", "/api/retry"):
            return self.reply(404, "Unknown dashboard action.")
        host = self.local_host()
        if (not host or self.headers.get_all("Origin") != ["http://" + host]
                or self.headers.get("Sec-Fetch-Site", "same-origin") != "same-origin"
                or self.headers.get_all("X-Review-Token") != [CONTROL_TOKEN]):
            return self.reply(403, "Reopen the local dashboard to control this review.")
        lengths = self.headers.get_all("Content-Length", [])
        if (self.headers.get_content_type() != "application/json" or "Transfer-Encoding" in self.headers
                or len(lengths) != 1 or not re.fullmatch(r"[1-9][0-9]{0,3}", lengths[0]) or int(lengths[0]) > 1024):
            return self.reply(400, "Expected a small JSON request.")
        try:
            data = json.loads(self.rfile.read(int(lengths[0])))
            if not isinstance(data, dict) or not isinstance(data.get("run"), str):
                raise ValueError
            if self.path == "/api/phones" and set(data) == {"run"}:
                return self.json_reply(200, list_phones(self.server.root, **data))
            if self.path == "/api/retry" and set(data) == {"run"} and data["run"]:
                message = launch_review(self.server.root, data["run"], ["--retry-failed", "--no-open"])
            elif self.path == "/api/start" and set(data) == {"run", "scope", "phones", "parallel"}:
                message = start_review(self.server.root, **data)
            elif self.path == "/api/control" and set(data) == {"run", "target", "action"} and all(
                    isinstance(item, str) for item in data.values()):
                message = request_control(self.server.root, **data)
            else:
                raise ValueError
        except (ValueError, RecursionError):
            return self.reply(400, "Invalid review, job or action.")
        except subprocess.TimeoutExpired:
            return self.reply(409, "Xcode took too long to list simulators. Check Xcode and try again.")
        except RuntimeError as exc:
            return self.reply(409, str(exc))
        except (OSError, KeyError, TypeError):
            return self.reply(409, "Could not request a change. Check the latest review.")
        self.server.last_access = time.monotonic()
        self.reply(202, message)

    def do_GET(self):
        home = self.path == "/" and self.headers.get("Sec-Fetch-Mode") == "navigate"
        if (not self.local_host()
                or (not home and self.headers.get("Sec-Fetch-Site", "none") not in ("none", "same-origin"))):
            self.send_error(403)
            return
        root = self.server.root
        try:
            route = urlsplit(self.path).path
            if route == "/api/status":
                data = json.dumps(snapshot(root)).encode()
                self.headers_for("application/json; charset=utf-8", len(data))
                self.wfile.write(data)
            else:
                if route == "/":
                    path = root / "scripts/review_dashboard.html"
                else:
                    folder = latest(root)
                    prefix = f"/run/{folder.name}/"
                    name = route[len(prefix):]
                    if not route.startswith(prefix) or not ARTIFACT.fullmatch(name):
                        self.send_error(404)
                        return
                    # Successful reviews discard original captures after packaging.
                    # Keep any preview links already on screen valid across that switch.
                    if name.startswith("captures/") and (folder / "complete").is_file():
                        name = name.replace("captures/", "gallery/", 1)
                    if not regular(folder, name):
                        self.send_error(404)
                        return
                    path = folder / name
                with path.open("rb") as data:
                    size = os.fstat(data.fileno()).st_size
                    self.headers_for(TYPES[path.suffix], size)
                    shutil.copyfileobj(data, self.wfile, 65536)
            self.server.last_access = time.monotonic()
        except (BrokenPipeError, ConnectionResetError, TimeoutError):
            pass
        except (OSError, RuntimeError, ValueError, KeyError, IndexError):
            self.send_error(404, "Review unavailable")


def serve(root, port=PORT):
    cache = root / CACHE
    # Older viewers cannot serve diagnostics from a gallery. Let them finish
    # active reviews on their own ports.
    with (cache / "dashboard-v8.lock").open("a+") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            for _ in range(40):
                lock.seek(0)
                line = lock.read().strip()
                if line.isdigit():
                    print(line, flush=True)
                    return
                time.sleep(0.05)
            raise RuntimeError("Could not connect to the current dashboard.")
        lock.truncate(0)
        try:
            server = ThreadingHTTPServer(("127.0.0.1", port), Handler)
        except OSError:
            server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        with server:
            server.root = root
            server.last_access = time.monotonic()
            server.timeout = 2
            lock.write(str(server.server_port))
            lock.flush()
            print(server.server_port, flush=True)
            # Release the launcher's port pipe, keeping stdout usable for
            # argparse's terminal detection when a review starts later.
            with open(os.devnull, "wb") as sink:
                os.dup2(sink.fileno(), sys.stdout.fileno())
            while True:
                server.handle_request()
                if time.monotonic() - server.last_access > VIEWER_IDLE:
                    if not active(root):
                        break
                    server.last_access = time.monotonic()
            lock.truncate(0)


if __name__ == "__main__":
    serve(ROOT)
