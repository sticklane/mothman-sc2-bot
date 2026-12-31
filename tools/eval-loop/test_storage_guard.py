import errno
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
        self.btrfs_patch = patch.object(guard, "btrfs_headroom", return_value=None)
        self.btrfs_patch.start()
        self.addCleanup(self.btrfs_patch.stop)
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

    def check(self, free, condition=False, btrfs=None):
        with (
            patch.object(guard.shutil, "disk_usage") as usage,
            patch.object(guard, "btrfs_headroom", return_value=btrfs),
        ):
            usage.return_value.free = free * guard.GIB
            return guard.check(self.root, condition)

    def test_condition_latches_and_new_jobs_pause_in_the_recovery_band(self):
        self.assertEqual(self.check(96, condition=True), 0)
        self.assertEqual(self.check(95, condition=True), 1)
        self.assertEqual(self.actions, [])
        self.check(100)
        self.units[self.second] = ("run2", "running")
        self.check(127)
        self.assertEqual(self.check(127, condition=True), 1)
        self.assertEqual(
            self.actions, [("freeze", self.first), ("freeze", self.second)]
        )
        self.check(128)
        self.assertEqual(
            self.actions[2:], [("thaw", self.first), ("thaw", self.second)]
        )
        self.assertEqual(self.check(105, condition=True), 0)

    def test_staged_assets_are_independent_and_portable(self):
        source = self.root / "map"
        source.write_bytes(b"original")
        source.chmod(0o750)
        for name in ("native", "fallback"):
            target = self.root / name
            if name == "native":
                guard.stage_asset(source, target)
            else:
                with patch.object(
                    guard.fcntl,
                    "ioctl",
                    side_effect=OSError(errno.EXDEV, "cross-device"),
                ):
                    guard.stage_asset(source, target)
            self.assertEqual(target.read_bytes(), source.read_bytes())
            self.assertEqual(target.stat().st_mode, source.stat().st_mode)
            target.write_bytes(b"modified")
            self.assertEqual(source.read_bytes(), b"original")

    def test_never_thaw_a_previously_frozen_unit_or_a_new_invocation(self):
        self.units[self.second] = ("run2", "frozen")
        self.check(30)
        self.units[self.first] = ("replacement", "frozen")
        self.check(130)
        self.assertEqual(self.actions, [("freeze", self.first)])
        self.assertEqual(
            json.loads((self.root / "state.json").read_text())["owned"], {}
        )

    def test_failed_freeze_does_not_claim_ownership_and_failed_thaw_retries(self):
        self.units[self.second] = ("run2", "running")
        self.failing = {("freeze", self.first), ("thaw", self.second)}
        self.assertEqual(self.check(30), 1)
        self.units[self.first] = ("run1", "frozen")
        self.assertEqual(self.check(130), 1)
        self.failing.clear()
        self.assertEqual(self.check(130), 0)
        self.assertEqual(self.actions[2:], [("thaw", self.second)] * 2)

    def test_btrfs_metadata_pressure_pauses_and_recovers_with_hysteresis(self):
        # Plenty of unallocated space: low current metadata chunk free is fine.
        self.assertEqual(
            self.check(210, btrfs=(50 * guard.GIB, int(0.5 * guard.GIB))), 0
        )
        self.assertEqual(self.actions, [])

        # Classic Btrfs deadlock trajectory: 210 GiB data free, but unallocated < 10 GiB
        # and usable metadata < 2 GiB -> must freeze writers before ENOSPC.
        self.assertEqual(
            self.check(210, btrfs=(1 * guard.GIB, int(1.5 * guard.GIB))), 0
        )
        self.assertEqual(self.actions, [("freeze", self.first)])

        # Still inside the recovery band (12 GiB unallocated, 2.5 GiB metadata): stay paused.
        self.assertEqual(
            self.check(210, condition=True, btrfs=(12 * guard.GIB, int(2.5 * guard.GIB))),
            1,
        )

        # Recover via balance raising unallocated >= 16 GiB.
        self.assertEqual(
            self.check(210, btrfs=(16 * guard.GIB, int(1.5 * guard.GIB))), 0
        )
        self.assertEqual(self.actions, [("freeze", self.first), ("thaw", self.first)])

        # Pause again and recover via file deletions raising usable metadata >= 4 GiB.
        self.check(210, btrfs=(2 * guard.GIB, int(1.0 * guard.GIB)))
        self.check(210, btrfs=(5 * guard.GIB, 4 * guard.GIB))
        self.assertEqual(
            self.actions[2:], [("freeze", self.first), ("thaw", self.first)]
        )

    def test_btrfs_headroom_parses_sysfs_and_ignores_non_btrfs(self):
        root_real = self.root.resolve()
        fake_root = root_real / "arena"
        fake_root.mkdir()
        fake_tmp = root_real / "tmp"
        fake_tmp.mkdir()
        mountinfo = root_real / "mountinfo"
        sysfs = root_real / "sysfs"
        uuid_dir = sysfs / "643b044c-c24b-418b-8ba5-72632dcb1892"
        dev_dir = uuid_dir / "devices" / "nvme0n1p2"
        dev_dir.mkdir(parents=True)
        (dev_dir / "size").write_text(str((200 * guard.GIB) // 512))
        alloc = uuid_dir / "allocation"
        for space, disk_total in (
            ("data", 180 * guard.GIB),
            ("metadata", 10 * guard.GIB),
            ("system", 0),
        ):
            (alloc / space).mkdir(parents=True)
            (alloc / space / "disk_total").write_text(str(disk_total))
        (alloc / "metadata" / "total_bytes").write_text(str(5 * guard.GIB))
        (alloc / "metadata" / "bytes_used").write_text(str(3 * guard.GIB))
        (alloc / "global_rsv_size").write_text(str(512 * 1024**2))

        mountinfo.write_text(
            f"10 1 0:32 / {root_real} rw - btrfs /dev/nvme0n1p2 rw\n"
            f"11 10 0:33 / {fake_tmp} rw - tmpfs tmpfs rw\n"
        )
        self.btrfs_patch.stop()
        unalloc, meta_free = guard.btrfs_headroom(
            fake_root, mountinfo=mountinfo, sysfs=sysfs
        )
        self.assertEqual(unalloc, 10 * guard.GIB)
        self.assertEqual(meta_free, 2 * guard.GIB - 512 * 1024**2)
        self.assertIsNone(
            guard.btrfs_headroom(fake_tmp, mountinfo=mountinfo, sysfs=sysfs)
        )
