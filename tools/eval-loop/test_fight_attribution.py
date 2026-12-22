import json
import unittest
from pathlib import Path
from unittest.mock import patch

from fight_attribution import audit_history, compare, verdict


def move(*tags, x=5.0):
    return {
        "ability": 16,
        "units": tags,
        "target": 0,
        "x": x,
        "y": 6.0,
        "queued": False,
    }


class HistoryTests(unittest.TestCase):
    def setUp(self):
        self.fights = [
            {
                "starting_tags": [[1], [11]],
                "end_loop": 4,
                "source": {},
                "result": "win",
            },
            {"starting_tags": [[2], [12]], "source": {}, "result": "loss"},
        ]
        self.game = {
            "ticks": [0, 4, 8, 12],
            "start": 4,
            "path": "recording",
            "proxy_macro": False,
        }
        self.original = [[], [move(1, 2)], [], []]
        self.sent = {"4": [move(2, 1)]}

    def audit(self, alternate):
        return audit_history(
            self.game, self.fights, self.sent, self.original, alternate
        )

    def test_disjoint_membership_and_end_boundaries(self):
        same = self.audit(self.original)
        self.assertEqual(same["compared"], 2)
        self.assertEqual(verdict(same, same), "same_commands")
        change = self.audit([[], [move(1)], [move(1, 2)], [move(2)]])
        self.assertEqual(change["changed"], [4, 8])
        self.assertEqual(change["first_by_site"], [None, 4])
        self.assertEqual(verdict(same, change), "different_commands")

    def test_setup_and_reconstruction_failures_take_precedence(self):
        same = self.audit(self.original)
        self.original[0] = [move(1)]
        self.assertEqual(verdict(self.audit(self.original), same), "same_commands")
        setup = self.audit([[], [], [], []])
        self.assertEqual(verdict(same, setup), "setup_changed")
        self.sent["8"] = [move(1)]
        failed = self.audit([[], [], [], []])
        self.assertEqual(failed["mismatched"], [8])
        self.assertEqual(verdict(failed, setup), "reproduction_failed")

    def test_command_order_and_truncated_stream(self):
        self.original[2] = self.sent["8"] = [move(2), move(2, x=7)]
        alternate = self.original[:]
        alternate[2] = alternate[2][::-1]
        self.assertEqual(self.audit(alternate)["first_by_site"], [None, 8])
        with self.assertRaises(ValueError):
            self.audit(alternate[:-1])

    def test_each_build_must_reproduce_its_own_game(self):
        row = {
            "id": "a",
            "race": "Zerg",
            "revision": "fixture",
            "concurrent": {"fights": self.fights},
        }
        arm = {"a": (row, self.game)}
        other = [[], [], [], []]
        with (
            patch("fight_attribution.captures", return_value=arm),
            patch("fight_attribution.mismatch", return_value=""),
            patch(
                "fight_attribution.run",
                side_effect=[[self.original, other], [other, self.original]],
            ),
            patch.object(Path, "read_text", return_value=json.dumps(self.sent)),
        ):
            (pair,) = compare("a", "b", "x", "y")
        self.assertEqual(pair["status"], "different_commands")
        for key in ("baseline", "candidate"):
            self.assertEqual(pair[key]["mismatched"], [])
            self.assertEqual(pair[key]["first_by_site"], [4, 4])

    def test_batch_replays_by_captured_macro_mode(self):
        row = {
            "race": "Terran",
            "revision": "fixture",
            "concurrent": {"fights": self.fights},
        }
        off = (dict(row, id="fight"), self.game)
        on = (dict(row, id="combined"), dict(self.game, proxy_macro=True))
        arm = {"fight": off, "combined": on}

        def replay(repo, inputs):
            for game in inputs["games"]:
                self.assertIs(game["proxy_macro"], inputs["allow_macro"])
            return [self.original for _ in inputs["games"]]

        with (
            patch("fight_attribution.captures", return_value=arm),
            patch("fight_attribution.mismatch", return_value=""),
            patch("fight_attribution.run", side_effect=replay),
            patch.object(Path, "read_text", return_value=json.dumps(self.sent)),
        ):
            rows = list(compare("a", "b", "x", "y"))
        self.assertEqual([r["status"] for r in rows], ["same_commands"] * 2)
        with (
            patch(
                "fight_attribution.captures",
                side_effect=[arm, dict(arm, combined=(on[0], self.game))],
            ),
            patch("fight_attribution.mismatch", return_value=""),
            self.assertRaisesRegex(ValueError, "macro mode"),
        ):
            list(compare("a", "b", "x", "y"))

    def test_unmatched_ids_stop_before_replaying(self):
        with (
            patch("fight_attribution.captures", side_effect=[{"a": ()}, {}]),
            self.assertRaisesRegex(ValueError, "unpaired"),
        ):
            list(compare("a", "b", "x", "y"))

    def test_changed_source_cannot_be_paired_on_positions_alone(self):
        def arm(key):
            fight = {"source": {"key": key}}
            return {"a": ({"concurrent": {"fights": [fight]}}, self.game)}

        with (
            patch("fight_attribution.captures", side_effect=[arm("one"), arm("two")]),
            self.assertRaisesRegex(ValueError, "scenario source"),
        ):
            list(compare("a", "b", "x", "y"))
