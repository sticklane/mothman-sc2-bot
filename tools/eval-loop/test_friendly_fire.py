import json
import tempfile
import unittest
from contextlib import closing
from pathlib import Path
from unittest.mock import patch

import friendly_fire as ff
import replay_archive


def unit(idx, name=b"Probe", side=1, recycle=1, **fields):
    return dict(_event="SUnitBornEvent", _gameloop=1, m_unitTagIndex=idx,
                m_unitTagRecycle=recycle, m_unitTypeName=name, m_controlPlayerId=side, **fields)


def death(idx, killer=9, recycle=1, owner=1, loop=40):
    return dict(_event="SUnitDiedEvent", _gameloop=loop, m_unitTagIndex=idx,
                m_unitTagRecycle=1, m_killerUnitTagIndex=killer, m_killerPlayerId=owner,
                m_killerUnitTagRecycle=recycle, m_x=10, m_y=12)


class FireTests(unittest.TestCase):
    def test_same_caster_trade_survives_death_and_index_reuse(self):
        events = [
            unit(9, b"Ravager"), unit(2, b"Drone"), unit(3, b"Zergling", 2),
            unit(4, b"Zergling", 2), unit(5, b"Drone"), unit(6, b"Roach", 2),
            death(9, killer=6, owner=2, loop=30), unit(9, b"Marine", 2, recycle=2),
            death(3), death(2), death(5), death(4), death(6, loop=41),
        ]
        first, second, hits = ff.report(ff.track(events))
        self.assertEqual(first, ["Ravager"])
        self.assertEqual(second, [])
        self.assertEqual(hits, [
            [40, 1, "Drone", 10, 12, "Ravager", "9.1", "2.1", 2],
            [40, 1, "Drone", 10, 12, "Ravager", "9.1", "5.1", 2],
        ])

    def test_opposing_multikills_keep_all_casualties_and_source_identities(self):
        tracker = ff.Tracker()
        victims = range(20, 32)
        events = [
            unit(9, b"Disruptor"), unit(10, b"Disruptor"),
            *(unit(i, side=2) for i in victims), unit(1, b"DisruptorPhased"),
            unit(2), unit(3, side=2), unit(4, side=2), unit(5, side=2),
            unit(6, side=2), unit(7, side=2), unit(8, side=2),
            # The projectile outlives its caster. The recycled index and
            # another Disruptor are separate sources, even on the same loop.
            death(9, killer=3, owner=2, loop=38), unit(9, b"Marine", recycle=2),
            *(death(i) for i in victims), death(1), death(2),
            death(3, killer=10), death(4, recycle=2), death(5, loop=41),
            death(6, killer=10, owner=2), death(7, killer=10), death(8, killer=99),
        ]
        for event in events:
            tracker.observe(event)
        groups = tracker.multikills()
        self.assertEqual([(g["tick"], g["killer"], g["weapon"], g["source"]) for g in groups],
                         [(40, 1, "Disruptor", "9.1"), (40, 1, "Disruptor", "10.1")])
        self.assertEqual(groups[0]["casualties"], [["Probe", f"{i}.1", 10, 12] for i in victims])
        self.assertEqual(groups[1]["casualties"], [["Probe", "3.1", 10, 12], ["Probe", "7.1", 10, 12]])
        self.assertEqual(ff.report(tracker.result())[2],
                         [[40, 1, "Probe", 10, 12, "Disruptor", "9.1", "2.1", 12]])

    def test_owner_form_and_tag_are_required(self):
        events = [
            unit(9, b"SiegeTank"), unit(1), unit(2), unit(3), unit(4, side=2),
            unit(5, side=2), death(1),
            dict(_event="SUnitTypeChangeEvent", _gameloop=41, m_unitTagIndex=9,
                 m_unitTagRecycle=1, m_unitTypeName=b"SiegeTankSieged"),
            death(2, recycle=2), death(3, owner=2),
            dict(_event="SUnitOwnerChangeEvent", _gameloop=42, m_unitTagIndex=9,
                 m_unitTagRecycle=1, m_controlPlayerId=2),
            death(4, owner=1), death(5, owner=2, loop=43), death(9, owner=2),
        ]
        self.assertEqual(ff.report(ff.track(events))[2], [
            [43, 2, "Probe", 10, 12, "SiegeTankSieged", "9.1", "5.1", 0]])

    def test_ignore_hallucinations_dummies_and_summon_expiry(self):
        events = [
            unit(9, b"Disruptor"), unit(1, m_creatorAbilityName=b"HallucinationProbe"),
            unit(2, b"InvisibleTargetDummy"), unit(3, b"DisruptorPhased"),
            unit(4, b"HighTemplar", m_creatorAbilityName=b"HallucinationHighTemplar"),
            unit(5), death(1), death(2), death(3), death(4), death(5, killer=4),
        ]
        self.assertEqual(ff.report(ff.track(events)), [["Disruptor"], [], []])
        with self.assertRaises(ValueError):
            ff.track([])

    def test_duplicate_paths_pending_and_unavailable_are_distinct_from_zero(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "runtime/play"
            with closing(replay_archive.connect(out)) as archive:
                for key in ("a", "b", "c"):
                    archive.execute("insert into games values(?,?,?,?)", (key, "ready", "", 4))
                for name in ("first", "second"):
                    archive.execute("insert into files values(?,?,?,?)", (name, 1, 2, "a"))
                archive.commit()
            with closing(ff.connect(out)) as db:
                db.execute("insert into records values('b',?,null,'missing')", (ff.VERSION,))
                db.execute("insert into records values('c',?,?,'')", (ff.VERSION, '[["Ravager"],[],[]]'))
                db.commit()
                todo = ff.pending(out, db)
                self.assertEqual([k for k, _ in todo], ["a"])
                self.assertEqual(set(todo[0][1]), {Path(tmp) / "first", Path(tmp) / "second"})
                self.assertEqual({k for k, _ in ff.pending(out, db, True)}, {"a", "b"})
            self.assertEqual(ff.publish(out), (1, 1))
            data = json.loads((out / "friendly.js").read_text().split("=", 1)[1][:-1])
            self.assertEqual(data["games"], {"c": [["Ravager"], [], []]})
            with patch("friendly_fire.tracker_tools") as tools:
                stale = Path(tmp) / "first"
                stale.write_bytes(b"replacement")
                self.assertEqual(ff.decode(("a", [stale]))[-1], "Replay contents changed")
                tools.assert_not_called()
