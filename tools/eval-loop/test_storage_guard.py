import json
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import storage_guard as guard


class StorageGuardTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.first, self.second = guard.WRITERS[:2]
        self.units = {self.first: ("run1", "running")}
        self.actions = []
        self.failing = set()
        self.enterContext(patch.object(guard, "systemctl", self.control))
        self.enterContext(patch("builtins.print"))

    def control(self, verb, *args):
        unit = args[-1]
        run, status = self.units.get(unit, ("", "running"))
        if verb == "show":
            active = "active" if run else "inactive"
            return f"InvocationID={run}\nActiveState={active}\nFreezerState={status}\n"
        self.actions.append((verb, unit))
        if (verb, unit) in self.failing:
            raise subprocess.CalledProcessError(1, [verb, unit])
        self.units[unit] = (run, {"freeze": "frozen", "thaw": "running"}[verb])

    def check(self, free, condition=False):
        with patch.object(guard.shutil, "disk_usage") as usage:
            usage.return_value.free = free * guard.GIB
            return guard.check(self.root, condition)

    def test_condition_latches_and_new_jobs_pause_in_the_recovery_band(self):
        self.assertEqual(self.check(40, condition=True), 0)
        self.assertEqual(self.check(39, condition=True), 1)
        self.assertEqual(self.actions, [])
        self.check(42)
        self.units[self.second] = ("run2", "running")
        self.check(54)
        self.assertEqual(self.check(54, condition=True), 1)
        self.assertEqual(
            self.actions, [("freeze", self.first), ("freeze", self.second)]
        )
        self.check(55)
        self.assertEqual(
            self.actions[2:], [("thaw", self.first), ("thaw", self.second)]
        )
        self.assertEqual(self.check(45, condition=True), 0)

    def test_never_thaw_a_previously_frozen_unit_or_a_new_invocation(self):
        self.units[self.second] = ("run2", "frozen")
        self.check(30)
        self.units[self.first] = ("replacement", "frozen")
        self.check(60)
        self.assertEqual(self.actions, [("freeze", self.first)])
        self.assertEqual(
            json.loads((self.root / "state.json").read_text())["owned"], {}
        )

    def test_failed_freeze_does_not_claim_ownership_and_failed_thaw_retries(self):
        self.units[self.second] = ("run2", "running")
        self.failing = {("freeze", self.first), ("thaw", self.second)}
        self.assertEqual(self.check(30), 1)
        self.units[self.first] = ("run1", "frozen")
        self.assertEqual(self.check(60), 1)
        self.failing.clear()
        self.assertEqual(self.check(60), 0)
        self.assertEqual(self.actions[2:], [("thaw", self.second)] * 2)
