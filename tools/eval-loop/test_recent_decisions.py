import json
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace

from decision_pairs import signature
from recent_decisions import active, lead_up, partition, roster, structural, versions
from situations import WINDOW


class Recent(unittest.TestCase):
    def test_account_windows_and_control_profiles(self):
        old, start, new = [f"2026-12-2{i}T12:00:00Z" for i in (1, 2, 3)]
        entry = {"since": start, "updated": new, "games": [{"id": 1, "started": start}]}
        names = ["Mothman-X", "Mothman-PC"]
        report = {"bots": dict.fromkeys(names, entry)}
        groups = roster(report)
        self.assertEqual(
            [(g["engine"], g["rush"]) for g in groups[1]],
            [("rust", False), ("racket", True)],
        )
        with tempfile.TemporaryDirectory() as folder:
            for i, stamp in enumerate((old, start, new)):
                data = {
                    "at": stamp,
                    "bots": [{"name": names[0], "updated": stamp, "md5": str(i)}],
                }
                (Path(folder) / f"{i}.json").write_text(json.dumps(data))
            versions(groups, Path(folder), new)
        self.assertEqual([g["archive"] for g in groups[1]], ["1", None])
        entry["games"][0]["started"] = old
        with self.assertRaises(ValueError):
            roster(report)

    def test_economy_requires_distinct_games_and_both_openings(self):
        ctx = {
            "role": "economy",
            "threat": "unknown",
            "workers": 3,
            "bases": 2,
            "ready": 1,
            "lost": 0,
            "parallel": [0, 0, 0],
        }
        t = 6 * WINDOW
        g = {
            "matchup": "TvP",
            "openings": ("Terran expansion", "Gateway first"),
            "sha": "self",
        }
        rows = [
            (t, k, 1, 0, dict(ctx, year=2025), {"workers": n})
            for k, n in zip(["a", "a", "b", "c", "self"], [4, 4, 3, 2, 100])
        ]
        refs = SimpleNamespace(index={signature("TvP", t, ctx): rows})
        builds = {(k, 1): (g["openings"], [(t, None)]) for k in "abc"}

        def run(at=t):
            return structural(refs, builds, g, {"tick": at}, ctx)

        self.assertEqual(run()["workers"], 3)
        self.assertEqual(run()["gas_sites"], 1)
        self.assertIsNone(run(t - WINDOW))
        builds["c", 1] = (("Multiple early Barracks", "Gateway first"), [])
        self.assertIsNone(run())
        builds["c", 1] = (("Terran expansion", "Forge first"), [])
        self.assertIsNone(run())

    def test_lead_up_uses_no_contact_or_future_samples(self):
        t = 5 * WINDOW
        start = t - 2 * WINDOW
        stream = [(x, 1) for x in (start - 1, start, t - 1, t, t + 1)]
        game = {
            "born": [],
            "buildings": [
                [0, 1, "Refinery", 0, 0, start, None],
                [0, 1, "Refinery", 0, 0, start + 1, None],
                [0, 1, "Refinery", 0, 0, start, t - 1],
                [0, 2, "Refinery", 0, 0, start, None],
            ],
        }
        lead = lead_up(stream, t, game, 1)
        self.assertEqual(lead["samples"], stream[1:3])
        self.assertEqual(lead["ready"], {"Refinery": 1})
        self.assertEqual(active([(start, None), (start, t), (t, None)], t), 2)

    def test_no_replay_only_for_neutral_initialization_failure(self):
        failure = {"result": "NONE", "cause": "INITIALIZATION_FAILURE", "delta": 0}
        groups = {
            1: [failure],
            2: [dict(failure, result="LOSS")],
            3: [dict(failure, delta=-1)],
            4: [dict(failure, cause="GAME_RULES")],
            5: [failure, dict(failure, result="WIN")],
        }
        played, failed = partition(groups)
        self.assertEqual(failed, [[failure]])
        self.assertEqual(set(played), {2, 3, 4, 5})
