import json
import os
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from pathlib import Path
from unittest.mock import patch

import drill_gallery
import film_agent
import film_feedback
import film_wake


class WakeTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        with closing(drill_gallery.connect(self.root)) as db, db:
            db.execute("INSERT INTO notes(id,body) VALUES(1,'untrusted text $(id)')")
            db.execute(
                "INSERT INTO feedback(note,context,basis) VALUES(1,'{}','chosen')"
            )
        self.db = film_agent.connect(self.root)
        self.addCleanup(self.db.close)
        film_wake.install(self.db)
        self.output = self.root / "calls"
        self.worker = self.root / "fake-worker"
        self.worker.write_text(f"""#!/usr/bin/python3
import os,sys,json
with open({str(self.output)!r},'a') as out:
    print(json.dumps([sys.argv[1:],os.getenv('FAKE_TOKEN'),sys.stdin.read()]),file=out)
""")
        self.worker.chmod(0o700)

    def test_worker_receives_id_only_and_only_once_across_restarts(self):
        with patch.dict(os.environ, FAKE_TOKEN="not forwarded"):
            self.assertEqual(film_wake.run_once(self.db, self.worker), 0)
        with closing(film_agent.connect(self.root)) as db:
            film_wake.install(db)
            self.assertIsNone(film_wake.reserve(db))
        self.assertEqual(json.loads(self.output.read_text()), [["1"], None, ""])
        # The worker can claim the note even after the dispatcher reserved it.
        lease = film_agent.claim(self.db, "test", 1)
        film_agent.finish(self.db, lease["token"], "release")
        self.assertIsNone(film_wake.reserve(self.db))

    def test_open_reopen_and_hourly_cap(self):
        with patch.object(film_wake.time, "time", return_value=4000):
            lease = film_agent.claim(self.db, "running", 1)
            self.assertIsNone(film_wake.reserve(self.db))
            film_agent.finish(self.db, lease["token"], "release")
            for _ in range(film_wake.MAX_PER_HOUR):
                self.assertEqual(film_wake.reserve(self.db), 1)
                with self.db:
                    film_feedback.update(self.db, 1, "Withdrawn")
                self.assertIsNone(film_wake.reserve(self.db))
                with self.db:
                    film_feedback.update(self.db, 1, None)
            self.assertIsNone(film_wake.reserve(self.db))
        with patch.object(film_wake.time, "time", return_value=7600):
            self.assertEqual(film_wake.reserve(self.db), 1)

    def test_two_dispatchers_never_reserve_the_same_note(self):
        def worker(_):
            with closing(film_agent.connect(self.root)) as db:
                return film_wake.reserve(db)

        with ThreadPoolExecutor(2) as pool:
            self.assertCountEqual(pool.map(worker, [0, 1]), [1, None])

    def test_bad_paths_rejected_and_failures_cannot_loop(self):
        with self.assertRaises(ValueError):
            film_wake.run_once(self.db, Path("worker"))
        self.worker.chmod(0o777)
        with self.assertRaises(ValueError):
            film_wake.run_once(self.db, self.worker)
        self.worker.chmod(0o700)
        self.worker.write_text("#!/bin/sh\nexit 7\n")
        self.assertEqual(film_wake.run_once(self.db, self.worker), 7)
        self.assertIsNone(film_wake.reserve(self.db))
        self.assertIn(1, film_agent.snapshot(self.db))

    def test_worker_deadline(self):
        self.worker.write_text("#!/bin/sh\nexec sleep 60\n")
        with patch.object(film_wake, "TIMEOUT", 0.1):
            self.assertEqual(film_wake.run_once(self.db, self.worker), 124)
        self.assertIsNone(film_wake.reserve(self.db))
