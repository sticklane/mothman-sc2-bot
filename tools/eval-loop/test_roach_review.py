import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from roach_review import CUTOFF, panel, publish_roaches, trace


def event(tick, idx, name=None, *, owner=None, recycle=1):
    kind = "SUnitTypeChangeEvent"
    fields = {}
    if name is None:
        kind = "SUnitDiedEvent"
    else:
        fields["m_unitTypeName"] = name.encode()
    if owner:
        kind = "SUnitBornEvent"
        fields["m_controlPlayerId"] = owner
    return dict(
        _gameloop=tick,
        _event=kind,
        m_unitTagIndex=idx,
        m_unitTagRecycle=recycle,
        **fields,
    )


class RoachReviewTest(unittest.TestCase):
    def test_tracker_id_cancellation_death_and_context(self):
        events = [
            event(0, 3, "Roach", owner=1),
            event(1, 1, "Egg", owner=2),
            event(2, 1, "Roach"),
            event(3, 1, "RoachBurrowed"),
            event(4, 1, "Roach"),
            event(5, 1, "RavagerCocoon"),
            event(6, 1, "Roach"),
            event(7, 2, "Roach", owner=2),
            event(8, 4, "Immortal", owner=1),
            event(9, 1, "RavagerCocoon"),
            event(10, 1, "Ravager"),
            event(11, 4),
            event(12, 2),
            event(13, 2, "Roach", owner=2, recycle=2),
            event(CUTOFF, 2, "RavagerCocoon", recycle=2),
            event(CUTOFF + 1, 5, "Roach", owner=2),
        ]
        self.assertEqual(
            trace(events, 2),
            {
                "roaches": 3,
                "starts": [[5, 0, 1, False], [9, 1, 1, True], [CUTOFF, 0, 2, False]],
            },
        )

    def test_report_filters_short_games_and_keeps_versions_separate(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            out = root / "play"
            out.mkdir()
            self.assertEqual(panel(root, "abcd1234"), "")
            game = {
                "group": "Pro",
                "side": 2,
                "data": {"roaches": 3, "starts": [[20, 0, 2, False]]},
            }
            rows = {
                "1": game,
                "2": dict(game, data=None),
                "3": dict(game, data={"roaches": 2, "starts": []}),
                "4": dict(game, group="candidate abcd1234"),
            }
            (out / "roach-review.json").write_text(
                json.dumps({"games": rows, "failed": 0})
            )
            with patch("roach_review._replay_tools") as decoder:
                publish_roaches(
                    out, [(k, 2, None, v["group"]) for k, v in rows.items()]
                )
                decoder.assert_not_called()
            old = panel(root, "xyz")
            self.assertIn("Waiting", old)
            self.assertNotIn("candidate abcd1234", old)
            self.assertIn(
                "<td>Pro</td><td>1</td><td>3</td><td>1/1</td><td>1/1</td>", old
            )
            self.assertIn("candidate abcd1234", panel(root, "abcd123456"))
