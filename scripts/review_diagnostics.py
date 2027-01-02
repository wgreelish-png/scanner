"""Portable review evidence. Only selected XCTest and runner events leave the log folder."""

from __future__ import annotations

from collections import Counter, deque
from datetime import datetime, timezone
from html import escape
import json
import os
from pathlib import Path
import platform
import re
import subprocess
import sys

from prepare_ui_simulator import REVIEW_MODELS
from review_progress import HEADER, METHOD, SCREEN, build_errors, progress, runner_line
from ui_review_capture import APPEARANCES, method_screens
from ui_review_gallery import DEVICES, png_pixels

SIDE = r"(?:compact|standard|large)/(?:light|dark)"
DIAGNOSTIC = (rf"diagnostics/(?:report\.json|(?:summary|review|compact|standard|large)\.txt|"
              rf"failures/{SIDE}/Review\w+UITests\.test\w+\.png)")
EXPORT = re.compile(rf"index\.html|summary\.json|coverage\.md|{DIAGNOSTIC}|"
                    rf"{SIDE}/[0-9]{{2,3}}-[a-z0-9-]+\.(?:json|png)|"
                    rf"comparison/{SIDE}/[0-9]{{2,3}}-[a-z0-9-]+-(?:previous|diff)\.png")

# Ignore build commands, environment dumps, app output and arbitrary attachments.
# Keep the interaction preceding an assertion, including the matched controls.
SOURCE = re.compile(r"([\w.-]+\.(?:swift|m|h|mm|cpp|storyboard|plist|xib|xcconfig):\d+(?::\d+)?): (?:fatal )?error: ")
STEP = re.compile(r"t =\s+[\d.]+s\s+(?:Wait|Find|Checking|Tap|Press|Swipe|Scroll|Start Test|Launch|"
                  r"Terminate|Tear Down|Set Up|Requesting snapshot|Get|Assert|Failure|Failed|Query|Click|Drag|Select)")
ELEMENT = re.compile(r"(?:Button|Switch|StaticText|TextField|Cell|Other|NavigationBar|SearchField|Image), ")
PRIVATE = re.compile(r"(?i)(?:authorization|password|passwd|secret|api[ _-]?key|cookie|credential|"
                     r"access[ _-]?key|token|bearer\s|private[ _-]?key|github_pat_|gh[pousr]_|sk-[\w-]{10})")
PATH = re.compile(r"/(?:Users|home|private|var|tmp|Volumes|Applications|Library|opt|"
                  r"workspace|usr|builds)/[^'\"\n:]*")
RUNNER = re.compile(r"(?:Xcode \d|Simulator SDK |UI simulator |Binder screenshots use |Binder and single-card recognition |"
                    r"Binder check |Single-card check |Photo recognition failed|Unavailable simulators: |"
                    r"Starting the |Preparing test runner|Creating dedicated |Dedicated UI simulator|Starting dedicated |"
                    r"Checking simulator |Review on |Building UI tests|Waiting for UI|Setting \w+ appearance|"
                    r"Reviewing \w+ in |Checking \w+ (?:light|dark)|Exporting \w+ |::error title=Scanner test runner|"
                    r"Device finished |Phone (?:killed|stopped)|Cancelled before |Checkpoint |Testing CardShowScannerUITests/|"
                    r"Command (?:exceeded|made no log)|Review (?:failed|stopped|killed|could not finish)|"
                    r"Missing or incomplete captures|No (?:matching simulators|selected phones)|"
                    r"(?:compact|standard|large) · |iPhone |Error: |(?:Runtime|Permission|Value|FileNotFound)Error: )")


def clean(line):
    line = re.sub(r"\x1b\[[0-9;]*m", "", line).strip()
    # Drop the sensitive portion before truncation, including values containing spaces.
    if match := PRIVATE.search(line):
        line = line[:match.start()] + "[redacted]"
    line = re.sub(r"(?i)\b(?:https?|file)://\S+", "[URL]", line)
    line = PATH.sub("[path]", line)
    line = re.sub(r"[\w.+-]+@[\w.-]+", "[email]", line)
    line = re.sub(r"(?i)\b[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}\b", "[id]", line)
    return "".join(c for c in line if c.isprintable())[:2000]


def safe_file(parent, relative):
    path = parent / relative
    return not parent.is_symlink() and path.is_file() and path.resolve() == parent.resolve() / relative


def lines_from(parent, relative):
    if safe_file(parent, relative):
        with (parent / relative).open(encoding="utf-8", errors="replace") as f:
            yield from f


def evidence(lines):
    """Keep every result and assertion, with bounded context around failures."""
    events, errors = [], []
    recent = deque(maxlen=35)
    hierarchy = 0
    for raw in lines:
        line = raw.strip()
        if HEADER.fullmatch(line):
            events.extend(recent)
            recent.clear()
            hierarchy = 0
            events.append(line)
        elif line.startswith("Test Case ") and METHOD.search(line):
            if " failed " in line or " started" in line:
                events.extend(recent)
            recent.clear()
            hierarchy = 0
            events.append(clean(line))
        elif "error: " in line or line.startswith("ld: ") or (line.startswith("Command ") and "failed" in line):
            source = SOURCE.search(line)
            if source or METHOD.search(line):
                events.extend(recent)
                recent.clear()
                events.append(clean(line[source.start():] if source else line))
                hierarchy = 25
            elif len(errors) < 20:
                for message in build_errors([line], sanitize=clean):
                    if message not in errors:
                        errors.append(message)
                        events.append(message)
        elif hierarchy and ELEMENT.match(line):
            events.append(clean(line))
            hierarchy -= 1
        elif STEP.match(line):
            hierarchy = 0
            recent.append(clean(line))
        elif screen := SCREEN.search(line):
            events.append(screen[0])
        elif line.startswith(("** TEST", "Test Suite 'Selected tests'", "Executed ", "Failing tests:", "UI simulator ",
                              "Failure collecting diagnostics from simulator:", "Testing failed:",
                              "Command made no log progress", "Command exceeded", "Early unexpected exit",
                              "Lost connection to", "Restarting after unexpected exit")) or re.fullmatch(
                                  r".{1,160} (?:failed|timed out) after \d+s \(exit \d+\)\.", line):
            events.extend(recent)
            recent.clear()
            events.append(clean(line))
    events.extend(recent)
    return events


def app_version():
    """Read only the two version fields. Isolated tooling checks may omit the project."""
    project = Path(__file__).resolve().parents[1] / "CardShowScanner.xcodeproj/project.pbxproj"
    try:
        text = project.read_text(encoding="utf-8")
    except OSError:
        return {}
    return {key: match[1] for key, field in (("app_version", "MARKETING_VERSION"), ("build", "CURRENT_PROJECT_VERSION"))
            if (match := re.search(rf"\b{field}\s*=\s*([\d.]+);", text))}


def runner_events(lines):
    events = []
    for raw in lines:
        device, line = runner_line(raw)
        if RUNNER.match(line):
            events.append((f"[{device}] " if device else "") + clean(line))
    return events


def selection(parent, filename, device):
    if safe_file(parent, filename):
        try:
            data = json.loads((parent / filename).read_text())
            if (data["model"] in REVIEW_MODELS[device] and data["device"] == device
                    and re.fullmatch(r"\d+\.\d+(?:\.\d+)?", data["os"])):
                return {"model": data["model"], "os": data["os"]}
        except (KeyError, TypeError, OSError, ValueError):
            pass
    return {}


def phone_evidence(logs, filename, device, code, xcode, selection_dir, selection_file):
    return dict(exit_code=code, xcode=clean(xcode), architecture=platform.machine(),
                macos=platform.mac_ver()[0], **selection(selection_dir, selection_file, device),
                events=evidence(lines_from(logs, filename)))


def hosted_phone(device, output, work, log, code):
    """Sanitize on the Mac before the intermediate CI artifact is uploaded."""
    if device not in DEVICES:
        raise ValueError("Invalid review device")
    try:
        version = subprocess.check_output(["/usr/bin/xcodebuild", "-version"], text=True, timeout=10,
                                          stderr=subprocess.DEVNULL).strip().replace("\n", " · ")
    except (OSError, subprocess.SubprocessError):
        version = ""
    record = phone_evidence(log.parent, log.name, device, code, version, work, "selection.json")
    with (output / f"review-{device}.json").open("x", encoding="utf-8") as f:
        json.dump(record, f)


def hosted_gallery(source, gallery, summary):
    phones, inputs = {}, {}
    for device in DEVICES:
        folder = source / f"review-captures-{device}"
        filename = f"review-{device}.json"
        record = {}
        if not folder.is_symlink() and safe_file(folder, filename):
            try:
                raw = json.loads((folder / filename).read_text())
                if isinstance(raw, dict) and isinstance(raw.get("events"), list):
                    record = {k: clean(raw[k]) for k in ("xcode", "macos", "architecture") if isinstance(raw.get(k), str)}
                    if type(raw.get("exit_code")) is int:
                        record["exit_code"] = raw["exit_code"]
                    if raw.get("model") in REVIEW_MODELS[device] and re.fullmatch(r"\d+\.\d+(?:\.\d+)?", str(raw.get("os"))):
                        record.update(model=raw["model"], os=raw["os"])
                    record["events"] = evidence(line for line in raw["events"] if isinstance(line, str))
            except (OSError, ValueError):
                pass
        phones[device] = record
        inputs[device] = folder
    settings = dict(**app_version(), scope="full", appearances=list(APPEARANCES), audited=True, origin="GitHub Actions",
                    revision=os.environ.get("GITHUB_SHA", "unknown"), workflow_run=os.environ.get("GITHUB_RUN_ID"))
    code = int(any(p.get("exit_code") != 0 for p in phones.values()) or
               summary["captures"] != len(DEVICES) * len(APPEARANCES) * len(set().union(*method_screens("full").values())))
    write_report(gallery, settings, phones, inputs, summary, code)


def local_gallery(folder, args, summary, code, results, revision, xcode, elapsed, message=""):
    settings = dict(**app_version(), scope=args.scope, appearances=list(args.appearances), audited=args.audit,
                    origin="Mac", revision=revision, run=folder.name, elapsed_seconds=elapsed,
                    binder_page=args.binder_page, max_parallel=args.max_parallel, retry_of=args.retry_of,
                    requested_phones=args.phones, tester_mode=args.tester_mode)
    logs = folder / "logs"
    phones = {d: phone_evidence(logs, d + ".log", d, results.get(d), xcode, logs, d + ".selection.json")
              for d in args.devices}
    runner = runner_events(lines_from(logs, "review.log"))
    if message:
        runner.append(clean(message))
    write_report(folder / "gallery", settings, phones, {d: folder / "captures" for d in phones}, summary,
                 code, runner, args.retry_methods)


def failure_image(folder, output, device, mode, name):
    if not re.fullmatch(r"Review\w+UITests\.test\w+", name) or folder.is_symlink():
        return None
    relative = Path("failures") / device / mode / (name + ".png")
    try:
        if safe_file(folder, relative):
            _, _, png = png_pixels(folder / relative)
            target = output / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(png)
            return relative.as_posix()
    except (ValueError, OSError):
        pass
    return None


def write_report(gallery, settings, phones, inputs, summary, code, runner=(), retries=None):
    """Use exported pairs to measure coverage and XCTest events to determine outcomes."""
    out = gallery / "diagnostics"
    out.mkdir()
    methods = method_screens(settings["scope"])
    status = "interrupted" if code in (130, 137, 143) else "failed" if code else "passed"
    report = dict(schema=1, generated_utc=datetime.now(timezone.utc).isoformat(), status=status, exit_code=code,
                  settings=settings, captures=summary["captures"], recognition=summary.get("recognition"),
                  findings=summary.get("findings"), phones={}, rows=[], totals=Counter())
    (out / "review.txt").write_text(("\n".join(runner) or "No separate runner events were recorded.") + "\n",
                                    encoding="utf-8")
    for device, data in phones.items():
        if device not in DEVICES:
            raise ValueError("Invalid review phone")
        text = "\n".join(data.get("events", []))
        (out / (device + ".txt")).write_text((text or "No Xcode events were recorded.") + "\n", encoding="utf-8")
        phone = {k: data.get(k) for k in ("model", "os", "exit_code", "xcode", "architecture", "macos")}
        phone.update(build_errors=build_errors(text.splitlines()), evidence_available=bool(text))
        phone["runner_errors"] = [line for line in text.splitlines() if line.startswith(("UI simulator ",
            "Command exceeded", "Command made no log progress", "Early unexpected exit", "Lost connection to"))
            or re.search(r"(?:failed|timed out) after \d+s \(exit \d+\)\.", line)][:10]
        report["phones"][device] = phone
        modes = retries[device] if retries else {mode: list(methods) for mode in settings["appearances"]}
        for mode, targets in modes.items():
            expected = set().union(*(methods[t] for t in targets))
            row, = progress([device], [mode], expected, [], {device: text}, True)
            observed = {t["name"]: t for t in row["tests"]}
            tests = []
            for target in targets:
                name = target.split("/", 1)[1].replace("/", ".")
                test = observed.get(name, dict(name=name, status="unreported", duration=None, error=""))
                wanted = methods[target]
                images = gallery / device / mode
                present = {s for s in wanted if all((images / (s + ext)).is_file() for ext in (".png", ".json"))}
                test.update(captured=sorted(present), missing=sorted(wanted - present))
                test["failure_image"] = failure_image(inputs[device], out, device, mode, name)
                tests.append(test)
                report["totals"][test["status"]] += 1
            report["rows"].append(dict(device=device, appearance=mode, tests=tests,
                                       saved=row["saved"], expected=len(expected),
                                       missing=sorted(s for t in tests for s in t["missing"])))
    if report["status"] == "passed" and (report["totals"].get("failed") or any(r["missing"] for r in report["rows"])):
        report["status"] = "failed"
    (out / "report.json").write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    publish_summary(gallery, report, runner)
    return report


def publish_summary(gallery, report, runner):
    settings, totals = report["settings"], report["totals"]
    count = totals.get("failed", 0)
    expected = sum(r["expected"] for r in report["rows"])
    outcome = f"{count} failed {'test' if count == 1 else 'tests'}"
    if not any(totals.get(k) for k in ("passed", "failed", "skipped")):
        outcome = "No completed XCTest results"
    headline = f"{outcome} · {report['captures']}/{expected} screenshots"
    lines = ["PokeDen simulator review", f"{report['status'].upper()} · {headline}",
             f"{settings['scope']} · {settings['revision']} · {settings['origin']}",
             " · ".join(f"{v} {k}" for k, v in sorted(totals.items())),
             "Unreported means no XCTest outcome was found. A missing screenshot alone cannot establish a failure.",
             "See report.json for test results, timing and missing screens. Phone text files contain selected Xcode events."]
    if settings.get("note"):
        lines.append(settings["note"])
    lines += ["", *[line for line in runner if "failed" in line.lower() or "error" in line.lower()][:12]]
    for device, phone in report["phones"].items():
        result = f"exit {phone['exit_code']}" if phone["exit_code"] is not None else "exit unknown"
        lines.extend(["", f"{device} · {phone['model'] or 'model unknown'} · iOS {phone['os'] or 'unknown'} · "
                      f"{phone['xcode'] or 'Xcode version unknown'} · {result}", *phone["build_errors"],
                      *phone["runner_errors"]])
    links = []
    for row in report["rows"]:
        lines.extend(["", f"{row['device']} · {row['appearance']} · {len(row['missing'])} missing screenshots"])
        for test in row["tests"]:
            if test["status"] not in ("failed", "interrupted") and not test["missing"] and not test["failure_image"]:
                continue
            lines.append(f"  {test['name']} · {test['status']}" +
                         (f" · {test['duration']}s" if test["duration"] is not None else ""))
            if test["error"]:
                lines.append("    " + test["error"])
            if test["missing"]:
                lines.append("    Missing " + ", ".join(test["missing"]))
            if test.get("failure_image"):
                lines.append("    " + test["failure_image"])
                links.append('<li><a href="diagnostics/' + escape(test["failure_image"]) + '">' +
                             escape(f"{row['device']} · {row['appearance']} · {test['name']}") + "</a></li>")
    text = "\n".join(lines)
    (gallery / "diagnostics/summary.txt").write_text(text + "\n", encoding="utf-8")
    panel = ('<details' + (' open' if report["status"] != "passed" else '') + '><summary>Diagnostics · ' + escape(headline) +
             '</summary><p><a href="diagnostics/summary.txt">Summary</a> · '
             '<a href="diagnostics/report.json">All test results</a> · '
             '<a href="diagnostics/review.txt">Runner</a>' +
             ''.join(f' · <a href="diagnostics/{d}.txt">{d.title()} events</a>' for d in report["phones"]) +
             '</p>' + ('<ul>' + ''.join(links) + '</ul>' if links else '') +
             '<pre style="white-space:pre-wrap;overflow-wrap:anywhere;max-height:26rem;overflow:auto">' +
             escape(text) + '</pre></details>')
    index = gallery / "index.html"
    marker = '<div id="warnings"></div>'
    index.write_text(index.read_text(encoding="utf-8").replace(marker, marker + "\n " + panel, 1), encoding="utf-8")


if __name__ == "__main__":
    hosted_phone(sys.argv[1], Path(sys.argv[2]), Path(sys.argv[3]), Path(sys.argv[4]), int(sys.argv[5]))
