import unittest

from layout_choices import choice_history, match_choices


def start(kind, tick, completed=None, *, forward=False):
    return {
        "kind": kind,
        "tick": tick,
        "completed": completed,
        "forward_proxy": forward,
    }


def game(sha, *locations, **overrides):
    return {
        "sha": sha,
        "side": 1,
        "matchup": "ZvZ",
        "against": "Pool first",
        "year": 2026,
        "split": "train",
        "locations": list(locations),
        **overrides,
    }


def choice(kind, tick, finished):
    return {"kind": kind, "tick": tick, "finished": finished}


def stats(games, counts=None, finished=None):
    return {"games": games, "counts": counts or {}, "finished": finished or {}}


class LayoutChoiceTests(unittest.TestCase):
    def test_history_uses_first_expansion_or_producer_and_selected_cutoff(self):
        row = game(
            "test",
            start("RoachWarren", 40, 50),
            start("Hatchery", 0, 0),
            start("Extractor", 4, 11),
            start("SpawningPool", 20, 30, forward=True),
            start("Hatchery", 36, 48),
        )
        gas = choice("Extractor", 4, True)
        pool = choice("Forward SpawningPool", 20, False)
        assert choice_history(row, 16) == [None, gas]
        assert choice_history(row, 24) == [pool, gas, pool]
        pool = choice("Forward SpawningPool", 20, True)
        assert choice_history(row, 36) == [
            pool,
            gas,
            pool,
            choice("Hatchery", 36, False),
        ]

    def test_simultaneous_starts_stop_the_chronological_prefix(self):
        row = game(
            "tied",
            start("SpawningPool", 8, 12),
            start("Extractor", 16, 24),
            start("RoachWarren", 16, 28),
            start("Hatchery", 32, 40),
        )
        pool = choice("SpawningPool", 8, True)
        assert choice_history(row, 48) == [pool, pool]

    def test_cohorts_count_mirror_sides_and_unfinished_starts_without_future_information(
        self,
    ):
        pool = start("SpawningPool", 20, 40)
        late_pool = start("SpawningPool", 20, 90)
        gas = start("Extractor", 25, 30)
        expansion = start("Hatchery", 10, 40)
        subject = game("subject", pool, gas, split="ladder")
        mirrors = [
            game("mirror", pool, gas),
            game("mirror", late_pool, start("Extractor", 30), side=2),
        ]
        peers = [
            *mirrors,
            game("different-opening", expansion, against="Hatchery first"),
            game("beyond-cutoff", start("Hatchery", 72, 80)),
            game("validation", pool, gas, split="validation"),
            game("wrong-matchup", pool, gas, matchup="ZvP"),
            game("old", pool, gas, year=2023),
        ]
        match_choices([subject, *peers], "ladder", 64)

        initial, first, second = subject["choices"]
        expected = stats(
            2, {"Hatchery": 1, "SpawningPool": 2}, {"Hatchery": 1, "SpawningPool": 1}
        )
        assert initial["all"] == first["all"] == expected
        assert initial["same"] == stats(1, {"SpawningPool": 2}, {"SpawningPool": 1})
        assert (
            second["all"]
            == second["same"]
            == stats(1, {"Extractor": 2}, {"Extractor": 1})
        )
        assert all("choices" not in peer for peer in peers)

    def test_unknown_opponent_and_unobserved_continuation_have_empty_cohorts(self):
        pool = start("SpawningPool", 10, 20)
        hatch = start("Hatchery", 30, 40)
        subject = game("subject", pool, hatch, split="practice", against="Unknown")
        peer = game("peer", pool, against="Unknown")
        match_choices([subject, peer], "practice", 64)
        initial, first, second = subject["choices"]
        assert (
            initial["all"]
            == first["all"]
            == stats(1, {"SpawningPool": 1}, {"SpawningPool": 1})
        )
        assert (
            initial["same"]
            == first["same"]
            == second["all"]
            == second["same"]
            == stats(0)
        )
