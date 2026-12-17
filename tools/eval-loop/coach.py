"""Index each replay once and match local decisions with professional examples."""

import hashlib
import os
from concurrent.futures import ProcessPoolExecutor

from play_review import TRACKER_VERSION, encode, profile, references, save, standard_start
from replay_archive import OUTPUT, connect, load
from situations import describe, encounters, grade, index_pro, shade_peers, shade_raids, shade_signature

MODEL = 7
INDEX = {}
SHADES = {}


def professional(out):
    refs = references(out)
    records = []
    shades = {}
    for r in refs:
        g = load(out, r["key"])
        scenes = describe(g, encounters(g), r["side"])
        records.append((r, scenes))
        for raid in shade_raids(g, r["side"]):
            shades.setdefault(shade_signature(r["match"], raid), []).append((r, raid))
    return refs, index_pro(records), shades


def analyze(task):
    key, out = task
    try:
        g = load(out, key)
        pockets = encounters(g)
        sides = [i for i, n in enumerate(g["names"], 1) if "mothman" in n.lower()] or [
            1,
            2,
        ]
        profiles = []
        all_scenes = {}
        for i in sides:
            r = (
                profile(g, i)
                if len(g["bases"]) == 2
                else {
                    "match": "Custom",
                    "side": i,
                    "opening": "Scenario",
                    "map": g["map"],
                    "name": g["names"][i - 1],
                    "opp": g["names"][2 - i],
                    "end": g["end"],
                }
            )
            scenes = describe(g, pockets, i)
            standard = bool(
                g["speed"] == 4
                and "MicroDummy" not in g["names"]
                and len(g["bases"]) == 2
                and g["build"] >= 38215
                and standard_start(g)
            )
            if standard:
                for a in scenes:
                    grade(INDEX, r["match"], a, "pro" + key)
            if "shades" in g:
                r["shade_raids"] = shade_raids(g, i)
                if standard:
                    for raid in r["shade_raids"]:
                        raid["peers"] = shade_peers(SHADES, r["match"], g["build"], raid, "pro" + key)
            gaps = [a for a in scenes if a.get("gap", 0) > 0]
            r.update(
                standard=standard,
                result={1: "Win", 2: "Loss", 3: "Draw"}.get(
                    g["result"][i - 1], "Unknown"
                ),
                n=len(scenes),
                paired=sum("peers" in a for a in scenes),
                graded=sum("gap" in a for a in scenes),
                flags=len(gaps),
            )
            profiles.append(r)
            all_scenes[i] = scenes
            r["cases"] = [
                [a["t"], a["area"], a["threat"], a["w"], a["gap"], a["metric"]]
                for a in sorted(gaps, key=lambda a: -a["gap"])
            ]
        save(
            out / (key + ".review.js"),
            f"storeReview({encode(key)},{encode([profiles, all_scenes])})",
        )
        return key, encode(profiles), ""
    except Exception as exc:  # noqa: BLE001 - show individual failures in the coverage report
        return key, "[]", f"{type(exc).__name__} {exc}"


def run(out, workers=6):
    global INDEX, SHADES
    db = connect(out)
    db.execute(
        "create table if not exists review(sha text primary key, profiles text,error text,model integer)"
    )
    refs, INDEX, SHADES = professional(out)
    model = MODEL + int(hashlib.sha256(encode([TRACKER_VERSION, refs]).encode()).hexdigest()[:12], 16)
    todo = [
        (sha, out)
        for (sha,) in db.execute(
            "select sha from games left join review using(sha) where status!='error' and (model is null or model!=?)",
            (model,),
        )
    ]
    print(len(todo), "reviews pending", flush=True)
    if todo:
        import multiprocessing

        with ProcessPoolExecutor(
            max_workers=workers, mp_context=multiprocessing.get_context("fork")
        ) as pool:
            for i, row in enumerate(pool.map(analyze, todo, chunksize=8)):
                db.execute(
                    "insert or replace into review values (?,?,?,?)", (*row, model)
                )
                if i % 100 == 0:
                    db.commit()
                if i % 2000 == 0:
                    print(i, flush=True)
        db.commit()
    print(
        db.execute("select count(*),sum(error!='') from review").fetchone(), flush=True
    )
    db.close()


if __name__ == "__main__":
    os.nice(10)
    run(OUTPUT)
