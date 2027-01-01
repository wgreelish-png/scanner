"""Measure macOS headroom for one additional local simulator at a time."""

from __future__ import annotations

import os
import re
import subprocess
import sys


GIB = 1024 ** 3
# Budget for one additional build and simulator, leaving room for the Mac.
START_GIB = 4 + 2
START_IDLE = 35
LOW_GIB = 1.5
LOW_IDLE = 5


def _read(*command, timeout=1):
    return subprocess.run(command, stdin=subprocess.DEVNULL, capture_output=True,
                          env=dict(os.environ, LC_ALL="C"), check=True, encoding="ascii",
                          timeout=timeout).stdout


def _idle(output):
    # The first top report covers time since boot. Require a full second report.
    lines = [line.strip() for line in output.splitlines() if line.strip().startswith("CPU usage:")]
    if len(lines) != 2:
        raise ValueError("Missing CPU interval")
    number = r"([0-9]+(?:\.[0-9]+)?)%"
    match = re.fullmatch(rf"CPU usage:\s+{number} user,\s+{number} sys,\s+{number} idle", lines[-1])
    if not match:
        raise ValueError("Unknown CPU format")
    user, system, idle = map(float, match.groups())
    if max(user, system, idle) > 100 or abs(user + system + idle - 100) > 1:
        raise ValueError("Inconsistent CPU sample")
    return idle


def _available(output, total):
    header = re.search(r"\(page size of ([0-9]+) bytes\)", output)
    if not header or int(header[1]) not in (4096, 16384):
        raise ValueError("Unknown page size")
    size = int(header[1])

    def pages(label):
        counts = re.findall(rf"^{label}:[ \t]+([0-9]+)\.[ \t]*$", output, re.MULTILINE)
        if len(counts) != 1 or int(counts[0]) * size > total:
            raise ValueError("Invalid page count")
        return int(counts[0])

    # Inactive and file-backed pages overlap. Cap the reclaimable estimate
    # instead of adding both, and don't add purgeable or speculative pages.
    free = pages("Pages free")
    inactive = pages("Pages inactive")
    cached = pages("File-backed pages")
    if (free + max(inactive, cached)) * size > total:
        raise ValueError("Inconsistent memory sample")
    return (free + min(inactive, cached)) * size / GIB


def assess(active: int, limit: int) -> dict:
    """Return one sample. The scheduler debounces both starts and overloads."""
    unavailable = dict(allow=False, overloaded=False, recovered=False, limit=1, cpu_free=None,
                       memory_free_gib=None, memory_gib=None, cores=None,
                       message="Mac resource readings unavailable. No additional phone will start yet.")
    if sys.platform != "darwin":
        return unavailable
    try:
        # Delta mode without memory map, shared library or process listings.
        idle = _idle(_read("/usr/bin/top", "-d", "-F", "-l", "2", "-s", "1", "-n", "0", timeout=3))
        info = _read("/usr/sbin/sysctl", "-n", "hw.logicalcpu", "hw.memsize",
                     "kern.memorystatus_vm_pressure_level").split()
        if len(info) != 3 or not all(part.isdecimal() for part in info):
            return unavailable
        cores, total, pressure = map(int, info)
        # The sysctl exports dispatch memory pressure flags (normal, warning, critical).
        if cores < 1 or total < GIB or pressure not in (1, 2, 4):
            return unavailable
        available = _available(_read("/usr/bin/vm_stat"), total)
    except (OSError, ValueError, OverflowError, subprocess.SubprocessError):
        return unavailable

    memory = total / GIB
    # Static ceilings limit simultaneous build spikes even on an otherwise idle Mac.
    capacity = 3 if cores >= 12 and memory >= 24 else 2 if cores >= 8 and memory >= 16 else 1
    limit = min(limit, capacity)
    overloaded = pressure != 1 or idle <= LOW_IDLE or available <= LOW_GIB
    recovered = pressure == 1 and idle >= START_IDLE and available >= START_GIB
    if pressure != 1:
        message = "macOS reports elevated memory pressure."
    elif available <= LOW_GIB:
        message = "Very little memory remains available."
    elif idle <= LOW_IDLE:
        message = "The CPU is nearly fully occupied."
    elif active >= limit:
        message = "At the current simulator limit."
    elif available < START_GIB:
        message = f"Waiting for {START_GIB} GiB of available memory."
    elif idle < START_IDLE:
        message = f"Waiting for {START_IDLE}% idle CPU."
    else:
        message = "The Mac has room for another simulator."
    return dict(allow=recovered and active < limit, overloaded=overloaded, recovered=recovered,
                limit=limit, message=message, cpu_free=idle, memory_free_gib=round(available, 2),
                memory_gib=round(memory, 2), cores=cores)
