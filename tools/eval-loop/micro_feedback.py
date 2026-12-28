"""Learn a bounded preference for better SC2 drill trajectories, with the pro encoder fixed."""

import argparse
import copy
import hashlib
import json
from collections import Counter
from pathlib import Path

import torch
from micro_contrast import contrast, line_preferences
from micro_imitation import ACTIONS
from micro_preferences import fit as fit_preferences
from micro_receipts import load, receipts
from micro_transfer import INTERRUPTED_ENDS, front, read_run
from torch import nn
from torch.nn import functional as F
from train_micro import RACES, encode, layer, read, summarize

# Only action families under the learned controller's authority.
CONTROLLED = {"target", "attack", "back", "side"}
RESERVED = Path(__file__).with_name("expansion_contacts.json")


def check_pair(a, b, splits, reserved):
    origin = a.get("origin_match_id")
    if not origin or splits.get(origin) != "train" or origin in reserved:
        return "reserved_origin"
    for key in (
        "id",
        "origin_match_id",
        "race",
        "enemy_race",
        "duel_seed",
        "opponent_mode",
        "p2_bot",
        "p1_start_xy",
        "start_loop",
        "end_loop",
        "end_reason",
        "p1_start_types",
        "p2_start_types",
        "applied_p1_upgrade_ids",
        "applied_p2_upgrade_ids",
    ):
        if key not in a or a[key] != b.get(key):
            return "different_" + key
    if a["end_reason"] in INTERRUPTED_ENDS:
        return "interrupted_outcome"
    if a["opponent_mode"] not in ("self", "dummy"):
        return "unknown_opponent"
    if a["opponent_mode"] == "self":
        if not a.get("rival_sha256") or a["rival_sha256"] != b.get("rival_sha256"):
            return "unverified_rival"
        if not all(r.get("rival_accepted", 0) for r in (a, b)):
            return "inactive_rival"
    for run in (a, b):
        if not run.get("two_base_valid") or run.get("two_base_errors"):
            return "invalid_pressure"
    return None


def trajectory(folder, outcome, model, scenario=None):
    rows = []
    race = None
    for r in receipts(folder):
        if r["sha"] != outcome["replay_sha256"]:
            raise ValueError("replay and capture disagree")
        race = r["matchup"][0]
        if r["label"] not in CONTROLLED:
            continue
        kind = r["inputs"][0]
        if model["race"][model["kinds"].index(kind)] != RACES.index(race):
            continue
        rows.append(
            [
                r["sha"],
                "drill",
                r["matchup"],
                r["tick"],
                r["actor_tag"],
                r["event_key"],
                *r["inputs"],
                r["label_id"],
                r["weight"],
                front(scenario, r["actor_point"]) if scenario else None,
            ]
        )
    return race, rows


def verified_pairs(pairs, splits, reserved, audit, used):
    for left, right, *arenas in pairs:
        folders = {
            p.parent.name for root in (left, right) for p in root.glob("*/arena.json")
        }
        if not folders:
            raise ValueError("no recorded drills")
        for name in sorted(folders):
            dirs = [root / name for root in (left, right)]
            note = {"folders": list(map(str, dirs)), "case": name}
            audit.append(note)
            if not all((d / "arena.json").is_file() for d in dirs):
                note["skip"] = "missing_arm"
                continue
            a, b = (load(d / "arena.json")["scenarios"][0] for d in dirs)
            reason = check_pair(a, b, splits, reserved)
            if reason:
                note["skip"] = reason
                continue
            cases = [load(d / "case.json")["scenarios"] for d in dirs]
            if (
                cases[0] != cases[1]
                or len(cases[0]) != 1
                or cases[0][0].get("origin_match_id") != a["origin_match_id"]
                or cases[0][0].get("id") != a["id"]
            ):
                note["skip"] = "different_case"
                continue
            try:
                outcomes, layouts, _ = zip(*(read_run(d / "arena.json") for d in dirs))
            except (ValueError, OSError) as error:
                note.update(skip="unverified_replay", error=str(error))
                continue
            hashes = [o["replay_sha256"] for o in outcomes]
            note.update(
                replays=hashes,
                origin=a["origin_match_id"],
                mode=a["opponent_mode"],
                exact=layouts[0] is not None and layouts[0] == layouts[1],
            )
            if hashes[0] == hashes[1] or any(h in used for h in hashes):
                note["skip"] = "duplicate_replay"
                continue
            if any(outcomes[0][k] != outcomes[1][k] for k in ("map", "engine")):
                note["skip"] = "different_arena"
                continue
            if any(
                side["unpriced"]
                for o in outcomes
                for side in o["credited_losses"].values()
            ):
                note["skip"] = "unpriced_loss"
                continue
            rewards = [
                o["minerals_gathered"] + o["replacement_cost_advantage"]
                for o in outcomes
            ]
            note["scores"] = rewards
            if arenas and any(not o["line_rewards"] for o in outcomes):
                note["skip"] = "unresolved_line_reward"
                continue
            if not arenas and rewards[0] == rewards[1]:
                note["skip"] = "tie"
                continue
            yield dirs, arenas, (a, b), outcomes, note


def examples(pairs, model, splits, reserved, audit, *, combat=False):
    if combat and any(len(pair) != 4 for pair in pairs):
        raise ValueError("combat feedback requires --contrast for every pair")
    used = set()
    for dirs, arenas, (a, b), outcomes, note in verified_pairs(
        pairs, splits, reserved, audit, used
    ):
        (race, x), (other, y) = (
            trajectory(d, o, model, scene if arenas else None)
            for d, o, scene in zip(dirs, outcomes, (a, b))
        )
        if not x or not y or race != other:
            note["skip"] = "no_supported_commands"
            continue
        if arenas:
            x, y = contrast(dirs, arenas, (a, b), (x, y), note)
            if not x or not y:
                note["skip"] = "no_reciprocal_switch"
                continue
            preferences = list(line_preferences((x, y), outcomes, note, combat=combat))
            if not preferences:
                continue
        else:
            preferences = [(x, y, note["scores"][1] - note["scores"][0])]
        used.update(note["replays"])
        note.update(race=race, commands=[len({r[5] for r in rows}) for rows in (x, y)])
        for left_rows, right_rows, delta in preferences:
            yield race, left_rows, right_rows, delta


def linear(params):
    w, b = torch.tensor(params["w"]), torch.tensor(params["b"])
    result = nn.Linear(w.size(1), w.size(0))
    result.load_state_dict({"weight": w, "bias": b})
    return result


def tensors(rows, model):
    x = encode(rows, model["kinds"])
    with torch.no_grad():
        h = linear(model["encoder"])(x).relu()
    return (
        h,
        torch.tensor([r[10] for r in rows]),
        torch.tensor([r[11] for r in rows], dtype=torch.float32),
    )


def logp(head, data):
    h, y, _ = data
    return -F.cross_entropy(head(h), y, reduction="none")


def mean(values, weights):
    return (values * weights).sum() / weights.sum()


def adapt(model, race, examples, pro):
    old = linear(model["heads"][RACES.index(race)]).requires_grad_(False)
    new = copy.deepcopy(old).requires_grad_(True)
    train = tensors([r for r in pro if r[1] == "train"], model)
    valid = tensors([r for r in pro if r[1] == "validation"], model)
    traces = []
    weights = []
    for r, x, y, delta in examples:
        if r != race:
            continue
        traces.extend([x, y] if delta > 0 else [y, x])
        weights.append(abs(delta))
    if not weights:
        raise ValueError("No usable preference pairs for " + race)
    data = tensors([row for group in traces for row in group], model)
    # One command gets one vote, then normalize each game. Cap unusually large outcomes.
    widths = [len(group) for group in traces]
    norm = torch.cat([w / w.sum() for w in data[2].split(widths)])
    strength = torch.tensor(weights, dtype=torch.float32)
    strength = strength.clamp(max=strength.median() * 2)
    reference = logp(old, data)
    prior = old(train[0]).softmax(1)
    original = mean(-logp(old, valid), valid[2]).item()
    opt = torch.optim.Adam(new.parameters(), lr=0.002)
    best = copy.deepcopy(old)
    record = {
        "pairs": len(weights),
        "epoch": 0,
        "preference_loss": float(torch.log(torch.tensor(2.0))),
        "kl": 0.0,
        "validation": original,
    }

    def loss():
        values = (logp(new, data) - reference) * norm
        scores = torch.stack([v.sum() for v in values.split(widths)])
        preference = mean(F.softplus(-2 * (scores[1::2] - scores[::2])), strength)
        kl = mean(
            F.kl_div(new(train[0]).log_softmax(1), prior, reduction="none").sum(1),
            train[2],
        )
        return preference, kl

    for epoch in range(20):
        preference, kl = loss()
        opt.zero_grad()
        (preference + 2 * kl).backward()
        opt.step()
        with torch.no_grad():
            pref, kl = loss()
            ce = mean(-logp(new, valid), valid[2]).item()
            if (
                kl <= 0.005
                and ce <= original * 1.005
                and pref < record["preference_loss"]
            ):
                record.update(
                    epoch=epoch + 1,
                    kl=float(kl),
                    validation=ce,
                    preference_loss=float(pref),
                )
                best = copy.deepcopy(new)
    # Diagnostics only. Keep the test set out of the optimizer and step selection.
    with torch.no_grad():
        # The second group of each pair is preferred. Equal weight per preference
        # avoids counting a command to ten units as ten decisions.
        preferred = (
            torch.arange(len(widths)).repeat_interleave(torch.tensor(widths)) % 2 == 1
        )
        before = old(data[0]).argmax(1)
        after = best(data[0]).argmax(1)
        record["practice_scores"] = {
            "preferred_top1_before": float(mean(before == data[1], norm * preferred)),
            "preferred_top1_after": float(mean(after == data[1], norm * preferred)),
            "top1_changed_both_arms": float(mean(before != after, norm)),
        }
        for split in ("validation", "test"):
            rows = [r for r in pro if r[1] == split]
            if rows:
                h, y, w = tensors(rows, model)
                record[split + "_scores"] = {
                    k: summarize(head(h), y, w)
                    for k, head in (("frozen", old), ("updated", best))
                }
                record[split + "_scores"]["changed"] = float(
                    mean(old(h).argmax(1) != best(h).argmax(1), w)
                )
    return layer(best), record


def train(source, out, samples, pairs, reserve, *, combat=False):
    torch.set_num_threads(3)
    torch.manual_seed(1700)
    model = load(source / "policy.json")
    if tuple(model["actions"]) != ACTIONS:
        raise ValueError("action vocabulary mismatch")
    splits = load(source / "splits.json")
    reserved = {r["origin_match_id"] for r in load(reserve)["scenarios"]}
    rows = read(samples)
    if {r[0]: r[1] for r in rows} != splits:
        raise ValueError("pro data does not match the source split manifest")
    report = {
        "reward": "army_value_10s" if combat else "economy_and_trade",
        "reference": hashlib.sha256((source / "policy.json").read_bytes()).hexdigest(),
        "pairs": [],
        "races": {},
    }
    learning = list(
        examples(pairs, model, splits, reserved, report["pairs"], combat=combat)
    )
    print(
        "usable",
        len(learning),
        "excluded",
        dict(Counter(row["skip"] for row in report["pairs"] if "skip" in row)),
        flush=True,
    )
    updated = copy.deepcopy(model)
    for i, race in enumerate(RACES):
        head, record = adapt(
            model, race, learning, [r for r in rows if r[2][0] == race]
        )
        updated["heads"][i] = head
        report["races"][race] = record
        print(
            race,
            {k: v for k, v in record.items() if not k.endswith("_scores")},
            flush=True,
        )
    out.mkdir(parents=True, exist_ok=False)
    (out / "policy.json").write_text(
        json.dumps(updated, separators=(",", ":"), allow_nan=False) + "\n"
    )
    (out / "heads.json").write_text(
        json.dumps(updated["heads"], separators=(",", ":"), allow_nan=False) + "\n"
    )
    choices = fit_preferences(report["pairs"], splits)
    (out / "choices.json").write_text(json.dumps(choices) + "\n")
    (out / "splits.json").write_bytes((source / "splits.json").read_bytes())
    (out / "feedback.json").write_text(json.dumps(report, indent=1, allow_nan=False))


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("source", type=Path)
    p.add_argument("out", type=Path)
    p.add_argument("--contacts", nargs="+", required=True, type=Path)
    p.add_argument("--pair", action="append", nargs=2, type=Path, default=[])
    p.add_argument(
        "--contrast",
        action="append",
        nargs=4,
        type=Path,
        default=[],
        metavar=("LEFT", "RIGHT", "LEFT_ARENA", "RIGHT_ARENA"),
        help="run trusted native packages in both directions and train on verified switches",
    )
    p.add_argument("--reserve", type=Path, default=RESERVED)
    p.add_argument(
        "--combat",
        action="store_true",
        help="learn from army exchanges on the affected front in the next ten seconds",
    )
    a = p.parse_args()
    if not a.pair and not a.contrast:
        p.error("provide --pair or --contrast")
    if a.combat and a.pair:
        p.error("--combat requires --contrast instead of --pair")
    train(a.source, a.out, a.contacts, a.pair + a.contrast, a.reserve, combat=a.combat)
