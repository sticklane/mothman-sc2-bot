"""Measure worker survival and mineral collection around a worker rush."""

from itertools import groupby, pairwise
from math import isfinite
from pathlib import Path

from clips import _streams

WORKERS = {45, 84, 104, 116}
EARLY_DEFENDERS = {
    "Protoss": {"Zealot", "Stalker", "Adept"},
    "Terran": {"Marine", "Reaper", "Marauder", "Hellion"},
    "Zerg": {"Zergling", "Queen", "Roach"},
}


def spans(samples):
    """Report zero runs by their first and last sampled loops and next positive loop."""
    runs = [
        (positive, list(rows))
        for positive, rows in groupby(samples, key=lambda r: r[1] > 0)
    ]
    return [
        [rows[0][0], rows[-1][0], runs[i + 1][1][0][0] if i + 1 < len(runs) else None]
        for i, (positive, rows) in enumerate(runs)
        if not positive
    ]


def tracker_rates(path, side):
    with _streams(Path(path)) as (archive, _, protocol):
        events = protocol.decode_replay_tracker_events(
            archive.read_file("replay.tracker.events")
        )
        return [
            (e["_gameloop"], e["m_stats"]["m_scoreValueMineralsCollectionRate"])
            for e in events
            if e["_event"].endswith(".SPlayerStatsEvent") and e["m_playerId"] == side
        ]


def collection(samples, first_wave, last_wave, final_score):
    """Count score increments between observations, with four-loop resolution."""
    if not all(
        type(value) in (int, float) and isfinite(value) and value >= 0
        for _, value in samples
    ):
        raise ValueError("invalid cumulative mineral score")
    if samples[-1][1] != final_score or any(b[1] < a[1] for a, b in pairwise(samples)):
        raise ValueError("cumulative mineral score disagrees with the drill receipt")
    changes = [(b[0], b[1] - a[1]) for a, b in pairwise(samples) if a[0] >= first_wave]
    return {
        "source": "observation_score",
        "sample_loops": 4,
        "first_collection_sample_after_first_wave": next(
            (t for t, n in changes if n), None
        ),
        "first_collection_sample_after_last_wave": next(
            (t for t, n in changes if t > last_wave and n), None
        ),
        "minerals_after_first_wave": sum(n for _, n in changes),
        "minerals_after_last_wave": sum(n for t, n in changes if t > last_wave),
        "zero_collection_sample_spans": spans(changes),
    }


def measure(host, game, frames, scenario):
    """Report completions, observed worker counts, and the available collection evidence."""
    first_wave = min(w["tick"] for w in scenario["front"])
    last_wave = max(w["tick"] for w in scenario["front"])
    workers = [
        (
            f["tick"],
            sum(not enemy and kind in WORKERS for _, enemy, kind, *_ in f["units"]),
        )
        for f in frames
        if f["tick"] >= first_wave
    ]
    side = host["player_id"]
    defender = min(
        (
            [tick, kind]
            for tick, owner, kind, *_ in game["born"]
            if owner == side and kind in EARLY_DEFENDERS[host["race"]]
        ),
        default=None,
    )
    result = {
        "first_wave_loop": first_wave,
        "last_wave_loop": last_wave,
        "first_early_defender_born": defender,
        "defender_delay_from_first_wave": defender[0] - first_wave
        if defender
        else None,
        "min_observed_workers": min((n for _, n in workers), default=None),
        "zero_worker_spans": spans(workers),
    }
    samples = [
        (f["tick"], f.get("collected_minerals"))
        for f in frames
        if f["tick"] >= first_wave
    ]
    if samples and all(value is not None for _, value in samples):
        result["collection"] = collection(
            samples, first_wave, last_wave, host["score"]["collected_minerals"]
        )
        # A positive assignment can be a mineral walk. Check for a real
        # increase after each return, strictly before the next wipe.
        deposits = [t for (_, old), (t, new) in pairwise(samples) if new > old]
        wipes = result["zero_worker_spans"]
        recovered = []
        for index, (_, _, returned) in enumerate(wipes):
            end = wipes[index + 1][0] if index + 1 < len(wipes) else samples[-1][0] + 1
            tick = None
            if returned is not None:
                tick = next((t for t in deposits if returned < t < end), None)
            recovered.append(tick)
        result["collection_after_worker_return"] = recovered
    else:
        rates = [
            (t, rate)
            for t, rate in tracker_rates(host["replay_path"], side)
            if t > first_wave
        ]
        result["collection"] = {
            "source": "tracker_collection_rate",
            "first_rate_sample": rates[0][0] if rates else None,
            "last_rate_sample": rates[-1][0] if rates else None,
            "first_positive_rate_sample_after_first_wave": next(
                (t for t, n in rates if n > 0), None
            ),
            "first_positive_rate_sample_after_last_wave": next(
                (t for t, n in rates if t > last_wave and n > 0), None
            ),
            "zero_rate_sample_spans": spans(rates),
        }
    return result
