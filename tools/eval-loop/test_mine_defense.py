import gzip
import json
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import Mock, patch

from mine_defense import (
    APPROACHES,
    approaches,
    compare,
    contacts,
    guard_losses,
    mine_impacts,
    player_frames,
    same_dispatch,
    scenarios,
    stage,
    start_identity,
    trial,
    worker_orders,
)


class MineDefenseTests(unittest.TestCase):
    def test_seed_and_recycled_tag_drift_are_distinct(self):
        from mix_drills import arena_module

        record = arena_module().format_stream_jsonl_record({"duel_seed": 19})
        self.assertEqual(record["duel_seed"], 19)
        with patch("mine_defense._streams") as streams:
            protocol = Mock()
            streams.return_value.__enter__.return_value = Mock(), None, protocol
            protocol.decode_replay_initdata.return_value = {
                "m_syncLobbyState": {"m_lobbyState": {"m_randomSeed": 45}}
            }
            first = [[1, 0, "Probe", 3, 4], [2, 0, "Probe", 5, 6]]
            swap = [[2, 0, "Probe", 3, 4], [1, 0, "Probe", 5, 6]]
            a = start_identity(None, {0: first, 4: first}, 0, 19)
            b = start_identity(None, {0: swap, 4: swap}, 0, 19)
            c = start_identity(None, {0: first[::-1]}, 0, 19)
        self.assertEqual(a["lobby_seed"], 45)
        self.assertNotEqual(a["tagged_start"], b["tagged_start"])
        self.assertEqual(a["next_state"], b["next_state"])
        self.assertEqual(a["tagged_start"], c["tagged_start"])
        self.assertIsNone(c["next_state"])
        row = {"map": "m", "build": 1, "base": [1, 2], "spawns": [], "duration": 20}
        self.assertFalse(
            compare(dict(row, identity=a), dict(row, identity=dict(b, lobby_seed=56)))
        )
        self.assertIn(
            "requested_seed",
            compare(
                dict(row, identity=a), dict(row, identity=dict(b, requested_seed=20))
            ),
        )

    def test_approaches(self):
        rows = [r for case in APPROACHES for r in approaches(case)]
        self.assertEqual(len({r["id"] for r in rows}), 30)
        for row in rows:
            self.assertEqual(row["p1_natural_units"][0][1], 8)
            self.assertEqual(row["max_loops"], 1120)
            (attackers,) = row["p2_units"]
            self.assertEqual(
                row["enemy_race"],
                {
                    "roach": "Zerg",
                    "stalker": "Protoss",
                    "marine": "Terran",
                    "marauder": "Terran",
                    "hydralisk": "Zerg",
                }[attackers[0]],
            )
        for row in approaches("reinforced"):
            self.assertEqual(len(row["p1_natural_units"]), 2)

    def test_extended_raid(self):
        for case, count in (("reinforced", 2), ("six", 3), ("ten", 5)):
            (row,) = approaches(case, extended=True, race="Protoss")
            self.assertEqual(row["max_loops"], 2016)
            self.assertTrue(row["id"].endswith("-90s"))
            self.assertEqual(row["p1_natural_units"][1][:2], ["stalker", count])

    def test_rejected_lobby_leaves_no_capture(self):
        with TemporaryDirectory() as tmp:
            folder = Path(tmp)
            with self.assertRaisesRegex(ValueError, "completed replay"):
                stage(folder, approaches("roach"), attackers=True)
            self.assertFalse((folder / "attacker").exists())

    def test_variants(self):
        short = list(scenarios())
        long = list(scenarios(long=True))
        self.assertEqual(len({s["id"] for s in short}), 9)
        for a, b in zip(short, long, strict=True):
            self.assertEqual(a["p1_units"], b["p1_units"])
            self.assertEqual(a["p2_units"][0], b["p2_units"][0])
            self.assertGreater(b["max_loops"], a["max_loops"])
            self.assertEqual(a["p2_units"] != b["p2_units"], a["id"].endswith("two"))

    def test_fixed_end_and_mining_duration_are_separate(self):
        row = {
            "map": "m",
            "build": 1,
            "base": [33, 138],
            "spawns": [[70, 1, "SCV", 32, 133]],
            "duration": 676,
        }
        self.assertEqual(compare(row, row), {})
        self.assertEqual(set(compare(row, dict(row, duration=680))), {"duration"})
        self.assertIn("spawns", compare(row, dict(row, spawns=[])))

    def test_blocked_pairs_are_invalid_even_with_identical_starts(self):
        row = {
            "map": "m",
            "build": 1,
            "base": [1, 2],
            "spawns": [],
            "duration": 2020,
            "window": 2016,
        }
        self.assertIn("missing_crossing", compare(row, row))
        good = dict(
            row,
            crossing={
                "backup": {"tested": 0, "reachable": 0},
                "escape": {"tested": 16, "reachable": 16},
            },
        )
        self.assertEqual(compare(good, good), {})
        blocked = dict(
            row,
            crossing={
                "backup": {"tested": 3, "reachable": 0},
                "escape": {"tested": 16, "reachable": 2},
            },
        )
        self.assertEqual(
            set(compare(blocked, blocked)), {"blocked_backup", "blocked_escape"}
        )
        self.assertIn("missing_crossing", compare(good, row))

    def test_player_orders_only_from_matching_replay(self):
        with TemporaryDirectory() as tmp:
            folder = Path(tmp)
            spec = next(scenarios())
            replay = folder / spec["id"] / "replays" / "game.SC2Replay"
            replay.parent.mkdir(parents=True)
            replay.write_bytes(b"test game")
            stage(folder, [spec])
            game = json.loads((folder / "in/contacts.json").read_text())["games"][0]
            frames = [{"tick": tick, "units": []} for tick in game["sample_ticks"]]
            frames[-1]["units"] = [
                [i, side, "Probe", *([0] * 11), [[ability, 0]]]
                for i, (side, ability) in enumerate([(0, 298), (0, 23), (1, 298)])
            ]
            with gzip.open(folder / "out/0.json.gz", "wt") as stream:
                json.dump({"game": game, "frames": frames, "build": 1}, stream)
            self.assertEqual(
                worker_orders(folder, replay, 1, 672),
                {"loop": 672, "workers": 2, "mining_orders": 1},
            )
            with self.assertRaises(ValueError):
                player_frames(folder, replay, 1, 1120)
            with self.assertRaises(ValueError):
                player_frames(folder, replay, 1, 672, side=2)
            replay.write_bytes(b"different game")
            with self.assertRaises(ValueError):
                worker_orders(folder, replay, 1, 672)

    def test_matching_gather_orders_do_not_guarantee_matching_starts(self):
        rows = list(scenarios(guards=True, paired_mining=True))
        self.assertEqual(len(rows), 3)
        self.assertTrue(all(s["paired_mining"] for s in rows))
        setup = {
            "seed": 1,
            "step": 4,
            "loop": 40,
            "errors": [],
            "miners": [[45, 1, 0]],
            "minerals": 0,
            "dispatch": {"loop": 28, "orders": [[45, 0, 0, [2, 0]]]},
            "attackers": [],
            "defenders": [],
            "visible": [],
        }
        row = {
            "map": "m",
            "build": 1,
            "base": [0, 0],
            "spawns": [],
            "duration": 672,
            "mining_setup": setup,
        }
        self.assertTrue(same_dispatch(row, row))
        self.assertEqual(compare(row, row), {})
        moved = dict(row, mining_setup=dict(setup, miners=[[45, 1.05, 0]]))
        self.assertTrue(same_dispatch(row, moved))
        self.assertEqual(compare(row, moved), {"miners": True})
        other = dict(row, mining_setup=dict(setup, seed=2))
        self.assertFalse(same_dispatch(row, other))
        self.assertIn("seed", compare(row, other))
        missing = dict(row, mining_setup=dict(setup, dispatch=None))
        self.assertIsNone(same_dispatch(row, missing))
        self.assertIn("missing_setup", compare(missing, missing))
        bad = dict(row, mining_setup=dict(setup, errors=["stale"]))
        self.assertIn("errors", compare(bad, bad))

    def test_capture_keeps_only_observations_before_impact(self):
        e = {
            "kind": "kill",
            "side": 2,
            "source": "Marine",
            "target": "SCV",
            "loop": 9,
            "tags": [7, 8],
        }

        def unit(tag, side, kind):
            return [tag, side, kind, 1, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, [[23, 7]]]

        frames = {t: [unit(7, 1, "Marine"), unit(8, 0, "SCV")] for t in (0, 4, 8, 12)}
        (pair,) = contacts([e], frames, 0, 16)
        self.assertEqual([x[0] for x in pair["leadup"]], [9, 5, 1])
        self.assertEqual(pair["leadup"][-1][-1][0][1], "attacker")
        del frames[4]
        with self.assertRaises(KeyError):
            contacts([e], frames, 0, 16)

    def test_only_confirmed_wipe_can_end_early(self):
        spec = next(scenarios())
        row = {
            "id": spec["id"],
            "allow_macro": False,
            "bot": "a",
            "p2_bot": "b",
            "rev_id": "r",
            "elapsed_frames": 100,
            "end_reason": "ko_eliminated",
            "workers_lost": 16,
            "net_econ_score": -800,
        }
        replay = {
            "names": ["a", "b"],
            "bases": {"1": ["P", 0, 0]},
            "end": 130,
            "build": 1,
            "map": "m",
            "born": [[20, 1, "Probe", 0, 0, i] for i in range(16)]
            + [[20, 1, "Observer", 0, 0, 20]]
            + [[30, 2, "WidowMineBurrowed", 5, 0, i] for i in (21, 22)],
            "kills": [[100, 1, "Probe", 0, 0, "WidowMineBurrowed", False]] * 16,
        }
        with (
            TemporaryDirectory() as tmp,
            patch("mine_defense.parse", return_value=replay),
            patch("mine_defense._verdict", return_value=("loss", None)),
        ):
            path = Path(tmp) / spec["id"]
            (path / "replays").mkdir(parents=True)
            (path / "replays/one.SC2Replay").touch()
            (path / "stream.jsonl").write_text(json.dumps(row))
            result = trial(Path(tmp), spec)
            self.assertTrue(result["early_wipe"])
            self.assertIn("early_wipe", compare(result, result))
            replay["kills"].pop()
            with self.assertRaisesRegex(ValueError, "duration"):
                trial(Path(tmp), spec)

    def test_marine_killed_by_its_own_mine(self):
        units = {
            (2 << 18) | 1: [2, 30, "Marine"],
            (3 << 18) | 1: [2, 30, "WidowMineBurrowed"],
        }
        death = {
            "_event": "tracker.SUnitDiedEvent",
            "_gameloop": 100,
            "m_killerPlayerId": 2,
            "m_unitTagIndex": 2,
            "m_unitTagRecycle": 1,
            "m_killerUnitTagIndex": 3,
            "m_killerUnitTagRecycle": 1,
        }

        def cause():
            (event,) = guard_losses({"units": units}, [death], 30, 110)
            return event["source"]

        self.assertEqual(cause(), "WidowMineBurrowed")
        death["m_killerUnitTagRecycle"] = 2
        self.assertIsNone(cause())

    def test_group_one_blast_and_recover_only_earlier_local_marine_contacts(self):
        def event(t, x, source="Marine", side=2, actor=10):
            return {
                "kind": "kill",
                "source": source,
                "target": "Probe",
                "side": side,
                "loop": t,
                "xy": [x, 0],
                "tags": [actor, t],
            }

        before = event(76, 13)
        hits = [event(300, x, "WidowMineBurrowed", actor=20) for x in (0, 2)]
        group, other = mine_impacts(
            [
                event(75, 1),
                before,
                event(250, 14),
                event(270, 0, side=1),
                event(300, 0),
                *hits,
                event(300, 40, "WidowMineBurrowed", actor=21),
                event(301, 0),
            ]
        )
        self.assertEqual(group["hits"], hits)
        self.assertEqual(group["escort"], [before])
        self.assertEqual(other["escort"], [])
