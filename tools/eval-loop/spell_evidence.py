"""Compare targeted spell receipts with visible buffs in captured SC2 duels."""

import argparse
import json
from collections import Counter
from functools import lru_cache
from pathlib import Path

from drill_orders import observation
from replay_losses import captured_duels


def inspect_orders(sent, ticks, read, ability, buff):
    """Keep acceptance, target visibility and buff onset independent."""

    @lru_cache(maxsize=2)
    def visible(tick):
        return {
            u.tag: u for u in read(tick) if u.alliance in (1, 4) and u.display_type == 1
        }

    for index, tick in enumerate(ticks):
        for cmd in sent.get(str(tick), ()):
            if cmd["ability"] != ability:
                continue
            target = cmd["target"]
            if not target:
                raise ValueError(f"Missing unit target at {tick}")
            before = visible(tick)
            next_tick = ticks[index + 1] if index + 1 < len(ticks) else None
            after = visible(next_tick) if next_tick is not None else {}

            def marked(units, target=target):
                return buff in units[target].buff_ids if target in units else None

            yield {
                "loop": tick,
                "next_loop": next_tick,
                "result": cmd["result"],
                "casters": cmd["units"],
                "target": target,
                "target_type": before[target].unit_type if target in before else None,
                "marked_before": marked(before),
                "marked_after": marked(after),
                "other_marked_enemies": sorted(
                    t
                    for t, u in before.items()
                    if t != target and u.alliance == 4 and buff in u.buff_ids
                ),
            }


def audit(path, ability, buff):
    for replay, drill, start, end, capture, ticks in captured_duels(path, 1):
        sent = json.loads((capture["path"] / "sent.json").read_text())

        def read(tick, capture=capture):
            return observation(capture, tick).observation.raw_data.units

        orders = list(inspect_orders(sent, ticks, read, ability, buff))
        yield {
            "drill": drill,
            "replay": str(replay),
            "start_loop": start,
            "end_loop": end,
            "ability": ability,
            "buff": buff,
            "orders": orders,
            "results": Counter(str(row["result"]) for row in orders),
            "newly_marked_after_success": sum(
                row["result"] == 1
                and row["marked_before"] is False
                and row["marked_after"] is True
                for row in orders
            ),
        }


def main():
    parser = argparse.ArgumentParser(
        description=__doc__,
        epilog="Defaults to Cyclone Lock On. A buff cannot identify the caster.",
    )
    parser.add_argument("paths", nargs="+", type=Path)
    parser.add_argument("--ability", type=int, default=2350)
    parser.add_argument("--buff", type=int, default=116)
    args = parser.parse_args()
    for path in args.paths:
        for row in audit(path, args.ability, args.buff):
            print(json.dumps(row))


if __name__ == "__main__":
    main()
