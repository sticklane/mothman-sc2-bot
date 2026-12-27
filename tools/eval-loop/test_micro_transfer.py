"""Check setup matching and evidence limits in captured real-SC2 comparisons."""

from copy import deepcopy
from unittest import TestCase

from micro_transfer import command_evidence, compare, first_difference, setup


def duel(guard=100, attacker=200, worker=300):
    main = {
        "xy": [0, 0],
        "workers": 1,
        "defenders": 1,
        "attackers": 1,
        "positions": [[74, 0, 0], [48, 1, 1]],
        "miners": [[84, 0, 1, 298, [0, 2]]],
        "dispatch": {"loop": 12, "orders": [[84, 0, 0, [0, 2]]]},
        "mining_line": {"all_mining": True},
    }
    own = [
        {"tag": guard, "type": "stalker", "x": 0, "y": 0, "hp": 80},
        {"tag": worker, "type": "probe", "x": 0, "y": 1, "hp": 20},
    ]
    other = [{"tag": attacker, "type": "marine", "x": 1, "y": 1, "hp": 45}]
    initial = {"loop": 16, "p2_loop": 16, "p2_source": "owner", "p1": own, "p2": other}
    return {
        "start_loop": 16,
        "end_loop": 24,
        "two_base_valid": True,
        "two_base": {
            site: {"release_facing": [0.2, 0.3, 0.4]} for site in ("main", "natural")
        },
        "two_base_setup": {"main": main, "natural": main | {"xy": [0, 40]}},
        "fight_snapshots": {"start": initial},
        "p1_command_log": [[16, 23, 1, [guard], attacker, False]],
    }


def evidence(duel):
    return setup({"map": "Map.SC2Map"}, duel)


def run(path, signature, sample, digest=None):
    orders, trace, unknown = command_evidence(sample)
    report = {
        "path": path,
        "scenario": "two-front",
        "seed": 5,
        "replay_sha256": digest or path,
        "replacement_cost_advantage": 5,
        "guard_orders": orders,
        "setup_exclusion": None,
    }
    return report, signature, (trace, unknown)


class MicroTransferTest(TestCase):
    def test_exact_setup_ignores_raw_tags_but_checks_orientation_and_location(self):
        source = duel()
        other = duel(1000, 2000, 3000)
        self.assertEqual(evidence(source), evidence(other))
        other["two_base"]["main"]["release_facing"][1] = 0.35
        self.assertNotEqual(evidence(source), evidence(other))
        other = duel()
        other["two_base_setup"]["natural"]["xy"] = [1, 40]
        self.assertNotEqual(evidence(source), evidence(other))

    def test_no_match_for_stale_post_release_or_unverifiable_duel(self):
        for reason in ("stale", "late", "missing_orientation"):
            with self.subTest(reason=reason):
                sample = duel()
                initial = sample["fight_snapshots"]["start"]
                if reason == "stale":
                    initial["p2_source"] = "stale"
                elif reason == "late":
                    initial["loop"] += 4
                else:
                    sample["two_base"]["main"].pop("release_facing")
                self.assertIsNone(evidence(sample)[0])

    def test_selected_guard_receipts_distinguish_target_attack_move_and_failure(self):
        sample = duel()
        sample["p1_command_log"] += [
            [16, 3674, 1, [100], [2, 2], False],
            [16, 23, 2, [100], 200, False],
            [20, 16, 1, [100], [3, 3], False],
            [20, 3687, 1, [100], [4, 4], False],
            [20, 16, 1, [300], [3, 3], False],
        ]
        orders, _, unknown = command_evidence(sample)
        self.assertEqual(
            orders["accepted_guard_commands"],
            {"target": 1, "attack": 1, "move": 1, "blink": 1},
        )
        self.assertEqual(orders["rejected_guard_commands"], {"target": 1})
        self.assertEqual(orders["guards_receiving_attack_order"], 1)
        self.assertEqual(sum(unknown.values()), 0)

    def test_first_order_change_normalizes_tags_and_surfaces_unknown_targets(self):
        a = duel()
        b = duel(101, 201, 301)
        self.assertIsNone(
            first_difference(command_evidence(a)[1:], command_evidence(b)[1:])
        )
        a["p1_command_log"] += [
            [16, 23, 1, [100], 800, False],
            [20, 16, 1, [100], [3, 3], False],
        ]
        b["p1_command_log"] += [[20, 23, 1, [101], [3, 3], False]]
        change = first_difference(command_evidence(a)[1:], command_evidence(b)[1:])
        self.assertEqual(change["loop"], 20)
        self.assertEqual(change["baseline"][0]["selected_tags"], [100])
        self.assertEqual(change["candidate"][0]["selected_tags"], [101])
        self.assertEqual(change["unresolved_commands_before_or_at_loop"], [1, 0])

    def test_compare_keeps_setup_mismatches_and_replays_out_of_deltas(self):
        sample = duel()
        signature, _ = evidence(sample)
        baseline = run("before", signature, sample, digest="same")
        candidate = run("copy", signature, sample, digest="same")
        results, unused = compare([baseline], [candidate])
        self.assertEqual((results[0]["status"], unused), ("same_replay", ["before"]))
        other = deepcopy(signature)
        other["lines"]["natural"]["release_facing"] = [0.4]
        results, unused = compare([baseline], [run("other", other, sample)])
        self.assertEqual(results[0]["status"], "unmatched_setup")
        self.assertEqual(
            results[0]["alternatives"][0]["differences"],
            ["lines.natural.release_facing"],
        )
        self.assertNotIn("replacement_cost_advantage_delta", results[0])
        results, unused = compare([baseline], [run("after", signature, sample)])
        self.assertEqual((results[0]["status"], unused), ("paired", []))
        self.assertIsNone(results[0]["first_detected_guard_order_change"])
