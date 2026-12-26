"""Summarize sampled non-Zerg town hall occupancy during a matched opening."""

from itertools import pairwise

from maxout_review import STEP, WORKER_WAIT_MINERALS


def worker_idle(host, stop):
    """Count hall-loops over [0, stop) from pre-command host checkpoints.

    A hall-loop is one completed, grounded town hall for one game loop.
    Each checkpoint represents the following four loops. Successful worker
    orders in that step count as starts, separate from observed queue occupancy.
    Gross funding uses the sampled mineral bank and supply, before reservations
    and other purchases. The longest gap may span different town halls.
    """
    race = host["race"]
    if race == "Zerg":
        return None
    if race not in {"Protoss", "Terran"}:
        raise ValueError(f"unsupported worker race {race!r}")
    if type(stop) is not int or stop <= 0 or stop % STEP:
        raise ValueError("worker idle cutoff must be a positive checkpoint tick")
    frames = host["checkpoints"][: stop // STEP + 1]
    if [frame["tick"] for frame in frames] != list(range(0, stop + STEP, STEP)):
        raise ValueError("worker idle requires complete four-loop checkpoints")

    counts = dict.fromkeys(
        (
            "completed_hall_loops",
            "order_occupied_hall_loops",
            "worker_start_hall_loops",
            "idle_hall_loops",
            "open_idle_hall_loops",
            "below_target_hall_loops",
            "below_target_open_idle_hall_loops",
            "gross_funded_below_target_idle_hall_loops",
            "gross_funded_at_target_idle_hall_loops",
        ),
        0,
    )
    longest = gap = None
    for frame, following in pairwise(frames):
        halls = frame["completed_halls"]
        idle = frame["idle_halls"]
        slots = frame["worker_slots"]
        starts = following["worker_orders"] - frame["worker_orders"]
        if not 0 <= starts <= slots <= idle <= halls:
            raise ValueError(
                f"inconsistent worker queue counts at loop {frame['tick']}"
            )
        deficit = frame["workers_wanted"] - frame["workers_committed"]
        fundable = min(
            slots,
            frame["minerals"] // WORKER_WAIT_MINERALS,
            frame["free_supply_halves"] // 2,
        )
        funded_idle = max(min(fundable, deficit) - starts, 0)
        open_idle = slots - starts
        counts["completed_hall_loops"] += STEP * halls
        counts["order_occupied_hall_loops"] += STEP * (halls - idle)
        counts["worker_start_hall_loops"] += STEP * starts
        counts["idle_hall_loops"] += STEP * (idle - starts)
        counts["open_idle_hall_loops"] += STEP * open_idle
        if deficit > 0:
            counts["below_target_hall_loops"] += STEP * halls
            counts["below_target_open_idle_hall_loops"] += STEP * open_idle
        else:
            counts["gross_funded_at_target_idle_hall_loops"] += STEP * max(
                fundable - starts, 0
            )
        counts["gross_funded_below_target_idle_hall_loops"] += STEP * funded_idle

        if funded_idle:
            if gap is None:
                gap = {"start": frame["tick"], "end": frame["tick"], "hall_loops": 0}
            gap["end"] = following["tick"]
            gap["hall_loops"] += STEP * funded_idle
            duration = gap["end"] - gap["start"]
            if longest is None or duration > longest["end"] - longest["start"]:
                longest = gap.copy()
        else:
            gap = None
    return {
        "end_loop": stop,
        "sample_step_loops": STEP,
        **counts,
        "longest_gross_funded_below_target_gap": longest,
    }
