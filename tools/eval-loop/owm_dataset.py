"""Select paired local ladder games for opponent-state training, disjoint by opponent."""

import hashlib
import json
import sqlite3
import sys
from pathlib import Path

from ladder_worker import reviewed_pairs


def examples(root):
    db = sqlite3.connect(
        (root / "play/decisions/decisions.sqlite").resolve().as_uri() + "?mode=ro",
        uri=True,
    )
    with db:
        eligible = dict(
            db.execute(
                "select sha,split from games join game_builds using(sha) "
                "where source='loop' and baseBuild=75689 and split in ('train','validation')"
            )
        )
    db.close()
    seen = set()
    for f in sorted((root / "runs").glob("*/comparison.json")):
        doc = json.loads(f.read_text())
        if not isinstance(doc, dict) or not doc.get("pairs"):
            continue
        summaries = {
            arm: json.loads((f.parent / arm / "summary.json").read_text())
            for arm in ("baseline", "candidate")
        }
        doc = reviewed_pairs(f.parent, doc, summaries)
        allowed = {tuple(r["fixture"]) for r in doc["pairs"]}
        for arm in ("baseline", "candidate"):
            folder = f.parent / arm
            for m in summaries[arm]["matches"]:
                key = tuple(m[k] for k in ("bot1", "bot2", "map", "random_seed"))
                if key not in allowed or m["bot2"].startswith("Mothman-"):
                    continue
                p = folder / "arena/runs/ladder/replays" / (m["slug"] + ".SC2Replay")
                if not p.is_file():
                    continue
                bot = m["bot1"]
                if not bot.startswith("Mothman-") or Path(bot).name != bot:
                    continue
                log = p.parents[1] / "logs" / f"{p.stem}_{bot}.log"
                if not log.is_file():
                    continue
                sha = hashlib.sha256(p.read_bytes()).hexdigest()
                if sha not in eligible or sha in seen:
                    continue
                seen.add(sha)
                opponent = m["bot2"].strip().casefold()
                holdout = (
                    int(hashlib.sha256(opponent.encode()).hexdigest(), 16) % 5 == 0
                )
                if not holdout and eligible[sha] != "train":
                    continue
                yield {
                    "sha": sha,
                    "path": str(p.resolve()),
                    "bot": bot,
                    "log_sha": hashlib.sha256(log.read_bytes()).hexdigest(),
                    "opponent": opponent,
                    "held_out": holdout,
                }


if __name__ == "__main__":
    print(json.dumps(list(examples(Path(sys.argv[1]))), indent=2))
