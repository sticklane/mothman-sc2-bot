"""Select pro replay sides by the observed openings of the nine macro books."""

RACE = {"Hatchery": "Z", "CommandCenter": "T", "Nexus": "P"}
MISSING = float("inf")
RULES = {
    "PvP": "Two Gateways before Core before Nexus. Nexus starts by loop 3400.",
    "PvT": "Gateway and gas before Nexus before Core before Twilight. Nexus near "
    "19 supply by loop 2400. Twilight starts before Stargate or Robo and before loop 4600.",
    "PvZ": "Gateway and gas before Nexus before Core before Stargate. Nexus near "
    "19 supply by loop 2400. Stargate starts before Twilight or Robo and before loop 3900.",
    "TvP": "Barracks and gas before expansion before Factory by loop 4000. Expansion "
    "starts in loops 1700 to 2580, within 480 loops of the first Reaper birth.",
    "TvT": "Same Reaper expand prefix as TvP, with second Refinery after expansion "
    "and by loop 4000.",
    "TvZ": "Same Reaper expand prefix as TvP.",
    "ZvP": "Hatchery before Extractor before Pool. Hatchery starts in loops 840 to 1390 "
    "near 16 supply, and Pool by loop 1940 near 17 supply.",
    "ZvT": "Same 16 Hatch prefix as ZvP.",
    "ZvZ": "Same 16 Hatch prefix as ZvP, with Baneling Nest before Roach Warren "
    "and by loop 5376.",
}
HALLS = {"P": "Nexus", "T": "CommandCenter", "Z": "Hatchery"}


def opening_matches(matchup, side):
    """Match a side with chronological builds, births and stats from a replay."""
    starts = {}
    for tick, name, *_ in side["builds"]:
        if tick > 0:
            starts.setdefault(name, []).append(tick)

    def first(name, ordinal=1):
        rows = starts.get(name, [])
        return rows[ordinal - 1] if len(rows) >= ordinal else MISSING

    def near_supply(tick, target):
        return any(
            abs(t - tick) <= 160 and abs(supply - target) <= 1
            for t, supply, *_ in side["stats"]
        )

    race = matchup[0]
    expand = first(HALLS[race])
    if matchup == "PvP":
        return first("Gateway", 2) < first("CyberneticsCore") < expand <= 3400
    if race == "P":
        if not (
            first("Gateway") < expand < first("CyberneticsCore")
            and first("Assimilator") < expand <= 2400
            and near_supply(expand, 19)
        ):
            return False
        twilight, stargate, robo = (
            first(name) for name in ("TwilightCouncil", "Stargate", "RoboticsFacility")
        )
        core = first("CyberneticsCore")
        if matchup == "PvT":
            return core < twilight < min(stargate, robo, 4600)
        return core < stargate < min(twilight, robo, 3900)
    if race == "T":
        reaper = next((t for t, name in side["births"] if name == "Reaper"), MISSING)
        return (
            first("Barracks") < expand < first("Factory") <= 4000
            and first("Refinery") < expand
            and 1700 <= expand <= 2580
            and abs(reaper - expand) <= 480
            and (matchup != "TvT" or expand < first("Refinery", 2) <= 4000)
        )
    pool = first("SpawningPool")
    if not (
        840 <= expand <= 1390
        and expand < first("Extractor") < pool <= 1940
        and near_supply(expand, 16)
        and near_supply(pool, 17)
    ):
        return False
    bane = first("BanelingNest")
    return matchup != "ZvZ" or (bane < first("RoachWarren") and bane <= 5376)
