"""Change selected v1 slots and verify the entire competition roster."""

import fcntl
import json
import re
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

from tools.native_rollout import V1_SLOTS, expected_hashes, verify_plan

ROOT = Path(__file__).resolve().parents[1]
# These IDs are also used by the release verifier. Never infer them from API order.
ROSTER = {
    name + suffix: first + offset
    for first, suffix in ((1458, ""), (1505, "2"), (1518, "C"))
    for offset, name in enumerate(("Mothman-Z", "Mothman-T", "Mothman-P", "Mothman-X"))
}


def require_racket_source(path):
    """Never build a control or cheese entry from a Rust archive."""
    with zipfile.ZipFile(path) as package:
        cfg = json.loads(package.read("config.json"))
        name = Path(path).stem
        expected = "bots/" + ("Mothman-R" if name == "Mothman-X" else name) + ".rkt"
        if (
            cfg.get("BotName") != name
            or cfg.get("BotPath") != expected
            or expected not in package.namelist()
            or "native_manifest.json" in package.namelist()
        ):
            raise ValueError(f"Expected a shared Racket source for {name}")


def racket_targets(root, targets):
    """Reject the whole selection before even one shared Racket ZIP is uploaded."""
    reserved = root / "ladder/native"
    if (reserved.exists() or reserved.is_symlink()) and any(
        spec[2] == "v1" for spec in targets
    ):
        raise ValueError("Rust trial reserved v1. Select only v2 or vc.")
    return targets


def selection(root, action):
    match = re.fullmatch(r"(deploy|rollback)-(1458|1459|1460|1461)", action)
    if not match:
        raise ValueError("Expected deploy-<v1 ID> or rollback-<v1 ID>")
    bot_id = int(match[2])
    folder = root / "ladder/native" / match[2]
    if folder.is_symlink() or folder.parent.is_symlink():
        raise ValueError("Expected an independent v1 plan directory")
    rollback = match[1] == "rollback"
    prior = expected_hashes(folder, rollback=not rollback)
    actual_id, name, archive = verify_plan(folder, prior, rollback=rollback)
    if actual_id != bot_id or name != V1_SLOTS[bot_id][0]:
        raise ValueError("Plan belongs to another slot")
    return folder, rollback, prior, expected_hashes(folder, rollback=rollback), archive


COHORT = ("deploy-v1", "rollback-v1")


def cohort(root, action):
    """All four independently checked plans must share a Racket baseline."""
    if action not in COHORT:
        raise ValueError("Unknown cohort action")
    baseline = None
    archives = {}
    for bot_id in V1_SLOTS:
        individual = action.replace("v1", str(bot_id))
        _, rollback, prior, after, archive = selection(root, individual)
        original = after if rollback else prior
        if baseline is None:
            baseline = original.copy()
            native = original.copy()
        if original != baseline:
            raise ValueError("Different release baselines")
        native[archive.stem] = (prior if rollback else after)[archive.stem]
        archives[archive.stem] = archive
    return (native, baseline, archives) if rollback else (baseline, native, archives)


def smoke(action):
    if action in COHORT:
        cohort(ROOT, action)
        for bot_id in V1_SLOTS:
            smoke_slot(
                action.replace("v1", str(bot_id)), shared=bot_id == min(V1_SLOTS)
            )
        return
    smoke_slot(action, shared=True)


def smoke_slot(action, *, shared):
    """Run before the authenticated step. Test both directions and shared packages."""
    from tools.arena_policy import versions

    sys.path[:0] = [str(ROOT / "tools/eval-loop"), str(ROOT / "crates/mothman/tools")]
    import arena_release
    import native_archive
    import stage_native_v1

    folder, rollback, before, after, _ = selection(ROOT, action)
    bot_id, name, native = verify_plan(folder, after if rollback else before)
    _, _, original = verify_plan(folder, before if rollback else after, rollback=True)
    with tempfile.TemporaryDirectory() as temp:
        work = Path(temp)
        with zipfile.ZipFile(native) as package:
            manifest = json.loads(package.read("native_manifest.json"))
            binary = work / "matchplay"
            binary.write_bytes(package.read("matchplay"))
            binary.chmod(0o755)
            native_archive.load_binary(binary)
            # The archive stores sorted JSON. Recreate the original flag and
            # budget order before comparing the executable launcher byte for byte.
            profile, caps = native_archive.load_caps(
                native_archive.FAIRPLAY_SOURCE, V1_SLOTS[bot_id][1]
            )
            expected_caps = dict(zip(("apm", "epm", "burst_apm"), map(float, caps)))
            if (
                profile != manifest["fairplay_profile"]
                or expected_caps != manifest["caps"]
            ):
                raise ValueError("Unexpected native fairplay profile")
            manifest["caps"] = expected_caps
            manifest["policy"] = native_archive.standard_policy(
                V1_SLOTS[bot_id][1], **manifest["policy"]
            )
            if package.read(name) != native_archive.launcher(
                manifest,
                package.read("config.json"),
                package.read("native_manifest.json"),
            ):
                raise ValueError("Unexpected native launcher")
        policy = manifest["policy"]
        stage_native_v1.verify_archive(
            native,
            work / "rust",
            name,
            V1_SLOTS[bot_id][1],
            bot_id,
            stage_native_v1.sha256(binary),
            {
                "sha256": manifest["profile_archive_sha256"],
                "config": manifest["profile_archive_config"],
            },
            stage_native_v1.sha256(native_archive.FAIRPLAY_SOURCE),
            support_tech=policy.get("support_tech", False),
            wait_for_support=policy.get("wait_for_support", False),
        )
        dest = work / "rollback"
        with zipfile.ZipFile(original) as package:
            package.extractall(dest)
        entry = dest / name
        entry.chmod(0o755)
        if "DRY_RUN_OK" not in subprocess.check_output(
            [entry, "--dry-run"], cwd=dest, timeout=45, text=True
        ):
            raise ValueError("Rollback launcher failed")
    if shared:
        arena_release.smoke(ROOT, versions(ROOT))


def live_roster(get):
    page = get("bots/?user=3871&limit=100")
    if not page or page.get("next"):
        raise ValueError("Incomplete bot listing")
    live = {}
    for bot in page["results"]:
        name, bot_id = bot["name"], bot["id"]
        if name not in ROSTER and bot_id not in ROSTER.values():
            continue
        if ROSTER.get(name) != bot_id or name in live or not bot.get("bot_zip_updated"):
            raise ValueError("Unexpected AI Arena identity or missing upload")
        result = get(f"competition-participations/?bot={bot_id}&competition=38")
        if not result or result.get("next") or len(result["results"]) != 1:
            raise ValueError(f"Missing unique competition entry for {name}")
        entry = result["results"][0]
        if (
            entry["active"] is not True
            or entry["bot"] != bot_id
            or entry["competition"] != 38
        ):
            raise ValueError(f"Inactive or mismatched competition entry for {name}")
        live[name] = bot["bot_zip_md5hash"], bot["bot_zip_updated"]
    if live.keys() != ROSTER.keys():
        raise ValueError("Missing live entries")
    return live


def publish_cohort(root, action, get, upload):
    prior, expected, archives = cohort(root, action)
    live = live_roster(get)
    # A restart may find a mix of old and new v1 packages. Fail before
    # uploading anything if any slot has an unrelated digest.
    for name, (digest, _) in live.items():
        if digest not in (prior[name], expected[name]):
            raise ValueError(f"Unexpected live package for {name}")
    for name, archive in archives.items():
        if live[name][0] == expected[name]:
            continue
        upload(ROSTER[name], archive)
        after = live_roster(get)
        if after[name][0] != expected[name] or any(
            after[k] != live[k] for k in live if k != name
        ):
            raise ValueError(f"Unexpected roster after updating {name}")
        live = after
        print(f"Verified {name}, 11 unchanged", flush=True)
    print(f"Verified {action}, all 12 active")


def publish(root, action, get, upload):
    if action in COHORT:
        return publish_cohort(root, action, get, upload)
    folder, rollback, _, expected, archive = selection(root, action)
    before = live_roster(get)
    hashes = {k: v[0] for k, v in before.items()}
    name = archive.stem
    if hashes == expected:
        # A previous run can lose its response after a successful PATCH.
        print(f"Already verified {name} in the requested state")
        return
    bot_id, name, archive = verify_plan(folder, hashes, rollback=rollback)
    # Never retry a mutation on timeout. Read the saved state first.
    upload(bot_id, archive)
    after = live_roster(get)
    if any(
        after[k][0] != expected[k] or (k != name and after[k] != before[k])
        for k in expected
    ):
        raise ValueError("Unexpected live roster after single-slot upload")
    print(f"Verified {action} for {name}, all 12 active, 11 unchanged")


def reconcile(reference, ratings, name, prior, expected, *, rollback=False):
    """Update observed deployment state without changing the Racket benchmark."""
    targets = {name} if isinstance(name, str) else set(name)
    if reference["md5"] not in (prior, expected):
        raise ValueError("Recorded reference differs from the native plan")
    observed = {b["name"]: b for b in ratings["bots"]}
    if (
        ratings["competition_id"] != 38
        or len(ratings["bots"]) != len(ROSTER)
        or observed.keys() != ROSTER.keys()
    ):
        raise ValueError("Expected all 12 slots")
    for slot, bot in observed.items():
        if (
            bot["id"] != ROSTER[slot]
            or bot["active"] is not True
            or not bot["updated"]
            or bot["md5"] != expected[slot]
            or (slot not in targets and bot["updated"] != reference["uploads"][slot])
        ):
            raise ValueError(f"Unexpected live entry for {slot}")
    # Keep the Racket source pin separate from the live native v1 digest.
    sources = reference.get("racket_sources", {}).copy()
    for target in targets:
        if rollback:
            sources.pop(target, None)
        else:
            sources[target] = prior[target]
    return dict(
        reference,
        md5=expected,
        racket_sources=sources,
        uploads={n: b["updated"] for n, b in observed.items()},
    )


def sync(state, head, action):
    """Read the ladder again under the same lock as the Racket publisher."""
    sys.path.insert(0, str(ROOT / "tools/eval-loop"))
    import arena_release as release

    with (state / "lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if (state / "pending.json").exists():
            raise RuntimeError("Finish the pending release first")
        if action in COHORT:
            prior, expected, archives = cohort(ROOT, action)
            rollback, targets = action == "rollback-v1", set(archives)
        else:
            _, rollback, prior, expected, archive = selection(ROOT, action)
            targets = {archive.stem}
        reference = json.loads((state / "reference.json").read_text())
        run = release.watch(
            release.FETCH,
            head,
            "workflow_dispatch",
            bot_ids="all",
            skip_downloads="true",
        )
        with tempfile.TemporaryDirectory() as temp:
            release.gh("run", "download", run, "-n", "aiarena-replays", "-D", temp)
            summary = json.loads((Path(temp) / "all_bots_summary.json").read_text())
        ratings = release.verified_snapshot(summary, expected, run)
        updated = reconcile(
            reference, ratings, targets, prior, expected, rollback=rollback
        )
        release.check_head(head)
        release.save(state.parent / "ratings" / f"{run}.json", ratings)
        release.save(state / "reference.json", updated)
        print(f"Recorded all 12 live slots for {action} using run {run}")


if __name__ == "__main__":
    if len(sys.argv) == 5 and sys.argv[1] == "sync":
        sync(Path(sys.argv[2]), sys.argv[3], sys.argv[4])
    elif len(sys.argv) == 2:
        smoke(sys.argv[1])
    else:
        sys.exit("Expected ACTION or sync RELEASE_STATE MAIN_SHA ACTION")
