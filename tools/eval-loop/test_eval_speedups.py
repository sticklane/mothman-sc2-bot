"""Unit tests for zero-coverage-loss evaluation & verification speedup tooling."""

from __future__ import annotations

import argparse
import hashlib
import importlib.util
import json
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest.mock import patch

from PIL import Image

REPO = Path(__file__).resolve().parents[2]
TOOLS_DIR = REPO / "tools"
EVAL_DIR = Path(__file__).resolve().parent
for p in (str(REPO), str(TOOLS_DIR), str(EVAL_DIR)):
    if p not in sys.path:
        sys.path.insert(0, p)

import drill_gallery  # noqa: E402
import micro_duels  # noqa: E402
import publish_pro_film_clips  # noqa: E402
import render_contact_sheets  # noqa: E402
import rust_lane  # noqa: E402
import rust_practice  # noqa: E402
from tools import native_refresh  # noqa: E402


def _load_arena_runner():
    spec = importlib.util.spec_from_file_location(
        "run_local_sc2_arena", TOOLS_DIR / "run-local-sc2-arena.py"
    )
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


def _sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _md5_bytes(data: bytes) -> str:
    return hashlib.md5(data, usedforsecurity=False).hexdigest()


def _write_fake_botzip(path: Path, name: str, binary_bytes: bytes) -> dict[str, str]:
    race = name[len("Mothman-")].replace("X", "R")
    manifest = {
        "format_version": 1,
        "name": name,
        "race": race,
        "caps": {"apm": 600, "epm": 300, "burst_apm": 900},
        "fairplay_profile": "standard",
        "policy": {
            "timing_attack": name in native_refresh.TIMING_ATTACK,
            "macro_greed": name in native_refresh.MACRO_GREED,
            "rush_goal": name in native_refresh.CHEESE,
        },
        "cheese_mode": name in native_refresh.CHEESE,
        "matchplay_sha256": _sha256_bytes(binary_bytes),
    }
    path.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(path, "w") as z:
        z.writestr("native_manifest.json", json.dumps(manifest, sort_keys=True))
        z.writestr("matchplay", binary_bytes)
    raw = path.read_bytes()
    return {
        "md5": _md5_bytes(raw),
        "sha256": _sha256_bytes(raw),
        "binary_sha256": manifest["matchplay_sha256"],
    }


def _make_prior_openings(plan: dict, prev_bin: str, cand_bin: str) -> dict:
    profiles = {}
    for name in sorted(native_refresh.RUST):
        pairs = []
        for level, opponent, seed in rust_lane.STARTS:
            pairs.append(
                {
                    "map": level,
                    "opponent": opponent,
                    "seed": seed,
                    "race": name[len("Mothman-")],
                    "comparison_tick": 6720,
                    "first_changed_order": None,
                    "metrics": {
                        "accepted_unit_orders_per_minute": {
                            "previous": 120.0,
                            "candidate": 125.0,
                            "delta": 5.0,
                        }
                    },
                    "previous": {
                        "archive_sha256": plan["previous"][name]["sha256"],
                        "binary_sha256": prev_bin,
                        "replay_sha256": "a" * 64,
                        "game_sha256": "b" * 64,
                        "end_tick": 8064,
                        "rejections": 0,
                        "delayed_errors": 0,
                    },
                    "candidate": {
                        "archive_sha256": plan["candidate"][name]["sha256"],
                        "binary_sha256": cand_bin,
                        "replay_sha256": "c" * 64,
                        "game_sha256": "d" * 64,
                        "end_tick": 8064,
                        "rejections": 0,
                        "delayed_errors": 0,
                    },
                }
            )
        profiles[name] = {"pairs": pairs}
    return {
        "source": "1" * 40,
        "plan_sha256": "2" * 64,
        "profiles": profiles,
        "pair_count": len(rust_lane.STARTS) * len(native_refresh.RUST),
        "changed_order_pairs": 0,
    }


class CertifyReuseTests(unittest.TestCase):
    def _stage_refresh(self, root: Path, prev_bin: bytes, cand_bin: bytes):
        folder = root / "refresh"
        plan = {"source": "a" * 40, "previous": {}, "candidate": {}}
        for name in native_refresh.RUST:
            p_fp = _write_fake_botzip(folder / "previous" / f"{name}.zip", name, prev_bin)
            c_fp = _write_fake_botzip(folder / "candidate" / f"{name}.zip", name, cand_bin)
            plan["previous"][name] = {"md5": p_fp["md5"], "sha256": p_fp["sha256"]}
            plan["candidate"][name] = {"md5": c_fp["md5"], "sha256": c_fp["sha256"]}
        (folder / "plan.json").write_text(json.dumps(plan, sort_keys=True, indent=2) + "\n")
        return folder, plan

    def test_certify_reuse_succeeds_on_exact_match_and_fails_closed_on_1_byte_diff(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            prev_bin = b"matchplay-prev-v3.8"
            cand_bin = b"matchplay-cand-v3.9"
            folder, plan = self._stage_refresh(root, prev_bin, cand_bin)
            prior = _make_prior_openings(
                plan, _sha256_bytes(prev_bin), _sha256_bytes(cand_bin)
            )
            prior_path = root / "prior_openings.json"
            prior_path.write_text(json.dumps(prior))

            with (
                patch.object(native_refresh, "verify_archive", return_value=None),
                patch("rust_evidence.check_opening_health", return_value=None),
            ):
                rebound = native_refresh.certify_reuse(folder, prior_path)
                self.assertEqual(rebound["source"], plan["source"])
                self.assertEqual(
                    rebound["plan_sha256"],
                    native_refresh.fingerprint(folder / "plan.json")["sha256"],
                )
                self.assertEqual(rebound["reused_from_source"], "1" * 40)
                self.assertTrue((folder / "openings.json").is_file())

                # 1-byte candidate binary SHA mismatch must fail closed.
                bad_bin = json.loads(prior_path.read_text())
                bad_bin["profiles"]["Mothman-T"]["pairs"][0]["candidate"]["binary_sha256"] = (
                    "0" * 64
                )
                bad_bin_path = root / "bad_bin.json"
                bad_bin_path.write_text(json.dumps(bad_bin))
                with self.assertRaisesRegex(ValueError, "binary SHA mismatch"):
                    native_refresh.certify_reuse(folder, bad_bin_path)

                # 1-byte candidate archive SHA mismatch must fail closed.
                bad_arc = json.loads(prior_path.read_text())
                bad_arc["profiles"]["Mothman-P"]["pairs"][0]["candidate"]["archive_sha256"] = (
                    "f" * 64
                )
                bad_arc_path = root / "bad_arc.json"
                bad_arc_path.write_text(json.dumps(bad_arc))
                with self.assertRaisesRegex(ValueError, "archive or binary SHA mismatch"):
                    native_refresh.certify_reuse(folder, bad_arc_path)

                # 1-byte previous archive SHA mismatch must fail closed.
                bad_prev = json.loads(prior_path.read_text())
                bad_prev["profiles"]["Mothman-Z"]["pairs"][0]["previous"]["archive_sha256"] = (
                    "e" * 64
                )
                bad_prev_path = root / "bad_prev.json"
                bad_prev_path.write_text(json.dumps(bad_prev))
                with self.assertRaisesRegex(ValueError, "Previous archive SHA mismatch"):
                    native_refresh.certify_reuse(folder, bad_prev_path)


class RustPracticeAllBatchesTests(unittest.TestCase):
    def test_practice_all_batches_creates_all_three_certified_batch_dirs(self):
        fake_profiles = {
            "Mothman-T": {
                "previous": (None, "a" * 64, {"policy": {}}),
                "candidate": (None, "b" * 64, {"policy": {}}),
            },
            "Mothman-P": {
                "previous": (None, "c" * 64, {"policy": {}}),
                "candidate": (None, "d" * 64, {"policy": {}}),
            },
        }
        fake_row = {
            "race": "Terran",
            "supply": [40, 42],
            "before": {"trade": 1.0},
            "after": {"trade": 1.1},
        }
        with (
            tempfile.TemporaryDirectory() as tmp,
            patch.object(rust_practice, "freeze", return_value=fake_profiles),
            patch.object(rust_practice, "resolve_map", side_effect=lambda _a, m: Path(m)),
            patch.object(rust_practice, "play", side_effect=lambda d, s, *_a: d / f"{s}.json"),
            patch.object(rust_practice, "compare_pair", return_value=fake_row),
            patch.object(rust_practice, "review_layouts", return_value=None),
        ):
            root = Path(tmp) / "all_batches"
            root.mkdir()
            expected = {"plan": str(tmp), "source": "a" * 40}
            batch_dirs = rust_practice.practice_all_batches(root, Path(tmp), expected, jobs=4)
            self.assertEqual(len(batch_dirs), rust_practice.ENTRY_BATCH)
            for idx, bdir in enumerate(batch_dirs):
                job = json.loads((bdir / "job.json").read_text())
                comp = json.loads((bdir / "comparison.json").read_text())
                self.assertEqual(job["number"], idx)
                self.assertEqual(comp["number"], idx)
                self.assertEqual(
                    [p["profile"] for p in comp["pairs"]],
                    ["Mothman-T", "Mothman-P"],
                )


class ArenaMatchFileLptTests(unittest.TestCase):
    def test_match_file_lpt_puts_33600_endgame_before_20160_ladder_and_sequential_preserves_order(
        self,
    ):
        arena = _load_arena_runner()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            match_file = root / "pooled_gate_a.json"
            match_file.write_text(
                json.dumps(
                    {
                        "matches": [
                            {
                                "bot": "Mothman-Z",
                                "opponent": "QueenBot",
                                "map": "LeyLinesAIE_v3",
                                "suite": "ladder18",
                                "max_game_time": 20160,
                                "timeout_sec": 600,
                                "random_seed": 101,
                            },
                            {
                                "bot": "Mothman-T",
                                "opponent": "puck",
                                "map": "TorchesAIE_v4",
                                "suite": "rush3",
                                "max_game_time": 20160,
                                "timeout_sec": 600,
                                "random_seed": 102,
                            },
                            {
                                "bot": "Mothman-P",
                                "opponent": "QueenBot",
                                "map": "TorchesAIE_v4",
                                "suite": "endgame6",
                                "max_game_time": 33600,
                                "timeout_sec": 950,
                                "random_seed": 103,
                            },
                            {
                                "bot": "Mothman-T",
                                "opponent": "PolyMorph",
                                "map": "LeyLinesAIE_v3",
                                "suite": "endgame6",
                                "max_game_time": 33600,
                                "timeout_sec": 950,
                                "random_seed": 104,
                            },
                        ]
                    }
                )
            )
            roster = {
                name: arena.BotSpec(
                    name=name,
                    race=race,
                    bot_type="python",
                    source_dir=root / name,
                )
                for name, race in (
                    ("QueenBot", "Z"),
                    ("puck", "P"),
                    ("PolyMorph", "Z"),
                )
            }
            maps = ["LeyLinesAIE_v3", "TorchesAIE_v4"]
            base_args = dict(
                cheese_defense_drill=False,
                match_file=str(match_file),
                mothman_mode="zip",
                bench_seed="mothman-v1",
                cheese_profile=None,
                p2_cheese_profile=None,
                max_game_time=20160,
            )
            with patch.object(arena, "load_historical_wall_estimates", return_value=({}, {})):
                lpt_tasks = arena.build_match_tasks(
                    argparse.Namespace(schedule_order="lpt", **base_args),
                    roster,
                    maps,
                    root,
                    root,
                    stage_mothman=False,
                )
                seq_tasks = arena.build_match_tasks(
                    argparse.Namespace(schedule_order="sequential", **base_args),
                    roster,
                    maps,
                    root,
                    root,
                    stage_mothman=False,
                )

            self.assertEqual(
                [t.suite for t in lpt_tasks],
                ["endgame6", "endgame6", "ladder18", "rush3"],
            )
            self.assertEqual(
                [t.max_game_time for t in lpt_tasks],
                [33600, 33600, 20160, 20160],
            )
            self.assertEqual(
                [t.timeout_sec for t in lpt_tasks],
                [950, 950, 600, 600],
            )
            self.assertEqual([t.index for t in lpt_tasks], [1, 2, 3, 4])
            # Sequential preserves exact file order (used by native_refresh smoke).
            self.assertEqual(
                [t.suite for t in seq_tasks],
                ["ladder18", "rush3", "endgame6", "endgame6"],
            )


class MicroDuelsBatchTests(unittest.TestCase):
    def _make_arena(self, root: Path, name: str) -> Path:
        arena = root / name
        bots = arena / "bots"
        for race_code in ("P", "T", "Z"):
            bname = f"Mothman-{race_code}"
            bdir = bots / bname
            bdir.mkdir(parents=True)
            (bdir / "run.sh").write_text("#!/bin/sh\nexec ./matchplay --mode join\n")
        (bots / "roster.json").write_text(
            json.dumps(
                [
                    {
                        "name": f"Mothman-{rc}",
                        "race": rc,
                        "type": "cpplinux",
                        "entrypoint": "run.sh",
                    }
                    for rc in ("P", "T", "Z")
                ]
            )
        )
        return arena

    def test_batch_runs_flat_lpt_queue_and_writes_per_job_summaries(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            arena = self._make_arena(root, "cand")
            rival = self._make_arena(root, "base")
            maps_dir = root / "maps"
            maps_dir.mkdir()
            (maps_dir / "AcropolisAIE.SC2Map").write_bytes(b"map")
            runner = root / "runner.py"
            runner.write_text("# fake runner\n")

            suite_a = root / "suite_a.json"
            suite_a.write_text(
                json.dumps(
                    {
                        "schema_version": 3,
                        "scenarios": [
                            {
                                "id": "short-case",
                                "our_race": "Terran",
                                "enemy_race": "Zerg",
                                "duel_seed": 11,
                                "max_loops": 200,
                                "p1_units": [["marine", 4]],
                                "p2_units": [["zergling", 8]],
                            }
                        ],
                    }
                )
            )
            suite_b = root / "suite_b.json"
            suite_b.write_text(
                json.dumps(
                    {
                        "schema_version": 3,
                        "scenarios": [
                            {
                                "id": "long-case",
                                "our_race": "Protoss",
                                "enemy_race": "Terran",
                                "duel_seed": 22,
                                "max_loops": 1200,
                                "p1_units": [["stalker", 12]],
                                "p2_units": [["marine", 20]],
                            }
                        ],
                    }
                )
            )

            out_a = root / "out_a"
            out_b = root / "out_b"
            manifest = root / "batch.json"
            manifest.write_text(
                json.dumps(
                    {
                        "defaults": {
                            "arena": str(arena),
                            "rival_arena": str(rival),
                            "mode": "live",
                            "maps_dir": str(maps_dir),
                            "repo_dir": str(root),
                            "runner": str(runner),
                        },
                        "jobs": [
                            {"cases": str(suite_a), "output": str(out_a)},
                            {"cases": str(suite_b), "output": str(out_b)},
                        ],
                    }
                )
            )

            order: list[str] = []

            def fake_run_case(plan):
                _target, case, _start, _cmd = plan
                order.append(case["id"])
                return {"id": case["id"], "status": "ok"}

            with patch.object(micro_duels, "run_case", side_effect=fake_run_case):
                rc = micro_duels.main(["batch", str(manifest), "--jobs", "1"])
            self.assertEqual(rc, 0)
            self.assertEqual(order, ["long-case", "short-case"])
            self.assertEqual(
                [json.loads(line)["id"] for line in (out_a / "summary.jsonl").read_text().splitlines()],
                ["short-case"],
            )
            self.assertEqual(
                [json.loads(line)["id"] for line in (out_b / "summary.jsonl").read_text().splitlines()],
                ["long-case"],
            )

            # Duplicate output directory must fail closed before running any case.
            dup = root / "dup.json"
            dup.write_text(
                json.dumps(
                    {
                        "defaults": {
                            "arena": str(arena),
                            "rival_arena": str(rival),
                            "mode": "live",
                            "maps_dir": str(maps_dir),
                            "repo_dir": str(root),
                            "runner": str(runner),
                        },
                        "jobs": [
                            {"cases": str(suite_a), "output": str(root / "same")},
                            {"cases": str(suite_b), "output": str(root / "same")},
                        ],
                    }
                )
            )
            with self.assertRaises(SystemExit) as ctx:
                micro_duels.main(["batch", str(dup), "--jobs", "2"])
            self.assertEqual(ctx.exception.code, 2)


class FilmSeedAndContactSheetTests(unittest.TestCase):
    def _write_fake_media(
        self,
        media_dir: Path,
        key: str,
        *,
        start: int,
        end: int,
        replay_sha: str | None,
        gameplay_digest: str | None = None,
    ) -> None:
        media_dir.mkdir(parents=True, exist_ok=True)
        webp = media_dir / f"{key}.webp"
        jpg = media_dir / f"{key}.jpg"
        webp.write_bytes(b"RIFF0000WEBP" + b"\x00" * 32)
        jpg.write_bytes(b"\xff\xd8\xff\xd9")
        first = max(24, start)
        last = end - 1
        meta = {
            "first": first,
            "last": last,
            "step": 1,
            "frames": last - first + 1,
            "site": None,
            "camera": [50.0, 50.0],
            "bytes": webp.stat().st_size,
        }
        if replay_sha is not None:
            meta["replay_sha256"] = replay_sha
        if gameplay_digest is not None:
            meta["gameplay_digest"] = gameplay_digest
        (media_dir / f"{key}.json").write_text(json.dumps(meta))

    def test_cross_wave_gameplay_digest_reuse_and_fail_closed_on_1_order_or_hp_diff(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)

            def _make_case(name: str, *, p1_ability: int = 23, p1_lost: float = 100.0,
                           p1_tag_offset: int = 0, include_p2: bool = True) -> tuple[Path, dict]:
                cdir = root / name
                fdir = cdir / "replays/inputs-1/game-1"
                fdir.mkdir(parents=True)
                (cdir / "case.json").write_text(
                    json.dumps(
                        {
                            "schema_version": 3,
                            "scenarios": [
                                {
                                    "id": "sc-1",
                                    "map": "AcropolisAIE.SC2Map",
                                    "our_race": "Protoss",
                                    "enemy_race": "Terran",
                                    "duel_seed": 42,
                                    "p1_units": [["stalker", 4]],
                                    "p2_units": [["marine", 8]],
                                }
                            ],
                        }
                    )
                )
                (fdir / "sent.json").write_text(
                    json.dumps(
                        {
                            "100": [
                                {
                                    "ability": p1_ability,
                                    "units": [1001 + p1_tag_offset, 1002 + p1_tag_offset],
                                    "queued": False,
                                    "target": 0,
                                    "x": 50.0,
                                    "y": 50.0,
                                    "result": 1,
                                }
                            ]
                        }
                    )
                )
                if include_p2:
                    (fdir / "p2_sent.json").write_text(
                        json.dumps(
                            {
                                "104": [
                                    {
                                        "ability": 23,
                                        "units": [2001 + p1_tag_offset],
                                        "queued": False,
                                        "target": 0,
                                        "x": 45.0,
                                        "y": 48.0,
                                        "result": 1,
                                    }
                                ]
                            }
                        )
                    )
                row = {
                    "id": "sc-1",
                    "race": "Protoss",
                    "enemy_race": "Terran",
                    "opponent_mode": "self",
                    "duel_inputs": "inputs-1",
                    "start_loop": 100,
                    "end_loop": 300,
                    "p1_start_xy": [40.0, 40.0],
                    "winner": "Mothman-P1",
                    "win_type": "ko",
                    "p1_lost_val": p1_lost,
                    "p2_lost_val": 400.0,
                    "p1_alive_cnt": 3,
                    "p2_alive_cnt": 0,
                    "p1_end_types": {"Stalker": 3},
                    "p2_end_types": {},
                    "p1_survivor_hp_shortfall": 15.0,
                    "p2_survivor_hp_shortfall": 0.0,
                }
                return cdir, row

            c_base, r_base = _make_case("base")
            # Same gameplay with shifted SC2 tag base offsets -> identical gameplay_digest!
            c_same, r_same = _make_case("same_offset", p1_tag_offset=900000)
            # Single changed ability ID -> different gameplay_digest!
            c_diff_order, r_diff_order = _make_case("diff_order", p1_ability=16)
            # Single changed casualty/loss value -> different gameplay_digest!
            c_diff_loss, r_diff_loss = _make_case("diff_loss", p1_lost=150.0)
            # Missing p2_sent.json in live self-duel -> fail closed (None)!
            c_missing_p2, r_missing_p2 = _make_case("missing_p2", include_p2=False)

            gd_base = publish_pro_film_clips.compute_case_gameplay_digest(c_base, r_base)
            gd_same = publish_pro_film_clips.compute_case_gameplay_digest(c_same, r_same)
            gd_diff_order = publish_pro_film_clips.compute_case_gameplay_digest(
                c_diff_order, r_diff_order
            )
            gd_diff_loss = publish_pro_film_clips.compute_case_gameplay_digest(
                c_diff_loss, r_diff_loss
            )
            gd_missing = publish_pro_film_clips.compute_case_gameplay_digest(
                c_missing_p2, r_missing_p2
            )

            self.assertIsNotNone(gd_base)
            self.assertEqual(gd_base, gd_same)
            self.assertNotEqual(gd_base, gd_diff_order)
            self.assertNotEqual(gd_base, gd_diff_loss)
            self.assertIsNone(gd_missing)

            # Cross-wave reuse test: different arm key + different replay_sha256 (m_timeUTC)
            # but IDENTICAL gameplay_digest -> MUST reuse via seeded_by_gameplay_digest!
            seed_dir = root / "w18_media"
            sidecar = root / "w20_sidecar"
            self._write_fake_media(
                seed_dir,
                "w18-arm-key",
                start=100,
                end=300,
                replay_sha="1" * 64,
                gameplay_digest=gd_base,
            )
            self._write_fake_media(
                seed_dir,
                "w18-same-sha",
                start=100,
                end=300,
                replay_sha="2" * 64,
                gameplay_digest="9" * 64,
            )

            clips = [
                {
                    "key": "w20-arm-reused-by-gd",
                    "name": "sc-1",
                    "start": 100,
                    "end": 300,
                    "fronts": [],
                    "sha": "a" * 64,  # differs from "1"*64 (fresh SC2Replay wall-clock header)
                    "gameplay_digest": gd_same,
                    "camera": [50.0, 50.0],
                },
                {
                    "key": "w18-same-sha",
                    "name": "sc-2",
                    "start": 100,
                    "end": 300,
                    "fronts": [],
                    "sha": "2" * 64,
                    "gameplay_digest": "9" * 64,
                    "camera": [50.0, 50.0],
                },
                {
                    "key": "w20-arm-changed-order",
                    "name": "sc-3",
                    "start": 100,
                    "end": 300,
                    "fronts": [],
                    "sha": "b" * 64,
                    "gameplay_digest": gd_diff_order,
                    "camera": [50.0, 50.0],
                },
            ]

            rendered_keys: list[str] = []

            def fake_renderer(sroot: Path, row: dict):
                rendered_keys.append(row["key"])
                self._write_fake_media(
                    sroot / "media",
                    row["key"],
                    start=row["start"],
                    end=row["end"],
                    replay_sha=row["sha"],
                    gameplay_digest=row.get("gameplay_digest"),
                )

            stats: dict[str, int] = {}
            missing, seeded_n, rendered_n = publish_pro_film_clips.render_sidecar_clips(
                sidecar,
                clips,
                jobs=1,
                renderer=fake_renderer,
                seed_media_dirs=[seed_dir],
                stats_out=stats,
            )
            self.assertEqual(missing, [])
            self.assertEqual(seeded_n, 2)
            self.assertEqual(rendered_n, 1)
            self.assertEqual(stats["seeded_by_replay_sha"], 1)
            self.assertEqual(stats["seeded_by_gameplay_digest"], 1)
            self.assertEqual(stats["rendered_fresh"], 1)
            self.assertEqual(rendered_keys, ["w20-arm-changed-order"])

            reused_meta = json.loads((sidecar / "media/w20-arm-reused-by-gd.json").read_text())
            self.assertEqual(reused_meta["seeded_by"], "gameplay_digest")
            self.assertEqual(reused_meta["seeded_from_key"], "w18-arm-key")
            self.assertEqual(reused_meta["replay_sha256"], "a" * 64)
            self.assertEqual(reused_meta["gameplay_digest"], gd_same)
            # Mutated gameplay_digest must fail drill_gallery.full_rate().
            self.assertFalse(
                drill_gallery.full_rate(
                    sidecar / "media/w20-arm-reused-by-gd.json",
                    dict(clips[0], gameplay_digest=gd_diff_loss),
                )
            )

    def test_seed_media_dir_reuses_exact_sha_and_rejects_mismatch_or_missing_sha(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            seed_dir = root / "seed_media"
            sidecar = root / "sidecar"
            clips = [
                {
                    "key": "clip-match",
                    "name": "s1",
                    "start": 100,
                    "end": 300,
                    "fronts": [],
                    "sha": "a" * 64,
                    "camera": [50.0, 50.0],
                },
                {
                    "key": "clip-short-mismatch",
                    "name": "s2",
                    "start": 100,
                    "end": 220,
                    "fronts": [],
                    "sha": "b" * 64,
                    "camera": [50.0, 50.0],
                },
                {
                    "key": "clip-long-untagged",
                    "name": "s3",
                    "start": 100,
                    "end": 700,
                    "fronts": [],
                    "sha": "c" * 64,
                    "camera": [50.0, 50.0],
                },
            ]
            # 1) Exact match -> should be seeded without invoking renderer.
            self._write_fake_media(seed_dir, "clip-match", start=100, end=300, replay_sha="a" * 64)
            # 2) Mismatched replay_sha256 -> MUST fail closed and re-render.
            self._write_fake_media(
                seed_dir, "clip-short-mismatch", start=100, end=220, replay_sha="9" * 64
            )
            # 3) Legacy untagged metadata (no replay_sha256) -> MUST fail closed and re-render.
            self._write_fake_media(
                seed_dir, "clip-long-untagged", start=100, end=700, replay_sha=None
            )

            rendered_keys: list[str] = []

            def fake_renderer(sroot: Path, row: dict):
                rendered_keys.append(row["key"])
                self._write_fake_media(
                    sroot / "media",
                    row["key"],
                    start=row["start"],
                    end=row["end"],
                    replay_sha=row["sha"],
                )

            missing, seeded_n, rendered_n = publish_pro_film_clips.render_sidecar_clips(
                sidecar,
                clips,
                jobs=1,
                renderer=fake_renderer,
                seed_media_dirs=[seed_dir],
            )
            self.assertEqual(missing, [])
            self.assertEqual(seeded_n, 1)
            self.assertEqual(rendered_n, 2)
            # Longest unrendered clip (600 loops) must render before shorter clip (120 loops).
            self.assertEqual(rendered_keys, ["clip-long-untagged", "clip-short-mismatch"])
            # full_rate rejects a mismatched replay_sha256 directly as well.
            self.assertFalse(
                drill_gallery.full_rate(
                    seed_dir / "clip-short-mismatch.json", clips[1]
                )
            )

    def test_parallel_webp_contact_sheets_render_and_fail_closed_on_missing(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            sidecar = root / "pro-comparison"
            media = sidecar / "media"
            media.mkdir(parents=True)
            clips = []
            for idx in range(4):
                key = f"clip{idx}"
                frames = [
                    Image.new("RGB", (64, 48), (20 * f, 40 * idx, 180))
                    for f in range(8)
                ]
                frames[0].save(
                    media / f"{key}.webp",
                    format="WEBP",
                    save_all=True,
                    append_images=frames[1:],
                    duration=45,
                    loop=0,
                )
                (media / f"{key}.json").write_text(
                    json.dumps({"first": 100 + idx * 10, "step": 1})
                )
                clips.append(
                    {
                        "key": key,
                        "name": f"case-{idx}",
                        "arm": "v3.9-hyb",
                        "controllers": ["Mothman-P (v3.9)", "Mothman-T (v3.8)"],
                        "start": 100 + idx * 10,
                        "fronts": [],
                    }
                )
            (sidecar / "index.json").write_text(json.dumps({"clips": clips}))

            out_dir = root / "sheets"
            rc = render_contact_sheets.main(
                [
                    "--sidecar-root",
                    str(sidecar),
                    "--out-dir",
                    str(out_dir),
                    "--n-frames",
                    "6",
                    "--jobs",
                    "2",
                ]
            )
            self.assertEqual(rc, 0)
            pngs = sorted(out_dir.glob("*.png"))
            self.assertEqual(len(pngs), 4)
            with Image.open(pngs[0]) as sheet:
                self.assertEqual(sheet.mode, "RGB")
                self.assertGreater(sheet.width, 1000)
                self.assertGreater(sheet.height, 600)

            # Missing webp file must report failure and exit 1.
            (media / "clip0.webp").unlink()
            rc_fail = render_contact_sheets.main(
                [
                    "--sidecar-root",
                    str(sidecar),
                    "--out-dir",
                    str(root / "sheets_fail"),
                    "--jobs",
                    "2",
                ]
            )
            self.assertEqual(rc_fail, 1)


if __name__ == "__main__":
    unittest.main()
