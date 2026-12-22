"""Start with each pro perspective, including contacts absent from the drills."""

from collections import Counter, defaultdict

from choice_contacts import TECH
from choice_report import complete_window, write_csv


def signals(row):
    return set(row["evidence"]["actions"]) | {
        f"product_{n}" for n in (row.get("after") or {}).get("products", [])
    }


def roster(units):
    return " ".join(f"{n}x{name}" for name, n in sorted(units.items()))


class Coverage:
    """Keep all pro windows even when only one can vote in a drill comparison."""

    def __init__(self):
        self.stage = Counter()
        self.best = {}

    def observe(self, scene, drill, tech, aligned, score, distance):
        # Shared with the forward review. Scene objects live in the index
        # until write() returns, even for coincident contacts on one tick.
        key = id(scene)
        stage = 1 + int(tech) + int(tech and aligned)
        self.stage[key] = max(self.stage[key], stage)
        if stage < 3 or not complete_window(drill):
            return
        rank = (score, -distance)
        if key not in self.best or rank > self.best[key][0]:
            self.best[key] = rank, drill

    def rows(self, games, counts):
        for game in games:
            for scene in game["rows"]:
                ev = scene["evidence"]
                readable = bool(ev and ev["selected"])
                local = self.best.get(id(scene), (None, None))[1] if readable else None
                stage = self.stage[id(scene)]
                reason = ("roster", "research", "geometry_or_fronts", "local_evidence")[
                    stage
                ]
                status = "paired" if local else reason if readable else "pro_evidence"
                actions = signals(scene) if readable else set()
                ours = signals(local) if local else set()
                tech = {
                    f"{name}_{'on' if name in scene['upgrades'] else 'off'}": units
                    for units, _, name in TECH
                    if units.intersection(scene["own"])
                }
                for signal in {
                    "all",
                    *actions,
                    *tech,
                    *("unit_" + u for u in scene["own"]),
                }:
                    group = counts[game["patch"], signal]
                    group[status] += 1
                    if local:
                        if signal in actions:
                            group["both"] += signal in ours
                        elif signal in tech:
                            group["both"] += bool(
                                tech[signal].intersection(local["own"])
                            )
                        elif signal.startswith("unit_"):
                            group["both"] += signal[5:] in local["own"]
                yield {
                    "patch": game["patch"],
                    "year": game["year"],
                    "game": game["key"],
                    "side": scene["side"],
                    "tick": scene["t"],
                    "xy": scene["xy"],
                    "match": scene["match"],
                    "role": scene["role"],
                    "fronts": scene["parallel"],
                    "own": roster(scene["own"]),
                    "enemy": roster(scene["enemy"]),
                    "upgrades": " ".join(scene["upgrades"]),
                    "opposing": " ".join(scene["opposing"]),
                    "gap": ev and ev["gap"],
                    "status": status,
                    "signals": " ".join(sorted(actions)) if readable else None,
                    "arc": ev and ev["arc"],
                    "deaths": scene["after"]["deaths"],
                    "clip": local and local["key"],
                    "drill": local and local["name"],
                    "front": (local["front"] or 1) if local else None,
                    "loop": local and local["tick"],
                    "our_roster": local and roster(local["own"]),
                    "their_roster": local and roster(local["enemy"]),
                    "our_ids": local and local["own_ids"],
                    "their_ids": local and local["enemy_ids"],
                    "our_signals": " ".join(sorted(ours)) if local else None,
                    "our_arc": local and local["evidence"]["arc"],
                    "our_deaths": local and local["after"]["deaths"],
                    "result": local and local["outcome"],
                }

    def write(self, out, games):
        counts = defaultdict(Counter)
        write_csv(out / "pro_windows.csv", self.rows(games, counts))
        write_csv(
            out / "pro_coverage.csv",
            (
                dict(
                    patch=patch,
                    signal=signal,
                    **{
                        k: c[k]
                        for k in (
                            "pro_evidence",
                            "roster",
                            "research",
                            "geometry_or_fronts",
                            "local_evidence",
                            "paired",
                        )
                    },
                    also_present=c["both"] if signal != "all" else None,
                )
                for (patch, signal), c in sorted(counts.items())
            ),
        )
        with (out / "review.md").open("a") as f:
            f.write("""
## Which pro decisions can we practice?

Count each pro side at each contact once, including repeated contacts in one game. A readable window has a command from at least one local actor. Each column after Readable shows the first missing requirement or a successful pairing. The roster check includes matchup, objective and exclusion of the source game. Geometry includes distance and simultaneous fronts. See pro_coverage.csv by action, unit and research, then pro_windows.csv for the closest eligible drill and both four-second outcomes. A drill can recur. Shared orders and spell products describe overlap only.

| Patch | Unreadable | Readable | Roster | Research | Geometry | Local evidence | Paired |
|---|---:|---:|---:|---:|---:|---:|---:|
""")
            for (patch, signal), c in sorted(counts.items()):
                if signal == "all":
                    f.write(
                        f"| {patch} | {c['pro_evidence']} | {sum(c.values()) - c['pro_evidence']} | {c['roster']} | {c['research']} | {c['geometry_or_fronts']} | {c['local_evidence']} | {c['paired']} |\n"
                    )
