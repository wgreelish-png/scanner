"""Admit one phone at a time and park extra simulators between XCTest methods."""

from __future__ import annotations

import json
import os
import signal
import subprocess
import tempfile
import time

import review_capacity
from review_progress import BUILD_FAILURE, build_errors

SAMPLE_SECONDS = 10
POLL_SECONDS = 0.25
ADMIT_SAMPLES = 2
PRESSURE_SAMPLES = 2
RECOVERY_SAMPLES = 3


class Admission:
    """A single review always makes progress, even when sampling is unavailable."""

    def __init__(self):
        self.good = self.busy = 0
        self.backing_off = False

    def decide(self, sample, active, pending):
        # Never start two phones from the same capacity reading. A requested
        # pause is pending until the worker has actually reached a checkpoint.
        if pending:
            self.good = self.busy = 0
            return "hold"
        pressure = sample["overloaded"] or sample["limit"] < active
        self.busy = self.busy + 1 if pressure else 0
        healthy = sample["allow"] and not pressure and (not self.backing_off or sample["recovered"])
        self.good = self.good + 1 if healthy else 0
        if self.busy >= PRESSURE_SAMPLES and active > 1:
            self.backing_off = True
            self.busy = 0
            return "park"
        if self.good >= (RECOVERY_SAMPLES if self.backing_off else ADMIT_SAMPLES):
            self.good = 0
            self.backing_off = False
            return "add"
        return "hold"


class Phone:
    """Keep each worker's output independent, including during a capacity probe."""

    def __init__(self, command, root, env, folder, name, extra):
        self.name = name
        self.log = folder / "logs" / (name + ".log")
        self.request = folder / "logs" / (name + ".pause")
        self.ack = folder / "logs" / (name + ".paused")
        self.cancelled = None
        self.extra = extra
        self.offset = 0
        self.partial = b""
        # A pipe could stall Xcode cleanup if the Python parent is interrupted.
        self.stream = tempfile.TemporaryFile(dir=folder / "logs")
        try:
            env = dict(env, SCANNER_REVIEW_KILL_FILE=str(folder / (name + ".kill")))
            self.process = subprocess.Popen(command, cwd=root, env=env,
                                            stdout=self.stream, stderr=subprocess.STDOUT)
        except BaseException:
            self.stream.close()
            raise

    def report(self, line):
        print(f"[{self.name}] {line}", flush=True)
        if line.startswith(BUILD_FAILURE):
            try:
                with self.log.open(encoding="utf-8", errors="replace") as log:
                    for detail in build_errors(log):
                        print(f"[{self.name}] Xcode · {detail}", flush=True)
            except OSError:
                # A missing diagnostic log must not interrupt cleanup or other phones.
                pass

    def cancel(self, action):
        if not self.cancelled:
            # The shell forwards TERM to the active command's supervisor and
            # cleans up its own simulator. Only the supervisor kills the group.
            self.process.terminate()
        if self.cancelled != action:
            self.report(f"{action.title()} requested. Cleaning up this phone.")
            self.cancelled = action

    def drain(self, final=False):
        while True:
            chunk = os.pread(self.stream.fileno(), 65536, self.offset)
            if not chunk:
                break
            self.offset += len(chunk)
            *lines, self.partial = (self.partial + chunk).split(b"\n")
            for line in lines:
                self.report(line.decode(errors="replace").rstrip("\r"))
        if final and self.partial:
            self.report(self.partial.decode(errors="replace"))
            self.partial = b""

    def close(self):
        self.drain(final=True)
        self.stream.close()
        self.request.unlink(missing_ok=True)
        self.ack.unlink(missing_ok=True)


def schedule(root, folder, devices, ceiling, make_command):
    """Run one primary and up to two checkpointed workers under the checkout lock."""
    queue = list(devices)
    running, exits = {}, {}
    maximum = min(ceiling, len(queue))
    serial_request = folder / "serial"
    serial = maximum == 1
    policy = Admission()
    next_sample = 0
    state_path = folder / "logs/scheduler.json"
    sample = dict(limit=maximum, cpu_free=None, memory_free_gib=None, memory_gib=None, cores=None)
    message = ""
    stopped = False

    def stop(signum, frame):
        nonlocal stopped
        stopped = True

    def check_stop():
        nonlocal stopped
        if stopped or (folder / "stop").exists() or (folder / "kill").exists():
            stopped = True
            raise KeyboardInterrupt

    def cancellation(name):
        for action in ("kill", "stop"):
            if (folder / f"{name}.{action}").exists():
                return action
        return None

    def skip_cancelled():
        for name in queue.copy():
            if cancellation(name):
                queue.remove(name)
                exits[name] = 130
                print(f"[{name}] Cancelled before starting.", flush=True)

    def start():
        check_stop()
        skip_cancelled()
        if not queue:
            return
        name = queue.pop(0)
        extra = bool(running)
        command, env = make_command(name, extra)
        phone = Phone(command, root, env, folder, name, extra)
        running[name] = phone
        phone.report(f"Starting the {name} iPhone review.")

    def park_extras(reason):
        changed = False
        for phone in list(running.values())[1:]:
            if phone.extra and not phone.cancelled and not phone.request.exists():
                phone.request.touch()
                phone.report(f"{reason} Pause requested at the next checkpoint.")
                changed = True
        return changed

    def publish():
        paused, pausing = [], []
        for name, phone in running.items():
            if phone.request.exists():
                (paused if phone.ack.exists() else pausing).append(name)
        active = [name for name in running if name not in paused]
        reason = message
        if any(phone.cancelled for phone in running.values()):
            reason = "Cleaning up cancelled jobs. Other phones can keep running."
        elif pausing:
            trigger = "Parallel testing is off." if serial else (
                "High load." if policy.backing_off else "Automatic scheduling is back on.")
            reason = f"{trigger} Extra phones will pause after the current build or test."
        elif serial and running:
            reason = "Running one phone at a time. Remaining phones will continue in order."
        elif paused:
            reason = "Extra phones paused. " + message
        data = dict(sample, mode="serial" if serial else "auto", limit=1 if serial else sample["limit"], message=reason,
                    active=active, waiting=queue, paused=paused, pausing=pausing)
        stage = state_path.with_suffix(".tmp")
        stage.write_text(json.dumps(data) + "\n")
        stage.replace(state_path)
        return paused

    # Defer interruption across Popen and registration. Signal every owned shell
    # before waiting for any one shell's simulator shutdown and delete traps.
    handlers = {sig: signal.signal(sig, stop) for sig in (signal.SIGINT, signal.SIGTERM)}
    try:
        paused = []
        while queue or running:
            check_stop()
            previous_count = len(queue)
            skip_cancelled()
            changed = len(queue) != previous_count
            for name, phone in list(running.items()):
                code = phone.process.poll()
                if code is None:
                    phone.drain()
                    action = cancellation(name)
                    if action and action != phone.cancelled:
                        phone.cancel(action)
                        changed = True
                    continue
                phone.close()
                del running[name]
                if phone.cancelled:
                    code = 137 if phone.cancelled == "kill" else 130
                    phone.report("Phone killed." if code == 137 else "Phone stopped.")
                phone.report(f"Device finished (exit {code}).")
                exits[name] = code
                changed = True
                # A single crashed worker must not cancel the other phones.
                # Only a stop received by the review parent cancels the run.

            now = time.monotonic()
            check_stop()
            requested = maximum == 1 or serial_request.exists()
            if requested != serial:
                serial = requested
                changed = True
                sample.update(limit=maximum)
                print("Parallel testing off. Running one phone at a time." if serial else
                      "Parallel testing on. Checking Mac capacity.", flush=True)
            if changed:
                policy.good = policy.busy = 0
                next_sample = now + SAMPLE_SECONDS
                sample.update(cpu_free=None, memory_free_gib=None)
                message = "Checking capacity before starting more work."
            if not running and queue:
                start()
                changed = True
                next_sample = now + SAMPLE_SECONDS
                message = ("Measuring capacity before starting another phone." if not serial and queue
                           else "Running one phone at a time.")
            if not running:
                break
            if serial and park_extras("Parallel testing off."):
                changed = True
            # Never resume a cancelled worker or assign its build slot while
            # the cleanup trap still owns that phone.
            if any(p.cancelled for p in running.values()):
                if changed:
                    paused = publish()
                time.sleep(POLL_SECONDS)
                continue

            requests = [p for p in running.values() if p.request.exists()]
            # Always resume one if only parked workers remain. Never deadlock
            # waiting for the Mac to go idle or for a failed sensor to recover.
            # In serial mode a later phone may still be finishing its current
            # test. Let it reach a checkpoint before waking a parked phone.
            if len(requests) == len(running) and (not serial or not requests[0].ack.exists()
                                                  or all(p.ack.exists() for p in requests)):
                requests[0].request.unlink(missing_ok=True)
                requests[0].report("Continuing as the only active phone.")
                changed = True
                policy.good = policy.busy = 0
                next_sample = now + SAMPLE_SECONDS
                message = "Continuing one phone."
            elif now >= next_sample:
                next_sample = now + SAMPLE_SECONDS
                changed = True
                if not serial and (queue or len(running) > 1):
                    active_count = len(running) - len(requests)
                    sample = review_capacity.assess(active_count, maximum)
                    check_stop()
                    # A sample can take seconds. Never start or resume a phone
                    # on a reading collected before the switch was turned off.
                    if serial_request.exists() or any(
                            p.process.poll() is not None or cancellation(p.name) for p in running.values()):
                        continue
                    action = policy.decide(sample, active_count, any(not p.ack.exists() for p in requests))
                    message = sample["message"]
                    if action == "park":
                        park_extras("High load.")
                    elif action == "add" and active_count < min(maximum, sample["limit"]):
                        if requests:
                            requests[0].request.unlink(missing_ok=True)
                            requests[0].report("Capacity recovered. Resume requested.")
                            message = "Capacity recovered. Resuming one phone."
                        elif queue:
                            start()
                            message = "Started another phone. Checking the new load."
                    elif policy.good and (queue or requests):
                        message = "Waiting for sustained spare capacity."
                else:
                    message = "Running one phone at a time." if serial else "Finishing the last phone."

            if changed or any(p.ack.exists() != (p.name in paused) for p in running.values() if p.request.exists()):
                paused = publish()
            time.sleep(POLL_SECONDS)
        check_stop()
        return exits
    finally:
        try:
            for phone in running.values():
                if not phone.cancelled and phone.process.poll() is None:
                    phone.process.terminate()
            for phone in running.values():
                phone.process.wait()
                phone.close()
            running.clear()
            sample.update(cpu_free=None, memory_free_gib=None)
            message = "Phone reviews stopped." if stopped else "Phone reviews finished."
            publish()
        finally:
            for sig, handler in handlers.items():
                signal.signal(sig, handler)
