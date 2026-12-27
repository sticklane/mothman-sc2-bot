import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

from drill_camera import opening, refocus
from drill_gallery import corrected_opening, full_rate, save


class CameraTests(unittest.TestCase):
    def setUp(self):
        self.drill = {"start": 124, "center": [135, 42]}
        self.units = [[119, 1, "Broodling", 135, 42, None]] * 6
        self.units += [
            [126, 1, "Zergling", 80, 89, None],
            [126, 2, "Queen", 81, 90, None],
            [126, 2, "Zergling", 78, 82, None],
            [126, 2, "Zergling", 79, 85, None],
        ]

    def test_deployment_overrides_setup_deaths(self):
        target = refocus(self.drill, self.units)
        self.assertEqual(target, [79.5, 87.0])
        self.assertIsNone(refocus(dict(self.drill, center=target), self.units))

    def test_dont_replace_a_selected_front_or_split_engagement(self):
        front = dict(self.drill, fronts=[{"xy": [80, 88]}, {"xy": [135, 42]}])
        self.assertIsNone(refocus(front, self.units))
        self.assertIsNone(
            refocus(self.drill, self.units + [[126, 2, "Drone", 33, 130, None]])
        )
        self.assertIsNone(refocus(self.drill, self.units[:7]))

    def test_first_observation_drops_despawned_setup_units(self):
        unit = {
            "_event": "SUnitBornEvent",
            "_gameloop": 110,
            "m_controlPlayerId": 1,
            "m_unitTagIndex": 1,
            "m_unitTagRecycle": 2,
            "m_unitTypeName": b"Drone",
            "m_x": 135,
            "m_y": 42,
        }
        events = [
            unit,
            dict(unit, _event="SUnitDiedEvent", _gameloop=115),
            dict(unit, _gameloop=126, m_unitTagRecycle=3),
            dict(unit, _gameloop=129, m_unitTagRecycle=4),
        ]
        self.assertEqual(opening(events, 124), [[126, 1, "Drone", 135, 42, None]])

    def test_preserve_setup_flags_when_replacing_camera(self):
        original = {
            "flags": {"camera": "old view", "local": "extra units"},
            "status": "Priority",
        }
        updated = corrected_opening(original)
        self.assertEqual(updated["flags"], {"local": "extra units"})
        self.assertEqual(updated["status"], "Priority")
        self.assertIn("camera", original["flags"])
        self.assertEqual(
            corrected_opening({"flags": {"camera": "old"}})["status"], "No flag"
        )

    def test_cache_requires_exact_new_camera(self):
        with TemporaryDirectory() as tmp:
            target = Path(tmp) / "clip.json"
            target.with_suffix(".jpg").write_bytes(b"poster")
            target.with_suffix(".webp").write_bytes(b"test")
            row = dict(self.drill, end=328, camera=[79.5, 87.0])
            meta = {"first": 124, "last": 327, "frames": 204, "step": 1, "bytes": 4}
            save(target, meta)
            self.assertFalse(full_rate(target, row))
            save(target, dict(meta, camera=row["camera"]))
            self.assertTrue(full_rate(target, row))


if __name__ == "__main__":
    unittest.main()
