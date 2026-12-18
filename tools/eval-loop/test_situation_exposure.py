"""Exposure describes games, with validation querying only earlier training batches."""

import json
import tempfile
import unittest
from contextlib import closing
from copy import deepcopy
from pathlib import Path
from unittest.mock import patch

import decision_mining
import replay_archive
from situation_exposure import ladder_games, latest_trial, summarize


def example(batch, replay, losses=0, **changes):
    row = {
        "batch": batch,
        "replay": replay,
        "entry": "A",
        "enemy": "B",
        "arena": "arena",
        "seed": 3,
        "matchup": "PvZ",
        "split": "train",
        "baseBuild": 1,
        "side": 1,
        "seq": 0,
        "tick": 3600,
        "opening": "early pool",
        "context": {
            "role": "defend",
            "site": "main",
            "threat": "Zergling",
            "parallel": [0, 0, 0],
            "hit": 0,
            "static": [],
            "sample": [{"Zealot": 1}, {"Zergling": 4}],
            "ours": ["Zealot"],
            "theirs": ["Zergling"],
        },
        "outcome": {"worker": [losses, 0]},
        "refs": [],
        "gap": None,
    }
    row.update(changes)
    return row


class ExposureTests(unittest.TestCase):
    def test_ungraded_practice_requires_real_damage_recurrence_and_matching_forces(
        self,
    ):
        spec = {
            "our_race": "Protoss",
            "enemy_race": "Zerg",
            "patterns": ["ladder-defense"],
            "scoring_mode": "mineral-defense",
            "p1_units": [["probe", 16, 0, 0], ["zealot", 1, 2, 0]],
            "p2_units": [["zergling", 4, 10, 0]],
        }
        templates = {"guard": spec}

        def game(n, **changes):
            return example(
                1,
                str(n),
                mid=n,
                result=1,
                baseBuild=75689,
                outcome={
                    "worker": [2, 0],
                    "workerHits": [[[10, "Zergling"], [20, "Roach"]], []],
                },
                **changes,
            )

        a, b, c = game(1), game(2), game(3)
        b["context"]["sample"][0].clear()
        c["context"]["static"] = ["PhotonCannon"]

        def picks(rows, local=()):
            return summarize(local, iter(rows), templates=templates)["diagnostics"]

        self.assertFalse(
            picks(
                [
                    a,
                    a,
                    b,
                    game(4, split="validation"),
                    game(5, split="trial"),
                    game(6, gap=0),
                ]
            )
        )
        data = picks([a, a, b, c])["guard"]
        self.assertEqual(
            (data["games"], data["matching_games"], data["credited"]), (3, 1, 1)
        )
        self.assertEqual(data["example"], ["1", 1, 0])
        # A different bot's experience cannot fill this bot's gap.
        self.assertFalse(picks([a, b, c], [game(7)]))
        self.assertTrue(picks([a, b, c], [game(7, entry="Other")]))
        a["outcome"]["workerHits"][0].pop(0)
        self.assertFalse(picks([a, b, c]))
        self.assertFalse(picks([b, c, dict(b, mid=8, replay="8")]))

    def test_trial_games_never_train_and_practice_stops_at_first_trial_start(self):
        earlier = example("early", "a")
        other = example("early", "b", enemy="C")
        changed = deepcopy(other)
        changed["context"]["sample"][1]["Zergling"] = 9
        new = dict(changed, batch="late", replay="c")
        held = dict(changed, batch="early", replay="d", split="validation")
        first = dict(earlier, replay="x", mid=1, split="trial", result=1)
        second = dict(new, replay="y", mid=1, split="trial", result=2)
        trial = {
            "earlier": {"early"},
            "start": 10,
            "opponents": {1: "D"},
            "snapshots": {"baseline": "old", "candidate": "new"},
            "visits": {"baseline": [first, first], "candidate": [second, second]},
        }
        data = summarize([earlier, earlier, other, held, new], trial=trial)
        self.assertEqual(sum(r["visits"] for r in data["rows"]), 4)
        (old,) = data["trial"]["baseline"]
        (current,) = data["trial"]["candidate"]
        self.assertEqual(
            (old["games"], old["opponents"], old["example"]), (2, 2, ["a", 1, 0])
        )
        self.assertEqual(
            (current["level"], current["games"], current["context_games"]),
            ("context", 0, 2),
        )

    def test_trial_requires_verified_pair_both_replays_and_the_recorded_builds(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            folder = root / "release/trials/runs/1-screen"
            folder.mkdir(parents=True)
            job = {"start": 100, "baseline": "old", "candidate": "new"}
            (folder / "job.json").write_text(json.dumps(job))
            fixture = ["A", "B", "map", 1]
            (folder / "comparison.json").write_text(
                json.dumps({"pairs": [{"fixture": fixture}]})
            )
            for arm in ("baseline", "candidate"):
                path = folder / arm / "game.SC2Replay"
                path.parent.mkdir()
                path.write_text(arm)
                row = dict(zip(("bot1", "bot2", "map", "random_seed"), fixture))
                row["raw_result"] = "Player1Win"
                doc = {
                    "repo_commit": job[arm],
                    "matches": [dict(row, replay_path=str(path))],
                }
                (path.parent / "summary.json").write_text(json.dumps(doc))
            with patch(
                "situation_exposure.windows",
                return_value=[example(1, "x", split="trial")],
            ):
                report = latest_trial(None, root)
                self.assertEqual(report["opponents"], {1: "B"})
                self.assertEqual(report["visits"]["candidate"][0]["result"], 1)
                job["candidate"] = "wrong"
                (folder / "job.json").write_text(json.dumps(job))
                self.assertEqual(latest_trial(None, root)["opponents"], {})
                job["candidate"] = "new"
                (folder / "job.json").write_text(json.dumps(job))
                path.unlink()
                self.assertEqual(latest_trial(None, root)["opponents"], {})

    def test_trial_copy_cannot_leak_into_archive_training(self):
        with tempfile.TemporaryDirectory() as temp:
            out = Path(temp) / "play"
            with closing(replay_archive.connect(out)) as db:
                (out / "players.json").write_text('{"rows":[],"excluded":[]}')
                for key, path in (
                    ("aaaaaaaa", "/home/copy.SC2Replay"),
                    (
                        "aaaaaaaa",
                        "/runtime/release/trials/runs/1/baseline/arena/runs/ladder/replays/a.SC2Replay",
                    ),
                    (
                        "bbbbbbbb",
                        "/runtime/release/trials/runs/1/baseline/arena/bots/b.SC2Replay",
                    ),
                ):
                    db.execute("insert into files values(?,1,2,?)", (path, key))
                    db.execute(
                        "insert or ignore into games values(?,'ready','',1)", (key,)
                    )
                db.commit()
                kinds = {r[0]: r[3:5] for r in decision_mining.inventory(out)}
                self.assertEqual(kinds["aaaaaaaa"], ("trial", "trial"))
                self.assertEqual(kinds["bbbbbbbb"][0], "archive")

    def test_depth_uses_distinct_earlier_training_batches_and_opponents(self):
        records = [
            example(1, "a"),
            example(1, "b"),
            example(2, "c", 2, enemy="C", split="validation"),
            example(3, "d", 1, enemy="C"),
            example(3, "d", 8, enemy="C", seq=1),
            example(3, "e", enemy="C"),
            example(4, "f", 5, enemy="C", split="validation"),
            example(5, "g", 1, split="validation"),
        ]
        train, held = summarize(records)["rows"]

        def depth(row):
            return [
                (p["batches"], p["same_enemy"], p["visits"], p["defend"], p["lost"])
                for p in row["prior"]
            ]

        self.assertEqual(depth(train), [(0, False, 2, 2, 0), (1, False, 2, 2, 1)])
        self.assertEqual(depth(held), [(1, False, 1, 1, 1), (2, True, 2, 2, 2)])

    def test_worker_outcomes_are_directional_and_exclude_fallen_bases(self):
        raid = example(1, "a", outcome={"worker": [0, 2]})
        raid["context"]["role"] = "raid"
        fallen = example(2, "b", 4)
        fallen["context"]["site"] = "fallen base"
        attack, defense = summarize([raid, fallen])["rows"]
        self.assertEqual(attack["prior"][0]["killed"], 1)
        self.assertEqual(attack["prior"][0]["raid"], 1)
        self.assertNotIn("defend", defense["prior"][0])

    def test_same_batch_cannot_teach_itself_and_validation_never_teaches(self):
        report = summarize(
            [
                example(1, "a", split="validation"),
                example(2, "b"),
                example(2, "c"),
                example(3, "d", split="validation"),
                example(4, "e"),
            ]
        )
        history = {(x["split"], x["batch"]): x["novel"] for x in report["history"]}
        self.assertEqual(
            history,
            {
                ("validation", 1): 1,
                ("train", 2): 2,
                ("validation", 3): 0,
                ("train", 4): 0,
            },
        )

    def test_details_and_new_families_differ(self):
        first = example(1, "a")
        changed = example(2, "b")
        changed["context"]["sample"][1]["Zergling"] = 8
        busy = deepcopy(changed)
        busy.update(batch=3, replay="c")
        busy["context"]["parallel"] = [0, 1, 0]
        history = summarize(
            [
                first,
                changed,
                busy,
                example(4, "d", entry="B"),
                example(5, "e", baseBuild=2),
                example(6, "f", tick=12000),
                example(7, "g", opening="hatch first"),
            ]
        )["history"]
        self.assertEqual([r["unfamiliar"] for r in history], [1, 0, 0, 1, 1, 1, 0])
        self.assertTrue(all(r["novel"] == 1 for r in history))

    def test_first_encounter_per_game_and_opponent(self):
        report = summarize(
            [
                example(1, "a", 3, refs=[["x"], ["x"], ["y"]]),
                example(1, "a", 0, seq=1),
                example(2, "b", 5),
                example(3, "c", 1, refs=[["x"], ["y"], ["z"]], gap=0),
                example(4, "d", 8, enemy="D"),
            ]
        )
        (row,) = report["rows"]
        self.assertEqual(
            [row[k] for k in ("visits", "windows", "games", "fixtures", "opponents")],
            [4, 5, 4, 2, 2],
        )
        self.assertEqual([row[k] for k in ("better", "same", "worse")], [1, 0, 0])
        self.assertEqual([row[k] for k in ("pros", "supported", "scored")], [3, 1, 1])

    def test_increasing_raid_kills_is_an_improvement(self):
        rows = [example(1, "a"), example(2, "b")]
        for i, r in enumerate(rows):
            r["context"]["role"] = "raid"
            r["outcome"]["worker"] = [0, i]
        self.assertEqual(summarize(rows)["rows"][0]["better"], 1)

    def test_rematches_only_count_intervening_training_batches(self):
        start = {"split": "validation", "spawn": ((1, 2), (3, 4)), "snapshot": "old"}
        end = dict(start, snapshot="updated")
        rows = [
            example(1, "prior"),
            example(2, "a", 4, **start),
            example(2, "peer"),
            example(3, "held", **start),
            example(4, "opponent", enemy="other"),
            example(4, "also"),
            example(5, "different", opening="different"),
            example(6, "b", 1, **end),
            example(6, "peer2"),
            example(7, "future"),
        ]
        (pair,) = [p for r in summarize(rows)["rows"] for p in r.get("rematches", [])]
        self.assertEqual(pair["exposures"], 1)
        self.assertEqual((pair["earlier"][0], pair["later"][0]), ("a", "b"))
        self.assertEqual(pair["versions"], ["old", "updated"])
        self.assertEqual((pair["gain"], pair["workers"]), (3, [4, 1]))

    def test_rematches_require_same_start_and_different_snapshots(self):
        start = {"spawn": ((1, 2), (3, 4)), "snapshot": "old"}
        earlier = example(1, "a", **start)
        later = example(2, "b", 1, **dict(start, snapshot="new"))
        for change in [
            {"snapshot": "old"},
            {"snapshot": None},
            {"seed": 4},
            {"enemy": "D"},
            {"arena": "other"},
            {"spawn": None},
            {"spawn": ((3, 4), (1, 2))},
            {"split": "validation"},
            {"baseBuild": 2},
            {"batch": 1},
        ]:
            with self.subTest(change=change):
                rows = summarize([earlier, dict(later, **change)])["rows"]
                self.assertFalse(any(r.get("rematches") for r in rows))
        pair = summarize([earlier, later])["rows"][0]["rematches"][0]
        self.assertEqual((pair["exposures"], pair["gain"]), (0, -1))


class LadderTests(unittest.TestCase):
    def test_ladder_queries_training_without_teaching_it(self):
        train = example(1, "a")
        held = example(2, "b", split="validation", entry="B")
        exact = example(3, "c", 3, mid=12, result=1)
        different_army = deepcopy(exact)
        different_army["context"]["sample"][1]["Zergling"] = 8
        parallel = deepcopy(exact)
        parallel["context"]["parallel"] = [0, 1, 0]
        other = dict(exact, entry="B", replay="d", mid=13)
        probes = [
            exact,
            dict(exact, seq=2, outcome={"worker": [9, 0]}),
            different_army,
            parallel,
            dict(exact, opening="unknown"),
            other,
            dict(other, replay="e", mid=14),
            dict(exact, baseBuild=2),
            dict(exact, split="validation", mid=15),
        ]
        result = summarize([train, held], probes)
        self.assertEqual(result["rows"], summarize([train, held])["rows"])
        rows = result["ladder"]
        self.assertEqual(
            [r["level"] for r in rows],
            ["detail", "context", "type", "type", "missing", "missing"],
        )
        self.assertEqual(sum(r["visits"] for r in rows), 7)
        self.assertEqual(rows[0]["games"], {12: ["c", 1, 0]})
        self.assertEqual(rows[4]["wins"], [13, 14])
        self.assertEqual(rows[5]["build"], 2)

    def test_ladder_coverage_grows_only_with_distinct_training_batches(self):
        games = [
            example("01", "a", opening="unknown"),
            example("02", "b"),
            example("03", "c", split="validation"),
            example("04", "d"),
            example("04", "e"),
            example("05", "f", baseBuild=2),
            example("06", "g"),
            example("07", "h"),
        ]
        games[1]["context"]["sample"][1]["Zergling"] = 10
        visit = example("00", "x", mid=1, result=1)
        probes = [visit, dict(visit, seq=2), dict(visit, replay="y", mid=2)]
        self.assertEqual(summarize([], probes)["ladder"][0]["first"], {})
        row = summarize(games, probes)["ladder"][0]
        self.assertEqual(row["visits"], 2)
        self.assertEqual(
            row["first"],
            {
                "01": {"type": 2},
                "02": {"context": 2},
                "04": {"detail": 2},
                "06": {"repeat": 2},
            },
        )

    def test_similar_forces_require_evidence_and_preserve_context(self):
        visit = example(0, "x", mid=1, result=1)
        train = example(1, "a")
        train["context"]["sample"][1]["Zergling"] = 8

        def counts(game):
            row = summarize([game], [visit])["ladder"][0]
            return row["level"], row["sampled"], row["similar"]

        self.assertEqual(counts(train), ("context", 1, 1))
        self.assertEqual(counts(dict(train, split="validation")), ("missing", 1, 0))
        self.assertEqual(counts(dict(train, opening="other")), ("type", 1, 0))
        for change in [
            {"static": ["PhotonCannon"]},
            {"parallel": [0, 1, 0]},
            {"sample": [{"Zealot": 1}, {"Zergling": 9}]},
            {"sample": [{"Zealot": 1}, {"Zergling": 4, "Roach": 1}]},
        ]:
            self.assertEqual(
                counts(dict(train, context=train["context"] | change))[2], 0
            )
        visit["context"]["sample"][1].clear()
        self.assertEqual(counts(train), ("context", 0, 0))

    def test_damage_counts_games_and_links_first_damaging_visit(self):
        safe = example(1, "a", mid=1, result=1)
        hit = example(1, "a", 2, seq=3, mid=1, result=1)
        hit["context"]["sample"][1]["Zergling"] = 12
        fallen = deepcopy(hit)
        fallen["context"]["site"] = "fallen base"
        live, lost = summarize(
            [], [safe, hit, dict(hit, replay="b", mid=2, result=2), fallen]
        )["ladder"]
        self.assertEqual(live["visits"], 3)
        self.assertEqual(live["damage"], [1, 2])
        self.assertEqual(live["wins"], [1])
        self.assertEqual(live["games"][1], ["a", 1, 3])
        self.assertEqual(lost["damage"], [])

    def test_numbered_external_downloads_only_and_limit_per_entry(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            out = root / "eval-loop/runtime/play"
            with (
                closing(replay_archive.connect(out)) as catalog,
                closing(decision_mining.connect(out / "decisions")) as db,
            ):
                db.execute("create table pairs(sha,side,seq,refs,gap)")

                def file(mid, key, folder="replay-review-1"):
                    path = root / folder / f"{mid}.SC2Replay"
                    catalog.execute(
                        "insert into files values(?,0,0,?)", (str(path), key)
                    )

                for mid in range(1, 10):
                    key = str(mid)
                    file(mid, key, "old" if mid == 9 else "replay-review-1")
                    db.execute(
                        "insert into games(sha,source,split,error) values(?,?,?,'')",
                        (key, "archive", "validation" if mid == 7 else "train"),
                    )
                    db.execute("insert into game_builds values(?,1,2026)", (key,))
                    name = "Mothman-T" if mid == 2 else "Mothman-P"
                    db.execute("insert into sides values(?,1,?,'PvZ',1,1)", (key, name))
                    if mid == 8:
                        db.execute(
                            "insert into sides values(?,2,'Mothman-Z','ZvP',2,1)",
                            (key,),
                        )
                    for seq in [0, 1]:
                        db.execute(
                            "insert into cases values(?,1,?,100,0,0,'defend','Zergling',?,?,?)",
                            (
                                key,
                                seq,
                                seq,
                                json.dumps(example(1, key)["context"]),
                                '{"worker":[0,0]}',
                            ),
                        )
                file(6, "conflict", "replay-review-2")
                file(5, "5", "replay-review-2")
                file(10, "5", "replay-review-2")
                catalog.commit()
                rows = list(ladder_games(db, out, limit=1))
                self.assertEqual(
                    [(r["mid"], r["replay"], r["seq"]) for r in rows],
                    [(10, "5", 1), (2, "2", 1)],
                )


class PracticeTests(unittest.TestCase):
    def test_worker_cost_and_raid_direction(self):
        from situation_exposure import practice_window

        def history(metric, values, baseline, won=True):
            return practice_window(
                {
                    i: {
                        "metric": metric,
                        "value": v,
                        "control": baseline,
                        "won": won,
                        "runner": i % 2,
                        "job": str(i),
                    }
                    for i, v in enumerate(values)
                }
            )

        r = history("workers_lost", [6, 5, 6, 6, 4, 4, 10], 8)
        self.assertEqual(r["previous"], [6, 4, 4])
        self.assertEqual(r["baseline"], [8, 8, 8])
        self.assertEqual(
            (r["status"], r["starts"], r["runners"], r["wins"]),
            ("Worker losses", 7, 2, 3),
        )
        self.assertEqual(
            history("workers_lost", [16] * 3, 10, False)["status"], "Behind baseline"
        )
        self.assertEqual(
            history("enemy_workers_killed", [0] * 3, 0, False)["status"],
            "Repeated misses",
        )
        self.assertEqual(
            history("enemy_workers_killed", [2] * 3, 4)["status"], "Behind baseline"
        )
        self.assertEqual(
            history("enemy_workers_killed", [4] * 3, 2)["status"], "Passing"
        )
        self.assertEqual(
            history("points", [1, 0, 1, 1, 1, 1], 0)["status"], "Below earlier runs"
        )
        self.assertEqual(history("points", [0, 0], 1, False)["status"], "Few starts")

    def test_only_distinct_starts_from_pinned_current_drills(self):
        import json
        from pathlib import Path
        from tempfile import TemporaryDirectory

        from drill_worker import DEFAULT_IMAGE, DEFAULT_MAP, scenario_digest
        from loop import sha
        from situation_exposure import drill_progress

        with TemporaryDirectory() as d:
            root = Path(d)
            runtime = root / "eval-loop/runtime"
            arena = root / "maps" / DEFAULT_MAP
            arena.parent.mkdir()
            arena.write_bytes(b"map")
            spec = {"id": "defense"}
            catalog = {"defense": spec}
            meta = {
                "map_sha256": {DEFAULT_MAP: sha(arena)},
                "image": DEFAULT_IMAGE,
                "step_size": 4,
            }
            row = {
                "id": "defense",
                "race": "Zerg",
                "enemy_race": "Protoss",
                "category": "combat",
                "scoring_mode": "mineral-defense",
                "terrain": "flat",
                "p1_spec": "a",
                "p2_spec": "b",
                "p1_start_types": {"Drone": 16},
                "p2_start_types": {"Oracle": 1},
                "winner": "Mothman",
                "win_type": "econ_pass",
                "end_reason": "done",
                "scenario_sha256": scenario_digest(meta, spec),
            }

            def run(job, seed, value, *, engine="a", wrong=False):
                folder = runtime / "runs" / job
                for side in ["baseline", "candidate"]:
                    path = folder / side / "arena.json"
                    path.parent.mkdir(parents=True)
                    sample = dict(row, duel_seed=seed, workers_lost=8)
                    if side == "candidate":
                        sample.update(duel_seed=seed + int(wrong), workers_lost=value)
                    report = {
                        "mode": "duel",
                        "map": DEFAULT_MAP,
                        "engine": engine,
                        "opponent_mode": "dummy",
                        "runner_sha256": "runner",
                        "rev_id": side,
                        "scenarios": [sample],
                    }
                    path.write_text(json.dumps(report))
                    pin = {"status": "complete", "report_sha256": sha(path)}
                    if side == "baseline":
                        base = sha(path)
                    else:
                        pin["paired_reference_sha256"] = base
                    path.with_name("manifest.json").write_text(json.dumps(pin))
                (folder / "comparison.json").write_text("[]")
                return path

            run("00-target", 4, 10, engine="prior")
            run("01-target", 1, 10)
            run("02-drill", 1, 6)
            run("03-target", 2, 5)
            run("04-target", 3, 1, wrong=True)
            run("05-target", 4, 0).write_text("{}")
            run("06-confirm", 5, 0)
            path = run("07-target", 6, 1)
            path.write_text(path.read_text() + " ")
            run("08-drill", 7, 0).with_name("manifest.json").unlink()
            r = drill_progress(runtime, catalog, catalog)["defense"]
            self.assertEqual(
                (r["starts"], r["latest"], r["baseline"]), (2, [5, 6], [8, 8])
            )
            self.assertEqual(drill_progress(runtime, catalog, {}), {})
            arena.write_bytes(b"new map")
            self.assertEqual(drill_progress(runtime, catalog, catalog), {})
