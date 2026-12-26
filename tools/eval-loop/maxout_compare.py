"""Compare matched maxout matrices using their original four-loop traces."""

import argparse
import json
import re
import sys
from itertools import zip_longest
from pathlib import Path

import maxout_duel
from clips import _streams
from maxout import LOOPS_PER_MINUTE, capped_interval, elapsed
from maxout_review import CAP_PHASES, analyze, production_readiness
from native_opening import sha256

from data.proto.ability_id import AbilityId

CASE_FIELDS = ("id", "profile", "race", "opponent", "policy")
STANDARD_PROFILES = ("P", "T", "Z", "X")
INPUT_FIELDS = ("map", "map_sha256", "seed", "limit")
RACES = ("Terran", "Protoss", "Zerg")
TOWN_HALL = {"Terran": b"CommandCenter", "Protoss": b"Nexus", "Zerg": b"Hatchery"}
TEMPO_ORDERS = {
    "Terran": (
        AbilityId.TERRANBUILD_COMMANDCENTER,
        AbilityId.BARRACKSTRAIN_MARINE,
        AbilityId.BARRACKSTRAIN_REAPER,
        AbilityId.FACTORYTRAIN_SIEGETANK,
    ),
    "Protoss": (
        AbilityId.PROTOSSBUILD_NEXUS,
        AbilityId.GATEWAYTRAIN_ZEALOT,
        AbilityId.GATEWAYTRAIN_STALKER,
        AbilityId.ROBOTICSFACILITYTRAIN_IMMORTAL,
    ),
    "Zerg": (
        AbilityId.ZERGBUILD_HATCHERY,
        AbilityId.LARVATRAIN_ZERGLING,
        AbilityId.LARVATRAIN_ROACH,
        AbilityId.TRAINQUEEN_QUEEN,
    ),
}
TEMPO_COLUMNS = (
    ("workers_40", "40 observed workers"),
    ("second_expansion_order", "Second expansion order"),
    ("basic_order", "First basic army order"),
    ("advanced_order", "First advanced order"),
    ("support_order", "First support order"),
)


def start_position(replay, host):
    """The same requested seed can still put the host on opposite sides."""
    player = host["player_id"]
    if type(player) is not int or player not in (1, 2):
        raise ValueError(f"{replay}: invalid host player")
    with _streams(replay) as (archive, _, protocol):
        events = protocol.decode_replay_tracker_events(
            archive.read_file("replay.tracker.events")
        )
        for event in events:
            if event["_gameloop"] > 0:
                break
            if (
                event["_event"].endswith(".SUnitBornEvent")
                and event.get("m_controlPlayerId") == player
                and event.get("m_unitTypeName") == TOWN_HALL[host["race"]]
            ):
                return event["m_x"], event["m_y"]
    raise ValueError(f"{replay}: missing starting town hall")


def replay_lobby_seed(replay):
    """Read the multiplayer lobby's recorded random seed when present."""
    with _streams(replay) as (archive, _, protocol):
        init = archive.read_file("replay.initData")
        if not init:
            return None
        sync = protocol.decode_replay_initdata(init).get("m_syncLobbyState") or {}
        lobby = sync.get("m_lobbyState") or {}
    seed = lobby.get("m_randomSeed")
    if (
        lobby.get("m_isSinglePlayer") is False
        and type(seed) is int
        and 0 <= seed < 2**32
    ):
        return seed
    return None


def read_matrix(path):
    matrix = json.loads(path.read_bytes())
    if not isinstance(matrix, list) or not matrix:
        raise ValueError(f"{path}: expected a nonempty matrix")
    cases = {}
    for row in matrix:
        name = row["id"]
        if not isinstance(name, str) or not re.fullmatch(r"[A-Za-z0-9-]+", name):
            raise ValueError(f"{path}: invalid case ID")
        if name in cases:
            raise ValueError(f"{path}: duplicate case {name}")
        cases[name] = row
    if len({row["binary_sha256"] for row in cases.values()}) != 1:
        raise ValueError(f"{path}: mixed executable builds")
    if len({"play_book" in row for row in cases.values()}) != 1:
        raise ValueError(f"{path}: mixed macro book modes")
    return cases


def production_tempo(host):
    """Read milestone ticks from observations and accepted purchase receipts."""
    hall, basic, advanced, support = (
        ability.value for ability in TEMPO_ORDERS[host["race"]]
    )
    accepted = {ability: [] for ability in (hall, basic, advanced, support)}
    for receipt in host.get("purchases", []):
        ability = receipt["ability"]
        if receipt["result"] == 1 and ability in accepted:
            accepted[ability].append(receipt["tick"])
    expansions = sorted(
        accepted[hall]
        if "purchases" in host
        else host["stats"].get("expansion_ticks", [])
    )
    return {
        "workers_40": next(
            (
                frame["tick"]
                for frame in host["checkpoints"]
                if frame.get("workers", 0) >= 40
            ),
            None,
        ),
        "second_expansion_order": expansions[1] if len(expansions) >= 2 else None,
        "basic_order": min(accepted[basic], default=None),
        "advanced_order": min(accepted[advanced], default=None),
        "support_order": min(accepted[support], default=None),
    }


def orbital_tempo(host):
    """Count a distinct producer once even if it retries a cancelled morph."""
    starts = {}
    for order in host.get("purchases", []):
        if (
            order["result"] == 1
            and order["ability"] == AbilityId.UPGRADETOORBITAL_ORBITALCOMMAND.value
            and len(order.get("actors", [])) == 1
        ):
            starts.setdefault(order["actors"][0], order["tick"])
    times = sorted(starts.values())
    return {
        "first_orbital": times[0] if times else None,
        "second_orbital": times[1] if len(times) > 1 else None,
        "first_mule": min(host["stats"].get("mules", []), default=None),
    }


def first_changed_rows(left, right):
    return next(((a, b) for a, b in zip_longest(left, right) if a != b), None)


def first_difference(left, right):
    """Compare only the shared runtime, including rejected purchase receipts."""
    if "purchases" not in left or "purchases" not in right:
        return None
    end = min(left["end_tick"], right["end_tick"])

    def changed_tick(key):
        rows = first_changed_rows(left[key], right[key])
        if rows is None:
            return None
        tick = min(row["tick"] for row in rows if row is not None)
        return tick if tick <= end else None

    return changed_tick("checkpoints"), changed_tick("purchases")


def command_changed(a, b):
    """Ignore receipt results and fields missing in older traces."""
    if a is None or b is None or a["tick"] != b["tick"]:
        return True
    return any(
        a[key] != b[key]
        for key in ("ability", "actors", "target", "queue")
        if key in a and key in b
    )


def purchase_command_before_state(left, right, difference):
    """Apply the prefix evidence rule to the recorded purchase stream."""
    if difference is None:
        return False
    state, receipt = difference
    cutoff = min(left["end_tick"], right["end_tick"])
    if receipt is None or receipt >= cutoff or (state is not None and receipt >= state):
        return False
    return command_changed(*first_changed_rows(left["purchases"], right["purchases"]))


def measure(folder, row):
    case = {key: row[key] for key in CASE_FIELDS}
    name = case["id"]
    replay = folder / f"{name}.SC2Replay"
    policy = case["policy"]
    play_book = row.get("play_book")
    if "play_book" in row:
        if not isinstance(play_book, str) or case["profile"] not in STANDARD_PROFILES:
            raise ValueError(f"{name}: invalid named macro book case")
        case["play_book"] = play_book
    if (
        not isinstance(policy, dict)
        or policy.keys() - set(maxout_duel.POLICY_FLAGS)
        or any(type(enabled) is not bool for enabled in policy.values())
    ):
        raise ValueError(f"{name}: invalid maxout policy")
    report = json.loads((folder / f"{name}.json").read_bytes())
    host, guest = report["host"], report["guest"]
    if (
        case != report["case"]
        or row["race"] not in RACES
        or any(
            row[key] != report[key]
            for key in ("map", "map_sha256", "binary_sha256", "replay_sha256")
        )
        or sha256(replay) != row["replay_sha256"]
    ):
        raise ValueError(f"{name}: matrix and saved trace or replay disagree")
    maxout_duel.verify(
        host,
        guest,
        row["seed"],
        case["race"],
        case["opponent"],
        row["limit"],
        play_book=play_book,
    )
    if host["opponent_requested"] != case["opponent"] or any(
        bool(host.get(flag)) != policy.get(flag, False)
        for flag in maxout_duel.POLICY_FLAGS
    ):
        raise ValueError(
            f"{name}: trace was produced with a different policy or opponent"
        )
    if play_book is not None and any(
        policy.get(flag) for flag in ("rush_goal", "twelve_pool", "auto_opening")
    ):
        raise ValueError(f"{name}: named macro books require standard policy")
    if row["result"] != "Maxed" or host["result"] != "Maxed":
        raise ValueError(f"{name}: incomplete maxout")
    review = analyze(host)
    tick = review["first_used_200"]
    if (
        tick != host["end_tick"]
        or tick != row["end_tick"]
        or row["final"] != host["checkpoints"][-1]
    ):
        raise ValueError(f"{name}: trace did not end at its first maxout")
    return host, {
        "play_book": play_book,
        "binary_sha256": row["binary_sha256"],
        "spawn": start_position(replay, host),
        "requested_seed": row["seed"],
        "replay_lobby_seed": replay_lobby_seed(replay),
        "clean": review["clean"],
        "capped": review["supply_at_cap"]["total_loops"],
        "first_capped": review["supply_at_cap"]["first"],
        "maxout": tick,
        **{f"used_{m['supply']}": m["tick"] for m in review["supply_milestones"]},
        "one_slot": review["one_slot_army_wait"]["total_loops"],
        **production_readiness(host),
        **production_tempo(host),
        **orbital_tempo(host),
    }


def compare(baseline, candidate, *, macro_books=False):
    base, trial = read_matrix(baseline), read_matrix(candidate)
    base_named = "play_book" in next(iter(base.values()))
    trial_named = "play_book" in next(iter(trial.values()))
    if macro_books and (base_named or not trial_named):
        raise ValueError(
            "--macro-books requires an unbooked baseline and a named candidate"
        )
    if not macro_books and base_named != trial_named:
        raise ValueError(
            "macro book modes differ, use --macro-books for a policy comparison"
        )
    if trial.keys() - base.keys() or (not macro_books and base.keys() != trial.keys()):
        raise ValueError(
            "case sets differ "
            f"(baseline only {sorted(base.keys() - trial.keys())}, "
            f"candidate only {sorted(trial.keys() - base.keys())})"
        )
    pairs = []
    for name, old in base.items():
        if name not in trial:
            continue
        new = trial[name]
        mismatch = [
            key for key in (*CASE_FIELDS, *INPUT_FIELDS) if old[key] != new[key]
        ]
        if not macro_books and old.get("play_book") != new.get("play_book"):
            mismatch.append("play_book")
        if mismatch:
            raise ValueError(f"{name}: inputs differ in {', '.join(mismatch)}")
        left, before = measure(baseline.parent, old)
        right, after = measure(candidate.parent, new)
        difference = first_difference(left, right)
        pairs.append(
            {
                "id": name,
                "race": old["race"],
                "rush": old["policy"].get("rush_goal", False),
                "baseline": before,
                "candidate": after,
                "difference": difference,
                "purchase_evidence": (
                    before["spawn"] == after["spawn"]
                    and purchase_command_before_state(left, right, difference)
                ),
            }
        )
    return pairs


def paired_time(old, new):
    seconds = 60 * (new - old) / LOOPS_PER_MINUTE
    return f"{elapsed(old)} → {elapsed(new)} ({seconds:+.1f}s)"


def mean_time(group, key, *, seconds=False):
    old = sum(pair["baseline"][key] for pair in group) / len(group)
    new = sum(pair["candidate"][key] for pair in group) / len(group)
    if seconds:
        scale = 60 / LOOPS_PER_MINUTE
        return f"{old * scale:.2f} → {new * scale:.2f} ({(new - old) * scale:+.2f}s)"
    return paired_time(old, new)


def milestone_time(group, key):
    before = [pair for pair in group if pair["baseline"][key] is not None]
    matched = [pair for pair in before if pair["candidate"][key] is not None]
    if len(matched) == len(group):
        return mean_time(matched, key)
    after = sum(pair["candidate"][key] is not None for pair in group)
    mean = mean_time(matched, key) if matched else "n/a"
    return f"{mean} (n={len(matched)}, recorded {len(before)} → {after})"


def markdown(pairs):
    named = any(pair["candidate"].get("play_book") for pair in pairs)
    matched = [p for p in pairs if p["baseline"]["spawn"] == p["candidate"]["spawn"]]
    known_seeds = [
        pair
        for pair in pairs
        if all(
            pair[side].get("replay_lobby_seed") is not None
            for side in ("baseline", "candidate")
        )
    ]
    different_seeds = [
        pair
        for pair in known_seeds
        if pair["baseline"]["replay_lobby_seed"]
        != pair["candidate"]["replay_lobby_seed"]
    ]
    same_start_seed_mismatches = sum(
        pair["baseline"]["spawn"] == pair["candidate"]["spawn"]
        for pair in different_seeds
    )
    purchase_first = [p for p in matched if p.get("purchase_evidence")]
    purchase_label = "Same start, purchase command first"
    changes = [p["difference"] for p in matched if p.get("difference") is not None]
    earlier = sum(
        state is not None and state < order
        for state, order in changes
        if order is not None
    )
    changed = sum(order is not None for _, order in changes)
    lines = [
        "# Paired maxout supply comparison",
        "",
        "A clean case reaches 200/200 and spends zero observed loops at or above the active cap below 200. First 200 uses committed supply, including queued units. Deltas are candidate minus baseline and counts use unrounded game loops. Random profiles are grouped by their pinned race.",
        "",
        f"Starting town halls matched in {len(matched)} of {len(pairs)} pairs. The full groups include both sides of the map. Same start rows include only pairs with identical starting coordinates. Mining paths can still differ.",
        "",
        f"Multiplayer lobby seeds differed in {len(different_seeds)} of {len(known_seeds)} pairs with both seeds recorded, including {same_start_seed_mismatches} with the same start. Pairs with missing seed data total {len(pairs) - len(known_seeds)}. Check commands and observations before attributing differences to the bot.",
        "",
        f"Both purchase logs were available for {len(changes)} same-start pairs. Receipts differed in {changed}. In {earlier} of those, the recorded game state already differed before the first receipt change. Check the first difference before attributing a timing change to spending policy.",
        "",
        "The purchase command first row counts matching starts where the first differing receipt shows a changed command or timing before any recorded state change and before either game ends. Other unit orders can still differ.",
        "",
        "| Group | Pairs | Mean capped per game | Fewer capped | Mean first 200 | Faster | Total capped | Total first 200 | Mean one-slot army wait | Clean cases |",
        "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    if named:
        before, after = pairs[0]["baseline"], pairs[0]["candidate"]
        base_label = (
            "named macro books" if before["play_book"] else "ordinary release policy"
        )
        labels = [
            (
                f"Baseline uses {base_label} (executable SHA-256 `{before['binary_sha256']}`). "
                f"Candidate uses named macro books (executable SHA-256 `{after['binary_sha256']}`)."
            ),
            "",
        ]
        if before["binary_sha256"] != after["binary_sha256"]:
            labels += [
                "The executables differ, so the measured changes include build and policy differences.",
                "",
            ]
        lines[2:2] = labels
    groups = [
        (
            f"{race} {'rush' if rush else 'standard'}",
            [pair for pair in pairs if pair["race"] == race and pair["rush"] == rush],
        )
        for race in RACES
        for rush in (False, True)
    ]
    summary_groups = [
        *groups,
        ("All", pairs),
        ("Same start", matched),
        (purchase_label, purchase_first),
    ]
    for label, group in summary_groups:
        if not group:
            if label == purchase_label:
                lines.append(
                    f"| {label} | 0 | n/a | n/a | n/a | n/a | n/a | n/a | n/a | n/a |"
                )
            continue
        size = len(group)
        totals = {
            metric: [
                sum(pair[side][metric] for pair in group)
                for side in ("baseline", "candidate")
            ]
            for metric in ("capped", "maxout", "one_slot")
        }
        mean = {
            metric: paired_time(old / size, new / size)
            for metric, (old, new) in totals.items()
        }
        fewer, faster = (
            sum(pair["candidate"][metric] < pair["baseline"][metric] for pair in group)
            for metric in ("capped", "maxout")
        )
        clean_old, clean_new = (
            sum(pair[side]["clean"] for pair in group)
            for side in ("baseline", "candidate")
        )
        lines.append(
            f"| {label} | {size} | {mean['capped']} | {fewer}/{size} | {mean['maxout']} | {faster}/{size} | "
            f"{paired_time(*totals['capped'])} | {paired_time(*totals['maxout'])} | {mean['one_slot']} | "
            f"{clean_old}/{size} → {clean_new}/{size} |"
        )
    lines += [
        "",
        "## Supply blocks before and after the first capacity increase",
        "",
        "Mean seconds at cap per game. Opening ends when capacity first increases. Ready is the portion with enough minerals and a free producer for a worker below target or a basic army unit. This ignores other claims on the bank.",
        "",
        "| Group | " + " | ".join(label for _, label in CAP_PHASES) + " |",
        "| --- | ---: | ---: | ---: | ---: |",
    ]
    for label, group in summary_groups:
        if group:
            cells = [label] + [
                mean_time(group, key, seconds=True) for key, _ in CAP_PHASES
            ]
            lines.append("| " + " | ".join(cells) + " |")
    lines += [
        "",
        "## Did production keep up?",
        "",
        "Mean time to first reach each used supply level in the same paired games. A change can reduce time at cap by producing fewer units.",
        "",
        "| Group | 60 supply | 100 supply | 160 supply | 200 supply |",
        "| --- | ---: | ---: | ---: | ---: |",
    ]
    for label, group in groups:
        if not group:
            continue
        cells = [label] + [mean_time(group, f"used_{s}") for s in (60, 100, 160, 200)]
        lines.append("| " + " | ".join(cells) + " |")
    lines += [
        "",
        "## Economy and production tempo",
        "",
        (
            "Worker counts come from game observations. Accepted expansion orders can include retries. "
            "Basic, advanced and support orders track Marine, Reaper and Siege Tank for Terran, "
            "Zealot, Stalker and Immortal for Protoss, and Zergling, Roach and Queen for Zerg."
        ),
        "",
        "Each mean uses pairs with both times recorded. For incomplete milestones, n counts those pairs and recorded gives the baseline and candidate counts.",
        "",
        "| Group | Pairs | " + " | ".join(label for _, label in TEMPO_COLUMNS) + " |",
        "| --- | ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    for label, group in summary_groups:
        if group:
            cells = [label, str(len(group))] + [
                milestone_time(group, key) for key, _ in TEMPO_COLUMNS
            ]
            lines.append("| " + " | ".join(cells) + " |")
    terran = [pair for pair in pairs if pair["race"] == "Terran"]
    if terran:
        lines += [
            "",
            "## Terran income orders",
            "",
            "Each Orbital order counts a distinct Command Center. Times use accepted commands. Check the replay for completions. A missing order is shown as a dash.",
            "",
            "| Case | First Orbital | Second Orbital | First MULE |",
            "| --- | ---: | ---: | ---: |",
        ]
        for pair in terran:
            cells = [pair["id"]]
            for key in ("first_orbital", "second_orbital", "first_mule"):
                cells.append(
                    " → ".join(
                        elapsed(pair[side][key]) for side in ("baseline", "candidate")
                    )
                )
            lines.append("| " + " | ".join(cells) + " |")
    lines += [
        "",
        "## Could a producer use the supply?",
        "",
        "Mean time per game with enough minerals for a basic army order or a worker below target. Ready counts a free producer at cap. When both are ready that time counts once. The two Larva columns cover Zerg waits with and without supply room. Book priorities and resource reservations can still prevent an order.",
        "",
        "| Group | Ready at cap | Army only | Worker only | Both | Capped without Larva | Room without Larva |",
        "| --- | ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    for label, group in groups:
        if not group:
            continue
        cells = [label]
        for key in (
            "cap_ready_loops",
            "cap_army_only_loops",
            "cap_worker_only_loops",
            "cap_both_loops",
            "cap_no_larva_loops",
            "room_no_larva_loops",
        ):
            if "larva" in key and group[0]["race"] != "Zerg":
                cells.append("n/a")
            else:
                cells.append(mean_time(group, key))
        lines.append("| " + " | ".join(cells) + " |")
    lines += [
        "",
        "The last column gives the first differing observation and purchase receipt in game loops through the earlier finish. A dash means no difference. Older logs may lack receipts or replay lobby seeds.",
    ]
    book_header = " Macro book |" if named else ""
    book_alignment = " --- |" if named else ""
    for label, group in groups:
        if not group:
            continue
        lines += [
            "",
            f"## {label}",
            "",
            f"| Case |{book_header} Capped time | First 200 | One-slot army wait | Ready at cap | Starting town hall | Requested seed | Replay lobby seed | First capped interval | Observation / receipt |",
            f"| --- |{book_alignment} ---: | ---: | ---: | ---: | --- | ---: | --- | --- | --- |",
        ]
        for pair in group:
            old, new = pair["baseline"], pair["candidate"]
            diff = pair.get("difference")
            change = (
                " / ".join(str(t) if t is not None else "-" for t in diff)
                if diff
                else "n/a"
            )
            seeds = " → ".join(
                str(seed) if seed is not None else "n/a"
                for seed in (old.get("replay_lobby_seed"), new.get("replay_lobby_seed"))
            )
            book_cell = f" {new['play_book']} |" if named else ""
            lines.append(
                f"| {pair['id']} |{book_cell} {paired_time(old['capped'], new['capped'])} | "
                f"{paired_time(old['maxout'], new['maxout'])} | {paired_time(old['one_slot'], new['one_slot'])} | "
                f"{paired_time(old['cap_ready_loops'], new['cap_ready_loops'])} | "
                f"{old['spawn']} → {new['spawn']} | "
                f"{old.get('requested_seed', 'n/a')} | {seeds} | "
                f"{capped_interval(old['first_capped'])} → {capped_interval(new['first_capped'])} | {change} |"
            )
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("baseline", type=Path)
    parser.add_argument("candidate", type=Path)
    parser.add_argument(
        "--macro-books",
        action="store_true",
        help="pair named standard cases with their ordinary release baseline cases",
    )
    args = parser.parse_args()
    sys.path.append(str(Path.home() / "sc2-local-arena" / "pylibs"))
    try:
        print(
            markdown(
                compare(args.baseline, args.candidate, macro_books=args.macro_books)
            )
        )
    except ModuleNotFoundError as exc:
        parser.error(f"SC2 replay decoding needs mpyq and s2protocol ({exc})")
    except (OSError, ValueError, KeyError, TypeError) as exc:
        parser.error(str(exc))


if __name__ == "__main__":
    main()
