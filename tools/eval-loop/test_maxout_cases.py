import io
import json
import unittest
import zipfile
from collections import Counter
from pathlib import Path
from unittest.mock import patch

from maxout_cases import FIXED_RACES, RUST, cases


def archive(name, **overrides):
    race = {"Z": "Zerg", "T": "Terran", "P": "Protoss", "X": "Random"}[
        name[-2 if name.endswith("R") else -1]
    ]
    policy = {"gas": True, "expand": True}
    if name.endswith("R"):
        policy["rush_goal"] = True
    else:
        policy["wait_for_support"] = True
        if race != "Zerg":
            policy["support_tech"] = True
    manifest = {
        "race": race,
        "caps": {"apm": 540.0, "epm": 260.0, "burst_apm": 900.0},
        "policy": policy,
        **overrides,
    }
    payload = io.BytesIO()
    with zipfile.ZipFile(payload, "w") as package:
        package.writestr("native_manifest.json", json.dumps(manifest))
    return payload.getvalue()


class CasesTests(unittest.TestCase):
    @patch("maxout_cases.verify_archive")
    def test_ordered_matrix_preserves_policies_across_fixed_reveals(self, verify):
        verify.side_effect = lambda path, name: archive(name)
        folder = Path("/fixture/ladder")
        matrix = cases(folder)
        self.assertEqual(
            [call.args for call in verify.call_args_list],
            [(folder / f"{name}.zip", name) for name in RUST],
        )
        self.assertEqual(len(matrix), 36)
        self.assertEqual(len({cell["id"] for cell in matrix}), 36)
        self.assertEqual(
            Counter(cell["profile"] for cell in matrix),
            {"Z": 3, "T": 3, "P": 3, "X": 9, "ZR": 3, "TR": 3, "PR": 3, "XR": 9},
        )
        self.assertEqual(
            [cell["id"] for cell in matrix[:6]],
            ["Z-v-T", "Z-v-Z", "Z-v-P", "T-v-T", "T-v-Z", "T-v-P"],
        )
        for profile in ("X", "XR"):
            self.assertEqual(
                {
                    (cell["race"], cell["opponent"])
                    for cell in matrix
                    if cell["profile"] == profile
                },
                {(race, opponent) for race in FIXED_RACES for opponent in FIXED_RACES},
            )
        by_id = {cell["id"]: cell for cell in matrix}
        self.assertEqual(
            by_id["XR-T-v-Z"],
            {
                "id": "XR-T-v-Z",
                "profile": "XR",
                "race": "Terran",
                "opponent": "Zerg",
                "policy": {"gas": True, "expand": True, "rush_goal": True},
            },
        )
        self.assertTrue(by_id["X-Z-v-T"]["policy"]["support_tech"])
        self.assertNotIn("support_tech", by_id["Z-v-T"]["policy"])
        self.assertIsNot(by_id["X-Z-v-T"]["policy"], by_id["X-Z-v-Z"]["policy"])

    @patch("maxout_cases.verify_archive")
    def test_rejects_caps_incompatible_with_launcher(self, verify):
        verify.return_value = archive("Mothman-Z", caps={"apm": 120})
        with self.assertRaisesRegex(ValueError, "maxout caps"):
            cases(Path("/fixture/ladder"))

    @patch("maxout_cases.verify_archive")
    def test_rejects_opening_requiring_random_launch(self, verify):
        verify.return_value = archive(
            "Mothman-X", policy={"gas": True, "expand": True, "auto_opening": True}
        )
        with self.assertRaisesRegex(ValueError, "different race launch mode"):
            cases(Path("/fixture/ladder"))
