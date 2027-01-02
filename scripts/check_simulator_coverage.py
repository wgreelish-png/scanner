"""Flag app diffs without corresponding edits to iOS Simulator test cases."""

from __future__ import annotations

import argparse
import os
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
APP = ("CardShowScanner/", "Config/", "CardShowScanner.xcodeproj/project.pbxproj")
TESTS = ("Tests/", "UITests/")
UI_SOURCE = re.compile(r"(?:Views?|Controls|Picker|AppNavigation|CardShowScannerApp)\.swift$")
# Like ui_review_capture.screens, follow the indentation of the XCTest method.
METHOD = re.compile(
    r"^([ \t]*)(?:@\w+[ \t]+)*func\s+test\w+\s*\(\s*\)[^{]*\{(?:([^\n]*)\}[ \t]*$|(.*?)^\1\})",
    re.MULTILINE | re.DOTALL,
)
COMMENT_OR_STRING = re.compile(r'"(?:\\.|[^"\\\n])*"|//[^\n]*|/\*.*?\*/', re.DOTALL)
SPACE_OR_STRING = re.compile(r'"(?:\\.|[^"\\\n])*"|[ \t]+')
ASSERTION = re.compile(r"\b(?:XCTAssert\w*|XCTUnwrap|(?:assert|expect|verify)\w*)\s*\(")


def git(root, *args):
    try:
        return subprocess.check_output(["git", *args], cwd=root, stderr=subprocess.PIPE, timeout=30)
    except subprocess.CalledProcessError as error:
        # The default exception string omits Git's actual reason. Show the
        # first line without forwarding follow-up shell commands from stderr.
        detail = (error.stderr or b"").decode(errors="replace").strip() or "No error details from Git."
        raise subprocess.SubprocessError(
            f"git {args[0]} failed (exit {error.returncode}). {detail.splitlines()[0][:500]} "
            "Check git status and git rev-parse --verify HEAD in the scanner checkout."
        ) from error


def case_bodies(source):
    """Compare executable lines in XCTest cases using this project's assertion conventions."""
    def keep_string(match):
        return match[0] if match[0].startswith('"') else ""

    source = COMMENT_OR_STRING.sub(keep_string, source)
    bodies = set()
    for match in METHOD.finditer(source):
        body = match[2] or match[3] or ""
        if ASSERTION.search(body):
            bodies.add(frozenset(SPACE_OR_STRING.sub(keep_string, line) for line in body.splitlines() if line.strip()))
    return bodies


def missing_tests(root, base="HEAD"):
    # Compare the whole working tree, including the index and new files. In CI
    # this is a clean checkout of the event's head, never a synthetic PR merge.
    changes = git(root, "diff", "--name-status", "--no-renames", "-z", base, "--", *APP, *TESTS)
    fields = iter(os.fsdecode(changes).split("\0")[:-1])
    paths = {name: status for status, name in zip(fields, fields)}
    untracked = git(root, "ls-files", "-z", "--others", "--exclude-standard", "--", *APP, *TESTS)
    paths.update({p: "A" for p in os.fsdecode(untracked).split("\0") if p})
    app = sorted(p for p in paths if p.startswith(APP))
    if not app:
        return None

    needs_ui = any(UI_SOURCE.search(p) for p in app)
    for folder in (("UITests/",) if needs_ui else TESTS):
        old, new = set(), set()
        for name, status in paths.items():
            if not re.fullmatch(folder + r"[^/]+\.swift", name):
                continue
            if status != "A":
                old.update(case_bodies(git(root, "show", f"{base}:{name}").decode()))
            path = root / name
            if path.is_file() and not path.is_symlink():
                new.update(case_bodies(path.read_text(encoding="utf-8")))
        # Removing checks or moving the same test into another file adds no coverage.
        if any(not any(body <= prior for prior in old) for body in new - old):
            return None

    target = "UITests/" if needs_ui else "Tests/ or UITests/"
    return (f"Update simulator coverage in {target} for {', '.join(app)}. "
            "Add or extend a test case that asserts the changed behavior.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", default="HEAD", help="Compare the working tree to this Git revision.")
    args = parser.parse_args()
    try:
        base = args.base
        if base == "0" * 40:  # First push of a new work branch.
            base = git(ROOT, "merge-base", "origin/main", "HEAD").decode().strip()
        gap = missing_tests(ROOT, base)
    except (OSError, subprocess.SubprocessError, UnicodeError) as error:
        print(f"Cannot check simulator test changes against {args.base!r}. {error}", file=sys.stderr)
        return 2
    if gap:
        print(gap, file=sys.stderr)
        return 1
    print("No missing simulator test edits detected. Review assertions and run the affected suites.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
