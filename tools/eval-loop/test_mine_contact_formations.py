"""Contact-preserving native fixture selection."""

import gzip
import json
import tempfile
import unittest
from collections import Counter
from pathlib import Path

from mine_contact_formations import Kind, candidates, frames, select

CATALOG = {
    "siegetanksieged": Kind(32, "SiegeTankSieged", True),
    "marine": Kind(48, "Marine", True),
    "medivac": Kind(54, "Medivac", False),
    "stalker": Kind(74, "Stalker", True),
}
OPTIONS = {
    "side": 2,
    "patch": "unknown",
    "matchup": "TvP",
    "source": Path("contacts.jsonl.gz"),
    "data": Path("data.pb"),
}


def unit(tag, name, x, y=0.0, order=0, target=0):
    return {
        "tag": tag,
        "type": name,
        "x": x,
        "y": y,
        "hp": 50,
        "order": order,
        "target": target,
    }


def row(ally, enemy, tick=150):
    return {
        "log": "/local/trial-vs-P.log",
        "validation": "complete",
        "open": {
            "ally": ally,
            "enemy": enemy,
            "frame": tick,
            "id": 3,
            "squad": "home-defense",
        },
    }


class ContactFormationTests(unittest.TestCase):
    def test_uses_engaged_ally_origin_and_preserves_fractional_visible_positions(self):
        contact = row(
            [
                unit(10, "siege-tank-sieged", 30.125, 4.25, 23, 40),
                unit(20, "marine", 31.25, 4.0),
                unit(21, "medivac", 29.0),
                unit(21, "medivac", 29.0),
                unit(25, "unknown", 29.0),
                unit(26, "marine", float("inf")),
            ],
            [unit(40, "stalker", 38.0, 4.25), unit(41, "stalker", 40.0, 4.25)],
        )
        [(_, fixture)] = list(candidates(contact, CATALOG, radius=8.0, **OPTIONS))
        self.assertEqual(fixture["side"], 2)
        self.assertEqual(
            fixture["units"],
            [
                [1, 32, 0.0, 0.0],
                [1, 48, 1.125, -0.25],
                [1, 54, -1.125, -4.25],
                [2, 74, 7.875, 0.0],
            ],
        )
        self.assertIn("[1, 32, 0.0, 0.0]", json.dumps(fixture["units"]))
        self.assertEqual(
            fixture["contact"]["dropped"],
            {
                "outside": [0, 1],
                "unsupported": {"1:unknown": 1},
                "duplicate_tags": 1,
                "invalid_rows": 1,
            },
        )

    def test_selects_multiple_sizes_stably_and_never_adds_out_of_circle_support(self):
        contact = row(
            [unit(1, "siege-tank-sieged", 4.0, order=388), unit(2, "medivac", -6.5)],
            [unit(3, "stalker", 12.0), unit(4, "stalker", 13.0)],
        )
        selected = select([contact], CATALOG, [8.0, 10.0], 2, **OPTIONS)
        self.assertEqual([f["contact"]["radius"] for f in selected], [8.0, 10.0])
        self.assertEqual(
            [Counter(u[0] for u in f["units"]) for f in selected],
            [{1: 1, 2: 1}, {1: 1, 2: 2}],
        )
        self.assertEqual(len({f["key"] for f in selected}), 2)
        self.assertEqual(
            selected, select([contact, contact], CATALOG, [8.0, 10.0], 2, **OPTIONS)
        )

    def test_requires_both_sides_and_rejects_a_side_over_the_native_limit(self):
        ally = [unit(1, "siege-tank-sieged", 0.0, order=23)]
        self.assertFalse(select([row(ally, [])], CATALOG, [8.0], 2, **OPTIONS))
        self.assertFalse(
            select(
                [row([unit(1, "marine", 0.0)], [unit(3, "stalker", 1.0)])],
                CATALOG,
                [8.0],
                2,
                **OPTIONS,
            )
        )
        enemy = [unit(tag, "stalker", 1.0) for tag in range(10, 74)]
        self.assertEqual(
            len(select([row(ally, enemy)], CATALOG, [8.0], 2, **OPTIONS)[0]["units"]),
            65,
        )
        self.assertFalse(
            select(
                [row(ally, [*enemy, unit(74, "stalker", 1.0)])],
                CATALOG,
                [8.0],
                2,
                **OPTIONS,
            )
        )

    def test_gzip_reader_filters_match_and_inclusive_clock_window(self):
        rows = [row([], [], tick) for tick in (149, 150, 151, 152)]
        rows.append(row([], [], 151) | {"log": "/different-game.log"})
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "contacts.jsonl.gz"
            with gzip.open(path, "wt", encoding="utf-8") as stream:
                stream.writelines(json.dumps(record) + "\n" for record in rows)
            self.assertEqual(
                [r["open"]["frame"] for r in frames(path, "trial", 150, 151)],
                [150, 151],
            )
