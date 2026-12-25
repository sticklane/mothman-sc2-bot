"""Run a frozen native opening against the local SC2 drill image."""

import argparse
import hashlib
import importlib.util
import json
import math
import os
import subprocess
import uuid
from pathlib import Path

from branch_drill import IMAGE, MAP

SC2_HOME = "/root/StarCraftII"
SC2 = f"{SC2_HOME}/Versions/Base75689/SC2_x64"
PORT = "5001"
BINARY = "/opening"
DEFAULT_ALTERNATIVE = "assess"
STUDY_ALTERNATIVES = (
    DEFAULT_ALTERNATIVE,
    "skirmish",
    "reinforce",
    "passive",
    "split-fire",
    "ranged-volley",
    "skip-duplicates",
    "focus-fire",
    "bonus-fire",
    "idle-attack-move",
    "covered-withdrawal",
    "exposed-volley",
    "exposed-withdrawal",
    "steady-fire",
    "stop-on-loss",
    "assess-raid",
    "break-off",
    "intercept",
    "coordinated-fire",
)
RUN_OPENING = """
set -eu
scratch=$(mktemp -d)
"$1" -listen 127.0.0.1 -port "$2" -dataDir "$PWD" -displayMode 0 -tempDir "$scratch" >/dev/null 2>&1 &
engine=$!
cleanup() {
    kill "$engine" 2>/dev/null || :
    wait "$engine" 2>/dev/null || :
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
shift
/opening "$@"
"""


def resolve_map(arena_dir, name):
    if (
        Path(name).name != name
        or not name.endswith(".SC2Map")
        or any(char in name for char in (":", "\\", "\x00"))
    ):
        raise ValueError("expected an SC2Map basename within arena/maps")
    maps = (arena_dir / "maps").resolve()
    path = (maps / name).resolve()
    if path.parent != maps:
        raise ValueError("SC2 map resolves outside arena/maps")
    return path


def sha256(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def verify_models(folder):
    tools = Path(__file__).resolve().parent
    repo_tool = (
        tools.parent.parent / "crates" / "mothman" / "tools" / "freeze_models.py"
    )
    verifier = repo_tool if repo_tool.is_file() else tools / "freeze_models.py"
    spec = importlib.util.spec_from_file_location("freeze_models", verifier)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module.verify(folder)


def verify_shadow_prices(rows, *, has_potential, trace):
    for row in rows:
        if not isinstance(row, dict):
            raise TypeError(f"invalid {trace} row")
        if has_potential:
            prices = row.get("shadow_prices")
            if (
                not isinstance(prices, list)
                or len(prices) != 5
                or not all(
                    type(price) is int
                    or (type(price) is float and math.isfinite(price))
                    for price in prices
                )
            ):
                raise ValueError(f"invalid {trace} shadow prices")
        elif "shadow_prices" in row:
            raise ValueError(f"unexpected {trace} shadow prices")


def run_opening(
    binary,
    map_path,
    race,
    seed,
    caps,
    timeout,
    fronts=0,
    site=None,
    active=None,
    policy="defend",
    gap=4,
    forces=(2, 3),
    observe_until=0,
    formation=None,
    study=None,
    first_supply=False,
    *,
    alternative=DEFAULT_ALTERNATIVE,
    recover_workers=False,
    first_production=False,
    first_army=False,
    second_army=False,
    forecast_supply=False,
    shadow_models=None,
    respond_to_deficit=False,
    queen=False,
    pool_first=False,
    contact_assist=False,
    raid=None,
    raid_at=None,
    approach=False,
):
    if pool_first and (not queen or raid_at is None):
        raise ValueError("--pool-first requires --queen and --raid-at")
    if raid_at is not None:
        if type(raid_at) is not int or not 0 < raid_at <= 4096 or raid_at % 4:
            raise ValueError(
                "--raid-at requires a positive loop divisible by 4 and at most 4096"
            )
        if race != "Zerg" or not second_army or raid is None:
            raise ValueError("--raid-at requires --race Zerg, --second-army and --raid")
        if forecast_supply or respond_to_deficit:
            raise ValueError(
                "--raid-at excludes --forecast-supply and --respond-to-deficit"
            )
    if queen and not (race == "Zerg" and second_army and raid is not None):
        raise ValueError("--queen requires --race Zerg, --second-army and --raid")
    if queen and (forecast_supply or respond_to_deficit):
        raise ValueError("--queen excludes --forecast-supply and --respond-to-deficit")
    if contact_assist and (raid is None or policy != "assist"):
        raise ValueError("--contact-assist requires --raid and --policy assist")
    if respond_to_deficit and not (
        raid is not None
        and second_army
        and shadow_models is not None
        and race == "Zerg"
    ):
        raise ValueError(
            "--respond-to-deficit requires --raid, --second-army, --shadow-models and --race Zerg"
        )
    if shadow_models is not None and not second_army:
        raise ValueError("--shadow-models requires --second-army")
    if forecast_supply and not second_army:
        raise ValueError("forecast supply requires --second-army")
    if second_army:
        if (
            observe_until
            or fronts
            or site is not None
            or active is not None
            or formation is not None
            or study is not None
            or (raid is None and policy != "defend")
            or gap != 4
            or tuple(forces) != (2, 3)
        ):
            raise ValueError(
                "second army excludes custom encounters and observation horizons"
            )
        first_army = True
        recover_workers = True
    if alternative not in STUDY_ALTERNATIVES:
        raise ValueError(f"unsupported native study alternative {alternative!r}")
    if alternative != DEFAULT_ALTERNATIVE and study is None:
        raise ValueError("a native study alternative requires --study")
    if approach and raid is None:
        raise ValueError("approach requires --raid")
    if policy in ("assist", "assist-skirmish") and raid is None:
        raise ValueError(f"{policy} requires --raid")
    if raid is not None:
        if (
            len(raid) != 2
            or any(type(n) is not int for n in raid)
            or not 0 < raid[0] < 2**32
            or not 1 <= raid[1] <= 5
            or observe_until
            or policy not in ("defend", "passive", "assist", "assist-skirmish")
        ):
            raise ValueError(
                "raid requires a ground attacker type, 1 to 5 units and a fixed horizon"
            )
        first_army = True
    first_production = first_production or first_army
    first_supply = first_supply or first_production
    if recover_workers and not first_supply:
        raise ValueError("worker recovery requires --first-supply")
    if first_supply and (fronts or study is not None or formation is not None):
        raise ValueError("first supply requires a normal starting army")
    if not binary.is_file() or not os.access(binary, os.X_OK):
        raise ValueError(f"expected an executable frozen binary at {binary}")
    if not map_path.is_file():
        raise ValueError(f"missing SC2 map {map_path}")
    if any(":" in str(path) for path in (binary, map_path)):
        raise ValueError("mount source paths cannot contain colons")
    model_mounts = []
    model_digests = None
    if shadow_models is not None:
        shadow_models = Path(shadow_models).resolve()
        if ":" in str(shadow_models):
            raise ValueError("mount source paths cannot contain colons")
        model_digests = verify_models(shadow_models)
        for name in sorted(model_digests):
            model = f"{name}.bin"
            model_mounts.extend(["-v", f"{shadow_models / model}:/{model}:ro"])
    digest = sha256(binary)
    map_digest = sha256(map_path) if raid is not None or second_army else None
    name = f"mothman-opening-{uuid.uuid4().hex}"
    command = [
        "podman",
        "run",
        "--rm",
        "--name",
        name,
        "--network",
        "none",
        "--pull=never",
        "--workdir",
        SC2_HOME,
        "--entrypoint",
        "/bin/sh",
        "-v",
        f"{binary}:{BINARY}:ro",
        "-v",
        f"{map_path}:{SC2_HOME}/Maps/{MAP}:ro",
        *model_mounts,
        IMAGE,
        "-c",
        RUN_OPENING,
        "native-opening",
        SC2,
        PORT,
        MAP,
        race,
        str(seed),
        *map(str, caps),
        *(
            ["--formation", json.dumps(formation, separators=(",", ":"))]
            if formation is not None
            else []
        ),
        *(
            ["--study", json.dumps(study, separators=(",", ":"))]
            if study is not None
            else []
        ),
        *(["--alternative", alternative] if alternative != DEFAULT_ALTERNATIVE else []),
        *(["--recover-workers"] if recover_workers else []),
        *(["--first-supply"] if first_supply else []),
        *(["--first-production"] if first_production else []),
        *(["--first-army"] if first_army else []),
        *(["--second-army"] if second_army else []),
        *(["--forecast-supply"] if forecast_supply else []),
        *(["--shadow-models"] if shadow_models is not None else []),
        *(["--respond-to-deficit"] if respond_to_deficit else []),
        *(["--queen"] if queen else []),
        *(["--pool-first"] if pool_first else []),
        *(["--contact-assist"] if contact_assist else []),
        *(["--raid", *map(str, raid)] if raid is not None else []),
        *(["--raid-at", str(raid_at)] if raid_at is not None else []),
        *(["--approach"] if approach else []),
        *(["--fronts", str(fronts)] if fronts else []),
        *(["--site", str(site)] if site else []),
        *(["--active-site", str(active)] if active else []),
        *(["--policy", policy] if policy != "defend" else []),
        *(["--gap", str(gap)] if gap != 4 else []),
        *(["--forces", *map(str, forces)] if tuple(forces) != (2, 3) else []),
        *(["--observe-until", str(observe_until)] if observe_until else []),
    ]
    try:
        result = subprocess.run(
            command,
            check=True,
            timeout=timeout,
            stdout=subprocess.PIPE,
            text=True,
        )
    except (subprocess.TimeoutExpired, KeyboardInterrupt):
        try:
            subprocess.run(
                ["podman", "rm", "--force", name],
                timeout=15,
                check=False,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
        except (OSError, subprocess.TimeoutExpired):
            pass
        raise
    report = json.loads(result.stdout)
    if not isinstance(report, dict):
        raise TypeError("native opening must report a JSON object")
    if raid_at is not None:
        if any(
            type(report.get(key)) is not int or report[key] != raid_at
            for key in ("raid_at", "completed")
        ):
            raise ValueError(
                "native opening must report the exact --raid-at loop in raid_at and completed"
            )
    elif "raid_at" in report:
        raise ValueError("unexpected raid_at report without --raid-at")
    if queen:
        queen_report = report.get("queen")
        if (
            not isinstance(queen_report, dict)
            or type(queen_report.get("kind")) is not int
            or queen_report["kind"] != 126
            or any(
                type(queen_report.get(key)) is not int or queen_report[key] <= 0
                for key in ("count", "minerals", "supply_halves")
            )
            or any(
                key not in queen_report
                or (
                    queen_report[key] is not None
                    and (type(queen_report[key]) is not int or queen_report[key] < 0)
                )
                for key in ("producer", "accepted", "observed", "completed")
            )
        ):
            raise ValueError("native opening must report a Queen production batch")
    elif "queen" in report:
        raise ValueError("unexpected queen report without --queen")
    if pool_first:
        if report.get("pool_first") is not True:
            raise ValueError("native opening must report pool_first true")
    elif "pool_first" in report:
        raise ValueError("unexpected pool_first report without --pool-first")
    if contact_assist:
        if report.get("contact_assist") is not True:
            raise ValueError("native opening must report contact_assist true")
    elif "contact_assist" in report:
        raise ValueError("unexpected contact_assist report without --contact-assist")
    if sha256(binary) != digest:
        raise ValueError("frozen binary changed while the opening ran")
    if map_digest is not None:
        if sha256(map_path) != map_digest:
            raise ValueError("SC2 map changed while the opening ran")
        report.update(map=map_path.name, map_sha256=map_digest)
    if shadow_models is not None:
        if verify_models(shadow_models) != model_digests:
            raise ValueError("shadow models changed while the opening ran")
        if not isinstance(report.get("shadow"), list) or not report["shadow"]:
            raise ValueError("native opening must report a nonempty shadow list")
        report["model_sha256"] = model_digests
    if isinstance(report.get("shadow"), list):
        verify_shadow_prices(
            report["shadow"],
            has_potential=model_digests is not None and "potential" in model_digests,
            trace="opening",
        )
    return {**report, "binary_sha256": digest}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--map", default=MAP, help="SC2Map basename within arena/maps")
    parser.add_argument("--seed", type=int, required=True)
    parser.add_argument(
        "--race", choices=("Terran", "Zerg", "Protoss", "Random"), required=True
    )
    parser.add_argument(
        "--caps", nargs=3, type=int, metavar=("APM", "EPM", "BURST"), required=True
    )
    parser.add_argument(
        "--arena-dir", type=Path, default=Path.home() / "sc2-local-arena"
    )
    parser.add_argument(
        "--timeout", type=int, default=180, help="maximum run time in seconds"
    )
    parser.add_argument(
        "--first-supply",
        action="store_true",
        help="Complete the first provider and a worker beyond the starting cap",
    )
    parser.add_argument(
        "--first-production",
        action="store_true",
        help="Complete first supply, the first production site and the initial worker cap increase",
    )
    parser.add_argument(
        "--first-army",
        action="store_true",
        help="Use normal production to complete a Marine, Zealot or Zergling pair",
    )
    parser.add_argument(
        "--second-army",
        action="store_true",
        help="Complete a second normal army train and recover idle workers",
    )
    parser.add_argument(
        "--forecast-supply",
        action="store_true",
        help="Forecast supply during --second-army",
    )
    parser.add_argument(
        "--shadow-models", type=Path, help="Verified model folder for --second-army"
    )
    parser.add_argument(
        "--respond-to-deficit",
        action="store_true",
        help="Enable the Zerg Larva deficit response during a second-army raid with shadow models",
    )
    parser.add_argument(
        "--queen", action="store_true", help="Train a Queen for a Zerg second-army raid"
    )
    parser.add_argument(
        "--pool-first",
        action="store_true",
        help="Open with a Spawning Pool before the natural",
    )
    parser.add_argument(
        "--contact-assist",
        action="store_true",
        help="Enable contact-based worker support in assist raids",
    )
    parser.add_argument(
        "--raid",
        type=int,
        nargs=2,
        metavar=("UNIT_TYPE", "COUNT"),
        help="Run a mineral-line raid after the first army (448 loops, or 1344 with --second-army)",
    )
    parser.add_argument(
        "--raid-at",
        type=int,
        metavar="LOOP",
        help="Start a Zerg second-army raid at an exact loop",
    )
    parser.add_argument(
        "--approach", action="store_true", help="Start the raid at an approach point"
    )
    parser.add_argument("--fronts", type=int, choices=range(6), default=0)
    parser.add_argument(
        "--site",
        type=int,
        choices=range(1, 6),
        help="Isolate the selected site from the five-front layout",
    )
    parser.add_argument(
        "--active-site",
        type=int,
        choices=range(1, 6),
        help="Command just this group while keeping all encounters on the map",
    )
    parser.add_argument(
        "--policy",
        choices=(
            "defend",
            "assist",
            "assist-skirmish",
            "withdraw",
            "volley-exit",
            *STUDY_ALTERNATIVES,
        ),
        default="defend",
    )
    parser.add_argument(
        "--gap",
        type=int,
        choices=range(3, 8),
        default=4,
        help="Requested center spacing in tiles",
    )
    parser.add_argument(
        "--forces",
        nargs=2,
        metavar=("DEFENDERS", "RAIDERS"),
        type=int,
        choices=range(1, 6),
        default=[2, 3],
    )
    parser.add_argument(
        "--observe-until",
        type=int,
        help="Continue after worker completion up to this game loop",
    )
    parser.add_argument(
        "--formation",
        type=Path,
        help="Replay-relative unit formation from mine_formations.py",
    )
    parser.add_argument(
        "--recover-workers",
        action="store_true",
        help="Return idle workers to minerals after production or construction",
    )
    args = parser.parse_args()
    if args.second_army and args.observe_until is not None:
        parser.error("--second-army excludes --observe-until")
    if args.observe_until is None:
        args.observe_until = 0
    if args.formation and (not args.fronts or args.gap != 4 or args.forces != [2, 3]):
        parser.error("--formation requires fronts and sets force counts and spacing")
    limit = (
        4000
        if args.first_army or args.first_production
        else 1800
        if args.first_supply
        else 560
    )
    if args.observe_until % 4 or not 0 <= args.observe_until <= limit:
        parser.error(f"--observe-until requires a multiple of four up to {limit}")
    if not args.fronts and args.forces != [2, 3]:
        parser.error("--forces requires a front")
    if not args.fronts and (
        (args.policy != "defend" and not args.raid) or args.gap != 4
    ):
        parser.error("a policy or gap requires at least one encounter")
    if args.active_site and (args.site or args.active_site > args.fronts):
        parser.error("--active-site requires a deployed site and excludes --site")
    if args.site and args.fronts != 1:
        parser.error("--site requires --fronts 1")
    if not 0 < args.seed < 2**32 or min(args.caps) <= 0 or args.timeout <= 0:
        parser.error(
            "expected a positive uint32 seed, positive caps, and a positive timeout"
        )
    try:
        report = run_opening(
            args.binary.resolve(),
            resolve_map(args.arena_dir, args.map),
            args.race,
            args.seed,
            args.caps,
            args.timeout,
            args.fronts,
            args.site,
            args.active_site,
            args.policy,
            args.gap,
            args.forces,
            args.observe_until,
            json.loads(args.formation.read_text()) if args.formation else None,
            first_supply=args.first_supply,
            first_production=args.first_production,
            first_army=args.first_army,
            second_army=args.second_army,
            forecast_supply=args.forecast_supply,
            shadow_models=args.shadow_models,
            respond_to_deficit=args.respond_to_deficit,
            queen=args.queen,
            pool_first=args.pool_first,
            contact_assist=args.contact_assist,
            raid=args.raid,
            raid_at=args.raid_at,
            approach=args.approach,
            recover_workers=args.recover_workers,
        )
    except (OSError, TypeError, ValueError, subprocess.SubprocessError) as error:
        parser.exit(1, f"native opening: {error}\n")
    print(json.dumps(report))


if __name__ == "__main__":
    main()
