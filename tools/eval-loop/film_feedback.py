"""Persist reviewer hypotheses alongside their exact recording and paired drill."""

import argparse
import json
import re
import sqlite3
from contextlib import closing
from pathlib import Path

ROOT = Path.home() / "sc2-local-arena/eval-loop/runtime/drill-gallery"
CATALOG = Path(__file__).resolve().parents[1] / "arena-scenarios.json"


def catalog(path=CATALOG):
    return {r["id"]: r for r in json.loads(path.read_bytes())["scenarios"]}


def words(text):
    """Match concrete unit and tactic names, including common SC2 shorthand."""
    aliases = {
        "lings": "zergling",
        "ling": "zergling",
        "banes": "baneling",
        "bane": "baneling",
        "zealots": "zealot",
        "roaches": "roach",
        "mines": "mine",
        "scvs": "scv",
        "kiting": "kite",
    }
    terms = re.findall(r"[a-z]+", text.lower())
    return {aliases.get(w, w.removesuffix("s") if len(w) > 4 else w) for w in terms}


def route(clip, body, scenarios, choice=None):
    if choice == "":
        return None, "review"
    if choice is not None:
        if choice not in scenarios:
            raise ValueError("Unknown drill")
        return choice, "chosen"
    if clip["name"] in scenarios and clip.get("collection") != "Ladder":
        return clip["name"], "recorded"
    # Never turn vague advice into a random drill. Require a unit by name and
    # only suggest a related drill when both races are known and agree.
    terms = words(body)
    candidates = []
    for sid, row in scenarios.items():
        if (clip["race"], clip["enemy"]) != (row["our_race"], row["enemy_race"]):
            continue
        units = {
            u[0].lower().replace("-", "")
            for side in ("p1_units", "p2_units")
            for u in row.get(side, [])
        }
        hits = terms & units
        if not hits:
            continue
        details = words(row["description"] + " " + row["category"])
        candidates.append((len(hits), len(terms & details), sid))
    candidates.sort(reverse=True)
    if candidates and (len(candidates) == 1 or candidates[0][:2] != candidates[1][:2]):
        return candidates[0][2], "suggested"
    return None, "review"


def setup(db):
    db.execute("""CREATE TABLE IF NOT EXISTS results (
        note INTEGER PRIMARY KEY REFERENCES notes(id), report TEXT NOT NULL)""")
    db.execute("""CREATE TABLE IF NOT EXISTS feedback (
        note INTEGER PRIMARY KEY REFERENCES notes(id), context TEXT NOT NULL,
        scenario TEXT, basis TEXT NOT NULL, resolution TEXT)""")


def attach(db, note, clip, body, request, scenarios):
    sid, basis = route(clip, body, scenarios, request.get("scenario"))
    site = request.get("front")
    if site is not None and (
        type(site) is not int or not 1 <= site <= len(clip["fronts"])
    ):
        raise ValueError("Invalid front")
    context = {
        k: clip.get(k)
        for k in (
            "sha",
            "rev",
            "collection",
            "category",
            "map",
            "race",
            "enemy",
            "result",
            "match_id",
            "player_slot",
            "start",
            "end",
            "description",
        )
    }
    context["front"] = site
    context["location"] = clip["fronts"][site - 1]["xy"] if site else clip.get("center")
    db.execute(
        "INSERT INTO feedback(note,context,scenario,basis) VALUES(?,?,?,?)",
        (note, json.dumps(context), sid, basis),
    )


def read_notes(db):
    rows = db.execute("""SELECT notes.*, context, scenario, basis, resolution, report FROM notes LEFT JOIN results ON results.note=notes.id
        LEFT JOIN feedback ON notes.id=feedback.note ORDER BY notes.id DESC""")
    return [
        dict(
            r,
            context=json.loads(r["context"] or "{}"),
            report=json.loads(r["report"] or "null"),
        )
        for r in rows
    ]


def pending(root):
    path = root.resolve() / "comments.sqlite"
    if not path.is_file():
        return []
    with closing(sqlite3.connect(path.as_uri() + "?mode=ro", uri=True)) as db:
        db.row_factory = sqlite3.Row
        if not db.execute(
            "SELECT 1 FROM sqlite_master WHERE name='feedback'"
        ).fetchone():
            return []
        return [r for r in read_notes(db) if r["resolution"] is None]


def practice(notes, scenarios, batch, limit=2):
    """Rotate active hypotheses, grouping all notes for a drill into one slot."""
    groups = {}
    for row in notes:
        if row["scenario"] in scenarios:
            groups.setdefault(row["scenario"], []).append(row)
    if not groups:
        return []
    names = list(groups)
    offset = batch * limit % len(names)
    return [
        r for name in (names[offset:] + names[:offset])[:limit] for r in groups[name]
    ]


def report(root, notes, comparison, job):
    """Only report a matched drill. A score change cannot validate the comment."""
    by_id = {row["id"]: row for row in comparison}
    with closing(sqlite3.connect(root / "comments.sqlite")) as db, db:
        for n in notes:
            outcome = by_id.get(n["scenario"])
            if outcome is None:
                continue
            record = {k: outcome[k] for k in ("baseline_result", "result", "delta")}
            db.execute(
                """INSERT OR REPLACE INTO results(note,report)
                    SELECT notes.id, ? FROM notes JOIN feedback ON notes.id=feedback.note
                    WHERE notes.id=? AND clip=? AND scenario=? AND resolution IS NULL""",
                (json.dumps(dict(record, job=job)), n["id"], n["clip"], n["scenario"]),
            )


def update(db, note, resolution):
    if (
        type(note) is not int
        or not db.execute(
            "UPDATE feedback SET resolution=? WHERE note=?", (resolution, note)
        ).rowcount
    ):
        raise ValueError("Unknown note")
    if resolution is None:
        db.execute("DELETE FROM results WHERE note=?", (note,))


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--root", type=Path, default=ROOT)
    p.add_argument("--resolve", type=int)
    p.add_argument("--result", help="Evidence and decision for the reviewer")
    p.add_argument("--batch", type=int, help="Only show selected catalog drills")
    args = p.parse_args()
    if args.resolve is not None:
        if not args.result or not args.result.strip() or len(args.result) > 4000:
            p.error("Provide --result with evidence")
        with closing(sqlite3.connect(args.root / "comments.sqlite")) as db, db:
            update(db, args.resolve, args.result.strip())
    rows = pending(args.root.resolve())
    if args.batch is not None:
        rows = practice(rows, catalog(), args.batch)
    print(json.dumps(rows, indent=2, ensure_ascii=False))


if __name__ == "__main__":
    main()
