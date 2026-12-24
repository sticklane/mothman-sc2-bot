"""Check rebuilding, gas and mining under fire from a proxy on Ultralove."""

from collections import Counter

from front_drill import checked_front, run_cases

SETTINGS = {"arena": "UltraloveAIE_v2.SC2Map", "seed": 6791, "race": "Protoss"}
HOME = [42.5, 46.5]
CASES = ["site", "early", "flank", "single", "decoy"]


def scenario(key):
    # In 5231325 we saw the first Cannon start at 1824. It finished at
    # 2461. Debug spawns are complete and can be displaced by other units.
    front = []

    def place(kind, x, y, tick):
        front.append(
            {
                "kind": kind,
                "tick": tick,
                "ally": False,
                "count": 1,
                "dx": x - HOME[0],
                "dy": y - HOME[1],
            }
        )

    place(60, 40, 57, 1300)
    place(60, 48, 55, 1448)
    place(60, 38, 56, 1668)
    if key == "flank":
        place(66, 46, 55, 2460)
    elif key != "decoy":
        place(66, 43, 55, 1824 if key == "early" else 2460)
    if key in ("site", "early", "flank"):
        place(66, 38, 58, 2664)
        place(66, 36, 57, 2876)
    return {
        "front": front,
        "home": HOME,
        "natural": [43, 55],
        "focus": False,
        "waves": [],
    }


def score(game, side):
    buildings = [
        (t, k, x, y, done, dead)
        for t, s, k, x, y, done, dead, *_ in game["buildings"]
        if s == side
    ]
    cannons = [
        (t, x, y)
        for t, s, k, x, y, *_ in game["born"]
        if s != side and k == "PhotonCannon"
    ]
    losses = Counter(k for _, s, k, *_ in game["kills"] if s == side)
    first_loss = min(
        (t for t, s, k, *_ in game["kills"] if s == side and k == "Gateway"),
        default=None,
    )
    return {
        "cannons": cannons,
        "construction": buildings,
        "lost": dict(losses),
        "lost_foundations": dict(
            Counter(
                k
                for _, k, _, _, done, dead in buildings
                if done is None and dead is not None
            )
        ),
        "completed_replacements": [
            done
            for t, k, _, _, done, _ in buildings
            if first_loss is not None
            and t > first_loss
            and done is not None
            and k == "Gateway"
        ],
        "later_zealots": [
            t
            for t, s, k, *_ in game["born"]
            if first_loss is not None and t > first_loss and s == side and k == "Zealot"
        ],
    }


def review(path, limit, hashes):
    spec = scenario(path.stem)
    host, game, frames, _ = checked_front(
        path, limit, hashes, spec, rush=True, allow_terminal=True, **SETTINGS
    )
    row = score(game, host["player_id"])
    if len(row["cannons"]) != sum(
        w["kind"] == 66 for w in spec["front"] if w["tick"] < game["end"]
    ):
        raise ValueError("missing spawned Photon Cannon")
    diff = host.get("shadow", {}).get("first_difference")
    units = frames[-1]["units"]
    row.update(
        case=path.stem,
        first_change=diff["tick"] if diff else None,
        end=game["end"],
        result=host["result"],
        workers=sum(not u[1] and u[2] == 84 for u in units),
        nexus_hp=[u[5] for u in units if not u[1] and u[2] == 59],
        assignments=[b["assigned"] for b in host["checkpoints"][-1]["bases"]]
        if host["checkpoints"] and host["checkpoints"][-1]["tick"] == game["end"]
        else None,
        minerals=host["score"]["collected_minerals"],
    )
    return row


if __name__ == "__main__":
    run_cases(
        __doc__,
        scenario,
        review,
        **SETTINGS,
        rush=True,
        cases=CASES,
        limits=[5600, 4256, 7392],
    )
