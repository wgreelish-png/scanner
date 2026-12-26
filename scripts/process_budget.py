#!/usr/bin/env python3
"""Bound an owned command and its process group, including inherited output pipes."""
from __future__ import annotations
import argparse
import math
import os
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


def wait_with_output_budget(process, arguments, timeout, output, idle_timeout, initial_size):
    started = last_written = time.monotonic()
    previous_size = initial_size
    while process.poll() is None:
        now = time.monotonic()
        size = os.fstat(output.fileno()).st_size
        if size != previous_size:
            previous_size = size
            last_written = now
        total_remaining = started + timeout - now
        idle_remaining = last_written + idle_timeout - now
        if total_remaining <= 0:
            raise subprocess.TimeoutExpired(arguments, timeout)
        if idle_remaining <= 0:
            raise OutputStalled(arguments, idle_timeout)
        try:
            process.wait(timeout=min(1.0, total_remaining, idle_remaining))
        except subprocess.TimeoutExpired:
            continue


def run(arguments, *, timeout, check=False, text=True, capture_output=False, idle_timeout=None, **kwargs):
    timeout = seconds(timeout)
    output = kwargs.get("stdout")
    if idle_timeout is not None:
        idle_timeout = seconds(idle_timeout)
        if output is None or capture_output or kwargs.get("stderr") != subprocess.STDOUT:
            raise ValueError("An idle timeout requires command output redirected to one log file.")
        initial_size = os.fstat(output.fileno()).st_size
    process = None
    previous = {}

    def interrupted(signum, frame):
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
        if idle_timeout is None:
            stdout, stderr = process.communicate(timeout=timeout)
        else:
            wait_with_output_budget(process, arguments, timeout, output, idle_timeout, initial_size)
            stdout, stderr = None, None
        result = subprocess.CompletedProcess(arguments, process.returncode, stdout, stderr)
        if check:
            result.check_returncode()
        return result
    finally:
        # Kill only this invocation's group, even if the direct child exited and
        # left a worker behind. SIGKILL avoids adding an unbounded grace period.
        try:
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
    parser.add_argument("--log")
    parser.add_argument("--append", action="store_true")
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    try:
        budget = seconds(args.seconds)
        idle = seconds(args.idle_seconds) if args.idle_seconds is not None else None
    except ValueError as error:
        parser.error(str(error))
    if idle is not None and not args.log:
        parser.error("--idle-seconds requires --log")
    command = args.command[1:] if args.command[:1] == ["--"] else args.command
    if not command:
        parser.error("A command is required")
    # Redirect directly to a file: no unowned tee process or pipe can keep the
    # runner alive after the command budget expires. Logs remain artifact-ready.
    output = open(args.log, "a" if args.append else "w") if args.log else None
    try:
        result = run(command, timeout=budget, idle_timeout=idle,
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
