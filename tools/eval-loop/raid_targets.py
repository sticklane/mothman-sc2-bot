"""Compare the defending main with the orders visible to the attacking player."""

import math
from collections import Counter

from clips import WORKERS
from mine_exposure import ATTACK, frame_units
from pair_vision import STEP, visible
from worker_routes import HALLS


def target_samples(frames, start, stop, main_tag, attacker):
    """One current order per attacking unit per sample. Never read queued targets."""
    counts = Counter()
    first_main = None
    switched = set()
    last = {}
    for tick in range(start, stop + 1, STEP):
        units = frame_units(frames[tick])
        current = {}
        for tag, u in units.items():
            if u[1] or u[2].lower().replace("-", "") != attacker:
                continue
            ability, target = u[14][0] if u[14] else (None, None)
            key = "unresolved"
            if ability in ATTACK and target:
                target &= 0xFFFFFFFF
                victim = units.get(target)
                if visible(victim) and victim[1]:
                    if target == main_tag:
                        key = "main"
                        if first_main is None:
                            first_main = tick - start
                        if last.get(tag) == "worker":
                            switched.add(tag)
                    elif victim[2] in WORKERS:
                        key = "worker"
                    elif victim[5]:
                        key = "other_structure"
                    else:
                        key = "other_unit"
            current[tag] = key
            counts[key] += 1
        last = current
    if not counts:
        raise ValueError("no attackers in attacker capture")
    return {
        "samples": dict(counts),
        "first_main": first_main,
        "worker_to_main": len(switched),
        "on_main_at_end": sum(v == "main" for v in last.values()),
    }


def main_pressure(frames, start, main, history, attackers=None, attacker=None):
    """Use the arena's destruction event, including losses after the last replay frame."""
    (tag,) = (
        tag
        for tag, u in frame_units(frames[start]).items()
        if not u[1] and u[2] in HALLS and math.dist(u[3:5], main) < 1
    )
    lost = next((e["loop"] for e in history if e["state"] == "destroyed"), None)
    end = max(frames)
    last_hit = None
    hp = None
    for tick in range(start, end + 1, STEP):
        hall = frame_units(frames[tick]).get(tag)
        if hall is None:
            if lost is None:
                raise ValueError("missing main without destruction")
            break
        if hp is not None and hall[8] < hp:
            last_hit = tick - start
        hp = hall[8]
    result = {
        "lost_loop": lost,
        "last_damage": last_hit,
        "final_hp": hp if lost is None else 0,
        "last_sample": end - start,
    }
    if attackers is not None:
        if frames.keys() != attackers.keys():
            raise ValueError("attacker and defender clocks differ")
        result["targets"] = target_samples(attackers, start, end, tag, attacker)
    return result
