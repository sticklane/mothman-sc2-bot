"""Build the fixed-race maxout matrix from verified Rust ladder archives."""

import io
import json
import zipfile
from pathlib import Path

from maxout_duel import CAPS, POLICY_FLAGS
from native_match import RACES

from tools.native_refresh import RUSH, STANDARD, verify_archive

RUST = STANDARD | RUSH

FIXED_RACES = RACES[:-1]
CAP_KEYS = ("apm", "epm", "burst_apm")


def cases(ladder):
    """Return one drill per released profile, revealed race and opponent race."""
    ladder = Path(ladder)
    expected_caps = dict(zip(CAP_KEYS, CAPS, strict=True))
    cells = []
    for name in RUST:
        package = verify_archive(ladder / f"{name}.zip", name)
        with zipfile.ZipFile(io.BytesIO(package)) as archive:
            manifest = json.loads(archive.read("native_manifest.json"))
        race = manifest["race"]
        profile = name.removeprefix("Mothman-")
        reveals = FIXED_RACES if race == "Random" else (race,)
        policy = manifest["policy"]
        if manifest["caps"] != expected_caps:
            raise ValueError(f"{name}: maxout caps differ from the archive")
        if policy.keys() - set(POLICY_FLAGS):
            raise ValueError(f"{name}: unsupported maxout policy flag")
        if policy.get("auto_opening") or (
            policy.get("twelve_pool") and reveals != ("Zerg",)
        ):
            raise ValueError(f"{name}: opening requires a different race launch mode")
        for reveal in reveals:
            label = f"{profile}-{reveal[0]}" if race == "Random" else profile
            for opponent in FIXED_RACES:
                cells.append(
                    {
                        "id": f"{label}-v-{opponent[0]}",
                        "profile": profile,
                        "race": reveal,
                        "opponent": opponent,
                        "policy": policy.copy(),
                    }
                )
    return cells
