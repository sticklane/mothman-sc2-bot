import unittest

from pursuit_drill import PACK, identify, scenario


class PursuitTest(unittest.TestCase):
    def test_pack_excludes_existing_units_and_remote_reinforcements(self):
        samples = [{"units": []} for _ in range(48)]
        old = [20, False, 105, *PACK[0]]
        samples[10]["units"] = [old]
        samples[11]["units"] = [
            old,
            *[[tag, False, 105, *p] for tag, p in enumerate(PACK, 1)],
            [7, False, 105, 79, 57],
            [8, False, 105, 79, 56],
            [9, True, 53, 119.3, 114.73],
        ]
        self.assertEqual(identify(samples, scenario("contact")), (set(range(1, 7)), 9))
        with self.assertRaisesRegex(ValueError, "support"):
            identify(samples, scenario("support"))
        samples[47]["units"] = [[10, False, 110], [11, False, 110]]
        identify(samples, scenario("support"))
        with self.assertRaisesRegex(ValueError, "participants"):
            identify(samples, scenario("marine"))
        samples[11]["units"].pop(1)
        with self.assertRaisesRegex(ValueError, "participants"):
            identify(samples, scenario("contact"))
