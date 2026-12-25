"""One isolated, reproducible pair of simulator or arena runs."""

import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path

from breadth import breadth
from freeze import ARENA, ROOT, index
from loop import HOME, compare, digest, read, require
from trial_games import TRIAL_LANES

ATTACK_BATCH = 3
DEFENSE_BATCH = 3


def save(path, data):
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(data, indent=2, allow_nan=False) + "\n")
    tmp.replace(path)


def invoke(*args):
    print(time.ctime(), *args, flush=True)
    subprocess.run(
        [sys.executable, "-B", str(HOME / args[0]), *map(str, args[1:])], check=True
    )


def available_cpus():
    return (
        len(os.sched_getaffinity(0))
        if hasattr(os, "sched_getaffinity")
        else (os.cpu_count() or 1)
    )


def sim_workers(lane):
    # Leave capacity for the concurrent SC2 lane. Each histogram worker
    # runs one independent episode. Keep the macro simulator unchanged.
    return min(4, max(2, available_cpus() // 8)) if lane == "histogram" else 2


def sim(lane, snap, out, workers):
    from sim_worker import simulate

    text = (snap / "lib/headless-macro-sim.rkt").read_text()
    scripts = re.search(r"\(define CANONICAL-MACRO-SIM-SCRIPTS\s+'\(([^)]+)\)", text)[
        1
    ].split()
    return simulate(
        snap,
        out,
        lane,
        episodes=["all"],
        races=list("PTZ"),
        scripts=scripts,
        workers=workers,
        timeout=900,
    )


def delta(lane, a, b):
    if a["selection"] != b["selection"]:
        raise ValueError("different sim suites")
    if lane == "histogram":
        x, y = a["summary"], b["summary"]
        if (
            sorted(x["episodes"]) != sorted(y["episodes"])
            or x["terrain_profile"] != y["terrain_profile"]
        ):
            raise ValueError("different episode sets or terrain")
        return {
            "episodes": x["episodes_count"],
            "baseline": x["axes"],
            "candidate": y["axes"],
        }

    def failed(r):
        return sorted(
            (t["race"], t["script"]) for t in r["trajectories"] if not t["passed"]
        )

    x, y = map(failed, (a, b))
    return {
        "trajectories": a["trajectories_run"],
        "baseline_failed": len(x),
        "candidate_failed": len(y),
        "regressions": [k for k in y if k not in x],
        "recoveries": [k for k in x if k not in y],
    }


def sims(lane, snaps, out):
    workers = sim_workers(lane)
    results = []
    for name, snap in snaps:
        print(time.ctime(), lane, name, snap, flush=True)
        dest = out / name
        result = sim(lane, snap, dest, workers)
        if lane == "macro":
            result.update(read(dest / result["artifacts"]["raw"]))
        results.append(result)
    save(out / "comparison.json", delta(lane, *results))


def paired_recheck(path, prior, identity, remaining, regular_count, *, shared_only=False, defense=None):
    """Prefer a regression, then an early loss shared by both versions."""
    if not prior or not any(
        k.startswith(("lib/", "builds/", "bots/", "data/", "compiler/"))
        and prior.get(k) != identity.get(k)
        for k in prior.keys() | identity.keys()
    ):
        return None
    # compare() omits missing, invalid and mismatched games. Prefer the
    # largest drop and require the full fixture, including the build, to match.
    from ladder_worker import reviewed_pairs

    if not all(
        (path / arm / "summary.json").is_file() for arm in ("baseline", "candidate")
    ):
        return None
    docs = {arm: read(path / arm / "summary.json") for arm in ("baseline", "candidate")}
    pairs = reviewed_pairs(path, read(path / "comparison.json"), docs).get("pairs", [])
    manifest = read(path / "fixtures.json")
    fixtures = manifest["matches"]

    def key(row):
        return tuple(row[k] for k in ("bot", "opponent", "map", "random_seed"))

    eligible = {key(row): row for row in remaining if row in fixtures}
    if defense:
        fixture = tuple(defense["fixture"])
        row = eligible.get(fixture)
        if not row or not any(tuple(p["fixture"]) == fixture and p["delta"] == 0 for p in pairs):
            return None
        from defense_retests import verified_replays

        if not verified_replays(docs, defense):
            return None
        return {"run": path.name, "match": row, "reason": "worker-loss", "defense": defense}

    for pair in sorted(pairs, key=lambda p: p["delta"]):
        if shared_only or pair["delta"] >= 0:
            break
        row = eligible.get(tuple(pair["fixture"]))
        if row:
            return {"run": path.name, "match": row}

    # A zero delta can hide two losses. Only repeat a regular fixture, so a
    # bonus loss cannot keep taking the slot after every gameplay edit.
    def losses(arm):
        return {
            tuple(m.get(k) for k in ("bot1", "bot2", "map", "random_seed")): m["game_steps"]
            for m in docs[arm].get("matches", [])
            if m.get("raw_result") == "Player2Win"
            and type(m.get("game_steps")) is int
            and m["game_steps"] > 0
        }

    old, new = losses("baseline"), losses("candidate")
    unchanged = {tuple(p["fixture"]) for p in pairs if p["delta"] == 0}
    regular = {key(r) for r in fixtures[:regular_count]}
    shared = unchanged & regular & eligible.keys() & old.keys() & new.keys()
    if shared:
        first = min(shared, key=lambda k: (new[k], k))
        return {"run": path.name, "match": eligible[first], "reason": "shared-loss"}
    return None


def attack_rotation(rows, identity, runs, snapshots):
    """Fit changed openings into the next sweep without dropping other games."""
    profiles = [r["cheese_profile"] for r in rows]
    require(rows and len(rows) % ATTACK_BATCH == 0, "incomplete attack rotation")
    require(len(set(profiles)) == len(rows), "duplicate attack profile")
    missing = set(profiles)
    last = {}
    changed = {}
    number = 0
    latest = None
    for path in sorted(runs.glob("*-attack"), reverse=True):
        if not missing:
            break
        if not all(
            (path / f"{k}.json").is_file() for k in ("job", "fixtures", "comparison")
        ):
            continue
        job = read(path / "job.json")
        number = max(number, job["number"] + 1)
        source = snapshots / job["candidate"] / "identity.json"
        prior = read(source) if source.is_file() else {}
        if latest is None:
            latest = (path, prior)
        # Bonus games must never push a scheduled opening back.
        fixtures = read(path / "fixtures.json")
        matches = fixtures["matches"]
        if fixtures.get("recheck"):
            matches = matches[:ATTACK_BATCH]
        for row in matches:
            profile = row.get("cheese_profile")
            if profile not in missing:
                continue
            missing.remove(profile)
            last[profile] = job["number"]
            key = f"builds/cheese/{profile}.rkt"
            if key in prior and key in identity and prior[key] != identity[key]:
                changed[profile] = path.name

    # Keep the oldest two attempts in each batch. Only pull an edited build
    # forward if it would otherwise have to wait for a later batch.
    pending = sorted(rows, key=lambda r: last.get(r["cheese_profile"], -1))
    ordered = []
    while pending:
        batch = pending[:ATTACK_BATCH]
        del pending[:ATTACK_BATCH]
        if batch[-1]["cheese_profile"] not in changed:
            for i, row in enumerate(pending):
                if row["cheese_profile"] in changed:
                    pending.pop(i)
                    pending.insert(0, batch.pop())
                    batch.insert(0, row)
                    break
        ordered.extend(batch)

    # chunk() uses a persistent job number, even across new candidate plans.
    offset = number * ATTACK_BATCH % len(rows)
    rotation = {"next_batch": number, "changed_since": changed}
    if latest:
        retry = paired_recheck(*latest, identity, ordered[ATTACK_BATCH:], ATTACK_BATCH)
        if retry:
            rotation["recheck"] = retry
    return ordered[-offset:] + ordered[:-offset], rotation


def external_rotation(rows, identity, runs, snapshots, maps, policy, *, batch=None):
    """Keep four regular matches, with up to two diagnostic rematches."""
    from defense_retests import defense_changed, defense_drops

    screens = [
        p
        for p in sorted(runs.glob("*-screen"), reverse=True)
        if all((p / f"{k}.json").is_file() for k in ("job", "fixtures", "comparison"))
    ]
    screen = screens[0] if screens else None
    shared_reviews = set()
    defense_reviews = set()
    defenses = {}
    played = set()
    number = batch if batch is not None else 0
    history = []
    repeated = set()
    for path in sorted(runs.glob("*-external")):
        if not (path / "job.json").is_file():
            continue
        # launch() already saved this worker's job. When restoring a plan,
        # use the assigned batch for both exclusions and dispatch.
        if batch is None:
            number = max(number, read(path / "job.json")["number"] + 1)
        if (path / "fixtures.json").is_file():
            manifest = read(path / "fixtures.json")
            repeated.add(manifest.get("recheck"))
            shared_reviews.add(manifest.get("shared_loss"))
            defense_reviews.add(manifest.get("defense_recheck"))
            played.update(digest(r) for r in manifest["matches"][4:])
            if (path / "comparison.json").is_file():
                history.append(path)
                evidence = manifest.get("defense_evidence")
                if (
                    isinstance(evidence, dict)
                    and "original_run" not in evidence
                    and evidence.get("run") == manifest.get("defense_recheck")
                ):
                    defenses[path.name] = evidence

    def matchup(row):
        return row["bot"], row["opponent"], row.get("cheese_profile", "")

    pool = {matchup(r) for r in rows}
    scheduled = {matchup(r) for r in chunk(rows, number)}

    def review(path, regular_only=False, shared_only=False, defense=None):
        used = shared_reviews if shared_only else repeated
        if defense:
            used = defense_reviews
        if path is None or path.name in used:
            return None
        fixtures = read(path / "fixtures.json")["matches"]
        follow_up = defense and "original_run" in defense
        if follow_up:
            # Defense reviews are always the last bonus in ladder_manifest.
            fixtures = fixtures[4:][-1:]
        elif regular_only:
            # A failed bonus match must never queue itself again.
            fixtures = fixtures[:4]
        eligible = [
            r
            for r in fixtures
            if (not shared_only or (r.get("cohort") == "core" and digest(r) not in played))
            and (not defense or follow_up or digest(r) not in played)
            and matchup(r) in pool
            and matchup(r) not in scheduled
            and r["map"] in maps
            and r["map"] not in policy["confirmation_maps"]
            and r["opponent"] not in policy["confirmation_opponents"]
            and r["map"] not in policy.get("map_replacements", {}).get(r["opponent"], {})
        ]
        if not eligible:
            return None
        source = snapshots / read(path / "job.json")["candidate"] / "identity.json"
        if source.is_file():
            prior = read(source)
            if follow_up and not defense_changed(prior, identity):
                return None
            return paired_recheck(
                path, prior, identity, eligible, len(fixtures),
                shared_only=shared_only, defense=defense
            )
        return None

    retry = review(screen)
    if not retry or retry.get("reason") == "shared-loss":
        for path in history:
            if not any(p["delta"] < 0 for p in read(path / "comparison.json").get("pairs", [])):
                continue
            drop = review(path, regular_only=True)
            if drop and not drop.get("reason"):
                retry = drop
                break
    # An older screen can already have spent its regression slot before
    # the next version is ready. Keep its shared loss eligible for one block.
    rotation = {}
    if retry:
        rotation["recheck"] = retry
        played.add(digest(retry["match"]))
        scheduled.add(matchup(retry["match"]))
        if retry.get("reason") == "shared-loss":
            shared_reviews.add(retry["run"])
    for source in reversed(screens[:2]):
        shared = review(source, shared_only=True)
        if shared:
            rotation["shared_loss"] = shared
            break
    # Alternate the second diagnostic with the shared loss. Keep the
    # regular sweep and the first regression slot intact.
    if number % 2 == 0 or "shared_loss" not in rotation:
        for drop in defense_drops(runs.parent, defenses):
            path = runs / drop["run"]
            if not all((path / (k + ".json")).is_file() for k in ("job", "fixtures", "comparison")):
                continue
            rematch = review(path, regular_only=path.name.endswith("-external"), defense=drop)
            if rematch:
                rotation.pop("shared_loss", None)
                rotation["defense_recheck"] = rematch
                break
    return dict(rotation, next_batch=number) if rotation else {}


def make_plan(base, candidate, out, n, *, external_batch=None):
    from loop import plan

    a, b = [read(p / "identity.json") for p in [base, candidate]]
    paths = sorted(
        k
        for k in a.keys() | b.keys()
        if a.get(k) != b.get(k) and not k.endswith(".zip")
    )
    docs = plan(
        candidate,
        ARENA,
        paths,
        n,
        read(HOME / "policy.json"),
        read(HOME / "incidents.json"),
    )
    out.mkdir(parents=True, exist_ok=True)
    breadth(candidate, out)
    (out / "drills.json").replace(out / "shards.json")
    for k, v in docs.items():
        save(out / (k + ".json"), v)
    for lane in ["screen", "confirm", "attack", "defense", "external"]:
        path = out / (lane + ".json")
        rows = read(path)["matches"]
        for r in rows:
            r["p1_mode"] = "source"
        doc = {"matches": rows}
        if lane == "attack":
            doc["matches"], doc["rotation"] = attack_rotation(
                rows, b, HOME / "runtime/runs", ROOT
            )
        elif lane == "external":
            rotation = external_rotation(
                rows,
                b,
                HOME / "runtime/runs",
                ROOT,
                docs["details"]["maps"],
                read(HOME / "policy.json"),
                batch=external_batch,
            )
            if rotation:
                doc["rotation"] = rotation
        save(path, doc)


def chunk(rows, n, size=4):
    start = n * size % len(rows)
    return rows[start : start + size]


def defense_recheck(pool, scheduled, number, candidate):
    """Retry a regular defense once, pinning the opponent build and seed."""
    if not number or not (candidate / "identity.json").is_file():
        return None
    for path in sorted((HOME / "runtime/runs").glob("*-defense"), reverse=True):
        if not all((path / f"{k}.json").is_file() for k in ("job", "fixtures", "comparison")):
            continue
        job = read(path / "job.json")
        if job["number"] != number - 1:
            continue
        prior = ROOT / job["candidate"] / "identity.json"
        if not prior.is_file():
            return None
        # Never let a bonus game feed itself back into the next batch.
        regular = read(path / "fixtures.json")["matches"][:DEFENSE_BATCH]
        eligible = [r for r in regular if r in pool and r not in scheduled]
        return paired_recheck(
            path, read(prior), read(candidate / "identity.json"), eligible, DEFENSE_BATCH
        )
    return None


def add_selfplay(manifest, policy, maps, batch, workers):
    """Use spare defense slots for source vs fixed standard ZIP opponents."""
    rows = manifest["matches"]
    slots = list(dict.fromkeys(policy["slots"]))
    available = sorted(set(maps) - set(policy["confirmation_maps"]))
    if not available or not slots:
        return
    # Two opposite points of the cycle cover all 36 combinations in
    # 18 batches. A single spare slot still traverses the whole cycle.
    cycle = len(slots) * 3
    for offset in range(min(2, workers - len(rows))):
        index = (batch + offset * (cycle // 2)) % cycle
        wave, position = divmod(index, len(slots))
        slot = slots[position]
        rival = "PTZ"[(position + wave) % 3]
        # Separate names keep the source bot and ZIP distinct in mirror games.
        if slot == rival:
            rival += "2"
        name = "Mothman-" + rival
        if name in policy["confirmation_opponents"]:
            continue
        level = available[(index + (2 * batch // cycle)) % len(available)]
        seed = digest([policy["epoch"], "selfplay", batch, slot, name, level])
        rows.append({
            "bot": "Mothman-" + slot,
            "opponent": name,
            "map": level,
            "random_seed": int(seed[:7], 16) or 1,
            "p1_mode": "source",
            "p2_mode": "zip",
            "cheese_profile": "auto" if slot.endswith("C") else "",
            "p2_cheese_profile": "",
            "cohort": "selfplay",
        })


def ladder_manifest(lane, plan, n, candidate, *, workers=0):
    """Resolve map compatibility once, before either arm plays a game."""
    doc = read(plan / (lane + ".json"))
    rows = doc["matches"]
    if lane != "screen":
        rows = chunk(rows, n, {"attack": ATTACK_BATCH, "defense": DEFENSE_BATCH}.get(lane, 4))
    manifest = {"matches": rows}
    if lane == "defense":
        retry = defense_recheck(doc["matches"], rows, n, candidate)
        if retry:
            rows.append(retry["match"])
            manifest["recheck"] = retry["run"]
        if workers <= len(rows):
            return manifest
    if lane not in ("screen", "attack", "external", "defense"):
        return manifest

    # A queued job can outlive the installed policy. Only use rules whose
    # content matches the policy hash recorded when the plan was built.
    details = read(plan / "details.json")
    policy = read(HOME / "policy.json")
    if digest(policy) != details["policy"]:
        policy = read(candidate / "tools/eval-loop/policy.json")
        require(digest(policy) == details["policy"], "cannot recover planned policy")
    if lane == "defense":
        add_selfplay(manifest, policy, details["maps"], n, workers)
        return manifest
    rotation = doc.get("rotation", {})
    if lane in ("attack", "external") and n == rotation.get("next_batch"):
        slots = ("recheck", "shared_loss", "defense_recheck") if lane == "external" else ("recheck",)
        for slot in slots:
            if slot in rotation:
                retry = rotation[slot]
                require(retry["match"] not in rows, "duplicate rematch")
                rows.append(retry["match"])
                manifest[slot] = retry["run"]
                if slot == "defense_recheck":
                    manifest["defense_evidence"] = retry["defense"]
    if (lane == "external" and "defense_recheck" not in manifest
            and (len(rows) < 6 or ("shared_loss" in manifest and n % 4 == 3))
            and (candidate / "identity.json").is_file()):
        # Use an empty second slot or one in four batches in place of the
        # generic shared loss. Preserve regressions and first-defense reviews.
        from defense_retests import pressure_repeat

        try:
            screen = read(plan / "screen.json")["matches"]
            repeat = pressure_repeat(
                HOME / "runtime", ROOT, read(candidate / "identity.json"),
                doc["matches"], rows + screen, details["maps"], policy,
            )
        except Exception as exc:  # noqa: BLE001 - optional replay decoder
            # An offline archive or decoder must not stop the regular sweep.
            manifest["pressure_review_error"] = str(exc)
        else:
            if repeat:
                match, evidence = repeat
                if len(rows) == 6:
                    del manifest["shared_loss"]
                    rows.pop()
                rows.append(match)
                manifest["pressure_recheck"] = evidence["run"]
                manifest["pressure_evidence"] = evidence
    rules = policy.get("map_replacements", {})
    changes = []
    for position, row in enumerate(rows, 1):
        opponent, original = row["opponent"], row["map"]
        replacement = rules.get(opponent, {}).get(original)
        if replacement is None:
            continue
        require(
            original in details["maps"] and replacement in details["maps"],
            "unknown fixture map",
        )
        require(
            opponent not in policy["confirmation_opponents"]
            and original not in policy["confirmation_maps"]
            and replacement not in policy["confirmation_maps"],
            "cannot substitute a reserved fixture",
        )
        row["map"] = replacement
        changes.append(
            {
                "index": position,
                "opponent": opponent,
                "from": original,
                "to": replacement,
            }
        )
    if changes:
        manifest["map_replacements"] = changes
    return manifest


def arena_workers(drill):
    # Reserve a hardware thread per SC2 process, plus capacity for the bots
    # and the parallel CPU simulations. Pick once before launching either arm.
    cpus = available_cpus()
    return max(1, min(8 if drill else 6, cpus // 4))


def review_legacy_plan(lane, base, candidate, plan, out, *, batch=None):
    """Keep old schedulers from losing replay evidence on a block rollover."""
    if lane not in ("attack", "external", "target") or not (plan / "ready").is_file():
        return plan
    old = read(plan / "details.json")
    if "replay_evidence" in old:
        return plan
    # A worker owns this directory. Never rewrite a plan another job may use.
    derived = out / "reviewed-plan"
    if (derived / "ready").is_file():
        return derived
    make_plan(
        base, candidate, derived, old["block"],
        external_batch=batch if lane == "external" else None,
    )
    new = read(derived / "details.json")
    for name in (
        "policy",
        "incidents",
        "catalog",
        "roster",
        "maps",
        "changes",
        "block",
    ):
        require(old[name] == new[name], "replanned input drift: " + name)
    original = set(read(plan / "drills.json")["scenario_ids"])
    require(
        original <= set(read(derived / "drills.json")["scenario_ids"]),
        "lost planned drill",
    )
    require(
        read(plan / "shards.json") == read(derived / "shards.json"),
        "changed drill shards",
    )
    for name in ("attack", "external", "screen", "defense", "confirm"):
        left, right = [read(d / (name + ".json"))["matches"] for d in (plan, derived)]
        if name == "attack":
            left, right = [sorted(rows, key=digest) for rows in (left, right)]
        require(left == right, "changed fixtures: " + name)
    (derived / "ready").touch()
    print("Restored replay evidence from", plan, "in", derived, flush=True)
    return derived


def target_ids(plan, candidate, out, batch=0):
    """Freeze both arms' drill list, including at most one ladder diagnostic."""
    original = plan / "drills.json"
    frozen = out / "practice-ids.json"
    if frozen.exists():
        return frozen
    if not (plan / "ready").is_file():
        return original
    details = read(plan / "details.json")
    runtime = HOME / "runtime"
    path = runtime / "play/decisions/practice.json"
    extra = path.with_name("ladder-drills.json")
    legacy = not details.get("practice_rotation") and details.get("replay_evidence")
    from film_feedback import pending, practice

    notes = pending(runtime / "drill-gallery")
    if not (legacy and path.is_file() or extra.is_file() or notes):
        return original
    from situation_exposure import drill_progress

    rows = read(candidate / "tools/arena-scenarios.json")["scenarios"]
    require(digest(rows) == details["catalog"], "target catalog changed")
    ids = read(original)["scenario_ids"]
    templates = {r["id"]: r for r in rows}
    regular = read(path) if legacy and path.is_file() else {}
    eligible = {
        k: v for k, v in regular.items()
        if k in templates and k not in ids and v.get("games", 0) >= 3
    }
    leads = read(extra) if extra.is_file() else {}
    fresh = {
        k: v for k, v in leads.items()
        if k in templates and k not in ids and v["games"] >= 3
        and v["matching_games"] and v["scenario"] == digest(templates[k])
        and "ladder-defense" in templates[k].get("patterns", ())
    }
    progress = drill_progress(runtime, templates, eligible | fresh)
    evidence = {}
    overdue = sorted((r["last"], k) for k, r in progress.items() if k in eligible and r["retest"])
    if overdue:
        _, key = overdue[0]
        evidence[key] = dict(eligible[key], practice_history=progress[key])
    # First cover unseen configurations. Then cycle among sparse or failing
    # starts. Passing cases remain in the ordinary full-catalog rotation.
    due = []
    for key, item in fresh.items():
        history = progress.get(key, {})
        if history.get("starts", 0) < 3 or history.get("retest"):
            due.append((history.get("last", ""), -item["matching_games"], -item["games"], -item["credited"], key))
    if due:
        key = min(due)[-1]
        evidence[key] = dict(fresh[key], practice_history=progress.get(key))
    coaching = practice(notes, templates, batch)
    if not evidence and not coaching:
        return original
    save(
        frozen,
        {
            "scenario_ids": list(dict.fromkeys([*ids, *evidence, *(n["scenario"] for n in coaching)])),
            **({"review_notes": coaching} if coaching else {}),
            "replay_evidence": evidence,
        },
    )
    return frozen


def reviewed_shard(plan, candidate, out, batch):
    """Keep the entire original shard. Add untested feedback once, in both arms."""
    from drill_worker import DEFAULT_IMAGE, prepare
    from film_feedback import catalog, pending, practice

    frozen = out / "practice-ids.json"
    if frozen.exists():
        return frozen
    notes = [n for n in pending(HOME / "runtime/drill-gallery")
             if n["scenario"] and not n["report"]]
    if not notes:
        return None
    path = candidate / "tools/arena-scenarios.json"
    coaching = practice(notes, catalog(path), 0)
    if not coaching:
        return None
    manifest, original, _ = prepare(candidate, ARENA, plan / "shards.json",
                                    path, batch, DEFAULT_IMAGE)
    save(frozen, {
        "scenario_ids": list(dict.fromkeys([*original, *(n["scenario"] for n in coaching)])),
        "review_notes": coaching, "requested_shard": batch,
        "original_plan_sha256": manifest["plan_sha256"],
    })
    return frozen


def arena_pair(lane, snaps, out, n, plan, dry=False, *, trial_fixtures=None):
    base, cand = [s for _, s in snaps]
    drill = lane in ("target", "drill")
    if trial_fixtures is None:
        plan = review_legacy_plan(lane, base, cand, plan, out, batch=n)
    else:
        require(lane == "external" and not dry, "invalid trial lane")
    if not dry:
        from compile_snapshot import compile_snapshot

        for s in [base, cand]:
            if not (s / ".ready").exists():
                compile_snapshot(s)
                (s / ".ready").touch()
            elif index(s, s == base) != read(s / "identity.json"):
                raise RuntimeError("snapshot input drift")
    workers = arena_workers(drill)
    paired = False
    retest = None
    if drill:
        selected = (target_ids(plan, cand, out, n) if lane == "target"
                    else reviewed_shard(plan, cand, out, n))
        args = ["--ids", selected] if selected else ["--shard", n]
        args += [
            "--plan",
            plan / "shards.json",
            "--catalog",
            cand / "tools/arena-scenarios.json",
        ]
        # Both revisions use one frozen harness. Older plans still run as archived.
        runner = cand / "tools/sc2-tactics-arena.py"
        paired = "--duel-seed" in runner.read_text()
        if paired:
            from target_retests import duel_seed, plan_retest, previous_target

            seed = duel_seed(lane, n)
            if lane == "target" and n > 0 and n % 2 == 0:
                try:
                    prior = previous_target(out.parent.parent, n)
                    retest = plan_retest(prior, n, base, cand, ARENA, plan, ids=selected)
                except (KeyError, OSError, TypeError, ValueError) as error:
                    save(out / "retest-skipped.json", {"reason": str(error)})
                else:
                    seed = retest["seed"]
                    save(out / "retest-plan.json", retest)
                    save(out / "repeat-starts.json", retest["starts"])
            args += ["--paired-runner", runner, "--duel-seed", seed]
        if dry:
            args += ["--plan-only"]
    else:
        fixtures = trial_fixtures
        if fixtures is None:
            fixtures = ladder_manifest(lane, plan, n, cand, workers=workers)
            # Pin both limits before either arm starts, including for old runners.
            fixtures["game_minutes"] = 45 if lane == "confirm" else 30
        save(out / "fixtures.json", fixtures)
        args = [out / "fixtures.json", "--baseline", base]
        if dry:
            args += ["--dry-run"]
    args += ["--workers", workers]
    for name, snap in snaps:
        reference = (
            [
                "--paired-reference",
                out / "baseline" / ("arena.json" if drill else "summary.json"),
            ]
            if (not drill or paired) and not dry and name == "candidate"
            else []
        )
        if retest and name == "baseline":
            reference = ["--repeat-starts", out / "repeat-starts.json"]
        invoke(
            "drill_worker.py" if drill else "ladder_worker.py",
            snap,
            out / name,
            *args,
            *reference,
        )
    if dry:
        return
    a, b = [out / name for name, _ in snaps]
    if drill:
        from tactics import summarize

        current = summarize(b / "arena.json", a / "arena.json")
        if retest:
            from target_retests import compare_retest

            try:
                comparison = compare_retest(retest, out, current)
            except (KeyError, OSError, TypeError, ValueError) as error:
                save(out / "retest-skipped.json", {"reason": str(error)})
            else:
                save(out / "retest.json", comparison)
        save(out / "comparison.json", current)
        if selected and (notes := read(selected).get("review_notes")):
            from film_feedback import report

            report(HOME / "runtime/drill-gallery", notes, current, out.name)
        return
    x, y = a / "summary.json", b / "summary.json"
    left, right = read(x), read(y)
    for key in ("asset_pins", "effective_manifest_sha256", "baseline_zip_pins"):
        if left["ladder_worker"][key] != right["ladder_worker"][key]:
            raise ValueError("unmatched " + key)
    manifest = read(out / "fixtures.json")
    comparison = compare(left, right, manifest)
    save(out / "comparison.json", comparison)
    if trial_fixtures is not None:
        return  # Trial results stay out of routine reports and recheck rotation.
    if "pressure_evidence" in manifest:
        from defense_retests import pressure_result

        try:
            review = pressure_result(
                manifest["pressure_evidence"], out, comparison,
                {"baseline": left, "candidate": right},
            )
        except Exception as exc:  # noqa: BLE001 - retain the scored games
            save(out / "pressure-review-error.json", {"error": str(exc)})
        else:
            save(out / "pressure-review.json", review)
    if lane != "confirm":
        try:
            invoke("opening_pairs.py")
        except subprocess.CalledProcessError as exc:
            save(out / "opening_report_error.json", {"error": str(exc)})
    try:
        invoke(
            "report.py",
            x,
            y,
            HOME / "inputs/reference.jsonl",
            out / "review",
            "--plan",
            out / "fixtures.json",
        )
        invoke("media.py", out / "review")
    except subprocess.CalledProcessError as exc:
        save(out / "report_error.json", {"error": str(exc)})


def arena_job(lane, snaps, out, n, plan, dry=False):
    arena_pair(lane, snaps, out, n, plan, dry)
    if lane in ("target", "drill") and not dry and out.parent == HOME / "runtime/runs":
        # Keep experimental orders out of the ladder, coaching, and promotion.
        folder = HOME / "runtime/order-trials" / out.name
        try:
            from order_pairs import run

            run(dict(snaps)["candidate"], ARENA, folder, n, arena_workers(True), lane=lane)
        except Exception as exc:  # noqa: BLE001 - preserve the ordinary drill
            print("Opening trial failed", exc, flush=True)
            if folder.is_dir():
                save(folder / "error.json", {"error": str(exc)})
    if lane in TRIAL_LANES and not dry and out.parent == HOME / "runtime/runs":
        # Keep the existing SC2 worker slot. No second scheduler or nested lock.
        try:
            from trial_games import after_external

            after_external(out, ROOT, arena_pair)
        except Exception as exc:  # noqa: BLE001 - the ordinary pair already succeeded
            print("Release trial skipped or failed", exc, flush=True)


if __name__ == "__main__":
    lane, base, candidate, out, n, plan = sys.argv[1:7]
    snaps = [("baseline", Path(base)), ("candidate", Path(candidate))]
    if lane in ("macro", "histogram"):
        sims(lane, snaps, Path(out))
        if "--dry-run" not in sys.argv and Path(out).parent == HOME / "runtime/runs":
            # Leave the SC2 lane free and preserve the simulation verdict
            # even if a replay cannot be decoded or the review times out.
            try:
                subprocess.run(
                    [sys.executable, "-Bu", str(HOME / "play_library.py"), "--completed"],
                    check=True, timeout=600, cwd=HOME,
                )
            except (OSError, subprocess.SubprocessError) as error:
                print("Replay catch-up failed", error, flush=True)
                save(Path(out) / "replay_error.json", {"error": str(error)})
    else:
        arena_job(lane, snaps, Path(out), int(n), Path(plan), "--dry-run" in sys.argv)
