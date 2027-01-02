"""Project one live or archived simulator review onto the planned phone/appearance grid."""

from __future__ import annotations

import re


# process_budget.py emits sampled heartbeats. The per-device log contains every
# XCTest event, separated by the explicit headers written by run_ios_tests.sh.
HEARTBEAT = re.compile(r"Xcode · (\d+)s of [\d.]+s · [\d,]+ log bytes · (\d+)s since log growth(?: · (.*))?")
HEADER = re.compile(r"--- Reviewing (\w+) in (light|dark) mode ---")
SCREEN = re.compile(r"\bPokeDen review (\d{2,3}-[a-z0-9-]+) (capture|audit|saved)\b")
METHOD = re.compile(r"\b(Review(?:Workflow|Seller|Explorer|Show)UITests)[ ./](test\w+)")
RESULT = re.compile(r"\b(started|passed|failed|skipped)\b(?:.*?\((\d+(?:\.\d+)?) seconds?\))?")
FAILURE = re.compile(r"::error title=Scanner test runner::(.*? (failed|timed out) after (\d+)s \(exit (\d+)\)\.)")
BUILD_FAILURE = "::error title=Scanner test runner::Building UI tests failed after "
BUILD_ERROR = re.compile(r"(?:(.+?):\s+)?((?:fatal )?error:\s+.+)")
DEVICE_LINE = re.compile(r"\[(large|compact|standard)\]\s*(.*)")
DEVICE_EXIT = re.compile(r"Device finished \(exit (-?\d+)\)\.")
CHECKPOINT = re.compile(r"Checkpoint (light|dark) · (\d+)/(\d+) captures")
STEP = re.compile(r"Testing CardShowScannerUITests/(\w+)/(test\w+) · (\d+)s used")
PREPARATION = {"Creating dedicated UI simulator", "Starting dedicated UI simulator",
               "Checking simulator runtime", "Building UI tests", "Waiting for UI simulator readiness"}


def runner_line(raw):
    """Older recordings have one unprefixed stream. New streams interleave by phone."""
    line = raw.strip()
    match = DEVICE_LINE.fullmatch(line)
    return match.groups() if match else (None, line)


def build_errors(lines, *, sanitize=None):
    """Keep the first distinct diagnostics, without dumping compiler commands or source excerpts."""
    errors = []
    fallback = ""
    for raw in lines:
        if raw.startswith("--- Reviewing "):
            break
        line = re.sub(r"\x1b\[[0-9;]*m", "", raw).strip()
        if "error:" in line and (match := BUILD_ERROR.fullmatch(line)):
            # Preserve file, line and column without the absolute checkout path.
            location = match[1].rsplit("/", 1)[-1] + ": " if match[1] else ""
            detail = location + match[2]
        elif line.startswith("ld: ") and not line.startswith("ld: warning:"):
            detail = line
        elif line.startswith("Command ") and line.endswith(" failed with a nonzero exit code"):
            fallback = (sanitize(line) if sanitize else line)[:400]
            continue
        else:
            continue
        # Swift repeats the entire output path twice. Keep the filename and
        # the OS reason even for long DerivedData paths in archived builds.
        detail = re.sub(r"error opening '(/[^']+)' for output: \1: ",
                        lambda m: "error opening '" + m[1].rsplit("/", 1)[-1] + "' for output: ", detail)
        if sanitize:
            # Filtering must precede abbreviation so a removed key cannot expose its value.
            detail = sanitize(detail)
        if len(detail) > 400:
            detail = detail[:300] + " … " + detail[-97:]
        if detail not in errors:
            errors.append(detail)
            if len(errors) == 3:
                break
    return errors or ([fallback] if fallback else [])


def _details(rows, device, log):
    row = None
    tests = {}
    for line in log.splitlines():
        if line.startswith("--- Reviewing ") and (header := HEADER.fullmatch(line)):
            row = rows.get((device, header[2])) if header[1] == device else None
            tests = {}
            continue
        if row is None:
            continue
        if line.startswith(("Test Suite 'Selected tests' failed at", "Test Suite 'Selected tests' passed at")):
            row["_latest"] = "Tests finished · waiting for Xcode results"
        if "Failure collecting diagnostics from simulator:" in line:
            row["errors"].append("Simulator diagnostics · " + line.split("from simulator: ", 1)[-1][:180])
        if "PokeDen review " in line and (screen := SCREEN.search(line)):
            if screen[1] in row["expected"]:
                row["_latest"] = f"{screen[1]} {screen[2]}"
                if screen[2] == "saved":
                    row["saved"].add(screen[1])
        # Ignore Xcode's second, abbreviated "Test case ... on <device>"
        # summary when it repeats the original XCTest records.
        if not (line.startswith("Test Case ") or "error: " in line):
            continue
        method = METHOD.search(line)
        if not method:
            continue
        name = ".".join(method.groups())
        result = RESULT.search(line, method.end()) if line.startswith("Test Case ") else None
        if result is None and "error: " not in line:
            continue
        if name not in tests:
            tests[name] = dict(name=name, status="running", duration=None, error="")
            row["tests"].append(tests[name])
        test = tests[name]
        if result:
            row["_latest"] = name if result[1] == "started" else f"{name} · {result[1]}"
            if test["status"] != "failed":
                test["status"] = "running" if result[1] == "started" else result[1]
            if result[2]:
                test["duration"] = float(result[2])
        elif not test["error"]:
            # Retain the source location and reason, without the absolute checkout path.
            location = re.search(r"(\w+\.swift:\d+): error: ", line)
            reason = line[method.end():].lstrip("]() :")
            test["error"] = ((location[1] + " · " if location else "") + reason)[:400]
            test["status"] = "failed"


def _close(row):
    if not row or row["status"] != "running":
        return
    if row["errors"] or row["missing"] or any(t["status"] == "failed" for t in row["tests"]):
        row.update(status="failed", stage="Review failed")
    elif row.get("checkpoint"):
        row.update(status="interrupted", stage="Stopped before final verification")
    elif row["confirmed"] == len(row["expected"]):
        row.update(status="passed", stage="Screenshots verified")
    elif row["confirmed"] is not None:
        row.update(status="failed", stage="Incomplete screenshots")
    else:
        row.update(status="interrupted", stage="Stopped before verification")


def progress(devices, appearances, expected, lines, logs, finished, unavailable=(), *, expected_by_row=None):
    """Replay one runner log. A saved attachment isn't a verified capture."""
    expected = set(expected)
    rows, phases = {}, {}
    for device in devices:
        for appearance in appearances:
            planned = expected
            if expected_by_row is not None:
                planned = expected.intersection(expected_by_row.get(device, {}).get(appearance, ()))
                if not planned:
                    continue
            row = dict(device=device, appearance=appearance, status="queued", stage="Queued",
                       expected=planned, elapsed=0, idle=0, confirmed=None, saved=set(), missing=[], errors=[], tests=[])
            if device in unavailable:
                row.update(status="skipped", stage="Simulator unavailable")
            rows[device, appearance] = row
            # A retry can skip the first appearance on this phone.
            phases.setdefault(f"Starting the {device} iPhone review.", row)
            phases[f"Setting {device} appearance to {appearance}"] = row
            phases[f"Reviewing {device} in {appearance} mode"] = row
            phases[f"Exporting {device} {appearance} attachments"] = row
            phases[f"Checking {device} {appearance} screenshots"] = row
        _details(rows, device, logs.get(device, ""))

    streams = {}
    for raw in lines:
        device, line = runner_line(raw)
        current = streams.get(device)
        if device is None and line.startswith(("Preparing the gallery", "Review stopped.", "Review killed.")):
            for active in streams.values():
                _close(active)
            streams.clear()
            finished = True
            continue
        if device and line in ("Cancelled before starting.", "Phone stopped.", "Phone killed."):
            for row in rows.values():
                if row["device"] != device:
                    continue
                if row["status"] == "queued":
                    row.update(status="skipped", stage="Cancelled before starting")
                elif row["status"] in ("running", "interrupted"):
                    row.update(status="interrupted", stage=line.rstrip("."))
            continue
        if device and (exit_code := DEVICE_EXIT.fullmatch(line)):
            code = int(exit_code[1])
            device_rows = [row for row in rows.values() if row["device"] == device]
            # A worker can exit before Bash prints a phase failure. Preserve
            # any earlier failure when the other appearance ran successfully.
            if current and current["status"] == "running" and code:
                current["errors"].append(line)
                if code < 0 or code in (129, 130, 137, 143):
                    current.update(status="interrupted", stage="Interrupted")
            _close(streams.pop(device, None))
            for row in device_rows:
                if row["status"] == "queued":
                    row.update(status="skipped", stage="Not run")
            continue
        if line in phases:
            row = phases[line]
            if device and row["device"] != device:
                continue
            if row is not current:
                _close(current)
                streams[device] = row
            if row["status"] == "queued":
                row["status"] = "running"
            if row["status"] == "running":
                row["stage"] = line.rstrip(".")
            if line.startswith("Reviewing "):
                row.update(elapsed=0, idle=0)
            continue
        if not current:
            continue
        row = current
        planned = row["expected"]
        if line.startswith(("Dedicated UI simulator shutdown", "Check ")):
            _close(row)
            streams.pop(device)
        elif line in PREPARATION:
            row["stage"] = line
        elif step := STEP.fullmatch(line):
            row.update(_used=int(step[3]), elapsed=int(step[3]), idle=0,
                       stage=f"{step[1]}.{step[2]}")
        elif beat := HEARTBEAT.fullmatch(line):
            row.update(elapsed=row.get("_used", 0) + int(beat[1]), idle=int(beat[2]))
            if beat[3]:
                row["stage"] = beat[3]
                slug, _, action = beat[3].partition(" ")
                if action == "saved" and slug in planned:
                    row["saved"].add(slug)
        elif duration := re.fullmatch(r"Reviewing \w+ in \w+ mode finished after (\d+)s\.", line):
            row["elapsed"] = int(duration[1])
        elif line.startswith("Command made no log progress for "):
            row["errors"].append(f"{row['stage']} · {line[:120]}")
            if idle := re.search(r"for (\d+)(?:\.\d+)? seconds", line):
                row["idle"] = int(idle[1])
        elif failure := FAILURE.match(line):
            row["errors"].append(failure[1])
            if line.startswith(BUILD_FAILURE):
                # Reopening an older run should show the same cause as a new one.
                row["errors"].extend(build_errors(logs.get(row["device"], "").splitlines()))
            if failure[1].startswith("Exporting ") and row["confirmed"] is None:
                # The runner skips verification after a failed xcresult export.
                # Keep the XCTest attachment list separate from the gallery count.
                row.update(confirmed=0, missing=sorted(planned))
            if failure[1].startswith(("Reviewing ", "Building ")):
                row["elapsed"] = int(failure[3])
            if failure[4] in ("129", "130", "143"):
                row.update(status="interrupted", stage="Interrupted")
            elif failure[2] == "timed out":
                row.update(status="timeout", stage="Timed out")
            elif row["status"] not in ("timeout", "interrupted"):
                row.update(status="failed", stage="Review failed")
            if not failure[1].startswith(("Setting ", "Reviewing ", "Checking " + row["device"], "Exporting ")):
                for other in rows.values():
                    if other["device"] == row["device"] and other["status"] == "queued":
                        other.update(status="skipped", stage="Device preparation failed")
        elif "Info.plist" in line and line.startswith("Error: Failed to create a new result bundle reader"):
            row["errors"].append("Xcode result bundle is missing Info.plist")
        elif checkpoint := CHECKPOINT.fullmatch(line):
            # A checkpoint makes the exported images available while other
            # methods of this appearance are still queued or paused.
            if (checkpoint[1] == row["appearance"] and int(checkpoint[3]) == len(planned)
                    and int(checkpoint[2]) <= len(planned) and row["status"] == "running"):
                row.update(confirmed=int(checkpoint[2]), checkpoint=True)
        elif captures := re.search(r" · (light|dark) · (\d+)/(\d+) captures$", line):
            if captures[1] == row["appearance"] and int(captures[3]) == len(planned):
                row.pop("checkpoint", None)
                row["confirmed"] = int(captures[2])
                _close(row)
        elif line.startswith("Missing or incomplete captures: "):
            row["missing"] = [slug for slug in line.split(": ", 1)[1].split(", ") if slug in planned]

    for row in rows.values():
        row.pop("_used", None)
        if finished:
            _close(row)
        latest = row.pop("_latest", "")
        if latest and row["status"] == "running":
            if not row["stage"].startswith(("Checking ", "Exporting ")):
                row["stage"] = latest
        if finished and row["status"] == "queued":
            row.update(status="skipped", stage="Not run")
        if row["status"] not in ("queued", "running"):
            for test in row["tests"]:
                if test["status"] == "running":
                    test["status"] = "interrupted"
        row["saved"] = sorted(row["saved"])
        if expected_by_row is None:
            del row["expected"]
        else:
            row["expected"] = sorted(row["expected"])
    return list(rows.values())
