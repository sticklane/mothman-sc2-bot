import hashlib
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from spell_timeline import ability_catalog, cached, extract, tracker_facts


def tracker(kind, loop, **fields):
    return dict(_event=f"NNet.Replay.Tracker.{kind}", _gameloop=loop, **fields)


def born(loop, index, name, side, x=0, y=0):
    return tracker(
        "SUnitBornEvent", loop, m_unitTagIndex=index, m_unitTagRecycle=1,
        m_unitTypeName=name.encode(), m_controlPlayerId=side, m_x=x, m_y=y,
    )


def game(kind, loop, uid=3, **fields):
    return dict(_event=f"NNet.Game.{kind}", _gameloop=loop,
                _userid={"m_userId": uid}, **fields)


def select(loop, *indices):
    return game(
        "SSelectionDeltaEvent", loop, m_controlGroupId=10,
        m_delta={"m_removeMask": {"ZeroIndices": []},
                 "m_addUnitTags": [unit_tag(i) for i in indices]},
    )


def unit_tag(index):
    return (index << 18) | 1


def cmd(loop, link, index=0, **target):
    return game(
        "SCmdEvent", loop, m_abil={"m_abilLink": link, "m_abilCmdIndex": index},
        m_data=target or {"None": None},
    )


class SpellTimelineTest(unittest.TestCase):
    def test_oracle_toggle_point_targets_and_ward_product(self):
        facts = tracker_facts([
            tracker("SPlayerSetupEvent", 0, m_userId=3, m_playerId=2),
            born(1, 1, "Oracle", 2),
            born(1, 2, "Probe", 2),
            born(220, 3, "OracleStasisTrap", 2, 8, 5),
        ])
        point = {"x": 34816, "y": 22528}
        events = [
            select(10, 1, 2),
            cmd(11, 538),
            cmd(12, 538, 1),
            cmd(13, 419, TargetPoint=point),
            game("SCmdUpdateTargetPointEvent", 14, m_target=point),
            cmd(15, 603, TargetPoint=point),
        ]
        on, off, reveal, ward = extract(facts, events, 75689)
        self.assertEqual((on["ability"], off["ability"]), ("Pulsar Beam On", "Pulsar Beam Off"))
        self.assertEqual((on["target_kind"], on["casters"]), ("self", {"Oracle": 1}))
        self.assertEqual(reveal["ability"], "Revelation")
        self.assertEqual(reveal["point"], [8.5, 5.5])
        self.assertEqual(reveal["evidence"], "attempt")
        self.assertEqual((ward["evidence"], ward["confirmation"]), ("confirmed", "tracker ward birth"))
        self.assertEqual(ward["loop"], 15)
        self.assertEqual(ward["confirmed_loop"], 220)

    def test_group_selection_target_owner_and_type_change(self):
        facts = tracker_facts([
            tracker("SPlayerSetupEvent", 0, m_userId=3, m_playerId=2),
            born(1, 1, "Viper", 2),
            born(1, 2, "SiegeTank", 1),
            tracker("SUnitTypeChangeEvent", 10, m_unitTagIndex=2,
                    m_unitTagRecycle=1, m_unitTypeName=b"SiegeTankSieged"),
        ])
        set_group = game("SControlGroupUpdateEvent", 3, m_controlGroupIndex=4,
                         m_controlGroupUpdate=0, m_mask={"None": None})
        recall_group = game("SControlGroupUpdateEvent", 6, m_controlGroupIndex=4,
                            m_controlGroupUpdate=2, m_mask={"None": None})
        events = [
            select(2, 1), set_group, select(4), recall_group,
            cmd(12, 385, TargetUnit={"m_tag": unit_tag(2),
                                     "m_snapshotPoint": {"x": 4096, "y": 8192}}),
        ]
        _, abduct = extract(facts, events, 91115)
        self.assertEqual(abduct["ability"], "Abduct")
        self.assertEqual(abduct["casters"], {"Viper": 1})
        self.assertEqual(abduct["target_kind"], "unit")
        self.assertEqual(abduct["target_tag"], unit_tag(2))
        self.assertEqual(abduct["target_type"], "SiegeTankSieged")
        self.assertEqual(abduct["target_side"], 1)
        self.assertEqual(abduct["point"], [1, 2])

    def test_tracker_cannot_select_between_repeated_attempts(self):
        facts = tracker_facts([
            tracker("SPlayerSetupEvent", 0, m_userId=3, m_playerId=2),
            born(1, 1, "Oracle", 2),
            born(20, 2, "OracleStasisTrap", 2, 5, 7),
        ])
        point = {"x": 5 * 4096, "y": 7 * 4096}
        first, second, tracker_only = extract(
            facts, [select(1, 1), cmd(10, 605, TargetPoint=point),
                    cmd(11, 605, TargetPoint=point)], 91115,
        )
        self.assertEqual((first["evidence"], second["evidence"]), ("attempt", "attempt"))
        self.assertEqual((tracker_only["evidence"], tracker_only["code"]), ("confirmed", None))

    def test_arena_nexus_links(self):
        arena = ability_catalog(75689)
        self.assertEqual(arena[721, 0].name, "Chrono Boost")
        self.assertEqual(arena[730, 0].name, "Energy Recharge")
        self.assertEqual(ability_catalog(91115)[721, 0].name, "Anti-Armor Missile")
        self.assertEqual(ability_catalog(92028)[722, 0].name, "Chrono Boost")
        self.assertEqual(ability_catalog(92138)[709, 0].name, "Steady Targeting")
        # Build 93272 is Patch 5.0.14 launch (same profile-6 link table as 93333).
        self.assertEqual(ability_catalog(93272)[699, 0].name, "Dash")
        self.assertEqual(ability_catalog(93272)[710, 0].name, "Steady Targeting")
        self.assertEqual(ability_catalog(93272)[719, 0].name, "Interference Matrix")
        self.assertEqual(ability_catalog(93272)[723, 0].name, "Chrono Boost")
        self.assertEqual(ability_catalog(93272)[732, 0].name, "Energy Recharge")
        self.assertEqual(ability_catalog(93333)[723, 0].name, "Chrono Boost")
        self.assertEqual(ability_catalog(93333)[732, 0].name, "Energy Recharge")

    def test_cache_rejects_different_file_even_when_stale_key_exists(self):
        with tempfile.TemporaryDirectory() as folder:
            folder = Path(folder)
            path = folder / "sample.SC2Replay"
            path.write_bytes(b"initial")
            sha = hashlib.sha256(b"initial").hexdigest()
            with patch("spell_timeline.decode", return_value={"build": 75689, "commands": True, "events": []}) as decode:
                self.assertEqual(cached(path, folder / "cache", sha), cached(path, folder / "cache", sha))
                decode.assert_called_once_with(path)
                path.write_bytes(b"changed")
                with self.assertRaisesRegex(ValueError, "Replay digest differs"):
                    cached(path, folder / "cache", sha)


if __name__ == "__main__":
    unittest.main()
