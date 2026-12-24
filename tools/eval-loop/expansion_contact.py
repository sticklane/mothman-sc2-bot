"""Replay 5230246. Test actual Terran construction under two attack orders."""

import argparse
import json
from collections import Counter
from math import dist
from pathlib import Path

from assault_study import frames, replay
from native_duel import run_duel, validate_front_evidence
from native_opening import resolve_map, sha256

MAP = "MagannathaAIE_v2.SC2Map"
HOME = [141.5, 38.5]
SITE = [117.5, 28.5]
LIMIT = 4480
RECOVERY_LIMIT = 5376
# First player-vision sample with a Zergling at 3296. Guest orders at
# 3317, 3333 and 3345 targeted the new hall. Spawn points and the single
# synchronized order are approximations. Keep the real economy and army.
WAVES = {
    "contact": [(3296, 8, 116, 34)],
    "early": [(3120, 8, 116, 34)],
    "late": [(3616, 8, 116, 34)],
    "heavy": [(3296, 12, 116, 34)],
    "heavy-late": [(3408, 12, 116, 34)],
    "eleven": [(3296, 11, 116, 34)],
    "advance": [(3256, 8, 116, 39)],
    "advance-early": [(3080, 8, 116, 39)],
    "pair": [(3256, 2, 116, 39)],
    "split": [(3256, 4, 116, 39), (3384, 4, 107, 30)],
    "main": [(3256, 8, 135, 43)],
}


def scenario(case):
    front = [
        {
            "tick": t,
            "ally": False,
            "kind": 105,
            "count": n,
            "dx": x - HOME[0],
            "dy": y - HOME[1],
        }
        for t, n, x, y in WAVES[case]
    ]
    spec = {
        "home": HOME,
        "natural": SITE if case != "main" else [141.5, 39.5],
        "focus": False,
        "advance": True,
        "waves": [],
        "front": front,
    }
    if case in {"contact", "early", "late", "heavy", "heavy-late", "eleven"}:
        spec["attack_base"] = True
    return spec


def outcome(buildings, side):
    # A rebuild or an abandoned foundation must not count as a hold.
    site = min(
        (
            b
            for b in buildings
            if b[1] == side and b[2] == "CommandCenter" and dist(b[3:5], SITE) < 1
        ),
        key=lambda b: b[0],
        default=None,
    )
    if site is None:
        raise ValueError("expected a natural expansion")
    return {
        "start": site[0],
        "complete": site[5],
        "lost": site[6],
        "held": site[5] is not None and site[6] is None,
    }


def review(path, case, *, recovery=False):
    m = json.loads(path.read_bytes())
    host, guest = m["host"], m["guest"]
    spec = scenario(case)
    raid = path.with_suffix(".raid")
    if (
        json.loads(raid.read_bytes()) != spec
        or not sha256(raid) == host["raid_sha256"] == guest["raid_sha256"]
        or host["map"] != MAP
        or host["map_sha256"] != guest["map_sha256"]
        or host["race"] != "Terran"
        or guest["race"] != "Zerg"
        or host["opponent_binary_sha256"] != guest["binary_sha256"]
        or guest["opponent_binary_sha256"] != host["binary_sha256"]
        or not host["seed"] == guest["seed"] == 6791
        or not host["end_tick"]
        == guest["end_tick"]
        == (RECOVERY_LIMIT if recovery else LIMIT)
        or not host["gas"]
        or not host["expand"]
        or not host.get("wait_for_support")
        or not isinstance(host.get("support_tech"), dict)
    ):
        raise ValueError("unexpected launch or changed raid inputs")
    evidence = guest["raid"]
    validate_front_evidence(
        evidence,
        spec["front"],
        advance=True,
        attack_base=spec.get("attack_base", False),
    )
    game = replay(host)
    cc = outcome(game["buildings"], host["player_id"])
    samples = frames(host)
    first = next(
        r for r in samples if any(u[1] and u[2] == 105 for u in r.get("units", ()))
    )
    if cc["start"] >= first["tick"]:
        raise ValueError("contact preceded construction")
    hall = next(
        u[0]
        for u in first["units"]
        if not u[1] and u[2] == 18 and dist(u[3:5], SITE) < 1
    )
    if any(target != hall for _, _, target in evidence.get("base_targets", [])):
        raise ValueError("attack targeted a different base")
    order = next(
        (
            r["tick"]
            for r in samples
            if r["tick"] >= first["tick"]
            and any(
                c["code"] == 1
                and c["ability"] == 23
                and any(
                    u[0] in c["tags"] and not u[1] and u[2] in (48, 49)
                    for u in r.get("units", ())
                )
                for c in r["commands"]
            )
        ),
        None,
    )
    deaths = Counter(k[2] for k in game["kills"] if k[1] == host["player_id"])
    diff = host.get("shadow", {}).get("first_difference")
    return dict(
        case=case,
        end=host["end_tick"],
        hall=hall,
        interventions=[
            (r["tick"], c["ability"], c["tags"])
            for r in samples
            for c in r["commands"]
            if c["target"] == hall and c["code"] == 1 and c["ability"] in (1, 316)
        ],
        **cc,
        visible=first["tick"],
        attack=order,
        changed=diff["tick"] if diff else None,
        workers=deaths["SCV"],
        combat=deaths["Marine"] + deaths["Reaper"],
        losses=deaths,
        rejected=host["stats"]["rejected"],
        delayed_errors=host["stats"]["delayed_errors"],
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ["arena", "binary", "raider", "out"]:
        parser.add_argument(arg, type=Path)
    parser.add_argument("case", choices=WAVES)
    parser.add_argument("--shadow", type=Path)
    parser.add_argument(
        "--recovery",
        action="store_true",
        help="observe repairs and rebuilding through loop 5376",
    )
    args = parser.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)
    path = args.out / (args.case + ".json")
    raid = path.with_suffix(".raid")
    if any(path.with_suffix(s).exists() for s in (".json", ".raid", ".SC2Replay")):
        parser.error("use a fresh output location for this case")
    raid.write_text(json.dumps(scenario(args.case)))
    m = run_duel(
        args.binary,
        resolve_map(args.arena, MAP),
        host_race="Terran",
        guest_race="Zerg",
        seed=6791,
        loop_limit=RECOVERY_LIMIT if args.recovery else LIMIT,
        gas=True,
        expand=True,
        host_support=True,
        study_from=4,
        raid=raid,
        guest_binary=args.raider,
        replay=path.with_suffix(".SC2Replay"),
        shadow=args.shadow,
    )
    path.write_text(json.dumps(m))
    print(json.dumps(review(path, args.case, recovery=args.recovery)))


if __name__ == "__main__":
    main()
