"""Write a drill review queue. Retain unsupported windows and the original verdict."""

import csv
from collections import Counter

from choice_contacts import TECH, WINDOW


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
    return lines


def write_report(out, rows, later):
    with (out / "windows.csv").open("w", newline="") as f:
        for i, row in enumerate(records(rows + later)):
            if not i:
                writer = csv.DictWriter(f, fieldnames=list(row))
                writer.writeheader()
            writer.writerow(row)
    lines = [
        "# Tactical decision review",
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
    lines.extend(inventory(rows))
    (out / "review.md").write_text("\n".join(lines) + "\n")
