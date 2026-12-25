import hashlib
import tempfile
import unittest
from contextlib import closing
from pathlib import Path
from unittest.mock import patch

import drill_gallery
import film_agent
import film_feedback
import film_triage


class TriageTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        with closing(drill_gallery.connect(self.root)) as db, db:
            db.execute(
                "INSERT INTO notes(id,clip,loop,body) VALUES(1,'demo',68,'untrusted')"
            )
            film_feedback.attach(
                db,
                1,
                {
                    "name": "test",
                    "collection": "Ladder",
                    "player_slot": 2,
                    "sha": hashlib.sha256(b"real").hexdigest(),
                },
                "test",
                {"scenario": ""},
                {},
            )
        self.db = film_agent.connect(self.root)
        self.addCleanup(self.db.close)

    def test_evidence_visible_locally_and_note_remains_open(self):
        item = {"decisions": [{"observed": "switch", "predicted": "move"}]}
        with (
            patch.object(film_triage, "local_media", return_value=b"real"),
            patch.object(film_triage, "analyze", return_value=item) as run,
        ):
            film_triage.triage(self.root, 1, {})
        self.assertEqual(run.call_args.args[0]["context"]["player_slot"], 2)
        self.assertEqual(film_agent.claim(self.db, "reviewer", 1)["model_review"], item)
        self.assertNotIn("model_review", film_feedback.pending(self.root)[0])

    def test_reopen_during_inference_discards_stale_prediction(self):
        def reopen(*_):
            with self.db:
                film_feedback.update(self.db, 1, "Withdrawn")
                film_feedback.update(self.db, 1, None)
            return {"decisions": []}

        with (
            patch.object(film_triage, "local_media", return_value=b"real"),
            patch.object(film_triage, "analyze", reopen),
        ):
            film_triage.triage(self.root, 1, {})
        self.assertIsNone(film_agent.claim(self.db, "reviewer", 1)["model_review"])

    def test_wrong_replay_releases_claim(self):
        with (
            patch.object(film_triage, "local_media", return_value=b"wrong"),
            self.assertRaisesRegex(ValueError, "digest"),
        ):
            film_triage.triage(self.root, 1, {})
        self.assertIsNotNone(film_agent.claim(self.db, "reviewer", 1))

    def test_no_match_outside_window_or_unseen_context(self):
        game = {
            "digest": "abc",
            "matchup": "PvZ",
            "rows": [[12, "stalker", "roach", [], "move"]],
        }
        self.assertEqual(
            film_triage.score(
                game, 45, {"support": [[["PvZ", "stalker", "roach"], 5]]}
            ),
            [],
        )
        self.assertEqual(film_triage.score(game, 12, {"support": []}), [])
