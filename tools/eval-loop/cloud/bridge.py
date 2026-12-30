"""Import authenticated feedback into the local evaluator and return paired outcomes."""

import argparse
import hashlib
import json
import time
from contextlib import closing

import drill_gallery
import film_feedback
import requests
from objects import NOTES, Conflict, put, read
from publish import client, publish

SUB = "https://pubsub.googleapis.com/v1/projects/fooszone/subscriptions/mothman-feedback-arena"


def merge(db, notes):
    """Remote owns the observation and reopen/withdraw events, local owns results."""
    db.execute("""CREATE TABLE IF NOT EXISTS cloud_notes (
        remote INTEGER PRIMARY KEY, local INTEGER UNIQUE REFERENCES notes(id),
        revision INTEGER NOT NULL, request_id TEXT NOT NULL)""")
    dirty = False
    for item in reversed(notes):
        link = db.execute(
            "SELECT * FROM cloud_notes WHERE remote=?", (item["id"],)
        ).fetchone()
        if not link:
            sec = film_feedback.screen_untrusted_text(item.get("body", ""))
            if sec["flagged"]:
                print(
                    f"Quarantined flagged cloud feedback remote_id={item['id']} "
                    f"reasons={','.join(sec['reasons'])}",
                    flush=True,
                )
            i = db.execute(
                "INSERT INTO notes(clip,name,loop,body,created) VALUES(?,?,?,?,?)",
                tuple(item[k] for k in ("clip", "name", "loop", "body", "created")),
            ).lastrowid
            db.execute(
                "INSERT INTO feedback(note,context,scenario,basis,resolution) VALUES(?,?,?,?,?)",
                (
                    i,
                    json.dumps(item["context"]),
                    item["scenario"],
                    item["basis"],
                    item["resolution"],
                ),
            )
            db.execute(
                "INSERT INTO cloud_notes VALUES(?,?,?,?)",
                (item["id"], i, item["version"], item["request_id"]),
            )
            if item["report"]:
                db.execute(
                    "INSERT INTO results(note,report) VALUES(?,?)",
                    (i, json.dumps(item["report"])),
                )
            continue
        if (
            link["request_id"] != item["request_id"]
            or item["version"] < link["revision"]
        ):
            raise ValueError("Cloud history conflict. Check the stored generation.")
        i = link["local"]
        if item["version"] > link["revision"]:
            film_feedback.update(db, i, item["resolution"])
            db.execute("DELETE FROM results WHERE note=?", (i,))
            db.execute(
                "UPDATE cloud_notes SET revision=? WHERE local=?", (item["version"], i)
            )
        local = db.execute(
            """SELECT resolution,report FROM feedback LEFT JOIN results
                ON feedback.note=results.note WHERE feedback.note=?""",
            (i,),
        ).fetchone()
        result = json.loads(local["report"] or "null")
        if (item["report"], item["resolution"]) != (result, local["resolution"]):
            item.update(report=result, resolution=local["resolution"])
            dirty = True
    return dirty


def reconcile(session, root):
    for _ in range(5):
        notes, generation = read(session, NOTES, "notes.json", [])
        with closing(drill_gallery.connect(root)) as db, db:
            db.execute("BEGIN IMMEDIATE")
            changed = merge(db, notes)
        if not changed:
            return
        try:
            put(session, NOTES, "notes.json", generation, notes)
            return
        except Conflict:
            continue
    raise RuntimeError("Concurrent updates. Will retry.")


def exchange(session, root):
    r = session.post(SUB + ":pull", json={"maxMessages": 50}, timeout=95)
    r.raise_for_status()
    messages = r.json().get("receivedMessages", [])
    # Never trust message data. Fetch the latest committed generation even on
    # an empty pull so outages, duplicate deliveries and reordered events heal.
    reconcile(session, root)
    if messages:
        ack = session.post(
            SUB + ":acknowledge",
            json={"ackIds": [m["ackId"] for m in messages]},
            timeout=15,
        )
        ack.raise_for_status()
        print(f"Applied current feedback and acknowledged {len(messages)} events")


def _active_local_clip_keys(root):
    playlist = root / "playlist.json"
    if playlist.is_file():
        order = json.loads(playlist.read_bytes())
        if isinstance(order, list) and order:
            return {str(k) for k in order}
    return None


def followups(root):
    index = root / "followup/index.json"
    if not index.is_file():
        return
    active_clips = _active_local_clip_keys(root)
    # An automatic upload may only include pairs linked to an active hosted note.
    with closing(drill_gallery.connect(root)) as db:
        matches = db.execute("""SELECT n.clip, f.scenario, r.report FROM cloud_notes c
            JOIN notes n ON c.local=n.id
            JOIN feedback f ON c.local=f.note JOIN results r ON r.note=f.note
            WHERE f.resolution IS NULL""")
        pairs = {
            (json.loads(r["report"]).get("job"), r["scenario"])
            for r in matches
            if active_clips is None or r["clip"] in active_clips
        }
    clips = json.loads(index.read_bytes())["clips"]
    keys = {c["key"] for c in clips if (c["job"], c["name"]) in pairs}
    if not keys:
        return
    mark = root / "followup/cloud-published"
    current = hashlib.sha256(json.dumps(sorted(keys)).encode()).hexdigest()
    if not mark.exists() or mark.read_text() != current:
        published = publish("followup", 3, pairs=pairs)
        if keys <= published:
            mark.write_text(current)


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--once", action="store_true")
    args = p.parse_args()
    folder = drill_gallery.ROOT
    reconcile(client(), folder)
    if not args.once:
        while True:
            try:
                exchange(client(), folder)
                followups(folder)
            except (requests.RequestException, Conflict) as error:
                print("Retrying cloud feedback after", type(error).__name__, flush=True)
                time.sleep(20)
            time.sleep(3)
