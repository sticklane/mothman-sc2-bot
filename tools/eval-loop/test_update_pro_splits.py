"""Unit tests for append-only pro-replay splits.json updater (`update_pro_splits.py`)."""

from __future__ import annotations

import datetime
import hashlib
import json
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import update_pro_splits as UPS


def _fake_rec(
    sha: str,
    *,
    cohort: str = "2024_ESL_Spring",
    year: int = 2024,
    path: str | None = None,
    is_valid_1v1: bool = True,
    reject_reason: str = "",
) -> UPS.ReplayInspection:
    return UPS.ReplayInspection(
        sha256=sha,
        path=path or f"/tmp/packs/{cohort}/{sha}.SC2Replay",
        cohort=cohort,
        year=year,
        utc_iso=f"{year}-06-15T12:00:00Z" if year > 0 else "",
        base_build=92174,
        elapsed_loops=12000,
        game_speed=4,
        num_human_players=2,
        races={"1": "T", "2": "Z"},
        outcomes={"1": "win", "2": "loss"},
        map_title="Oceanborn LE",
        is_valid_1v1=is_valid_1v1,
        reject_reason=reject_reason,
    )


class TestUpdateProSplits(unittest.TestCase):
    def test_append_only_preserves_existing_and_freezes_test(self) -> None:
        existing = {
            "a" * 64: "train",
            "b" * 64: "validation",
            "c" * 64: "test",
        }
        inspections = [
            # Existing SHAs re-scanned (must stay untouched!)
            _fake_rec("a" * 64, cohort="HSC28", year=2026),
            _fake_rec("b" * 64, cohort="2024_EWC", year=2024),
            _fake_rec("c" * 64, cohort="HSC28", year=2026),
            # 20 fresh valid 2024 replays
            *[_fake_rec(hashlib.sha256(f"new-{i}".encode()).hexdigest()) for i in range(20)],
        ]
        updated, report, manifest_rows = UPS.plan_split_updates(
            existing, inspections, reserved_origins=set()
        )
        # 100% of existing keys preserved verbatim.
        for k, v in existing.items():
            self.assertEqual(updated[k], v)
        # Frozen test fold count unchanged.
        self.assertEqual(sum(1 for v in updated.values() if v == "test"), 1)
        # All 20 new replays assigned exclusively to train/validation.
        self.assertEqual(len(updated), 23)
        self.assertEqual(report["delta"]["added_total"], 20)
        self.assertNotIn("test", report["delta"]["added_by_fold"])
        # Existing `b` + 20 new games = 21 games -> 42 manifest rows (existing `a` in HSC28 and `c` in test excluded).
        self.assertEqual(len(manifest_rows), 42)
        self.assertTrue(all(r["split"] in ("train", "validation") for r in manifest_rows))
        self.assertFalse(any(r["sha"] == "c" * 64 for r in manifest_rows))

    def test_quarantines_2026_mixed_pack_reserved_hsc_and_blind(self) -> None:
        reserved_sha = "1" * 64
        mixed_2026_sha = "2" * 64
        hsc28_sha = "3" * 64
        hsc29_roman_sha = "4" * 64
        blind_sha = "5" * 64
        missing_ts_sha = "6" * 64
        old_2022_sha = "7" * 64
        invalid_sha = "8" * 64
        clean_2025_sha = "9" * 64

        inspections = [
            _fake_rec(reserved_sha, cohort="2024_EWC", year=2024),
            # Mixed-year pack with innocuous folder name (like WardiTV / Winter Madness), year=2026!
            _fake_rec(mixed_2026_sha, cohort="WardiTV_MixedPack", year=2026),
            _fake_rec(hsc28_sha, cohort="HSC28", year=2025),
            _fake_rec(hsc29_roman_sha, cohort="HomeStory Cup XXIX Finals", year=2025),
            _fake_rec(blind_sha, cohort="pro_blind_eval", year=2025),
            _fake_rec(missing_ts_sha, cohort="2024_EWC", year=0),
            _fake_rec(old_2022_sha, cohort="2022_GSL", year=2022),
            _fake_rec(invalid_sha, cohort="2024_EWC", year=2024, is_valid_1v1=False, reject_reason="non_faster_speed_2"),
            _fake_rec(clean_2025_sha, cohort="WardiTV_MixedPack", year=2025),
        ]
        updated, report, manifest_rows = UPS.plan_split_updates(
            {}, inspections, reserved_origins={reserved_sha}
        )
        self.assertEqual(set(updated.keys()), {clean_2025_sha})
        self.assertEqual(report["delta"]["added_total"], 1)
        self.assertEqual(report["delta"]["quarantined_total"], 7)
        self.assertEqual(report["delta"]["skipped_total"], 1)
        self.assertEqual(len(manifest_rows), 2)
        self.assertEqual(manifest_rows[0]["sha"], clean_2025_sha)

    def test_deterministic_fold_assignment_and_ratio(self) -> None:
        shas = [hashlib.sha256(f"game-{i}".encode()).hexdigest() for i in range(1000)]
        f1 = [UPS.assign_fold(s, val_pct=20) for s in shas]
        f2 = [UPS.assign_fold(s, val_pct=20) for s in reversed(shas)]
        self.assertEqual(f1, list(reversed(f2)))
        val_frac = sum(1 for x in f1 if x == "validation") / len(f1)
        self.assertGreater(val_frac, 0.16)
        self.assertLess(val_frac, 0.24)
        self.assertTrue(all(x in ("train", "validation") for x in f1))

    def test_apply_atomic_updates_splits_and_manifest_preserving_other_fields(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            splits_p = root / "splits.json"
            manifest_p = root / "manifest.json"
            pro_man_p = root / "pro_manifest.jsonl"
            symlink_p = root / "linked_splits.json"

            old_splits = {"a" * 64: "train", "c" * 64: "test"}
            splits_p.write_text(json.dumps(old_splits, indent=2) + "\n", encoding="utf-8")
            symlink_p.symlink_to(splits_p)

            old_manifest = {
                "rebuilt_at": "2026-01-01T00:00:00Z",
                "clean_old": {"sha256": "deadbeef", "bytes": 123},
                "clean_modern": {"sha256": "cafebabe", "bytes": 456},
                "splits": {"path": str(splits_p), "total_games": 2},
                "symlinks": [str(symlink_p)],
            }
            manifest_p.write_text(json.dumps(old_manifest, indent=2) + "\n", encoding="utf-8")

            updated, _, rows = UPS.plan_split_updates(
                old_splits,
                [_fake_rec("d" * 64, cohort="2024_HSC25", year=2024)],
                reserved_origins=set(),
            )
            receipt = UPS.apply_split_update(
                splits_p,
                updated,
                manifest_p,
                emit_pro_manifest_path=pro_man_p,
                manifest_rows=rows,
            )
            self.assertEqual(receipt["total_games"], 3)
            # Symlink still resolves to updated splits.
            self.assertTrue(symlink_p.is_symlink())
            self.assertEqual(json.loads(symlink_p.read_text(encoding="utf-8")), updated)

            new_manifest = json.loads(manifest_p.read_text(encoding="utf-8"))
            self.assertEqual(new_manifest["clean_old"], old_manifest["clean_old"])
            self.assertEqual(new_manifest["clean_modern"], old_manifest["clean_modern"])
            self.assertEqual(new_manifest["symlinks"], old_manifest["symlinks"])
            self.assertEqual(new_manifest["splits"]["total_games"], 3)
            self.assertEqual(new_manifest["splits"]["sha256"], receipt["splits_sha256"])

            # Verify JSONL pro manifest written cleanly.
            man_lines = [json.loads(ln) for ln in pro_man_p.read_text(encoding="utf-8").splitlines()]
            self.assertEqual(len(man_lines), 2)
            self.assertEqual({r["side"] for r in man_lines}, {1, 2})
            self.assertEqual({r["matchup"] for r in man_lines}, {"TvZ", "ZvT"})

    def test_filetime_and_locale_race_normalization(self) -> None:
        # 2024-06-15T00:00:00Z in FILETIME
        epoch = datetime.datetime(1601, 1, 1, tzinfo=datetime.timezone.utc)
        target = datetime.datetime(2024, 6, 15, 0, 0, 0, tzinfo=datetime.timezone.utc)
        ft = int((target - epoch).total_seconds() * 10_000_000)
        dt = UPS.filetime_to_utc(ft)
        self.assertIsNotNone(dt)
        self.assertEqual(dt.year, 2024)
        self.assertEqual(dt.month, 6)
        self.assertIsNone(UPS.filetime_to_utc(0))

        self.assertEqual(UPS.normalize_race(b"Terran"), "T")
        self.assertEqual(UPS.normalize_race("\u041f\u0440\u043e\u0442\u043e\u0441\u0441\u044b"), "P")
        self.assertEqual(UPS.normalize_race("\uc800\uadf8"), "Z")
        self.assertEqual(UPS.normalize_race("Terraner"), "T")


if __name__ == "__main__":
    unittest.main()
