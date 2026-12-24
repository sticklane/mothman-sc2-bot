import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

import pair


class SimulationWorkers(unittest.TestCase):
    def test_histogram_respects_affinity_and_does_not_scale_macro(self):
        for cpus, expected in [(8, 2), (16, 2), (24, 3), (32, 4), (96, 4)]:
            with patch("pair.available_cpus", return_value=cpus):
                self.assertEqual(pair.sim_workers("histogram"), expected)
                self.assertEqual(pair.sim_workers("macro"), 2)

    def test_arms_share_concurrency_and_keep_all_episodes_and_timeout(self):
        with TemporaryDirectory() as folder:
            root = Path(folder)
            (root / "lib").mkdir()
            (root / "lib/headless-macro-sim.rkt").write_text(
                "(define CANONICAL-MACRO-SIM-SCRIPTS '(ordinary))"
            )
            snaps = [("baseline", root), ("candidate", root)]
            with (
                patch("pair.available_cpus", side_effect=[32, 16]) as cpus,
                patch("sim_worker.simulate") as run,
                patch("pair.delta", return_value={}),
            ):
                pair.sims("histogram", snaps, root)
                cpus.assert_called_once()
                self.assertEqual(run.call_count, 2)
                for call in run.call_args_list:
                    self.assertEqual(call.kwargs["workers"], 4)
                    self.assertEqual(call.kwargs["episodes"], ["all"])
                    self.assertEqual(call.kwargs["timeout"], 900)
