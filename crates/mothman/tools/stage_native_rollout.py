#!/usr/bin/env python3
"""Rehearse one Rust v1 replacement and its rollback using recorded ladder data."""

import argparse
import hashlib
import json
import shutil
import sys
import tempfile
import zipfile
from pathlib import Path

import native_archive
from stage_native_v1 import sha256

sys.path.insert(0, str(native_archive.ROOT / "tools"))
from native_rollout import V1_SLOTS, expected_hashes, verify_plan


def read(path):
    return json.loads(path.read_bytes(), object_pairs_hook=native_archive.unique_object)


def roster(snapshot):
    """Use a single verified_snapshot report, never stitch together different runs."""
    ids = {name: bot_id for bot_id, name in native_archive.LADDER_NAMES.items()}
    ids.update(
        {"Mothman-ZC": 1518, "Mothman-TC": 1519, "Mothman-PC": 1520, "Mothman-XC": 1521}
    )
    if snapshot["competition_id"] != 38 or not snapshot["run_id"]:
        raise ValueError("Expected a verified competition 38 snapshot")
    hashes = {}
    for entry in snapshot["bots"]:
        name = entry["name"]
        if (
            name in hashes
            or name not in ids
            or entry["id"] != ids[name]
            or entry["active"] is not True
            or not entry["updated"]
        ):
            raise ValueError(f"Unexpected competition entry for {name}")
        hashes[name] = entry["md5"]
    if hashes.keys() != ids.keys():
        raise ValueError("Missing competition entries")
    return hashes


def pin(path):
    with path.open("rb") as stream:
        md5 = hashlib.file_digest(stream, "md5").hexdigest()
    return {"md5": md5, "sha256": sha256(path)}


def stage(slots, bot_id, baseline, ratings, output):
    if type(bot_id) is not int or bot_id not in V1_SLOTS:
        raise ValueError("Choose one numeric v1 ID")
    name, _ = V1_SLOTS[bot_id]
    output = output.parent.resolve() / output.name
    if output.exists() or output.is_symlink():
        raise FileExistsError(output)
    if output.resolve().is_relative_to(native_archive.ROOT.resolve()):
        raise ValueError("Use a fresh directory outside the repository")
    snapshot = read(ratings)
    before = roster(snapshot)
    staged = read(slots / "manifest.json")
    slot = staged["slots"][name]
    filename = f"{name}.zip"
    if (
        staged["format_version"] != 1
        or slot["archive"] != filename
        or slot["dry_run"]["status"] != "DRY_RUN_OK"
        or slot["dry_run"]["ladder_bot_id"] != bot_id
        or slot["dry_run"]["matchplay_sha256"] != staged["matchplay_sha256"]
        or slot["dry_run"]["policy"] != slot["manifest"]["policy"]
    ):
        raise ValueError("Unexpected v1 staging receipt")
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output.parent) as scratch:
        work = Path(scratch) / "plan"
        plan = {
            "format_version": 1,
            "bot_id": bot_id,
            "name": name,
            "before": before,
            "ratings_run": snapshot["run_id"],
            "recorded_at": snapshot["at"],
        }
        for role, source in (("rollback", baseline), ("native", slots / filename)):
            target = work / role / filename
            target.parent.mkdir(parents=True)
            shutil.copyfile(source, target)
            plan[role] = pin(target)
        if plan["native"]["sha256"] != slot["archive_sha256"]:
            raise ValueError("Native archive differs from the staged package")
        with zipfile.ZipFile(work / "native" / filename) as archive:
            if (
                json.loads(
                    archive.read("native_manifest.json"),
                    object_pairs_hook=native_archive.unique_object,
                )
                != slot["manifest"]
                or native_archive.digest(archive.read("matchplay"))
                != staged["matchplay_sha256"]
                or slot["manifest"]["matchplay_sha256"] != staged["matchplay_sha256"]
            ):
                raise ValueError("Native package differs from the tested executable")
        (work / "plan.json").write_bytes(native_archive.json_bytes(plan))
        verify_plan(work, before)
        verify_plan(work, expected_hashes(work), rollback=True)
        # A concurrent publisher may have claimed this path during validation.
        # Reserve it exclusively and publish the receipt last.
        output.mkdir()
        for part in ("native", "rollback", "plan.json"):
            (work / part).rename(output / part)
    return output / "plan.json"


def refresh(plan_root, ratings):
    """Re-pin the other eleven slots after a verified independent upload."""
    snapshot = read(ratings)
    live = roster(snapshot)
    prior = expected_hashes(plan_root, rollback=True)
    deployed = expected_hashes(plan_root)
    path = plan_root / "plan.json"
    plan = read(path)
    name = plan["name"]
    if live[name] not in (prior[name], deployed[name]):
        raise ValueError("Selected bot no longer matches either pinned archive")
    plan.update(
        before=live | {name: prior[name]},
        ratings_run=snapshot["run_id"],
        recorded_at=snapshot["at"],
    )
    # Revalidate the snapshot before publishing it. Keep archive pins unchanged.
    if any(
        not isinstance(md5, str)
        or len(md5) != 32
        or any(c not in "0123456789abcdef" for c in md5)
        for md5 in live.values()
    ):
        raise ValueError("Invalid live roster checksum")
    with tempfile.NamedTemporaryFile(dir=plan_root, delete=False) as temp:
        temp.write(native_archive.json_bytes(plan))
    Path(temp.name).replace(path)
    return path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(required=True, dest="action")
    build = sub.add_parser("stage")
    build.add_argument("slots", type=Path)
    build.add_argument("bot_id", type=int, choices=V1_SLOTS)
    build.add_argument("baseline", type=Path, help="Exact prior Racket BotZip")
    build.add_argument("ratings", type=Path)
    build.add_argument("output", type=Path)
    update = sub.add_parser("refresh")
    update.add_argument("plan", type=Path)
    update.add_argument("ratings", type=Path)
    check = sub.add_parser("check")
    check.add_argument("plan", type=Path)
    check.add_argument("ratings", type=Path)
    check.add_argument("--rollback", action="store_true")
    args = parser.parse_args()
    if args.action == "refresh":
        print(refresh(args.plan, args.ratings))
    elif args.action == "stage":
        print(stage(args.slots, args.bot_id, args.baseline, args.ratings, args.output))
    else:
        snapshot = read(args.ratings)
        bot_id, name, path = verify_plan(
            args.plan, roster(snapshot), rollback=args.rollback
        )
        print(
            json.dumps(
                {
                    "snapshot": snapshot["at"],
                    "bot_id": bot_id,
                    "name": name,
                    "archive": str(path),
                    "expected": expected_hashes(args.plan, rollback=args.rollback),
                }
            )
        )


if __name__ == "__main__":
    main()
