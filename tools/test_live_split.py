"""Live attackers choose their own targets while the arena measures each arrival."""

from types import SimpleNamespace
import unittest

from test_live_dual import arena


def unit(tag, kind):
    return SimpleNamespace(tag=tag, unit_type=arena.UNIT_IDS[kind],
                           pos=SimpleNamespace(x=2.0, y=5.0), alliance=1)


class LiveSplitTests(unittest.TestCase):
    def setUp(self):
        self.spec = SimpleNamespace(p2_raid_target="cybernetics-core")
        self.obs = SimpleNamespace(raw_data=SimpleNamespace(units=[unit(11, "cybernetics-core")]))
        self.first = [unit(i, "zergling") for i in (1, 2)]

    def test_live_waves_dont_need_scripted_groups_or_orders(self):
        log = {}
        arena.observe_live_split(self.spec, self.obs, self.first, log, 0)
        self.assertEqual(log, {"target_tag": 11, "initial_attackers": [1, 2]})
        for tick, pair in ((40, [3, 4]), (248, [5, 6]), (488, [7, 8])):
            log.setdefault("pairs", []).append({"requested": tick})
            self.first = self.first[1:] + [unit(i, "zergling") for i in pair]
            arena.observe_live_split(self.spec, self.obs, self.first, log, tick)
            self.assertEqual(log["pairs"][-1]["tags"], pair)
            self.assertEqual(log["pairs"][-1]["arrived"], tick)

    def test_ambiguous_primary_or_wave_cannot_score(self):
        log = {}
        arena.observe_live_split(self.spec, self.obs, self.first, log, 0)
        log["pairs"] = [{"requested": 40}]
        with self.assertRaisesRegex(ValueError, "ambiguous Zergling"):
            arena.observe_live_split(self.spec, self.obs, self.first, log, 40)
        self.obs.raw_data.units.append(unit(12, "cybernetics-core"))
        with self.assertRaisesRegex(ValueError, "unambiguous primary"):
            arena.observe_live_split(self.spec, self.obs, self.first, {}, 0)
