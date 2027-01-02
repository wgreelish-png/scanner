"""Detach the simulator review from its launching terminal. No login item or daemon install."""

from __future__ import annotations

import errno
import json
import os
from pathlib import Path
import select
import signal
import subprocess
import sys
import tempfile
import threading
import time
import traceback

import review_mac
import review_retry
from review_server import active, latest, read_manifest, request_control


def atomic_text(path, text):
    temporary = path.with_suffix(".tmp")
    temporary.write_text(text, encoding="utf-8")
    temporary.replace(path)


def show_dashboard(root, no_open, choose_phones=False):
    # A running viewer is shared across launches in this checkout. The short
    # handshake ends before any Xcode work has to finish.
    cache = root / ".build/SimulatorReview"
    with (cache / "dashboard.log").open("a") as log:
        viewer = subprocess.Popen(
            [sys.executable, "-u", "scripts/review_server.py"], cwd=root,
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=log, start_new_session=True)
        with viewer.stdout as pipe:
            port = pipe.readline().strip() if select.select([pipe], [], [], 8)[0] else b""
    if not port.isdigit():
        raise RuntimeError(f"Dashboard unavailable. See {cache / 'dashboard.log'}.")
    url = f"http://127.0.0.1:{int(port)}/"
    if choose_phones:
        url += "#phones"
    print(f"Dashboard  {url}")
    if not no_open:
        try:
            subprocess.run(["/usr/bin/open", url], check=True, timeout=10)
        except (OSError, subprocess.SubprocessError):
            print("Open the dashboard address above in a browser.")


def compile_app(source, destination):
    # Build beside the destination. A failed compile must not leave a partial
    # bundle at the final path or change any existing launcher.
    destination.parent.mkdir(parents=True, exist_ok=True)
    if os.path.lexists(destination):
        raise RuntimeError(f"{destination} already exists. Choose another --app-dir or move it aside.")
    with tempfile.TemporaryDirectory(prefix=".pokeden-install-", dir=destination.parent) as staging:
        app = Path(staging) / destination.name
        try:
            subprocess.run(["/usr/bin/osacompile", "-o", str(app), "-e", source],
                           capture_output=True, text=True, errors="replace", timeout=60, check=True)
        except subprocess.TimeoutExpired:
            raise RuntimeError("The Mac app compiler timed out after 60 seconds.") from None
        except subprocess.CalledProcessError as exc:
            message = (exc.stderr or exc.stdout or "").strip()
            if any(reason in message.lower() for reason in
                   ("permission denied", "operation not permitted", "read-only file system")):
                raise PermissionError(errno.EACCES, "Cannot write the app", str(destination)) from None
            # The exception itself contains the complete AppleScript command.
            detail = message.splitlines()[0][:200] if message else f"exit {exc.returncode}"
            raise RuntimeError(f"Mac app compilation failed. {detail}") from None
        if not (app / "Contents/Info.plist").is_file():
            raise RuntimeError("The Mac app compiler did not produce a complete launcher.")
        if os.path.lexists(destination):
            raise RuntimeError(f"{destination} appeared during installation. It was left unchanged.")
        app.rename(destination)


def install_app(root, app_dir=None):
    launcher = str(root / "review.command").replace("\\", "\\\\").replace('"', '\\"')
    source = f'''
set launcher to "/bin/bash " & quoted form of "{launcher}"
set choices to {{"Choose phones…", "Full review · Automatic · iOS 27.0", "Full review · One at a time · iOS 27.0", "Quick review · 1 iPhone", "Open dashboard", "Stop current review", "Kill current review"}}
set selectedAction to choose from list choices with title "PokeDen Review" with prompt "Choose a simulator review or view the latest results." default items {{item 1 of choices}}
if selectedAction is false then return
set picked to item 1 of selectedAction
if picked is item 1 of choices then
    set argumentsText to " --choose-phones"
else if picked is item 2 of choices then
    set argumentsText to " full --testers --ios 27.0"
else if picked is item 3 of choices then
    set argumentsText to " full --testers --ios 27.0 --max-parallel 1"
else if picked is item 4 of choices then
    set argumentsText to " quick"
else if picked is item 5 of choices then
    set argumentsText to " --dashboard"
else if picked is item 6 of choices then
    display dialog "Stop this review and clean up its temporary simulators?" buttons {{"Cancel", "Stop"}} default button "Cancel"
    set argumentsText to " --stop"
else
    display dialog "Force quit all jobs in this review? Unfinished results may be lost." buttons {{"Cancel", "Kill"}} default button "Cancel" with icon caution
    set argumentsText to " --kill"
end if
try
    set responseText to do shell script (launcher & argumentsText)
    if picked is item 6 of choices or picked is item 7 of choices or responseText contains "Open the dashboard address" then display dialog responseText buttons {{"OK"}} default button "OK"
on error reason
    display alert "PokeDen Review" message reason
end try
'''
    folders = [app_dir.expanduser().absolute()] if app_dir is not None else [Path.home() / "Applications", root]
    for index, folder in enumerate(folders):
        destination = folder / "PokeDen Review.app"
        try:
            compile_app(source, destination)
        except OSError as exc:
            if exc.errno not in (errno.EACCES, errno.EPERM, errno.EROFS):
                raise
            if index + 1 == len(folders):
                raise RuntimeError(f"Cannot write to {folder}. Choose a writable --app-dir or run "
                                   "./review.command full --testers --ios 27.0 without installing.") from None
            print(f"Cannot write to {folder}. Trying the scanner folder instead.")
            continue
        print(f"Created {destination}")
        return destination


def control(root, args):
    if args.install_app:
        install_app(root, args.app_dir)
        return 0
    cache = root / ".build/SimulatorReview"
    if args.choose_phones or (args.dashboard and not (cache / "latest").exists()):
        cache.mkdir(parents=True, exist_ok=True)
        show_dashboard(root, args.no_open, choose_phones=True)
        return 0
    folder = latest(root)
    if args.stop or args.kill:
        state = read_manifest(folder)
        if not active(root) or state.get("finished"):
            raise RuntimeError("No active background review.")
        if state.get("control_version") != 1:
            if args.kill:
                raise RuntimeError("This review predates Kill. Use Stop current review instead.")
            (folder / "stop").touch(exist_ok=False)
            print("Stop requested. The runner will clean up its temporary simulators.")
        else:
            print(request_control(root, folder.name, "all", "kill" if args.kill else "stop"))
    else:
        print(f"Log  {folder / 'logs/review.log'}")
        show_dashboard(root, args.no_open)
    return 0


def start(root, args, argv, lock, *, from_dashboard=False):
    state = dict(scope=args.scope, devices=args.devices, appearances=args.appearances,
                 audit=args.audit, expected=sorted(review_mac.expected_screens(args)), started=time.time(),
                 phones=args.phones, binder_page=args.binder_page,
                 status="running", exit_code=None, message="", control_version=1, max_parallel=args.max_parallel)
    if args.retry_methods:
        state.update(retry_of=args.retry_of, retry_methods=args.retry_methods, expected_by_row=args.expected_by_row)
    folder = review_mac.new_directory(root, args)
    manifest = folder / "logs/run.json"
    atomic_text(manifest, json.dumps(state))
    log = folder / "logs/review.log"
    with log.open("xb") as output:
        # Inherit the already-held build lock without any gap between processes.
        process = subprocess.Popen([sys.executable, "-u", "scripts/review_background.py",
                                    str(lock.fileno()), str(folder), *argv], cwd=root,
                                   pass_fds=(lock.fileno(),), start_new_session=True,
                                   stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.STDOUT)
    atomic_text(root / ".build/SimulatorReview/latest", folder.name)
    if from_dashboard:
        # Unlike a Terminal launcher the HTTP server stays alive after the job.
        threading.Thread(target=process.wait, daemon=True).start()
        return 0
    print(f"Background review started. You can close Terminal.\nLog  {log}")
    try:
        show_dashboard(root, args.no_open)
    except (OSError, RuntimeError) as exc:
        print(f"Tests are still running. {exc} Retry with ./review.command --dashboard.", file=sys.stderr)
        return 1
    return 0


def worker(folder, argv):
    args = review_mac.options(argv)
    args.no_open = True
    manifest = folder / "logs/run.json"
    state = json.loads(manifest.read_text())
    signal.signal(signal.SIGTERM, signal.default_int_handler)
    signal.signal(signal.SIGHUP, signal.SIG_IGN)
    done = threading.Event()
    # Device discovery runs in this process before the phone shells exist.
    os.environ["SCANNER_REVIEW_KILL_FILE"] = str(folder / "kill")

    def watch_stop():
        while not done.wait(0.4):
            if (folder / "stop").exists() or (folder / "kill").exists():
                os.kill(os.getpid(), signal.SIGTERM)
                return

    threading.Thread(target=watch_stop, daemon=True).start()
    code = 1
    try:
        if args.retry_failed is not None:
            review_retry.configure(args, state)
            if args.expected_by_row != state["expected_by_row"]:
                raise ValueError("Review captures changed during launch. Retry from the current checkout.")
        code = review_mac.execute(args, folder)
        if code in (130, 137):
            state["message"] = "One or more phone jobs were cancelled. This review is incomplete."
    except (KeyboardInterrupt, SystemExit) as exc:
        # process_budget may be supervising a preflight command when TERM arrives.
        if isinstance(exc, SystemExit) and exc.code != 128 + signal.SIGTERM:
            raise
        forced = (folder / "kill").exists()
        code = 137 if forced else 130
        state["message"] = "Review killed." if forced else "Review stopped."
    except Exception as exc:
        traceback.print_exc()
        state["message"] = f"Review could not finish. {exc}"
    finally:
        done.set()
        state.update(finished=time.time(), exit_code=code,
                     status="passed" if code == 0 else "interrupted" if code in (130, 137) else "failed")
        print(state["message"] or f"Review {state['status']} (exit {code}).")
        if code:
            try:
                review_mac.interrupted_archive(folder, args, state)
            except Exception:
                # Packaging must not hide a failed preflight or change its exit code.
                traceback.print_exc()
        atomic_text(manifest, json.dumps(state))
    return code


if __name__ == "__main__":
    with os.fdopen(int(sys.argv[1]), "a") as inherited_lock:
        os.set_inheritable(inherited_lock.fileno(), False)
        sys.exit(worker(Path(sys.argv[2]), sys.argv[3:]))
