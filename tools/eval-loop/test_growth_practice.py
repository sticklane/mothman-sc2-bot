import unittest

from growth_practice import worker_orders


class WorkerOrdersTest(unittest.TestCase):
    def test_only_accepted_orders_and_new_sites(self):
        def frame(tick, ability=1006, code=1):
            return {"tick": tick, "commands": [{"ability": ability, "code": code}]}

        frames = [frame(4), frame(8, code=8), frame(12, 524), frame(16), frame(20)]
        sites = [
            ("Nexus", 0, 0, None),
            ("Assimilator", 4, 12, None),
            ("Nexus", 8, 16, 20),
            ("Nexus", 16, None, 20),
            ("Nexus", 20, None, None),
        ]
        done, lost, pending = worker_orders("Protoss", frames, sites)
        self.assertEqual((done["previous"], done["during"], done["next"]), (4, [], 16))
        self.assertIsNone(lost["completed"])
        self.assertEqual((lost["during"], lost["next"]), ([16], 20))
        self.assertEqual((pending["during"], pending["next"]), ([20], None))
