"""Regression tests for SC2 replay command attribution and activity metrics."""
import importlib.util
from pathlib import Path
import sys
import unittest

TOOLS = Path(__file__).resolve().parents[1] / "tools"
sys.path.insert(0, str(TOOLS))
from replay_commands import COMMAND, RESET, expand_commands, player_id, record_player


def load(name):
    spec = importlib.util.spec_from_file_location(name, TOOLS / (name + ".py"))
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


POINT = "NNet.Game.SCmdUpdateTargetPointEvent"
UNIT = "NNet.Game.SCmdUpdateTargetUnitEvent"
PT = {"x": 4096, "y": 8192}
BILE = {"m_abilLink": 281, "m_abilCmdIndex": 0}


def event(uid, kind, frame=1, **data):
    return dict(_event=kind, _userid={"m_userId": uid}, _gameloop=frame, **data)


def select(tag, frame):
    return event(4, "NNet.Game.SSelectionDeltaEvent", frame, m_controlGroupId=10,
                 m_delta={"m_removeMask": {"ZeroIndices": []}, "m_addUnitTags": [tag]})


class ReplayCommandTests(unittest.TestCase):
    def test_interleaved_smart_and_target_orders(self):
        events = [
            event(4, COMMAND, m_abil=BILE, m_data={"TargetPoint": PT}),
            event(0, COMMAND, m_abil=None, m_data={"TargetUnit": {"m_tag": 7}}),
            event(4, POINT, 2, m_target=PT),
            event(0, UNIT, 3, m_target={"m_tag": 8}),
        ]
        out = list(expand_commands(events))
        self.assertEqual(len(out), len(events))
        self.assertEqual(out[2]["m_abil"], BILE)
        self.assertEqual(out[2]["_gameloop"], 2)
        self.assertEqual(events[2]["_event"], POINT)
        self.assertEqual(out[3]["m_data"], {"TargetUnit": {"m_tag": 8}})
        self.assertIsNone(out[3]["m_abil"])

    def test_unknown_and_reset_updates_do_not_inherit_stale_orders(self):
        update = event(0, POINT, m_target=PT)
        cmd = event(0, COMMAND, m_abil=BILE, m_data={"TargetPoint": PT})
        for events in ([update], [cmd, event(0, RESET), update],
                       [cmd, event(0, COMMAND, m_data={"None": None}), update],
                       [cmd, event(0, POINT, m_target={})]):
            self.assertEqual(list(expand_commands(events)), events)

    def test_observers_and_partial_setup(self):
        mapping = {}
        self.assertEqual(player_id(mapping, 0), 1)
        record_player(mapping, {"m_userId": 4, "m_playerId": 1})
        self.assertIsNone(player_id(mapping, 0))
        record_player(mapping, {"m_userId": 0, "m_playerId": 2})
        record_player(mapping, {"m_userId": 1, "m_playerId": 3})
        self.assertEqual(player_id(mapping, 0), 2)
        self.assertEqual(player_id(mapping, 4), 1)
        self.assertIsNone(player_id(mapping, 1))

    def test_current_selection_and_deduplication(self):
        curves = load("extract-pro-comparison-curves")
        events = [
            select(100, 1),
            event(4, COMMAND, m_abil=BILE, m_data={"TargetPoint": PT}),
            event(0, COMMAND, m_abil=None, m_data={"TargetPoint": PT}),
            event(4, POINT, 2, m_target=PT),
            select(101, 3),
            event(4, POINT, 3, m_target=PT),
        ]

        class Protocol:
            @staticmethod
            def decode_replay_game_events(data):
                return iter(events)

        ok, rows = curves._decode_game_events_metrics(
            Protocol, b"", {4: 1, 6: 2}, (1,), [0], 60, 60,
            race_by_pid={1: "Zerg"}, tag_ut={100: "Ravager", 101: "Ravager"},
            tag_own={100: 1, 101: 1})
        self.assertTrue(ok)
        self.assertEqual(rows[1]["scmd_spells"], {"corrosive_bile": 2})
        self.assertEqual(rows[1]["apm_game"], 5)
        self.assertEqual(rows[1]["epm_game"], 2)

    def test_localized_race_names(self):
        db = load("replay-db")
        for label, expected in [("프로토스", "Protoss"), ("테란", "Terran"), ("저그", "Zerg"),
                                ("异虫", "Zerg"), ("神族", "Protoss"), ("人類", "Terran")]:
            self.assertEqual(db._norm_race(label.encode()), expected)


if __name__ == "__main__":
    unittest.main()
