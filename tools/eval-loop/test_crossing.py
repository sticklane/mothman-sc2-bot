import tempfile
import unittest
from pathlib import Path

from games import first_pull, pull_summary


TIMED = (
    "[SCBOT_CROSSING] f=2996 decision=allow reason=time-to-cross hall=2 lings=6 "
    "hp=1250.00 required_hp=488.26 walk_s=6.68 hatch_s=6.61 larva=0 leased=8 attacks=8"
)


class CrossingTest(unittest.TestCase):
    def test_first_assignment_and_actual_orders(self):
        waiting = TIMED.replace("decision=allow", "decision=wait")
        unassigned = TIMED.replace("leased=8 attacks=8", "leased=0 attacks=0")
        pending = TIMED.replace("attacks=8", "attacks=0")
        text = first_pull([waiting, unassigned, pending, TIMED])
        self.assertIn("At 2:13", text)
        self.assertIn("8 Drones against 6 Zerglings", text)
        self.assertIn("our Zerglings were due in 6.61s", text)
        self.assertIn("No attack order", text)
        self.assertIn("8 received attack orders", first_pull([TIMED]))

    def test_emergency_and_incomplete_evidence(self):
        urgent = TIMED.replace("time-to-cross", "health-margin").replace("1250", "300")
        self.assertIn("300.00 HP against an estimated 488.26", first_pull([urgent]))
        for line in ("", TIMED[:-1], TIMED.replace("6.61", "na"),
                     TIMED.replace("time-to-cross", "already-engaged"),
                     TIMED.replace("time-to-cross", "unknown")):
            self.assertEqual(first_pull([line]), "")

    def test_only_the_correct_log_for_each_game(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            (folder / "logs").mkdir()
            path = folder / "logs/001_match_Mothman-X.log"
            row = dict(bot1="Mothman-X", replay_path=str(folder / "replays/001_match.SC2Replay"),
                       our_log_path=str(path))
            self.assertEqual(pull_summary(folder, row), "")
            path.write_text(TIMED)
            self.assertIn("8 Drones", pull_summary(folder, row))
            self.assertEqual(pull_summary(folder, dict(row, bot1="Mothman-Z")), "")
            self.assertEqual(pull_summary(folder, dict(row, replay_path="other.SC2Replay")), "")
            path.write_text("old log")
            self.assertEqual(pull_summary(folder, row), "")
