"""Check that isolated order trials cannot leak into routine runs."""

import json
import sqlite3
import tempfile
import unittest
from copy import deepcopy
from pathlib import Path
from unittest.mock import patch

import order_pairs
import pair
from test_order_score import sample


def report(arm, shift=0):
    row = sample(arm)
    trial = row["opening_trial"]
    trial["inputs"] = {"own": [], "visible": [], "selection": [0, 1]}
    trial["slots"] = [11, 12, 21, 22]
    for key in ("slots", "cohort", "observed"):
        trial[key] = [t + shift for t in trial[key]]
    for phase in ("start", "end"):
        for side in ("p1", "p2"):
            for unit in row["fight_snapshots"][phase][side]:
                unit["tag"] += shift
    return {"opponent_mode": "dummy", "scenarios": [row]}


class RotationTests(unittest.TestCase):
    def test_only_sampled_training_groups_and_reviewed_local_games(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            path = root / "play/decisions/decisions.sqlite"
            path.parent.mkdir(parents=True)
            db = sqlite3.connect(path)
            self.addCleanup(db.close)
            # No outcomes in this fixture. The source replay may have had
            # other units of a supported type outside the position sample.
            db.executescript("""
                create table games(sha,source,split,error);
                create table game_builds(sha,year,baseBuild);
                create table sides(sha,side,matchup,bot);
                create table cases(sha,side,seq,tick,x,y,role,context);
            """)

            def add(
                sha,
                source="pro",
                year=2025,
                split="train",
                enemy="Zergling",
                count=4,
                static=False,
                reverse=False,
                role="field",
                bot=1,
            ):
                db.execute("insert into games values(?,?,?,null)", (sha, source, split))
                db.execute("insert into game_builds values(?,?,75689)", (sha, year))
                db.execute(
                    "insert into sides values(?,1,?,?)",
                    (sha, "ZvP" if reverse else "PvZ", bot),
                )
                sample = [{"Stalker": count}, {enemy: 3}]
                if reverse:
                    sample.reverse()
                context = {
                    "sample": sample,
                    "static": ["Cannon"] if static else [],
                    "ours": list(sample[0]),
                    "theirs": list(sample[1]),
                }
                if not reverse:
                    context["ours"].append("Zealot")
                db.execute(
                    "insert into cases values(?,1,2,350,8,9,?,?)",
                    (sha, role, json.dumps(context)),
                )

            add("pro")
            add("old", year=2023)
            add("validation", split="validation")
            add("air", enemy="Mutalisk")
            add("caster", enemy="Queen")
            add("wrong", enemy="Marine")
            add("static", static=True)
            add("large", count=11)
            add("small", count=1)
            add("base", role="base")
            add("reverse", year=2026, count=8, reverse=True)
            for game in ("local", "reserved", "unchecked", "enemy"):
                add(game, "loop", bot=int(game != "enemy"))
            db.commit()
            local = [
                {"sha": game, "held_out": game == "reserved"}
                for game in ("local", "reserved", "enemy")
            ]
            with patch.object(order_pairs.owm_dataset, "examples", return_value=local):
                rows = {r["sha"]: r for r in order_pairs.field_cases(root)}
            self.assertEqual(set(rows), {"local", "pro", "reverse"})
            for key in ("family", "family_fold"):
                self.assertEqual(rows["pro"][key], rows["reverse"][key])
            self.assertNotEqual(rows["pro"]["id"], rows["reverse"]["id"])
            spec = order_pairs.synthetic(rows["pro"])
            self.assertEqual(spec["p1_units"], [["stalker", 4, -4.5, 0]])
            self.assertEqual(spec["p2_units"], [["zergling", 3, 3.5, 0]])
            self.assertEqual(spec["p1_upgrades"], [])
            self.assertEqual(spec["terrain"], "open")

    def test_history_counts_plans_without_results_and_preserves_controls(self):
        pool = []
        for race in "PTZ":
            for source in ("pro", "loop"):
                for j in range(3):
                    key = f"{source}{race}{j}"
                    pool.append(
                        {
                            "source": source,
                            "sha": key,
                            "id": key,
                            "family": key,
                            "family_fold": j,
                            "matchup": race + "v" + "PTZ"[j],
                            "sample": [{}, {}],
                            "side": 1,
                            "seq": 0,
                            "year": 2024 + j,
                        }
                    )
        self.assertEqual(
            order_pairs.rotate(pool, [], 7), order_pairs.rotate(pool[::-1], [], 7)
        )
        one_per_slot = pool[::3]
        previous = dict(one_per_slot[0], family_fold=4)
        self.assertEqual(order_pairs.rotate(one_per_slot, [previous], 7), [])
        with (
            tempfile.TemporaryDirectory() as tmp,
            patch.object(order_pairs, "field_cases", return_value=pool),
        ):
            root = Path(tmp)
            snap = root / "snapshot"

            def launch(n):
                folder = root / "order-trials" / str(n)
                folder.mkdir(parents=True)
                catalog, ids = order_pairs.plan_batch(
                    snap, folder, 7, ["attack", "retreat"]
                )
                if n == 0 or n == 3:
                    self.assertEqual(ids, list(order_pairs.PILOT))
                    self.assertEqual(catalog, snap / "tools/arena-scenarios.json")
                    return
                rows = order_pairs.read(folder / "plan.json")["cases"]
                self.assertEqual(catalog.parent, folder)
                self.assertEqual(
                    [r["id"] for r in order_pairs.read(catalog)["scenarios"]], ids
                )
                self.assertEqual(len(set(ids)), 6)
                self.assertEqual(len({r["matchup"] for r in rows}), 6)
                self.assertEqual(len({(r["source"], r["matchup"][0]) for r in rows}), 6)
                return {r["sha"] for r in rows}

            launch(0)
            first = launch(1)
            self.assertTrue(all(not game.endswith("0") for game in first))
            self.assertFalse(first & launch(2))
            pool.clear()
            launch(3)


class OrderPairTests(unittest.TestCase):
    def test_ids_may_change_across_clients_but_stay_fixed_after_spawn(self):
        reports = {"attack": report("attack"), "retreat": report("retreat", 100)}
        prior = deepcopy(reports)
        result = order_pairs.analyze(reports, ["opening", "missing"])
        self.assertEqual(reports, prior)
        self.assertEqual(result["executed_both"], 1)
        self.assertEqual(list(result["excluded"]), ["missing"])
        row = reports["attack"]["scenarios"][0]
        row["fight_snapshots"]["end"]["p1"][0]["tag"] = 42
        self.assertFalse(order_pairs.analyze(reports, ["opening"])["pairs"])

    def test_trial_omissions_and_duplicate_tags(self):
        for changes in (
            {"skipped": "blocked"},
            {"slots": [11, 11, 21, 22]},
            {"slots": [21, 12, 11, 22]},
            {"slots": [11, 12]},
        ):
            reports = {"attack": report("attack"), "retreat": report("retreat")}
            reports["attack"]["scenarios"][0]["opening_trial"].update(changes)
            self.assertIn(
                "opening", order_pairs.analyze(reports, ["opening"])["excluded"]
            )

    def test_assigned_policies_keep_skips_and_different_facing(self):
        reports = {arm: report(arm) for arm in ("attack", "retreat")}
        row = reports["retreat"]["scenarios"][0]
        row["winner"] = "MicroDummy"
        row["opening_trial"].update(
            start_sha256="b" * 64, observed=[], translated=[11, 12]
        )
        result = order_pairs.analyze(reports, ["opening"])
        self.assertFalse(result["pairs"])
        assigned = result["assigned"]
        self.assertEqual(assigned["mean_delta"], 1)
        self.assertTrue(assigned["rows"][0]["retreat"]["active_group"])
        self.assertEqual(assigned["rows"][0]["retreat"]["exchange"]["loops"], 180)
        self.assertEqual(assigned["both_active"], 1)
        row["fight_snapshots"]["flags"] = ["p2_stale"]
        assigned = order_pairs.analyze(reports, ["opening"])["assigned"]
        self.assertIn("exchange_missing", assigned["rows"][0]["retreat"])
        self.assertEqual(assigned["mean_delta"], 1)
        row["opening_trial"] = {"arm": "retreat", "skipped": "existing own orders"}
        assigned = order_pairs.analyze(reports, ["opening"])["assigned"]
        self.assertEqual(assigned["mean_delta"], 1)
        self.assertNotIn("accepted", assigned["rows"][0]["retreat"])
        row["duel_seed"] += 1
        assigned = order_pairs.analyze(reports, ["opening"])["assigned"]
        self.assertIsNone(assigned["mean_delta"])
        self.assertIn("opening", assigned["missing"])

    def test_only_finished_tactics_batches_run_followup(self):
        with (
            tempfile.TemporaryDirectory() as tmp,
            patch.object(pair, "HOME", Path(tmp)),
            patch.object(pair, "arena_pair"),
            patch.object(order_pairs, "run") as follow,
        ):
            out = Path(tmp) / "runtime/runs/17-drill"
            args = ([("candidate", Path("frozen"))], out, 17, None)
            pair.arena_job("attack", *args)
            pair.arena_job("drill", *args, dry=True)
            follow.assert_not_called()
            pair.arena_job("target", *args)
            self.assertEqual(follow.call_args.kwargs["lane"], "target")
            pair.arena_job("drill", *args)
            self.assertEqual(
                follow.call_args.args[2], out.parents[1] / "order-trials/17-drill"
            )

    def test_frozen_inputs_launch_paired_and_reverse_order(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            identity = {"tools/opening_trial.py": "hash"}
            snap = root / ("candidate-" + order_pairs.digest(identity)[:20])
            (snap / "tools").mkdir(parents=True)
            (snap / "tools/opening_trial.py").touch()
            (snap / "identity.json").write_text(json.dumps(identity))

            def launch(snapshot, output, arena, manifest, selected, data, reference):
                output.mkdir()
                path = output / "arena.json"
                path.write_text(json.dumps(report(manifest["opening_trial"])))
                manifest["report_sha256"] = order_pairs.sha(path)
                return 0

            with (
                patch.object(order_pairs, "index", return_value=identity),
                patch.object(
                    order_pairs.drill_worker,
                    "prepare",
                    return_value=({}, {"opening": {}}, b""),
                ),
                patch.object(
                    order_pairs.drill_worker, "run", side_effect=launch
                ) as run,
                patch.object(order_pairs, "PILOT", ("opening",)),
            ):
                for n in (0, 1):
                    with patch.object(order_pairs.secrets, "randbelow", return_value=n):
                        result = order_pairs.run(snap, root, root / str(n), n, 3)
                    first, second = [c.args for c in run.call_args_list[-2:]]
                    self.assertEqual(first[0], second[0])
                    self.assertIsNone(first[-1])
                    self.assertEqual(second[-1], first[1] / "arena.json")
                    self.assertEqual(first[3]["duel_seed"], second[3]["duel_seed"])
                    self.assertEqual(
                        first[3]["opening_trial"], ("attack", "retreat")[n]
                    )
                    self.assertEqual(result["executed_both"], 1)
                identity["tools/opening_trial.py"] = "changed"
                with self.assertRaisesRegex(ValueError, "snapshot changed"):
                    order_pairs.run(snap, root, root / "drift", 2, 2)
