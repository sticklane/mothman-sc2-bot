"""Compare local practice against today's ladder visits. Only reads dashboard exports."""

import argparse
import hashlib
import json
from collections import Counter, defaultdict
from pathlib import Path

LEVELS = ("type", "context", "detail", "repeat")
PRIORITY = {"missing": 0, "type": 1, "context": 2}
FAMILY = ("build", "entry", "match", "threat", "site", "phase", "parallel")


def periods(history, batches):
    if batches < 1:
        raise ValueError("--batches must be positive")
    train = sorted(
        (r for r in history if r["split"] == "train"), key=lambda r: r["batch"]
    )
    return {
        "before": train[: -2 * batches],
        "previous": train[-2 * batches : -batches],
        "latest": train[-batches:],
        "total": train,
    }


def local(rows):
    return {
        "batches": len(rows),
        "first": rows[0]["batch"] if rows else None,
        "last": rows[-1]["batch"] if rows else None,
        **{
            k: sum(r[k] for r in rows)
            for k in ("games", "visits", "novel", "unfamiliar")
        },
    }


def coverage(rows, windows):
    counts = defaultdict(Counter)
    for row in rows:
        for batch, milestones in row["first"].items():
            counts[batch].update(milestones)
    if counts.keys() - {r["batch"] for r in windows["total"]}:
        raise ValueError("ladder coverage references an unknown training batch")
    data = {
        "games": len({mid for r in rows for mid in r["games"]}),
        **{k: sum(r[k] for r in rows) for k in ("visits", "sampled", "similar")},
    }
    for name, period in windows.items():
        data[name] = {k: sum(counts[r["batch"]][k] for r in period) for k in LEVELS}
    return data


def entry_matchups(rows, windows):
    """Use the races in each replay so Random entries retain all matchups."""
    groups = defaultdict(list)
    for r in rows:
        groups[r["build"], r["entry"], r["match"]].append(r)
    for (build, entry, match), group in sorted(groups.items()):
        defenses = [r for r in group if r["role"] == "defend"]
        yield {
            "build": build,
            "entry": entry,
            "match": match,
            **coverage(group, windows),
            "busy_defense": coverage([r for r in defenses if r["parallel"]], windows),
            "isolated_defense": coverage(
                [r for r in defenses if not r["parallel"]], windows
            ),
        }


def defense_priorities(rows, dashboard):
    """Rank games with damage after an uncovered defense, including eventual wins."""
    families = defaultdict(dict)
    for r in rows:
        if r["role"] != "defend" or r["level"] == "detail":
            continue
        family = tuple(r[k] for k in FAMILY)
        for mid in r["damage"]:
            # Several levels can occur in one game. Keep its least familiar example.
            examples = families[family]
            if (
                mid in examples
                and PRIORITY[examples[mid]["level"]] <= PRIORITY[r["level"]]
            ):
                continue
            sha, side, seq = r["games"][str(mid)]
            examples[mid] = {
                "game": mid,
                "win": mid in r["wins"],
                "level": r["level"],
                "url": f"{dashboard}#{sha}:{side}:{seq}",
            }

    ranked = []
    for key, items in sorted(families.items(), key=lambda x: (-len(x[1]), x[0])):
        ranked.append(
            {
                **dict(zip(FAMILY, key, strict=True)),
                "damage_games": len(items),
                "wins": sum(x["win"] for x in items.values()),
                "examples": [items[mid] for mid in sorted(items, reverse=True)],
            }
        )
    return ranked


def rematches(rows, split, practice):
    pairs = [
        p
        for r in rows
        if r["split"] == split
        for p in r.get("rematches", ())
        if (p["exposures"] > 0) == practice
    ]
    return {
        "pairs": len(pairs),
        "later_games": len({p["later"][0] for p in pairs}),
        "better": sum(p["gain"] > 0 for p in pairs),
        "same": sum(p["gain"] == 0 for p in pairs),
        "worse": sum(p["gain"] < 0 for p in pairs),
    }


def report(folder, batches):
    sources = {}

    def read(name):
        path = folder / (name + ".js")
        raw = path.read_bytes()
        sources[path.name] = hashlib.sha256(raw).hexdigest()
        prefix, _, body = raw.partition(b"=")
        if prefix != f"const {name.upper()}".encode():
            raise ValueError(f"unexpected export header in {path}")
        return json.loads(body)

    data = read("exposure")
    risk = read("review")["risk"]
    windows = periods(data["history"], batches)
    rows = data["ladder"]
    roles = defaultdict(list)
    workloads = defaultdict(list)
    for r in rows:
        roles[r["role"]].append(r)
        workloads[r["role"], r["parallel"]].append(r)
    return {
        "source_sha256": sources,
        "batches": batches,
        "local": {name: local(group) for name, group in windows.items()},
        "ladder": {
            "all": coverage(rows, windows),
            "by_entry_matchup": list(entry_matchups(rows, windows)),
            "by_role": {k: coverage(v, windows) for k, v in roles.items()},
            "by_role_parallel": [
                {"role": role, "parallel": busy, **coverage(v, windows)}
                for (role, busy), v in sorted(workloads.items())
            ],
        },
        "rematches": {
            split: {
                "with_practice": rematches(data["rows"], split, True),
                "without_practice": rematches(data["rows"], split, False),
            }
            for split in ("train", "validation")
        },
        "risk_curve": risk.get("curve", []),
        "defense_priorities": defense_priorities(
            rows, (folder / "index.html").resolve().as_uri()
        ),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path, help="runtime/play/decisions")
    parser.add_argument("--batches", type=int, default=10)
    parser.add_argument("--out", type=Path, help="write JSON here instead of stdout")
    args = parser.parse_args()
    try:
        result = report(args.folder, args.batches)
        text = json.dumps(result, sort_keys=True, indent=2, allow_nan=False)
        if args.out:
            args.out.write_text(text + "\n")
        else:
            print(text)
    except (ValueError, OSError, KeyError) as exc:
        parser.error(str(exc))


if __name__ == "__main__":
    main()
