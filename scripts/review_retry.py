"""Rebuild a failed review selection from recorded XCTest results, never from missing images."""

from __future__ import annotations

import re

from check_binder_photos import PAGES
from prepare_ui_simulator import parse_phone
from ui_review_capture import APPEARANCES, SCOPES, method_screens
from ui_review_gallery import DEVICES


def remaining(state):
    """Remember unresolved failures if a retry itself stops before testing."""
    selected = {}
    previous = state.get("retry_methods", {})
    for row in state["rows"]:
        device, appearance = row["device"], row["appearance"]
        if device not in DEVICES or appearance not in APPEARANCES:
            continue
        pending = set(previous.get(device, {}).get(appearance, [])) if row["status"] != "passed" else set()
        for test in row["tests"]:
            target = "CardShowScannerUITests/" + test["name"].replace(".", "/")
            if test["status"] == "failed":
                pending.add(target)
            elif test["status"] == "passed":
                pending.discard(target)
        if pending:
            selected.setdefault(device, {})[appearance] = pending
    if not selected or state["scope"] not in SCOPES:
        return {}
    # The checkout can change between runs. Only current, in-scope methods
    # can become Xcode selectors, even if a saved log contains other names.
    known = method_screens(state["scope"])
    result = {}
    for device, modes in selected.items():
        for appearance, candidates in modes.items():
            methods = [name for name in known if name in candidates]
            if methods:
                result.setdefault(device, {})[appearance] = methods
    return result


def original_phone(state, device):
    # Pre-retry manifests record the actual model and runtime in the runner log.
    match = re.match(r"^(iPhone [^@]+?) · iOS ([0-9.]+)(?: |$)", state["devices"][device])
    value = f"{match[1]}@{match[2]}" if match else state.get("phones", {}).get(device, "")
    if value and "@" in value and parse_phone(value)[0] == device:
        return value
    raise RuntimeError(f"Unable to identify the original {device} iPhone and iOS version. Use Choose phones.")


def plan(folder, state):
    if not state.get("finished"):
        raise RuntimeError("Let the current review finish before retrying.")
    methods = remaining(state)
    if not methods:
        raise RuntimeError("No failed review tests in this run match the current checkout.")
    limit = 1 if (folder / "serial").exists() else state.get("max_parallel", 3)
    return dict(retry_of=folder.name, retry_methods=methods, scope=state["scope"],
                phones={d: original_phone(state, d) for d in methods}, audit=state["audit"],
                binder_page=state.get("binder_page"), max_parallel=limit)


def configure(args, plan):
    """Freeze the plan at launch. The detached worker must never re-read 'latest'."""
    args.retry_of = plan["retry_of"]
    args.scope = plan["scope"]
    args.retry_methods = plan["retry_methods"]
    args.phones = plan["phones"]
    args.audit = plan["audit"]
    args.binder_page = plan["binder_page"]
    limit = plan["max_parallel"]
    if (not args.retry_methods or args.scope not in SCOPES or type(args.audit) is not bool
            or args.binder_page not in (None, *PAGES) or type(limit) is not int or limit not in (1, 2, 3)
            or set(args.phones) != set(args.retry_methods)):
        raise ValueError("Invalid saved retry settings.")
    args.max_parallel = min(args.max_parallel, limit)
    known = method_screens(args.scope)
    args.expected_by_row = {}
    for device, modes in args.retry_methods.items():
        phone = args.phones[device]
        if not modes or device not in DEVICES or "@" not in phone or parse_phone(phone)[0] != device:
            raise ValueError("Invalid saved retry phone.")
        for appearance, targets in modes.items():
            if (appearance not in APPEARANCES or not targets or not isinstance(targets, list)
                    or len(set(targets)) != len(targets) or not set(targets) <= known.keys()):
                raise ValueError("The retry selection changed. Reopen the dashboard.")
            slugs = sorted(set().union(*(known[target] for target in targets)))
            args.expected_by_row.setdefault(device, {})[appearance] = slugs
    args.devices = tuple(d for d in DEVICES if d in args.phones)
    args.device = "-".join(args.devices)
    args.appearances = tuple(a for a in APPEARANCES if any(a in m for m in args.retry_methods.values()))
    args.appearance = "both" if len(args.appearances) == 2 else args.appearances[0]


def count(matrix):
    return sum(len(items) for modes in matrix.values() for items in modes.values())
