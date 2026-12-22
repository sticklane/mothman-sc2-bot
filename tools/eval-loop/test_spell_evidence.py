import json
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from spell_evidence import audit, inspect_orders


def target(tag, buffs=(), display=1):
    return SimpleNamespace(
        tag=tag, unit_type=110, alliance=4, display_type=display, buff_ids=buffs
    )


def cast(aim, result):
    return {"ability": 2350, "target": aim, "units": [14], "result": result}


class SpellEvidenceTests(unittest.TestCase):
    def test_receipt_and_target_visibility_are_independent(self):
        units = {
            320: [target(1, (116,)), target(2), target(3)],
            324: [target(1, (116,)), target(2), target(3, (116,))],
            332: [target(2, display=2)],
        }
        commands = {
            "320": [cast(2, 6), cast(3, 1)],
            "324": [cast(1, 1), cast(2, 1)],
            "332": [cast(2, None)],
        }
        rows = list(
            inspect_orders(commands, sorted(units), units.__getitem__, 2350, 116)
        )
        self.assertEqual(rows[0]["other_marked_enemies"], [1])
        self.assertEqual(rows[0]["result"], 6)
        self.assertFalse(rows[0]["marked_after"])
        self.assertFalse(rows[1]["marked_before"])
        self.assertTrue(rows[1]["marked_after"])
        self.assertTrue(rows[2]["marked_before"])
        self.assertIsNone(rows[2]["marked_after"])
        self.assertIsNone(rows[3]["marked_after"])
        self.assertEqual(rows[3]["next_loop"], 332)
        self.assertIsNone(rows[4]["next_loop"])
        self.assertIsNone(rows[4]["result"])

    def test_another_ability_and_setup_orders_do_not_read_observations(self):
        commands = {"4": [cast(2, 1)], "8": [{"ability": 16}]}
        self.assertEqual(list(inspect_orders(commands, [8], self.fail, 2350, 116)), [])

    def test_only_accepted_visible_onsets_count(self):
        commands = {
            "320": [cast(1, 1), cast(2, 6), cast(3, 1), cast(4, 1), cast(5, None)]
        }
        units = {
            320: [target(1), target(2), target(3, (116,)), target(5)],
            324: [target(i, (116,)) for i in range(1, 6)],
        }

        def read(capture, tick):
            raw = SimpleNamespace(units=units[tick])
            return SimpleNamespace(observation=SimpleNamespace(raw_data=raw))

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "sent.json").write_text(json.dumps(commands))
            duel = (
                root / "game.SC2Replay",
                "test",
                320,
                324,
                {"path": root},
                [320, 324],
            )
            with (
                patch("spell_evidence.captured_duels", return_value=[duel]),
                patch("spell_evidence.observation", side_effect=read),
            ):
                (row,) = audit(root / "result.json", 2350, 116)
        self.assertEqual(row["newly_marked_after_success"], 1)
        self.assertEqual(row["results"], {"1": 3, "6": 1, "None": 1})

    def test_point_spell_has_no_unit_mark_to_match(self):
        with self.assertRaisesRegex(ValueError, "Missing unit target"):
            list(inspect_orders({"8": [cast(0, 1)]}, [8], self.fail, 2350, 116))
