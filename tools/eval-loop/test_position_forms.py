import json
import unittest

from choice_contacts import positions, sampled_form
from interactions import form
from pair_events import extract, tag


class PositionFormTest(unittest.TestCase):
    def test_tracker_order_breaks_same_loop_morph_ties(self):
        born = {
            "_event": "SUnitBornEvent",
            "_gameloop": 200,
            "m_unitTagIndex": 680,
            "m_unitTagRecycle": 2,
            "m_controlPlayerId": 1,
            "m_unitTypeName": b"WidowMine",
            "m_x": 113,
            "m_y": 108,
        }
        change = {
            **born,
            "_gameloop": 240,
            "_event": "SUnitTypeChangeEvent",
            "m_unitTypeName": b"WidowMineBurrowed",
        }
        point = {
            "_event": "SUnitPositionsEvent",
            "_gameloop": 240,
            "m_firstUnitIndex": 680,
            "m_items": [0, 113, 108],
        }
        for sequence, expected in [
            ([point, change], "WidowMine"),
            ([change, point], "WidowMineBurrowed"),
        ]:
            result = extract([born, *sequence, {**point, "_gameloop": 480}], ())
            key = tag(born)
            unit = result["units"][key]
            self.assertEqual(form(unit, 240), "WidowMineBurrowed")
            self.assertEqual(sampled_form(result, unit, key, 240), expected)
            self.assertEqual(sampled_form(result, unit, key, 480), "WidowMineBurrowed")
            cached = json.loads(json.dumps(result))
            self.assertEqual(positions(cached), positions(result))
            self.assertEqual(sampled_form(cached, unit, key, 240), expected)
