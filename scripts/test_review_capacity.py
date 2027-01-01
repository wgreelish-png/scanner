"""Exercise local review admission with recorded-format, synthetic Mac readings."""

import subprocess
import sys
import unittest
from unittest.mock import patch

import review_capacity as capacity


TOP = """CPU usage: 98.0% user, 2.0% sys, 0.0% idle
CPU usage: 25.57% user, 4.42% sys, 69.99% idle
"""


def vm_stat(free=1, inactive=5, cached=7, size=16384):
    return f"""Mach Virtual Memory Statistics: (page size of {size} bytes)
Pages free:                   {int(free * capacity.GIB / size)}.
Pages inactive:               {int(inactive * capacity.GIB / size)}.
Pages speculative:            12345.
Pages purgeable:              23456.
File-backed pages:            {int(cached * capacity.GIB / size)}.
"""


class ReviewCapacityTests(unittest.TestCase):
    def sample(self, active=1, limit=3, cores=8, memory=16, pressure=1, top=TOP, vm=None):
        hw = f"{cores}\n{memory * capacity.GIB}\n{pressure}\n"
        with patch.object(sys, "platform", "darwin"), \
                patch.object(capacity, "_read", side_effect=[top, hw, vm if vm is not None else vm_stat()]):
            return capacity.assess(active, limit)

    def test_machine_ceiling_and_user_ceiling(self):
        for cores, memory, cap in [(4, 32, 1), (8, 8, 1), (8, 16, 2), (10, 32, 2),
                                   (12, 16, 2), (12, 24, 3), (16, 64, 3)]:
            with self.subTest(cores=cores, memory=memory):
                for active in (1, 2, 3):
                    sample = self.sample(active, cores=cores, memory=memory)
                    self.assertEqual(sample["limit"], cap)
                    self.assertEqual(sample["allow"], active < cap)
                    self.assertFalse(sample["overloaded"])
        self.assertEqual(self.sample(limit=2, cores=16, memory=64)["limit"], 2)
        self.assertFalse(self.sample(limit=1)["allow"])

    def test_uses_last_interval_and_never_double_counts_cached_pages(self):
        for size in (4096, 16384):
            sample = self.sample(vm=vm_stat(size=size))
            self.assertEqual(sample["cpu_free"], 69.99)
            self.assertEqual(sample["memory_free_gib"], 6)
            self.assertTrue(sample["allow"])
            self.assertTrue(sample["recovered"])
            self.assertFalse(self.sample(vm=vm_stat(cached=4, size=size))["allow"])
            self.assertFalse(self.sample(vm=vm_stat(inactive=4, size=size))["allow"])

    def test_busy_delays_admission_without_forcing_backoff(self):
        for sample in (self.sample(top=TOP.replace("25.57", "65.57").replace("69.99", "29.99")),
                       self.sample(vm=vm_stat(free=0.5))):
            self.assertFalse(sample["allow"])
            self.assertFalse(sample["recovered"])
            self.assertFalse(sample["overloaded"])

    def test_detects_overload_even_at_cap_and_recovers_with_headroom(self):
        for sample in (self.sample(active=2, pressure=2), self.sample(active=2, pressure=4),
                       self.sample(active=2, vm=vm_stat(free=0.5, inactive=1)),
                       self.sample(active=2, top=TOP.replace("25.57", "90.56").replace("69.99", "5.0"))):
            self.assertTrue(sample["overloaded"])
            self.assertFalse(sample["allow"])
            self.assertFalse(sample["recovered"])
        self.assertTrue(self.sample(active=2)["recovered"])

    def test_unavailable_or_inconsistent_readings_prevent_extra_launches(self):
        for error in (FileNotFoundError(), subprocess.TimeoutExpired("top", 3),
                      subprocess.CalledProcessError(1, "top")):
            self.assert_unavailable(self.sample(top=error))
        for top in ("", TOP.splitlines()[1], TOP.replace("69.99", "69,99"), TOP.replace("69.99", "120.0")):
            self.assert_unavailable(self.sample(top=top))
        for vm in ("", vm_stat(size=512), vm_stat(free=14), vm_stat().replace("Pages free", "Freie Seiten"),
                   vm_stat() + "Pages free: 1.\n"):
            self.assert_unavailable(self.sample(vm=vm))
        for pressure in (0, 8, "unknown"):
            self.assert_unavailable(self.sample(pressure=pressure))
        with patch.object(sys, "platform", "linux"), patch.object(subprocess, "run") as run:
            self.assert_unavailable(capacity.assess(1, 3))
            run.assert_not_called()

    def assert_unavailable(self, sample):
        self.assertEqual(sample["limit"], 1)
        self.assertFalse(sample["allow"] or sample["overloaded"] or sample["recovered"])
        self.assertIsNone(sample["cpu_free"])
        self.assertIsNone(sample["memory_free_gib"])

    def test_system_tools_have_fixed_paths_timeouts_and_locale(self):
        outputs = [TOP, f"8\n{16 * capacity.GIB}\n1\n", vm_stat()]
        with patch.object(sys, "platform", "darwin"), patch.object(
                subprocess, "run", side_effect=[subprocess.CompletedProcess([], 0, s) for s in outputs]) as run:
            self.assertTrue(capacity.assess(1, 3)["allow"])
            self.assertEqual([call.args[0][0] for call in run.call_args_list],
                             ["/usr/bin/top", "/usr/sbin/sysctl", "/usr/bin/vm_stat"])
            for call in run.call_args_list:
                self.assertEqual(call.kwargs["env"]["LC_ALL"], "C")
                self.assertTrue(call.kwargs["check"])
                self.assertLessEqual(call.kwargs["timeout"], 3)
