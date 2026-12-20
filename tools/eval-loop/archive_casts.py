"""Compare tracker spell products for the same caster in matched contacts."""

import json
from collections import Counter, defaultdict
from dataclasses import dataclass, field

from archive_review import read
from drill_comparison import perspective, unit
from interactions import STRIDE
from parallel_orders import category
from spell_drills import CASTERS

SPELLS = defaultdict(list)
for ability, caster in CASTERS.items():
    SPELLS[caster].append(ability)


def products(game):
    """Index the first product per creator, ability and prior tracker interval."""
    result = {}
    for event in game["products"]:
        tick = event["loop"]
        start = (tick - 1) // STRIDE * STRIDE
        key = start, event["side"], event["tags"][0], event["target"]
        if key not in result or tick < result[key]["loop"]:
            result[key] = {"loop": tick, "tag": event["tags"][1], "xy": event["xy"]}
    return result


def reference_casts(work, refs):
    index = {}
    for key, cohort in refs:
        game = read(work / "sites" / (key + ".json.gz"))
        if game["sha"] != key:
            raise ValueError(f"unexpected replay identity {key}")
        index["pro" + key] = cohort, game["year"], game["end"], products(game)
    return index


def contacts(game):
    """Pick by roster overlap before looking at either player's spells."""
    best = {}
    for row in game["sites"]:
        event = row["interaction"]
        evidence = "movement" if event["kind"] == "near" else "direct"
        for i, name in enumerate((event["source"], event["target"])):
            caster = unit(name)
            if caster not in SPELLS:
                continue
            side = event["side"] if not i else 3 - event["side"]
            tag = event["tags"][i]
            for cohort in ("recent", "2024"):
                key = row["loop"], side, tag, evidence, cohort
                peer = row.get("peers", {}).get(cohort, {}).get(evidence)
                score = peer["overlap"] if peer else 0
                if key not in best or score > best[key][0]:
                    best[key] = score, caster, row, i, peer
    return best


def comparisons(game, index):
    local = products(game)
    for key, (_, caster, row, i, peer) in contacts(game).items():
        start, side, tag, evidence, cohort = key
        event = row["interaction"]
        player = game["players"][side - 1]
        group = category({"name": player, "side": side}, game)
        if peer:
            label, year, end, pro = index[peer["key"]]
            if label != cohort:
                raise ValueError(f"reference cohort changed {peer['key']}")
            pro_side = peer["side"] if not i else 3 - peer["side"]
            pro_tag = peer["tags"][i]
        for spell in SPELLS[caster]:
            ours = local.get((start, side, tag, spell))
            theirs = None
            if not peer:
                status = "unmatched"
            elif start + STRIDE > game["end"] or peer["loop"] + STRIDE > end:
                status = "short"
            else:
                theirs = pro.get((peer["loop"], pro_side, pro_tag, spell))
                status = (
                    ("both" if theirs else "local_only")
                    if ours
                    else ("pro_only" if theirs else "neither")
                )
            yield {
                "sha": game["sha"],
                "side": side,
                "player": player,
                "group": group,
                "loop": start,
                "xy": row["xy"],
                "role": perspective(row, side)["role"],
                "patch": row["patch"],
                "tags": event["tags"],
                "caster_index": i,
                "pair": [event["source"], event["target"]],
                "kind": event["kind"],
                "event": event["loop"],
                "evidence": evidence,
                "spell": spell,
                "cohort": cohort,
                "year": year if peer else None,
                "peer": peer,
                "local_product": ours,
                "pro_product": theirs,
                "status": status,
            }


@dataclass
class Support:
    counts: Counter = field(default_factory=Counter)
    games: set = field(default_factory=set)
    pro_games: set = field(default_factory=set)
    pro_windows: dict = field(default_factory=dict)

    def add(self, row):
        self.counts[row["status"]] += 1
        if row["status"] in ("unmatched", "short"):
            return
        self.games.add(row["sha"])
        peer = row["peer"]
        self.pro_games.add(peer["key"])
        key = peer["key"], peer["loop"], peer["tags"][row["caster_index"]]
        self.pro_windows[key] = row["pro_product"] is not None

    def summary(self):
        return {
            "counts": self.counts,
            "matched_games": len(self.games),
            "pro_games": len(self.pro_games),
            "pro_windows": len(self.pro_windows),
            "pro_windows_with_product": sum(self.pro_windows.values()),
        }


def write_casts(game, index, stream, totals):
    for row in comparisons(game, index):
        key = tuple(row[k] for k in ("group", "evidence", "cohort", "spell"))
        totals[key].add(row)
        stream.write(json.dumps(row, separators=(",", ":")) + "\n")
