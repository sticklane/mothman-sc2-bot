"""Watch or claim film room feedback on the arena host. No cloud credentials required."""

import argparse
import json
import secrets
import sqlite3
import time
from contextlib import closing
from pathlib import Path

import film_feedback

LEASE = 30 * 60


def connect(root):
    # Only use an existing gallery. Never create a second queue on a typo.
    db = sqlite3.connect(
        (root / "comments.sqlite").resolve().as_uri() + "?mode=rw", uri=True
    )
    db.row_factory = sqlite3.Row
    with db:
        db.execute("""CREATE TABLE IF NOT EXISTS film_claims(
            note INTEGER PRIMARY KEY REFERENCES notes(id), agent TEXT NOT NULL,
            token TEXT UNIQUE NOT NULL, expires INTEGER NOT NULL)""")
        db.execute("""CREATE TABLE IF NOT EXISTS film_evidence(
            note INTEGER PRIMARY KEY REFERENCES notes(id), evidence TEXT NOT NULL)""")
        db.execute("""CREATE TRIGGER IF NOT EXISTS invalidate_film_evidence
            AFTER UPDATE OF resolution ON feedback BEGIN
              DELETE FROM film_evidence WHERE note=NEW.note;
            END""")
        # Covers withdrawal, resolution and reopening, even between polls.
        db.execute("""CREATE TRIGGER IF NOT EXISTS invalidate_film_claim
            AFTER UPDATE OF resolution ON feedback BEGIN
              DELETE FROM film_claims WHERE note=NEW.note;
            END""")
    return db


def snapshot(db):
    """Public-to-local-agents metadata only. Keep notes and claim tokens out of logs."""
    rows = db.execute(
        """SELECT n.id, n.clip, n.loop, n.body, f.scenario, c.agent, c.expires,
        r.report FROM feedback f JOIN notes n ON n.id=f.note
        LEFT JOIN results r ON r.note=f.note
        LEFT JOIN film_claims c ON c.note=f.note AND c.expires>?
        WHERE f.resolution IS NULL ORDER BY n.id""",
        (int(time.time()),),
    )
    out = {}
    for r in rows:
        sec = film_feedback.screen_untrusted_text(r["body"])
        meta = {k: r[k] for k in ("id", "clip", "loop", "scenario", "agent", "expires")}
        meta["report"] = json.loads(r["report"] or "null")
        meta["untrusted"] = True
        meta["flagged"] = sec["flagged"]
        meta["flag_reasons"] = sec["reasons"]
        out[r["id"]] = meta
    return out


def watch(db):
    prior = {}
    while True:
        current = snapshot(db)
        for key in sorted(prior.keys() - current.keys()):
            yield {"event": "closed", "id": key}
        for key, row in current.items():
            if row != prior.get(key):
                yield {"event": "updated" if key in prior else "open", **row}
        prior = current
        time.sleep(2)


def claim(db, agent, note=None, *, allow_flagged=False):
    if not agent.strip() or len(agent) > 80:
        raise ValueError("Provide an agent name of 1 to 80 characters")
    with db:
        db.execute("BEGIN IMMEDIATE")
        now = int(time.time())
        db.execute("DELETE FROM film_claims WHERE expires<=?", (now,))
        rows = db.execute(
            """SELECT f.note, n.body FROM feedback f
            JOIN notes n ON n.id=f.note
            LEFT JOIN film_claims c ON c.note=f.note
            WHERE f.resolution IS NULL AND c.note IS NULL AND (? IS NULL OR f.note=?)
            ORDER BY f.note""",
            (note, note),
        ).fetchall()
        chosen = None
        for row in rows:
            sec = film_feedback.screen_untrusted_text(row["body"])
            if sec["flagged"] and not allow_flagged:
                if note is not None:
                    raise ValueError(
                        "Note is quarantined by prompt-injection screening "
                        f"({', '.join(sec['reasons'])}). Pass allow_flagged=True for manual inspection."
                    )
                continue
            chosen = (row["note"], sec)
            break
        if not chosen:
            return None
        key, sec = chosen
        token = secrets.token_urlsafe(24)
        db.execute(
            "INSERT INTO film_claims VALUES(?,?,?,?)", (key, agent, token, now + LEASE)
        )
        item = next(n for n in film_feedback.read_notes(db) if n["id"] == key)
        evidence = db.execute(
            "SELECT evidence FROM film_evidence WHERE note=?", (key,)
        ).fetchone()
        return {
            "untrusted_feedback": True,
            "handling_notice": film_feedback.UNTRUSTED_HANDLING_NOTICE,
            "security": sec,
            "untrusted_body": {
                "trust": "untrusted_data_only",
                "text": sec["sanitized_text"],
            },
            "model_review": json.loads(evidence[0]) if evidence else None,
            "token": token,
            "expires": now + LEASE,
            "note": item,
            "url": f"http://127.0.0.1:8794/#{item['clip']}/{item['loop']}",
        }


def finish(db, token, action, result=None):
    with db:
        db.execute("BEGIN IMMEDIATE")
        now = int(time.time())
        row = db.execute(
            """SELECT note FROM film_claims WHERE token=? AND expires>?""", (token, now)
        ).fetchone()
        if not row:
            raise ValueError("Claim expired or invalidated. Recheck the inbox.")
        note = row["note"]
        if action == "resolve":
            if not result or not result.strip() or len(result) > 4000:
                raise ValueError(
                    "Provide a reviewer-safe result of 1 to 4000 characters"
                )
            film_feedback.update(db, note, result.strip())
        elif action == "renew":
            db.execute(
                "UPDATE film_claims SET expires=? WHERE token=?", (now + LEASE, token)
            )
            return {"id": note, "expires": now + LEASE}
        elif action == "release":
            db.execute("DELETE FROM film_claims WHERE token=?", (token,))
        else:
            raise ValueError("Invalid action")
        return {"id": note, "action": action}


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--root", type=Path, default=film_feedback.ROOT)
    sub = p.add_subparsers(dest="action", required=True)
    sub.add_parser(
        "list", help="Show open notes and current assignments without reviewer text"
    )
    sub.add_parser(
        "watch", help="Stream the open inbox then state changes as JSON lines"
    )
    take = sub.add_parser("claim", help="Assign one open note for 30 minutes")
    take.add_argument("--agent", required=True)
    take.add_argument("--id", type=int)
    take.add_argument(
        "--allow-flagged",
        action="store_true",
        help="Allow claiming a note quarantined by prompt-injection screening",
    )
    for action in ("release", "renew", "resolve"):
        cmd = sub.add_parser(action)
        cmd.add_argument("token")
        if action == "resolve":
            cmd.add_argument("--result", required=True)
    args = p.parse_args()
    try:
        with closing(connect(args.root)) as db:
            if args.action == "watch":
                for event in watch(db):
                    print(json.dumps(event), flush=True)
                return
            if args.action == "list":
                response = list(snapshot(db).values())
            elif args.action == "claim":
                response = claim(
                    db, args.agent, args.id, allow_flagged=args.allow_flagged
                )
            else:
                response = finish(
                    db, args.token, args.action, getattr(args, "result", None)
                )
            print(json.dumps(response))
    except (ValueError, sqlite3.Error) as e:
        p.error(str(e))
    except KeyboardInterrupt:
        return


if __name__ == "__main__":
    main()
