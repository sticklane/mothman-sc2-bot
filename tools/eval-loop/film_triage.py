#!/usr/bin/python3 -B
"""Attach a local next-order comparison to a film comment. Never resolve it."""

import argparse
import gzip
import hashlib
import json
import os
import re
import sys
import tempfile
from collections import defaultdict
from contextlib import closing
from pathlib import Path

import film_agent
import film_feedback
import requests
from choice_contacts import decode
from clips import _streams
from order_sequence import ACTIONS, LABELS, WINDOW, decisions
from pair_events import extract
from play_review import save
from sequence_advisor import examples, partitions, predict

MODEL = film_feedback.ROOT.parent / "pro-advisor/film-orders.json"


def prepare(model, corpus, destination):
    raw = model.read_bytes()
    bundle = json.loads(raw)
    if (
        tuple(bundle["labels"]) != LABELS
        or tuple(bundle["actions"]) != ACTIONS
        or bundle["window"] != WINDOW
    ):
        raise ValueError("incompatible order model")
    with gzip.open(corpus) as stream:
        train, _ = partitions(json.load(stream))
    support = defaultdict(set)
    for context, _, _, digest, _ in examples(train):
        support[context].add(digest)
    packet = {
        "model": hashlib.sha256(raw).hexdigest(),
        "networks": bundle["models"]["timing"],
        "support": [[k, len(v)] for k, v in sorted(support.items())],
    }
    destination.parent.mkdir(parents=True, exist_ok=True)
    save(destination, json.dumps(packet, allow_nan=False))


def score(game, tick, packet):
    support = {tuple(k): n for k, n in packet["support"]}
    rows = [
        r
        for r in examples([game])
        if abs(tick - r[-1]) <= 2 * WINDOW and support.get(r[0])
    ]
    rows = sorted(rows, key=lambda r: abs(r[-1] - tick))[:3]
    if not rows:
        return []
    networks = packet["networks"]
    predictions = (sum(predict(m, rows) for m in networks) / len(networks)).tolist()
    return [
        {
            "tick": loop,
            "context": context,
            "support_games": support[context],
            "observed": label,
            "predicted": LABELS[p.index(max(p))],
            "model_probability": round(max(p), 4),
        }
        for (context, _, label, _, loop), p in zip(rows, predictions, strict=True)
    ]


def analyze(note, packet, raw):
    context = note["context"]
    if not raw or hashlib.sha256(raw).hexdigest() != context["sha"]:
        raise ValueError("recording digest changed")
    side = context.get("player_slot")
    if (
        side is None
        and context.get("collection") not in ("Ladder", "Local match")
        and not context.get("match_id")
    ):
        side = 1
    if side not in (1, 2):
        raise ValueError("missing player perspective")
    with tempfile.TemporaryDirectory() as tmp:
        f = Path(tmp) / "clip.SC2Replay"
        f.write_bytes(raw)
        with _streams(f) as (archive, header, proto):
            tracker = list(
                proto.decode_replay_tracker_events(
                    archive.read_file("replay.tracker.events")
                )
            )
            commands = decode(
                tracker,
                proto.decode_replay_game_events(
                    archive.read_file("replay.game.events")
                ),
                header["m_version"]["m_baseBuild"],
            )
    if commands is None:
        raise ValueError("unsupported protocol")
    matchup = context["race"][0] + "v" + context["enemy"][0]
    game = decisions(
        extract(tracker, ()), commands, side, matchup, header["m_elapsedGameLoops"]
    )
    game["digest"] = context["sha"]
    return {
        "model": packet["model"],
        "scope": "same replay and player, within 32 loops, any front",
        "window": WINDOW,
        "decisions": score(game, note["loop"], packet),
    }


def local_media(key):
    if not re.fullmatch("[a-f0-9]{24}", key):
        raise ValueError("invalid clip")
    with requests.Session() as session:
        session.trust_env = False
        r = session.get(
            f"http://127.0.0.1:8794/media/{key}.SC2Replay",
            timeout=20,
            allow_redirects=False,
        )
        r.raise_for_status()
        return r.content


def triage(root, note_id, packet):
    with closing(film_agent.connect(root)) as db:
        claim = film_agent.claim(db, "local-order-model", note_id)
        if not claim:
            return
        try:
            note = claim["note"]
            evidence = analyze(note, packet, local_media(note["clip"]))
            with db:
                db.execute("BEGIN IMMEDIATE")
                # The withdrawal/reopen trigger invalidates any in-flight token.
                db.execute(
                    """INSERT OR REPLACE INTO film_evidence(note,evidence)
                           SELECT note,? FROM film_claims WHERE token=? AND expires>unixepoch()""",
                    (json.dumps(evidence, allow_nan=False), claim["token"]),
                )
                db.execute("DELETE FROM film_claims WHERE token=?", (claim["token"],))
        except Exception:
            with db:
                db.execute("DELETE FROM film_claims WHERE token=?", (claim["token"],))
            raise


if __name__ == "__main__":
    os.umask(0o077)
    sys.path.append(str(Path.home() / "sc2-local-arena/pylibs"))
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("id", nargs="?", type=int)
    p.add_argument("--root", type=Path, default=film_feedback.ROOT)
    p.add_argument("--model", type=Path, default=MODEL)
    p.add_argument("--prepare", nargs=2, type=Path, metavar=("MODEL_JSON", "CORPUS_GZ"))
    args = p.parse_args()
    if args.prepare and args.id is None:
        prepare(*args.prepare, args.model)
    elif args.id and not args.prepare:
        triage(args.root, args.id, json.loads(args.model.read_bytes()))
    else:
        p.error("specify a local note ID or --prepare")
