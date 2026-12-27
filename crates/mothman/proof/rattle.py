"""Build contracts over straight-line Rust functions in a separate Rattle module."""

import argparse
import fcntl
import json
import os
import re
import subprocess
from contextlib import ExitStack
from pathlib import Path

SOURCE = Path(__file__).resolve().parents[1] / "src"

# Specifications are independent of the implementations extracted at build time.
CONTRACTS = (
    (
        "bin/matchplay/macro_plan.rs",
        "await_cover",
        "(occupied && covered) || (occupied && finishing && funded)",
    ),
    (
        "bin/matchplay/operations.rs",
        "ready_for_wave",
        "not (engaged || (not idle && not assembling))",
    ),
    (
        "bin/matchplay/operations/contact.rs",
        "keep_guard",
        "not (contact || not idle || not local || not (ltb tick deadline))",
    ),
    (
        "bin/matchplay/operations/routes.rs",
        "lower_depot",
        "not (imminent || (not transit && (not clear || not requested)))",
    ),
    (
        "bin/matchplay/flight.rs",
        "may_lift",
        "not (anti_air || not backup || not losing || not hit || not idle)",
    ),
    (
        "bin/matchplay/operations/intercept.rs",
        "dispatch",
        "not ((not local || not supported) && (not assembled || not timely))",
    ),
    (
        "defense/spacing.rs",
        "may_resume",
        "(not protected && attack_move) || (not protected && at_origin)",
    ),
    (
        "defense/spacing.rs",
        "can_kite",
        "not (not longer_reach || (not keeps_pace && not covered && not losing_alone) || busy || not reloading)",
    ),
    (
        "bin/matchplay/macro_plan.rs",
        "prioritize_speed",
        "(book && gas) || (gas && minerals && not saving && melee && ranged)",
    ),
    (
        "bin/matchplay/operations/watch.rs",
        "reassemble",
        "not (front_ready || threatened)",
    ),
    (
        "bin/matchplay/operations/watch.rs",
        "keep_reserve",
        "away && (assembled || assigned) && free && capable",
    ),
    (
        "defense/mineral_support.rs",
        "may_redirect",
        "not (not attacking || brief || not ready || in_range)",
    ),
    (
        "defense/mineral_support.rs",
        "rotate_defender",
        "not (brief || not attacking || not reloading || not hit)",
    ),
    (
        "defense/mineral_support.rs",
        "approaching_line",
        "near_patch && safe && melee && closing",
    ),
    (
        "bin/matchplay/operations/flank.rs",
        "needs_detour",
        "melee && crosses && overlap && not near_home",
    ),
    (
        "bin/matchplay/natural.rs",
        "may_extend",
        "not (not defended || threatened || opening || ltb workers needed)",
    ),
    (
        "bin/matchplay/siege_mode.rs",
        "may_retarget",
        "not (not loaded || queued || not idle_or_attack)",
    ),
    (
        "bin/matchplay/operations/zones.rs",
        "may_stop",
        "not (not blocked || not owned || exposed)",
    ),
    (
        "bin/matchplay/support_tech.rs",
        "reserve_tank_gas",
        "not (not factory || not committed || threatened)",
    ),
    (
        "bin/matchplay/operations/retreat.rs",
        "break_off",
        "not (not losing || shot || covered || not survives)",
    ),
    (
        "bin/matchplay/operations.rs",
        "initial_assault_ready",
        "not (has_melee && not nearby_ranged)",
    ),
    (
        "bin/matchplay/support_tech.rs",
        "save_for_support",
        "not (not basic || not advanced || threatened)",
    ),
    (
        "bin/matchplay/macro_plan.rs",
        "parallel_purchase",
        "not (not ready || not blocked || not funded || pending)",
    ),
    (
        "books/transitions.rs",
        "release_proxy",
        "not (placed || not proxy || not build)",
    ),
    (
        "defense/mineral_support.rs",
        "keep_mining",
        "not (hazard || not survives || (not moving && not shielded))",
    ),
    (
        "defense.rs",
        "activate_beam",
        "not (active || not funded || not reachable || committed)",
    ),
    (
        "local/mining/gas.rs",
        "resume_gas",
        "not (not idle || not carrying || reserved || pending)",
    ),
    (
        "bin/matchplay/macro_plan.rs",
        "defer_supply",
        "not (not finishing || not sufficient || threatened)",
    ),
    (
        "defense.rs",
        "keep_crossing",
        "not (not active || not outside || not survives)",
    ),
    (
        "bin/matchplay/operations/guard.rs",
        "release_escort",
        "not (not partner && not covered)",
    ),
    (
        "bin/matchplay/battery.rs",
        "redirect_pylon",
        "not (spent || pending || covered)",
    ),
    (
        "bin/matchplay/battery.rs",
        "build_battery",
        "not (not tech || not power || ordered || built)",
    ),
    (
        "bin/matchplay/chrono.rs",
        "may_boost",
        "not (not training || not powered || buffed || pending)",
    ),
    (
        "bin/matchplay/macro_plan.rs",
        "prioritize_pair",
        "not (not capacity || not tech || not funded)",
    ),
    (
        "bin/matchplay/operations/guard.rs",
        "stage_guard",
        "not (not idle || fighting || not capable || arrived)",
    ),
    (
        "bin/matchplay/operations/guard.rs",
        "lend_guards",
        "not (threatened || not staffed || not expanding)",
    ),
    (
        "bin/matchplay/operations/objective.rs",
        "maintain_attack",
        "not (not supported || not workers || unsupported || not viable)",
    ),
    (
        "bin/matchplay/pool.rs",
        "select_pool",
        "not (not automatic || not zerg || not declared_protoss)",
    ),
    (
        "defense/skirmish.rs",
        "may_break_chase",
        "not (not unit_attack || not mobile || shared || queued)",
    ),
    (
        "defense/intercept.rs",
        "eligible_target",
        "(same || on_structure) && (keep_worker || not queued) && (not keep_worker || (worker && same))",
    ),
    (
        "owm/aggression.rs",
        "retain_rush",
        "(observed && not peaceful) || (previous && not peaceful)",
    ),
    (
        "bin/matchplay/strategy.rs",
        "allow_replacement_delay",
        "not (not enabled || not capped || not reinforcing || not one_short || threatened)",
    ),
    (
        "engagement.rs",
        "end_raid",
        "defended && not (finish || killed) && at_risk",
    ),
    (
        "defense/intercept.rs",
        "can_intercept",
        "not (finish || not threatened || not safe_step)",
    ),
    (
        "bin/matchplay/operations.rs",
        "admit_reinforcement",
        "not (not member && not enough_fresh)",
    ),
    (
        "bin/matchplay/pool.rs",
        "release_cap",
        "not (ltb tick deadline) || (started && expanded && not (ltb tick pivot))",
    ),
    (
        "bin/matchplay/pool.rs",
        "must_defend",
        "workers || cannons || unsafe_now || late_rush",
    ),
    (
        "bin/matchplay/operations.rs",
        "continue_wave",
        "ltb 0 supply_halves && (active || (not (ltb supply_halves required_halves) && not (ltb tick earliest_tick)))",
    ),
    ("owm/contacts.rs", "keep_contact", "not dead && not (ltb limit age)"),
    (
        "defense.rs",
        "better_supported",
        "ltb proposed current",
    ),
    (
        "defense.rs",
        "defer_shot",
        "not (armed || lethal || not minimum_only)",
    ),
    (
        "defense.rs",
        "hold_aim",
        "weaker && active && reachable && armed && reloading",
    ),
    (
        "arbitration.rs",
        "can_recall",
        "capable && not engaged && (outbound || idle)",
    ),
    (
        "bin/matchplay/natural.rs",
        "awaiting_defense",
        "(combatant && not defended) || (previous && not defended)",
    ),
    (
        "bin/matchplay/natural.rs",
        "may_save",
        "not (not eligible || funded || not within_window || not defended || committed)",
    ),
    (
        "bin/matchplay/natural.rs",
        "release_claim",
        "(builder_dead || matching_error) && not pending && not complete",
    ),
    (
        "bin/matchplay/macro_plan.rs",
        "first_site_due",
        "not (ltb 0 completed || (ltb supply trigger && ltb workers target))",
    ),
    (
        "bin/matchplay/natural.rs",
        "allow_natural",
        "staffed && safe && available && approved && not (ltb bank cost)",
    ),
    (
        "economy/combat_production.rs",
        "prefer_advanced",
        "idle && not (ltb gas needed) && not (ltb free supply)",
    ),
    (
        "bin/matchplay/operations.rs",
        "continue_assault",
        "alive && (assembled || active)",
    ),
    (
        "defense/mineral_support.rs",
        "contact_shot",
        "not hit && survives && adjacent && covered",
    ),
    (
        "economy/larva.rs",
        "guard_larva",
        "capped && saturated && deficit && below",
    ),
    (
        "economy/workers.rs",
        "worker_slot_allowed",
        "(available && not preserve) || (available && not bare)",
    ),
    (
        "economy/larva.rs",
        "replace_drone_with_guard",
        "denied && affordable && deficit && below && staffed",
    ),
    (
        "bin/opening/build_order.rs",
        "request_workers",
        "not (ltb observed expected) && ltb observed target",
    ),
    (
        "economy/combat_production.rs",
        "can_train_batch",
        "(repeat || not completed) && not pending && not claimed",
    ),
    (
        "defense/mineral_support.rs",
        "can_assist",
        "mining && not loaded && ready && not escaping && safe",
    ),
    ("arbitration.rs", "can_append", "primary_allows && chain_allows && not blocked"),
    ("engagement.rs", "released", "prior || (selected && admitted && accepted)"),
    ("engagement.rs", "reload_step", "reloading && exposed && not busy && not hazard"),
    (
        "defense/splash.rs",
        "safer_shot",
        "armed && reachable && ltb alternative current",
    ),
)


def extract(source, name, formula):
    matches = re.findall(
        rf"^(pub fn {name}\([^(){{}}]+\) -> bool) (\{{[^{{}}]*\}})$",
        source,
        re.MULTILINE,
    )
    if len(matches) != 1:
        raise ValueError(f"expected one simple public function for {name}")
    signature, body = matches[0]
    return f"#[total]\n{signature}\n    ensures {{ result ≡ ({formula}) }}\n{body}\n"


def owned_directory(path, marker_name):
    marker = path / marker_name
    if path.is_symlink() or (
        path.exists() and (marker.is_symlink() or not marker.is_file())
    ):
        raise ValueError(
            f"choose a fresh external directory for the proof build, got {path}"
        )
    return marker


def prepare(work, checkout):
    marker = owned_directory(work, ".mothman-rattle")
    for name in (
        ".bazelversion",
        "MODULE.bazel",
        "BUILD.bazel",
        "proofs",
        "proofs/Lib.antt",
        "src",
        "src/lib.rt",
    ):
        if (work / name).is_symlink():
            raise ValueError(
                f"refusing to replace redirected proof input: {work / name}"
            )
    program = "\n".join(
        extract((SOURCE / file).read_text(), name, formula)
        for file, name, formula in CONTRACTS
    )
    work.mkdir(parents=True, exist_ok=True)
    marker.touch()
    (work / ".bazelversion").write_text("9.3.1\n")
    (work / "proofs").mkdir(exist_ok=True)
    (work / "src").mkdir(exist_ok=True)
    (work / "MODULE.bazel").write_text(
        'bazel_dep(name = "rattle")\n'
        f'local_path_override(module_name = "rattle", path = {json.dumps(str(checkout))})\n'
    )
    (work / "BUILD.bazel").write_text(
        'load("@rattle//bazel:rules.bzl", "rattle_library")\n'
        'rattle_library(name = "orders", deps = ["@rattle//library/std"])\n'
    )
    (work / "proofs/Lib.antt").write_text(
        "from RattleGenerated.Prelude use ThisTarget\n"
        "mod proofs ⦃this_target : ThisTarget⦄ where\n\n"
        "pub from Rattle.core.specs.Lemmas.Auto use auto as default_tactic\n"
    )
    (work / "src/lib.rt").write_text(program)


def build(bazel, checkout, work, cache, jobs):
    # Bazel otherwise derives an output base from the workspace path, even
    # when all proof runs share the same output user root.
    output = cache / "mothman-rattle-output"
    with ExitStack() as locks:
        # Protect both Bazel's shared state and the generated inputs. Lock
        # directories in a fixed order, including when work.parent == cache.
        for directory in sorted({work.parent, cache}):
            directory.mkdir(parents=True, exist_ok=True)
            fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY)
            locks.callback(os.close, fd)
            fcntl.flock(fd, fcntl.LOCK_EX)
        marker = owned_directory(output, ".mothman-rattle-output")
        prepare(work, checkout)
        output.mkdir(exist_ok=True)
        marker.touch()
        subprocess.run(
            [
                bazel,
                "--batch",
                "--ignore_all_rc_files",
                f"--output_user_root={cache}",
                f"--output_base={output}",
                "build",
                f"--jobs={jobs}",
                ":orders",
            ],
            cwd=work,
            check=True,
        )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "checkout", type=Path, help="Rattle directory containing build/rattle"
    )
    parser.add_argument(
        "work", type=Path, help="dedicated proof directory outside the repository"
    )
    parser.add_argument("--bazel", default="bazel")
    parser.add_argument(
        "--cache",
        type=Path,
        help="external cache to reuse across proof work directories",
    )
    parser.add_argument("--jobs", type=int, default=6)
    args = parser.parse_args()
    checkout, work = args.checkout.resolve(), args.work.resolve()
    if not (checkout / "build/rattle").is_file():
        parser.error("build Rattle in the specified checkout first")
    if work.is_relative_to(SOURCE.parents[2]) or args.jobs < 1:
        parser.error("use an external work directory and a positive job count")
    cache = (args.cache or Path.home() / "sc2-local-arena/rattle-cache").resolve()
    if (
        cache.is_relative_to(SOURCE.parents[2])
        or cache.is_relative_to(work)
        or work.is_relative_to(cache)
    ):
        parser.error("use a separate external cache")
    build(args.bazel, checkout, work, cache, args.jobs)


if __name__ == "__main__":
    main()
