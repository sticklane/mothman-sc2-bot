"""Register the native rush cohort and verify its AI Arena participation."""

import argparse
import base64
import hashlib
import io
import json
import os
import stat
import subprocess
import tempfile
import urllib.error
import urllib.request
import uuid
import zipfile
from pathlib import Path

from crates.mothman.tools import native_archive
from tools.native_deploy import ROOT, ROSTER, live_roster

OWNER = 3871
COMPETITION = 38
RUSH_RACES = {
    "Mothman-ZR": "Z",
    "Mothman-TR": "T",
    "Mothman-PR": "P",
    "Mothman-XR": "R",
}
RUSH_SLOTS = {f"Mothman-{race}R": 1602 + i for i, race in enumerate("ZTPX")}
RUSH_POLICY = {"rush_goal": True, "gas": True, "expand": True}
UPLOAD = """mutation ($input: UploadBotInput!) {
  uploadBot(input: $input) { bot { id } errors { field messages } }
}"""
ACTIVATE = """mutation ($input: UpdateCompetitionParticipationInput!) {
  updateCompetitionParticipation(input: $input) { errors { field messages } }
}"""
VIEWER = (
    "{ viewer { user { id } activeBotParticipations activeBotParticipationLimit } }"
)


class ArenaError(ValueError):
    """The Arena response failed transport or validation."""


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


class Arena:
    def __init__(self, token):
        self.token = token
        self.connection = urllib.request.build_opener(NoRedirect())

    def request(self, path, body=None, content_type=None):
        headers = {"Authorization": f"Token {self.token}", "Accept": "application/json"}
        if content_type:
            headers["Content-Type"] = content_type
        request = urllib.request.Request(f"https://aiarena.net/{path}", body, headers)
        try:
            with self.connection.open(
                request,
                timeout=180 if content_type and "multipart" in content_type else 45,
            ) as response:
                data = json.load(response)
        except urllib.error.HTTPError as error:
            raise ArenaError(f"AI Arena {path} returned HTTP {error.code}") from None
        except (OSError, ValueError) as error:
            raise ArenaError(f"AI Arena {path}: {error}") from None
        if not isinstance(data, dict):
            raise ArenaError(f"AI Arena {path} returned an unexpected response")
        return data

    def get(self, path):
        return self.request(f"api/{path}")

    def graphql(self, query, variables=None, archive=None):
        operations = json.dumps({"query": query, "variables": variables or {}}).encode()
        if archive is None:
            result = self.request("graphql/", operations, "application/json")
        else:
            boundary = uuid.uuid4().hex
            parts = [
                ('form-data; name="operations"', operations),
                ('form-data; name="map"', b'{"0":["variables.input.botZip"]}'),
                (
                    'form-data; name="0"; filename="bot.zip"\r\nContent-Type: application/zip',
                    archive,
                ),
            ]
            chunks = []
            for disposition, data in parts:
                chunks.extend(
                    (
                        f"--{boundary}\r\nContent-Disposition: {disposition}\r\n\r\n".encode(),
                        data,
                        b"\r\n",
                    )
                )
            chunks.append(f"--{boundary}--\r\n".encode())
            result = self.request(
                "graphql/",
                b"".join(chunks),
                f"multipart/form-data; boundary={boundary}",
            )
        if result.get("errors") or not isinstance(result.get("data"), dict):
            raise ArenaError(f"GraphQL request failed: {result.get('errors')!r}")
        return result["data"]


def relay_id(kind, number):
    return base64.b64encode(f"{kind}:{number}".encode()).decode()


def mutation(data, field):
    result = data.get(field)
    if not isinstance(result, dict) or result.get("errors") != []:
        raise ArenaError(f"AI Arena {field} failed: {result!r}")
    return result


def expected_archive_spec(name, *, legacy_rush=False):
    """Return expected (race, config, policy, cheese_mode, allowed_ladder_ids) for any of the 16 Rust slots."""
    base = native_archive.base_profile_name(name)
    race = native_archive.RACES[base]
    config = {"BotName": name, "BotRace": race, "BotPath": name}
    if name in RUSH_RACES:
        if legacy_rush:
            config.update(CheeseMode=True, CheeseProfile=native_archive.RUSH_PROFILE)
            return race, config, RUSH_POLICY, True, (None, RUSH_SLOTS[name])
        policy = native_archive.standard_policy(
            race,
            gas=True,
            expand=True,
            support_tech=True,
            wait_for_support=True,
            timing_attack=True,
        )
        return race, config, policy, False, (None, RUSH_SLOTS[name])
    if name in native_archive.V2_NAMES:
        policy = native_archive.standard_policy(
            race,
            gas=True,
            expand=True,
            support_tech=True,
            wait_for_support=True,
            macro_greed=True,
        )
        return race, config, policy, False, (None, ROSTER[name])
    if name in native_archive.CHEESE_NAMES:
        config.update(CheeseMode=True, CheeseProfile=native_archive.RUSH_PROFILE)
        return race, config, RUSH_POLICY, True, (None, ROSTER[name])
    policy = native_archive.standard_policy(
        race, gas=True, expand=True, support_tech=True, wait_for_support=True
    )
    return race, config, policy, False, (ROSTER[name],)


def verify_archive(path, name, *, allow_legacy_rush=False):
    specs = [expected_archive_spec(name)]
    if allow_legacy_rush and name in RUSH_RACES:
        specs.append(expected_archive_spec(name, legacy_rush=True))
    expected = {name, "matchplay", "native_manifest.json", *native_archive.CONFIG_NAMES}
    if path.is_symlink() or path.parent.is_symlink():
        raise ValueError(f"Expected a regular native archive for {name}")
    package = path.read_bytes()
    with zipfile.ZipFile(io.BytesIO(package)) as archive:
        entries = archive.infolist()
        if len(entries) != len(expected) or set(archive.namelist()) != expected:
            raise ValueError(f"Unexpected ZIP members for {name}")
        for entry in entries:
            mode = entry.external_attr >> 16
            if not stat.S_ISREG(mode) or (
                entry.filename in {name, "matchplay"} and not mode & stat.S_IXUSR
            ):
                raise ValueError(
                    f"Invalid ZIP entry permissions for {name}/{entry.filename}"
                )
        config_data = archive.read("config.json")
        manifest_data = archive.read("native_manifest.json")
        manifest = json.loads(
            manifest_data, object_pairs_hook=native_archive.unique_object
        )
        parsed_config = json.loads(
            config_data, object_pairs_hook=native_archive.unique_object
        )
        matched = None
        for spec in specs:
            race, config, policy, cheese_mode, allowed_ids = spec
            if (
                parsed_config == config
                and archive.read("bot_config.json") == config_data
                and isinstance(manifest, dict)
                and manifest.get("format_version") == 1
                and manifest.get("name") == name
                and manifest.get("race") == race
                and manifest.get("cheese_mode", False) is cheese_mode
                and manifest.get("cheese_profile") == config.get("CheeseProfile")
                and manifest.get("policy") == policy
                and all(value is True for value in manifest["policy"].values())
                and manifest.get("ladder_bot_id") in allowed_ids
            ):
                matched = spec
                break
        if matched is None:
            raise ValueError(f"Invalid registration metadata for {name}")
        race, config, policy, _, _ = matched
        fairplay, caps = native_archive.load_caps(native_archive.FAIRPLAY_SOURCE, race)
        expected_caps = dict(zip(("apm", "epm", "burst_apm"), map(float, caps)))
        if (
            manifest.get("fairplay_profile") != fairplay
            or manifest.get("caps") != expected_caps
        ):
            raise ValueError(f"Unexpected fairplay caps for {name}")
        manifest["caps"] = expected_caps
        manifest["policy"] = policy
        if archive.read(name) != native_archive.launcher(
            manifest, config_data, manifest_data
        ):
            raise ValueError(f"Unexpected launcher for {name}")
        with tempfile.TemporaryDirectory() as temp:
            archive.extractall(temp)
            work = Path(temp)
            for executable in (work / name, work / "matchplay"):
                executable.chmod(0o755)
            binary = native_archive.load_binary(work / "matchplay")
            if native_archive.digest(binary) != manifest.get("matchplay_sha256"):
                raise ValueError(f"Unexpected matchplay executable for {name}")
            smoke = subprocess.check_output(
                [work / name, "--dry-run"],
                cwd=work,
                timeout=20,
                text=True,
                env={"PATH": os.defpath},
            )
            if json.loads(smoke).get("status") != "DRY_RUN_OK":
                raise ValueError(f"Launcher dry run failed for {name}")
    return package


def page(get, path):
    result = get(path)
    rows = result.get("results")
    if (
        result.get("next")
        or not isinstance(rows, list)
        or result.get("count") != len(rows)
    ):
        raise ArenaError(f"Incomplete AI Arena list for {path}")
    return rows


def registration(get, name, digest, expected_id=None):
    rows = page(get, f"bots/?name={name}")
    if not rows and expected_id is None:
        return None
    if len(rows) != 1:
        raise ArenaError(f"Expected one exact registration for {name}")
    row = rows[0]
    bot_id = row.get("id")
    if (
        type(bot_id) is not int
        or bot_id <= 0
        or bot_id in ROSTER.values()
        or (expected_id is not None and bot_id != expected_id)
        or row.get("name") != name
        or row.get("user") != OWNER
        or row.get("type") != "cpplinux"
        or (row.get("plays_race") or {}).get("label") != RUSH_RACES[name]
        or row.get("bot_data_enabled") is not False
        or row.get("bot_zip_md5hash") != digest
        or not row.get("bot_zip_updated")
    ):
        raise ArenaError(
            f"Existing entry for {name} does not match its owner, race or BotZip"
        )
    return bot_id


def is_active(get, bot_id):
    rows = page(
        get, f"competition-participations/?bot={bot_id}&competition={COMPETITION}"
    )
    if not rows:
        return False
    if (
        len(rows) != 1
        or rows[0].get("bot") != bot_id
        or rows[0].get("competition") != COMPETITION
    ):
        raise ArenaError(f"Unexpected competition participation for bot #{bot_id}")
    return rows[0].get("active") is True


def publish(arena, archives):
    if archives.keys() != RUSH_RACES.keys():
        raise ArenaError("Expected the complete set of four native rush BotZips")
    viewer = arena.graphql(VIEWER).get("viewer") or {}
    if (viewer.get("user") or {}).get("id") != relay_id("UserType", OWNER):
        raise ArenaError(f"AI Arena token must belong to author #{OWNER}")
    active = viewer.get("activeBotParticipations")
    limit = viewer.get("activeBotParticipationLimit")
    if (
        type(active) is not int
        or active < 0
        or "activeBotParticipationLimit" not in viewer
        or (limit is not None and (type(limit) is not int or limit < 0))
    ):
        raise ArenaError("Could not verify the active competition participation limit")
    baseline = live_roster(arena.get)
    digests = {
        name: hashlib.md5(data, usedforsecurity=False).hexdigest()
        for name, data in archives.items()
    }
    ids = {name: registration(arena.get, name, digests[name]) for name in archives}
    to_activate = [
        name
        for name, bot_id in ids.items()
        if bot_id is None or not is_active(arena.get, bot_id)
    ]
    if to_activate and limit is not None and active + len(to_activate) > limit:
        raise ArenaError(
            f"Need {len(to_activate)} active slots, but author #{OWNER} has {active}/{limit} in use"
        )
    if to_activate:
        competition = arena.get(f"competitions/{COMPETITION}/")
        if competition.get("id") != COMPETITION or competition.get("status") != "open":
            raise ArenaError(f"Competition #{COMPETITION} is not open")
    for name, package in archives.items():
        if ids[name] is not None:
            continue
        variables = {
            "input": {
                "name": name,
                "playsRace": RUSH_RACES[name],
                "type": "cpplinux",
                "botZip": None,
                "botDataEnabled": False,
            }
        }
        try:
            result = mutation(arena.graphql(UPLOAD, variables, package), "uploadBot")
        except ArenaError:
            # An HTTP failure may arrive after commit. Reconcile the exact name and package.
            ids[name] = registration(arena.get, name, digests[name])
            if ids[name] is None:
                raise
        else:
            encoded = (result.get("bot") or {}).get("id")
            bot_id = registration(arena.get, name, digests[name])
            if bot_id is None or encoded != relay_id("BotType", bot_id):
                raise ArenaError(f"Upload response and readback disagree for {name}")
            ids[name] = bot_id
    for name in to_activate:
        bot_id = ids[name]
        variables = {
            "input": {
                "bot": relay_id("BotType", bot_id),
                "competition": relay_id("CompetitionType", COMPETITION),
                "active": True,
            }
        }
        try:
            mutation(
                arena.graphql(ACTIVATE, variables), "updateCompetitionParticipation"
            )
        except ArenaError:
            if not is_active(arena.get, bot_id):
                raise
    if live_roster(arena.get) != baseline:
        raise ArenaError("The original 12 active entries changed during registration")
    for name, bot_id in ids.items():
        registration(arena.get, name, digests[name], bot_id)
        if not is_active(arena.get, bot_id):
            raise ArenaError(f"Competition #{COMPETITION} is inactive for {name}")
        print(
            f"Verified active {name} #{bot_id} in competition #{COMPETITION}",
            flush=True,
        )
    print("Verified all 16 managed competition entries active", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--check", action="store_true", help="validate launchers and BotZips offline"
    )
    args = parser.parse_args()
    try:
        archives = {}
        for name in RUSH_RACES:
            path = ROOT / "ladder/rush" / f"{name}.zip"
            archives[name] = verify_archive(path, name)
            print(f"Validated {name} BotZip and launcher", flush=True)
        if not args.check:
            token = os.environ.get("AIARENA_API_TOKEN", "").strip()
            if not token:
                raise ValueError("AIARENA_API_TOKEN is required")
            publish(Arena(token), archives)
    except (
        KeyError,
        TypeError,
        ValueError,
        OSError,
        subprocess.SubprocessError,
        zipfile.BadZipFile,
    ) as error:
        parser.exit(1, f"native_register: {error}\n")


if __name__ == "__main__":
    main()
