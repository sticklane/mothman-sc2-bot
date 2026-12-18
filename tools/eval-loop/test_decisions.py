import json
import os
import tempfile
import unittest
from pathlib import Path

import decision_mining as mining
import replay_archive
from decision_pairs import References, compare, contact_history, distance, grade
from decision_review import (
    CATALOG,
    attribution,
    costly_wins,
    coverage,
    drill_ids,
    expansion_delays,
    practice,
    pressure_groups,
    raid_attribution,
    raid_credit,
    supports_defense,
    ungraded_losses,
)
from decision_risk import (
    FEATURES,
    examples,
    exposure_key,
    features,
    learning_curve,
    predict,
)
from play_review import encode
from situations import WINDOW


def game():
    return {
        "end": 9 * WINDOW,
        "names": ["Mothman-X", "Other"],
        "result": [1, 2],
        "speed": 4,
        "map": "Map",
        "build": 75689,
        "bases": {"1": ["P", 20, 20], "2": ["Z", 110, 110]},
        "buildings": [
            [0, 1, "Nexus", 20, 20, 0, None, 1],
            [750, 1, "Nexus", 52, 20, 1800, None, 2],
            [0, 2, "Hatchery", 110, 110, 0, None, 3],
            [490, 2, "SpawningPool", 112, 110, 1600, None, 4],
            [950, 1, "Pylon", 23, 20, 1400, None, 5],
            [1400, 1, "Gateway", 23, 24, 1700, None, 6],
        ],
        "positions": [
            [1200, 2, "Zergling", 22, 21, 11],
            [1200, 2, "Zergling", 22, 21, 11],
            [1250, 2, "Zergling", 53, 21, 12],
            [1400, 1, "Zealot", 111, 109, 15],
        ],
        "kills": [
            [1200, 1, "Probe", 22, 21, "Zergling", False],
            [1350, 1, "Probe", 52, 22, "Zergling", False],
            [1450, 1, "Probe", 22, 21, "Zergling", False],
        ],
        "born": [
            [0, s, worker, 20, 20, i + 100 * s]
            for s, worker in [(1, "Probe"), (2, "Drone")]
            for i in range(12)
        ]
        + [[1350, 1, "Probe", 20, 20, 15]],
    }


def records(g):
    return {t: (ctx, y) for s, t, _, _, ctx, y in mining.extract(g) if s == 1}


class CompletedReviews(unittest.TestCase):
    def setUp(self):
        from unittest.mock import patch

        import play_library

        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.out = Path(temp.name) / "eval-loop/runtime/play"
        self.runs = self.out.parent / "runs"
        self.out.mkdir(parents=True)
        (self.out / "decisions").mkdir()
        (self.out / "decisions/practice.json").write_text("{}")
        self.refresh = lambda: play_library.review_completed(self.out)
        for module in (
            "play_library.scan", "play_library.run", "play_library.publish",
            "play_library.refresh_dashboard", "decision_review.refresh_locked",
            "performance.publish", "run_clips.prepare",
        ):
            mock = patch(module)
            setattr(self, module.split(".")[-1], mock.start())
            self.addCleanup(mock.stop)

    def batch(self, name):
        folder = self.runs / name
        folder.mkdir(parents=True, exist_ok=True)
        (folder / "comparison.json").write_text("{}")
        return folder

    def test_only_finished_matches_and_drills_are_reviewed(self):
        old = self.batch("1-confirm")
        self.batch("2-macro")
        self.batch("3-histogram")
        drill = self.batch("4-target")
        (self.runs / "5-external").mkdir()
        self.refresh()
        roots = self.scan.call_args.kwargs["roots"]
        self.assertEqual(roots[1:], [old, drill])
        self.refresh()
        self.assertEqual(self.scan.call_count, 1)
        self.batch("5-external")
        self.refresh()
        self.assertEqual(self.scan.call_count, 2)
        self.assertEqual(self.refresh_locked.call_count, 2)

    def test_trial_review_uses_both_completed_arms_and_skips_packaged_replays(self):
        runs = self.out.parent / "release/trials/runs"
        done = runs / "1-screen"
        done.mkdir(parents=True)
        (done / "comparison.json").write_text("{}")
        (runs / "2-external").mkdir()
        self.refresh()
        self.assertEqual(
            self.scan.call_args.kwargs["roots"][1:],
            [done / arm / "arena/runs/ladder/replays" for arm in ("baseline", "candidate")],
        )

    def test_arena_replays_trigger_review_without_a_local_batch(self):
        root = self.out.parents[2]
        arena = root / "replay-review-sample"
        earlier = root / "replay-review-sample-second"
        for folder in (arena, earlier):
            folder.mkdir()
        (arena / "coverage.json").write_text("{}")
        self.refresh()
        self.scan.assert_not_called()
        game = earlier / "12.SC2Replay"
        game.write_bytes(b"first")
        self.refresh()
        self.scan.assert_called_once()
        self.assertIn(earlier, self.scan.call_args.kwargs["roots"])
        (arena / "coverage.json").write_text('{"active":12}')
        self.refresh()
        self.assertEqual(self.scan.call_count, 1)
        (arena / "13.SC2Replay").write_bytes(b"new")
        self.refresh()
        self.assertIn(arena, self.scan.call_args.kwargs["roots"])
        stamp = game.stat().st_mtime_ns
        game.write_bytes(b"replaced")
        os.utime(game, ns=(stamp, stamp + 1_000_000_000))
        self.refresh()
        self.assertEqual(self.scan.call_count, 3)
        self.assertEqual(self.refresh_locked.call_count, 3)

    def test_busy_watcher_and_interrupted_refresh_do_not_advance_checkpoint(self):
        import fcntl

        self.batch("1-drill")
        decisions = self.out / "decisions"

        for path in (self.out / "watch.lock", decisions / "sync.lock"):
            with path.open("a") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                self.refresh()
        self.scan.assert_not_called()
        self.refresh_locked.side_effect = RuntimeError("interrupted")
        with self.assertRaises(RuntimeError):
            self.refresh()
        self.assertFalse((self.out / "completed-inputs.json").exists())
        self.refresh_locked.side_effect = None
        self.refresh()
        self.assertEqual(self.scan.call_count, 2)


class Decisions(unittest.TestCase):
    def test_offline_exposure_and_held_out_error(self):
        group = ("PvZ", "Zergling")
        key = exposure_key(group, [0.2, 1, 0])
        self.assertEqual(key, exposure_key(group, [0.3, 1, 0]))
        self.assertNotEqual(key, exposure_key(group, [0.4, 1, 0]))
        self.assertNotEqual(key, exposure_key(("PvZ", "Roach"), [0.2, 1, 0]))
        other = exposure_key(group, [0.2, 1, 1])
        training = {key: {"a"}, other: {"a", "b"}}
        held = [("loop", "c", k) for k in (key, key, other, "unseen")]
        rows = learning_curve(training, held, [0, 1, 0, 0], [0.5] * 4, [0, 0, 0.5, 0])
        self.assertEqual([r["games_seen"] for r in rows], ["0", "1", "2+"])
        self.assertEqual([r["final"] for r in rows], [0, 0.5, 0.25])
        self.assertEqual(rows[1]["first"], 0.25)
        self.assertEqual((rows[1]["windows"], rows[1]["games"]), (2, 1))
        self.assertNotIn("unseen", training)

    def test_follow_up_kills_are_local_directional_and_outcome_only(self):
        g = game()
        before, _ = records(g)[1200]
        g["kills"].extend(
            [
                [1240, 1, "Probe", 22, 20, "SiegeTankSieged", False],
                [1250, 2, "Drone", 22, 20, "Zealot", False],
                [1260, 1, "Probe", 22, 20, "", False],
                [1270, 1, "Zealot", 22, 20, "Marine", False],
                [1200 + WINDOW, 1, "Probe", 22, 20, "Marine", False],
            ]
        )
        cases = [r for r in mining.extract(g) if r[1] == 1200]
        self.assertEqual(cases[0][4], before)
        hits = [
            [[40, "SiegeTankSieged"], [60, "Unknown"], [250, "Zergling"]],
            [[50, "Zealot"]],
        ]
        self.assertEqual(cases[0][5]["workerHits"], hits)
        self.assertEqual(cases[1][5]["workerHits"], hits[::-1])
        self.assertEqual(cases[0][5]["worker"], [3, 1])
        self.assertEqual(records(g)[1250][1]["workerHits"], [[[100, "Zergling"]], []])

    def test_specific_drill_requires_a_majority_above_the_pro_median(self):
        y = {
            "worker": [3, 0],
            "workerHits": [
                [[1, "SiegeTankSieged"], [2, "SiegeTank"], [3, "Unknown"]],
                [],
            ],
        }
        self.assertTrue(supports_defense(y, "SiegeTank", 1.5))
        self.assertFalse(supports_defense(y, "SiegeTank", 2))
        self.assertFalse(supports_defense(y, "Marine", 0))
        self.assertFalse(supports_defense({"worker": [1, 0]}, "Marine", 0))
        y["worker"][0] = 4
        y["workerHits"][0].append([4, "Marine"])
        self.assertFalse(supports_defense(y, "SiegeTank", 0))

    def test_raid_votes_use_opponent_workers_and_conservative_kill_credit(self):
        def raid(*killers):
            return {
                "worker": [2, len(killers)],
                "workerHits": [
                    [[1, "Zergling"], [2, "Zergling"]],
                    [[i, k] for i, k in enumerate(killers)],
                ],
            }

        peers = [
            ("a", raid("ZerglingBurrowed", "Zergling", "Roach")),
            ("b", raid("Zergling", "Zergling", "Unknown")),
            ("c", raid("Roach", "Roach", "Roach")),
        ]
        credit = raid_credit(raid("Roach", "Unknown"), "Zergling", peers)
        self.assertEqual((credit["credited"], credit["unknown"]), (0, 1))
        self.assertEqual(credit["proCredit"], 2)
        self.assertTrue(credit["supported"])
        for actual in (raid("Zergling", "Unknown"), {"worker": [0, 2]}):
            self.assertFalse(raid_credit(actual, "Zergling", peers)["supported"])
        self.assertFalse(raid_credit(raid(), "Zergling", peers[:2])["supported"])
        self.assertFalse(raid_credit(raid(), "Medivac", peers)["supported"])
        peers[1] = ("b", raid("Unknown", "Roach"))
        self.assertEqual(raid_credit(raid(), "Zergling", peers)["proCredit"], 0)

    def test_recent_sample_is_local_deduplicated_and_never_looks_ahead(self):
        g = game()
        # A death between position updates must retain the previous force.
        g["positions"] = [
            [1000, 2, "Zergling", 21, 21, 11],
            [1000, 2, "Zergling", 21, 21, 11],
            [1000, 2, "Zergling", 21, 21, 12],
            [1000, 2, "Roach", 21, 21, 13],
            [1000, 2, "Overlord", 21, 21, 14],
            [1000, 2, "Drone", 21, 21, 15],
            [1000, 1, "Zealot", 21, 21, 16],
            [1200 - mining.POSITION_INTERVAL, 2, "Mutalisk", 21, 21, 17],
            [1199, 2, "Zergling", 90, 90, 12],
            [1201, 2, "Roach", 21, 21, 18],
        ]
        scene = {
            "t": 1200,
            "x": 20,
            "y": 20,
            "base": g["buildings"][0],
            "events": g["kills"][:1],
        }
        defense, raid = list(mining.contacts(g, scene))
        a, b = defense[4], raid[4]
        self.assertEqual(a["sample"], [{"Zealot": 1}, {"Zergling": 1, "Roach": 1}])
        self.assertEqual(b["sample"], a["sample"][::-1])
        self.assertEqual((a["threat"], a["tags"]), ("Zergling", 0))
        g["positions"].append([1201, 2, "Zergling", 90, 90, 11])
        self.assertEqual(next(mining.contacts(g, scene))[4], a)

    def test_attack_size_and_activity_precede_reference_limit(self):
        c, y = records(game())[1200]

        def row(key, count, parallel=True):
            ctx = dict(
                c,
                sample=[{}, {"Zergling": count}] if count else [{}, {}],
                parallel=[0, 0, int(parallel)],
            )
            return {
                "sha": key,
                "tick": 1200,
                "side": 1,
                "seq": 1,
                "matchup": "PvZ",
                "context": encode(ctx),
                "outcome": encode(y),
                "year": 2025,
                "baseBuild": 75689,
            }

        refs = [row(k, 1) for k in range(8)] + [row(k, 24, False) for k in range(8, 18)]
        refs.extend(row(k, 12) for k in range(18, 21))
        refs.append(row(21, 49))
        pool = References(refs)
        self.assertEqual(pool.choose(row(22, 0)), [])
        choices = pool.choose(row(22, 24))
        self.assertEqual([v[1] for v in choices[:3]], [18, 19, 20])
        self.assertTrue(all(8 <= v[1] <= 20 for v in choices))
        for role, sample in [
            ("defend", [{}, {"Marine": 24}]),
            ("raid", [{}, {"Zergling": 24}]),
        ]:
            self.assertIsNone(distance(dict(c, role=role, sample=sample), c))

    def test_local_guards_and_support_match_before_reference_limit(self):
        c, y = records(game())[1200]
        ling = {"Zergling": 15}
        push = {**ling, "Roach": 3, "Hydralisk": 2}
        guard = {"Marine": 3}
        for role in ("raid", "defend"):

            def row(sha, wave=push, guards=guard, role=role, **changes):
                sample = [wave, guards] if role == "raid" else [guards, wave]
                ctx = dict(c, role=role, sample=sample, static=["Bunker"], **changes)
                return {
                    "sha": sha,
                    "tick": 1200,
                    "side": 1,
                    "seq": 1,
                    "matchup": "ZvT",
                    "context": encode(ctx),
                    "outcome": encode(y),
                    "year": 2026,
                    "baseBuild": 75689,
                }

            bad = [row(i, ling) for i in range(10)]
            bad.extend(
                [
                    row(10, guards={}),
                    row(11, guards={"Marine": 7}),
                    row(12, guards={"Hellion": 3}),
                    row(13, {**ling, "Baneling": 3}),
                    row(14, recentContact=720),
                ]
            )
            empty = row(15)
            empty["context"] = encode(dict(json.loads(empty["context"]), static=[]))
            good = row(16, {**ling, "Hydralisk": 2}, {"Marine": 6})
            refs = References([*bad, empty, good])
            self.assertEqual([v[1] for v in refs.choose(row(17))], [16])
            self.assertEqual(
                [v[1] for v in refs.choose(row(18, recentContact=900))], [14]
            )
            good["outcome"] = encode({"worker": [12, 12]})
            self.assertEqual(
                [v[1] for v in References([*bad, good]).choose(row(19))], [16]
            )

    def test_recent_contact_is_local_to_a_replay_side_and_base(self):
        def row(t, **changes):
            return dict(
                {
                    "sha": "one",
                    "tick": t,
                    "side": 1,
                    "role": "raid",
                    "x": 11,
                    "y": 21,
                    "threat": "Zergling",
                    "context": "{}",
                },
                **changes,
            )

        rows = [
            row(0),
            row(680, x=12),
            row(700, side=2),
            row(710, role="defend"),
            row(720, threat="Overlord"),
            row(912),
            row(1825),
            row(2000, sha="two"),
        ]

        def elapsed(rows):
            return [
                json.loads(r["context"]).get("recentContact")
                for r in contact_history(rows)
            ]

        self.assertEqual(elapsed(rows), [None] * 5 + [912, None, None])
        self.assertEqual(elapsed(rows[:6]), elapsed(rows)[:6])

    def test_wins_include_ungraded_and_parallel_losses_without_practice_votes(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            db = mining.connect(folder)
            self.addCleanup(db.close)
            db.execute("create table pairs(sha,side,seq,n,gap,refs)")
            for key in ("win", "loss", "mirror", "short", "excluded"):
                split = "exclude" if key == "excluded" else "validation"
                db.execute(
                    "insert into games values(?,'','loop',?,0,'',5000,'')", (key, split)
                )
                db.execute(
                    "insert into sides values(?,1,'','TvZ',?,1)",
                    (key, 2 if key == "loss" else 1),
                )
                for seq, lost in enumerate((4, 5, 6)):
                    db.execute(
                        "insert into cases values(?,1,?,1800,0,0,'defend','Zergling',?,?,?)",
                        (
                            key,
                            seq,
                            key != "short",
                            encode({"parallel": [0, 1, 0]}),
                            encode(
                                {
                                    "worker": [lost, 0],
                                    "workerHits": [[[1, "Roach"]] * 4, []],
                                }
                            ),
                        ),
                    )
            db.execute("insert into sides values('mirror',2,'','ZvT',2,1)")
            db.execute("insert into pairs values('win',1,1,3,2,'[]')")
            cases = list(costly_wins(db))
            self.assertEqual(
                [x["decision"] for x in cases], [["win", 1, 2], ["win", 1, 1]]
            )
            self.assertEqual([x["median"] for x in cases], [None, 3])
            self.assertEqual(cases[0]["killers"], [("Roach", 4), ("Unknown", 2)])
            self.assertEqual(cases[0]["parallel"], ["raid"])
            self.assertFalse(practice(db, folder, CATALOG))

    def test_pressure_group_regrades_each_side_once_per_training_game(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            db = mining.connect(folder)
            self.addCleanup(db.close)
            db.execute("create table pairs(sha,side,seq,n,gap,refs)")
            refs = [[name, 1, 6000, 1] for name in "aabcdev"]
            for name in "abcdev12345":
                bot = name.isdigit()
                source = "loop" if bot else "pro"
                split = "validation" if name == "v" else "train"
                db.execute(
                    "insert into games values(?,'',?,?,0,'',9000,'')",
                    (name, source, split),
                )
                db.execute(
                    "insert into game_builds values(?,1,?)",
                    (name, 2025 if name == "a" else 2024),
                )
                db.execute(
                    "insert into sides values(?,1,'','TvZ',?,?)",
                    (name, 1 if name == "2" else 2, bot),
                )
                ctx = encode({"parallel": [0, int(name == "d"), 1 if bot else 2]})
                damage = 1 if name in "abc5" else 3 if bot else 8
                for seq in (1, 2):
                    db.execute(
                        "insert into cases values(?,1,?,6000,0,0,'defend','Zergling',?,?,?)",
                        (
                            name,
                            seq,
                            name != "e",
                            ctx,
                            encode(
                                {
                                    "worker": [damage, max(0, 4 - damage)],
                                    "workerHits": [[[10, "Zergling"]] * damage, []],
                                }
                            ),
                        ),
                    )
                    if bot:
                        db.execute(
                            "insert into pairs values(?,1,?,7,0,?)",
                            (name, seq, encode(refs)),
                        )
            db.execute("insert into sides values('4',2,'','ZvT',2,1)")
            practice(db, folder, CATALOG)
            picks = json.loads((folder / "practice.json").read_text())
            self.assertEqual(list(picks), ["sc2-def-rd13-tvz-speedling-runby-defense"])
            issue = next(iter(picks.values()))
            self.assertEqual(issue["eligible"], 4)
            self.assertEqual(
                (issue["games"], issue["wins"], issue["parallel"]), (3, 1, ["field"])
            )
            self.assertEqual(issue["evidence"], {"games": 3, "recent": 1})
            self.assertEqual(issue["examples"][0]["decision"], ["2", 1, 1])
            self.assertEqual(issue["refs"], [refs[0], refs[2], refs[3]])
            db.execute("savepoint change_source")
            db.execute(
                "update pairs set gap=2,refs=? where sha in ('1','2','3')",
                (encode(issue["refs"]),),
            )
            self.assertTrue(practice(db, folder, CATALOG))
            db.execute("""update cases set outcome=replace(outcome,'Zergling','Roach')
                where sha='2'""")
            self.assertFalse(practice(db, folder, CATALOG))
            self.assertFalse(json.loads((folder / "practice.json").read_text()))
            self.assertFalse(pressure_groups(db, {}))
            summary = attribution(db)["train"]
            self.assertEqual((summary["total"], summary["none"]), (6, 2))
            self.assertEqual(
                summary["withheld"][0], ["2", 1, 1, "Zergling", 0, 3, True]
            )
            db.execute("rollback to change_source")
            db.execute("update cases set role='raid',threat='Marauder'")
            # Team kills alone are insufficient for a Marauder drill.
            db.execute("update pairs set gap=2 where sha in ('1','2','3')")
            self.assertFalse(pressure_groups(db, {}))
            self.assertFalse(practice(db, folder, CATALOG))
            self.assertFalse(any(r["supported"] for r in raid_attribution(db)["train"]))
            db.execute(
                "update cases set outcome=? where sha in ('a','b','c')",
                (
                    encode(
                        {"worker": [1, 3], "workerHits": [[], [[10, "Marauder"]] * 3]}
                    ),
                ),
            )
            raid = pressure_groups(db, {})[0]["examples"][0]
            self.assertEqual(
                (raid["credited"], raid["unknown"], raid["proCredit"]), (0, 1, 3)
            )
            queue = practice(db, folder, CATALOG)
            self.assertEqual((queue[0]["games"], queue[0]["wins"]), (3, 1))
            audit = raid_attribution(db)["train"]
            self.assertEqual(len(audit), 8)
            self.assertEqual(sum(r["shortfall"] for r in audit), 6)
            db.execute("savepoint mixed_attack")
            db.execute(
                "update cases set outcome=replace(outcome,'Marauder','Marine') where sha in ('a','b')"
            )
            self.assertFalse(pressure_groups(db, {}))
            self.assertFalse(practice(db, folder, CATALOG))
            db.execute("rollback to mixed_attack")
            self.assertEqual((raid["actual"], raid["median"]), (1, 3))
            db.execute("update games set split='validation' where sha='2'")
            self.assertFalse(pressure_groups(db, {}))
            db.execute("update games set split='train' where sha='2'")
            db.execute("update cases set complete=0 where sha='b'")
            self.assertFalse(pressure_groups(db, {}))

    def test_route_only_compatible_drills(self):
        catalog = {s["id"]: s for s in json.loads(CATALOG.read_text())["scenarios"]}

        def routes(role, threat, phase):
            return list(drill_ids(catalog, "TvZ", role, threat, phase))

        self.assertEqual(
            routes("defend", "Zergling", "opening"),
            ["sc2-real-t06-early-12pool-marines-reaper-vs-lings"],
        )
        self.assertFalse(routes("defend", "Marauder", "later"))
        self.assertEqual(
            routes("raid", "Marauder", "later"),
            ["sc2-runby-ro27-tvz-marauder-drone-raid"],
        )

    def test_lone_oracle_replays_route_to_unguarded_probe_defense(self):
        catalog = {s["id"]: s for s in json.loads(CATALOG.read_text())["scenarios"]}
        (name,) = drill_ids(catalog, "PvP", "defend", "Oracle", "later")
        drill = catalog[name]
        self.assertEqual(drill["scoring_mode"], "mineral-defense")
        self.assertEqual([u[:2] for u in drill["p1_units"]], [["probe", 16]])
        self.assertEqual([u[:2] for u in drill["p2_units"]], [["oracle", 1]])
        self.assertNotIn(name, drill_ids(catalog, "PvP", "raid", "Oracle", "later"))
        self.assertNotIn(name, drill_ids(catalog, "ZvP", "defend", "Oracle", "later"))

    def test_dead_attacker_is_not_an_active_raid_or_a_scout_label(self):
        g = game()
        g["positions"] = [[1201, 1, "Zealot", 21, 20, 1]]
        g["kills"] = [
            [1200, 2, "Zergling", 20, 20, "Zealot", False],
            [1200, 2, "Zergling", 22, 20, "Zealot", False],
        ]
        rows = list(mining.extract(g))
        for side in (1, 2):
            c, y = next((c, y) for p, t, _, _, c, y in rows if p == side and t == 1200)
            self.assertEqual(c["role"], "loss")
            self.assertFalse(c["scout"])
            self.assertEqual(c["ourLoss"], side == 2)
            self.assertEqual(c["casualties"], {"Zergling": 2})
            self.assertEqual(grade("loss", "Zergling", y, [None] * 3, 75689), {})
            self.assertEqual(y["unit"], [0, 0])
        self.assertEqual(records(g)[1344][0]["parallel"], [0, 0, 0])
        self.assertNotIn(1201, records(g))

    def test_restart_on_new_live_contact_with_its_own_response_deadline(self):
        g = game()
        g["positions"] = [[1210, 2, "Roach", 22, 20, 1]]
        g["kills"] = [
            [1200, 2, "Zergling", 20, 20, "Zealot", False],
            [1200 + WINDOW, 1, "Probe", 20, 20, "Roach", False],
        ]
        r = records(g)
        self.assertEqual(r[1200][0]["role"], "loss")
        self.assertEqual(r[1200][1]["worker"], [0, 0])
        self.assertEqual(r[1210][0]["threat"], "Roach")
        self.assertEqual(r[1210][1]["worker"], [1, 0])
        self.assertEqual(r[1344][0]["parallel"], [1, 0, 0])
        self.assertNotIn(1200 + WINDOW, r)
        g["positions"] = []
        self.assertEqual(records(g)[1200][0], r[1200][0])
        g["kills"].append([1210, 1, "Probe", 21, 20, "Roach", False])
        self.assertEqual(records(g)[1210][0]["role"], "defend")

    def test_first_tick_at_a_fallen_base_keeps_live_attackers(self):
        g = game()
        g["buildings"][1][6] = 1199
        g["positions"] = [[1200, 2, "Roach", 52, 20, 11]]
        g["kills"] = [[1200, 2, "Zergling", 52, 22, "Zealot", False]]
        c, _ = records(g)[1200]
        self.assertEqual(
            (c["role"], c["site"], c["threat"]), ("defend", "fallen base", "Roach")
        )
        g["positions"][0][0] += 1
        self.assertEqual(records(g)[1200][0]["role"], "loss")

    def test_trade_on_first_tick_is_contact_in_either_event_order(self):
        g = game()
        g["positions"] = []
        g["kills"] = [
            [1200, 2, "Zergling", 20, 20, "Zealot", False],
            [1200, 1, "Probe", 21, 20, "Zergling", False],
        ]
        a = records(g)[1200]
        self.assertEqual((a[0]["role"], a[0]["hit"]), ("defend", 1))
        g["kills"].reverse()
        self.assertEqual(records(g)[1200], a)

    def test_only_first_tick_can_describe_the_response(self):
        g = game()
        a, y = records(g)[1200]
        self.assertEqual((a["hit"], a["tags"], y["worker"]), (1, 1, [1, 0]))
        self.assertEqual(a["front"], [["Pylon", 3, 0, 0]])
        g["kills"].append([1320, 1, "Probe", 24, 22, "Mutalisk", False])
        g["positions"].append([1300, 2, "Roach", 20, 20, 35])
        b, z = records(g)[1200]
        self.assertEqual(a, b)
        self.assertEqual(z["worker"], [2, 0])
        self.assertEqual(len(features("PvZ", 1200, a)), len(FEATURES))

    def test_parallel_bases_and_independent_build_tick(self):
        r = records(game())
        self.assertEqual(r[1200][0]["parallel"], [0, 0, 0])
        self.assertEqual(r[1250][0]["parallel"], [1, 0, 0])
        c, y = r[1344]
        self.assertEqual(
            (c["parallel"], c["threat"], c["lost"]), ([2, 0, 0], "early pool", 1)
        )
        self.assertEqual(y["workers"], 1)
        self.assertEqual(y["starts"], [["Gateway", 23, 24, 1400]])
        self.assertEqual(r[1400][0]["role"], "raid")
        self.assertEqual(r[1250][1]["worker"], [1, 0])

    def test_scout_and_fallen_base(self):
        g = game()
        g["positions"][3][2] = "ChangelingZerglingWings"
        g["buildings"][1][6] = 1400
        g["kills"].extend(
            [
                [1400, 1, "Nexus", 52, 20, "Zergling", True],
                [1401, 1, "Probe", 52, 22, "Zergling", False],
            ]
        )
        g["kills"].append([1970, 1, "Probe", 52, 22, "Zergling", False])
        r = records(g)
        self.assertEqual(r[1970][0]["site"], "fallen base")
        self.assertTrue(r[1400][0]["scout"])
        self.assertNotIn(1401, r)
        self.assertEqual(r[1250][1]["worker"], [2, 0])
        self.assertEqual(r[1250][1]["building"], [1, 0])

    def test_directional_and_independent_matches(self):
        c, y = records(game())[1200]

        def row(key, seq):
            return {
                "sha": key,
                "tick": 1200,
                "seq": seq,
                "side": 1,
                "matchup": "PvZ",
                "baseBuild": 75689,
                "year": 2025,
                "context": encode(c),
                "outcome": encode(y),
            }

        pool = References([row(k, i) for k in range(10) for i in (1, 2)])
        choices = pool.choose(row(0, 3))
        self.assertEqual(len({r[1] for r in choices}), 8)
        self.assertNotIn(0, [r[1] for r in choices])
        self.assertIsNone(distance(c, {**c, "ours": c["theirs"], "theirs": c["ours"]}))
        self.assertEqual(grade("defend", "Zergling", y, choices[:2], 75689), {})
        self.assertEqual(grade("defend", "Drone", y, choices, 75689), {})
        self.assertEqual(grade("defend", "Zergling", y, choices, 75689)["gap"], 0)
        self.assertEqual(
            grade("field", "Zergling", y, choices, 93333), {"crossBuild": True}
        )
        self.assertTrue(grade("defend", "Zergling", y, choices, 93333)["crossBuild"])
        recent = [dict(row(i, 1), year=2024 if i < 5 else 2025) for i in range(7)]
        self.assertEqual(References(recent).choose(row(9, 1))[0][1], 5)
        recent.extend(dict(row(i, 1), baseBuild=93333) for i in range(7, 10))
        self.assertEqual(
            len(References(recent).choose(dict(row(11, 1), baseBuild=93333))), 3
        )
        c, y = records(game())[1344]
        self.assertEqual(
            References([row(1, 1)]).choose(dict(row(2, 1), baseBuild=93333)), []
        )

    def test_group_repeated_schedule_and_keep_missing_start(self):
        lines = [
            "[SCBOT_STATE] f=500 matchup=PvZ sched=(probe,nexus)",
            "[SCBOT_STATE] f=500 matchup=PvZ sched=(nexus,probe)",
            "[SCBOT_STATE] f=600 matchup=PvZ sched=(nexus probe)",
            "[SCBOT_STATE] f=700 matchup=PvZ sched=(nexus-extra)",
            "[SCBOT_STATE] f=1000 matchup=PvZ sched=(nexus)",
        ]
        self.assertEqual(
            list(expansion_delays(game(), lines)),
            [[2, 500, 750, 2], [3, 1000, None, 1]],
        )

    def test_ingest_once_and_rematch_after_reference_change(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            folder = out / "decisions"
            db = mining.connect(folder)
            src = replay_archive.connect(out)

            def add(idx, path, pro=False, short=False):
                key = f"{idx:08x}" + "0" * 56
                g = game()
                if pro:
                    g["names"] = ["One", "Two"]
                    g["kills"] = g["kills"][:1]
                if short:
                    g["end"] = 1500
                src.execute(
                    "insert or ignore into games values(?,?,?,?)", (key, "ready", "", 1)
                )
                src.execute("insert into files values(?,?,?,?)", (path, 1, 3, key))
                (out / (key + ".js")).write_text(
                    f"storeGame({encode(key)},{encode(g)})"
                )
                src.commit()
                return key

            refs = [
                {"key": "pro" + add(i, str(i), True), "year": 2025} for i in (1, 2, 3)
            ]
            (out / "players.json").write_text(encode({"rows": refs, "excluded": {}}))
            for i in (6, 7, 8):
                add(i, str(i))
            add(8, "duplicate")
            add(9, "short", short=True)
            add(10, "validation")
            add(11, "original")
            add(11, "job-confirm/replay")
            self.assertEqual(mining.ingest(db, out), 9)
            self.assertEqual(compare(db, folder), 9)
            self.assertEqual(mining.ingest(db, out), 0)
            self.assertEqual(compare(db, folder), 0)
            rows = list(examples(db))
            self.assertEqual(
                {r[3][0][:8] for r in rows if r[0] == "validation"}, {"0000000a"}
            )
            self.assertEqual(len(rows), 17)
            catalog = out / "templates"
            catalog.write_text(
                encode(
                    {
                        "scenarios": [
                            {"id": "sc2-real-p06-early-12pool-zealot-adept-vs-lings"}
                        ]
                    }
                )
            )
            queue = practice(db, folder, catalog)
            self.assertEqual([(q["games"], q["wins"]) for q in queue], [(3, 3)])
            self.assertEqual(queue[0]["evidence"], {"games": 3, "recent": 3})
            picks = json.loads((folder / "practice.json").read_text())
            self.assertEqual(
                next(iter(picks.values()))["evidence"], queue[0]["evidence"]
            )
            self.assertEqual(coverage(db)["windows"], 0)
            db.execute("update games set source='loop' where source='archive'")
            db.execute(
                "update game_builds set year=2026 where sha=?", (refs[0]["key"][3:],)
            )
            summary = coverage(db)
            self.assertGreater(summary["windows"], 1)
            self.assertGreater(summary["reviewed"], 0)
            self.assertFalse(summary["added"] or summary["removed"])

            def totals(field):
                return sum(row[field] for row in coverage(db)["matchups"].values())

            self.assertEqual(totals("decisions"), summary["windows"])
            self.assertEqual(totals("reviewed"), summary["reviewed"])
            self.assertEqual(totals("older_only"), 0)
            db.execute("savepoint all_old")
            db.execute("update game_builds set year=2024")
            self.assertEqual(totals("older_only"), summary["windows"])
            self.assertEqual(totals("reviewed"), 0)
            db.execute("rollback to all_old")
            self.assertEqual(
                summary["years"],
                [
                    {
                        "year": 2026,
                        "eligible": 1,
                        "used": 1,
                        "windows": summary["windows"],
                    },
                    {
                        "year": 2025,
                        "eligible": 2,
                        "used": 2,
                        "windows": summary["windows"],
                    },
                    {"year": 2024, "eligible": 0, "used": 0, "windows": 0},
                ],
            )
            db.execute("savepoint older")
            db.execute("insert into game_builds values('old',93333,2024)")
            db.execute(
                "insert into games(sha,source,split,error) values('old','pro','train','')"
            )
            sha, side, seq, links = db.execute(
                """select sha,side,seq,refs from pairs join cases using(sha,side,seq)
                join games using(sha) join sides using(sha,side)
                where role='defend' and source='loop' and bot and gap>0 limit 1"""
            ).fetchone()
            key = (sha, side, seq)
            newer = json.loads(links)
            mixed = encode([*newer, ["old", 1, 0, 0]])
            hit = "update cases set outcome=json_set(outcome,'$.worker[0]',?) where sha=? and side=? and seq=?"
            db.execute(hit, (1, *key))
            # Recent losses 0, 0, 2. Adding an old loss of 2 raises the median to 1.
            ref, player, _, index = newer[0]
            db.execute(hit, (2, ref, player, index))
            db.execute(
                "update pairs set gap=0,refs=? where sha=? and side=? and seq=?",
                (mixed, *key),
            )
            self.assertEqual(coverage(db)["added"], [list(key)])
            self.assertEqual(totals("changed"), 1)
            # Recent losses 2, 1, 0. Adding an old loss of 0 drops the median to 0.5.
            ref, player, _, index = newer[1]
            db.execute(hit, (1, ref, player, index))
            db.execute(
                "update pairs set gap=0.5 where sha=? and side=? and seq=?",
                key,
            )
            self.assertEqual(coverage(db)["removed"], [list(key)])
            self.assertEqual(totals("changed"), 1)
            db.execute("rollback to older")
            db.execute("update games set source='archive' where source='loop'")
            db.execute(
                "update game_builds set year=2025 where sha=?", (refs[0]["key"][3:],)
            )
            db.execute(
                "update game_builds set baseBuild=93333 where sha=?",
                (refs[0]["key"][3:],),
            )
            self.assertLess(len(list(examples(db))), len(rows))
            (out / "players.json").write_text(
                encode({"rows": refs[:-1], "excluded": {refs[-1]["key"][3:]: "5.0.16"}})
            )
            self.assertEqual(mining.ingest(db, out), 1)
            self.assertEqual(compare(db, folder), 9)
            self.assertFalse(practice(db, folder, catalog))
            self.assertFalse(json.loads((folder / "practice.json").read_text()))
            db.execute("update games set source='loop' where source='archive'")
            missing = list(ungraded_losses(db))
            self.assertEqual({int(z[0][:8], 16) for z in missing}, {6, 7, 8})
            self.assertEqual(len(missing), 3)
            self.assertTrue(all(z[-1] > 0 and z[-2] < 3 for z in missing))
            src.close()
            db.close()

    def test_offline_inference_ignores_masked_contacts(self):
        c, _ = records(game())[1250]
        weights = {
            "0.weight": [[0] * (len(FEATURES) - 3) + [1, 0, 0]],
            "0.bias": [0],
            "2.weight": [[1]],
            "2.bias": [0],
        }
        self.assertGreater(predict(weights, "PvZ", 1250, c), 0.5)
        self.assertEqual(predict(weights, "PvZ", 1250, c, local=True), 0.5)
        legacy = {**weights, "0.weight": [weights["0.weight"][0][3:]]}
        self.assertEqual(
            predict(legacy, "PvZ", 1250, c), predict(weights, "PvZ", 1250, c)
        )
        self.assertEqual(predict(legacy, "PvZ", 1250, c, local=True), 0.5)
        weights["0.weight"][0][-4] = 1
        self.assertGreater(predict(weights, "PvZ", 1250, c, local=True), 0.5)
