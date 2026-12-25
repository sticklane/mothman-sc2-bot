import unittest
from copy import deepcopy

from volley_transfer import intervention


class TransferTest(unittest.TestCase):
    def setUp(self):
        self.base = [
            {
                "tick": t,
                "neutral_tags": "a",
                "digest": "obs",
                "bank": 50,
                "units": [],
                "commands": [],
            }
            for t in (0, 4, 8, 12)
        ]
        self.trial = deepcopy(self.base)
        self.army = {"source": 2, "code": 1}
        self.worker = {"source": 1, "code": 1}

    def compare(self):
        return intervention(self.base, self.trial, 4, 12)

    def test_other_layer_displacement_is_reported(self):
        self.trial[1]["neutral_tags"] = "b"
        self.base[2]["commands"] = [self.worker]
        self.trial[2]["commands"] = [self.army]
        change = self.compare()
        self.assertEqual(change["tick"], 8)
        self.assertEqual(change["neutral_tag_differences"], 1)
        self.assertTrue(change["other_commands_changed"])
        self.trial[2]["commands"].append(self.worker)
        self.assertFalse(self.compare()["other_commands_changed"])

    def test_exclude_end_tick_orders_and_reject_earlier_changes(self):
        self.trial[-1]["commands"] = [self.army]
        self.assertIsNone(self.compare()["tick"])
        self.trial[0]["commands"] = [self.army]
        with self.assertRaisesRegex(ValueError, "activation"):
            self.compare()

    def test_require_first_accepted_army_change_on_matched_state(self):
        self.trial[1]["commands"] = [self.worker]
        with self.assertRaisesRegex(ValueError, "main army"):
            self.compare()
        self.trial[1]["commands"] = [dict(self.army, code=4)]
        with self.assertRaisesRegex(ValueError, "rejected"):
            self.compare()
        self.trial[1]["commands"] = [self.army]
        for field in ("bank", "units", "digest"):
            with self.subTest(field):
                self.trial[1][field] = None
                with self.assertRaises(ValueError):
                    self.compare()
                self.trial[1][field] = self.base[1][field]
