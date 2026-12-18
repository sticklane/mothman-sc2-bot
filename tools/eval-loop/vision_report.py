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


def page(folder):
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
    template = Path(__file__).with_suffix(".html").read_text()
    return template.replace("/*VISION*/", encode(data))


def publish(arena, folder):
    from decision_review import index_page

    content = page(folder)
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
    args = parser.parse_args()
    publish(args.arena, args.forecast)
