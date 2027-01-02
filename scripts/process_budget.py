#!/usr/bin/env python3
"""Bound an owned command and its process group, including inherited output pipes."""
from __future__ import annotations
import argparse
import math
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import time


def seconds(value):
    value = float(value)
    if not math.isfinite(value) or value <= 0 or value > 86400:
        raise ValueError("Command budgets must be finite seconds in (0, 86400].")
    return value


class OutputStalled(subprocess.TimeoutExpired):
    """The command survived without writing to its dedicated log."""


def progress_marker(output, start, size):
    """Show only known Xcode stages or synthetic review IDs, never raw log lines."""
    offset = max(start, size - 65536)
    if size <= offset:
        return ""
    try:
        tail = os.pread(output.fileno(), size - offset, offset).decode(errors="replace")
    except OSError:
        return ""
    for line in reversed(tail.splitlines()):
        screen = re.search(r"\bPokeDen review ([0-9]{2,3}-[a-z0-9-]{1,64}) (capture|audit|saved)\b", line)
        if screen:
            return f" · {screen[1]} {screen[2]}"
        case = re.search(r"\b(Review(?:Workflow|Seller|Explorer|Show)UITests) (test[A-Za-z0-9_]+)\]", line)
        if case:
            return f" · {case[1]}.{case[2]}"
        stage = re.match(r"(SwiftCompile|SwiftDriver|SwiftEmitModule|CompileSwift|CompileAssetCatalog|Ld|CodeSign|Test Suite)\b", line)
        if stage:
            return " · " + stage[1]
    return ""


def wait_with_output_budget(process, arguments, timeout, output, idle_timeout, initial_size, progress_seconds=None):
    started = last_written = time.monotonic()
    next_report = started + progress_seconds if progress_seconds else math.inf
    previous_size = initial_size
    marker = ""
    while process.poll() is None:
        now = time.monotonic()
        size = os.fstat(output.fileno()).st_size
        if size != previous_size:
            previous_size = size
            last_written = now
        total_remaining = started + timeout - now
        idle_remaining = last_written + idle_timeout - now if idle_timeout else math.inf
        if total_remaining <= 0:
            raise subprocess.TimeoutExpired(arguments, timeout)
        if idle_remaining <= 0:
            raise OutputStalled(arguments, idle_timeout)
        if now >= next_report:
            marker = progress_marker(output, initial_size, size) or marker
            print(f"Xcode · {int(now - started)}s of {timeout:g}s · {size - initial_size:,} log bytes"
                  f" · {int(now - last_written)}s since log growth{marker}", flush=True)
            next_report = now + progress_seconds
        try:
            process.wait(timeout=min(1.0, total_remaining, idle_remaining, next_report - now))
        except subprocess.TimeoutExpired:
            continue


def run(arguments, *, timeout, check=False, text=True, capture_output=False, idle_timeout=None,
        progress_seconds=None, **kwargs):
    timeout = seconds(timeout)
    output = kwargs.get("stdout")
    if idle_timeout is not None:
        idle_timeout = seconds(idle_timeout)
    if progress_seconds is not None:
        progress_seconds = seconds(progress_seconds)
    monitor = idle_timeout is not None or progress_seconds is not None
    if monitor:
        if output is None or capture_output or kwargs.get("stderr") != subprocess.STDOUT:
            raise ValueError("Progress monitoring requires command output redirected to one log file.")
        initial_size = os.fstat(output.fileno()).st_size
    process = None
    previous = {}
    pending = None

    def interrupted(signum, frame):
        nonlocal pending
        if pending is not None:
            return
        pending = signum
        # A cancellation can land while Popen is still setting up the group.
        # Register the child before unwinding so the cleanup owns it.
        if process is None:
            return
        raise SystemExit(128 + signum)

    def kill_group(sig):
        if process is not None:
            try:
                os.killpg(process.pid, sig)
            except ProcessLookupError:
                pass

    try:
        for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            previous[sig] = signal.signal(sig, interrupted)
        process = subprocess.Popen(arguments, start_new_session=True, text=text,
                                   **({"stdout": subprocess.PIPE, "stderr": subprocess.PIPE} if capture_output else {}), **kwargs)
        if pending is not None:
            raise SystemExit(128 + pending)
        if not monitor:
            stdout, stderr = process.communicate(timeout=timeout)
        else:
            wait_with_output_budget(process, arguments, timeout, output, idle_timeout, initial_size, progress_seconds)
            stdout, stderr = None, None
        result = subprocess.CompletedProcess(arguments, process.returncode, stdout, stderr)
        if check:
            result.check_returncode()
        return result
    finally:
        # A local Stop gives the command a chance to flush its output. A Kill
        # skips (or interrupts) that grace period without killing the shell
        # responsible for deleting the simulator. Timeouts and CI never wait.
        try:
            try:
                force = os.environ.get("SCANNER_REVIEW_KILL_FILE")
                if pending == signal.SIGTERM and force and process is not None:
                    marker = Path(force)
                    deadline = time.monotonic() + 5
                    if not (marker.exists() or (marker.parent / "kill").exists()):
                        kill_group(signal.SIGTERM)
                        while process.poll() is None and time.monotonic() < deadline:
                            if marker.exists() or (marker.parent / "kill").exists():
                                break
                            time.sleep(.05)
            finally:
                # A child may exit leaving other members of its group behind.
                kill_group(signal.SIGKILL)
            if process is not None:
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    print("Could not reap the stopped command within 5 seconds.", file=sys.stderr)
                for pipe in (process.stdout, process.stderr):
                    if pipe is not None:
                        pipe.close()
        finally:
            for sig, handler in previous.items():
                signal.signal(sig, handler)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--seconds", required=True)
    parser.add_argument("--idle-seconds")
    parser.add_argument("--progress-seconds")
    parser.add_argument("--log")
    parser.add_argument("--append", action="store_true")
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    try:
        budget = seconds(args.seconds)
        idle = seconds(args.idle_seconds) if args.idle_seconds is not None else None
        progress = seconds(args.progress_seconds) if args.progress_seconds is not None else None
    except ValueError as error:
        parser.error(str(error))
    if idle is not None and not args.log:
        parser.error("--idle-seconds requires --log")
    if progress is not None and not args.log:
        parser.error("--progress-seconds requires --log")
    command = args.command[1:] if args.command[:1] == ["--"] else args.command
    if not command:
        parser.error("A command is required")
    # Redirect directly to a file: no unowned tee process or pipe can keep the
    # runner alive after the command budget expires. Logs remain artifact-ready.
    mode = ("a" if args.append else "w") + ("+" if progress else "")
    output = open(args.log, mode) if args.log else None
    try:
        result = run(command, timeout=budget, idle_timeout=idle, progress_seconds=progress,
                     **({"stdout": output, "stderr": subprocess.STDOUT} if output else {}))
        return result.returncode if result.returncode >= 0 else 128 - result.returncode
    except subprocess.TimeoutExpired as error:
        reason = f"made no log progress for {error.timeout:g} seconds" if isinstance(error, OutputStalled) else f"exceeded total budget of {budget:g} seconds"
        message = f"Command {reason}: {command[0]}"
        print(message, file=sys.stderr)
        if output:
            print(message, file=output, flush=True)
        return 124
    finally:
        if output:
            output.close()


if __name__ == "__main__":
    raise SystemExit(main())
