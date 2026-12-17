"""Bind automatic uploads to a tested set of packages and the previous release."""

import hashlib
import json
import math
import re
import subprocess
import zipfile
from datetime import datetime
from pathlib import Path

PACKAGES = tuple(f"ladder/Mothman-{race}.zip" for race in "PTXZ")
RECEIPT = "ladder/challenger.json"
# The only fleet-wide exception replaces the four exact gas-broken archives.
# Once any one changes, this recovery cannot fire again on the next push.
BROKEN = {
    "ladder/Mothman-P.zip": "d3c1cfb6a6ce131e4851fd10bf387b899eb641e5",
    "ladder/Mothman-T.zip": "84118f73d382f296c6b0adca5e8302923dbf3e93",
    "ladder/Mothman-X.zip": "b41f63df774221353604566bd1996ed3385ffe51",
    "ladder/Mothman-Z.zip": "8b04b8a6b2160699236241f22d7f0290474a1f39",
}


GAS_FIX = {
    "lib/perception/ground-detour.rkt": "7a03faa27e8376f65a9effd70ea381ffdde090e6cff79df3750db342404cc7f3",
    "lib/perception/worker-route.rkt": "25a66c4aa279430a73c91e461deb6652b082c35316266c574cb66aa05f1c8e80",
    "lib/plan/worker-saturation-policy.rkt": "2d9c2667a8cb934d87f6fcf00a1fedaf24ca11deb8c9c9dcdef4360a08cd251d",
}


def digests(root):
    result = {}
    for name in PACKAGES:
        with (root / name).open("rb") as file:
            result[name] = hashlib.file_digest(file, "sha256").hexdigest()
    return result


def versions(root):
    builds = set()
    for name in PACKAGES:
        with zipfile.ZipFile(root / name) as z:
            cfg = json.loads(z.read("config.json"))
            if cfg["BotName"] != Path(name).stem:
                raise ValueError("Wrong entry in " + name)
            builds.add(cfg["BuildVersion"])
    if len(builds) != 1 or not re.fullmatch("[0-9a-f]{12}", next(iter(builds))):
        raise ValueError("A release must come from one stamped revision")
    return builds.pop()


def matched_sample(local):
    """Recompute the decision from the fixed sample, including Random twice by grouping."""
    rows = local.get("sample")
    if not isinstance(rows, list) or len(rows) != 48 or local.get("pairs") != len(rows):
        return False
    groups = {name: [] for name in ["Protoss", "Terran", "Zerg"]}
    entries = {f"Mothman-{letter}2": [] for letter in "PTZX"}
    scores = []
    for row in rows:
        if not isinstance(row, list) or len(row) != 3:
            return False
        name, race, delta = row
        if (
            not isinstance(name, str)
            or name not in entries
            or not isinstance(race, str)
            or race not in groups
            or name[8] not in ("X", race[0])
            or type(delta) not in (float, int)
            or delta not in (-1, -0.5, 0, 0.5, 1)
        ):
            return False
        groups[race].append(delta)
        entries[name].append(delta)
        scores.append(delta)
    for stats in (groups, entries):
        if any(len(ds) < 4 or sum(ds) < -0.05 * len(ds) for ds in stats.values()):
            return False
    gained = sum(score > 0 for score in scores)
    lost = sum(score < 0 for score in scores)
    n = gained + lost
    tail = sum(math.comb(n, i) for i in range(gained, n + 1)) / (2**n)
    return (
        sum(scores) > 0
        and tail <= 0.05
        and gained == local["gained"]
        and lost == local["lost"]
        and tail == local["p_value"]
    )


def activity(live, names):
    if (
        names != live.get("counts", {}).keys()
        or names != live.get("uploads", {}).keys()
    ):
        return False
    for name in names:
        count = live["counts"][name]
        if type(count) is not int or count < 10:
            return False
        try:
            if datetime.fromisoformat(live["uploads"][name]).utcoffset() is None:
                return False
        except (TypeError, ValueError):
            return False
    return True


def select(root, prior, changed):
    if not set(PACKAGES).issubset(changed):
        raise ValueError(
            "Hold partial uploads. Test all four race selections together."
        )
    build = versions(root)
    if prior == BROKEN:
        if build != "a548758c6715" or any(
            hashlib.sha256((root / name).read_bytes()).hexdigest() != expected
            for name, expected in GAS_FIX.items()
        ):
            raise ValueError("Missing gas recovery")
        return {"v1", "v2", "vc"}
    if RECEIPT not in changed:
        raise ValueError("Hold ladder upload. No new matched SC2 evidence.")
    proof = json.loads((root / RECEIPT).read_text())
    local, live = proof["local"], proof["exposure"]
    names = {"Mothman-" + race + suffix for race in "PTZX" for suffix in ("", "2", "C")}
    if not (
        proof["build"] == build
        and proof["sha256"] == digests(root)
        and proof["before"] == prior
        and set(prior) == set(PACKAGES)
        and local["candidate"]
        == proof["candidate"]
        != proof["baseline"]
        == local["baseline"]
        and local["eligible"] is True
        and not local["reasons"]
        and matched_sample(local)
        and live["eligible"] is True
        and not live["reasons"]
        and activity(live, names)
    ):
        raise ValueError("Release evidence does not cover this challenger")
    return {"v2"}


def prior_packages(before):
    output = subprocess.check_output(
        ["git", "ls-tree", before, "--", *PACKAGES], text=True
    )
    return {line.split()[3]: line.split()[2] for line in output.splitlines()}
