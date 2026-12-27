import hashlib
import json
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from layout_drills import (
    first_pair,
    layout_cohort,
    opening_pairs,
    practice_layouts,
    timing_table,
)
from layout_review import (
    OPEN,
    activity,
    attach,
    cards,
    opening_timing,
    placement,
    upload_window,
)
from wall_pressure import review_layouts


def scene():
    return {
        "names": ["Us", "Them"],
        "map": "Home LE",
        "build": 7,
        "year": 2026,
        "end": 200,
        "profiles": [
            {"match": "TvZ", "base": [10, 10], "opening": "Pool first"},
            {"match": "ZvT", "base": [90, 90], "opening": "Barracks first"},
        ],
        "buildings": [
            [0, 1, "CommandCenter", 10, 10, 0, None, 9],
            [1, 1, "SupplyDepot", 17, 10, 4, None, 5],
            [2, 1, "Barracks", 19, 10, 5, None, 6],
            [6, 1, "SupplyDepot", 22, 10, 8, None, 7],
            [12, 1, "Barracks", 19, 10, None, 19, 8],
            [25, 1, "CreepTumor", 12, 11, 26, None, 2],
        ],
        "positions": [
            [4, 2, "Zergling", 17, 11],
            [7, 2, "Drone", 18, 11],
            [11, 1, "SCV", 17, 11],
        ],
        "moves": [
            [6, 5, "SupplyDepotLowered"],
            [10, 6, "BarracksFlying"],
            [14, 5, "SupplyDepot"],
        ],
    }


class LayoutTests(unittest.TestCase):
    def test_upload_window_uses_only_known_updates_before_readback(self):
        info = {
            "roster_size": 4,
            "at": "2026-12-26T22:00:00Z",
            "bots": [
                {"name": "X", "updated": "2026-12-26T15:30:00-06:00"},
                {"name": "T", "updated": "2026-12-26T22:00:01Z"},
                {"name": "Z", "updated": "2026-12-26T10:00:00"},
                {"name": "P"},
            ],
        }
        with patch("scorecard.standings", return_value=info):
            window = upload_window(Path("."))
        self.assertEqual(window["since"], {"X": "2026-12-26T21:30:00+00:00"})
        with patch("scorecard.standings", return_value=None):
            self.assertEqual(upload_window(Path(".")), {})

    @unittest.skipUnless(shutil.which("node"), "Node needed for dashboard tests")
    def test_combined_comparison_uses_played_race_and_keeps_missing_sides(self):
        template = Path(__file__).with_name("layout_review.html").read_text()
        script = template.split("<script>", 1)[1].split("</script>", 1)[0]
        sites = [["Gateway", 1, 1000, 4, 2, 0, 0, 3, 1, 2, 1, 3, 2, 3]]
        wall = {
            "us": [2, 4, 1, 2, 1, 5, 4],
            "metrics": {
                metric: {"status": "same_openings", "pro": [2, 1, 0, 2, 1, 5, 2]}
                for metric in ("depot", "contact", "gap")
            },
        }

        def game(name, matchup, **extra):
            return {
                "name": name,
                "matchup": matchup,
                "enemy": "Opp",
                "map": "Pylon",
                "time": "2026-12-26",
                "outcome": "win",
                "opening": "Standard",
                "against": "Rush",
                "id": "1",
                "key": "1-1",
                **extra,
            }

        gateway = {
            "kind": "Gateway",
            "tick": 1000,
            "finished": False,
            "all": {"games": 5, "counts": {"Gateway": 5}, "finished": {"Gateway": 4}},
            "same": {"games": 0, "counts": {}, "finished": {}},
        }

        def shape(status):
            return {
                "layout": {
                    "status": status,
                    "contacts": {"Gateway + Pylon": 1344},
                    "pro_contacts": {"Gateway + Pylon": 0.25, "Pylon + Pylon": 0.5},
                    "us": {"touching_pair": True, "chain": False, "one_tile_gap": True},
                    "pro": {"touching_pair": 0.75, "chain": 0.25, "one_tile_gap": 0},
                }
            }

        payload = {
            "games": [
                game(
                    "Mothman-X",
                    "PvZ",
                    sites=sites,
                    wall=wall,
                    choices=[gateway],
                    geometry=shape("same_openings"),
                ),
                game("Mothman-X", "PvZ"),
                game("Mothman-XR", "PvZ", sites=sites, wall_opening=wall),
                game("Mothman-XR", "TvZ", wall_opening=wall, map="Ley Lines"),
                game("Mothman-P", "PvT", sites=sites, geometry=shape("wider")),
                game("Mothman-PR", "PvZ", sites=sites, enemy="Mothman-T"),
                game("Mothman-XC", "PvZ"),
            ],
            "requested": 7,
            "uploads": {
                "since": {
                    "Mothman-X": "2026-12-25T23:00:00Z",
                    "Mothman-XR": "2026-12-26T01:00:00Z",
                },
                "through": "2026-12-27T00:00:00Z",
            },
            "training": 3,
            "unknown": {},
            "errors": [],
        }
        subprocess.run(
            ["node"],
            input="""
const assert=require('node:assert/strict');
const elements={};
const defaults={account:'active',period:'recent',pool:'external',
 ordinal:'1',phase:'early','wall-phase':'wall_opening'};
const document={
 getElementById(id){return elements[id]??={value:defaults[id]??'',add(){}};},
 addEventListener(){}
};
const Option=function(){};
"""
            + script.replace("/*DATA*/", json.dumps(payload))
            + r"""
const rows=id=>Array.from(elements[id].innerHTML.matchAll(/<tr class=".*?">(.*?)<\/tr>/g),
 x=>Array.from(x[1].matchAll(/<td>(.*?)<\/td>/g),m=>m[1]));
const find=(id,race,matchup,profile,account)=>rows(id).find(
 r=>r[0]===race&&r[1]===matchup&&r[2]===profile&&(!account||r[3]===account));
const profiles='comparison-profiles',accounts='comparison-accounts';
const filter=(id,value)=>{elements[id].value=value;render();};
// Weight the pro rates by our exposure, even when their observations
// are concentrated in the other matchup of this race.
const guard=(ours,n,pro,m)=>({us:[0,0,0,0,0,n,ours],
 metrics:{gap:{status:'same_openings',pro:[0,0,0,0,0,m,pro]}}});
assert.match(wallRows('P',[guard(1,1,90,90),guard(0,9,0,1)])[0][3],
 /^10.0 .*10.0.*2 sides, 10 obs/);
const shapeRow=m=>find('geometry-table','Protoss',m,'Standard');
assert.equal(shapeRow('All matchups')[3],'1/3');
assert.equal(shapeRow('PvZ')[3],'1/2');
assert.match(shapeRow('PvZ')[5],/^0.0 .*25.0/);
assert.equal(shapeRow('PvZ').at(-1),'N/A');
assert.equal(shapeRow('PvT')[5],'-');
const types=()=>rows('contact-pairs').filter(r=>r[1]==='PvZ');
assert.equal(types()[0][3],'Gateway + Pylon');
assert.match(types()[0][5],/^100.0 .*25.0/);
assert.match(types()[0].at(-1),/1-1.html#t60/);
assert.equal(types()[1][4],'0/1');
filter('geometry-context','wider');
assert.equal(types().length,0);
assert.equal(shapeRow('PvT')[3],'1/1');
assert.equal(shapeRow('PvZ')[3],'0/2');
filter('geometry-context','same_openings');
const opening=()=>find('choice-table','Protoss','PvZ','Standard');
assert.match(opening()[5],/Gateway.*0 finished/);
assert.match(opening()[6],/Gateway.*4 finished/);
assert.equal(opening()[7],'5');
filter('context','same');
assert.equal(opening()[3],'Rush');
assert.equal(opening()[7],'0');
filter('step','1');
assert.deepEqual(rows('choice-table'),[]);
const standardRow=find(profiles,'Protoss','PvZ','Standard');
const rushRow=find(profiles,'Protoss','PvZ','Rush');
assert.deepEqual(standardRow.slice(3,5),['1/2','1/1']);
assert.equal(standardRow.at(-1),'Missing (0/2)');
assert.deepEqual(standardRow.slice(-4,-1),['N/A','N/A','N/A']);
assert.equal(find(profiles,'Protoss','All matchups','Standard')[3],'2/3');
assert.match(rushRow.at(-1),/1\/1 sampled.*80.0.*40.0/);
assert.ok(find(accounts,'Protoss','PvZ','Standard','Mothman-X'));
assert.ok(find(accounts,'Protoss','PvZ','Rush','Mothman-XR'));
assert.ok(find(accounts,'Terran','TvZ','Rush','Mothman-XR'));
assert.ok(!rows(accounts).some(r=>r[3]==='Mothman-PR'||r[3]==='Mothman-XC'));
filter('wall-phase','wall');
assert.match(find(profiles,'Protoss','PvZ','Standard').at(-1),/1\/2 sampled/);
assert.equal(find(profiles,'Protoss','PvZ','Rush').at(-1),'Missing (0/1)');
filter('building','Barracks');
assert.deepEqual(find(profiles,'Protoss','PvZ','Standard').slice(3,5),['0/2','0/0']);
assert.match(find(profiles,'Protoss','PvZ','Standard').at(-1),/1\/2 sampled/);
filter('match','TvZ');
assert.equal(rows(profiles).length,2);
assert.ok(rows(profiles).every(r=>r[0]==='Terran'&&r[2]==='Rush'));
filter('level','Pylon');
assert.deepEqual(rows(profiles),[]);
assert.deepEqual(rows(accounts),[]);
filter('match','PvZ');
filter('account','Mothman-X');
assert.ok(rows(accounts).length&&rows(accounts).every(r=>r[3]==='Mothman-X'));
filter('account','');
const legacy=find(accounts,'Protoss','PvZ','Other','Mothman-XC');
assert.equal(legacy[4],'0/1');
assert.equal(legacy.at(-1),'Missing (0/1)');
filter('period','upload');
assert.deepEqual(rows(accounts).map(r=>r[3]),['Mothman-X','Mothman-X']);
assert.equal(inPeriod({name:'Mothman-X',time:'2026-12-27T00:00:01Z'},'upload'),false);
""",
            text=True,
            check=True,
        )

    def test_first_producer_can_defend_a_later_expansion(self):
        def sample(sha, split="train", *, done=60, x=25):
            game = scene()
            game["buildings"].append([40, 1, "CommandCenter", x, 10, done, None, 10])
            return dict(placement(game, 1), sha=sha, side=1, split=split)

        us = sample("us", "ladder", x=42)
        missing = sample("missing", "ladder", done=None)
        unknown = sample("unknown")
        us["against"] = unknown["against"] = "Unknown"
        attach(
            [
                us,
                missing,
                unknown,
                sample("late", done=OPEN + 1),
                sample("proxy", x=160),
                sample("peer"),
                sample("peer"),
            ]
        )
        self.assertIsNone(missing["second_hall"])
        self.assertFalse(us["second_hall"]["nearer"])
        peers = us["second_hall"]["peers"]
        self.assertEqual({p["key"][0] for p in peers}, {"unknown", "peer"})
        self.assertEqual(len(peers), 2)
        self.assertTrue(all(p["nearer"] and not p["same"] for p in peers))

    def test_random_practice_checks_both_arms_and_only_opening_training_evidence(self):
        with (
            tempfile.TemporaryDirectory() as tmp,
            patch("layout_drills.decode", return_value=scene()),
        ):
            root = Path(tmp)
            directory = root / "Mothman-X"
            directory.mkdir()
            pair = {"profile": directory.name, "race": "Terran", "opponent": "Zerg"}
            for arm, key in (("previous", "before"), ("candidate", "after")):
                sha = hashlib.sha256(arm.encode()).hexdigest()
                (directory / f"{arm}.SC2Replay").write_bytes(arm.encode())
                (directory / f"{arm}.json").write_text(
                    json.dumps({"player_id": 1, "replay_sha256": sha})
                )
                pair[key] = {"replay": sha}
            training = placement(scene(), 1)
            training["depots"][0]["switches"].append([OPEN + 1, True])
            reference = root / "layouts.json"
            reference.write_text(
                json.dumps(
                    {
                        "games": [
                            dict(
                                training,
                                sha=str(i),
                                side=1,
                                split="train" if i < 3 else "validation",
                            )
                            for i in range(4)
                        ]
                    }
                )
            )
            report = practice_layouts(root, [pair], reference)
            self.assertEqual(
                [g["arm"] for g in report["games"]], ["previous", "candidate"]
            )
            self.assertEqual(
                {p["sha"] for p in report["opening_peers"]}, {"0", "1", "2"}
            )
            for g in report["games"]:
                self.assertEqual(g["matchup"], "TvZ")
                self.assertEqual(g["wall_opening"]["depot"]["status"], "same_openings")
                self.assertNotIn("wall", g)
                for pro in report["opening_peers"]:
                    self.assertEqual(pro["activity"], g["activity"])
            pressure = [{"excluded": "TimeoutExpired"}]
            for arm, key in (("previous", "baseline"), ("candidate", "candidate")):
                path = directory / f"{arm}.json"
                guest = json.loads(path.read_text())
                path.write_text(json.dumps({"guest": guest, "host": {"player_id": 2}}))
                pressure.append(
                    {
                        "arm": key,
                        "attempt": 1,
                        "replay": str(path.with_suffix(".SC2Replay")),
                        "replay_sha256": guest["replay_sha256"],
                    }
                )
            short = review_layouts(pressure, "TvZ", reference, 6)
            self.assertEqual(short["until"], 6)
            self.assertEqual(
                [g["arm"] for g in short["games"]], ["baseline", "candidate"]
            )
            self.assertEqual(len(short["opening_peers"]), 3)
            for item in short["games"] + short["opening_peers"]:
                self.assertEqual(item["activity"], activity(training, until=6))
            for arm in ("previous", "candidate"):
                path = directory / f"{arm}.json"
                path.write_text(json.dumps(json.loads(path.read_text())["guest"]))
            with self.assertRaisesRegex(ValueError, "Unexpected matchup"):
                practice_layouts(root, [dict(pair, race="Zerg")], reference)
            (directory / "candidate.SC2Replay").write_text("changed")
            with self.assertRaisesRegex(ValueError, "Changed practice replay"):
                practice_layouts(root, [pair], reference)

    def test_live_timing_separates_exact_benchmarks_from_spatial_peers(self):
        def replay(sha, *, split="train", side=1, delay=0):
            game = scene()
            game["end"] = 700
            game["buildings"] = [
                [0, 1, "CommandCenter", 10, 10, 0, None, 9],
                [1, 1, "SupplyDepot", 17, 10, 4, None, 5],
                [10 + delay, 1, "Barracks", 19, 10, 25 + delay, None, 6],
                [50, 1, "Barracks", 24, 10, 80, None, 10],
                [90, 1, "SupplyDepot", 22, 10, 110, None, 7],
                [110, 1, "Refinery", 14, 13, 150, None, 11],
                [160, 1, "Barracks", 26, 10, 190, None, 12],
            ]
            return dict(
                placement(game, 1),
                sha=sha,
                split=split,
                side=side,
                name="Mothman-XR",
                id=1,
                key="1-1",
                outcome="WIN",
                time="2026",
                enemy="Other",
            )

        local = replay("local", split="ladder")
        other_plan = replay("other-plan")
        other_plan["locations"][2]["kind"] = "Factory"
        other_plan["locations"][2]["tick"] = 2
        different_future = replay("future")
        different_future["locations"][2]["kind"] = "Factory"
        other_stage = replay("other-stage")
        other_stage["locations"][5]["tick"] = 2
        other_site = replay("other-site")
        other_site["locations"][1]["lateral"] += 6
        other_role = replay("other-role")
        other_role["locations"][1]["base"] = (22.5, 27.5)
        unknown = replay("unknown-opponent")
        unknown["against"] = "Unknown"
        simultaneous = replay("simultaneous")
        simultaneous["locations"][4]["tick"] = simultaneous["locations"][1]["tick"]
        matchup = replay("other-matchup")
        matchup["matchup"] = "TvP"
        incomplete = replay("incomplete")
        incomplete["locations"][1]["completed"] = None
        sparse = replay("sparse", split="ladder")
        sparse["locations"][2]["kind"] = "Factory"
        sparse["locations"][2]["tick"] = 2
        mixed = replay("mixed", split="ladder")
        mixed["against"] = "Unknown"
        games = [
            local,
            sparse,
            mixed,
            replay("a", delay=5),
            replay("a", side=2),
            replay("b"),
            replay("c"),
            replay("held-out", split="validation"),
            other_plan,
            different_future,
            other_stage,
            other_site,
            other_role,
            unknown,
            simultaneous,
            matchup,
            incomplete,
        ]
        attach(games)
        timing = local["timing"]
        self.assertEqual(timing["stages"], (0, 1))
        self.assertEqual(timing["interval"], 6)
        self.assertEqual(
            [(p["sha"], p["side"], p["interval"]) for p in timing["peers"]],
            [("a", 1, 11), ("b", 1, 6), ("c", 1, 6), ("future", 1, 6)],
        )
        self.assertIn("pro", local["locations"][1])
        self.assertEqual([p["sha"] for p in sparse["timing"]["peers"]], ["other-plan"])
        self.assertEqual(local["timing_status"], "matched")
        self.assertEqual(sparse["timing_status"], "sparse")
        self.assertEqual(mixed["timing_status"], "matched_mixed")
        self.assertEqual(mixed["timing"]["same_opponent_peers"], 0)
        self.assertIn("unknown-opponent", [p["sha"] for p in mixed["timing"]["peers"]])
        self.assertIsNone(opening_timing(incomplete))
        payload = cards({"games": games, "requested": 3, "errors": []})
        self.assertEqual(payload["games"][0]["matchup"], "TvZ")
        self.assertEqual(payload["games"][0]["timing"], timing)
        self.assertEqual(payload["games"][0]["choices"], local["choices"])
        self.assertEqual(payload["games"][1]["timing_status"], "sparse")

    def test_live_timing_uses_hatchery_start_even_if_pool_started_first(self):
        game = placement(scene(), 1)
        game["matchup"] = "ZvT"
        pool, hatchery = game["locations"][:2]
        pool.update(kind="SpawningPool", tick=3, completed=20)
        hatchery.update(kind="Hatchery", tick=7, completed=25)
        timing = opening_timing(game)
        self.assertEqual(timing["anchor"], 7)
        self.assertEqual(timing["production"], 3)
        self.assertEqual(timing["interval"], -4)

    def test_first_producer_comparison_relaxes_site_and_order(self):
        def replay(sha, *, split="train", side=1, x=19, tick=20, done=30):
            game = scene()
            game["buildings"] = [
                [0, 1, "CommandCenter", 10, 10, 0, None, 9],
                [8, 1, "SupplyDepot", 17, 10, 10, None, 5],
                [tick, 1, "Barracks", x, 10, done, None, 6],
                [OPEN + 50, 1, "Barracks", 22, 10, OPEN + 70, None, 7],
            ]
            return dict(
                placement(game, 1),
                sha=sha,
                split=split,
                side=side,
                name="Us",
                id=1,
                key="1-1",
                outcome="WIN",
                time="2026",
                enemy="Other",
            )

        local = replay("local", split="ladder")
        # The first site was cancelled and its foundation preceded the Depot.
        far = replay("far", x=58, tick=3, done=None)
        far["map"] = "Away LE"
        same_map = replay("same-map", tick=18)
        duplicate = replay("same-map", side=2, tick=30)
        sparse = replay("sparse", split="ladder", tick=OPEN + 10)
        late = replay("late", tick=OPEN + 12)
        unknown = replay("unknown", split="ladder")
        unknown["opening"] = "Unknown"
        missing = replay("missing", split="ladder")
        missing["locations"] = [
            b for b in missing["locations"] if b["kind"] != "Barracks"
        ]
        different_own = replay("different-own")
        different_own["opening"] = "Unknown"
        different_own["locations"][0]["tick"] = 20
        different_enemy = replay("different-enemy")
        different_enemy["against"] = "Hatchery first"
        different_enemy["locations"][0]["tick"] = 20
        different_matchup = replay("different-matchup")
        different_matchup["matchup"] = "TvP"
        held_out = replay("held-out", split="validation")
        games = [
            local,
            sparse,
            missing,
            unknown,
            same_map,
            duplicate,
            far,
            replay("another", tick=24),
            late,
            different_matchup,
            different_own,
            different_enemy,
            held_out,
        ]
        attach(games)
        comparison = local["producer_timing"]
        self.assertEqual(local["producer_timing_status"], "matched")
        self.assertEqual(local["timing_status"], "sparse")
        self.assertEqual(comparison["kind"], "Barracks")
        self.assertEqual(comparison["phase"], "early")
        self.assertEqual(comparison["same_map"], 2)
        self.assertEqual(
            [(p["sha"], p["side"], p["tick"]) for p in comparison["peers"]],
            [("another", 1, 24), ("same-map", 1, 18), ("far", 1, 3)],
        )
        self.assertEqual(comparison["pro"]["tick"], 15)
        self.assertEqual(comparison["delta"]["tick"], 5)
        self.assertEqual(comparison["delta"]["distance"], -13)
        self.assertLess(comparison["delta"]["forward"], 0)
        self.assertEqual(sparse["producer_timing_status"], "sparse")
        self.assertEqual(sparse["producer_timing"]["phase"], "later")
        self.assertEqual(
            [p["sha"] for p in sparse["producer_timing"]["peers"]], ["late"]
        )
        self.assertIsNone(sparse["producer_timing"]["pro"])
        self.assertIsNone(sparse["producer_timing"]["delta"])
        self.assertEqual(missing["producer_timing_status"], "missing_producer")
        self.assertIsNone(missing["producer_timing"])
        self.assertEqual(unknown["producer_timing_status"], "unknown_opening")
        self.assertFalse(unknown["producer_timing"]["peers"])
        payload = cards({"games": games, "requested": 4, "errors": []})
        rendered = payload["games"][0]
        self.assertEqual(rendered["producer_timing_status"], "matched")
        self.assertEqual(rendered["producer_timing"]["peer_count"], 3)
        self.assertNotIn("peers", rendered["producer_timing"])
        self.assertEqual(rendered["timing_status"], "sparse")

    def test_timing_requires_the_verified_replay_side_and_actual_deployment(self):
        def entry(sha, side, split):
            return dict(placement(scene(), 1), sha=sha, side=side, split=split)

        def row(game, matched):
            return dict(game, context={"prefix": matched}, id="T-v-Z", book="TvZ")

        us = entry("local", 1, "drill")
        other = entry("a", 1, "validation")
        reference = entry("a", 2, "validation")
        proxy = entry("b", 1, "validation")
        proxy["locations"][1]["forward_proxy"] = True
        sides = [us, other, reference, proxy, entry("a", 2, "train")]
        verified = [row(other, False), row(reference, True), row(proxy, True)]
        result = list(
            opening_pairs(
                sides, [row(us, True), row(us, False)], verified, "validation"
            )
        )
        self.assertEqual(
            [(p["sha"], p["side"]) for p in result[0]["peers"]], [("a", 2)]
        )
        self.assertEqual(result[1]["peers"], [])
        self.assertIn("no comparison", list(timing_table(result))[-1])
        # A cancelled first site cannot be replaced by a later one.
        us["locations"][0]["completed"] = None
        self.assertIsNone(first_pair(us))

    def test_opening_intervals_preserve_race_specific_order(self):
        for match, anchor, producer, expected in [
            ("TvP", "SupplyDepot", "Barracks", 12),
            ("PvZ", "Pylon", "Gateway", 12),
            ("ZvZ", "Hatchery", "SpawningPool", 16),
        ]:
            game = placement(scene(), 1)
            game["matchup"] = match
            game.update(sha="a", side=1)
            a, b = game["locations"][:2]
            game["locations"] = [a, b]
            a.update(kind=anchor, tick=1, completed=5)
            b.update(kind=producer, tick=17, completed=20)
            self.assertEqual(first_pair(game)["interval"], expected)
            self.assertEqual(first_pair(game)["production"], 17)
        b["tick"] = 0
        self.assertEqual(first_pair(game)["interval"], -1)

    def test_geometry_keeps_the_split_but_allows_different_production_sequences(self):
        alternate = {"split": "validation", "sha": "a", "sides": [{"prefix": False}]}
        train = {"split": "train", "sha": "b"}
        refs = [alternate, train]
        self.assertEqual(layout_cohort(refs, [], "validation"), [alternate])
        with self.assertRaises(ValueError):
            layout_cohort(refs, [train], "validation")
        with self.assertRaises(ValueError):
            layout_cohort(refs + [alternate], [], "train")

    def test_tracker_faces_lift_and_depot_state(self):
        g = placement(scene(), 1)
        a, b, c, d = g["locations"]
        self.assertEqual(b["point"], (19.5, 10.5))
        self.assertEqual(a["faces"], 0)
        self.assertEqual(b["faces"], 1)
        self.assertTrue(c["chain"])
        self.assertEqual(d["n"], 2)
        self.assertEqual(b["until"], 10)
        self.assertEqual(d["faces"], 2)
        self.assertEqual(activity(g)[:5], [2, 1, 1, 2, 1])
        self.assertEqual(g["opening"], "Barracks first")
        self.assertEqual(g["against"], "Pool first")
        self.assertEqual(g["unknown"], {"CreepTumor": 1})

    def test_guard_requires_coincident_evidence(self):
        game = scene()
        game["buildings"] = [
            [1, 1, "Gateway", 10, 10, 2, None, 1],
            [1, 1, "Gateway", 14, 10, 2, None, 2],
        ]
        game["positions"] = [[5, 2, "Zergling", 13, 12], [6, 1, "Zealot", 12, 10]]
        self.assertEqual(activity(placement(game, 1))[-1], 0)
        game["positions"].append([6, 2, "Zergling", 13, 12])
        self.assertEqual(activity(placement(game, 1))[-1], 1)

    def test_gap_sample_counts_once_when_bounded_on_both_axes(self):
        game = scene()
        game["buildings"] = [
            [1, 1, "Pylon", x, y, 2, None, i]
            for i, (x, y) in enumerate(((11, 10), (14, 11), (13, 9), (12, 12)))
        ]
        game["positions"] = [
            [6, 2, "Zergling", 12, 14],
            [6, 1, "Zealot", 12, 10],
            [6, 2, "Zergling", 13, 14],
        ]
        observed = placement(game, 1)["guards"]
        self.assertEqual(
            [row for row in observed if row[1] == (12, 10)], [[6, (12, 10), "Zealot"]]
        )

    def test_geometry_matches_full_windows_and_distinct_exposed_games(self):
        def side(sha, **extra):
            replay = scene()
            replay["end"] = OPEN
            return {
                **placement(replay, 1),
                "sha": sha,
                "side": 1,
                "split": "train",
                **extra,
            }

        trial = side("us", split="ladder")
        # Only two eligible peers despite another side, matchup and shorter game.
        games = [
            trial,
            side("a"),
            side("b"),
            side("b", side=2),
            side("c", matchup="TvP"),
            side("early", end=OPEN - 1),
            side("empty", locations=[]),
        ]
        attach(games)
        self.assertEqual(trial["geometry"]["layout"]["status"], "sparse")
        games.append(side("other", against="Another opening"))
        attach(games)
        layout = trial["geometry"]["layout"]
        self.assertEqual(layout["status"], "wider")
        self.assertEqual(len(layout["peers"]), 3)
        self.assertTrue(layout["us"]["chain"])
        self.assertEqual(layout["contacts"], {"Barracks + SupplyDepot": 5})
        self.assertEqual(layout["pro_contacts"], {"Barracks + SupplyDepot": 1.0})
        games.append(side("third", depots=[]))
        attach(games)
        self.assertEqual(trial["geometry"]["layout"]["status"], "same_openings")
        self.assertAlmostEqual(
            trial["geometry"]["depot"]["pro"]["first_lower_adjacent"], 2 / 3
        )
        attach(games, wall_windows={"wall_opening": 5})
        self.assertFalse(trial["geometry"]["layout"]["us"]["chain"])
        self.assertFalse(trial["geometry"]["depot"]["us"]["first_lower_adjacent"])

    def test_comparison_never_crosses_race_split_or_replay(self):
        g = placement(scene(), 1)

        def side(key, split="train", matchup="TvZ", player=1):
            return {
                **placement(scene(), 1),
                "sha": key,
                "split": split,
                "matchup": matchup,
                "side": player,
            }

        trial = side("local", "ladder")
        trial.update(
            name="Mothman-X", id=1, key="1-1", outcome="WIN", time="2026", enemy="guest"
        )
        peers = [
            side("a"),
            side("b"),
            side("b", player=2),
            side("c", "validation"),
            side("d", matchup="TvP"),
        ]
        games = [trial, *peers]
        attach(games)
        self.assertEqual(len(trial["peers"]), 2)
        self.assertNotIn("pro", trial["locations"][0])
        extra = side("e")
        extra["locations"][1]["forward_proxy"] = True
        games.append(extra)
        attach(games)
        self.assertEqual(
            trial["locations"][0]["pro"]["distance"], g["locations"][0]["distance"]
        )
        self.assertNotIn("pro", trial["locations"][1])
        info = cards({"games": games, "requested": 1, "errors": []})
        self.assertEqual(info["games"][0]["sites"][0][-1], 3)
        self.assertEqual(
            info["games"][0]["wall"]["metrics"]["depot"]["pro"], activity(g)
        )
        extra["locations"][0]["base"] = (21.5, 20.5)
        attach(games)
        self.assertEqual(len(trial["locations"][0]["peers"]), 2)
        self.assertNotIn("pro", trial["locations"][0])

    def test_wall_comparison_matches_exposure_and_separates_openings(self):
        def replay(sha, **data):
            return dict(placement(scene(), 1), sha=sha, side=1, split="train") | data

        trial = replay(
            "local",
            split="ladder",
            name="Mothman-T",
            id=1,
            key="1-1",
            outcome="WIN",
            time="2026",
            enemy="Somebody",
            guards=[[8, (7, 9), None]],
        )
        absent = replay("absent", contacts=[])
        # The sampled wall can reach past high-ranked games with no observations.
        unsampled = [replay(f"empty-{i}", contacts=[], guards=[]) for i in range(9)]
        a, b = replay("near-a"), replay("near-b")
        same_replay = replay("near-b", side=2)
        wider = replay("wider", against="Hatch first")
        wrong_matchup = replay(
            "different-matchup", matchup="TvP", guards=trial["guards"]
        )
        held_out = replay("held-out", split="validation", guards=trial["guards"])
        sampled = replay(
            "one-gap",
            guards=trial["guards"],
            end=OPEN + 30,
            contacts=[[OPEN + 1, (17, 11), False]],
        )
        games = [
            trial,
            absent,
            *unsampled,
            a,
            b,
            same_replay,
            wider,
            wrong_matchup,
            held_out,
            sampled,
        ]
        attach(games)
        self.assertEqual(trial["wall"]["depot"]["status"], "same_openings")
        self.assertEqual(
            trial["wall"]["contact"],
            {
                "status": "same_openings",
                "peers": [["near-a", 1], ["near-b", 1], ["one-gap", 1]],
            },
        )
        self.assertEqual(
            trial["wall_opening"]["contact"],
            {
                "status": "wider",
                "peers": [["near-a", 1], ["near-b", 1], ["wider", 1]],
            },
        )
        self.assertEqual(
            trial["wall"]["gap"], {"status": "sparse", "peers": [["one-gap", 1]]}
        )
        sampled["contacts"] = []
        attach(games)
        self.assertEqual(
            trial["wall"]["contact"],
            {
                "status": "wider",
                "peers": [["near-a", 1], ["near-b", 1], ["wider", 1]],
            },
        )
        info = cards({"games": games, "requested": 1, "errors": []})["games"][0]
        self.assertEqual(info["wall"]["metrics"]["contact"]["pro"][3:5], [2, 1])
        self.assertEqual(info["wall"]["metrics"]["gap"]["pro"], [])

        trial.update(split="practice", guards=[], against="Unknown")
        attach(games, subject="practice")
        self.assertEqual(trial["wall"]["gap"], {"status": "no_sample", "peers": []})
        self.assertEqual(trial["wall"]["depot"]["status"], "wider")
        self.assertEqual(trial["timing_status"], "matched_mixed")

    def test_early_door_activity_caps_all_observations(self):
        game = placement(scene(), 1)
        self.assertEqual(activity(game, until=6), [1, 1, 0, 1, 1, 0, 0])
