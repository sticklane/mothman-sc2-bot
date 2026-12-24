"""Measure construction and recovery under mobile attacks after a Protoss rush."""

from collections import Counter
from math import dist

from front_drill import checked_front, run_cases

SETTINGS = {
    "race": "Protoss",
    "rush": True,
    "seed": 6791,
    "arena": "PersephoneAIE_v4.SC2Map",
}
# 5228970 first lost a Core at (42, 38) to Interceptors. Compress the
# approach so the drill tests rebuilding while the original Nexus is alive.
CONTACT = 7040
ATTACKS = {
    "pair": (79, 2),
    "fleet": (79, 4),
    "ground": (74, 8),
    "patrol": (74, 2),
    "safe": (74, 0),
}
KINDS = {79: "Carrier", 74: "Stalker"}


def scenario(key):
    home = [37.5, 34.5]
    front = []

    def add(tick, kind, count, x, y):
        front.append(
            {
                "tick": tick,
                "kind": kind,
                "count": count,
                "dx": x - home[0],
                "dy": y - home[1],
                "ally": False,
            }
        )

    add(2784, 74, 5, 39, 137)
    add(4352, 74, 5, 39, 137)
    kind, count = ATTACKS[key]
    if count:
        xy = 42 if kind == 79 else 43
        add(CONTACT, kind, count, xy, xy)
    return {
        "home": home,
        "natural": [42, 38],
        "focus": False,
        "waves": [],
        "front": front,
    }


def recovery(game, side, start):
    buildings = [row for row in game["buildings"] if row[1] == side]
    lost = [
        (t, name, x, y)
        for _, _, name, x, y, _, t, *_ in buildings
        if t is not None and t >= start
    ]
    # The building tracker also records cancellations and destruction without
    # kill credit. Require an exact enemy kill at the observed site for both losses.
    credited = {
        (t, k, x, y)
        for t, owner, k, x, y, _, structure in game["kills"]
        if owner == side and structure
    }
    attempts = []
    for tick, _, name, x, y, done, gone, *_ in buildings:
        if tick < start:
            continue
        prior = [
            t
            for t, k, a, b in lost
            if t < tick and k == name and dist((x, y), (a, b)) <= 6
        ]
        repeated_kill = (gone, name, x, y) in credited and any(
            t < tick
            and k == name
            and dist((x, y), (a, b)) <= 6
            and (t, k, a, b) in credited
            for t, k, a, b in lost
        )
        attempts.append(
            {
                "tick": tick,
                "name": name,
                "site": [x, y],
                "repeat_enemy_kill": repeated_kill and done is None,
                "previous_loss": max(prior, default=None),
                "completed": done,
                "lost": gone,
            }
        )
    victims = Counter(
        name
        for tick, owner, name, *_ in game["kills"]
        if owner == side and tick >= start
    )
    failed = [a for a in attempts if a["completed"] is None and a["lost"] is not None]
    return {
        "attempts": attempts,
        "failures": len(failed),
        "repeated_enemy_kills": sum(a["repeat_enemy_kill"] for a in failed),
        "repeated_failures": sum(a["previous_loss"] is not None for a in failed),
        "losses": victims,
        "standing": Counter(
            name
            for _, _, name, _, _, done, gone, *_ in buildings
            if done is not None and gone is None
        ),
    }


def review(path, limit, hashes):
    host, game, _, _ = checked_front(
        path, limit, hashes, scenario(path.stem), allow_terminal=True, **SETTINGS
    )
    side = host["player_id"]
    spec = scenario(path.stem)
    if not any(
        owner == side
        and name == "CyberneticsCore"
        and done is not None
        and done <= CONTACT
        and (lost is None or lost >= CONTACT)
        for _, owner, name, _, _, done, lost, *_ in game["buildings"]
    ):
        raise ValueError("the opening never established a Core before the raid")
    for wave in spec["front"]:
        center = (spec["home"][0] + wave["dx"], spec["home"][1] + wave["dy"])
        actual = sum(
            0 <= t - wave["tick"] <= 4
            and owner == 3 - side
            and name == KINDS[wave["kind"]]
            and dist(center, (x, y)) <= 5
            for t, owner, name, x, y, *_ in game["born"]
        )
        if actual != wave["count"]:
            raise ValueError("attacker count or timing changed")
    return dict(
        case=path.stem,
        result=host["result"],
        end=game["end"],
        first_change=(host.get("shadow", {}).get("first_difference") or {}).get("tick"),
        **recovery(game, side, CONTACT),
    )


if __name__ == "__main__":
    run_cases(
        __doc__,
        scenario,
        review,
        cases=list(ATTACKS),
        limits=[11088, 9408, 13440],
        **SETTINGS,
    )
