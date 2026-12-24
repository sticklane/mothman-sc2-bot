"""Check mining and both armies when a second raid reaches the expansion."""

from math import dist

from expansion_raid import MAP, WAVES, groups, scenario
from front_drill import checked_front, run_cases

SETTINGS = {"arena": MAP, "seed": 6791, "race": "Terran"}
SECOND = 600
LIMIT = 1120
CASES = ["rest", *WAVES]


def waves(key):
    spec = scenario("growth")
    # With the full six Marines the distant Hatchery can die before the
    # second exchange finishes. Leave one Reaper and three Marines there.
    for w in spec["front"]:
        if w["ally"] and w["kind"] == 48 and w["tick"] == 144:
            w["count"] = 3
    if key != "rest":
        for kind, count, x, y in WAVES[key]:
            spec["front"].append(
                {
                    "kind": kind,
                    "count": count,
                    "tick": SECOND,
                    "ally": False,
                    "dx": x - spec["home"][0],
                    "dy": y - spec["home"][1],
                }
            )
    return spec


def score(side, game, frames, checkpoints):
    opening = [f for f in frames if f["tick"] <= 168]
    miners, away = groups(opening, "growth", forward=4)

    def own(frame, kind):
        return [u for u in frame["units"] if not u[1] and u[2] == kind]

    halls = [u for u in own(opening[-1], 18) if dist(u[3:5], (96.5, 25.5)) <= 1]
    if len(halls) != 1:
        raise ValueError("missing natural")
    tag = halls[0][0]
    end = frames[-1]
    hp = next((u[5] for u in own(end, 18) if u[0] == tag), 0)
    samples = {f["tick"]: f for f in frames}
    jobs = {}
    for c in checkpoints:
        if c["tick"] in (448, 896, LIMIT):
            tick = c["tick"]
            if tick in jobs or tick not in samples:
                raise ValueError("invalid mining checkpoint")
            present = any(u[0] == tag for u in own(samples[tick], 18))
            jobs[tick] = next(
                (b["assigned"] for b in c["bases"] if b["base"] == tag), None
            )
            if present != (jobs[tick] is not None):
                raise ValueError("inconsistent natural census")
    if set(jobs) != {448, 896, LIMIT} or checkpoints[-1]["tick"] != LIMIT:
        raise ValueError("missing mining checkpoint")

    def losses(kind):
        return [t for t, s, k, *_ in game["kills"] if s == side and k == kind]

    # The second wave spawns after the observation at SECOND.
    dead = losses("SCV")
    workers = own(end, 45)
    if len(workers) != checkpoints[-1]["workers"]:
        raise ValueError("worker census mismatch")
    return {
        "before": sum(t <= SECOND for t in dead),
        "after": sum(t > SECOND for t in dead),
        "workers": len(workers),
        "original_survivors": sum(u[0] in miners for u in workers),
        "assigned": jobs,
        "natural_hp": hp,
        "marines_lost": len(losses("Marine")),
        "still_forward": sum(
            u[0] in away and u[3] < 65 for u in end["units"] if not u[1]
        ),
        "lowest_seen_hatchery_hp": min(
            (u[5] for f in frames for u in f.get("units", []) if u[1] and u[2] == 86),
            default=None,
        ),
        "raiders_lost": sum(
            s != side and k in ("Reaper", "Roach", "Ravager")
            for _, s, k, *_ in game["kills"]
        ),
    }


def review(path, limit, hashes):
    host, game, frames, _ = checked_front(
        path, limit, hashes, waves(path.stem), **SETTINGS
    )
    result = score(host["player_id"], game, frames, host["checkpoints"])
    diff = host.get("shadow", {}).get("first_difference")
    result.update(
        case=path.stem,
        first_change=diff["tick"] if diff else None,
        minerals=host["score"]["collected_minerals"],
    )
    return result


if __name__ == "__main__":
    run_cases(__doc__, waves, review, **SETTINGS, cases=CASES, limits=[LIMIT])
