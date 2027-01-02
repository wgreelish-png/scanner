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

# Keep the gallery's size slots, but pin both halves of each tester's pair.
TESTER_TARGETS = {
    "large": ("iPhone 17 Pro Max", (27, 2, 1)),
    "standard": ("iPhone 14 Pro", (27, 2, 1)),
    "compact": ("iPhone 13 mini", (26, 2)),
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


def ios_version(value):
    return ".".join(map(str, value))


def parse_tester_ios(value: str) -> tuple[int, ...]:
    if not re.fullmatch(r"[0-9]{2,3}\.[0-9]{1,3}(?:\.[0-9]{1,3})?", value) or int(value.split(".")[0]) < 17:
        raise ValueError("Use an iOS version of 17.0 or later, such as 27.0 or 27.2.1.")
    return tuple(map(int, value.split(".")))


def parse_phone(value):
    """A model, optionally pinned to a specific installed runtime by the picker."""
    name, separator, version = value.partition("@")
    for size, models in REVIEW_MODELS.items():
        if name in models:
            return size, name, parse_tester_ios(version) if separator else None
    raise ValueError("Unknown review iPhone. Use --choose-phones to see supported models.")


def available_devices(devices, runtimes, sdk_version, review_size, allow_patch=False):
    """Share the same SDK, runtime and device checks between discovery and creation."""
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
        # The SDK may report 27.2 for a locally available 27.2.1 runtime.
        # Still reject newer major/minor runtimes and preserve normal CI selection.
        if maximum and version_key(numeric) > version_key(maximum):
            if not allow_patch or version_key(numeric)[:2] != version_key(maximum)[:2]:
                continue
        if numeric[0] >= 17:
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
    return candidates


def select_device(devices: dict, runtimes: dict, sdk_version: str | None = None,
                  review_size: str | None = None, tester_mode: str | None = None,
                  tester_ios: tuple[int, ...] | None = None, phone: str | None = None) -> Selection:
    """Use an installed iPhone/runtime pair, or a supported type for a review."""
    models = REVIEW_MODELS[review_size] if review_size else MODELS
    if tester_ios and tester_mode != "exact":
        raise ValueError("An iOS override requires an exact tester review.")
    if tester_mode:
        if tester_mode not in ("exact", "patch") or review_size not in TESTER_TARGETS:
            raise ValueError("A tester review needs a known size and runtime policy.")
        model, requested = TESTER_TARGETS[review_size]
        requested = tester_ios or requested
    if phone:
        size, model, requested = parse_phone(phone)
        if tester_mode or size != review_size:
            raise ValueError("The selected phone does not match the review profile.")
    candidates = available_devices(devices, runtimes, sdk_version, review_size, bool(tester_mode or phone))
    if tester_mode or phone:
        candidates = [c for c in candidates if c.name == model]
        if not requested:
            if not candidates:
                raise ValueError(f"{model} unavailable. Check Xcode → Settings → Components.")
            return max(candidates, key=lambda c: version_key(c.version))
        exact = [c for c in candidates if version_key(c.version) == version_key(requested)]
        if exact:
            return min(exact, key=lambda c: c.runtime)
        same_minor = [c for c in candidates if version_key(c.version)[:2] == requested[:2]]
        if tester_mode == "patch" and same_minor:
            return min(same_minor, key=lambda c: (abs(version_key(c.version)[2] - version_key(requested)[2]),
                                                  version_key(c.version), c.runtime))
        versions = sorted({c.version for c in candidates}, key=version_key)
        found = ", ".join(map(ios_version, versions)) or "none"
        hint = ("Use --allow-patch-fallback to accept a different patch."
                if same_minor and not tester_ios and not phone else "Check Xcode → Settings → Components and the selected Xcode.")
        raise ValueError(f"{model} · iOS {ios_version(requested)} unavailable. "
                         f"Compatible installed versions for this model: {found}. {hint}")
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


def simulator_inventory():
    return (
        json.loads(run("xcrun", "simctl", "list", "devices", "available", "-j",
                       timeout=SIMULATOR_DISCOVERY_TIMEOUT)),
        json.loads(run("xcrun", "simctl", "list", "runtimes", "-j",
                       timeout=SIMULATOR_DISCOVERY_TIMEOUT)),
        run("xcrun", "--sdk", "iphonesimulator", "--show-sdk-version"),
    )


def phone_choices():
    inventory = simulator_inventory()
    choices = {}
    for size, models in REVIEW_MODELS.items():
        pairs = {(c.name, c.version) for c in available_devices(*inventory, size, allow_patch=True)}
        # Show newer runtimes first, then the same model preference as automatic selection.
        pairs = sorted(pairs, key=lambda p: models.index(p[0]))
        choices[size] = [f"{name}@{ios_version(version)}" for name, version in
                         sorted(pairs, key=lambda p: version_key(p[1]), reverse=True)]
    return choices


def describe_selection(selection, size, tester_mode):
    description = f"{selection.name} · iOS {ios_version(selection.version)}"
    if tester_mode == "patch":
        requested = TESTER_TARGETS[size][1]
        if version_key(selection.version) != version_key(requested):
            return f"{description} (patch fallback, requested iOS {ios_version(requested)})"
    return description


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("phones", "create", "boot", "ready", "shutdown", "delete", "recover"))
    parser.add_argument("device_id", nargs="?")
    parser.add_argument("--review-size", choices=REVIEW_MODELS)
    parser.add_argument("--selection-file", type=Path)
    arguments = parser.parse_args()
    stage = "device selection"
    try:
        if arguments.command == "phones":
            print(json.dumps(phone_choices()))
        elif arguments.command == "recover":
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
            mode = os.environ.get("SCANNER_REVIEW_TESTERS") if arguments.review_size else None
            override = os.environ.get("SCANNER_REVIEW_IOS") if mode else None
            phone = os.environ.get("SCANNER_REVIEW_PHONE") if arguments.review_size else None
            selection = select_device(*simulator_inventory(), arguments.review_size, mode,
                                      parse_tester_ios(override) if override else None, phone)
            if arguments.selection_file:
                arguments.selection_file.write_text(json.dumps({
                    "model": selection.name, "os": ios_version(selection.version),
                    "device": arguments.review_size,
                }))
            stage = "device creation"
            name = "Scanner UI Tests " + uuid.uuid4().hex
            if os.environ.get("SCANNER_DEVICE_NAME_FILE"):
                Path(os.environ["SCANNER_DEVICE_NAME_FILE"]).write_text(name)
            device_id = checked_id(run("xcrun", "simctl", "create", name,
                                       selection.device_type, selection.runtime,
                                       timeout=SIMULATOR_CREATION_TIMEOUT))
            print("Dedicated UI simulator: " + describe_selection(selection, arguments.review_size, mode),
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
