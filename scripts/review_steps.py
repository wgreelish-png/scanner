"""Run an extra simulator in checkpointable steps, never suspending an XCTest process."""

from __future__ import annotations

import json
import os
from pathlib import Path
import subprocess
import sys
import time

from prepare_ui_simulator import checked_id
from process_budget import OutputStalled, run, seconds
from ui_review_capture import APPEARANCES, export, selected_methods


def checkpoint(folder, name, device, appearance):
    """Park just this run's simulator. No XCTest or idle timer runs while parked."""
    pause = folder / "logs" / (name + ".pause")
    if not pause.exists():
        return
    marker = pause.with_suffix(".paused")
    try:
        run(["xcrun", "simctl", "shutdown", device], check=True,
            timeout=seconds(os.environ.get("SCANNER_CLEANUP_TIMEOUT_SECONDS", 30)))
    except (OSError, subprocess.SubprocessError) as exc:
        print(f"Simulator shutdown failed. Testing will still pause. {exc}")
    marker.touch()
    print("Paused after checkpoint")
    try:
        while pause.exists():
            time.sleep(.4)
    finally:
        marker.unlink(missing_ok=True)
    print("Resuming at checkpoint")
    # bootstatus -b also boots a shut-down device. Reapply both UI overrides.
    run(["xcrun", "simctl", "bootstatus", device, "-b"], timeout=300, check=True)
    run(["xcrun", "simctl", "ui", device, "appearance", appearance], timeout=30, check=True)
    try:
        run(["xcrun", "simctl", "status_bar", device, "override",
             "--time", "09:41", "--batteryState", "charged", "--batteryLevel", "100"], timeout=30, check=True)
    except (OSError, subprocess.SubprocessError):
        print("Status bar override unavailable")


def execute(work, folder, name, scope, device, appearance, options):
    device = checked_id(device)
    selection = json.loads((work / "selection.json").read_text())
    if appearance not in APPEARANCES or name != selection["device"] or name not in ("large", "standard", "compact"):
        raise ValueError("Unexpected review phone or appearance")
    budget = remaining = seconds(os.environ["SCANNER_TEST_TIMEOUT_SECONDS"])
    idle = seconds(os.environ["SCANNER_UI_IDLE_TIMEOUT_SECONDS"])
    commit = os.environ.get("GITHUB_SHA") or "local"
    log = folder / "logs" / (name + ".log")
    status = 0
    for index, method in enumerate(selected_methods(scope, appearance)):
        if remaining <= 0:
            print("Xcode used the full test budget for this appearance.")
            return 124
        checkpoint(folder, name, device, appearance)
        path = work / f"{appearance}-{index}.xcresult"
        exported = work / f"{appearance}-{index}"
        print(f"Testing {method} · {int(budget - remaining)}s used")
        args = ["xcodebuild", "test-without-building", "-only-testing:" + method,
                "-testLanguage", "en", "-testRegion", "US", *options,
                "-test-timeouts-enabled", "YES", "-default-test-execution-time-allowance", "360",
                "-maximum-test-execution-time-allowance", "360", "-resultBundlePath", str(path)]
        started = time.monotonic()
        with log.open("a+") as output:
            try:
                outcome = run(args, timeout=remaining, idle_timeout=idle, stdout=output,
                              stderr=subprocess.STDOUT, progress_seconds=15)
                code = outcome.returncode if outcome.returncode >= 0 else 128 - outcome.returncode
            except subprocess.TimeoutExpired as exc:
                reason = "made no log progress for" if isinstance(exc, OutputStalled) else "exceeded test budget of"
                message = f"Command {reason} {exc.timeout:g} seconds: xcodebuild"
                print(message)
                print(message, file=output)
                code = 124
        remaining -= time.monotonic() - started
        # An assertion may fail after several valid attachments. Preserve those
        # and all earlier checkpoints, even if the next method times out.
        status = status or code
        try:
            run(["xcrun", "xcresulttool", "export", "attachments", "--path", str(path),
                 "--output-path", str(exported)], timeout=180, check=True)
            missing = export(exported, folder / "captures", selection, appearance, commit,
                             scope=scope, method=method)
            if missing:
                status = status or 1
        except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as exc:
            print(f"Checkpoint export failed for {method}. {exc}", file=sys.stderr)
            status = status or 1
        if code in (124, 129, 130, 143):
            return code
    return status


if __name__ == "__main__":
    sys.exit(execute(Path(sys.argv[1]), Path(sys.argv[2]), *sys.argv[3:7], sys.argv[7:]))
