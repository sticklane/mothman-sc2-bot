import io
import json
import unittest
from collections import Counter
from pathlib import Path
from tempfile import TemporaryDirectory

from squad_outcomes import orders, read_log, report


def unit(tag, hp=100, kind="marine"):
    return {"tag": tag, "type": kind, "hp": hp, "x": 40, "y": 42, "energy": 0}


def cmd(*actors, ability=23, target=4, point=False, queue=False, **fields):
    return dict(tags=actors, ability=ability, queue=queue, target=target, point=point, **fields)


def start(i=1, t=0, ally=1, enemy=4, **orders):
    return dict(
        event="open",
        id=i,
        frame=t,
        squad=f"s{i}",
        state="commit",
        ally=[unit(ally)],
        enemy=[unit(enemy)] if enemy else [],
        **({"proposal": [], "admitted": [], "wire": []} | orders),
    )


def end(i=1, t=180, ally=1, enemy=4):
    return {
        "event": "close",
        "id": i,
        "frame": t,
        "ally": [unit(ally, 50)],
        "enemy": [unit(enemy)] if enemy else [],
        "dead": [],
    }


def log(*events):
    return "prefix [SCBOT_STATE] other\n" + "".join(
        "2026 bot [SCBOT_SQUAD] " + json.dumps(e) + "\n" for e in events
    )


class OutcomeTests(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.file = self.root / "bot.log"

    def rows(self, *events):
        self.file.write_text(log(*events))
        return list(read_log(self.file))

    def test_automatic_contact_report_and_dashboard(self):
        import gzip

        from scorecard import contacts_panel
        from squad_outcomes import publish

        arm = self.root / "runs/123-target/candidate"
        arm.mkdir(parents=True)
        path = arm / "arena.json"
        events = [
            start(proposal=[cmd(1)], admitted=[cmd(1)], wire=[cmd(1, result=1)]),
            end(),
            start(2, 180, proposal=[cmd(1)]), end(2, 360),
            start(3, 360), end(3, 540),
            dict(start(4, 540), health_override=True), end(4, 720),
        ]
        path.write_text(json.dumps({"scenarios": [{"id": "a", "p1_hp_override_tags": [], "p1_squad_events": events}]}))
        publish(path)
        data = json.loads((arm / "contacts.json").read_text())
        self.assertEqual(data["validation"], {"complete": 3, "scripted_health": 1})
        self.assertEqual(data["independent_openings"], {
            "accepted": 1, "unconfirmed": 1, "no_proposal": 1
        })
        with gzip.open(arm / "contacts.jsonl.gz", "rt") as stream:
            rows = [json.loads(line) for line in stream]
        self.assertEqual(len(rows), 4)
        self.assertIsNone(rows[-1]["retained_hp"])
        event = {"event": "completed", "path": str(arm.parent), "lane": "target",
                     "revision": "12345678extra", "number": 45}
        log_path = self.root / "events.jsonl"
        log_path.write_text((json.dumps(event) + "\n") * 2 + "{")
        html = contacts_panel(self.root)
        self.assertEqual(html.count("Target 45"), 1)
        self.assertIn("12345678</td><td>4</td><td>3</td>", html)
        self.assertIn("runs/123-target/candidate/contacts.html", html)
        self.assertNotIn("contacts.json", html)
        page = (arm / "contacts.html").read_text()
        self.assertIn("3 of 4 contacts", page)
        self.assertIn("Scripted health", page)
        self.assertIn('download href="contacts.json"', page)

    def test_full_game_contacts_and_failed_input(self):
        from squad_outcomes import publish

        self.file.write_text(log(start(), end()))
        path = self.root / "summary.json"
        path.write_text(json.dumps({"matches": [{"our_log_path": self.file.name}]}))
        publish(path)
        report_path = self.root / "contacts.json"
        self.assertEqual(json.loads(report_path.read_text())["independent"], 1)
        report_path.unlink()
        path.write_text("bad")
        with self.assertLogs(level="ERROR"):
            publish(path)
        self.assertFalse(report_path.exists())
        self.assertFalse(list(self.root.glob("*.tmp")))

    def test_batch_split_and_exact_result(self):
        events = start(
            proposal=[cmd(2, 1, 3)],
            admitted=[cmd(2, 3), cmd(1)],
            wire=[cmd(1, result=1), cmd(3, result=False), cmd(2, result=6)],
        )
        events["ally"].extend([unit(2), unit(3)])
        self.rows(events)
        rows = {o["actor"]: o for o in orders(events)}
        self.assertTrue(all(r["exact"] for r in rows.values()))
        self.assertEqual(
            [rows[k]["results"] for k in [1, 2, 3]], [["accepted"], ["rejected"], ["unknown"]]
        )
        self.assertEqual(report(self.file)["actor_orders"]["exact_rejected"], 1)

    def test_do_not_credit_different_order(self):
        for changed in [
            cmd(1, target=5),
            cmd(1, queue=True),
            cmd(1, ability=16),
            cmd(1, target=False, point=[4, 4]),
            cmd(2),
        ]:
            with self.subTest(order=changed):
                row = start(proposal=[cmd(1)], admitted=[cmd(1)], wire=[dict(changed, result=1)])
                intended, actual = orders(row)
                self.assertFalse(intended["attempted"])
                self.assertFalse(actual["proposed"])
                self.assertFalse(actual["exact"])

    def test_merged_point_and_duplicate_proposals(self):
        a = cmd(1, target=False, point=[40.1, 50])
        b = cmd(1, target=False, point=[40.2, 50])
        original, moved = orders(start(proposal=[a], admitted=[b], wire=[dict(b, result=1)]))
        self.assertFalse(original["admitted"])
        self.assertTrue(moved["attempted"])
        (window,) = self.rows(start(proposal=[a, a], admitted=[a], wire=[dict(a, result=1)]), end())
        self.assertTrue(window["ambiguous"])
        self.assertFalse(window["orders"][0]["exact"])
        self.assertFalse(window["independent"])

    def test_proposals_without_attempts(self):
        row = start(proposal=[cmd(1), cmd(2)], admitted=[cmd(2)], wire=[cmd(3, result=1)])
        self.assertEqual(
            [x["status"] for x in orders(row)], ["proposal_only", "admitted_only", "unmatched"]
        )

    def test_bad_close_cannot_destroy_valid_start(self):
        invalid = end()
        del invalid["dead"]
        (row,) = self.rows(start(), invalid)
        self.assertEqual(row["validation"], "invalid_close")
        self.assertFalse(row["independent"])
        self.assertIsNone(row["retained_hp"])

    def test_death_vs_fog_and_healing(self):
        opened = start()
        opened["ally"].append(unit(2, 20))
        closed = end(enemy=None)
        closed["ally"].append(unit(2, 90))
        (unseen,) = self.rows(opened, closed)
        self.assertEqual(unseen["missing"], [4])
        self.assertIsNone(unseen["retained_hp"])
        closed["dead"] = [4]
        (observed,) = self.rows(opened, closed)
        self.assertTrue(observed["independent"])
        self.assertEqual(observed["retained_hp"], {"ally": 70 / 120, "enemy": 0})

    def test_changed_form_dead_and_present_and_raw_tags(self):
        for closed, expected in [
            (dict(end(), dead=[1]), "conflicting_death"),
            (dict(end(), ally=[unit(1, kind="tank")]), "changed_side_or_type"),
            (end(ally=1 + 2**32), "missing_units"),
            (end(t=0), "invalid_interval"),
        ]:
            (row,) = self.rows(start(), closed)
            self.assertEqual(row["validation"], expected)
            self.assertIsNone(row["retained_hp"])

    def test_open_censoring_and_collision(self):
        for events, expected in [
            ([start()], "missing_close"),
            ([start(enemy=None), end(enemy=None)], "one_sided"),
            ([start(), end(), end()], "duplicate_id"),
        ]:
            (row,) = self.rows(*events)
            self.assertFalse(row["independent"])
            self.assertIsNone(row["retained_hp"])
            self.assertEqual(row["validation"], expected)
            self.assertEqual(row["open"]["id"], 1)

    def test_followups_include_zero_defenders_and_do_not_create_samples(self):
        opened = start(t=10)
        opened["ally"].append(unit(2))
        action = cmd(1)
        shrink = dict(
            start(t=100, proposal=[action], admitted=[action], wire=[dict(action, result=1)]),
            event="decision",
        )
        zero = dict(start(t=190), event="decision", state="handoff", defenders=[], previous=[1])
        closed = dict(end(t=190), dead=[2])
        (row,) = self.rows(opened, shrink, closed, zero)
        first, last = row["decisions"]
        self.assertTrue(first["orders"][0]["exact_accepted"])
        self.assertEqual(last["defenders"], [])
        self.assertEqual(last["previous"], [1])
        self.assertEqual(row["retained_hp"]["ally"], 0.25)
        summary = report(self.file)
        self.assertEqual(summary["windows"], 1)
        self.assertEqual(summary["independent"], 1)
        self.assertEqual(summary["actor_orders"], {})

    def test_unobserved_worker_is_not_a_recall_and_changed_target_is_not_credit(self):
        action = cmd(1, ability=3666)
        event = dict(
            start(t=20, proposal=[action], admitted=[action], wire=[dict(action, result=1)]),
            event="decision", defenders=[], previous=[1], defense={"in_base": 3, "min_hp": 12},
        )
        self.rows(start(), event, dict(event, frame=24, ally=[]),
                  dict(event, frame=28, wire=[dict(action, target=8, result=1)]))
        counts = report(self.file)["worker_handoffs"]
        self.assertEqual(counts["transfers"], 3)
        self.assertEqual(counts["last_defenders_released"], 2)
        self.assertEqual(counts["above_hp_floor_with_enemies_in_base"], 2)
        self.assertEqual(counts["gather_accepted_with_enemies_in_base"], 1)

    def test_followup_orders_stay_separate_on_open_ended_start(self):
        def attempt(t, result, target=4):
            return dict(
                start(
                    t=t,
                    proposal=[cmd(1)],
                    admitted=[cmd(1)],
                    wire=[cmd(1, result=result, target=target)],
                ),
                event="decision",
            )

        (row,) = self.rows(start(), attempt(20, 1, 5), attempt(10, 6), attempt(30, False))
        rejected, changed, unknown = row["decisions"]
        self.assertEqual(row["validation"], "missing_close")
        self.assertEqual(rejected["orders"][0]["status"], "rejected")
        self.assertTrue(rejected["orders"][0]["exact"])
        original, wire = changed["orders"]
        self.assertFalse(original["attempted"])
        self.assertEqual(wire["status"], "unmatched")
        self.assertEqual(wire["results"], ["accepted"])
        self.assertEqual(unknown["orders"][0]["status"], "unknown")
        self.assertFalse(any(o["exact_accepted"] for d in row["decisions"] for o in d["orders"]))

    def test_followups_outside_interval_or_unrelated_id(self):
        def decision(i, tick):
            return dict(start(i, tick), event="decision")

        (row,) = self.rows(
            start(t=20), decision(1, 19), decision(1, 20), decision(2, 25), end(), decision(1, 181)
        )
        self.assertEqual([d["frame"] for d in row["decisions"]], [20])
        self.assertEqual(
            report(self.file)["issues"], {"outside_decision": 2, "unjoined_decision": 1}
        )

    def test_concurrent_windows_and_touching_boundaries(self):
        rows = self.rows(
            start(),
            start(2, 1, 2, 4),
            start(3, 2, 1, 6),
            start(4, 2, 7, 8),
            end(3, 90, 1, 6),
            end(),
            end(2, 181, 2, 4),
            end(4, 182, 7, 8),
            start(5, 180, 1, 9),
            end(5, 360, 1, 9),
        )
        self.assertEqual([r["independent"] for r in rows], [False, False, False, True, True])
        self.assertEqual(sum(r["overlap"] for r in rows), 3)

    def test_arena_ids_local_to_player_and_scenario(self):
        path = self.root / "arena.json"
        path.write_text(
            json.dumps(
                {
                    "scenarios": [
                        {
                            "id": "a",
                            "p1_squad_events": [start(), end()],
                            "p2_squad_events": [start(ally=4, enemy=1), end(ally=4, enemy=1)],
                        },
                        {"id": "b", "p1_squad_events": [start(), end()]},
                    ]
                }
            )
        )
        summary = report(self.root)
        self.assertEqual(summary["validation"], {"complete": 3})
        self.assertEqual(summary["overlap"], 2)
        self.assertEqual(summary["legacy_windows"], 3)
        self.assertEqual(summary["independent"], 1)

    def test_no_cross_file_joins_or_double_counting(self):
        self.file.write_text(log(start()) + "[SCBOT_SQUAD] {")
        other = self.root / "other.log"
        other.write_text(log(end()))
        data = {
            "matches": [
                {"our_log_path": str(p), "replay_path": "game.SC2Replay"}
                for p in [self.file, other, self.file]
            ]
        }
        (self.root / "summary.json").write_text(json.dumps(data))
        output = io.StringIO()
        summary = report(self.root, output)
        self.assertEqual(summary["logs"], 2)
        self.assertEqual(summary["validation"], Counter(missing_close=1))
        self.assertEqual(summary["issues"], Counter(invalid_event=1, orphan_close=1))
        self.assertEqual(json.loads(output.getvalue())["replay_path"], "game.SC2Replay")


if __name__ == "__main__":
    unittest.main()
