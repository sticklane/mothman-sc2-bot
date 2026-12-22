"""Write a drill review queue. Retain unsupported windows and the original verdict."""

import csv
from collections import Counter, defaultdict
from statistics import mean

from choice_contacts import BLINK_SIGNALS, TECH, WINDOW


def complete_window(r):
    if not r["start_verified"] or not r["after"] or r["window"] != WINDOW:
        return False
    if r.get("phase") == "later" and r.get("unlocated") != [{}, {}]:
        return False
    return bool(r["evidence"] and r["evidence"]["selected"])


def matched_windows(rows):
    """Each local window gets one vote per pro patch, regardless of peer count."""
    for r in rows:
        if not r["comparable"] or not complete_window(r):
            continue
        for p in r["peers"]:
            peers = [e for e in p["examples"] if e["aligned"]]
            if peers:
                yield r, p["patch"], peers


def participant_columns(example):
    """Keep old indexes and unavailable commands distinct from known zeros."""
    result = {}
    for side in ("own", "enemy"):
        context = (example.get("participants") or {}).get(side)
        for phase, key, label in (
            ("prior", "unlocated", "ordered_unlocated"),
            ("prior", "elsewhere", "ordered_elsewhere"),
            ("after", "unlocated", "involved_unlocated"),
            ("after", "elsewhere", "involved_elsewhere"),
            ("after", "deaths", "additional_deaths"),
            ("after", "killers", "additional_killers"),
            ("after", "ordered", "ordered_involved"),
        ):
            counts = None if not context or context[phase] is None else context[phase][key]
            cell = None
            if counts is not None:
                cell = " ".join(f"{name}={n}" for name, n in sorted(counts.items())) or "0"
            result[f"pro_{side}_{label}"] = cell
    return result


def participant_rows(games):
    """Report each contact once, independent of how many drills matched it."""
    for game in games:
        for row in game["rows"]:
            if row["side"] != 1:
                continue
            yield {
                "game": game["key"],
                "patch": game["patch"],
                "year": game["year"],
                "loop": row["t"],
                "xy": row["xy"],
                "match": row["match"],
                "fronts": row["parallel"],
                **participant_columns(row),
            }


def exchange_rows(groups):
    for patch, pairs in groups.items():
        for r, peers in pairs:
            local = r["evidence"]
            for e in peers:
                pro = e["decisions"]
                yield {
                    "clip": r["key"],
                    "drill": r["name"],
                    "front": r["front"] or 1,
                    "loop": r["tick"],
                    "match": r["match"],
                    "role": r["role"],
                    "phase": r.get("phase", "start"),
                    "active_fronts": r["active_fronts"],
                    "outcome": r["outcome"],
                    "patch": patch,
                    "game": e["game"],
                    "side": e["side"],
                    "tick": e["tick"],
                    "xy": e["xy"],
                    "weight": 1 / len(peers),
                    "our_orders": " ".join(local["actions"]),
                    "pro_orders": " ".join(pro["actions"]),
                    **{
                        f"{prefix}_attack_{scope}": ev.get("attack_scope", {}).get(scope)
                        for prefix, ev in (("our", local), ("pro", pro))
                        for scope in ("local", "shared", "outside_target")
                    },
                    "our_products": " ".join(map(str, r["after"]["products"])),
                    "pro_products": " ".join(map(str, e["after"]["products"])),
                    "our_arc": local["arc"],
                    "pro_arc": pro["arc"],
                    "our_losses": r["after"]["deaths"][0],
                    "their_losses": r["after"]["deaths"][1],
                    "pro_losses": e["after"]["deaths"][0],
                    **participant_columns(e),
                    "pro_enemy_losses": e["after"]["deaths"][1],
                    **{
                        f"{prefix}{victim}_losses_{source}": after.get(source, [None, None])[i]
                        for prefix, after in (("", r["after"]), ("pro_", e["after"]))
                        for i, victim in enumerate(("own", "enemy"))
                        for source in ("by_roster", "by_other", "by_unknown")
                    },
                }


def write_csv(path, data):
    with path.open("w", newline="") as f:
        for i, row in enumerate(data):
            if not i:
                writer = csv.DictWriter(f, fieldnames=list(row))
                writer.writeheader()
            writer.writerow(row)


def matched_report(out, rows):
    groups = defaultdict(list)
    for r, patch, peers in matched_windows(rows):
        groups[patch].append((r, peers))
    write_csv(out / "exchanges.csv", exchange_rows(groups))
    lines = [
        "",
        "## Orders in comparable fights",
        "",
        "Each window has a recorded start loop and no known missing survivors locally. Both sides of the comparison have readable orders. Each window counts once per patch. We average the share of matching pro games showing each order within a window, then average across windows. Clips and games can recur. Rates describe recorded orders across mixed bot versions. They cannot establish which action was best.",
        "",
        "See exchanges.csv for the matching pro moments, angular spread, spell products and credited deaths during the same four seconds. Blank angles lack enough positions. An empty list of spell products leaves other abilities unknown.",
        "",
        "The pro participant columns flag units outside the sampled lineup. Ordered counts use selections from the preceding four seconds. Involved counts use nearby kills or deaths over the next four seconds. Unlocated means no position sample, elsewhere means sampled outside this fight. A shooter can also die. A zero means no such evidence, a blank means unavailable.",
        "",
        "| Patch | Windows | Pro games | Order | Bot | Pro |",
        "|---|---:|---:|---|---:|---:|",
    ]
    for patch, pairs in sorted(groups.items()):
        blink_pairs = [
            (r, peers) for r, peers in pairs
            if "stalker" in r.get("own", {})
            and 87 in (r.get("own_ids") or [])
            and "blink_orders" in r["evidence"]
            and all("blink_orders" in e["decisions"] for e in peers)
        ]
        for action in (
            "attack_order",
            "withdraw_order",
            "approach_order",
            "pursuit_order",
            "focus_order",
            "attack_move_attack",
            "hold_link",
            "mineral_redirect",
            *sorted(BLINK_SIGNALS),
        ):
            sample = blink_pairs if action in BLINK_SIGNALS else pairs
            if not sample:
                continue
            games = {e["game"] for _, peers in sample for e in peers}
            bot = mean(action in r["evidence"]["actions"] for r, _ in sample)
            pro = mean(
                mean(action in e["decisions"]["actions"] for e in peers)
                for _, peers in sample
            )
            lines.append(
                f"| {patch} | {len(sample)} | {len(games)} | {action} | {bot:.1%} | {pro:.1%} |"
            )
    return lines


def ability_rows(rows):
    """One row per starting front and exact ability ID. Preserve unknown samples."""
    for r in rows:
        spec = r["expected"] or {}
        expected = {str(k) for k in spec.get("ids", [])}
        accepted = {str(k): v for k, v in (spec.get("accepted") or {}).items()}
        data = r.get("availability") or {}
        offers = data.get("offers", {})
        receipts = data.get("receipts", {})
        for key in sorted(expected | offers.keys() | receipts.keys(), key=int):
            first, count = offers.get(key, (None, 0))
            responses = receipts.get(key, {})
            yield {
                "clip": r["key"],
                "drill": r["name"],
                "front": r["front"] or 1,
                "outcome": r["outcome"],
                "ability": key,
                "expected": key in expected,
                "script_accepted": accepted.get(key),
                "actor_samples": data.get("actor_samples"),
                "missing": data.get("missing"),
                "first_offer_loop": first,
                "offered_samples": count if data.get("actor_samples") else None,
                "orders": sum(responses.values()) if "receipts" in data else None,
                "accepted": responses.get("1", 0) if "receipts" in data else None,
                "unknown_response": responses.get("unknown", 0)
                if "receipts" in data
                else None,
            }


def coverage(rows):
    return [
        len(rows),
        sum(r["comparable"] for r in rows),
        *(
            sum(
                r["comparable"] and any(p["aligned"] >= n for p in r["peers"])
                for r in rows
            )
            for n in (1, 3, 5)
        ),
        sum(
            r["comparable"]
            and any(p["aligned"] >= 5 for p in r["peers"])
            and not any(r.get("unlocated", []))
            for r in rows
        ),
    ]


def records(rows):
    for r in rows:
        ev = r["evidence"] or {}
        expected = r["expected"] or {}
        observed = ev.get("selected") and r["window"] == WINDOW
        for p in r["peers"] or [{}]:
            flags = " ".join(f["action"] for f in p.get("review", []))
            yield {
                "clip": r["key"],
                "drill": r["name"],
                "front": r["front"],
                "loop": r["tick"],
                "unresolved_fronts": r["active_fronts"],
                "offset": r["start_offset"],
                "unlocated": r.get("unlocated"),
                "phase": r.get("phase", "start"),
                "match": r["match"],
                "role": r["role"],
                "outcome": r["outcome"],
                "patch": p.get("patch"),
                "games": p.get("games", 0),
                "aligned_games": p.get("aligned", 0) if observed else None,
                "actors_with_orders": ev.get("selected"),
                "actors": ev.get("actors"),
                "arc_degrees": ev.get("arc"),
                "gap": ev.get("gap"),
                "orders": " ".join(ev["actions"]) if observed else None,
                "own_deaths": r["after"]["deaths"][0] if r["after"] else None,
                "enemy_deaths": r["after"]["deaths"][1] if r["after"] else None,
                "expected_ids": expected.get("ids"),
                "receipt_check": expected.get("passed"),
                "review": flags,
            }


def inventory(rows):
    lines = [
        "",
        "## Unit and upgrade coverage",
        "",
        "Counts use each starting front once. Read each cell as upgrade applied / absent / unknown. The catalog includes solo drills. Multi counts individual fronts across the gallery.",
        "",
        "| Unit | Upgrade | Catalog us | Catalog enemy | Multi us | Multi enemy |",
        "|---|---|---|---|---|---|",
    ]
    catalog = [r for r in rows if r["series"] == "Catalog"]
    multi = [r for r in rows if r["parallel"]]
    for actors, uid, name in TECH:
        for actor in sorted(actors):
            cells = []
            for group in (catalog, multi):
                for side in ("own", "enemy"):
                    states = Counter(
                        None if ids is None else uid in ids
                        for r in group
                        if actor in r[side]
                        for ids in [r[side + "_ids"]]
                    )
                    cells.append(
                        " / ".join(str(states[k]) for k in (True, False, None))
                    )
            lines.append(f"| {actor} | {name} | " + " | ".join(cells) + " |")
    lines.append("")
    for label, group in [("Catalog drills", catalog), ("Multi fronts", multi)]:
        checks = [r for r in group if r["expected"]]
        wins = sum(
            r["outcome"] == "win" and r["expected"]["passed"] is False for r in checks
        )
        losses = sum(
            r["outcome"] == "loss" and r["expected"]["passed"] is True for r in checks
        )
        lines.append(
            f"* {label} with expected abilities {len(checks)} of {len(group)}. {wins} wins missed the receipt check. {losses} losses passed it."
        )
    sampled = sum(
        bool((r.get("availability") or {}).get("actor_samples")) for r in rows
    )
    lines.extend(
        [
            "",
            f"SC2 sampled available abilities on {sampled} of {len(rows)} fronts. See abilities.csv for each expected, offered or issued ID. Blank samples mean unknown. A zero means no offer was observed in the samples. A successful response alone cannot establish an effective cast.",
        ]
    )
    return lines


def write_report(out, rows, later, *, games=()):
    write_csv(out / "pro-participants.csv", participant_rows(games))
    write_csv(out / "windows.csv", records(rows + later))
    write_csv(out / "abilities.csv", ability_rows(rows))
    lines = [
        "# Tactical decision review",
        "",
        "Check pro-participants.csv for missing units in each source fight. Own means player one in that file. In exchanges.csv it means the pro playing the drill side.",
        "",
        "Later windows cover located tags only. Check unlocated survivors in windows.csv before comparing forces. An opening starts at the first usable sample, which may follow a setup delay.",
        "",
        "Each row counts a local window once. Peers share matchup, role, local unit types and checked research. Aligned peers also share single or multiple fronts and start within four tiles of the same nearest-enemy distance. Support thresholds apply within one pro patch.",
        "",
        "| Window | Total | Both have orders and peers | Aligned | 3+ games | 5+ games | 5+ and no known missing survivors |",
        "|---|---:|---:|---:|---:|---:|---:|",
    ]
    for label, group in [("Opening", rows), ("Later", later)]:
        for mode in (False, True):
            counts = coverage([r for r in group if r["parallel"] == mode])
            lines.append(
                "| "
                + label
                + (" multi" if mode else " solo")
                + " | "
                + " | ".join(map(str, counts))
                + " |"
            )
    lines.extend(
        [
            "",
            "## Decisions worth watching",
            "",
            "A difference can be a good play. Compare the next four seconds of credited deaths, objectives and the full clip. Multiple orders can appear together. Missing commands, spell effects and off-screen context limit interpretation.",
            "",
            "| Drill | Front | Loop | Result | Our losses / theirs | Observed signal | Bot | Pro games | Patch | Unlocated survivors |",
            "|---|---:|---:|---|---|---|---|---|---|---:|",
        ]
    )
    for r in rows + later:
        for p in r["peers"]:
            for flag in p["review"]:
                a, b = r["after"]["deaths"]
                lines.append(
                    f"| {r['name']} (#{r['key']}) | {r['front'] or 1} | {r['tick']} | {r['outcome']} | {a} / {b} | {flag['action']} | {'seen' if flag['local'] else 'unseen'} | {flag['pro']} / {flag['games']} | {p['patch']} | {sum(sum(u.values()) for u in r.get('unlocated', []))} |"
                )
    lines.extend(
        [
            "",
            "## Orders seen across all readable windows",
            "",
            "These are overlapping counts from mixed bot versions. Compare specific peers in review.json before drawing conclusions.",
            "",
        ]
    )
    for name, group in [("Opening", rows), ("Later", later)]:
        readable = [
            r
            for r in group
            if r["window"] == WINDOW and r["evidence"] and r["evidence"]["selected"]
        ]
        actions = Counter(a for r in readable for a in r["evidence"]["actions"])
        lines.append(
            f"* {name} ({len(readable)} windows) "
            + ", ".join(f"{k} {v}" for k, v in actions.most_common())
        )
    lines.extend(matched_report(out, rows + later))
    lines.extend(inventory(rows))
    (out / "review.md").write_text("\n".join(lines) + "\n")
