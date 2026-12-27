"""Check readiness, targeting and focus-fire exclusions for MicroDummy Bile."""

import runpy
import unittest
from pathlib import Path
from types import SimpleNamespace as Record


ARENA = runpy.run_path(str(Path(__file__).with_name("sc2-tactics-arena.py")))
BILE = ARENA["CORROSIVE_BILE"]
RAVAGER = ARENA["UNIT_IDS"]["ravager"]
STALKER = ARENA["UNIT_IDS"]["stalker"]


def unit(tag, kind, x, y=0, *, orders=()):
    return Record(
        tag=tag, unit_type=kind, pos=Record(x=x, y=y), radius=0.625,
        orders=[Record(ability_id=ability) for ability in orders],
    )


class QueryRows(list):
    def add(self, *, unit_tag):
        self.append(Record(unit_tag=unit_tag))


class TestDummyRavagerBile(unittest.IsolatedAsyncioTestCase):
    async def test_queries_only_eligible_casters_and_protects_the_cast(self):
        protocol = Record(Request=lambda: Record(query=Record(abilities=QueryRows())))
        busy = unit(1, RAVAGER, 0, orders=(BILE,))
        cooling = unit(2, RAVAGER, 5)
        ready = unit(3, RAVAGER, 6, orders=(23,))
        distant = unit(4, RAVAGER, 50)
        enemies = [unit(11, STALKER, 7), unit(12, STALKER, 12), unit(13, STALKER, 12, 0.4)]

        async def rpc(ws, request):
            self.assertEqual([r.unit_tag for r in request.query.abilities], [2, 3])
            return Record(query=Record(abilities=[
                Record(unit_tag=2, abilities=[Record(ability_id=23)]),
                Record(unit_tag=3, abilities=[Record(ability_id=BILE)]),
            ]))

        cast, protected = await ARENA["dummy_bile_cast"](
            [busy, cooling, ready, distant], enemies, rpc, None, protocol)
        self.assertEqual(cast, (3, 12, 12, 0))
        self.assertEqual(protected, {1, 3})

    async def test_protects_current_cast_without_contact(self):
        busy = unit(1, RAVAGER, 0, orders=(BILE,))
        idle = unit(2, RAVAGER, 1)
        cast, protected = await ARENA["dummy_bile_cast"]([busy, idle], [], None, None, None)
        self.assertIsNone(cast)
        self.assertEqual(protected, {1})

    def test_stream_keeps_optional_effect_evidence(self):
        serialize = ARENA["format_stream_jsonl_record"]
        evidence = {"casts": [{"result": 1}, {"result": 1}], "effects": [{"point": [5, 6]}]}
        self.assertEqual(serialize({"p2_ravager_bile": evidence})["p2_ravager_bile"], evidence)
        self.assertNotIn("p2_ravager_bile", serialize({}))


if __name__ == "__main__":
    unittest.main()
