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
from review_server import active, latest
from ui_review_capture import screens


def atomic_text(path, text):
    temporary = path.with_suffix(".tmp")
    temporary.write_text(text, encoding="utf-8")
    temporary.replace(path)


def show_dashboard(root, no_open):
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
set choices to {{"Full review · 3 iPhones · iOS 27.0", "Quick review · 1 iPhone", "Open dashboard", "Stop current review"}}
set selectedAction to choose from list choices with title "PokeDen Review" with prompt "Choose a simulator review or view the latest results." default items {{item 1 of choices}}
if selectedAction is false then return
set picked to item 1 of selectedAction
if picked is item 1 of choices then
    set argumentsText to " full --testers --ios 27.0"
else if picked is item 2 of choices then
    set argumentsText to " quick"
else if picked is item 3 of choices then
    set argumentsText to " --dashboard"
else
    display dialog "Stop this review and clean up its temporary simulators?" buttons {{"Cancel", "Stop"}} default button "Cancel"
    set argumentsText to " --stop"
end if
try
    set responseText to do shell script (launcher & argumentsText)
    if picked is item 4 of choices or responseText contains "Open the dashboard address" then display dialog responseText buttons {{"OK"}} default button "OK"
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
    folder = latest(root)
    if args.stop:
        if not active(root) or json.loads((folder / "logs/run.json").read_text()).get("finished"):
            raise RuntimeError("No active background review.")
        # Only this run watches this file. Never signal a PID left by a previous run.
        (folder / "stop").touch()
        print("Stop requested. The runner will clean up its temporary simulators.")
    else:
        print(f"Log  {folder / 'logs/review.log'}")
        show_dashboard(root, args.no_open)
    return 0


def start(root, args, argv, lock):
    state = dict(scope=args.scope, devices=args.devices, appearances=args.appearances,
                 audit=args.audit, expected=sorted(screens(args.scope)), started=time.time(),
                 status="running", exit_code=None, message="")
    folder = review_mac.new_directory(root, args)
    manifest = folder / "logs/run.json"
    atomic_text(manifest, json.dumps(state))
    log = folder / "logs/review.log"
    with log.open("xb") as output:
        # Inherit the already-held build lock without any gap between processes.
        subprocess.Popen([sys.executable, "-u", "scripts/review_background.py",
                          str(lock.fileno()), str(folder), *argv], cwd=root,
                         pass_fds=(lock.fileno(),), start_new_session=True,
                         stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.STDOUT)
    atomic_text(root / ".build/SimulatorReview/latest", folder.name)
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

    def watch_stop():
        while not done.wait(0.4):
            if (folder / "stop").exists():
                os.kill(os.getpid(), signal.SIGTERM)
                return

    threading.Thread(target=watch_stop, daemon=True).start()
    code = 1
    try:
        code = review_mac.execute(args, folder)
    except KeyboardInterrupt:
        code = 130
        state["message"] = "Review stopped."
    except Exception as exc:
        traceback.print_exc()
        state["message"] = f"Review could not finish. {exc}"
    finally:
        done.set()
        state.update(finished=time.time(), exit_code=code,
                     status="passed" if code == 0 else "interrupted" if code == 130 else "failed")
        print(state["message"] or f"Review {state['status']} (exit {code}).")
        atomic_text(manifest, json.dumps(state))
    return code


if __name__ == "__main__":
    with os.fdopen(int(sys.argv[1]), "a") as inherited_lock:
        os.set_inheritable(inherited_lock.fileno(), False)
        sys.exit(worker(Path(sys.argv[2]), sys.argv[3:]))
