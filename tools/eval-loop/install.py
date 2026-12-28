"""Install the scheduler's source files without touching its local state."""

import argparse
import os
import tempfile
from pathlib import Path

DEFAULT_DEST = Path.home() / "sc2-local-arena" / "eval-loop"
FILES = (
    "storage_guard.py",
    "test_storage_guard.py",
    "storage_guard.conf",
    "mothman-storage-guard.service",
    "mothman-storage-guard.timer",
    "mothman-pro-advisor.timer",
    "mothman-pro-advisor.service",
    "README.md",
    "RUNBOOK.md",
    "archetypes.py",
    "archetypes_test.py",
    "breadth.py",
    "clips.py",
    "clips_test.py",
    "compile_snapshot.py",
    "drill_worker.py",
    "drill_decision_audit.py",
    "replay_fronts.py",
    "choice_contacts.py",
    "drill_comparison.py",
    "interactions.py",
    "mine_fights.py",
    "pair_events.py",
    "replay_commands.py",
    "spell_timeline.py",
    "volley_timing.py",
    "order_pairs.py",
    "order_score.py",
    "test_order_pairs.py",
    "test_order_score.py",
    "defense_retests.py",
    "test_defense_retests.py",
    "freeze.py",
    "health.py",
    "rust_lane.py",
    "rust_panel.py",
    "result_pages.py",
    "test_health.py",
    "mothman-highlights.service",
    "mothman-highlights.timer",
    "games.py",
    "scorecard.py",
    "resource_evidence.py",
    "test_resource_evidence.py",
    "squad_outcomes.py",
    "test_squad_outcomes.py",
    "worker_drills.py",
    "run_clips.py",
    "host_replays.py",
    "coach.py",
    "replay_archive.py",
    "friendly_fire.py",
    "test_friendly_fire.py",
    "roach_review.py",
    "test_roach_review.py",
    "play_library.py",
    "decision_mining.py",
    "decision_pairs.py",
    "decision_recovery.py",
    "decision_recovery.html",
    "test_recovery.py",
    "decision_walls.py",
    "decision_walls.html",
    "test_walls.py",
    "decision_risk.py",
    "decision_review.py",
    "situation_exposure.py",
    "test_situation_exposure.py",
    "decision_review.html",
    "test_decisions.py",
    "matchup_priorities.py",
    "test_matchup_priorities.py",
    "rating_trends.py",
    "rating_trends.html",
    "recent_decisions.py",
    "recent_decisions.html",
    "test_recent_decisions.py",
    "target_choices.py",
    "test_rating_trends.py",
    "performance.py",
    "performance.html",
    "test_performance.py",
    "situations.py",
    "play_review.py",
    "play_review.html",
    "incidents.json",
    "install.py",
    "inventory.py",
    "inventory_test.py",
    "ladder_worker.py",
    "league_practice.py",
    "loop.py",
    "opening_pairs.py",
    "test_opening_pairs.py",
    "media.py",
    "mothman-local-eval.service",
    "mothman-replay-review.service",
    "test_situations.py",
    "test_scorecard.py",
    "film_feedback.py",
    "pair.py",
    "policy.json",
    "pro.py",
    "pro_test.py",
    "progress.py",
    "reference.py",
    "report.py",
    "scheduler.py",
    "run-release.sh",
    "start-releases.sh",
    "mothman-release.timer",
    "mothman-release.service",
    "arena_release.py",
    "promotion.py",
    "ladder_exposure.py",
    "rollout.py",
    "trial_games.py",
    "test_ladder_exposure.py",
    "test_league_practice.py",
    "test_promotion.py",
    "test_rollout.py",
    "test_trial_games.py",
    "test_arena_release.py",
    "owm_dataset.py",
    "sim_worker.py",
    "start-host.sh",
    "strategies.py",
    "strategies_test.py",
    "style.css",
    "tactics.py",
    "target_retests.py",
    "test_target_retests.py",
    "tactics_test.py",
    "test_loop.py",
    "test_progress.py",
    "test_scheduler.py",
)


def install(source, dest, *, update=False):
    source, dest = Path(source).resolve(), Path(dest).expanduser().absolute()
    if dest.is_symlink() or (dest.exists() and not dest.is_dir()):
        raise ValueError(f"Expected an installation directory, got {dest}")
    dest = dest.resolve()
    if source == dest or dest.is_relative_to(source):
        raise ValueError("Choose an installation directory outside the source package")

    pending = {}
    conflicts = []
    for name in FILES:
        original = source / name
        if name == "replay_commands.py" and not (original.exists() or original.is_symlink()):
            original = source.parent / name
        target = dest / name
        if original.is_symlink() or not original.is_file():
            raise ValueError(f"Missing regular file in the source package: {original}")
        if target.is_symlink() or (target.exists() and not target.is_file()):
            raise ValueError(
                f"Refusing to replace an installation symlink or special file: {target}"
            )
        content = original.read_bytes()
        if target.exists():
            if content == target.read_bytes():
                continue
            conflicts.append(name)
        pending[name] = content

    if conflicts and not update:
        names = ", ".join(conflicts)
        raise ValueError(
            f"Installed files differ: {names}. Review the differences before using --update."
        )

    dest.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(
        prefix=".eval-loop-install-", dir=dest
    ) as temporary:
        staging = Path(temporary)
        for name, content in pending.items():
            file = staging / name
            file.write_bytes(content)
            file.chmod(0o755 if name == "start-host.sh" else 0o644)
        for name in pending:
            os.replace(staging / name, dest / name)

    return tuple(pending)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dest", type=Path, default=DEFAULT_DEST)
    parser.add_argument(
        "--update", action="store_true", help="Replace differing allowlisted files"
    )
    args = parser.parse_args()
    try:
        changed = install(Path(__file__).parent, args.dest, update=args.update)
    except (OSError, ValueError) as error:
        parser.exit(1, f"install.py: {error}\n")
    print(
        f"Installed {len(changed)} files in {args.dest}"
        if changed
        else f"Already installed in {args.dest}"
    )


if __name__ == "__main__":
    main()
