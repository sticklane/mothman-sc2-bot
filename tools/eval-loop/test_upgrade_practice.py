"""Test ability access from command acknowledgements and tracker evidence."""

import tempfile
import unittest
from pathlib import Path

from upgrade_practice import ABILITIES, Tracker, access, review, tracker_tag


def unit(tag, kind, enemy=False, x=0):
    return [tag, enemy, kind, x, 0, 20, 0, None]


def command(ability, *tags, code=1):
    return {"ability": ability, "tags": tags, "code": code}


def frame(tick, units, *commands, visible=()):
    return {
        "tick": tick,
        "units": units,
        "commands": commands,
        "enemy_cells": [(tag, 2) for tag in visible],
    }


class AccessTest(unittest.TestCase):
    def test_stim_counts_aliases_and_distinguishes_local_visibility(self):
        tracker = Tracker(1, ABILITIES["Terran"], "CommandCenter")
        lab, marine, marauder, scv, enemy = range(20, 25)
        tracker.tech[lab] = 8
        tracker.upgrades = [24]
        units = [
            unit(lab, 37),
            unit(marine, 48),
            unit(marauder, 51),
            unit(scv, 45),
            unit(enemy, 74, enemy=True, x=3),
        ]
        report = access(
            [
                frame(8, units, command(730, lab, code=2)),
                frame(12, units, command(730, lab)),
                frame(20, units, command(3675, marine)),
                frame(24, units, command(380, marine, scv), visible=(enemy,)),
                frame(28, units, command(253, marauder)),
                frame(32, units, command(1683, marine, code=2)),
                frame(36, units, command(1684, marauder)),
            ],
            tracker,
        )
        self.assertEqual(report["first_tech_with_beneficiary_loop"], 8)
        self.assertEqual(
            report["linked_completions"]["Stimpack"], {"loop": 24, "order_loop": 12}
        )
        self.assertEqual(
            [row["ability"] for row in report["accepted_live_casts"]], [380, 253, 1684]
        )
        self.assertEqual(
            [row["visible_enemy_nearby"] for row in report["accepted_live_casts"]],
            [True, False, False],
        )
        self.assertEqual(
            [row["tags"] for row in report["unlinked_accepted_casts"]],
            [[marine], [scv]],
        )

    def test_granted_blink_requires_an_accepted_paid_order_before_completion(self):
        tracker = Tracker(1, ABILITIES["Protoss"], "Nexus")
        tracker.upgrades = [4]
        tracker.tech[4] = 4
        units = [unit(4, 65), unit(8, 74)]
        report = access(
            [
                frame(4, units, command(1593, 4)),
                frame(8, units, command(1442, 8)),
                frame(12, units, command(3687, 8)),
            ],
            tracker,
        )
        self.assertFalse(report["linked_completions"])
        self.assertTrue(report["unlinked_tracker_completion"])
        self.assertFalse(report["accepted_live_casts"])
        self.assertEqual(len(report["unlinked_accepted_casts"]), 2)

    def test_rejected_research_cannot_prove_access(self):
        tracker = Tracker(1, ABILITIES["Protoss"], "Nexus")
        tracker.upgrades = [12]
        tracker.tech[4] = 4
        units = [unit(4, 65), unit(8, 74)]
        report = access(
            [
                frame(4, units, command(1593, 4, code=2)),
                frame(12, units, command(1442, 8)),
            ],
            tracker,
        )
        self.assertEqual(len(report["order_attempts"]), 1)
        self.assertFalse(report["accepted_orders"])
        self.assertFalse(report["accepted_live_casts"])

    def test_ravager_requires_same_tag_paid_morph_and_observed_completion(self):
        tracker = Tracker(1, ABILITIES["Zerg"], "Hatchery")
        warren, roach, granted = (1 << 32) + 1, (1 << 32) + 2, (1 << 32) + 3
        tracker.tech[tracker_tag(warren)] = 8
        tracker.cocoons[tracker_tag(roach)] = 13
        tracker.ravagers = {tracker_tag(roach): 39, tracker_tag(granted): 8}
        report = access(
            [
                frame(12, [unit(warren, 97), unit(roach, 110)], command(2330, roach)),
                frame(36, [unit(roach, 687)], command(2338, roach)),
                frame(
                    40,
                    [unit(roach, 688), unit(granted, 688)],
                    command(2338, roach, granted),
                ),
            ],
            tracker,
        )
        self.assertEqual(
            report["linked_completions"]["2"],
            {"loop": 39, "order_loop": 12, "cocoon_loop": 13},
        )
        self.assertEqual(
            [row["tags"] for row in report["accepted_live_casts"]], [[roach]]
        )
        self.assertTrue(report["unlinked_tracker_completion"])
        self.assertEqual(report["unlinked_accepted_casts"][-1]["tags"], [granted])

    def test_tracker_ignores_opposing_upgrade_and_keeps_paid_morph_tag(self):
        tracker = Tracker(2, ABILITIES["Zerg"], "Hatchery")
        fields = {"m_unitTagIndex": 80, "m_unitTagRecycle": 3}
        events = [
            (
                "SUnitBornEvent",
                100,
                {"m_unitTypeName": b"Roach", "m_controlPlayerId": 2},
            ),
            ("SUnitTypeChangeEvent", 130, {"m_unitTypeName": b"RavagerCocoon"}),
            ("SUnitTypeChangeEvent", 380, {"m_unitTypeName": b"Ravager"}),
        ]
        for kind, tick, payload in events:
            tracker.observe({"_event": kind, "_gameloop": tick, **fields, **payload})
        tag = (fields["m_unitTagIndex"] << 18) | fields["m_unitTagRecycle"]
        self.assertEqual(tracker.cocoons, {tag: 130})
        self.assertEqual(tracker.ravagers, {tag: 380})
        protoss = Tracker(1, ABILITIES["Protoss"], "Nexus")
        protoss.observe(
            {
                "_event": "SUpgradeEvent",
                "_gameloop": 800,
                "m_playerId": 2,
                "m_upgradeTypeName": b"BlinkTech",
            }
        )
        self.assertFalse(protoss.upgrades)

    def test_replay_digest_is_verified_before_parsing(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "match.SC2Replay"
            path.write_bytes(b"stale recording")
            samples = [
                {"tick": tick, "digest": "hash", "commands": [], "units": []}
                for tick in (0, 4, 8)
            ]
            with self.assertRaisesRegex(ValueError, "replay hash mismatch"):
                review(
                    {
                        "race": "Terran",
                        "player_id": 1,
                        "study": {"start": 4, "frames": samples},
                        "result": "Limit",
                        "end_tick": 8,
                        "loop_limit": 8,
                        "replay_sha256": "wrong",
                    },
                    path,
                )


if __name__ == "__main__":
    unittest.main()
