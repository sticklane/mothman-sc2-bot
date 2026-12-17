"""Bind automatic uploads to a tested set of packages and the previous release."""

import hashlib
import json
import re
import subprocess
import zipfile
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


def select(root, prior, changed):
    if not set(PACKAGES).issubset(changed):
        raise ValueError(
            "Hold partial uploads. Test all four race selections together."
        )
    build = versions(root)
    if prior == BROKEN:
        if build == "df5f3240f122" or any(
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
        and len(prior) == 4
        and local["candidate"]
        == proof["candidate"]
        != proof["baseline"]
        == local["baseline"]
        and local["eligible"] is True
        and not local["reasons"]
        and local["pairs"] >= 24
        and local["gained"] > local["lost"]
        and local["p_value"] <= 0.05
        and live["eligible"] is True
        and not live["reasons"]
        and names == live["counts"].keys()
        and min(live["counts"].values()) >= 10
    ):
        raise ValueError("Release evidence does not cover this challenger")
    return {"v2"}


def prior_packages(before):
    output = subprocess.check_output(
        ["git", "ls-tree", before, "--", *PACKAGES], text=True
    )
    return {line.split()[3]: line.split()[2] for line in output.splitlines()}
