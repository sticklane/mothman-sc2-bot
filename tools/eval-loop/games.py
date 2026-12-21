"""Read paired matches from the local arena. Keep unverified games out of the score."""

import hashlib
import json
import re
from collections import Counter
from functools import lru_cache
from html import escape
from pathlib import Path

from clips import WORKERS, _decode, _main_clash
from ladder_worker import reviewed_pairs
from loop import read
from progress import LADDER, RUN_LINE, SNAPSHOTS
from trial_games import TRIAL_LANES, trial_lanes

ARMS = ("baseline", "candidate")
RESULTS = {"Player1Win": "Win", "Player2Win": "Loss", "Tie": "Draw"}
BASES = {
    "Nexus",
    "CommandCenter",
    "OrbitalCommand",
    "PlanetaryFortress",
    "Hatchery",
    "Lair",
    "Hive",
}
LINE = re.compile(
    r"\[(\d+)/\d+\] (.+?)\(\w+\) vs (.+?)\([^)]*\) on (.+?) -> \w+ \(([^)]+)\) \| (\d+) loops"
)


def unit_label(unit):
    return re.sub(
        r"(?<=[a-z])(?=[A-Z])", " ", unit.removesuffix("MP").replace("Burrowed", "")
    )


def clock(loops):
    minutes, seconds = divmod(int(loops / 22.4), 60)
    return f"{minutes}:{seconds:02}"


def document(path):
    try:
        data = read(path)
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


@lru_cache(maxsize=256)
def highlights(path, player, size, modified):
    """Cache only the facts, keyed by the replay file version."""
    _, total, events = _decode(path)
    workers = [e for e in events if e.unit in WORKERS]
    ours = [e for e in workers if e.owner == player]
    enemy = len(workers) - len(ours)
    moments = []
    first = next((e for e in events if e.unit in BASES), None)
    if first:
        whose = "Mothman" if first.owner == player else "The opponent"
        moments.append(
            (
                first.loop,
                f"{whose} lost {'an' if first.unit.startswith('O') else 'a'} {first.unit.replace('CommandCenter', 'Command Center').replace('OrbitalCommand', 'Orbital Command').replace('PlanetaryFortress', 'Planetary Fortress')} at {clock(first.loop)}.",
            )
        )
    early = sum(e.loop < 6720 for e in ours)
    if early:
        moments.append(
            (
                ours[0].loop,
                f"Mothman lost {early} early worker{'s' if early != 1 else ''}, the first at {clock(ours[0].loop)}.",
            )
        )
    clash = _main_clash(events, total)
    if clash:

        def losses(side):
            units = Counter(e.unit for e in clash if (e.owner == player) == side)
            return (
                ", ".join(
                    f"{count} × {unit_label(unit)}"
                    for unit, count in units.most_common(2)
                )
                or "none"
            )

        moments.append(
            (
                clash[0].loop,
                f"Clash at {clock(clash[0].loop)} · Mothman lost {losses(True)}. Opponent losses · {losses(False)}.",
            )
        )
    notes = [text for _, text in sorted(moments)]
    if not notes and events:
        e = events[0]
        notes.append(
            f"The first recorded casualty was {'our' if e.owner == player else 'an enemy'} {e.unit} at {clock(e.loop)}."
        )
    if workers:
        notes.append(f"Worker losses overall · Mothman {len(ours)}, opponent {enemy}.")
    return " ".join(notes), early


@lru_cache(maxsize=256)
def replay_digest(path, size, modified):
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


@lru_cache(maxsize=256)
def decision_summary(path, side, modified):
    """Read the viewer's own data so a link always targets the same perspective."""
    text = path.read_text()
    if not text.startswith("showGame(") or not text.endswith(")"):
        return ""
    key, _, _, views = json.loads(text[9:-1])
    if key != path.stem or side not in (1, 2):
        return ""
    rows = views[side - 1]
    if not rows:
        return ""
    scored = [r for r in rows if r[6].get("gap") is not None]
    worse = [r for r in scored if r[6]["gap"] > 0]
    # Prefer a decision under concurrent pressure. Never rank unlike metrics by size.
    choices = worse or scored or rows
    row = max(choices, key=lambda r: (any(r[4]["parallel"]), r[4]["role"] != "economy"))
    tick, _, _, seq, context, outcome, score, _ = row
    url = f"play/decisions/index.html#{key}:{side}:{int(seq)}"
    label = f"{len(scored)} of {len(rows)} windows scored · {len(worse)} worse than the pro median"
    note = "Other contact in the prior 30s" if any(context["parallel"]) else ""
    role = context["role"]
    if scored:
        if role == "economy":
            metric, value = "workers produced", outcome["workers"]
        elif role == "field":
            metric, value = (
                "net nonworker kills",
                outcome["unit"][1] - outcome["unit"][0],
            )
        elif role == "raid":
            metric, value = "workers killed", outcome["worker"][1]
        else:
            metric, value = "workers lost", outcome["worker"][0]
        detail = f"{metric} {value:g} vs a median of {score['median']:g} in {int(score['n'])} pro games"
        if score.get("crossBuild"):
            detail += " · Different builds, for review only"
    else:
        detail = "Review unscored decisions"
    title = {
        "defend": "Defense",
        "field": "Field combat",
        "raid": "Raid",
        "economy": "Economy",
    }.get(role, "Contact")
    return f'<div class="window"><span>{label}</span><a href="{url}">{clock(tick)} · {title} · {detail}</a>{note}</div>'


def decision_link(root, key, side):
    folder = root / "play/decisions"
    if not (folder / "index.html").is_file():
        return ""
    path = folder / (key + ".js")
    try:
        return decision_summary(path, side, path.stat().st_mtime_ns)
    except (OSError, ValueError, KeyError, IndexError, TypeError, AttributeError):
        return ""


def evidence(folder, index, root):
    replay = next((folder / "replays").glob(f"{index:03}_*.SC2Replay"), None)
    if not replay:
        return "", None, ""
    link = f'<a href="{escape(str(replay.relative_to(root)))}">Replay</a>'
    try:
        controller = (folder / "logs" / (replay.stem + "_controller.log")).read_text(
            errors="replace"
        )
        player = re.search(r"P1 .* joined game as player_id=([12])", controller)
        if player:
            info = replay.stat()
            key = replay_digest(replay, info.st_size, info.st_mtime_ns)
            if (root / "play" / (key + ".review.js")).exists():
                link += (
                    f' · <a href="play/index.html#{key}:{player[1]}">Compare play</a>'
                )
            link += decision_link(root, key, int(player[1]))
            text, early = highlights(
                replay, int(player[1]), info.st_size, info.st_mtime_ns
            )
            return text, early, link
    except Exception:  # noqa: BLE001 - optional replay decoding must never block a game
        return "Could not read replay events.", None, link
    return "Replay events unavailable.", None, link


def logged(job, fixtures, *, log=None):
    arm = None
    paths = {str(job / a / "arena/runs/ladder"): a for a in ARMS}
    rows = {}
    log = log or job / "worker.log"
    if not log.exists():
        return rows
    for line in log.read_text(errors="replace").splitlines():
        if RUN_LINE in line:
            arm = paths.get(line.split(RUN_LINE, 1)[1].strip())
        elif arm and (match := LINE.match(line)):
            i = int(match[1])
            if 1 <= i <= len(fixtures):
                f = fixtures[i - 1]
                if (f["bot"], f["opponent"], f["map"]) == match.group(2, 3, 4):
                    rows[arm, i] = {"raw_result": match[5], "game_steps": int(match[6])}
    return rows


def verdict(row, limit):
    if not row:
        return "Pending"
    raw = row.get("raw_result")
    if row.get("timed_out"):
        return "Timeout"
    if raw in ("Player1Crash", "Player2Crash"):
        return "Bot crashed" if raw == "Player1Crash" else "Opponent crashed"
    if row.get("exit_code", 0) != 0 or not row.get("game_steps") or raw not in RESULTS:
        return "Run error"
    if limit and row["game_steps"] >= limit:
        return "Time limit"
    if raw == "Tie" and "exit_code" not in row:
        return "Checking draw"
    return row.get("command_issue") or RESULTS[raw]


def fixture(f):
    return (f["bot"], f["opponent"], f["map"], f["random_seed"])


CROSSING = re.compile(
    r"^\[SCBOT_CROSSING\] f=(?P<tick>\d+) decision=allow reason=(?P<why>[a-z-]+) "
    r"hall=(?:\d+|na) lings=(?P<lings>\d+) hp=(?P<hp>\d+\.\d{2}|na) required_hp=(?P<need>\d+\.\d{2}|na) "
    r"walk_s=(?P<walk>\d+\.\d{2}|na) hatch_s=(?P<hatch>\d+\.\d{2}|na) larva=\d+ "
    r"leased=(?P<leased>\d+) attacks=(?P<attacks>\d+)$"
)


def first_pull(lines):
    """Describe only the first recorded allocation, before any later retarget."""
    for line in lines:
        m = CROSSING.fullmatch(line.strip())
        if not m or m["leased"] == "0" or m["why"] == "already-engaged":
            continue
        if m["why"] == "time-to-cross" and "na" in (m["walk"], m["hatch"]):
            continue
        if m["why"] == "health-margin" and "na" in (m["hp"], m["need"]):
            continue
        why = {
            "occupied": "allies were already at the threatened base",
            "worker-contact": "Zerglings were in melee reach of a worker",
            "no-isolated-front": "the bot could not isolate the attack to one base",
            "no-larva": "no Larva was available",
            "unconfirmed-egg": "the bot could not confirm a Zergling hatch time",
            "unknown-health": "the Hatchery health reading was missing",
            "no-miners": "the bot found no miners near the other base",
            "time-to-cross": f"our Zerglings were due in {m['hatch']}s and the estimated walk was {m['walk']}s",
            "health-margin": f"the Hatchery had {m['hp']} HP against an estimated {m['need']} damage during the crossing and one attack cycle",
        }.get(m["why"])
        if not why:
            continue
        sent = (
            f"{m['attacks']} received attack orders on that step."
            if m["attacks"] != "0"
            else "No attack order went out to them on that step."
        )
        return (
            f"At {clock(int(m['tick']))}, the bot assigned {m['leased']} Drones "
            f"against {m['lings']} Zerglings because {why}. {sent}"
        )
    return ""


@lru_cache(maxsize=256)
def pull_log(path, size, modified):
    with path.open(errors="replace") as stream:
        return first_pull(stream)


def pull_summary(folder, row):
    # Match the log to our player and exact game, even when the opponent
    # also runs Mothman. Older archives can lack a log or the new signal.
    if not row.get("replay_path") or not row.get("our_log_path"):
        return ""
    replay = Path(row["replay_path"])
    path = Path(row["our_log_path"])
    if replay.parent != folder / "replays" or path.parent != folder / "logs":
        return ""
    if path.name != f"{replay.stem}_{row.get('bot1')}.log":
        return ""
    try:
        info = path.stat()
        return pull_log(path, info.st_size, info.st_mtime_ns)
    except (OSError, ValueError):
        return ""


def collect(job, root):
    fixtures = document(job / "fixtures.json").get("matches", [])
    rows = logged(job, fixtures)
    docs = {a: document(job / a / "summary.json") for a in ARMS}
    indices = {fixture(f): i for i, f in enumerate(fixtures, 1)}
    for a, doc in docs.items():
        for row in doc.get("matches", []):
            key = tuple(row.get(k) for k in ("bot1", "bot2", "map", "random_seed"))
            if key in indices:
                rows[a, indices[key]] = row
    comparison = reviewed_pairs(job, document(job / "comparison.json"), docs)
    valid = {
        tuple(pair["fixture"]): pair["delta"] for pair in comparison.get("pairs", [])
    }
    invalid = {
        tuple(k): reason for k, reason in comparison.get("missing_or_invalid", [])
    }
    games = []
    for i, f in enumerate(fixtures, 1):
        game = {
            "i": i,
            "match": f,
            "delta": valid.get(fixture(f)),
            "invalid": invalid.get(fixture(f)),
        }
        for a in ARMS:
            row = rows.get((a, i), {})
            limit = docs[a].get("max_game_time", docs["baseline"].get("max_game_time"))
            result = verdict(row, limit)
            folder = job / a / "arena/runs/ladder"
            text, early, link = evidence(folder, i, root) if row else ("", None, "")
            game[a] = {
                "result": result,
                "time": clock(row.get("game_steps") or 0),
                "text": " ".join(filter(None, (pull_summary(folder, row), text))),
                "early": early,
                "link": link,
                "done": bool(row),
            }
        if game["invalid"]:
            left, right = (rows.get((arm, i), {}) for arm in ARMS)
            reasons = []
            if any(
                left.get(k) and right.get(k) and left[k] != right[k]
                for k in ("p1_start_xy", "p2_start_xy")
            ):
                reasons.append("different starting positions")
            races = [
                (r.get("our_telemetry") or {}).get("actual_race_played")
                for r in (left, right)
            ]
            if all(races) and races[0] != races[1]:
                reasons.append(f"Mothman played {races[0]} then {races[1]}")
            for arm in ARMS:
                result = game[arm]["result"]
                if (
                    result not in RESULTS.values()
                    and result != "Pending"
                    and result not in reasons
                ):
                    reasons.append(result)
            if reasons:
                game["invalid"] = " · ".join(reasons)
        games.append(game)
    return games, comparison


def game_card(game):
    f = game["match"]
    b, c = (game[a]["result"] for a in ARMS)
    delta = game["delta"]
    if game["invalid"] or any(x not in (*RESULTS.values(), "Pending") for x in [b, c]):
        tag, label = "excluded", "Excluded"
    elif delta is None:
        tag, label = (
            "pending",
            "Awaiting checks"
            if game["candidate"]["done"]
            else "In progress"
            if game["baseline"]["done"]
            else "Queued",
        )
    elif delta < 0:
        tag, label = "loss", "Worse"
    elif delta > 0:
        tag, label = "win", "Better"
    else:
        tag, label = ("loss", "Lost both") if c == "Loss" else ("same", "Unchanged")
    parts = []
    for a, name in zip(ARMS, ["Reference", "Tested bot"]):
        r = game[a]
        body = escape(r["text"]) if r["done"] else "Waiting for the game to finish."
        time = r["time"] if r["done"] else ""
        parts.append(
            f"<div><small>{name}</small><div><strong>{r['result']}</strong> · {time} {r['link']}</div><p>{body}</p></div>"
        )
    reason = game.get("invalid")
    note = (
        f'<p class="note">Excluded from scoring · {escape(reason)}</p>'
        if reason
        else ""
    )
    outcome = {"Win": "won", "Loss": "lost"}.get(c, "")
    return f"""<div class="game {tag} {outcome}"><header><strong>{game["i"]:02} &nbsp; {escape(f["bot"])} vs {escape(f["opponent"])}</strong><b>{label}</b></header>
    <div class="note">{escape(f["map"])} · {b} → {c}</div><div class="sides">{"".join(parts)}</div>{note}</div>"""


def score(games, comparison):
    verified = [g for g in games if g["delta"] is not None]
    if not comparison:
        return "Results are provisional until both versions finish and the match settings are checked."
    if not verified:
        return "No games passed the comparison checks."

    def record(arm):
        counts = Counter(g[arm]["result"] for g in verified)
        return f"{counts['Win']}W / {counts['Loss']}L / {counts['Draw']}D"

    return f"On {len(verified)} comparable matchups, the reference went {record('baseline')} and the tested bot went {record('candidate')}."


def issues(games):
    lines = []
    losses = [
        g["match"]["opponent"]
        for g in games
        if g["delta"] == 0 and g["candidate"]["result"] == "Loss"
    ]
    if losses:
        lines.append("Both versions lost to " + ", ".join(losses) + ".")
    for sign, word in [(-1, "Slipped against"), (1, "Improved against")]:
        names = [g["match"]["opponent"] for g in games if sign * (g["delta"] or 0) > 0]
        if names:
            lines.append(word + " " + ", ".join(names) + ".")
    different = sum(
        "different starting positions" in (g["invalid"] or "") for g in games
    )
    if different:
        lines.append(
            f"Starting positions differed in {different} matchups. Those scores are excluded."
        )
    early = [g for g in games if g["candidate"]["early"]]
    if early:
        worst = max(early, key=lambda g: g["candidate"]["early"])
        n = worst["candidate"]["early"]
        lines.append(
            f"Against {worst['match']['opponent']}, the tested bot lost {n} worker{'s' if n != 1 else ''} before 5:00."
        )
    for g in games:
        problems = {g[a]["result"] for a in ARMS} - {*RESULTS.values(), "Pending"}
        if problems:
            lines.append(
                g["match"]["opponent"] + " · " + ", ".join(sorted(problems)) + "."
            )
    return "".join(f"<li>{escape(line)}</li>" for line in lines)


def match_set(meta, root):
    job = Path(meta["path"])
    games, comparison = collect(job, root)
    if not games:
        return ""
    bars = []
    for a, label in zip(ARMS, ["Reference", "Tested bot"]):
        done = sum(g[a]["done"] for g in games)
        cells = "".join(
            f'<i class="{g[a]["result"].split()[0]}" title="{escape(g["match"]["opponent"])} · {g[a]["result"]}"></i>'
            for g in games
        )
        bars.append(
            f'<div class="meter"><span>{label}</span><div>{cells}</div><strong>{done} / {len(games)}</strong></div>'
        )
    next_step = ""
    if meta["lane"] == "screen" and comparison:
        unlocked = (
            comparison["valid"] == comparison["expected"]
            and not comparison["faults"]
            and comparison["delta"] > 0
        )
        next_step = (
            "Follow-up games unlocked."
            if unlocked
            else "Follow-up games stayed locked. Every matchup must be valid and the tested bot must score higher overall."
        )
    notes = issues(games)
    cards = "".join(game_card(g) for g in games)
    return f"""<div class="series"><small>Reference vs tested bot</small>
    <h2>{sum(g[a]["done"] for g in games for a in ARMS)} of {2 * len(games)} games finished</h2>
    {"".join(bars)}<div class="legend">Green · Win &nbsp; Coral · Loss &nbsp; Blue · Draw &nbsp; Gold · Interrupted or capped &nbsp; Gray · Pending</div>
    <p>{score(games, comparison)} {next_step}</p>
    {"<h3>What stands out</h3><ul>" + notes + "</ul>" if notes else ""}
    <h3>Game summaries</h3><p class="note">Times use the game clock. Each clash lists up to two of the most common losses per side in a replay highlight. Early worker losses are enemy kills before 5:00. Drone assignments come from the bot log when available. Replay events show what happened afterward.</p>
    <div class="filters"><button aria-pressed="true" data-filter="all">All games</button><button data-filter="won">Tested bot won</button><button data-filter="lost">Tested bot lost</button><button data-filter="loss">Setbacks or both lost</button><button data-filter="win">Improvements</button><button data-filter="excluded">Excluded</button></div>
    <div class="cards">{cards}</div><p class="empty" hidden>No matching games.</p></div>"""


# Only describe a specific implementation when its marker was added in this pair.
FEATURES = [
    (
        "macro/worker-and-expand-governor",
        "(define (construction-walk-expired?",
        "Starting the next base",
        "Can a builder finish a long walk without being recalled? Check the time from scheduling to construction and whether stalled builders retry the same site.",
    ),
    (
        "tactics/squad-micro",
        "(define (melee-pack-at?",
        "Zerglings in the mineral line",
        "Can workers save more Probes by attacking nearby raiders as a group? Check Probe losses and mining income after the six-Zergling runby.",
    ),
    (
        "tactics/mineral-line-defense",
        "(define melee-breach?",
        "Early melee defense",
        "Can wounded workers escape Zerglings or Zealots sooner while healthy workers keep mining? Check worker losses in the incomplete wall and 12 pool drills.",
    ),
    (
        "fairplay/selection-batcher",
        "FP3-MAX-EARLY-5S-GATHER-CMDS",
        "Opening economy",
        "Does limiting repeated mining orders keep workers on their opening mineral patches?",
    ),
    (
        "fairplay/camera-scheduler",
        "(define ACTIVE-COMBAT-GLANCE-ALLOW-LOOPS 52)",
        "Camera movement",
        "Can the bot look away from a fight sooner to check production without losing units?",
    ),
    (
        "tactics/mineral-line-defense",
        "peaceful-mineral-lines?",
        "Worker defense",
        "Can the bot skip extra defense checks at quiet mineral lines and still react to raids?",
    ),
    (
        "tactics/squad-micro",
        "(define OFFSCREEN-SQUAD-CADENCE-FRAMES 20)",
        "Army control",
        "Do more frequent orders help offscreen squads respond to danger?",
    ),
    (
        "bot-runtime",
        "Partition non-tumor structures once per step",
        "Production",
        "Does skipping creep tumors when checking production reduce repeated work?",
    ),
    (
        "macro/worker-and-expand-governor",
        "grounded-ths-memo-sig",
        "Expansions",
        "Does the bot notice when an active base moves or lifts off?",
    ),
    (
        "macro/counter-comp-solver",
        "zerg-air-upg-yield?",
        "Zerg upgrades",
        "When facing air units, should the bot prioritize flyer upgrades over ground upgrades?",
    ),
    (
        "macro/worker-and-expand-governor",
        "live-mining-bases-fp-memo",
        "Economy",
        "Can the bot reuse its count of active mining bases without changing expansion decisions?",
    ),
]


@lru_cache(maxsize=32)
def changes(base, version):
    before, after = SNAPSHOTS / base, SNAPSHOTS / version
    left, right = (document(p / "identity.json") for p in (before, after))
    if not left or not right:
        return [], []
    paths = sorted(
        k
        for k in left.keys() | right.keys()
        if k.startswith(("lib/", "bots/", "builds/", "sim/"))
        and left.get(k) != right.get(k)
    )
    tests = []
    for name, marker, title, question in FEATURES:
        path = "lib/" + name + ".rkt"
        if (
            path in paths
            and (after / path).is_file()
            and marker in (after / path).read_text()
            and (
                not (before / path).exists()
                or marker not in (before / path).read_text()
            )
        ):
            tests.append(f"<li><strong>{title}</strong> · {question}</li>")
    return paths, tests


def edit_notes(meta, state):
    if not meta.get("baseline") or not meta.get("candidate"):
        return ""
    paths, tests = changes(meta["baseline"], meta["candidate"])
    if not paths:
        return ""
    extra = ""
    if state.get("candidate") and state["candidate"] != meta["candidate"]:
        newer, questions = changes(meta["candidate"], state["candidate"])
        if newer:
            names = ", ".join(Path(p).stem.replace("-", " ") for p in newer)
            extra = f"<p><b>Newer edit · {escape(state['revision'][:8])}</b> has separate tests.</p><ul>{''.join(questions)}</ul><details><summary>Other differences from the game build</summary>{escape(names)}</details>"
    return f"""<div class="edits" id="changes"><small>Tested version · {escape(meta["revision"][:8])}</small>
    <h2>What changed in the bot?</h2>
    <p>These edits run together. A match cannot isolate the effect of one edit.</p>
    <ul>{"".join(tests)}</ul>{extra}
    <details><summary>Changed bot files against {escape(meta["baseline"][:8])}</summary><code>{"<br>".join(map(escape, paths))}</code></details></div>"""


def release_progress(active, root):
    """Show work in the parent's SC2 slot without crediting unverified results."""
    if active.get("lane") not in TRIAL_LANES or not active.get("path"):
        return ""
    source = Path(active["path"])
    if source.parent != root / "runs" or not re.fullmatch(
        r"[0-9]+-" + active["lane"], source.name
    ):
        return ""
    release = root / "release"
    folder = release / "trials/runs" / source.name
    trial = document(release / "trial.json")
    job = document(folder / "job.json")
    if (
        trial.get("active") is not True
        or active["lane"] not in trial_lanes(trial)
        or job.get("source") != str(source)
        or job.get("path") != str(folder)
        or any(not trial.get(a) or job.get(a) != trial[a] for a in ARMS)
        or (folder / "comparison.json").exists()
    ):
        return ""
    fixtures = document(folder / "fixtures.json").get("matches")
    if (
        not isinstance(fixtures, list)
        or not fixtures
        or not all(
            isinstance(f, dict) and {"bot", "opponent", "map"} <= f.keys()
            for f in fixtures
        )
    ):
        return ""
    try:
        finished = Counter(
            a for a, _ in logged(folder, fixtures, log=source / "worker.log")
        )
    except OSError:
        return ""
    return (
        '<div class="focus"><strong>Release test in progress</strong>'
        f"<p>Reference games finished {finished['baseline']}/{len(fixtures)} · "
        f"Challenger games finished {finished['candidate']}/{len(fixtures)}</p>"
        "<small>The release total updates after both sets finish and the pairs are checked.</small></div>"
    )


def overview(state, root, events):
    events = list(events)
    active = state.get("active", {}).get("sc2", {})
    matches = []
    for meta in [active, *events]:
        if (
            meta.get("lane") in LADDER
            and meta.get("path")
            and meta["path"] not in [m["path"] for m in matches]
        ):
            matches.append(meta)
            if len(matches) == 3:
                break
    stages = []
    for lane, title in [
        ("macro", "Economy"),
        ("histogram", "Army control"),
        ("target", "Targeted drills"),
        ("screen", "First matchups"),
        ("confirm", "Follow-up"),
    ]:
        job = state["jobs"].get(lane, {})
        tested = job.get("revision") == state.get("revision") and job.get("latest")
        running = any(
            v["lane"] == lane and v["revision"] == state.get("revision")
            for v in state["active"].values()
        )
        status = "Finished" if tested else "Waiting"
        if running:
            status = "Playing" if lane in LADDER else "Running"
        elif job.get("target") == state.get("revision") and job.get("failures"):
            status = "Retry pending"
        elif lane == "confirm":
            status = (
                "Locked"
                if state.get("confirm") != state.get("revision")
                else "Finished"
                if job.get("confirmed") == state.get("revision")
                else "In progress"
            )
        stages.append(
            f'<div class="{"ok" if status == "Finished" else "now" if running else ""}"><strong>{title}</strong><br>{status}</div>'
        )
    top = f'<div class="stages">{"".join(stages)}</div>'
    progress = release_progress(active, root)
    top += progress
    candidate = state.get("candidate")
    seen = {candidate}
    for event in sorted(events, key=lambda e: e.get("start", 0), reverse=True):
        previous = event.get("candidate")
        if not candidate or not previous or previous in seen:
            continue
        seen.add(previous)
        paths, questions = changes(previous, candidate)
        if paths:
            if questions:
                top += (
                    '<div class="focus"><small>New since the previous bot</small><ul>'
                    + "".join(questions)
                    + "</ul></div>"
                )
            break
    primary = matches[0] if matches else state
    notes = edit_notes(primary, state)
    panels = []
    for m in matches:
        body = match_set(m, root)
        if body:
            label = (
                "Parent batch"
                if m == active and progress
                else "Playing"
                if m == active
                else "Last played"
                if not panels
                else "Earlier games"
            )
            stamp = escape(m["revision"][:8])
            panels.append(
                f'<div class="set" id="games"><h2>{label} · {stamp}</h2>{body}</div>'
                if not panels
                else f"<details><summary>{label} · {stamp}</summary>{body}</details>"
            )
    if not notes:
        notes = '<div id="changes"><p>Waiting for the bot files for this comparison.</p></div>'
    if not panels:
        panels.append('<div id="games"><p>Waiting for full games to start.</p></div>')
    return top, notes + "".join(panels)
