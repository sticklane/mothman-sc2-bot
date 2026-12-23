import json
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

from native_opening import sha256
from siege_drill import mine, run

HOME = [10.5, 20.5]
HALL = [1, False, "CommandCenter", *HOME, True, False, True]


def unit(tag, name, x, y, *, structure=False):
    return [tag, True, name, x, y, structure, False, True]


def weapon_unit(name, kind, target):
    return SimpleNamespace(
        name=name, unit_id=kind, weapons=[SimpleNamespace(type=target, range=5)]
    )


class SiegeDrill(unittest.TestCase):
    def setUp(self):
        self.arena = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.replay = self.arena / "test.SC2Replay"
        self.replay.write_bytes(b"source replay")
        self.map = self.arena / "test.SC2Map"
        self.map.write_bytes(b"source map")
        self.binary = self.arena / "siege"
        self.enterContext(patch("siege_drill.resolve_map", return_value=self.map))
        self.match = {
            "end_tick": 24,
            "replay_path": str(self.replay),
            "map": self.map.name,
            "replay_sha256": sha256(self.replay),
            "map_sha256": sha256(self.map),
            "player_id": 2,
            "race": "Terran",
            "opponent": "Protoss",
            "seed": 7,
            "caps": [540.0, 260.0, 900.0],
            "gas": True,
        }

    def test_mine_uses_exact_player_vision_and_spawns_each_ground_attacker_once(self):
        sc = SimpleNamespace(sc2api_pb2=SimpleNamespace(RequestData=dict))
        self.enterContext(patch.dict("sys.modules", {"s2clientprotocol": sc}))
        stalker = unit(2, "Stalker", 14.125, 21.5)
        zealot = unit(3, "Zealot", 11.5, 23.5)
        air_only = unit(4, "Phoenix", 10.5, 22.5)
        cannon = unit(5, "PhotonCannon", 10.5, 22.5, structure=True)
        samples = [
            {
                "tick": 4,
                "units": [
                    HALL,
                    stalker,
                    unit(3, "Zealot", 30.0, 30.0),
                    air_only,
                    cannon,
                ],
            },
            {"tick": 8, "units": [HALL, stalker, zealot]},
        ]
        rpc = Mock(
            return_value=SimpleNamespace(
                data=SimpleNamespace(
                    units=[
                        weapon_unit("Stalker", 74, 3),
                        weapon_unit("Zealot", 73, 1),
                        weapon_unit("Phoenix", 78, 2),
                        weapon_unit("PhotonCannon", 66, 3),
                    ]
                )
            )
        )
        with (
            patch("siege_drill.client") as client,
            patch("siege_drill.observe", return_value=samples) as observe,
        ):
            client.return_value.__enter__.return_value = rpc
            spec = mine(self.match, self.arena, 4, 12, 5.0)
        observe.assert_called_once_with(
            rpc,
            self.replay,
            b"source map",
            {"side": 2, "capture_forces": True},
            sample_ticks=range(4, 12, 4),
            exact=True,
        )
        rpc.assert_called_once_with(data={"unit_type_id": True})
        self.assertEqual(spec["source_replay"], self.match["replay_sha256"])
        self.assertEqual(spec["home"], HOME)
        self.assertEqual(
            spec["waves"],
            [
                {
                    "tick": 4,
                    "kind": 74,
                    "count": 1,
                    "dx": 3.62,
                    "dy": 1.0,
                    "ally": False,
                },
                {
                    "tick": 8,
                    "kind": 73,
                    "count": 1,
                    "dx": 1.0,
                    "dy": 3.0,
                    "ally": False,
                },
            ],
        )

    def test_run_forwards_shared_switches_and_keeps_the_shelter_arm_distinct(self):
        wave = {"tick": 4, "kind": 74, "count": 1, "dx": 3.0, "dy": -3.0, "ally": False}
        spec = dict(
            self.match,
            start=4,
            end=12,
            waves=[wave],
            home=HOME,
            source_replay=self.match["replay_sha256"],
        )
        for name, switches, expected_recall in (
            ("default", {}, False),
            ("targeting", {"steady": True, "reserve": True, "recall": True}, True),
            ("holding", {"reserve": True, "recall": True}, True),
            ("opponent", {"at_opponent": True}, False),
            (
                "selected",
                {
                    "recall": True,
                    "limit": 16,
                    "offset": -1.0,
                    "guards": [48, 2],
                    "race": "Protoss",
                },
                True,
            ),
        ):
            with self.subTest(name=name), patch("siege_drill.run_match") as run_match:

                def report(*args, **kwargs):
                    return {
                        "siege": {
                            "home": HOME,
                            "anchor": [80.5, 90.5] if kwargs["at_opponent"] else None,
                            "at_opponent": kwargs["at_opponent"],
                            "shelter": kwargs["shelter"],
                            "recall": kwargs.get("recall", False),
                        }
                    }

                run_match.side_effect = report
                out = self.arena / name
                run(spec, self.binary, self.arena, out, **switches)
                experiment = (
                    "steady"
                    if switches.get("steady")
                    else "reserve"
                    if switches.get("reserve")
                    else "shelter"
                )
                calls = {
                    call.kwargs[experiment]: call for call in run_match.call_args_list
                }
                self.assertEqual(run_match.call_count, 2)
                self.assertEqual(set(calls), {False, True})
                for flag, arm in ((False, "baseline"), (True, experiment)):
                    args, kwargs = calls[flag]
                    self.assertIs(
                        kwargs["reserve"], arm == "reserve" or name == "targeting"
                    )
                    self.assertIs(kwargs["steady"], arm == "steady")
                    self.assertIs(kwargs["shelter"], arm == "shelter")
                    self.assertIs(kwargs["at_opponent"], name == "opponent")
                    self.assertEqual(
                        args,
                        (
                            self.binary,
                            self.map,
                            switches.get("race", "Terran"),
                            7,
                            [540, 260, 900],
                            "Protoss",
                            1,
                            switches.get("limit", 12),
                        ),
                    )
                    self.assertTrue(kwargs["gas"])
                    self.assertEqual(kwargs["study_from"], 4)
                    self.assertIs(kwargs.get("recall", False), expected_recall)
                    self.assertEqual(kwargs["replay"], out / f"{arm}.SC2Replay")
                    expected_waves = [
                        dict(wave, dy=wave["dy"] + switches.get("offset", 0))
                    ]
                    if "guards" in switches:
                        expected_waves.insert(
                            0,
                            {
                                "tick": 4,
                                "kind": 48,
                                "count": 2,
                                "dx": 3.0,
                                "dy": -6.0,
                                "ally": True,
                            },
                        )
                    self.assertEqual(kwargs["waves"], expected_waves)
                    saved = json.loads((out / f"{arm}.json").read_text())
                    self.assertEqual(saved["source_replay"], spec["source_replay"])
                self.assertEqual(json.loads((out / "source.json").read_text()), spec)

    def test_run_requires_the_same_confirmed_opponent_anchor_in_both_arms(self):
        spec = dict(
            self.match,
            start=4,
            end=12,
            waves=[{"tick": 4, "kind": 74, "count": 1, "dx": 3.0, "dy": -3.0}],
            home=HOME,
            source_replay=self.match["replay_sha256"],
        )
        for name, expected, second in (
            ("missing", "missing opponent wave anchor", None),
            ("wrong", "opponent wave anchor differs", [81.5, 90.5]),
        ):
            with self.subTest(name=name), patch("siege_drill.run_match") as run_match:

                def report(*args, second_anchor=second, **kwargs):
                    anchor = second_anchor if kwargs["shelter"] else [80.5, 90.5]
                    return {
                        "siege": {"home": HOME, "at_opponent": True, "anchor": anchor}
                    }

                run_match.side_effect = report
                with self.assertRaisesRegex(ValueError, expected):
                    run(
                        spec,
                        self.binary,
                        self.arena,
                        self.arena / name,
                        at_opponent=True,
                    )
