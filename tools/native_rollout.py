"""Verify an offline plan for changing exactly one AI Arena v1 slot."""

import hashlib
import json
import re
import zipfile
from pathlib import Path

V1_SLOTS = {
    1458: ("Mothman-Z", "Zerg"),
    1459: ("Mothman-T", "Terran"),
    1460: ("Mothman-P", "Protoss"),
    1461: ("Mothman-X", "Random"),
}
NAMES = {name + suffix for name, _ in V1_SLOTS.values() for suffix in ("", "2", "C")}


def _read_object(data):
    def reject_duplicates(pairs):
        value = dict(pairs)
        if len(value) != len(pairs):
            raise ValueError("Duplicate JSON key")
        return value

    value = json.loads(data, object_pairs_hook=reject_duplicates)
    if not isinstance(value, dict):
        raise TypeError("Expected a JSON object")
    return value


def _is_digest(value, length):
    return isinstance(value, str) and re.fullmatch(f"[a-f0-9]{{{length}}}", value)


def _check_roster(hashes):
    if (
        not isinstance(hashes, dict)
        or hashes.keys() != NAMES
        or not all(_is_digest(value, 32) for value in hashes.values())
    ):
        raise ValueError("Expected live MD5 hashes for all 12 slots")


def _check_archive(path, pin, bot_id, name, race, role):
    if (
        not isinstance(pin, dict)
        or not _is_digest(pin.get("sha256"), 64)
        or not _is_digest(pin.get("md5"), 32)
    ):
        raise ValueError(f"Invalid {role} archive digests")
    if path.is_symlink() or not path.is_file():
        raise ValueError(f"Expected a regular {role} archive at {path}")
    with path.open("rb") as stream:
        if hashlib.file_digest(stream, "sha256").hexdigest() != pin["sha256"]:
            raise ValueError(f"{role} archive SHA256 mismatch")
        stream.seek(0)
        if hashlib.file_digest(stream, "md5").hexdigest() != pin["md5"]:
            raise ValueError(f"{role} archive MD5 mismatch")
        stream.seek(0)
        with zipfile.ZipFile(stream) as archive:
            members = set(archive.namelist())
            if (
                len(members) != len(archive.infolist())
                or not {name, "config.json", "bot_config.json"} <= members
            ):
                raise ValueError(f"Invalid {role} archive members for {name}")
            config = _read_object(archive.read("config.json"))
            if (
                config != _read_object(archive.read("bot_config.json"))
                or config.get("BotName") != name
                or config.get("BotRace") != race
                or config.get("CheeseMode", False) is not False
            ):
                raise ValueError(f"{role} archive config does not match {name}")

            if role == "native":
                if (
                    config.get("BotPath") != name
                    or not {"native_manifest.json", "matchplay"} <= members
                ):
                    raise ValueError(f"Expected a native v1 archive for {name}")
                manifest = _read_object(archive.read("native_manifest.json"))
                if (
                    type(manifest.get("format_version")) is not int
                    or manifest["format_version"] != 1
                    or type(manifest.get("ladder_bot_id")) is not int
                    or manifest.get("ladder_bot_id") != bot_id
                    or manifest.get("name") != name
                    or manifest.get("race") != race
                    or manifest.get("cheese_mode", False) is not False
                ):
                    raise ValueError(f"Native manifest does not match v1 slot {bot_id}")
            else:
                entry = "Mothman-R" if race == "Random" else name
                bot_path = f"bots/{entry}.rkt"
                if (
                    config.get("BotPath") != bot_path
                    or bot_path not in members
                    or {"native_manifest.json", "matchplay"} & members
                ):
                    raise ValueError(f"Expected a Racket rollback archive for {name}")


def _load_plan(root):
    plan_path = root / "plan.json"
    if plan_path.is_symlink() or not plan_path.is_file():
        raise ValueError("Expected a regular plan.json")
    plan = _read_object(plan_path.read_bytes())
    bot_id = plan.get("bot_id")
    if (
        type(plan.get("format_version")) is not int
        or plan["format_version"] != 1
        or type(bot_id) is not int
        or bot_id not in V1_SLOTS
    ):
        raise ValueError("Expected a version 1 plan for an exact v1 bot ID")
    name, race = V1_SLOTS[bot_id]
    if plan.get("name") != name:
        raise ValueError(f"Plan name does not match v1 slot {bot_id}")
    _check_roster(plan.get("before"))
    for role in ("native", "rollback"):
        folder = root / role
        path = folder / f"{name}.zip"
        if (
            folder.is_symlink()
            or not folder.is_dir()
            or set(folder.iterdir()) != {path}
        ):
            raise ValueError(f"Expected a single {role} archive for {name}")
        _check_archive(path, plan.get(role), bot_id, name, race, role)
    if (
        plan["rollback"]["md5"] != plan["before"][name]
        or plan["native"]["md5"] == plan["before"][name]
    ):
        raise ValueError(
            f"Archive digests do not describe a rollout from {name}'s baseline"
        )
    return plan


def _hashes_after(plan, *, rollback):
    hashes = plan["before"].copy()
    if not rollback:
        hashes[plan["name"]] = plan["native"]["md5"]
    return hashes


def expected_hashes(root: Path, *, rollback: bool = False) -> dict[str, str]:
    """Return the entire verified roster expected after the chosen operation."""
    return _hashes_after(_load_plan(root), rollback=rollback)


def verify_plan(
    root: Path, live: dict, *, rollback: bool = False
) -> tuple[int, str, Path]:
    """Check the plan and current roster, then return the one selected archive."""
    _check_roster(live)
    plan = _load_plan(root)
    expected = _hashes_after(plan, rollback=not rollback)
    if live != expected:
        changed = ", ".join(
            sorted(name for name in NAMES if live[name] != expected[name])
        )
        raise ValueError(f"Live hashes differ from the plan for {changed}")
    role = "rollback" if rollback else "native"
    name = plan["name"]
    return plan["bot_id"], name, root / role / f"{name}.zip"
