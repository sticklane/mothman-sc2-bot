"""Local, offline health page for the evaluator."""

import json
from datetime import datetime
from html import escape
from pathlib import Path

from games import document, logged, overview, verdict
from loop import read
from progress import progress
from result_pages import result_page
from roach_review import panel as roach_panel
from rust_panel import panel as rust_panel
from scorecard import gallery, ladder, new_references, order_panel, scorecard

NAMES = {
    "macro": "Economy under pressure",
    "histogram": "Army control and raiding",
    "target": "Tactical drills",
    "drill": "Combat practice",
    "attack": "Early attacks",
    "defense": "Defending early attacks",
    "external": "Games against other bots",
    "screen": "First matchups",
    "confirm": "Follow-up matchups",
}

QUESTIONS = {
    "macro": "Can each race keep building when its expansion is blocked, Zerglings rush in or siege tanks arrive?",
    "histogram": "Does the army arrive together and pull back when a fight turns? How many enemy workers does it kill before 10 minutes?",
    "target": "Which attacks, defenses and movement drills can the new bot now pass?",
    "drill": "Where does the bot lose fights or miss a defensive play?",
    "attack": "Which aggressive openings catch opponents off guard?",
    "defense": "Which enemy openings break our defenses?",
    "external": "How do both versions fare against the same opponents?",
    "screen": "Does the new version score better on the same maps and matchups?",
    "confirm": "Does the gain hold up against a separate set of opponents?",
}


def scenario(name):
    return (
        name.split("-", 3)[-1].replace("-", " ")
        if name.startswith("sc2-")
        else name.replace("-", " ")
    )


def examples(meta):
    lane = meta["lane"]
    job = Path(meta["path"])
    if lane in ("target", "drill"):
        catalog = read(job / "baseline/catalog.json")
        descriptions = {
            r["id"]: r["description"].removeprefix("Real SC2: ")
            for r in catalog["scenarios"]
        }
        for arm, label in [("candidate", "Tested version"), ("baseline", "Reference")]:
            stream = job / arm / "stream/scenarios.jsonl"
            if not stream.exists():
                continue
            completed = [
                json.loads(line)
                for line in stream.read_text().splitlines(keepends=True)
                if line.endswith("\n")
            ]
            if completed:
                last = completed[-1]
                sid = last["scenario_id"]
                return [
                    f"Last drill · {label} · {descriptions.get(sid, scenario(sid))}"
                ]
        ids = read(job / "baseline/manifest.json")["scenario_ids"]
        return [descriptions.get(i, scenario(i)) for i in ids[:2]]
    if lane == "screen" and not (job / "fixtures.json").exists():
        job = Path(meta["plan"])
        fixtures = job / "screen.json"
    else:
        fixtures = job / "fixtures.json"
    if fixtures.exists():
        matches = read(fixtures)["matches"]
        finished = logged(job, matches)
        if finished:
            results = []
            limit = document(job / "baseline/summary.json").get("max_game_time")
            for (arm, i), row in list(finished.items())[-2:]:
                label = "Tested bot" if arm == "candidate" else "Reference"
                m = matches[i - 1]
                results.append(
                    f"{label} · {m['bot']} vs {m['opponent']} on {m['map']} · {verdict(row, limit)}"
                )
            return results
        return [
            f"Scheduled · {m['bot']} vs {m['opponent']} on {m['map']}"
            for m in matches[:2]
        ]
    return []


def outcome(lane, data):
    if lane == "macro":
        changes = []
        for key, label in [("regressions", "New failures"), ("recoveries", "Fixed")]:
            if data[key]:
                changes.append(
                    label
                    + " in "
                    + ", ".join(f"{race} {scenario(name)}" for race, name in data[key])
                )
        if changes:
            return ". ".join(changes)
        if data["candidate_failed"]:
            return "Both versions failed the same economy checks."
        return "Both versions passed every economy check."
    if lane == "histogram":
        metrics = [
            (
                "axis_A_engage_retreat_recall",
                "neg_slope_breakoff_latency_sec",
                "Time to pull back",
                " s",
            ),
            (
                "axis_B_staging_cohesion",
                "first_contact_cohesion_10t_pct",
                "Army cohesion at first contact",
                "%",
            ),
            (
                "axis_C_multiprong_rotation",
                "enemy_workers_killed_pre10m",
                "Enemy workers killed before 10 min",
                "",
            ),
        ]
        lines = []
        for axis, key, label, unit in metrics:
            values = [
                data[arm].get(axis, {}).get(key) or {}
                for arm in ("baseline", "candidate")
            ]
            if all(v.get("n") and v.get("mean") is not None for v in values):
                a, b = (v["mean"] for v in values)
                lines.append(f"{label} {a:g}{unit} → {b:g}{unit}")
        return (
            "Average " + "\n".join(lines)
            if lines
            else "No comparable simulation averages."
        )
    if isinstance(data, list):
        valid = [r for r in data if r.get("delta") is not None]
        lines = []
        for sign, label in [(-1, "Worse"), (1, "Better")]:
            changed = sorted(
                (r for r in valid if sign * r["delta"] > 0),
                key=lambda r: -abs(r["delta"]),
            )
            if changed:
                row = changed[0]
                lines.append(
                    f"{label} in {len(changed)} · {scenario(row['id'])} ({row['baseline_result']} → {row['result']})"
                )
        shared = [
            scenario(r["id"])
            for r in valid
            if r["result"] == r["baseline_result"] == "loss"
        ]
        if shared:
            lines.append(
                f"Both lost {shared[0]}"
                + (f" and {len(shared) - 1} more" if len(shared) > 1 else "")
            )
        if valid and not lines:
            lines.append("Same outcomes in comparable drills")
        excluded = [r for r in data if r.get("delta") is None]
        if excluded:
            reason = (
                " because the arena positions differed"
                if all(
                    r.get("comparison")
                    in ("scenario arena_cx differs", "scenario arena_cy differs")
                    for r in excluded
                )
                else ""
            )
            lines.append(f"{len(excluded)} drills could not be compared" + reason)
        return "\n".join(lines) or "No drill results."
    if not data["valid"]:
        return "No comparable games."
    text = (
        f"Better in {data.get('gained', 0)} matchups, worse in {data.get('lost', 0)}."
    )
    if data["valid"] != data["expected"] or data.get("faults"):
        text += " Incomplete comparison."
    return text


def recent(root):
    log = root / "events.jsonl"
    if not log.exists():
        return
    with log.open("rb") as stream:
        stream.seek(max(0, log.stat().st_size - 131072))
        for line in reversed(stream.readlines()):
            try:
                event = json.loads(line)
                if event["event"] in ("completed", "failed") and event["lane"] in NAMES:
                    yield event
            except (ValueError, KeyError, TypeError):
                continue


def history(root, revision):
    rows = []
    current = False
    for event in recent(root):
        try:
            path = Path(event["path"])
            rel = escape(str(path.relative_to(root)))
            stamp = (
                datetime.fromisoformat(event["time"])
                .astimezone()
                .strftime("%b %d, %H:%M")
            )
            lane = event["lane"]
            version = event["revision"]
            failed = event["event"] == "failed"
            if failed:
                result = "Run failed. No verdict on the bot."
                file = "worker.log"
            else:
                page, result = result_page(path, lane, NAMES[lane], outcome)
                file = page.name
                current |= version == revision
            review = (
                f' · <a href="{rel}/review/index.html">Review games</a>'
                if (path / "review/index.html").exists()
                else ""
            )
            rows.append(
                f'<tr><td>{stamp}<br><code>{escape(version[:8])}</code></td><td><a href="{rel}/{file}">{NAMES[lane]}</a>{review}</td><td>{escape(result)}</td></tr>'
            )
        except (OSError, ValueError, KeyError, TypeError, AttributeError):
            continue
        if len(rows) == 12:
            break
    if not rows:
        return "<p>Waiting for the first comparison to finish.</p>"
    note = (
        ""
        if current
        else "<p>No completed comparison for the latest edit in this history.</p>"
    )
    return (
        note
        + "<section><table><thead><tr><th>Finished locally</th><th>Test</th><th>Reference → tested version</th></tr></thead><tbody>"
        + "".join(rows)
        + "</tbody></table></section>"
    )


def diagram(state):
    panels = []
    for pool, title in [("sc2", "StarCraft II"), ("cpu", "Simulation")]:
        meta = state["active"].get(pool)
        if not meta:
            reason = (
                "Waiting for the next test"
                if state["status"] == "running"
                else state["status"].title()
            )
            if pool == "sc2" and state.get("sc2_blocker"):
                reason = "Arena unavailable"
            panels.append(f"<article><small>{title}</small><h2>{reason}</h2></article>")
            continue
        lane = meta["lane"]
        if lane == "rust":
            continue  # The Rust panel tracks each matched profile.
        try:
            items = examples(meta)
        except (
            OSError,
            ValueError,
            KeyError,
            TypeError,
            IndexError,
            ZeroDivisionError,
        ):
            items = []
        sample = (
            "<ul>" + "".join(f"<li>{escape(item)}</li>" for item in items) + "</ul>"
            if items
            else ""
        )
        lines = []
        for row in progress(meta):
            total = row["total"]
            width = min(100, 100 * row["done"] / total) if total else 0
            version = "Reference" if row["arm"] == "baseline" else "Tested version"
            count = f"{row['done']} / {total} · " if total else ""
            lines.append(f"""<div class="pair"><span>{version}</span><strong>{count}{escape(row["state"].replace("Running episodes", "Simulating fights"))}</strong></div>
            <div class="track"><div style="width:{width:.2f}%"></div></div>""")
        version = meta["revision"]
        age = "Latest edit" if version == state.get("revision") else "Earlier edit"
        panels.append(f"""<article class="active"><small>{title} · <span data-start="{meta["start"]}"></span></small>
        <h2>{NAMES[lane]}</h2><p>{QUESTIONS[lane]}</p>{sample}<div class="note">{age} · {escape(version[:8])}</div>{"".join(lines)}</article>""")
    return '<div class="panels">' + "".join(panels) + "</div>"


def render(state, lanes, root, filename="index.html"):
    plan = state.get("rust_practice")
    rust = state.get("rust_only", bool(plan))
    active = {v["lane"]: v for v in state["active"].values()}

    def link(path, label):
        rel = path.relative_to(root)
        return f'<a href="{escape(str(rel))}">{escape(label)}</a>'

    rows = []
    for pool, group in ({} if rust else lanes).items():
        for lane in group:
            job = state["jobs"].get(lane, {})
            label = "waiting"
            if pool == "sc2" and state.get("sc2_blocker"):
                label = "blocked"
            if lane == "confirm" and label == "waiting":
                label = "queued" if state.get("confirmations") else "held back"
            if job.get("failures"):
                label = "retry pending"
            if lane in active:
                label = "running"
            if (
                label == "waiting"
                and job.get("latest")
                and job.get("revision") == state.get("revision")
            ):
                label = (
                    "up to date"
                    if pool == "cpu" or lane in ("screen", "target")
                    else "queued"
                )
            if state["status"] != "running" and lane not in active:
                label = "on hold"
            evidence = []
            if lane == "confirm":
                for panel in state.get("confirmations", []):
                    revision = escape(panel["revision"][:8])
                    played = int(panel["played"])
                    total = int(panel["total"])
                    evidence.append(f"<code>{revision}</code> · {played} / {total} pairs")
            if lane in active:
                evidence.append(
                    link(Path(active[lane]["path"]) / "worker.log", "Live log")
                )
            if job.get("failures"):
                evidence.append(link(Path(job["last"]) / "worker.log", "Fault log"))
            if job.get("latest"):
                out = Path(job["latest"])
                path = out / "comparison.json"
                text = (
                    "Latest result"
                    if job.get("revision") == state.get("revision")
                    else "Earlier result"
                )
                if path.is_file():
                    try:
                        page, _ = result_page(out, lane, NAMES[lane], outcome)
                        evidence.append(link(page, text))
                    except (OSError, ValueError, KeyError, TypeError, AttributeError):
                        evidence.append("Comparison unavailable")
                if (out / "review/index.html").exists():
                    evidence.append(link(out / "review/index.html", "Review"))
                if (out / "report_error.json").exists():
                    evidence.append("Game review failed")
            rows.append(
                f"<tr><td>{NAMES[lane]}</td><td>{label}</td><td>{' &nbsp; '.join(evidence) or 'No result'}</td></tr>"
            )
    alerts = "".join(
        f'<p class="warn">{escape(str(x))}</p>'
        for x in (
            state.get("intake_error"),
            (
                "Finishing the active pair before shutdown or host handoff."
                if state["status"] == "draining"
                else state.get("sc2_blocker")
            ),
            "Disk reserve reached" if state.get("disk_blocked") else "",
        )
        if x
    )
    page = """<!doctype html><html lang=en><meta charset=utf-8><meta name=viewport content="width=device-width,initial-scale=1">
<title>Mothman • Local evaluation</title><style>
*{box-sizing:border-box}
html{scroll-padding-top:4.5rem}
body{max-width:1200px;margin:24px auto 80px;padding:0 clamp(12px,4vw,40px);background:#0d151b;color:#e0eceb;font:16px/1.5 system-ui;overflow-wrap:anywhere}
h1{font-size:clamp(30px,4vw,48px);line-height:1.15;letter-spacing:-.045em;margin:12px 0}
h2{font-size:clamp(21px,3vw,24px);margin:28px 0 10px;line-height:1.25}h3{margin:22px 0 8px}
small,th{letter-spacing:.08em;text-transform:uppercase;font-size:12px;color:#91b3bc}
p{margin:8px 0 14px;color:#b7caca}a,b{color:#71dec0}a{text-underline-offset:3px}code{color:#a2bcc5}
ul{padding-left:1.1em;color:#d1dfdf}
.warn{color:#ffcb83;padding:14px;background:#34291e;border-left:3px solid #ffcb83}
.mast,nav,.filters,.pair,.game header,.updates{display:flex;flex-wrap:wrap;gap:8px;align-items:center}
.mast,.pair,.game header{justify-content:space-between}
nav{gap:4px 18px;margin:12px 0 18px}
nav a{display:flex;align-items:center;text-decoration:none;font-weight:600;min-height:40px}
nav a:hover{text-decoration:underline}
:focus-visible{outline:3px solid #edc071;outline-offset:3px}
table{border-collapse:collapse;width:100%;text-align:left}
td,th{padding:13px 8px;border-bottom:1px solid #2b434c;vertical-align:top}
td{white-space:pre-line}td:first-child{min-width:8em}
time,.legend,.note,.updates,output{color:#a8c1cf}.legend,.note,.updates,output{font-size:14px}.note{margin:4px 0}
.updates{position:sticky;top:0;z-index:5;padding:6px 0;background:#0d151b;border-bottom:1px solid #28414e}
.updates span{flex:1}.updates button{padding:6px 12px}
.panels,.cards,.stages,.sides,.clips{display:grid;gap:12px;grid-template-columns:minmax(0,1fr)}
.panels,.sides{grid-template-columns:repeat(2,minmax(0,1fr))}
.panels{margin:20px 0;gap:14px}
article{display:flex;flex-direction:column;padding:20px 24px;border:1px solid #385059;border-radius:12px;background:#17242a}
article h2{margin-top:8px}article p{margin:0 0 10px}.active .note{margin-top:auto;padding-top:10px}
.active{border-color:#71dec0}.active small{color:#71dec0}
.track{height:8px;background:#344952;border-radius:6px;overflow:hidden}.track div{height:100%;background:#71dec0}
.pair{margin:8px 0 4px;gap:2px 12px}
.stages{grid-template-columns:repeat(5,minmax(0,1fr));gap:10px}
.stages>div{border-top:5px solid #405563;padding:10px 4px;color:#9ab3c3;font-size:14px}
.stages strong{font-size:16px;color:#edf6f7}.stages .ok{border-color:#64d9b6;color:#64d9b6}.stages .now{border-color:#94caff;color:#94caff}
.series,.edits{padding:20px 24px;background:#14212a;border-radius:14px;margin:18px 0;border:1px solid #28414e}
.series h2,.edits h2{margin:4px 0 14px}.series li,.edits li{margin-bottom:6px}
.meter{display:grid;grid-template-columns:100px minmax(0,1fr) 68px;align-items:center;gap:10px;margin:8px 0;font-size:14px}
.meter>div{display:flex;gap:4px}.meter i{flex:1;height:20px;border-radius:4px;background:#edc071}
.meter .Win{background:#62d6b3}.meter .Loss{background:#f28f85}.meter .Draw{background:#91bcf9}.meter .Pending{background:#425867}
.game{background:#0d171e;padding:16px 20px;border-left:4px solid #698194;border-radius:8px}
.game header{font-size:18px}.game b{color:#b7cad2;font-size:15px}
.game.loss{border-color:#f28f85}.loss b{color:#f28f85}.game.win{border-color:#62d6b3}.win b{color:#62d6b3}
.game.excluded{border-color:#edc071}.excluded b{color:#edc071}
.sides{gap:24px;margin-top:14px}.sides p{font-size:15px;margin:4px 0}.sides a{font-size:14px;margin-left:6px}
summary,button{cursor:pointer;color:#86e6ca}button{border:1px solid #466371;border-radius:24px;background:transparent;font:inherit;font-size:14px;padding:7px 14px;min-height:40px}
button:hover{border-color:#84e5c8}button[aria-pressed=true]{color:#0b2522;background:#84e5c8}
.filters{margin:18px 0 10px}output{display:block;margin-bottom:12px}
[hidden]{display:none!important}details{margin:14px 0}summary{padding:10px 0}
.clips{grid-template-columns:repeat(auto-fit,minmax(min(310px,100%),1fr))}
.clips article{padding:14px;min-width:0}.clips video{width:100%;max-width:100%;aspect-ratio:16/9;object-fit:contain;background:#0a111b}
.clips p{font-size:14px}.clips a{margin-top:auto}
.window{display:grid;gap:4px;border-top:1px solid #28414e;padding-top:10px;margin:8px 0;color:#a8c1cf;font-size:13px}
.window a{margin:0;font-size:15px}.focus{padding:15px 20px;margin:12px 0;background:#142a2d;border-left:4px solid #71dec0}
.focus small,.focus strong{color:#91eace}.focus ul{padding:0;list-style:none;margin:4px 0}.focus li+li{margin-top:8px}
@media(max-width:760px){
 body{margin-top:14px}
 .stages{grid-template-columns:repeat(2,minmax(0,1fr));gap:6px}
 .stages>div{padding:6px 0}.stages strong{font-size:14px}
 .panels,.sides{grid-template-columns:minmax(0,1fr);gap:12px}
 .series,.edits,.game,article,.focus{padding:14px}
 .game header{font-size:16px}.legend{font-size:13px}
 .meter{grid-template-columns:1fr auto;gap:4px}.meter>div{grid-row:2;grid-column:1/-1;gap:2px}
 .meter i{height:12px}.sides>div+div{border-top:1px solid #28414e;padding-top:8px}
 nav{gap:0 14px}button,nav a,summary{min-height:44px}
 .series .filters{display:grid;grid-template-columns:repeat(2,minmax(0,1fr))}
 .filters button{padding:7px}
 .responsive,.responsive tbody{display:block}
 .responsive thead{position:absolute;clip-path:inset(50%);width:1px;height:1px;overflow:hidden}
 .responsive tbody tr{display:block;padding:8px 0;border-bottom:1px solid #385059}
 .responsive tbody :is(td,th){display:grid;grid-template-columns:minmax(0,1fr) minmax(0,1.8fr);gap:12px;border:0;padding:5px 0;font-size:15px}
 .responsive tbody th{letter-spacing:normal;text-transform:none;color:#e0eceb}
 .responsive [data-label]::before{content:attr(data-label);color:#91b3bc;font-size:13px;font-weight:500}
 .responsive td:first-child,.responsive th{font-weight:700}
}
@media(max-width:420px){nav a{font-size:14px}.updates{gap:4px;font-size:13px}.updates button{padding:6px 10px}}
@media(max-height:480px){.updates{position:static}}
</style>"""
    flow = stages = games = ""
    if not rust:
        try:
            flow = diagram(state)
        except Exception as error:  # noqa: BLE001 - preserve the status table
            flow = "<p>Progress unavailable · " + escape(str(error)) + "</p>"
        try:
            stages, games = overview(state, root, recent(root))
        except Exception as error:  # noqa: BLE001 - retain the live monitor
            stages = ""
            games = (
                f'<p class="warn">Match summaries unavailable · {escape(str(error))}</p>'
            )
    decisions = (
        '<a href="play/decisions/index.html">Compare decisions</a>'
        if (root / "play/decisions/index.html").is_file()
        else ""
    )
    opening_review = ""
    reviews = root.glob("opening-review-????-??-??.html")
    latest = max((p for p in reviews if p.is_file()), default=None)
    if latest:
        opening_review = f'<a href="{escape(latest.name)}">Opening review</a>'
    release_status = ""
    release_path = root / "release/status.json"
    if not rust and release_path.is_file():
        try:
            note = read(release_path)
            release_status = f'<p><b>AI Arena</b> · {escape(note["message"])} · {escape(note["at"])}</p>'
        except (OSError, TypeError, ValueError, KeyError):
            release_status = '<p class="warn">AI Arena release status unavailable</p>'
    if rust:
        source = plan["source"][:12] if plan else "No plan loaded"
        title = f"Rust practice · {escape(source)}"
        ratings = (
            '<a href="rating-trends.html">AI Arena ratings</a>'
            if (root / "rating-trends.html").is_file()
            else ""
        )
        nav = f'<nav><a href="#rust-practice">Rust practice</a>{ratings}{decisions}{opening_review}<a href="play/index.html">Replay library</a></nav>'
        content = rust_panel(state, root)
    else:
        title = f'Local test · {escape(state.get("revision", "pending")[:8])}'
        nav = f'<nav><a href="#live">Running now</a><a href="#games">Games</a>{decisions}{opening_review}<a href="#clips">Clips</a><a href="#ratings">Ratings</a><a href="#changes">Bot changes</a><a href="#history">Results over time</a><a href="play/index.html">Replay library</a><a href="#schedule">Schedule</a></nav>'
        content = f"""<div id="live">{flow}</div>
{scorecard(root, state.get("revision", ""), NAMES)}
<div id="ratings">{ladder(root)}</div>
{gallery(root)}
{order_panel(root)}
{new_references(root)}
{roach_panel(root, state.get("revision", ""))}
{games}
<h2 id="history">Results over time</h2>
<p>Each row compares a tested edit with the reference bot <code>{escape(state.get("baseline", "pending")[:8])}</code>. Simulation results describe behavior. Game results come from StarCraft II.</p>
{history(root, state.get("revision"))}
<h2 id="schedule">Test schedule</h2>
<p>A better score across a complete first set of matchups unlocks follow-up games.</p>
<section><table><thead><tr><th>Test</th><th>Status</th><th>Details</th></tr></thead>
<tbody>{"".join(rows)}</tbody></table></section>
"""
    page += f"""<div class="mast"><small>Mothman / {title}</small>
<div><b id="mode">{escape(state["status"].upper())}</b> &nbsp; <time>{escape(state["heartbeat"])}</time></div></div>
<h1>Road to 1,700</h1>
{nav}
{alerts}
{release_status}
{stages}
<div class="updates"><span id="update-message">Auto-refresh every 10s</span>
<button type="button" id="to-top" hidden>Top</button>
<button type="button" id="refresh">Refresh</button></div>
{content}
<details><summary>Download scheduler data</summary><a download href="status.json">Status (JSON)</a> &nbsp; <a download href="events.jsonl">Events (JSONL)</a></details>
"""
    page += """<script>
for (const link of document.querySelectorAll('nav a[href^="#"]')) {
  const target = document.getElementById(link.hash.slice(1));
  if (!target?.textContent.trim()) link.hidden = true;
}
// Keep a table's own headings next to its values on narrow screens.
for (const table of document.querySelectorAll('table')) {
  const titles = Array.from(table.tHead?.rows[0]?.cells || [], cell => cell.textContent.trim());
  if (!titles.length) continue;
  for (const cell of table.querySelectorAll('tbody tr > :is(td,th)')) {
    cell.dataset.label = titles[cell.cellIndex] || '';
    const value = document.createElement('div');
    value.append(...cell.childNodes);
    cell.append(value);
  }
  table.classList.add('responsive');
}
const pairButton = document.getElementById('play-pair');
if (pairButton) pairButton.onclick = () => {
  for (const clip of document.querySelectorAll('#decisions video')) {
    clip.currentTime = 0;
    clip.play().catch(() => { pairButton.textContent = 'Use the video controls to play each clip'; });
  }
};
for (const group of document.querySelectorAll('.series')) {
  const buttons = group.querySelectorAll('button[data-filter]');
  if (!buttons.length) continue;
  const cards = group.querySelectorAll('.game');
  const empty = group.querySelector('.empty');
  const count = document.createElement('output');
  buttons[0].parentElement.after(count);
  function filterBy(button) {
    for (const other of buttons) other.setAttribute('aria-pressed', String(other === button));
    const filter = button.dataset.filter;
    let visible = 0;
    for (const card of cards) {
      card.hidden = filter !== 'all' && !card.classList.contains(filter);
      if (!card.hidden) visible++;
    }
    count.textContent = 'Showing ' + visible + ' of ' + cards.length + ' games';
    if (empty) empty.hidden = visible > 0;
  }
  for (const button of buttons) button.onclick = () => filterBy(button);
  filterBy(group.querySelector('[data-filter][aria-pressed="true"]') || buttons[0]);
}
const time = document.querySelector('.mast time');
const stamp = new Date(time.textContent);
if (Number.isFinite(stamp.getTime())) time.textContent = 'Updated ' + stamp.toLocaleTimeString();
const updateMessage = document.getElementById('update-message');
const toTop = document.getElementById('to-top');
const refresh = document.getElementById('refresh');
refresh.onclick = () => location.reload();
toTop.onclick = () => window.scrollTo(0, 0);
function canRefresh() {
  return !document.hidden && window.scrollY === 0 &&
    !document.querySelector('details[open],button[data-filter][aria-pressed="true"]:not([data-filter="all"]),:focus-visible') &&
    !document.getSelection()?.toString() &&
    !Array.from(document.querySelectorAll('video')).some(v => !v.paused || v.currentTime > 0 && !v.ended);
}
function showUpdates() {
  const atTop = window.scrollY === 0;
  if (toTop.hidden !== atTop) toTop.hidden = atTop;
  const label = canRefresh() ? 'Auto-refresh every 10s' : 'Auto-refresh paused';
  if (updateMessage.textContent !== label) updateMessage.textContent = label;
}
function tick() {
  const mode = document.getElementById('mode');
  if (Date.now() - stamp > 90000 && mode.textContent !== 'STALE HEARTBEAT') mode.textContent = 'STALE HEARTBEAT';
  for (const node of document.querySelectorAll('[data-start]')) {
    const seconds = Math.max(0, Math.floor(Date.now() / 1000 - Number(node.dataset.start)));
    node.textContent = Math.floor(seconds / 60) + 'm ' + seconds % 60 + 's';
  }
  showUpdates();
}
tick();
window.addEventListener('scroll', showUpdates, {passive: true});
setInterval(tick, 1000);
setInterval(() => { if (canRefresh()) location.reload(); }, 10000);
</script></html>"""
    tmp = root / f"{filename}.tmp"
    tmp.write_text(page)
    tmp.replace(root / filename)
