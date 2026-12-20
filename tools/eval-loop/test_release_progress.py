import tempfile
import unittest
from pathlib import Path

from games import RUN_LINE, release_progress
from pair import save


class ReleaseProgressTests(unittest.TestCase):
    def test_only_the_active_trial_and_unique_completed_fixtures(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            source = root / "runs/1-screen"
            source.mkdir(parents=True)
            active = {"path": str(source), "lane": "screen"}
            release = root / "release"
            folder = release / "trials/runs" / source.name
            folder.mkdir(parents=True)
            trial = {"active": True, "baseline": "a", "candidate": "b"}
            save(release / "trial.json", trial)
            save(folder / "job.json", dict(trial, path=str(folder), source=str(source)))
            fixtures = [{"bot": "B", "opponent": "O", "map": m} for m in ("M", "N")]
            save(folder / "fixtures.json", {"matches": fixtures})

            def start(job, arm):
                return f"{RUN_LINE}{job}/{arm}/arena/runs/ladder\n"

            line = "[01/02] B(P) vs O(Z) on M -> Win (Player1Win) | 200 loops\n"
            (source / "worker.log").write_text(
                start(source, "candidate")
                + line
                + start(folder, "baseline")
                + line * 2
                + start(folder, "candidate")
                + line.replace("on M", "on X")
            )
            summary = release_progress(active, root)
            self.assertIn("Reference games finished 1/2", summary)
            self.assertIn("Challenger games finished 0/2", summary)
            self.assertNotIn("Win", summary)
            save(release / "trial.json", dict(trial, candidate="c"))
            self.assertFalse(release_progress(active, root))
            save(release / "trial.json", trial)
            (folder / "comparison.json").touch()
            self.assertFalse(release_progress(active, root))
