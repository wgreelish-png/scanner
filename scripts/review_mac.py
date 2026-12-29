"""Run PokeDen's simulator walkthrough locally and open its offline gallery."""

from __future__ import annotations

import argparse
from datetime import datetime
import fcntl
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import zipfile

from ui_review_capture import SCOPES, screens
from ui_review_gallery import APPEARANCES, DEVICES, build_gallery

ROOT = Path(__file__).resolve().parents[1]


def options(argv=None):
    parser = argparse.ArgumentParser(prog="./review.command", description=__doc__,
        epilog="Examples: ./review.command tags   |   ./review.command scanner --device compact   |   ./review.command full")
    parser.add_argument("scope", choices=SCOPES, nargs="?", default="quick",
                        help="Quick visits every screen on one phone. Full reviews all sizes and both appearances with audits.")
    parser.add_argument("--device", choices=(*DEVICES, "all"), help="Default is standard, or all for full.")
    parser.add_argument("--appearance", choices=(*APPEARANCES, "both"), help="Default is dark, or both for full.")
    parser.add_argument("--audit", action="store_true", help="Include XCTest accessibility audits.")
    parser.add_argument("--no-open", action="store_true", help="Save the gallery without launching a browser.")
    parser.add_argument("--plan", action="store_true", help="Show the requested screens without starting Xcode.")
    args = parser.parse_args(argv)
    full = args.scope == "full"
    args.audit |= full
    args.device = args.device or ("all" if full else "standard")
    args.appearance = args.appearance or ("both" if full else "dark")
    args.devices = DEVICES if args.device == "all" else (args.device,)
    args.appearances = APPEARANCES if args.appearance == "both" else (args.appearance,)
    return args


def mac_environment():
    if sys.platform != "darwin":
        raise RuntimeError("A Mac with Xcode 16 or newer is required. Use --plan to preview the screens.")
    env = os.environ.copy()
    # Keep the helper scripts on the launcher's interpreter.
    env["PATH"] = str(Path(sys.executable).parent) + os.pathsep + env.get("PATH", "")
    env.setdefault("SCANNER_TEST_TIMEOUT_SECONDS", "1500")
    version = subprocess.run(["xcodebuild", "-version"], env=env, capture_output=True, text=True, timeout=60)
    match = re.search(r"Xcode (\d+)", version.stdout)
    if version.returncode or not match or int(match[1]) < 16:
        raise RuntimeError("Open Xcode 16 or newer, complete first launch and select it under Settings → Locations → Command Line Tools.")
    print(version.stdout.splitlines()[0])
    return env


def revision(root):
    try:
        head = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=root, stderr=subprocess.DEVNULL,
                                       timeout=10, text=True).strip()
        dirty = subprocess.check_output(["git", "status", "--porcelain"], cwd=root, timeout=10)
        return head[:8] + "+local" if dirty else head
    except (OSError, subprocess.SubprocessError):
        return "local"


def run_device(root, env, directory, device, args):
    command = ["/bin/bash", "scripts/run_ios_tests.sh", "review-" + device, "--local",
               args.scope, args.appearance, "audit" if args.audit else "skip", str(directory)]
    process = subprocess.Popen(command, cwd=root, env=env)
    try:
        return process.wait()
    except KeyboardInterrupt:
        # Let the runner's trap stop its own processes and remove its temporary phone.
        process.terminate()
        process.wait()
        raise


def save_archive(gallery, archive):
    # Never include Xcode logs, local settings or raw xcresult attachments.
    with zipfile.ZipFile(archive, "x") as bundle:
        for item in sorted(gallery.rglob("*")):
            if item.is_file() and not item.is_symlink() and item.suffix in (".html", ".json", ".png", ".md"):
                bundle.write(item, item.relative_to(gallery),
                             compress_type=zipfile.ZIP_STORED if item.suffix == ".png" else zipfile.ZIP_DEFLATED)


def review(root, args, env, expected):
    start = time.monotonic()
    outputs = root / "ReviewGallery"
    outputs.mkdir(exist_ok=True)
    key = f"{args.scope}-{args.device}-{args.appearance}-{'audit' if args.audit else 'fast'}"
    previous = next((p.parent / "gallery" for p in sorted(outputs.glob(f"*-{key}-*/complete"), reverse=True)
                     if (p.parent / "gallery/summary.json").is_file()), None)
    stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
    directory = Path(tempfile.mkdtemp(prefix=f"{stamp}-{key}-", dir=outputs))
    captures, gallery = directory / "captures", directory / "gallery"
    captures.mkdir()
    (directory / "logs").mkdir()
    print(f"Saving this review in {directory}")
    env["GITHUB_SHA"] = revision(root)
    failures = []
    for device in args.devices:
        print(f"\nStarting the {device} iPhone review.")
        status = run_device(root, env, directory, device, args)
        if status:
            failures.append(f"{device} (exit {status})")
            print(f"Check {directory / 'logs' / (device + '.log')} for Xcode details.", file=sys.stderr)
            if status in (129, 130, 143) or status < 0:
                raise KeyboardInterrupt
    print("\nPreparing the gallery…")
    report = build_gallery(captures, gallery, previous, expected, devices=args.devices,
                           appearances=args.appearances, audited=args.audit, local=True,
                           failed_runs=failures)
    total = len(expected) * len(args.devices) * len(args.appearances)
    complete = not failures and report["captures"] == total
    minutes, seconds = divmod(int(time.monotonic() - start), 60)
    print(f"{report['captures']}/{total} screenshots in {minutes}m {seconds}s.")
    for warning in report["warnings"]:
        print(warning)
    if not report["captures"]:
        print("No screenshots. Check Xcode → Settings → Components for an installed iOS 17 or newer simulator runtime.",
              file=sys.stderr)
        return 1
    archive = directory / "PokeDen-UI-Review.zip"
    save_archive(gallery, archive)
    if complete:
        (directory / "complete").touch()
        # Only remove this run's temporary input after publishing the complete gallery and ZIP.
        shutil.rmtree(captures)
    page = gallery / "index.html"
    print(f"Gallery  {page}\nZIP      {archive}")
    if not args.no_open:
        try:
            subprocess.run(["/usr/bin/open", str(page)], check=True, timeout=15)
        except (OSError, subprocess.SubprocessError):
            print("Open the gallery path above in your browser.")
    if not complete:
        print("Partial review. Check the logs in this run's folder.", file=sys.stderr)
    return 0 if complete else 1


def main(argv=None):
    args = options(argv)
    expected = screens(args.scope)
    total = len(expected) * len(args.devices) * len(args.appearances)
    heading = (f"PokeDen · {args.scope} · {args.device} · {args.appearance} · "
               f"{total} screenshots · audits {'on' if args.audit else 'off'}")
    if args.plan:
        print("\n".join([heading, *sorted(expected)]))
        return 0
    print(heading)
    env = mac_environment()
    cache = ROOT / ".build/SimulatorReview"
    cache.mkdir(parents=True, exist_ok=True)
    with (cache / "review.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise RuntimeError("Another local review is using this checkout. Let it finish before starting another.")
        return review(ROOT, args, env, expected)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, signal.default_int_handler)
    signal.signal(signal.SIGHUP, signal.default_int_handler)
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        print("Review stopped.", file=sys.stderr)
        sys.exit(130)
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as exc:
        print(f"Review could not finish. {exc}", file=sys.stderr)
        sys.exit(1)
