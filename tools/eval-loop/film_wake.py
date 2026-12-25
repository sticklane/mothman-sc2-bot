"""Opt in to running one trusted local executable with a film room note ID."""

import argparse
import os
import signal
import sqlite3
import subprocess
import time
from contextlib import closing, suppress
from pathlib import Path

import film_agent
import film_feedback

MAX_PER_HOUR = 4
TIMEOUT = 900


def install(db):
    # Keep attempts through restarts, including those interrupted before launch.
    # Reset eligibility only when the note changes state, never on lease expiry.
    with db:
        db.execute("""CREATE TABLE IF NOT EXISTS film_wakes(
            note INTEGER UNIQUE, started INTEGER NOT NULL)""")
        db.execute("""CREATE TRIGGER IF NOT EXISTS reset_film_wake
          AFTER UPDATE OF resolution ON feedback BEGIN
            UPDATE film_wakes SET note=NULL WHERE note=NEW.note;
          END""")


def reserve(db):
    """Mark at most one open, unclaimed note before starting a worker."""
    with db:
        db.execute("BEGIN IMMEDIATE")
        now = int(time.time())
        db.execute(
            "DELETE FROM film_wakes WHERE note IS NULL AND started<=?", (now - 3600,)
        )
        if (
            db.execute(
                "SELECT count(*) FROM film_wakes WHERE started>?", (now - 3600,)
            ).fetchone()[0]
            >= MAX_PER_HOUR
        ):
            return None
        row = db.execute(
            """SELECT f.note FROM feedback f
            LEFT JOIN film_wakes w ON w.note=f.note
            LEFT JOIN film_claims c ON c.note=f.note AND c.expires>?
            WHERE f.resolution IS NULL AND w.note IS NULL AND c.note IS NULL
                AND f.note>0 ORDER BY f.note LIMIT 1""",
            (now,),
        ).fetchone()
        if not row:
            return None
        db.execute("INSERT INTO film_wakes VALUES (?,?)", (row[0], now))
        return row[0]


def trusted_worker(path):
    if not path.is_absolute():
        raise ValueError("Worker path must be absolute")
    path = path.resolve(strict=True)
    info = path.stat()
    if (
        not path.is_file()
        or not os.access(path, os.X_OK)
        or info.st_uid not in {0, os.getuid()}
        or info.st_mode & 0o022
    ):
        raise ValueError(
            "Use a trusted executable owned by you or root without group or world write access"
        )
    return path


def launch(worker, note):
    # stdin, environment and output must not carry credentials, reviewer text or
    # a claim token into a prompt or the user service journal. The worker must
    # claim this exact local ID itself and stop if another reviewer got there.
    with subprocess.Popen(
        [str(worker), str(note)],
        env={
            "PATH": "/usr/local/bin:/usr/bin:/bin",
            "OMP_NUM_THREADS": "1",
            "OPENBLAS_NUM_THREADS": "1",
        },
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
    ) as child:
        try:
            return child.wait(timeout=TIMEOUT)
        except subprocess.TimeoutExpired:
            with suppress(ProcessLookupError):
                os.killpg(child.pid, signal.SIGKILL)
            return 124


def run_once(db, worker):
    worker = trusted_worker(worker)
    note = reserve(db)
    if note is None:
        return 0
    code = launch(worker, note)
    print(f"Film review {note}, worker exit {code}", flush=True)
    return code


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument(
        "--worker",
        required=True,
        type=Path,
        help="Absolute path to the foreground worker, invoked with one numeric ID",
    )
    p.add_argument("--root", type=Path, default=film_feedback.ROOT)
    p.add_argument(
        "--once", action="store_true", help="Start at most one eligible review and exit"
    )
    args = p.parse_args()
    try:
        with closing(film_agent.connect(args.root)) as db:
            install(db)
            while True:
                code = run_once(db, args.worker)
                if args.once:
                    return code
                time.sleep(5)
    except (ValueError, OSError, sqlite3.Error) as error:
        p.error(str(error))
    except KeyboardInterrupt:
        return 130


if __name__ == "__main__":
    raise SystemExit(main())
