"""Measure the cost of defending the mineral line even when the combat drill passes."""

import re
from collections import Counter
from functools import lru_cache
from html import escape

from clips import WORKERS
from games import document
from loop import read
from play_review import parse


def key(name):
    return name.replace("-", "").lower()


def replay_loss(game, scenario):
    # Multiple scenarios share an arena replay. Require the exact opponent wave
    # immediately before the recorded start, and a full window of tracker data.
    start, end = scenario["start_loop"], scenario["end_loop"]
    if game["end"] < end or start >= end:
        return None
    wave = Counter(
        key(n) for t, p, n, *_ in game["born"] if p == 2 and start - 4 <= t <= start
    )
    if not wave or wave != {
        key(n): count for n, count in scenario["p2_start_types"].items()
    }:
        return None
    return sum(
        p == 1 and n in WORKERS and start <= t <= end for t, p, n, *_ in game["kills"]
    )


def defenses(folder):
    games = {}
    results = {}
    for row in document(folder / "arena.json").get("scenarios", []):
        if row.get("terrain") != "mineral-line-harass" or row.get("allow_macro", True):
            continue
        workers = sum(
            n
            for unit, n in row.get("p1_start_types", {}).items()
            if unit in ("probe", "scv", "drone")
        )
        if not workers:
            continue
        loss = row.get("workers_lost")
        if loss is None:
            pattern = f"*_{row['race']}_vs_{row['enemy_race']}_b*.SC2Replay"
            matches = []
            for path in (folder / "replays").glob(pattern):
                if path not in games:
                    games[path] = parse(path)
                value = replay_loss(games[path], row)
                if value is not None:
                    matches.append(value)
            if len(matches) != 1:
                continue
            loss = matches[0]
        if 0 <= loss <= workers:
            results[row["id"]] = workers, loss, mining_summary(row, workers)
    return results


def stalled_workers(line, count, lost):
    """Count each miner once. Damage on the first new order is ambiguous."""
    pauses = line.get("pauses_after_move")
    if not isinstance(pauses, list):
        return ""
    hurt, idle = set(), {}
    for event in pauses:
        if not isinstance(event, dict):
            return ""
        tag, start, end = (event.get(k) for k in ("tag", "from_loop", "last_idle_loop"))
        if any(type(n) is not int or n < 0 for n in (tag, start, end)) or end < start:
            return ""
        if end == start:
            continue
        drops = event.get("hp_drops")
        if type(drops) in (int, float) and drops > 0:
            hurt.add(tag)
        if event.get("outcome") == "open":
            if tag in idle:
                return ""
            idle[tag] = end - start
    if len(hurt | idle.keys()) > count or len(idle) > count - lost:
        return ""
    text = f" · {len(hurt)} took damage while idle after moving" if hurt else ""
    if idle:
        seconds = max(idle.values()) / 22.4
        text += f" · {len(idle)} still idle after moving (longest {seconds:.1f}s)"
    return text


def deliveries(end, kind, miners):
    evidence = end.get(kind + "_deposits")
    if not isinstance(evidence, dict) or not miners:
        return ""
    n, loads = evidence.get("workers"), evidence.get("loads")
    if (type(n) is not int or type(loads) is not int or not 0 <= n <= miners
            or loads < n or bool(n) != bool(loads)):
        return ""
    if not n:
        return " · no delivery confirmed"
    return f" · {n} delivered ({loads} {'load' if loads == 1 else 'loads'})"


def mining_start(row, workers):
    setup = row.get("two_base_setup")
    if isinstance(setup, dict):
        parts = []
        total = 0
        for site in ("main", "natural"):
            start = setup.get(site)
            if not isinstance(start, dict) or type(start.get("workers")) is not int:
                return "Start unverified"
            count = start["workers"]
            total += count
            line = start.get("mining_line")
            details = line_start(line, row.get("start_loop"), count)
            metrics = row.get("two_base")
            end = metrics.get(site) if isinstance(metrics, dict) else None
            lost = end.get("workers_lost") if isinstance(end, dict) else None
            if type(lost) is int and 0 <= lost <= count:
                details += f" · {lost} lost" if lost < count else " · all starting workers lost"
            local = end.get("local_pickups") if isinstance(end, dict) else None
            if isinstance(local, dict):
                miners, loads = local.get("workers"), local.get("loads")
                if (type(miners) is int and type(loads) is int and 0 <= miners <= count
                        and miners <= loads and bool(miners) == bool(loads)):
                    details += f" · {miners} picked up minerals here ({loads} loads)"
                    details += deliveries(end, "local", miners)
            pickup = end.get("transfer_pickups") if isinstance(end, dict) else None
            if isinstance(pickup, dict):
                n, left = pickup.get("workers"), pickup.get("surviving")
                if type(n) is int and type(left) is int and 0 <= left <= n <= count:
                    details += f" · {n} picked up minerals at the other base"
                    if left < n:
                        details += f" ({left} survived)"
                    details += deliveries(end, "transfer", n)
            if type(lost) is int and 0 <= lost <= count:
                details += stalled_workers(end, count, lost)
            parts.append(f"{site.capitalize()} · {details}")
        return "<br>".join(parts) if total == workers else "Check worker count across both bases"
    return line_start(row.get("mining_line"), row.get("start_loop"), workers)


def line_start(line, loop, workers):
    fields = ("halls", "patches", "geysers", "expected", "workers", "mining", "loop")
    if (
        not isinstance(line, dict)
        or any(type(line.get(k)) is not int or line[k] < 0 for k in fields)
        or line["loop"] != loop
        or line["mining"] > line["workers"]
    ):
        return "Start unverified"
    details = (
        f'{line["mining"]} of {workers} starting workers mining, '
        f'{line["patches"]} patches, {line["geysers"]} geysers'
    )
    if (line["halls"], line["patches"], line["geysers"]) != (1, 8, 2):
        return f'Check layout ({line["halls"]} town halls, {details})'
    if line["workers"] != workers or line["expected"] != workers:
        return f'Check worker count ({line["mining"]} mining near the base, {workers} in drill)'
    return details


def mining_summary(row, workers):
    minerals = row.get("minerals_gathered")
    parts = [mining_start(row, workers)]
    hall = row.get("defended_hall")
    if isinstance(hall, dict):
        hp = hall.get("remaining")
        if hall.get("status") == "destroyed":
            parts.append("Town hall destroyed")
        elif isinstance(hp, (int, float)):
            parts.append(f"Town hall last seen with {hp:,.0f} HP including shields")
        if hall.get("status") == "undefended_under_fire":
            parts.append("Under fire with no armed defender able to respond")
    if isinstance(minerals, (int, float)):
        parts.append(f"{minerals:g} minerals gathered")
    if row.get("mining_uptime_basis") == "active-order":
        uptime = row.get("mining_uptime_pct")
        idle = row.get("idle_mineral_carriers_end")
        longest = row.get("max_idle_cargo_loops")
        if isinstance(uptime, (int, float)):
            parts.append(f"{uptime:g}% mining orders")
        if isinstance(idle, int):
            parts.append(f"{idle} idle with minerals at end")
        if isinstance(longest, int) and longest > 0:
            parts.append(f"longest idle spell with minerals {longest} loops")
    return "<br><small>" + " · ".join(parts) + "</small>"


@lru_cache(maxsize=256)
def paired_losses(folder, stamp):
    left, right = (defenses(folder / arm) for arm in ("baseline", "candidate"))
    rows = []
    for pair in read(folder / "comparison.json"):
        name = pair["id"]
        if pair.get("delta") is None or name not in left or name not in right:
            continue
        (size, a, income_a), (other, b, income_b) = left[name], right[name]
        if size == other:
            rows.append((name, size, a, b, pair["baseline_result"], pair["result"], income_a, income_b))
    return rows


def panel(rows):
    if not rows:
        return ""
    output = []
    for name, n, a, b, before, after, income_a, income_b in sorted(
        rows, key=lambda r: (r[2] - r[3], -r[3])
    ):
        label = (
            re.sub(r"^sc2-[a-z]+-[a-z]+[0-9]+-", "", name)
            .replace("-", " ")
            .replace("12pool", "12 pool")
        )
        output.append(
            f"<tr><td>{escape(label.capitalize())}</td><td>{escape(before)} · {a} of {n} lost{income_a}</td><td>{escape(after)} · {b} of {n} lost{income_b}</td></tr>"
        )
    return f"""<h3>What did it cost to defend the mineral line?</h3>
    <p>Check that both runs started with the same number of workers mining at a standard base. Compare minerals gathered even when both sides lose the same number of workers. The mining percentage counts active gather and return orders. A delivery requires a new load returned to a live town hall and a rise in collected minerals. Damage during a pause counts only between two idle observations after a move.</p>
    <table><thead><tr><th>Defense</th><th>Reference</th><th>Tested bot</th></tr></thead><tbody>{"".join(output)}</tbody></table>"""
