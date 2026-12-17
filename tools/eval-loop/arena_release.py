"""Check local packages and verify the actual AI Arena uploads for a release."""

import hashlib
import json
import re
import subprocess
import sys
import tempfile
import time
import zipfile
from datetime import UTC, datetime
from pathlib import Path

REPO = "sticklane/mothman-sc2-bot"
BASE = {"Mothman-" + r for r in "PTZX"}
NAMES = {b + suffix for b in BASE for suffix in ("", "2", "C")}
DEPLOY = "deploy-aiarena.yml"
FETCH = "fetch-aiarena-replays.yml"


def now():
    return datetime.now(UTC).isoformat(timespec="seconds").replace("+00:00", "Z")


def save(path, obj):
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".new")
    tmp.write_text(json.dumps(obj, indent=2) + "\n")
    tmp.replace(path)


def sha(path):
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def gameplay(root):
    paths = [
        root / f
        for f in (
            "main.rkt",
            "info.rkt",
            "run.py",
            "config.json",
            "ladder/build-aiarena-zip.rkt",
        )
    ]
    for folder in ("lib", "bots", "builds", "compiler", "sim", "ffi", "data"):
        paths.extend(
            p
            for p in (root / folder).rglob("*")
            if p.is_file()
            and "compiled" not in p.parts
            and p.suffix in (".rkt", ".json", ".rktd", ".so")
        )
    return hashlib.sha256(
        json.dumps([(str(p.relative_to(root)), sha(p)) for p in sorted(paths)]).encode()
    ).hexdigest()


def smoke(root, version):
    with tempfile.TemporaryDirectory() as tmp:
        staged = Path(tmp)
        subprocess.run(
            [
                sys.executable,
                "-B",
                str(root / "tools/repack_version_c_zips.py"),
                "--src-dir",
                str(root / "ladder"),
                "--out-dir",
                tmp,
                "--dry-run",
            ],
            check=True,
        )
        for name in sorted(BASE):
            with zipfile.ZipFile(root / "ladder" / (name + ".zip")) as z:
                cfg = json.loads(z.read("config.json"))
                if (
                    cfg["BuildVersion"] != version
                    or cfg["BotName"] != name
                    or cfg != json.loads(z.read("bot_config.json"))
                ):
                    raise ValueError("Package stamp mismatch for " + name)
                dest = staged / name
                z.extractall(dest)
                exe = dest / name
                exe.chmod(0o755)
                text = subprocess.check_output(
                    [str(exe), "--dry-run"], cwd=dest, timeout=45, text=True
                )
                if "DRY_RUN_OK" not in text:
                    raise ValueError("Dry run failed for " + name)
                print("DRY_RUN_OK", name, version, flush=True)


def gh(*args):
    return subprocess.check_output(["gh", *args, "--repo", REPO], text=True, timeout=90)


def latest(workflow, head, event):
    rows = json.loads(
        gh(
            "run",
            "list",
            "--workflow",
            workflow,
            "--commit",
            head,
            "--event",
            event,
            "--branch",
            "main",
            "--limit",
            "10",
            "--json",
            "databaseId,headSha,status,conclusion",
        )
    )
    return next((r for r in rows if r["headSha"] == head), None)


def check_head(head, *, allow_descendant=False):
    actual = subprocess.check_output(
        ["gh", "api", "repos/" + REPO + "/commits/main", "--jq", ".sha"], text=True
    ).strip()
    if head != actual:
        if not allow_descendant:
            raise RuntimeError("GitHub main changed before verification")
        require_same_release(head, actual)
    return actual


class FailedUpload(RuntimeError):
    """The upload workflow ran and reported failure."""


def watch(workflow, head, event, **inputs):
    previous = None
    if inputs:
        check_head(head)
        previous = latest(workflow, head, event)
        fields = [item for k, v in inputs.items() for item in ["-f", k + "=" + v]]
        # Listing runs can take seconds. Recheck the ref before a mutation.
        check_head(head)
        gh("workflow", "run", workflow, "--ref", "main", *fields)
    for _ in range(180):
        r = latest(workflow, head, event)
        if (
            r
            and (not previous or r["databaseId"] != previous["databaseId"])
            and r["status"] == "completed"
        ):
            if workflow == DEPLOY and r["conclusion"] == "failure":
                raise FailedUpload(f"Upload failed. Inspect run {r['databaseId']}")
            if r["conclusion"] != "success":
                raise RuntimeError(f"{workflow} failed. Inspect run {r['databaseId']}")
            return str(r["databaseId"])
        time.sleep(5)
    raise TimeoutError(workflow)


def verified_snapshot(summary, expected, run):
    if summary["competition_id"] != 38 or set(expected) != NAMES:
        raise ValueError("Missing deployment checksums or wrong competition")
    bots = []
    for b in summary["bots"]:
        name = b["name"]
        if name not in NAMES:
            continue
        entry = b["competition_participation"]
        if (
            not entry["active"]
            or entry["competition"] != 38
            or entry["bot"] != b["id"]
            or b["bot_zip_md5hash"] != expected[name]
            or not b["bot_zip_updated"]
        ):
            raise ValueError("Live verification failed for " + name)
        bots.append(
            {
                "name": name,
                "id": b["id"],
                "active": True,
                "elo": entry["elo"],
                "updated": b["bot_zip_updated"],
                "md5": b["bot_zip_md5hash"],
            }
        )
    if len(bots) != len(NAMES) or {b["name"] for b in bots} != NAMES:
        raise ValueError("Expected 12 distinct active bots")
    return {"at": now(), "run_id": int(run), "competition_id": 38, "bots": bots}


def uploaded(run, *allowed_rosters):
    log = gh("run", "view", run, "--log")
    rows = re.findall(
        r"OK (Mothman-[PTZX][2C]?) .*?remote_md5=([a-f0-9]{32}) match=True", log
    )
    found = dict(rows)
    if len(rows) != len(found) or set(found) not in allowed_rosters:
        raise ValueError("Missing or repeated verified upload in run " + run)
    return found


ARCHIVES = {f"ladder/{name}.zip" for name in BASE}
MANIFEST = "ladder/challenger.json"


def release_blobs(revision):
    """Read committed object IDs, never the potentially newer workspace files."""
    output = subprocess.check_output(
        [
            "jj",
            "file",
            "list",
            "--ignore-working-copy",
            "-r",
            revision,
            "-T",
            'path ++ " " ++ if(file_type == "file", normal_value, "invalid") ++ "\\n"',
            "--",
            *sorted(ARCHIVES),
            MANIFEST,
        ],
        text=True,
    )
    blobs = dict(row.split() for row in output.splitlines())
    if not ARCHIVES <= blobs.keys() or any(
        not re.fullmatch("[a-f0-9]{40}", blob) for blob in blobs.values()
    ):
        raise RuntimeError("Missing release artifacts")
    return blobs


def require_same_release(old, head, *, require_manifest=False):
    if not all(re.fullmatch("[a-f0-9]{40}", rev) for rev in (old, head)):
        raise ValueError("Invalid release revision")
    ancestor = subprocess.check_output(
        [
            "jj",
            "log",
            "--ignore-working-copy",
            "-r",
            f"{old} & ancestors({head})",
            "--no-graph",
            "-T",
            "commit_id",
        ],
        text=True,
    ).strip()
    if ancestor != old:
        raise RuntimeError("Pending release is outside the current main history")
    prior = release_blobs(old)
    if (require_manifest and MANIFEST not in prior) or prior != release_blobs(head):
        raise RuntimeError(
            "Release packages or challenger evidence changed. Reconcile before continuing."
        )


def check_pending(receipt, head):
    old = receipt["head"]
    if receipt.get("scope") == "v1" and not receipt.get("push_run"):
        raise RuntimeError(
            "Reconcile the interrupted v1 dispatch before another release"
        )
    if old != head:
        require_same_release(
            old, head, require_manifest=receipt.get("scope") in ("v1", "v2")
        )
        if receipt.get("retry_upload") and not receipt.get("push_run"):
            raise RuntimeError(
                "Reconcile failed upload before dispatching from a different revision"
            )


def release_mode(state, head):
    pending = state / "pending.json"
    if not pending.exists():
        return "build"
    receipt = json.loads(pending.read_text())
    if not re.fullmatch(r"[a-f0-9]{40}", head):
        raise ValueError("Invalid release revision")
    check_pending(receipt, head)
    return "resume"


def verify(state, head):
    pending = state / "pending.json"
    receipt = json.loads(pending.read_text())
    check_pending(receipt, head)
    original = receipt["head"]
    if "push_run" not in receipt:
        if receipt.get("retry_upload"):
            receipt["push_run"] = watch(
                DEPLOY,
                head,
                "workflow_dispatch",
                bots="v2" if receipt.get("scope") == "v2" else "all",
                request_matches="0",
                activate_competition="true",
            )
        else:
            check_head(original, allow_descendant=True)
            try:
                receipt["push_run"] = watch(DEPLOY, original, "push")
            except FailedUpload:
                # The same commit will never trigger a second push event.
                receipt["retry_upload"] = True
                save(pending, receipt)
                raise
        save(pending, receipt)
    if receipt.get("scope") == "v1":
        expected = {**receipt["prior_md5"], **uploaded(receipt["push_run"], BASE)}
    elif receipt.get("scope") == "v2":
        # All eight stable checksums must survive a challenger upload.
        v2 = {name + "2" for name in BASE}
        expected = {**receipt["prior_md5"], **uploaded(receipt["push_run"], v2)}
    else:
        expected = uploaded(receipt["push_run"], NAMES, NAMES - BASE)
    # Releases started before the combined workflow uploaded only v2 and cheese.
    if set(expected) == NAMES - BASE:
        if "original_run" not in receipt:
            if head != original:
                raise RuntimeError(
                    "Reconcile missing v1 upload on the original revision"
                )
            receipt["original_run"] = watch(
                DEPLOY,
                head,
                "workflow_dispatch",
                bots="v1",
                request_matches="0",
                activate_competition="true",
            )
            save(pending, receipt)
        expected.update(uploaded(receipt["original_run"], BASE))
    # Fetching standings is read-only. Upload dispatches above still require
    # the exact original revision, even if later commits have identical ZIPs.
    fetch_head = check_head(original, allow_descendant=True)
    run = watch(
        FETCH, fetch_head, "workflow_dispatch", bot_ids="all", skip_downloads="true"
    )
    with tempfile.TemporaryDirectory() as folder:
        gh("run", "download", run, "-n", "aiarena-replays", "-D", folder)
        summary = json.loads((Path(folder) / "all_bots_summary.json").read_text())
    ratings = verified_snapshot(summary, expected, run)
    check_head(fetch_head, allow_descendant=True)
    save(state.parent / "ratings" / (run + ".json"), ratings)
    receipt.update(at=ratings["at"], ratings_run=run, verified=len(ratings["bots"]))
    if receipt.get("scope") in ("repair", "v1", "v2"):
        if receipt["scope"] in ("repair", "v1"):
            reference = {"snapshot": receipt["snapshot"], "source": receipt["source"]}
            if (state / "trial.json").exists():
                trial = json.loads((state / "trial.json").read_text())
                trial.update(active=False, qualified=False)
                save(state / "trial.json", trial)
        else:
            reference = json.loads((state / "reference.json").read_text())
            reference["review"] = True
            reference["challenger_source"] = receipt["source"]
            trial = json.loads((state / "trial.json").read_text())
            trial.update(active=False, qualified=False)
            save(state / "trial.json", trial)
        reference.update(
            md5=expected, uploads={b["name"]: b["updated"] for b in ratings["bots"]}
        )
        save(state / "reference.json", reference)
    save(state / "verified.json", receipt)
    pending.unlink()
    print("Verified all 12 AI Arena uploads", original, run, file=sys.stderr)


if __name__ == "__main__":
    action, folder, *args = sys.argv[1:]
    state = Path(folder).resolve()
    if action == "smoke":
        smoke(Path.cwd(), args[0])
    elif action == "verify":
        verify(state, args[0])
    elif action == "same-release":
        require_same_release(*args)
    elif action == "mode":
        print(release_mode(state, args[0]))
    elif action == "status":
        save(state / "status.json", {"at": now(), "message": args[0]})
    elif action == "seen":
        previous = state / "verified.json"
        sys.exit(
            0
            if previous.exists()
            and json.loads(previous.read_text())["source"] == gameplay(Path.cwd())
            else 1
        )
    elif action == "pending":
        receipt = {"head": args[0], "version": args[1]}
        if args[2] == "repair":
            trial = json.loads((state / "trial.json").read_text())
            if trial["head"][:12] != args[1]:
                raise ValueError("Unrecognized gas recovery build")
            receipt.update(
                scope="repair", source=trial["source"], snapshot=trial["candidate"]
            )
        else:
            trial = json.loads((state / "trial.json").read_text())
            reference = json.loads((state / "reference.json").read_text())
            receipt.update(
                scope="v2", source=trial["source"], prior_md5=reference["md5"]
            )
        save(state / "pending.json", receipt)
    else:
        sys.exit("unknown action")
