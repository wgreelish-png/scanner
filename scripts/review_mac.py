"""Start a PokeDen simulator review in the background with a live local dashboard."""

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

from check_simulator_coverage import missing_tests
from prepare_ui_simulator import (TESTER_TARGETS, describe_selection, ios_version, parse_tester_ios,
                                  select_device, simulator_inventory)
from review_scheduler import schedule
from ui_review_capture import SCOPES, screens
from ui_review_gallery import APPEARANCES, DEVICES, build_gallery

ROOT = Path(__file__).resolve().parents[1]


def options(argv=None):
    parser = argparse.ArgumentParser(prog="./review.command", description=__doc__,
        epilog="Examples: ./review.command tags   |   ./review.command --testers --check   |   ./review.command full --testers")
    parser.add_argument("scope", choices=SCOPES, nargs="?", default="quick",
                        help="Quick visits every screen on one phone. Full reviews all sizes and both appearances with audits.")
    parser.add_argument("--binder-page", choices=("duplicates", "sleeves", "gaps", "vintage", "mixed"),
                        help="Select the saved page for binder screenshots from the local photo pack.")
    parser.add_argument("--device", choices=(*DEVICES, "all"), help="Default is standard, or all for full.")
    parser.add_argument("--max-parallel", type=int, choices=(1, 2, 3), default=3,
                        help="Cap simultaneous phones. The Mac adjusts automatically. Use 1 for serial reviews.")
    parser.add_argument("--testers", action="store_true",
                        help="Use the three tester models and iOS versions. Add --device for one.")
    runtime = parser.add_mutually_exclusive_group()
    runtime.add_argument("--allow-patch-fallback", action="store_true",
                         help="With --testers, accept the closest installed patch of the same iOS major.minor.")
    runtime.add_argument("--ios", metavar="VERSION", type=parse_tester_ios,
                         help="Run the selected tester models on one specific installed version, e.g. --testers --ios 27.0.")
    parser.add_argument("--appearance", choices=(*APPEARANCES, "both"), help="Default is dark, or both for full.")
    parser.add_argument("--audit", action="store_true", help="Include XCTest accessibility audits.")
    parser.add_argument("--no-open", action="store_true", help="Skip automatically opening a browser.")
    preview = parser.add_mutually_exclusive_group()
    preview.add_argument("--plan", action="store_true", help="Show the requested screens without starting Xcode.")
    preview.add_argument("--check", action="store_true", help="Check installed simulator pairs without building or booting.")
    preview.add_argument("--foreground", action="store_true", help="Stay in Terminal and return the test exit code.")
    preview.add_argument("--dashboard", action="store_true", help="Reopen the latest background review without starting tests.")
    preview.add_argument("--stop", action="store_true", help="Ask the active background review to stop and clean up.")
    preview.add_argument("--kill", action="store_true", help="Force quit this review's jobs and clean up its simulators.")
    preview.add_argument("--install-app", action="store_true",
                         help="Create PokeDen Review.app in ~/Applications or beside review.command if access is denied.")
    parser.add_argument("--app-dir", type=Path, metavar="DIR",
                        help="Choose the install folder. Use --install-app --app-dir . for this checkout.")
    args = parser.parse_args(argv)
    if args.app_dir is not None and not args.install_app:
        parser.error("--app-dir requires --install-app")
    if args.binder_page and args.scope not in ("binder", "scanner", "quick", "full"):
        parser.error("--binder-page needs a review that includes Binder Scan")
    if args.allow_patch_fallback and not args.testers:
        parser.error("--allow-patch-fallback requires --testers")
    if args.ios and not args.testers:
        parser.error("--ios requires --testers")
    args.tester_mode = ("patch" if args.allow_patch_fallback else "exact") if args.testers else None
    full = args.scope == "full"
    args.audit |= full
    args.device = args.device or ("all" if full or args.testers else "standard")
    args.appearance = args.appearance or ("both" if full else "dark")
    sizes = tuple(TESTER_TARGETS) if args.testers else DEVICES
    args.devices = sizes if args.device == "all" else (args.device,)
    args.appearances = APPEARANCES if args.appearance == "both" else (args.appearance,)
    return args


def mac_environment():
    if sys.platform != "darwin":
        raise RuntimeError("A Mac with Xcode 16 or newer is required. Use --plan to preview the screens.")
    env = os.environ.copy()
    # Keep the helper scripts on the launcher's interpreter.
    env["PATH"] = str(Path(sys.executable).parent) + os.pathsep + env.get("PATH", "")
    env.setdefault("SCANNER_TEST_TIMEOUT_SECONDS", "1500")
    # Xcode can be silent for 600s while gathering simulator diagnostics.
    # Give it time to close the result bundle before the local idle watchdog.
    env.setdefault("SCANNER_UI_IDLE_TIMEOUT_SECONDS", "660")
    version = subprocess.run(["xcodebuild", "-version"], env=env, capture_output=True, text=True, timeout=60)
    match = re.search(r"Xcode (\d+)", version.stdout)
    if version.returncode or not match or int(match[1]) < 16:
        raise RuntimeError("Open Xcode 16 or newer, complete first launch and select it under Settings → Locations → Command Line Tools.")
    print(version.stdout.splitlines()[0])
    # On failed suites, verbose simulator diagnostics can block result export
    # for the entire idle budget. Leave older Xcodes and CI untouched.
    env.pop("SCANNER_SKIP_VERBOSE_DIAGNOSTICS", None)
    if env.get("SCANNER_REVIEW_DIAGNOSTICS") != "1":
        try:
            help_text = subprocess.run(["xcodebuild", "-help"], env=env, stdout=subprocess.PIPE,
                                       stderr=subprocess.STDOUT, timeout=15).stdout
            if b"-collect-test-diagnostics" in help_text:
                env["SCANNER_SKIP_VERBOSE_DIAGNOSTICS"] = "1"
                print("Skipping verbose simulator diagnostics. XCTest results and attachments stay enabled.")
        except (OSError, subprocess.TimeoutExpired):
            pass
    return env


def revision(root):
    try:
        head = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=root, stderr=subprocess.DEVNULL,
                                       timeout=10, text=True).strip()
        dirty = subprocess.check_output(["git", "status", "--porcelain"], cwd=root, timeout=10)
        return head[:8] + "+local" if dirty else head
    except (OSError, subprocess.SubprocessError):
        return "local"


def device_command(env, directory, device, args, extra):
    command = ["/bin/bash", "scripts/run_ios_tests.sh", "review-" + device, "--local",
               args.scope, args.appearance, "audit" if args.audit else "skip", str(directory)]
    env = env.copy()
    env.pop("SCANNER_REVIEW_TESTERS", None)
    env.pop("SCANNER_REVIEW_IOS", None)
    env.pop("SCANNER_REVIEW_EXTRA", None)
    env.pop("TEST_RUNNER_POKEDEN_BINDER_PAGE", None)
    if args.binder_page:
        env["TEST_RUNNER_POKEDEN_BINDER_PAGE"] = args.binder_page
    if extra:
        env["SCANNER_REVIEW_EXTRA"] = "1"
    if args.tester_mode:
        env["SCANNER_REVIEW_TESTERS"] = args.tester_mode
    if args.ios:
        env["SCANNER_REVIEW_IOS"] = ios_version(args.ios)
    return command, env


def save_archive(gallery, archive):
    # Never include Xcode logs, local settings or raw xcresult attachments.
    with zipfile.ZipFile(archive, "x") as bundle:
        for item in sorted(gallery.rglob("*")):
            if item.is_file() and not item.is_symlink() and item.suffix in (".html", ".json", ".png", ".md"):
                bundle.write(item, item.relative_to(gallery),
                             compress_type=zipfile.ZIP_STORED if item.suffix == ".png" else zipfile.ZIP_DEFLATED)


def review_key(args):
    profile = f"testers-{args.tester_mode}-{args.device}" if args.testers else args.device
    if args.ios:
        profile = f"testers-ios{ios_version(args.ios)}-{args.device}"
    if args.binder_page:
        profile += "-" + args.binder_page
    return f"{args.scope}-{profile}-{args.appearance}-{'audit' if args.audit else 'fast'}"


def new_directory(root, args):
    if args.scope in ("binder", "scanner", "quick", "full") and (root / "Tests/Fixtures/BinderPhotos").is_dir():
        args.binder_page = args.binder_page or "gaps"
    outputs = root / "ReviewGallery"
    outputs.mkdir(exist_ok=True)
    stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
    directory = Path(tempfile.mkdtemp(prefix=f"{stamp}-{review_key(args)}-", dir=outputs))
    (directory / "logs").mkdir()
    return directory


def review(root, args, env, expected, unavailable=(), directory=None):
    start = time.monotonic()
    directory = directory or new_directory(root, args)
    outputs = directory.parent
    previous = next((p.parent / "gallery" for p in sorted(outputs.glob(f"*-{review_key(args)}-*/complete"), reverse=True)
                     if (p.parent / "gallery/summary.json").is_file()), None)
    captures, gallery = directory / "captures", directory / "gallery"
    captures.mkdir()
    print(f"Saving this review in {directory}")
    env["GITHUB_SHA"] = revision(root)
    available = [d for d in args.devices if d not in unavailable]
    failures = []
    if "14-binder-page" in expected:
        photos = root / "Tests/Fixtures/BinderPhotos"
        if photos.is_dir():
            from check_binder_photos import review_check
            # Run recognition once for the whole matrix. A mismatch should
            # leave the UI gallery available for inspection and fail the run.
            try:
                review_check(root)
            except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
                print(f"Binder recognition failed — {error}", file=sys.stderr)
                failures.append("Binder photo recognition")
        elif args.binder_page:
            raise RuntimeError("Install the local binder photo pack in Tests/Fixtures/BinderPhotos first.")
        else:
            print("Binder Scan uses the built-in two-card example. No local photo pack detected.")
    results = schedule(root, directory, available, args.max_parallel,
                       lambda device, extra: device_command(env, directory, device, args, extra))
    cancelled = []
    for device in args.devices:
        if device in unavailable:
            failures.append(f"{device} (runtime unavailable)")
            continue
        status = results[device]
        if status in (130, 137) and any((directory / f"{device}.{action}").exists() for action in ("stop", "kill")):
            cancelled.append(device)
            continue
        if status:
            failures.append(f"{device} (exit {status})")
            print(f"Check {directory / 'logs' / (device + '.log')} for Xcode details.", file=sys.stderr)
    print("\nPreparing the gallery…")
    report = build_gallery(captures, gallery, previous, expected, devices=args.devices,
                           appearances=args.appearances, audited=args.audit, local=True,
                           failed_runs=failures, cancelled=cancelled)
    total = len(expected) * len(args.devices) * len(args.appearances)
    complete = not failures and not cancelled and report["captures"] == total
    incomplete_code = 1
    if cancelled and not failures:
        incomplete_code = 137 if any(results[d] == 137 for d in cancelled) else 130
    minutes, seconds = divmod(int(time.monotonic() - start), 60)
    print(f"{report['captures']}/{total} screenshots in {minutes}m {seconds}s.")
    for warning in report["warnings"]:
        print(warning)
    if not report["captures"]:
        if cancelled:
            return incomplete_code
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
    return 0 if complete else incomplete_code


def check_devices(args):
    inventory = simulator_inventory()
    print(f"Simulator SDK {inventory[2]}")
    missing = set()
    for size in args.devices:
        try:
            selection = select_device(*inventory, size, args.tester_mode, args.ios)
            print(f"{size} · {describe_selection(selection, size, args.tester_mode)}")
        except ValueError as error:
            missing.add(size)
            print(f"{size} · {error}", file=sys.stderr)
    return missing


def execute(args, directory=None):
    if not args.check and (ROOT / ".git").exists():
        try:
            gap = missing_tests(ROOT)
            if gap:
                print(f"Warning: {gap}", file=sys.stderr)
        except (OSError, subprocess.SubprocessError, UnicodeError) as error:
            print(f"Could not check local simulator test edits. {error}", file=sys.stderr)
    expected = screens(args.scope)
    if "14-binder-page" in expected and (ROOT / "Tests/Fixtures/BinderPhotos").is_dir():
        args.binder_page = args.binder_page or "gaps"
        print(f"Binder screenshots use the {args.binder_page} replay. They will contain the local photo.")
    total = len(expected) * len(args.devices) * len(args.appearances)
    heading = (f"PokeDen · {args.scope} · {args.device} · {args.appearance} · "
               f"{total} screenshots · audits {'on' if args.audit else 'off'}")
    print(heading)
    if len(args.devices) > 1:
        print("One phone at a time." if args.max_parallel == 1 else
              f"Automatic scheduling · up to {min(len(args.devices), args.max_parallel)} phones · "
              "extra phones pause between tests under sustained load.")
    if args.testers:
        for size in args.devices:
            model, version = TESTER_TARGETS[size]
            print(f"Target {size} · {model} · iOS {ios_version(args.ios or version)}")
        if args.ios:
            print("Using the specified iOS version on every selected tester model.")
        if args.allow_patch_fallback:
            print("Same minor version required. Patch fallback enabled.")
    if args.plan:
        print("\n".join(sorted(expected)))
        return 0
    env = mac_environment()
    unavailable = check_devices(args) if args.check or args.testers else set()
    if args.check:
        return int(bool(unavailable))
    if directory and unavailable:
        print("Unavailable simulators: " + ", ".join(sorted(unavailable)))
    if len(unavailable) == len(args.devices):
        print("No matching simulators. Review stopped before building. To keep the models and use one "
              "installed runtime, run with --testers --ios VERSION.", file=sys.stderr)
        return 1
    return review(ROOT, args, env, expected, unavailable, directory)


def main(argv=None):
    argv = sys.argv[1:] if argv is None else argv
    args = options(argv)
    if args.plan or args.check:
        return execute(args)
    if args.install_app or args.dashboard or args.stop or args.kill:
        import review_background
        return review_background.control(ROOT, args)
    cache = ROOT / ".build/SimulatorReview"
    cache.mkdir(parents=True, exist_ok=True)
    with (cache / "review.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise RuntimeError("Another local review is using this checkout. Let it finish before starting another.")
        if args.foreground:
            return execute(args)
        if sys.platform != "darwin":
            raise RuntimeError("A Mac with Xcode is required. Use --plan to preview the screens.")
        import review_background
        return review_background.start(ROOT, args, argv, lock)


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
