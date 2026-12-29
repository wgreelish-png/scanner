#!/usr/bin/env python3
"""Prepare only a new UI-test simulator; never reset an existing device."""

from __future__ import annotations

import argparse
import os
from pathlib import Path
from process_budget import run as bounded_run, seconds
import json
import re
import subprocess
import sys
import uuid
from dataclasses import dataclass


MODELS = (
    "iPhone 16 Pro", "iPhone 16", "iPhone 17 Pro", "iPhone 17",
    "iPhone 15 Pro", "iPhone 15", "iPhone 14 Pro", "iPhone 14",
    "iPhone 13 Pro", "iPhone 13",
)

REVIEW_MODELS = {
    "compact": ("iPhone SE (3rd generation)", "iPhone 13 mini", "iPhone 12 mini", "iPhone SE (2nd generation)"),
    "standard": MODELS,
    "large": tuple(f"iPhone {generation} Pro Max" for generation in (16, 17, 15, 14, 13)),
}

# A cold hosted runner can spend more than 90 seconds starting CoreSimulator
# before it returns its device list. Keep setup bounded without resetting any
# existing device or hiding a stalled service behind unbounded retries.
SIMULATOR_DISCOVERY_TIMEOUT = 300
SIMULATOR_CREATION_TIMEOUT = 120
SIMULATOR_BOOT_TIMEOUT = 90


@dataclass(frozen=True)
class Selection:
    name: str
    device_type: str
    runtime: str
    version: tuple[int, ...]


def version_key(value: tuple[int, ...]) -> tuple[int, ...]:
    return value + (0,) * (4 - len(value))


def select_device(devices: dict, runtimes: dict, sdk_version: str | None = None,
                  review_size: str | None = None) -> Selection:
    """Use an installed iPhone/runtime pair, or a supported type for a review."""
    models = REVIEW_MODELS[review_size] if review_size else MODELS
    if sdk_version is not None and not re.fullmatch(r"\d+(?:\.\d+){0,3}", sdk_version):
        raise ValueError("The selected Xcode did not report a simulator SDK version.")
    maximum = tuple(int(part) for part in sdk_version.split(".")) if sdk_version else None
    available = {}
    for runtime in runtimes.get("runtimes", []):
        identifier, version = runtime.get("identifier", ""), runtime.get("version", "")
        if runtime.get("isAvailable") is not True:
            continue
        if not re.fullmatch(r"com\.apple\.CoreSimulator\.SimRuntime\.iOS-\d+(?:-\d+){0,3}", identifier):
            continue
        if not isinstance(version, str) or not re.fullmatch(r"\d+(?:\.\d+){0,3}", version):
            continue
        numeric = tuple(int(part) for part in version.split("."))
        if numeric[0] >= 17 and (maximum is None or version_key(numeric) <= version_key(maximum)):
            available[identifier] = numeric

    candidates = []
    pairs = {key: list(rows) for key, rows in devices.get("devices", {}).items()}
    if review_size:
        # Compact phones often have no pre-created device on a hosted Mac.
        for entry in runtimes.get("runtimes", []):
            if entry.get("identifier") in available:
                for item in entry.get("supportedDeviceTypes", []):
                    pairs.setdefault(entry["identifier"], []).append({
                        "name": item.get("name"), "deviceTypeIdentifier": item.get("identifier"),
                        "isAvailable": True,
                    })
    for runtime, rows in pairs.items():
        if runtime not in available:
            continue
        for device in rows:
            name = device.get("name")
            if device.get("isAvailable") is not True or name not in models:
                continue
            # Older simctl JSON can omit the type ID. Names are allowlisted;
            # their type/runtime pair already exists on this host.
            expected_type = "com.apple.CoreSimulator.SimDeviceType." + name.replace("(", "").replace(")", "").replace(" ", "-")
            device_type = device.get("deviceTypeIdentifier", expected_type)
            if device_type != expected_type:
                continue
            candidates.append(Selection(name, device_type, runtime, available[runtime]))
    if not candidates:
        raise ValueError("No supported, available iPhone/iOS pair for UI tests (iOS 17+).")
    newest = max(version_key(candidate.version) for candidate in candidates)
    return min((candidate for candidate in candidates if version_key(candidate.version) == newest),
               key=lambda candidate: (models.index(candidate.name), candidate.runtime))


def run(*arguments: str, timeout: int = 30) -> str:
    return bounded_run(arguments, check=True, text=True, capture_output=True,
                          timeout=min(seconds(timeout), seconds(os.environ.get("SCANNER_SIMCTL_TIMEOUT_SECONDS", timeout)))).stdout.strip()


def checked_id(value: str) -> str:
    return str(uuid.UUID(value)).upper()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("create", "boot", "ready", "shutdown", "delete", "recover"))
    parser.add_argument("device_id", nargs="?")
    parser.add_argument("--review-size", choices=REVIEW_MODELS)
    parser.add_argument("--selection-file", type=Path)
    arguments = parser.parse_args()
    stage = "device selection"
    try:
        if arguments.command == "recover":
            # A create request can succeed server-side before its CLI is killed.
            # Recover only the exact unique name journaled by this invocation.
            stage = "owned device recovery"
            name = Path(os.environ["SCANNER_DEVICE_NAME_FILE"]).read_text().strip()
            if not re.fullmatch(r"Scanner UI Tests [0-9a-f]{32}", name):
                raise ValueError("Invalid owned simulator name")
            devices = json.loads(run("xcrun", "simctl", "list", "devices", "available", "-j",
                                     timeout=seconds(os.environ.get("SCANNER_CLEANUP_TIMEOUT_SECONDS", 30))))
            matches = [row for rows in devices["devices"].values() for row in rows if row.get("name") == name]
            if len(matches) == 1:
                print(checked_id(matches[0]["udid"]))
            elif matches:
                raise ValueError("Owned simulator name is ambiguous")
        elif arguments.command == "create":
            selection = select_device(
                json.loads(run("xcrun", "simctl", "list", "devices", "available", "-j",
                               timeout=SIMULATOR_DISCOVERY_TIMEOUT)),
                json.loads(run("xcrun", "simctl", "list", "runtimes", "-j",
                               timeout=SIMULATOR_DISCOVERY_TIMEOUT)),
                run("xcrun", "--sdk", "iphonesimulator", "--show-sdk-version"),
                arguments.review_size,
            )
            if arguments.selection_file:
                arguments.selection_file.write_text(json.dumps({
                    "model": selection.name, "os": ".".join(map(str, selection.version)),
                    "device": arguments.review_size,
                }))
            stage = "device creation"
            name = "Scanner UI Tests " + uuid.uuid4().hex
            if os.environ.get("SCANNER_DEVICE_NAME_FILE"):
                Path(os.environ["SCANNER_DEVICE_NAME_FILE"]).write_text(name)
            device_id = checked_id(run("xcrun", "simctl", "create", name,
                                       selection.device_type, selection.runtime,
                                       timeout=SIMULATOR_CREATION_TIMEOUT))
            print(f"Dedicated UI simulator: {selection.name}, iOS {'.'.join(map(str, selection.version))}",
                  file=sys.stderr)
            print(device_id)
        else:
            if not arguments.device_id:
                raise ValueError("An owned UI simulator ID is required.")
            device_id = checked_id(arguments.device_id)
            if arguments.command == "boot":
                stage = "boot"
                print("Starting dedicated UI simulator alongside compilation.", file=sys.stderr)
                run("xcrun", "simctl", "boot", device_id, timeout=SIMULATOR_BOOT_TIMEOUT)
            elif arguments.command == "ready":
                stage = "boot readiness"
                run("xcrun", "simctl", "bootstatus", device_id, "-b", timeout=300)
                print("Dedicated UI simulator is ready.", file=sys.stderr)
            else:
                stage = arguments.command
                run("xcrun", "simctl", arguments.command, device_id,
                    timeout=seconds(os.environ.get("SCANNER_CLEANUP_TIMEOUT_SECONDS", 30)))
                print(f"Dedicated UI simulator {arguments.command} completed.", file=sys.stderr)
    except (ValueError, KeyError, TypeError, AttributeError, OSError, json.JSONDecodeError,
            subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
        # All commands and names above are local preparation, never credentials.
        if isinstance(error, subprocess.CalledProcessError):
            detail = (error.stderr or "simctl failed").strip()[:1_000]
        elif isinstance(error, subprocess.TimeoutExpired):
            progress = error.stdout or error.stderr or ""
            if isinstance(progress, bytes):
                progress = progress.decode("utf-8", errors="replace")
            detail = f"Command exceeded {error.timeout} seconds. Last progress: {progress.strip()[-1_000:]}"
        else:
            detail = str(error)[:1_000]
        message = f"UI simulator {stage} failed: {detail}"
        print(message, file=sys.stderr)
        # GitHub summaries remain useful when no XCTest log was created yet.
        escaped = message.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")
        severity = "warning" if arguments.command in ("shutdown", "delete") else "error"
        print(f"::{severity} title=UI simulator preparation::{escaped}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
