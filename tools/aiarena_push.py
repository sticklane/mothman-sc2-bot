"""Select changed AI Arena packages using the same push range as the workflow."""

import re
import subprocess


def push_targets(specs, before):
    if not re.fullmatch("[0-9a-f]{40}", before) or before == "0" * 40:
        raise ValueError("Expected the previous main commit from the push event")
    # The checkout may contain only the last two commits of a longer push.
    if subprocess.run(["git", "cat-file", "-e", before], check=False).returncode:
        subprocess.run(
            [
                "git",
                "fetch",
                "--no-tags",
                "--depth=1",
                "--filter=blob:none",
                "origin",
                before,
            ],
            check=True,
        )
    diff = subprocess.check_output(
        ["git", "diff", "--no-renames", "--name-only", before, "HEAD", "--", "ladder/"],
        text=True,
    )
    changed = set(diff.splitlines())
    return [s for s in specs if s[2] in {"v2", "vc"} and s[3] in changed]
