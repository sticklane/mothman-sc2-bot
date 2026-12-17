"""Select changed AI Arena packages using the same push range as the workflow."""

import re
import subprocess
from pathlib import Path


def saved_upload(api_get, bot_id, expected_md5):
    """A failed PATCH response can arrive after the server saved the package."""
    bot = api_get(f"bots/{bot_id}/")
    if (
        isinstance(bot, dict)
        and bot.get("id") == bot_id
        and bot.get("bot_zip_updated")
        and bot.get("bot_zip_md5hash") == expected_md5
        and bot.get("bot_data_enabled") is True
    ):
        return bot
    return None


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
    if not changed.intersection(s[3] for s in specs):
        return []
    from tools.arena_policy import prior_packages, select

    cohorts = select(Path.cwd(), prior_packages(before), changed)
    targets = [s for s in specs if s[3] in changed and s[2] in cohorts]
    return sorted(targets, key=lambda s: s[2] == "v1")
