"""Create a local, replay-backed review from existing arena outputs."""

import argparse
import html
import json
import shutil
import subprocess
from pathlib import Path

from clips import cues
from loop import HOME, compare, digest, read, sha
from play_review import parse, warp_arrivals
from pro import compare_replay
from situations import shade_raids
from tactics import summarize


def esc(x):
    return html.escape(str(x), quote=True)


def clock(t):
    m, s = divmod(int(t / 22.4), 60)
    return f"{m}:{s:02}"


def write(path, value):
    path.write_text(json.dumps(value, indent=2, ensure_ascii=False) + "\n")


def table(headers, rows):
    return (
        '<div class="scroll"><table><thead><tr>'
        + "".join(f"<th>{esc(h)}</th>" for h in headers)
        + "</tr></thead><tbody>"
        + "".join(
            "<tr>" + "".join(f"<td>{esc(c)}</td>" for c in row) + "</tr>"
            for row in rows
        )
        + "</tbody></table></div>"
    )


def archive(folder, out, drills):
    library = []
    manifest = folder / "phase_a_media_manifest.json"
    if not manifest.exists():
        return library
    choices = [
        (
            v["slug"],
            v["our_bot"] + " vs " + v["opp_bot"] + " · match " + str(v["match_id"]),
        )
        for v in read(manifest)["key_moments"]
    ][:1]
    choices += [
        ("w27_drill_" + r["id"], "Earlier drill · " + r["id"])
        for r in drills
        if r["id"].startswith("sc2-econ-")
    ]
    for slug, label in choices:
        if Path(slug).name != slug:
            continue
        src = folder / "ios_mp4_cache" / (slug + ".mp4")
        if not src.exists():
            continue
        meta = read_probe(src)
        if not meta:
            continue
        dst = out / (sha(src)[:20] + ".mp4")
        shutil.copyfile(src, dst)
        poster = src.with_suffix(".jpg")
        if poster.exists():
            shutil.copyfile(poster, dst.with_suffix(".jpg"))
        library.append(
            {
                "label": label,
                "video": dst.name,
                "poster": dst.with_suffix(".jpg").name if poster.exists() else "",
                "source": slug,
                "sha256": sha(src),
            }
        )
        if len(library) >= 3:
            break
    return library


def read_probe(path):
    run = subprocess.run(
        [
            "ffprobe",
            "-v",
            "error",
            "-select_streams",
            "v:0",
            "-show_entries",
            "stream=codec_name,width,height",
            "-of",
            "json",
            str(path),
        ],
        check=False,
        capture_output=True,
        text=True,
    )
    return not run.returncode and json.loads(run.stdout).get("streams")


def warp_reviews(pairs, docs):
    """Read every scored Protoss fixture, regardless of the video limit."""
    for pair in pairs:
        if pair["race"] != "Protoss":
            continue
        for label, doc in zip(("Baseline", "Candidate"), docs):
            row = next(
                r for r in doc["matches"]
                if (r["bot1"], r["bot2"], r["map"], r["random_seed"]) == tuple(pair["fixture"])
            )
            review = {"fixture": pair["fixture"], "arm": label, "result": row["outcome"]}
            try:
                path = Path(row["replay_path"])
                review["sha256"] = sha(path)
                game = parse(path)
                review["arrivals"] = list(warp_arrivals(game, 1))
                review["shade_raids"] = shade_raids(game, 1)
            except Exception as exc:  # One damaged replay must not hide the other arm.
                review["error"] = str(exc)
            yield review


def shade_table(reviews):
    rows = []
    for item in reviews:
        bot, opp, mp, seed = item["fixture"]
        for r in item.get("shade_raids", []):
            site = "main" if r["main"] else "expansion"
            x, y = r["at"]
            ends = f'{r["ended_near"]} / {r["shades"] - r["unresolved"]}'
            if r["unresolved"]:
                ends += f' ({r["unresolved"]} unresolved)'
            rows.append((f"{bot} vs {opp} · {mp} · {seed}", item["arm"], item["result"],
                         clock(r["start"]), f"{site} ({x}, {y})",
                         f'{r["started_near"]} / {r["shades"]}', ends,
                         f'{r["window"]/22.4:.1f}s', r["worker_kills"], r["adept_losses"]))
    if not rows:
        return ""
    return (
        "<section><h2>Adept raids</h2>"
        "<p>Shades cast together within 16 tiles of an enemy base count as one group. "
        "The end point shows where each shade disappeared. A cancelled shade can also "
        "end near the base. We count nearby workers killed by Adepts and Adepts "
        "lost to the opponent within 16 tiles over the next ten seconds, stopping "
        "at the next cast there or game end.</p>"
        + table(["Fixture", "Arm", "Result", "Cast", "Base", "Started within 12 tiles / total",
                 "Ended within 12 tiles / known",
                 "Window", "Workers killed", "Adepts lost"], rows)
        + "</section>"
    )


def warp_table(reviews):
    if not reviews:
        return ""
    rows = []
    for item in reviews:
        bot, opp, mp, seed = item["fixture"]
        label = f"{bot} vs {opp} · {mp} · {seed}"
        if "error" in item:
            rows.append((label, item["arm"], "Unavailable", "", "", "", "", item["error"]))
            continue
        arrivals = item["arrivals"]
        home = [a for a in arrivals if a["near_nexus"]]
        slow = [a for a in home if a["duration"] == "slow"]
        fast = sum(a["duration"] == "fast" for a in home)
        outer = [a for a in arrivals if a.get("two_base_expansion")]
        quick = sum(a["duration"] == "fast" for a in outer)
        expansion = f"{quick} / {len(outer)}" if outer else "No attempts"
        if any("two_base_expansion" not in a for a in arrivals):
            expansion = "Not scored"
        switches = [a["prism_switch_loop"] for a in arrivals if a.get("prism_switch_loop") is not None]
        interrupted = f"{len(switches)} (first at {clock(min(switches))})" if switches else "0"
        if any("prism_switch_loop" not in a for a in arrivals):
            interrupted = "Not scored"
        first = min((t for a in slow for t in a["nearby_worker_losses"]), default=None)
        rows.append((label, item["arm"], item["result"], f"{len(slow)} / {len(slow)+fast}"
                     if fast or slow else "No standard arrivals",
                     expansion,
                     sum(a["duration"] == "unfinished" for a in arrivals),
                     interrupted, clock(first) if first is not None else "None"))
    return (
        "<section><h2>Protoss reinforcements</h2>"
        "<p>Within 22 tiles of a completed Nexus, compare 256-loop arrivals with all "
        "81 or 256-loop arrivals. With the main and one expansion complete, the next column "
        "counts fast warps out of all attempts within 14 tiles of the expansion and over "
        "22 from the main. We require 256 loops of replay after the order. "
        "Unfinished attempts count anywhere. We flag units that disappear one loop after "
        "a friendly Prism switches to transport, excluding enemy kills. Timing alone cannot "
        "identify the power source or tell us whether the Prism needed to escape. The last column "
        "shows the first worker death within 14 tiles during a slow arrival. "
        "The replay cannot establish whether faster delivery would have saved it.</p>"
        + table(["Fixture", "Arm", "Result", "Slow / standard", "Expansion fast / attempts",
                 "Unfinished", "After Prism switch", "First nearby loss"], rows)
        + "</section>"
    )


def build(args):
    out = args.out
    out.mkdir(parents=True, exist_ok=True)
    docs = [read(args.baseline), read(args.candidate)]
    report = compare(*docs, read(args.plan) if args.plan else None)
    report["sources"] = {
        k: sha(v) for k, v in vars(args).items() if isinstance(v, Path) and v.is_file()
    }
    report["runs"] = [d["run_id"] for d in docs]
    pairs = sorted(report["pairs"], key=lambda r: r["delta"])
    if args.opponent:
        pairs = [p for p in pairs if p["fixture"][1] == args.opponent]
    report["warp_reviews"] = list(warp_reviews(pairs, docs))
    report["reviews"] = []
    for p in pairs[: args.limit]:
        _bot, _opp, _mp, _seed = p["fixture"]
        review = {"pair": p, "arms": []}
        for name, doc in zip(["Baseline", "Candidate"], docs):
            r = next(
                r
                for r in doc["matches"]
                if (r["bot1"], r["bot2"], r["map"], r["random_seed"]) == p["fixture"]
            )
            path = Path(r["replay_path"])
            arm = {
                "label": name,
                "outcome": r["outcome"],
                "file": str(path),
                "metrics": [],
                "cues": [],
                "errors": [],
            }
            if path.is_file():
                arm["sha256"] = sha(path)
                for field, fn in [
                    ("metrics", lambda path=path: compare_replay(path, args.reference)),
                    ("cues", lambda path=path: cues(path)),
                ]:
                    try:
                        arm[field] = fn()
                    except Exception as e:  # noqa: BLE001 - preserve other replay diagnostics
                        arm["errors"].append(field + " unavailable: " + str(e))
                for cue in arm["cues"]:
                    cue["asset"] = (
                        digest(
                            [
                                arm["sha256"],
                                cue["kind"],
                                cue["start_loop"],
                                cue["end_loop"],
                                cue["x"],
                                cue["y"],
                                "mp4-v1",
                            ]
                        )[:24]
                        + ".mp4"
                    )
            else:
                arm["errors"].append("Replay unavailable")
            review["arms"].append(arm)
        report["reviews"].append(review)
    report["drill_source"] = args.drills.name if args.drills else None
    report["drills"] = (
        summarize(args.drills, args.drill_baseline) if args.drills else []
    )
    report["library"] = (
        archive(args.library, out, report["drills"]) if args.library else []
    )
    write(out / "report.json", report)
    render(report, out)


def render(data, out):
    s = (
        '<meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Mothman · Match review</title><style>'
        + (HOME / "style.css").read_text()
        + "</style><main>"
    )
    s += (
        "<header>MOTHMAN &nbsp; / &nbsp; LOCAL EVALUATION <b>DIAGNOSTIC</b></header><h1>Match review</h1><p>"
        + esc(" → ".join(data["runs"]))
        + "</p>"
    )
    s += (
        '<div class="stats">'
        + "".join(
            f"<div><strong>{v}</strong>{k}</div>"
            for k, v in [
                ("valid pairs", str(data["valid"]) + " / " + str(data["expected"])),
                ("better results", data["gained"]),
                ("worse results", data["lost"]),
                ("excluded", len(data["missing_or_invalid"])),
            ]
        )
        + "</div>"
    )
    s += "<p>Each pair uses the same bot slot, opponent, map, requested seed, starting positions and observed race. The replay lobby can use a different seed. Missing artifact hashes in older summaries limit attribution. The screen excludes self-play.</p>"
    s += (
        "<details><summary>Excluded fixtures and faults</summary>"
        + table(
            ["Fixture", "Reason"],
            [(" · ".join(map(str, k)), why) for k, why in data["missing_or_invalid"]],
        )
        + table(
            ["Fixture", "Arm", "Raw result"],
            [(" · ".join(map(str, k)), arm, val) for k, arm, val in data["faults"]],
        )
        + "</details>"
    )
    s += warp_table(data.get("warp_reviews", []))
    s += shade_table(data.get("warp_reviews", []))
    for rev in data["reviews"]:
        bot, opp, mp, seed = rev["pair"]["fixture"]
        s += f'<section><small>REPLAY REVIEW</small><h2>{esc(bot)} vs {esc(opp)}</h2><p>{esc(mp)} · seed {seed}</p><div class="grid">'
        for arm in rev["arms"]:
            s += f"<article><h3>{esc(arm['label'])} · {esc(arm['outcome'])}</h3>"
            if arm.get("sha256"):
                s += f'<a href="{esc(Path(arm["file"]).resolve().as_uri())}">Open replay</a>'
            for cue in arm["cues"]:
                s += f"<p><b>{clock(cue['focus_loop'])}</b> &nbsp; {esc(cue['description'])}</p>"
                if (out / cue["asset"]).is_file():
                    s += f'<video controls preload="metadata" src="{cue["asset"]}"></video>'
                else:
                    s += f"<small>CLIP CUE · LOOPS {cue['start_loop']} TO {cue['end_loop']}</small>"
            s += (
                "".join("<p>" + esc(err) + "</p>" for err in arm["errors"])
                + "</article>"
            )
        s += "</div><h3>How the games developed</h3>"
        lookup = [
            {(r["matchup"], r["minute"], r["metric"]): r for r in arm["metrics"]}
            for arm in rev["arms"]
        ]
        rows = []
        for k in sorted(lookup[0].keys() | lookup[1].keys()):
            r = lookup[0].get(k) or lookup[1][k]
            rows.append(
                [
                    k[0],
                    str(k[1]) + ":00",
                    k[2].replace("_", " "),
                    *(v.get(k, {}).get("value", "Unavailable") for v in lookup),
                    r["median"],
                    f"{r['p25']} to {r['p75']}",
                    r["n"],
                ]
            )
        shared = sorted(
            k for k in lookup[0].keys() & lookup[1].keys() if k[2] == "workers"
        )
        if shared:
            k = shared[-1]
            before, after = (v[k]["value"] for v in lookup)
            s += f"<p>At {k[1]}:00, the candidate had <b>{after} active workers</b> against {before} in the baseline. Review worker deaths, production gaps and interrupted mining before attributing the change to a particular fight.</p>"
        s += table(
            [
                "Matchup",
                "Time",
                "Measure",
                "Baseline",
                "Candidate",
                "Human median",
                "Middle 50%",
                "Sides",
            ],
            rows,
        )
        s += "<p>The human reference includes matching player sides still playing at each checkpoint. Army value uses minerals plus gas. The quartiles describe variation across games and strategies. They do not establish an optimal target or player rank.</p></section>"
    if data["drills"]:
        s += "<section><small>INDEPENDENT EVIDENCE</small><h2>Tactical drills</h2><p>These results come from a separate drill run. A similar situation can guide investigation without reproducing the match.</p>"
        s += (
            table(
                ["Scenario", "Race", "Result", "Baseline", "Observation"],
                [
                    (
                        r["id"],
                        r["race"],
                        r["result"],
                        r["baseline_result"] or "Unpaired",
                        r["diagnostic"],
                    )
                    for r in data["drills"]
                ],
            )
            + "</section>"
        )
    if data["library"]:
        s += '<section><small>ARCHIVE</small><h2>Previous game footage</h2><p>These earlier recordings illustrate the scenarios. They come from different runs than the paired matches and drill scores above.</p><div class="grid">'
        for m in data["library"]:
            s += f'<article><video controls playsinline preload="none" poster="{m["poster"]}" src="{m["video"]}"></video><p>{esc(m["label"])}</p></article>'
        s += "</div></section>"
    s += '<footer><a download href="report.json">Download results, sources and clip coordinates (JSON)</a></footer></main>'
    (out / "index.html").write_text("<!doctype html>" + s)


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    for k in ("baseline", "candidate", "reference", "out"):
        p.add_argument(k, type=Path)
    for k in ("library", "drills", "drill-baseline", "plan"):
        p.add_argument("--" + k, type=Path)
    p.add_argument("--opponent")
    p.add_argument("--limit", type=int, default=2)
    build(p.parse_args())
