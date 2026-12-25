import hashlib
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from mine_formations import export, formations, pack_games, reviewed_games


def game(positions, **overrides):
    return {
        "bases": {"1": ["T", 8, 6], "2": ["T", 100, 100]},
        "positions": positions,
        "buildings": [],
        "kills": [],
        "born": [[0, side, "SCV"] for side in (1, 2) for _ in range(12)],
        "build": 92174,
        "year": 2024,
        "patch": "5.0.13",
    } | overrides


class MineFormationsTest(unittest.TestCase):
    def test_enemy_filter_uses_local_opponent_and_keeps_other_units(self):
        sample = game(
            [
                [5760, 1, "Marine", 40, 20, 1],
                [5760, 1, "Reaper", 39, 20, 2],
                [5760, 2, "Hellion", 42, 20, 3],
                [5760, 2, "Reaper", 90, 30, 4],
            ]
        )
        with tempfile.TemporaryDirectory() as temp:
            folder = Path(temp)
            for name, count in [("Reaper", 0), ("Hellion", 1)]:
                result = export(
                    [("sample", sample)], folder, through_loop=6000, enemy_unit=name
                )
                self.assertEqual(result["exported"], count)
            (path,) = folder.glob("*.json")
            self.assertEqual(len(json.loads(path.read_bytes())["units"]), 3)

    def test_large_contacts_preserve_every_local_unit_and_do_not_change_small_rows(
        self,
    ):
        allies = [[5760, 2, "Marine", 48 + i, 27, 50 + i] for i in range(6)]
        foe = [5760, 1, "Hellion", 49, 28, 70]
        sample = game(allies + [foe])
        self.assertEqual(list(formations("review", sample)), [])
        ((tag, large),) = formations("review", sample, max_side=6)
        self.assertEqual(len(large["units"]), 7)
        self.assertEqual(
            large["contact"], {"source": "tracker", "radius": 11, "anchor": tag}
        )
        small = game(allies[:4] + [foe])
        self.assertEqual(
            list(formations("review", small, max_side=64)),
            list(formations("review", small)),
        )
        for limit in (0, 65):
            with self.assertRaises(ValueError):
                list(formations("review", sample, max_side=limit))

    def test_relative_owners_offsets_and_retained_support(self):
        sample = game(
            [
                [5760, 2, "Marine", 49, 27, 62],
                [5760, 2, "Marine", 48, 27, 64],
                [5760, 2, "Reaper", 41, 27, 59],
                [5760, 2, "Cyclone", 47, 28, 66],
                [5760, 1, "Reaper", 52, 22, 65],
                [5760, 1, "Hellion", 54, 29, 63],
                [5760, 2, "BeaconArmy", 49, 27, 2],
            ]
        )
        actual = list(formations("review", sample))
        self.assertEqual(
            actual,
            [
                (
                    62,
                    {
                        "key": "review",
                        "tick": 5760,
                        "side": 2,
                        "patch": "5.0.13",
                        "units": [
                            [1, 48, 0, 0],
                            [1, 49, -8, 0],
                            [1, 48, -1, 0],
                            [1, 692, -2, 1],
                            [2, 53, 5, 2],
                            [2, 49, 3, -5],
                        ],
                    },
                )
            ],
        )

    def test_multiple_separate_fights_in_one_sample_stay_separate(self):
        sample = game(
            [
                [480, 1, "Marine", 10, 10, 1],
                [480, 2, "Reaper", 15, 10, 2],
                [480, 1, "Marine", 50, 50, 3],
                [480, 2, "Reaper", 50, 56, 4],
                [720, 1, "Marine", 50, 50, 3],
                [720, 2, "Reaper", 50, 56, 4],
            ]
        )
        found = list(formations("review", sample, through_loop=480))
        self.assertEqual([tag for tag, _ in found], [1, 3])
        self.assertEqual(found[1][1]["units"], [[1, 48, 0, 0], [2, 49, 0, 6]])

    def test_does_not_fill_sparse_contact_or_use_nonshooting_support_alone(self):
        sample = game(
            [
                [240, 1, "Marine", 10, 10, 1],
                [240, 2, "Medivac", 11, 10, 2],
                [240, 2, "Reaper", 17, 10, 3],
                [480, 2, "Reaper", 11, 10, 3],
            ]
        )
        self.assertEqual(list(formations("review", sample)), [])

    def test_unsupported_worker_or_armed_building_rejects_local_sample(self):
        base = [[480, 1, "Marine", 10, 10, 1], [480, 2, "Reaper", 15, 10, 2]]
        worker = [480, 1, "SCV", 1, 10, 3]
        self.assertEqual(list(formations("review", game([*base, worker]))), [])
        self.assertEqual(
            len(list(formations("review", game([*base, [480, 1, "SCV", -2, 10, 3]])))),
            1,
        )
        bunker = [0, 1, "Bunker", 21, 10, 480, None, 4]
        self.assertEqual(list(formations("review", game(base, buildings=[bunker]))), [])
        bunker[6] = 480
        self.assertEqual(
            len(list(formations("review", game(base, buildings=[bunker])))), 1
        )

    def test_rejects_oversize_roster_instead_of_trimming_it(self):
        sample = game(
            [
                [480, 1, "Marine", 10, 10, 1],
                *[[480, 2, "Reaper", 14, 10 + y, y + 5] for y in range(6)],
            ]
        )
        self.assertEqual(list(formations("review", sample)), [])

    def test_worker_credited_casualty_establishes_unsampled_support(self):
        base = [[480, 1, "Marine", 10, 10, 1], [480, 2, "Reaper", 15, 10, 2]]
        kill = [600, 2, "Reaper", 15, 10, "SCV", False]
        self.assertEqual(list(formations("review", game(base, kills=[kill]))), [])
        kill[0] += 1
        self.assertEqual(len(list(formations("review", game(base, kills=[kill])))), 1)

    def test_review_filter_and_one_file_per_formation(self):
        fixture = game([[240, 1, "Marine", 0, 0, 1], [240, 2, "Reaper", 5, 0, 2]])
        key = "pro" + "a" * 64
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "players.json").write_text(
                json.dumps(
                    {
                        "rows": [
                            {"key": key, "match": "TvT"},
                            {"key": key, "match": "TvT"},
                            {"key": "pro" + "b" * 64, "match": "TvP"},
                        ]
                    }
                )
            )
            (root / f"{key}.js").write_text(f'storeGame("{key}",{json.dumps(fixture)})')
            output = root / "formations"
            counts = export(reviewed_games(root, "proa"), output, through_loop=240)
            self.assertEqual(counts, {"games": 1, "eligible_tvt": 1, "exported": 1})
            files = list(output.iterdir())
            self.assertEqual([file.name for file in files], [f"{key}-240-1-1.json"])
            self.assertEqual(
                set(json.loads(files[0].read_text())),
                {"key", "tick", "side", "patch", "units"},
            )
            self.assertEqual(
                export(
                    [(key, fixture | {"patch": "5.0.16"})], output, through_loop=240
                )["exported"],
                0,
            )

    def test_packs_deduplicate_replay_bytes(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "a.SC2Replay").write_bytes(b"replay fixture")
            (root / "b.SC2Replay").write_bytes(b"replay fixture")
            (root / "local-bot.SC2Replay").write_bytes(b"unreviewed fixture")
            key = "pro" + hashlib.sha256(b"replay fixture").hexdigest()
            (root / "players.json").write_text(
                json.dumps(
                    {
                        "rows": [
                            {"key": key, "match": "TvT"},
                            {
                                "key": hashlib.sha256(
                                    b"unreviewed fixture"
                                ).hexdigest(),
                                "match": "TvT",
                            },
                        ]
                    }
                )
            )
            with patch("mine_formations.parse", return_value=game([])) as parser:
                result = list(pack_games(root, "pro", review=root))
            self.assertEqual(len(result), 1)
            self.assertEqual(result[0][0], key)
            parser.assert_called_once_with(root / "a.SC2Replay")

    def test_cross_matchups_orient_to_the_requested_race_and_keep_support(self):
        fixture = game(
            [
                [480, 2, "Adept", 10, 10, 2],
                [480, 2, "WarpPrism", 8, 11, 3],
                [480, 1, "Roach", 13, 12, 1],
                [480, 1, "Queen", 14, 12, 4],
            ],
            bases={"1": ["Z", 100, 100], "2": ["P", 8, 6]},
        )
        ((tag, pvz),) = formations("review", fixture, matchup="PvZ")
        self.assertEqual(tag, 2)
        self.assertEqual(
            pvz,
            {
                "key": "review",
                "tick": 480,
                "side": 2,
                "patch": "5.0.13",
                "matchup": "PvZ",
                "units": [
                    [1, 311, 0, 0],
                    [1, 81, -2, 1],
                    [2, 110, 3, 2],
                    [2, 126, 4, 2],
                ],
            },
        )
        ((tag, zvp),) = formations("review", fixture, matchup="ZvP")
        self.assertEqual(tag, 1)
        self.assertEqual(zvp["matchup"], "ZvP")
        self.assertEqual(zvp["side"], 1)
        self.assertEqual(
            zvp["units"],
            [
                [1, 110, 0, 0],
                [1, 126, 1, 0],
                [2, 311, -3, -2],
                [2, 81, -5, -1],
            ],
        )

    def test_protoss_support_building_rejects_cross_matchup_formation(self):
        fixture = game(
            [[480, 1, "Stalker", 10, 10, 1], [480, 2, "Zergling", 14, 10, 2]],
            bases={"1": ["P", 8, 6], "2": ["Z", 80, 80]},
            buildings=[[0, 1, "ShieldBattery", 10, 14, 480, None, 3]],
        )
        self.assertEqual(list(formations("review", fixture, matchup="PvZ")), [])


if __name__ == "__main__":
    unittest.main()
