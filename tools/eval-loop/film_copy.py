"""Plain-language captions for the review player. Keep source labels for search."""

import re

NAMES = {
    "helliontank": "Hellbat",
    "scv": "SCV",
    "lurkermp": "Lurker",
    "swarmhostmp": "Swarm Host",
    "siegetanksieged": "Siege Tank (Siege Mode)",
    "siegetank": "Siege Tank (Tank Mode)",
    "lurkermpburrowed": "burrowed Lurker",
    "widowmineburrowed": "burrowed Widow Mine",
    "infestorburrowed": "burrowed Infestor",
    "banelingburrowed": "burrowed Baneling",
    "zerglingburrowed": "burrowed Zergling",
    "creeptumorburrowed": "Creep Tumor",
    "oraclestasistrap": "Stasis Ward",
    "liberatorag": "Liberator (Defender Mode)",
    "thorap": "Thor (High Impact Payload)",
    "supplydepotlowered": "lowered Supply Depot",
    "overlordtransport": "transport Overlord",
    "vikingfighter": "Viking (Fighter Mode)",
    "vikingassault": "Viking (Assault Mode)",
    "nyduscanal": "Nydus Worm",
    "observersiegemode": "Observer (Surveillance Mode)",
    "overseersiegemode": "Overseer (Oversight Mode)",
}
PLURAL = {
    "Colossus": "Colossi",
    "Nexus": "Nexuses",
    "Phoenix": "Phoenixes",
    "Barracks": "Barracks",
    "Roach": "Roaches",
    "High Templar": "High Templar",
    "Dark Templar": "Dark Templar",
    "Cybernetics Core": "Cybernetics Cores",
    "Robotics Facility": "Robotics Facilities",
    "Stargate": "Stargates",
    "Shield Battery": "Shield Batteries",
    "Sentry": "Sentries",
}


def unit(key, n):
    key_id = re.sub("[^a-z]", "", key.lower())
    word = NAMES.get(
        key_id, re.sub(r"([a-z])([A-Z])", r"\1 \2", key).replace("-", " ").title()
    )
    base, _, mode = word.partition(" (")
    if n != 1:
        base = PLURAL.get(base, base + "s")
    return base + (" (" + mode if mode else "")


def army(side):
    return [
        f"{n} {unit(k, n)}"
        for k, n in sorted(side.items(), key=lambda x: -x[1])
        if not k.startswith("Beacon")
        and k
        not in (
            "InvisibleTargetDummy",
            "Larva",
            "AdeptPhaseShift",
            "Interceptor",
            "Broodling",
            "DisruptorPhased",
            "KD8Charge",
        )
    ]


TASKS = {
    "air-superiority": (
        "Air control",
        "Can Mothman keep its air units in range of their targets while avoiding enemy anti-air fire?",
    ),
    "capital-endgame": (
        "Late-game air battle",
        "Watch which ship Mothman targets first and whether the rest of the fleet can fire at it.",
    ),
    "stasis-ward": (
        "Stasis Ward placement",
        "Watch where the Oracle places its Stasis Ward. How much of the enemy army can still fight when it triggers?",
    ),
    "detection-snipe": (
        "Removing detection",
        "Which enemy units or structures provide detection? Watch whether Mothman can take them out before committing its hidden units.",
    ),
    "burrow-micro": (
        "Fighting from burrow",
        "Watch when Mothman burrows and resurfaces. Can the opponent detect the units underground?",
    ),
    "kiting-concave": (
        "Positioning between attacks",
        "Watch the front rank after each attack. Can the units behind it get close enough to fire?",
    ),
    "transport-nydus": (
        "Transport and drops",
        "Check where Mothman unloads its units and how quickly the opponent can reach them.",
    ),
    "high-ground-ramp": (
        "Fighting at the ramp",
        "Who has vision of the high ground? Watch how many units can attack at once on the ramp.",
    ),
    "flank-surround": (
        "Attacking from two sides",
        "Do both groups reach the fight together, or can the opponent turn and fight them one at a time?",
    ),
    "yamato-jump": (
        "Battlecruiser targeting",
        "Watch the Yamato Cannon targets and whether damaged Battlecruisers can use Tactical Jump to escape.",
    ),
    "early-rush-defense": (
        "Stopping the first attack",
        "Can Mothman hold the entrance to its base while its workers keep mining?",
    ),
    "runby-offense": (
        "Raiding the mineral line",
        "Watch how long Mothman can interrupt mining before the defenders arrive. Can the attackers get out?",
    ),
    "runby-defense": (
        "Defending the mineral line",
        "Watch which workers stop mining, how quickly help arrives and when the survivors go back to work.",
    ),
    "stalker-blink": (
        "Blinking out of danger",
        "Watch the Stalkers as their shields run low. Can they Blink behind healthy Stalkers before the next volley?",
    ),
}
ECON = [
    "Send Probes to the closest mineral patches first",
    "Split the SCVs between mineral patches",
    "Interrupt mining with a scouting Probe",
    "Block the opponent’s first expansion with a Probe",
    "Escape a surround by ordering Probes to mine",
    "Move Drones through the attacking Probes",
    "Mine through the mineral wall on Persephone",
    "Open a path through the rich minerals on Torches",
    "Destroy the rocks blocking the path on Persephone",
    "Collapse a rock tower to block the path on Magannatha",
    "Lower the Supply Depots for the army, then close the wall",
    "Open the wall at the natural expansion for friendly units",
    "Use a mining order to move a Probe through the gap",
    "Catch the patrol with a Stasis Ward",
    "Trigger the Stasis Ward without trapping the army",
    "Extend creep and gain vision with the Queen",
]
ABILITIES = {
    "scanner-sweep": "Scanner Sweep",
    "microbial": "Microbial Shroud",
    "prismatic": "Prismatic Alignment",
    "bile": "Corrosive Bile",
    "repair": "SCV repair",
    "energy-recharge": "Energy Recharge",
    "afterburners": "Medivac Afterburners",
    "oversight": "Oversight Mode",
    "inject": "Inject Larva",
    "surveillance": "Surveillance Mode",
    "phasing": "Warp Prism deployment",
    "auto-turret": "Auto-Turret",
    "autoturret": "Auto-Turret",
    "anti-armor": "Anti-Armor Missile",
    "contaminate": "Contaminate",
    "transfus": "Transfusion",
    "graviton": "Graviton Beam",
    "high-impact": "High Impact Payload",
    "explosive-payload": "Explosive Payload",
    "caustic": "Caustic Spray",
    "hallucination": "Hallucination",
    "archon-merge": "Archon merge",
    "takeoff": "Viking takeoff",
    "hellbat-morph": "Hellbat transformation",
    "consume": "Consume",
    "blinding": "Blinding Cloud",
    "guardian-shield": "Guardian Shield",
    "parasitic": "Parasitic Bomb",
    "feedback": "Feedback",
    "viking-land": "Viking landing",
    "depot-lower": "Lowering Supply Depots",
    "kd8": "KD8 Charge",
    "emp-": "EMP",
    "abduct": "Abduct",
    "fungal": "Fungal Growth",
    "revelation": "Revelation",
    "forcefield": "Force Field",
    "storm": "Psionic Storm",
    "imatrix": "Interference Matrix",
    "disruptor": "Purification Nova",
    "purificationnova": "Purification Nova",
    "adeptphaseshift": "Adept shade",
    "ghost-snipe": "Steady Targeting",
}


def describe(g, opening):
    name = g["name"]
    if g.get("format"):
        caption = g["description"].partition(": ")[2]
        m = re.search(
            r"(\d+:\d+) to (\d+:\d+) · (\d+) losses for (.+?), (\d+) for (.+?)\.(?: (\d+) of ours were workers\.)?$",
            caption,
        )
        if m:
            start, end, us, bot, them, opp, workers = m.groups()
            caption = f"From {start} to {end}, {bot} lost {us} " + (
                "unit" if us == "1" else "units"
            )
            if workers:
                caption += f", including {workers} " + (
                    "worker" if workers == "1" else "workers"
                )
            caption += f". {opp} lost {them}."
        else:
            caption = (
                caption.replace("scout Drone", "scouting Drone")
                .replace("rotate to the main", "move to the main base")
                .replace("the same Disruptor shot", "one Purification Nova")
            )
        return {
            "title": name,
            "summary": caption
            or "Watch the exchange and compare the losses on each side.",
        }
    c = g["category"]
    sides = opening.get("sides", [g["p1"], g["p2"]])
    us, them = map(army, sides)
    duel = " vs ".join(", ".join(side) for side in (us, them) if side)
    if len(duel) > 100:
        duel = " vs ".join(
            side[0] + (f" and {len(side) - 1} other unit types" if len(side) > 1 else "")
            for side in (us, them) if side
        )
    title, summary = TASKS.get(
        c,
        (
            duel or "Unit control",
            "Watch which units attack first and which ones are left exposed when the opponent returns fire.",
        ),
    )
    n = len(g["fronts"])
    if n > 1:
        title = f"{n} fights at once"
        wins = sum(f["result"] == "win" for f in g["fronts"])
        summary = f"Mothman won {wins} of the {n} fights. Select a view to see where each side committed its units."
        if "SiegeTank" in sides[0] and "Marine" in sides[0]:
            title = f"Marines and Siege Tanks at {n} positions"
            summary = "Compare when each Siege Tank goes into Siege Mode with the moment the opposing Marines reach it."
    elif c == "non-combat" and (m := re.search("nc-([0-9]+)", name)):
        title = ECON[int(m[1]) - 1]
        summary = "Follow the first order and check whether the units reach their objective without getting stuck."
    elif c in ("spellcasters", "ability-mastery"):
        skill = next((v for k, v in ABILITIES.items() if k in name), None)
        if "Microbial Shroud" in g["description"]:
            skill = "Microbial Shroud"
        if skill:
            title = skill
            summary = f"Watch the timing of {skill}. What changes for the units in the fight immediately afterward?"
            if skill == "Microbial Shroud":
                summary = "Do the Hydralisks stay under Microbial Shroud while the enemy air units fire?"
            if skill == "Adept shade":
                summary = "Follow the shade. Would completing the transfer put the Adepts in a safer position?"
            if skill == "Force Field":
                summary = "Does the Force Field cut off part of the opposing army or block Mothman’s own retreat?"
    elif c == "stalker-blink" and "forward" in name:
        title = "Blinking into attack range"
        summary = "Can the Stalkers focus down a target before the enemy can surround them? Watch their escape route while Blink recharges."
    elif c == "early-rush-defense" and name.startswith(("approach", "pool-", "mixed-")):
        title = "Holding the ramp against Zerglings"
        summary = (
            "Can the defenders keep Zerglings away from the Probes until the next Zealot arrives?"
            if "Zealot" in g["description"]
            else "Watch for a gap in the wall. Can Zerglings slip past the defenders and reach the mineral line?"
        )
    elif c == "Worker defense":
        if "Two-worker" in name:
            title = "Two Probes defend the mineral line"
            summary = "Two Probes fight off the scouting Drone, then return to mining. All 14 Probes survive."
        else:
            title = "A scouting Drone attacks the Probes"
            summary = "The Drone kills a Probe before Mothman orders any workers to fight back."
    lines = []
    for pair in opening.get("fronts", []):
        lines.append([", ".join(army(side)) for side in pair])
    if n > 1 and lines:
        j = next((i for i, f in enumerate(g["fronts"]) if f["result"] == "loss"), 0)
        left, right = lines[j]
        if left and right:
            summary = (
                f"Front {j + 1} opens with {left} for Mothman against {right}. "
                + (
                    f"Mothman won {wins} of the {n} fights."
                    if wins
                    else "Check which side gets the first attack."
                )
            )
        if title.startswith(str(n)) and us and them:
            title = f"{n} fronts · {us[0]} vs {them[0]}"
    if n <= 1 and us and them:
        if c == "runby-defense":
            title = "Defending against " + them[0]
        elif c == "runby-offense":
            title = "Raiding with " + us[0]
        elif c in (
            "air-superiority",
            "flank-surround",
            "capital-endgame",
            "kiting-concave",
            "burrow-micro",
            "high-ground-ramp",
            "transport-nydus",
            "early-rush-defense",
        ):
            title = duel
        if c == "regression":
            summary = "Check the first exchange. Which side gets more of its army into range before taking losses?"
    if "stasis" in name and "defuse" in name:
        title = "Clearing enemy Stasis Wards"
        summary = "Can Mothman spot the Stasis Wards and clear a path before the main group enters the trap?"
    if "scan-burrowed" in name:
        title = "Revealing burrowed Lurkers"
        summary = "Does Scanner Sweep give the Siege Tanks enough time to fire before the Lurkers hit the Marines?"
    if "changeling-vision" in name:
        title = "Scouting for a Nydus Worm"
        summary = (
            "Can a Changeling give Mothman vision of a safe spot for a Nydus Worm?"
        )
    if "spl-sp05" in name:
        title = "Ghosts against a Zerg ground army and Brood Lords"
        summary = "Watch which targets the Ghosts choose for Steady Targeting. Can the Infestors interrupt them with Fungal Growth?"
    if "spl-sp04" in name:
        title = "Ghosts against High Templar"
        summary = "Check whether EMP hits the High Templar before they can cast Psionic Storm or Feedback."
    if "blk-b02" in name:
        title = "Blink Stalkers against Roaches and Ravagers"
        summary = "Do the Stalkers spread out before the first volley? Watch whether they save Blink for damaged units or to dodge Corrosive Bile."
    if "rd30-" in name:
        title = "Four Reapers raid a Zerg mineral line"
        summary = "Can the Queen and Zerglings protect the Drones before Metabolic Boost finishes? Watch how the Reapers use KD8 Charges to break up the defense."
    if name == "volley-40-press":
        title = "Five Siege Tanks defend five positions"
        summary = "Mothman starts with two Siege Tanks in Siege Mode and three in Tank Mode. Watch front 2, where the Marines have to handle a Banshee. The Siege Tank can only attack ground units."
    if name.startswith("sc2-def-rd31-"):
        title = "Four Reapers attack the Drone line"
        summary = "Mothman has a Queen and ten Zerglings with Metabolic Boost. Can they intercept the Reapers before the Drones have to stop mining?"
    if name.startswith("sc2-pair-") and sum(sides[0].values()) == 1 and sum(sides[1].values()) > 1:
        scout = unit(next(iter(sides[0])), 1)
        title = f"Escape with one {scout}"
        summary = (
            f"Keep the {scout} alive against {', '.join(them)}. "
            "Look for a path away from the nearest attacker before the others can cut it off."
        )
        if name == "sc2-pair-20fdba22e5c7-5040-2-70254596-79429633":
            summary += " In the source replay, the lone Zergling received a withdrawal order and survived the next four seconds."
    if name.startswith("sc2-def-pvz-drone-"):
        title = "A Drone enters the Protoss mineral line"
        summary = "Protect the Probes and keep mining. Watch how many workers leave their patches and whether they return when the Drone backs off."
    if g.get("reason") == "invalid_setup":
        summary = "The simulator flagged the setup as invalid. Check the starting armies before using this clip for comparison."
    if g.get("controllers"):
        summary = summary.replace("Mothman", g["controllers"][0])
    if g.get("arm"):
        title = (
            ("Original" if g["arm"] == "baseline" else "Proposed change")
            + " · "
            + title
        )
    return dict(
        title=title,
        summary=summary,
        lines=lines,
        armies=[", ".join(us), ", ".join(them)],
        **{k: opening[k] for k in ("flags", "status") if k in opening},
    )


def scenario_label(row):

    def side(key):
        counts = {}
        for unit_name, n, *_ in row.get(key, []):
            counts[unit_name] = counts.get(unit_name, 0) + n
        for craft in row.get(key[:2] + "_loaded_transports", []):
            for unit_name, n in [[craft["transport"], 1], *craft["cargo"]]:
                counts[unit_name] = counts.get(unit_name, 0) + n
        return counts

    fake = {
        "name": row["id"],
        "description": row["description"],
        "p1": side("p1_units"),
        "p2": side("p2_units"),
        "fronts": [],
        "category": row.get("category", ""),
    }
    caption = describe(fake, {})
    matchup = " vs ".join(x for x in caption["armies"] if x)
    return (
        matchup if matchup == caption["title"] else caption["title"] + " · " + matchup
    )
