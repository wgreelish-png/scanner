#!/usr/bin/env python3
"""Compare an authorized scanner JS capture with the bundled runtime, entirely offline."""

import argparse
import csv
import hashlib
import io
import json
import os
from pathlib import Path
import re
import stat
import tempfile
from urllib.parse import urlsplit
import zipfile


RUNTIME = Path(__file__).resolve().parents[1] / "CardShowScanner/Resources/ScannerRuntime"
MIB = 1024 * 1024
DOT_FIELDS = {"original_public_url", "archive_path", "size_bytes", "http_status", "sha256"}
WATCH_FIELDS = {"host", "path", "v", "observation", "verification", "http_status", "saved_file", "bytes", "sha256"}
HASH = re.compile(r"[0-9a-f]{64}")
VERSION = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,95}")
SEGMENT = re.compile(r"[A-Za-z0-9_@-][A-Za-z0-9_@.-]*")


def digest(data):
    return hashlib.sha256(data).hexdigest()


def source(url):
    """A capture may change the version, never the pinned host or pathname."""
    u = urlsplit(url)
    allowed = {"tcgtracking.com": ("/newscanplus/assets/",),
               "nsp-static.tcgtracking.com": ("/newscanplus/assets/", "/assets/", "/js/", "/vendor/")}
    if (u.scheme != "https" or u.netloc not in allowed or not u.path.startswith(allowed[u.netloc])
            or not u.path.endswith((".js", ".mjs")) or not all(SEGMENT.fullmatch(p) for p in u.path[1:].split("/"))):
        raise ValueError("Unexpected scanner origin or script path")
    base = "https://" + u.netloc + u.path
    version = u.query.removeprefix("v=")
    if url != base and (not VERSION.fullmatch(version) or url != base + "?v=" + version):
        raise ValueError("Unexpected scanner URL parameters")
    return base, version


def capture_rows(archive):
    infos = archive.infolist()
    if len(infos) > 2048 or sum(i.file_size for i in infos) > 128 * MIB:
        raise ValueError("Capture exceeds size limits")
    names = set()
    for info in infos:
        name = info.filename
        if (name in names or not name.isascii() or any(ord(ch) < 32 for ch in name)
                or not all(p and p not in (".", "..") for p in name.rstrip("/").split("/"))
                or "\\" in name or ":" in name or info.orig_filename != name
                or stat.S_ISLNK(info.external_attr >> 16)):
            raise ValueError("Unsafe or duplicate ZIP member")
        names.add(name)
    if "manifest.csv" not in names or archive.getinfo("manifest.csv").file_size > MIB:
        raise ValueError("Missing or oversized manifest.csv")
    rows = csv.DictReader(io.StringIO(archive.read("manifest.csv").decode("utf-8-sig"), newline=""), strict=True)
    columns = set(rows.fieldnames or [])
    dot = DOT_FIELDS <= columns
    if dot == (WATCH_FIELDS <= columns) or len(columns) != len(rows.fieldnames or []):
        raise ValueError("Expected a DOT or Quick Scan Watch manifest.csv")
    captured = {}
    for row in rows:
        if None in row or None in row.values():
            raise ValueError("Malformed CSV row")
        if dot:
            url, member, size = row["original_public_url"], row["archive_path"], row["size_bytes"]
        else:
            url = "https://" + row["host"] + row["path"] + ("?v=" + row["v"] if row["v"] else "")
            member, size = row["saved_file"], row["bytes"]
        base, version = source(url)
        observed = captured.setdefault(base, [])
        if not member:
            continue  # Declared, failed, redacted or hash-only. No verified bytes.
        u = urlsplit(base)
        reported_member = member
        if dot:
            expected = u.netloc + u.path
            if "version_parameter_v" in row and version != row["version_parameter_v"]:
                raise ValueError("DOT version and URL disagree")
            mime = row.get("content_type", "").partition(";")[0].lower().strip()
            if mime and not re.fullmatch(r"(?:application|text)/(?:x-)?(?:java|ecma)script", mime):
                raise ValueError("DOT entry reports a non-script content type")
        else:
            if (u.netloc != row["host"] or u.path != row["path"] or version != row["v"]
                    or row["verification"] != "retrieved" or row.get("observation") != "requested"):
                raise ValueError("Watch entry does not identify a retrieved script")
            expected = "scanner/" + u.netloc + "/" + ("v-" + version if version else "unversioned") + u.path
            reported_member = re.sub(r"^alternate/[0-9]+/", "", member)
        if (reported_member != expected or member not in names or row["http_status"] != "200"
                or not HASH.fullmatch(row["sha256"]) or not re.fullmatch(r"[0-9]{1,9}", size)
                or not 0 < int(size) == archive.getinfo(member).file_size <= 16 * MIB):
            raise ValueError("Capture manifest and script entry disagree")
        observed.append((url, member, row["sha256"]))
    return captured


def read_source(archive, entry):
    _, member, checksum = entry
    data = archive.read(member)
    if digest(data) != checksum:
        raise ValueError("Captured bytes failed SHA-256 verification")
    script = data.decode("utf-8-sig").lstrip()
    if not script or script.startswith("<") or "\x00" in script:
        raise ValueError("Capture contains an empty or non-script payload")
    return data


def replace_file(path, data):
    staged = tempfile.NamedTemporaryFile(dir=path.parent, delete=False)
    try:
        with staged:
            staged.write(data)
        os.chmod(staged.name, stat.S_IMODE(path.stat().st_mode))
        os.replace(staged.name, path)
    finally:
        Path(staged.name).unlink(missing_ok=True)


def apply_pin(runtime, manifest_bytes, manifest, pin, entry, data):
    # Keep concurrent invocations from losing another path's new manifest pin.
    lock = runtime / ".scanner-update.lock"
    lock.touch(exist_ok=False)
    try:
        path = runtime / pin["path"][1:]
        if not pin["path"].startswith("/newscanplus/assets/") or path.resolve() != path or not path.is_file():
            raise ValueError("Unsafe or missing local pinned file")
        manifest_path = runtime / "manifest.json"
        if manifest_path.is_symlink() or manifest_path.read_bytes() != manifest_bytes:
            raise ValueError("Local manifest changed during review")
        original = path.read_bytes()
        if digest(original) != pin["sha256"] or len(original) != pin["bytes"]:
            raise ValueError("Local file differs from its pin; preserve the local edit")
        if entry[2] == pin["sha256"]:
            return
        pin.update(url=entry[0], sha256=entry[2], bytes=len(data))
        updated = (json.dumps(manifest, ensure_ascii=False, indent=2) + "\n").encode()
        replace_file(path, data)
        try:
            replace_file(manifest_path, updated)
        except OSError:
            replace_file(path, original)
            raise
    finally:
        lock.unlink()


def review(zip_path, runtime, feature=None, path=None, apply=False):
    if apply and not path:
        raise ValueError("--apply requires one explicit --path")
    if apply and runtime.is_symlink():
        raise ValueError("Cannot apply to a symlinked runtime directory")
    runtime = runtime.resolve()
    manifest_bytes = (runtime / "manifest.json").read_bytes()
    manifest = json.loads(manifest_bytes)
    pins = manifest["files"]
    selected = [p for p in pins if (feature is None or p.get("feature") == feature) and (path is None or p["path"] == path)]
    if not selected or (path and len(selected) != 1):
        raise ValueError("Unknown or ambiguous pinned path/feature")
    if zip_path.stat().st_size > 128 * MIB:
        raise ValueError("Capture exceeds size limits")
    with zipfile.ZipFile(zip_path) as archive:
        captured = capture_rows(archive)
        for pin in selected:
            base, _ = source(pin["url"])
            entries = captured.get(base)
            protected = "adaptation" in pin or "upstream_sha256" in pin
            original = pin.get("upstream_sha256") if protected else pin["sha256"]
            # Different version URLs can legitimately refer to the same captured bytes.
            verified = {}
            for candidate in entries or []:
                member = candidate[1]
                if member not in verified:
                    data = read_source(archive, candidate)
                    verified[member] = candidate[2]
                elif verified[member] != candidate[2]:
                    raise ValueError("Conflicting hashes for the same ZIP member")
            hashes = set(verified.values())
            if not entries:
                status = "NOT CAPTURED" if entries is None else "OBSERVED WITHOUT BYTES"
            elif len(hashes) > 1:
                status = "MULTIPLE CAPTURES (conflicting bytes)"
            else:
                entry = next((candidate for candidate in entries if candidate[0] == pin["url"]), entries[0])
                status = "UNCHANGED" if entry[2] == original else "CHANGED" if original else "UPSTREAM HASH UNKNOWN"
            print(f"{status}{' (adapted, manual review)' if protected else ''}  {pin['path']}")
            if status == "CHANGED":
                print(f"  SHA-256  {original} -> {entry[2]}")
            if apply:
                if protected or len(hashes) != 1:
                    raise ValueError("Only a single verified version of an unadapted pin can be applied")
                apply_pin(runtime, manifest_bytes, manifest, pin, entry, data)
                if status == "CHANGED":
                    print("Updated script and manifest pin. Verify with python3 scripts/check_scanner_runtime.py")
        if feature is None and path is None:
            for base in sorted(captured.keys() - {source(p["url"])[0] for p in pins}):
                print("UNPINNED (review only)  " + base)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("capture", type=Path, help="DOT or Quick Scan Watch ZIP with manifest.csv")
    subject = parser.add_mutually_exclusive_group()
    subject.add_argument("--feature", help="exact feature name in the pinned manifest")
    subject.add_argument("--path", help="exact bundled path, e.g. /newscanplus/assets/js/app/variants/pokemon.js")
    parser.add_argument("--apply", action="store_true", help="replace the single selected unadapted script and repin it")
    args = parser.parse_args()
    try:
        review(args.capture, RUNTIME, args.feature, args.path, args.apply)
    except (OSError, ValueError, KeyError, TypeError, csv.Error, zipfile.BadZipFile, RuntimeError) as exc:
        parser.exit(1, f"scanner_update: {exc}\n")


if __name__ == "__main__":
    main()
