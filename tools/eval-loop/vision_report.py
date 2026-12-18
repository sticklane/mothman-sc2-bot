"""Link recorded player vision and held-out forecasts to the decision dashboard."""

import argparse
import fcntl
from datetime import UTC, datetime
from pathlib import Path

from loop import digest, read
from play_review import encode, save


def view(row):
    return {
        **{
            k: row[k]
            for k in (
                "entry",
                "mid",
                "key",
                "match",
                "site",
                "xy",
                "result",
                "tick",
                "lost",
                "hit",
                "units_lost",
                "split",
                "hall_deaths",
            )
        },
        "empty": not row["sample"][1],
        "workers": row["current"]["workers"],
        "prior": row["prior"]["theirs"]["types"],
        "attackers": row["current"]["theirs"]["types"],
        "defenders": row["current"]["ours"]["types"],
        "other": row["current"]["other_sites"],
    }


def responses(rows, sites, workers=None):
    """Attach a sampled decision once even if several bases triggered it."""

    def key(site):
        return site["mid"], site["tick"], *site["xy"]

    tracks = {}
    if workers is not None:
        tracks = {key(t): t for t in workers["tracks"]}
        if (
            len(tracks) != len(workers["tracks"])
            or set(tracks) != {key(r) for r in sites["parallel"]}
            or workers["offsets"] != [0, 112, 224, 336, 448, 560]
            or workers["input_sha256"] != digest(sites)
        ):
            raise ValueError("worker tracks do not match orders")
    by_tick = {}
    for row in rows:
        if row["other"]:
            by_tick.setdefault((row["key"][0], row["tick"]), row)
    for site in sites["parallel"]:
        row = by_tick.get((site["sha"], site["tick"]))
        if (
            not row
            or row["mid"] != site["mid"]
            or row["split"] != site["split"]
            or row["key"][1] != site["side"]
        ):
            raise ValueError("orders and defense windows do not match")
        row.setdefault("fronts", []).append(
            {
                "xy": site["xy"],
                "first": len(site["orders"]),
                "track": tracks.get(key(site)),
                "delay": site["first_target"],
                "units": site["targeted_units"],
                "workers": site["current"]["workers"],
                "ours": site["current"]["ours"]["types"],
                "enemy": site["current"]["theirs"]["types"],
                "lost": len(site["lost"]),
                "hall": site["hall_deaths"],
            }
        )


def page(folder, practice=None):
    report = read(folder / "forecast.json")
    rows = read(folder / "windows.json")
    if digest(rows) != report["inputs_sha256"]:
        raise ValueError("forecast and windows do not match")
    data = {
        "date": datetime.fromtimestamp(
            (folder / "forecast.json").stat().st_mtime, UTC
        ).isoformat(timespec="minutes"),
        "build": report["build"],
        "workers": report["summary"],
        "halls": report["halls"]["summary"],
        "coverage": report["coverage"],
        "rows": [view(r) for r in rows],
    }
    if practice:
        sites = read(practice / "sites.json")
        study = read(practice / "study.json")
        if study["input_sha256"] != digest(sites):
            raise ValueError("practice and orders do not match")
        path = practice / "workers.json"
        responses(data["rows"], sites, read(path) if path.exists() else None)
        data["mining"] = path.exists()
        data["practice"] = study["summary"]
        data["budget"] = study["extra_sites"]
    template = Path(__file__).with_suffix(".html").read_text()
    return template.replace("/*VISION*/", encode(data))


def publish(arena, folder, practice=None):
    from decision_review import index_page

    content = page(folder, practice)
    dest = arena.resolve() / "eval-loop/runtime/play/decisions"
    with (dest / "sync.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if (dest / "pending").exists():
            raise ValueError("unfinished decision review")
        save(dest / "vision.html", content)
        save(dest / "index.html", index_page(dest))
    print((dest / "vision.html").as_uri())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("arena", type=Path)
    parser.add_argument("forecast", type=Path)
    parser.add_argument("--practice", type=Path)
    args = parser.parse_args()
    publish(args.arena, args.forecast, args.practice)
