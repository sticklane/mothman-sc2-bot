"""Turn surprising quiet replay windows into specific diagnostic drills."""

from play_review import FPS

CHECKS = {
    "worker_gap": (
        "Worker deliveries below hall count",
        "Check worker goals, free queues, incoming bases and the next protected purchase.",
    ),
    "production_gap": (
        "No field delivery",
        "Check orders already training, add-on compatibility, power, gas and available supply.",
    ),
    "expansion": (
        "No new town hall foundation",
        "Check saturation, site safety, reserved funds and the assigned builder.",
    ),
    "chrono_attempt": (
        "No Chrono command",
        "Compare active queues with energy after defensive reserves. Verify the target buff.",
    ),
    "mule": (
        "No MULE birth",
        "Check grounded Orbital energy, scan reserves and legal mineral patches.",
    ),
    "scan_attempt": (
        "No Scan command",
        "Check for a lost contact our current army could engage if revealed.",
    ),
    "inject": (
        "No linked larva burst",
        "Replay the previous Queen cycle and check the target, energy, and larva timing.",
    ),
    "tumor": (
        "No Queen tumor foundation",
        "Check Queen assignments, inject commitments and legal creep sites.",
    ),
    "tumor_spread": (
        "No child tumor foundation",
        "Check unspent mature tumors, ability readiness and placement.",
    ),
}


def priorities(rows, validation):
    """One strongest disagreement per replay side and head, before any pooling."""
    best = {}
    for row in rows:
        for name, forecast in row["forecast"].items():
            evidence = validation.get(name)
            if (
                not evidence
                or not 0 < evidence["positives"] < evidence["windows"]
                or evidence["brier"] >= evidence["baseline_brier"]
            ):
                continue
            gap = name in ("worker_gap", "production_gap")
            if gap != forecast["observed"]:
                continue
            probability = 1 - forecast["model"] if gap else forecast["model"]
            if probability <= 0.5:
                continue
            key = (row["sha"], row["side"], name)
            if key not in best or best[key][0] < probability:
                best[key] = (probability, name, row)
    return sorted(
        best.values(),
        key=lambda item: (
            item[2]["cohort"],
            -item[0],
            item[2]["id"],
            item[2]["tick"],
            item[1],
        ),
    )


def review(rows, validation):
    lines = [
        "# What to inspect in the next drill",
        "",
        "Each row shows the largest disagreement of that type in a replay. The score ranks how strongly the pro model favors a different outcome in the next 30 seconds. Scores can be overconfident on a different patch or opening. Caster counts at the start do not imply energy or readiness. Only forecasts above 50% with lower overall held-out Brier error than the matchup and clock baseline are shown. These are investigation prompts. The model has no estimate of the benefit of changing an order. Check the opening, current threat, prerequisites and command receipt.",
        "",
        "| Group | Drill | From | Model score | Observed | What to test |",
        "|---|---|---:|---:|---|---|",
    ]
    for probability, name, row in priorities(rows, validation):
        problem, check = CHECKS[name]
        caster = {
            "mule": "orbital",
            "scan_attempt": "orbital",
            "chrono_attempt": "nexus",
            "inject": "queen",
            "tumor": "queen",
            "tumor_spread": "active_tumor",
        }.get(name)
        if caster and (n := row.get("casters_at_start", {}).get(caster)) is not None:
            problem += f" ({caster.replace('_', ' ')} count {n})"
            if n == 0:
                check = "Trace the missing caster back to its prerequisite, payment and completion."
        m, s = divmod(round(row["tick"] / FPS), 60)
        lines.append(
            f"| {row['cohort']} | [{row['id']}]({row['path']}) | {m}:{s:02} | {probability:.1%} | {problem} | {check} |"
        )
    return "\n".join(lines) + "\n"
