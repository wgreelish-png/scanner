"""Read-only, loopback-only viewer for the latest detached review in one checkout."""

from __future__ import annotations

import fcntl
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import math
import os
from pathlib import Path
import re
import shutil
import sys
import time
from urllib.parse import urlsplit

from review_progress import progress, runner_line

ROOT = Path(__file__).resolve().parents[1]
PORT = 8765
CACHE = Path(".build/SimulatorReview")
VIEWER_IDLE = 3600
SCHEDULER_MAX_AGE = 90
LOG_NAME = r"logs/(?:review|compact|standard|large)\.log"
SCREEN = r"(?:compact|standard|large)/(?:light|dark)/[0-9]{2}-[a-z0-9-]+\.png"
ARTIFACT = re.compile(rf"{LOG_NAME}|captures/{SCREEN}|gallery/(?:index\.html|(?:comparison/)?{SCREEN})|PokeDen-UI-Review\.zip")
TYPES = {".log": "text/plain; charset=utf-8", ".png": "image/png", ".html": "text/html; charset=utf-8",
         ".zip": "application/zip"}


def latest(root):
    try:
        name = (root / CACHE / "latest").read_text().strip()
        if re.fullmatch(r"[0-9]{8}-[0-9]{6}-[A-Za-z0-9_.-]+", name):
            folder = root / "ReviewGallery" / name
            if folder.resolve() == folder and (folder / "logs/run.json").is_file():
                return folder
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
        if (folder / "stop").exists() or not regular(folder, "logs/scheduler.json"):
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


def snapshot(root):
    folder = latest(root)
    if not regular(folder, "logs/run.json"):
        raise ValueError("Invalid review manifest")
    state = json.loads((folder / "logs/run.json").read_text())
    prefix = f"/run/{folder.name}/"
    if not state.get("finished") and not active(root):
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
        if line.startswith("Unavailable simulators: "):
            unavailable = line.split(": ", 1)[1].split(", ")
        elif device is None and line.startswith("Starting the "):
            current = line.split(" ")[2]
        elif (device or current) in devices and line.startswith("Dedicated UI simulator: "):
            devices[device or current] = line.split(": ", 1)[1]
        elif match := re.match(r"(?:Target )?(large|compact|standard) · (iPhone .+? · iOS [\d.]+)", line):
            if match[1] in devices:
                devices[match[1]] = match[2]
    rows = progress(devices, state["appearances"], state["expected"], lines, logs, finished, unavailable)
    state["scheduler"] = None if finished or state["status"] != "running" else scheduler_snapshot(folder, devices)
    published = finished and regular(folder, "gallery/index.html")
    for row in rows:
        side = f"{row['device']}/{row['appearance']}"
        base = "gallery" if published else "captures"
        row["images"] = {}
        if row["confirmed"] is not None or finished:
            for slug in state["expected"]:
                relative = f"{base}/{side}/{slug}.png"
                if ARTIFACT.fullmatch(relative) and regular(folder, relative):
                    row["images"][slug] = prefix + relative
            if published and row["confirmed"] is not None and len(row["images"]) < row["confirmed"]:
                row.update(status="failed", stage="Incomplete gallery", confirmed=len(row["images"]),
                           missing=sorted(set(state["expected"]) - row["images"].keys()))
    archive = "PokeDen-UI-Review.zip"
    state.update(devices=devices, rows=rows, log=prefix + "logs/review.log",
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

    def headers_for(self, mime, size):
        self.send_response(200)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(size))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Cross-Origin-Resource-Policy", "same-origin")
        self.send_header("Content-Security-Policy", "default-src 'none'; connect-src 'self'; "
                         "style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src 'self' data:; "
                         "frame-ancestors 'none'; base-uri 'none'; form-action 'none'")
        self.end_headers()

    def do_GET(self):
        port = self.server.server_port
        home = self.path == "/" and self.headers.get("Sec-Fetch-Mode") == "navigate"
        if (self.headers.get("Host", "").lower() not in (f"127.0.0.1:{port}", f"localhost:{port}")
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
    # Don't reuse a viewer from before the multi-phone log format. An older
    # process can finish its idle timeout on its own port without being killed.
    with (cache / "dashboard-v2.lock").open("a+") as lock:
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
            # The launching terminal owns the pipe. Do not retain it.
            sys.stdout.close()
            while True:
                server.handle_request()
                if time.monotonic() - server.last_access > VIEWER_IDLE:
                    if not active(root):
                        break
                    server.last_access = time.monotonic()
            lock.truncate(0)


if __name__ == "__main__":
    serve(ROOT)
