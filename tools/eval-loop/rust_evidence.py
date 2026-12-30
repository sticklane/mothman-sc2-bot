"""Recheck scheduled opening evidence against the exact staged Rust packages."""

import hashlib
import json
import math
import zipfile
from pathlib import Path

from clips import _streams
from native_match import RESULTS, resolve_map
from native_opening import sha256
from rust_lane import STARTS
from rust_outcome import compare_pair
from rust_practice import ARENA, ARMS

from tools.native_refresh import CHEESE, RUST, select, slot_transition_kind

CAPS = ("apm", "epm", "burst_apm")
DIFFICULTY = 3
LOOP_LIMIT = 8064
DECISIVE_RESULTS = {"Victory": [1, 2], "Defeat": [2, 1]}
RESOLVED_RACES = ("Terran", "Protoss", "Zerg")

MIN_OPENING_WORKERS_6M = 34
MIN_OPENING_SUPPLY_6M = 44
MAX_OPENING_FIRST_ARMY_TICK = 6720
MAX_CHEESE_FIRST_ARMY_TICK = 5376
MAX_OPENING_REJECTIONS = 2
MAX_NAT_TICK_PVP = 4480
MAX_NAT_TICK_TVT = 3584
MAX_NAT_TICK_STANDARD = 2912
MAX_G2_TICK_ZERG = 7392
MAX_G2_TICK_PRO = 6048
MIN_WORKERS_AT_5M_PRO = 30
MAX_RANDOM_SCOUT_DISPATCH_TICK = 2688
MAX_RANDOM_SCOUT_CONTACT_TICK = 3584
MAX_SCOUT_WORKER_LOSSES_3M = 1
SCOUT_DISPATCH_DIST = 35.0
SCOUT_CONTACT_DIST = 22.0
MINUTE_3_TICK = 4032
MINUTE_5_TICK = 6720

TOWNHALL_NAMES = frozenset({
    "Nexus",
    "CommandCenter",
    "OrbitalCommand",
    "PlanetaryFortress",
    "Hatchery",
    "Lair",
    "Hive",
})
GAS_NAMES = frozenset({
    "Assimilator",
    "AssimilatorRich",
    "Refinery",
    "RefineryRich",
    "Extractor",
    "ExtractorRich",
})
WORKER_NAMES = frozenset({"Probe", "SCV", "Drone"})
TECH_STRUCT_NAMES = frozenset({
    "CyberneticsCore",
    "TwilightCouncil",
    "RoboticsFacility",
    "RoboticsBay",
    "Stargate",
    "TemplarArchive",
    "DarkShrine",
    "FleetBeacon",
    "Factory",
    "Starport",
    "Armory",
    "GhostAcademy",
    "FusionCore",
    "SpawningPool",
    "RoachWarren",
    "BanelingNest",
    "Lair",
    "HydraliskDen",
    "Spire",
    "InfestationPit",
    "LurkerDenMP",
})
CORE_OPENING_UPGRADES = frozenset({
    "WarpGateResearch",
    "BlinkTech",
    "Charge",
    "AdeptPiercingAttack",
    "Stimpack",
    "ShieldWall",
    "PunisherGrenades",
    "zerglingmovementspeed",
    "overlordspeed",
    "GlialReconstitution",
    "CentrificalHooks",
})


def _decode_name(raw):
    if isinstance(raw, bytes):
        return raw.decode("utf-8", errors="replace")
    return str(raw or "")


def _rejection_total(raw):
    if raw is None:
        return 0
    if isinstance(raw, int):
        return raw
    if isinstance(raw, dict):
        return sum(int(v) for v in raw.values())
    raise ValueError(f"unexpected rejections payload: {raw!r}")


def extract_opening_milestones(replay_path, player_id, our_race, *, game=None):
    """Extract 0-6m opening expansion, gas, upgrade, and early worker-scout timings."""
    replay_path = Path(replay_path)
    opp_pid = 3 - int(player_id)
    own_halls = []
    opp_halls = []
    gas_ticks = {}
    battery_tags = set()
    worker_life = {}
    worker_tags = set()
    overlord_tags = set()
    core_upgrades = {}
    first_tech = None
    first_tech_tick = None
    worker_losses_3m = 0
    unit_positions = {}

    with _streams(replay_path) as (archive, _, protocol):
        tracker_raw = archive.read_file("replay.tracker.events")
        if not tracker_raw:
            raise ValueError(f"{replay_path}: missing replay.tracker.events")
        for ev in protocol.decode_replay_tracker_events(tracker_raw):
            et = ev.get("_event")
            tick = int(ev.get("_gameloop") or 0)
            if tick > LOOP_LIMIT:
                continue
            if et in (
                "NNet.Replay.Tracker.SUnitBornEvent",
                "NNet.Replay.Tracker.SUnitInitEvent",
            ):
                pid = int(ev.get("m_controlPlayerId") or 0)
                tag = (int(ev["m_unitTagIndex"]) << 18) | int(ev["m_unitTagRecycle"])
                ut = _decode_name(ev.get("m_unitTypeName"))
                ux = float(ev.get("m_x") or 0.0)
                uy = float(ev.get("m_y") or 0.0)
                if pid == player_id:
                    if ut in TOWNHALL_NAMES:
                        own_halls.append((tick, ux, uy, tag))
                    elif ut in GAS_NAMES:
                        prev = gas_ticks.get(tag)
                        if prev is None or tick < prev:
                            gas_ticks[tag] = tick
                    elif ut == "ShieldBattery" and tick <= MINUTE_5_TICK:
                        battery_tags.add(tag)
                    elif ut in WORKER_NAMES:
                        worker_tags.add(tag)
                        worker_life[tag] = [tick, None]
                        unit_positions.setdefault(tag, []).append((tick, ux, uy))
                    elif ut == "Overlord":
                        overlord_tags.add(tag)
                        unit_positions.setdefault(tag, []).append((tick, ux, uy))
                    if ut in TECH_STRUCT_NAMES and (
                        first_tech_tick is None or tick < first_tech_tick
                    ):
                        first_tech = ut
                        first_tech_tick = tick
                elif pid == opp_pid and ut in TOWNHALL_NAMES:
                    opp_halls.append((tick, ux, uy, tag))
            elif et == "NNet.Replay.Tracker.SUnitDiedEvent":
                tag = (int(ev["m_unitTagIndex"]) << 18) | int(ev["m_unitTagRecycle"])
                if tag in worker_life:
                    worker_life[tag][1] = tick
                    killer_pid = ev.get("m_killerPlayerId")
                    if (
                        tick <= MINUTE_3_TICK
                        and killer_pid is not None
                        and int(killer_pid) not in (0, player_id)
                    ):
                        worker_losses_3m += 1
                    ux = float(ev.get("m_x") or 0.0)
                    uy = float(ev.get("m_y") or 0.0)
                    if ux or uy:
                        unit_positions.setdefault(tag, []).append((tick, ux, uy))
            elif et == "NNet.Replay.Tracker.SUpgradeEvent":
                if int(ev.get("m_playerId") or 0) == player_id:
                    uname = _decode_name(ev.get("m_upgradeTypeName"))
                    if uname in CORE_OPENING_UPGRADES and uname not in core_upgrades:
                        core_upgrades[uname] = tick
            elif et == "NNet.Replay.Tracker.SUnitPositionsEvent":
                first_idx = int(ev.get("m_firstUnitIndex") or 0)
                items = ev.get("m_items") or []
                idx = first_idx
                pos_by_index = {}
                for pos_i in range(0, len(items), 3):
                    if pos_i + 2 >= len(items):
                        break
                    idx += int(items[pos_i])
                    pos_by_index[idx] = (
                        float(items[pos_i + 1]),
                        float(items[pos_i + 2]),
                    )
                for tag in worker_tags | overlord_tags:
                    uidx = tag >> 18
                    if uidx in pos_by_index:
                        px, py = pos_by_index[uidx]
                        unit_positions.setdefault(tag, []).append((tick, px, py))

    # Deduplicate own halls by tag (keeping earliest Init/Born tick)
    hall_by_tag = {}
    for tick, ux, uy, tag in own_halls:
        if tag not in hall_by_tag or tick < hall_by_tag[tag][0]:
            hall_by_tag[tag] = (tick, ux, uy)
    sorted_halls = sorted(hall_by_tag.values(), key=lambda r: r[0])
    home_xy = (sorted_halls[0][1], sorted_halls[0][2]) if sorted_halls else None
    nat_tick = sorted_halls[1][0] if len(sorted_halls) >= 2 else None
    third_tick = sorted_halls[2][0] if len(sorted_halls) >= 3 else None

    opp_sorted = sorted(opp_halls, key=lambda r: r[0])
    opp_xy = (opp_sorted[0][1], opp_sorted[0][2]) if opp_sorted else None

    sorted_gas = sorted(gas_ticks.values())
    g1_tick = sorted_gas[0] if len(sorted_gas) >= 1 else None
    g2_tick = sorted_gas[1] if len(sorted_gas) >= 2 else None
    gas_by_5m = sum(1 for t in sorted_gas if t <= MINUTE_5_TICK)
    workers_at_5m = sum(
        1
        for born, died in worker_life.values()
        if born <= MINUTE_5_TICK and (died is None or died > MINUTE_5_TICK)
    )

    scout_dispatch = None
    worker_contact = None
    any_contact = None
    for tag, pts in unit_positions.items():
        is_worker = tag in worker_tags
        for tick, px, py in sorted(pts):
            if tick > MINUTE_3_TICK:
                break
            if (
                is_worker
                and home_xy is not None
                and math.hypot(px - home_xy[0], py - home_xy[1]) > SCOUT_DISPATCH_DIST
                and (scout_dispatch is None or tick < scout_dispatch)
            ):
                scout_dispatch = tick
            if (
                opp_xy is not None
                and math.hypot(px - opp_xy[0], py - opp_xy[1]) <= SCOUT_CONTACT_DIST
            ):
                if any_contact is None or tick < any_contact:
                    any_contact = tick
                if is_worker and (worker_contact is None or tick < worker_contact):
                    worker_contact = tick

    info = {
        "our_race": our_race,
        "nat_tick": nat_tick,
        "third_tick": third_tick,
        "g1_tick": g1_tick,
        "g2_tick": g2_tick,
        "gas_by_5m": gas_by_5m,
        "shield_batteries_by_5m": len(battery_tags),
        "workers_at_5m": workers_at_5m,
        "first_tech_building": first_tech,
        "first_tech_tick": first_tech_tick,
        "core_upgrades": core_upgrades,
        "early_worker_scout_dispatch_tick": scout_dispatch,
        "early_worker_scout_contact_tick": worker_contact,
        "early_scout_contact_tick": any_contact,
        "worker_losses_by_3m": worker_losses_3m,
    }
    if isinstance(game, dict):
        if game.get("opening_id") or game.get("book_id"):
            info["opening_id"] = str(game.get("opening_id") or game.get("book_id"))
        if game.get("worker_scout_tick") is not None:
            ws_tick = int(game["worker_scout_tick"])
            info["worker_scout_tick"] = ws_tick
            if (
                info["early_worker_scout_dispatch_tick"] is None
                or ws_tick < info["early_worker_scout_dispatch_tick"]
            ):
                info["early_worker_scout_dispatch_tick"] = ws_tick
        if game.get("enemy_race_reveal_tick") is not None:
            info["enemy_race_reveal_tick"] = int(game["enemy_race_reveal_tick"])
        resolved_opp = game.get("resolved_opponent") or game.get("enemy_race_resolved")
        if resolved_opp:
            info["resolved_opponent"] = str(resolved_opp)
    return info


def check_opening_health(
    name,
    pair,
    *,
    cheese_profiles=CHEESE,
    strict_pro_openings=False,
):
    """Enforce zero-defeat, bounded-rejection, and 0-6m anti-stall floors on candidate."""
    cand = pair.get("candidate") or {}
    result = cand.get("result")
    end_tick = cand.get("end_tick")
    if result is not None:
        if result not in ("Limit", "Victory"):
            raise ValueError(
                f"{name}: candidate opening ended with {result!r} (expected Limit or Victory)"
            )
        if result == "Limit" and end_tick != LOOP_LIMIT:
            raise ValueError(
                f"{name}: candidate Limit endpoint {end_tick} != {LOOP_LIMIT}"
            )
    rej_total = _rejection_total(cand.get("rejections"))
    if rej_total > MAX_OPENING_REJECTIONS:
        raise ValueError(
            f"{name}: candidate opening had {rej_total} rejected orders (> {MAX_OPENING_REJECTIONS})"
        )

    is_cheese = name in (cheese_profiles or ())
    metrics = pair.get("metrics") or {}
    cmp_tick = pair.get("comparison_tick")
    full_window = result != "Victory" and cmp_tick == LOOP_LIMIT

    if is_cheese:
        if result != "Victory" and "rush_exit" in cand:
            if not cand.get("rush_exit"):
                raise ValueError(f"{name}: cheese candidate neither won nor logged rush_exit")
            first_army = (metrics.get("first_army_tick") or {}).get("candidate")
            if first_army is None or first_army > MAX_CHEESE_FIRST_ARMY_TICK:
                raise ValueError(
                    f"{name}: cheese candidate first_army_tick {first_army} > {MAX_CHEESE_FIRST_ARMY_TICK}"
                )
    else:
        if full_window:
            workers = (metrics.get("workers") or {}).get("candidate")
            if workers is not None and workers < MIN_OPENING_WORKERS_6M:
                raise ValueError(
                    f"{name}: candidate workers {workers} < {MIN_OPENING_WORKERS_6M} at 6:00"
                )
            supply = (metrics.get("supply") or {}).get("candidate")
            if supply is not None and supply < MIN_OPENING_SUPPLY_6M:
                raise ValueError(
                    f"{name}: candidate supply {supply} < {MIN_OPENING_SUPPLY_6M} at 6:00"
                )
            vespene = (metrics.get("vespene_collected") or {}).get("candidate")
            if vespene is not None and vespene <= 0:
                raise ValueError(f"{name}: candidate collected 0 vespene by 6:00")
            first_army = (metrics.get("first_army_tick") or {}).get("candidate")
            if "first_army_tick" in metrics and (
                first_army is None or first_army > MAX_OPENING_FIRST_ARMY_TICK
            ):
                raise ValueError(
                    f"{name}: candidate first_army_tick {first_army} > {MAX_OPENING_FIRST_ARMY_TICK}"
                )

    milestones = pair.get("opening_milestones")
    if strict_pro_openings and not isinstance(milestones, dict):
        raise ValueError(f"{name}: missing opening_milestones for strict pro-opening check")
    if isinstance(milestones, dict) and not is_cheese and full_window:
        our_race = str(milestones.get("our_race") or pair.get("race") or "")
        opp_race = str(pair.get("opponent") or "")
        max_nat = (
            MAX_NAT_TICK_PVP
            if our_race == "Protoss" and opp_race == "Protoss"
            else MAX_NAT_TICK_TVT
            if our_race == "Terran" and opp_race == "Terran"
            else MAX_NAT_TICK_STANDARD
        )
        nat_tick = milestones.get("nat_tick")
        if nat_tick is None or nat_tick > max_nat:
            raise ValueError(
                f"{name}: candidate natural expansion tick {nat_tick} > {max_nat} ({our_race}v{opp_race})"
            )
        g2_tick = milestones.get("g2_tick")
        max_g2 = MAX_G2_TICK_ZERG if our_race == "Zerg" else MAX_G2_TICK_PRO
        if g2_tick is None or g2_tick > max_g2:
            raise ValueError(
                f"{name}: candidate 2nd gas tick {g2_tick} > {max_g2} ({our_race}v{opp_race})"
            )
        w5 = milestones.get("workers_at_5m")
        if w5 is not None and w5 < MIN_WORKERS_AT_5M_PRO:
            raise ValueError(
                f"{name}: candidate workers_at_5m {w5} < {MIN_WORKERS_AT_5M_PRO}"
            )


def verify_random_scouting_and_pivot(
    records_by_profile,
    *,
    min_resolved_races=2,
):
    """Verify early worker scouting and dynamic matchup pivot against Random opponents."""
    if not records_by_profile:
        raise ValueError("No Random-opponent opening records provided")
    summary = {}
    for name, records in sorted(records_by_profile.items()):
        if not records:
            raise ValueError(f"{name}: empty Random-opponent record list")
        by_resolved = {}
        dispatch_secs = []
        contact_secs = []
        for rec in records:
            if rec.get("opponent_requested") != "Random":
                raise ValueError(
                    f"{name}: expected opponent_requested='Random', got {rec.get('opponent_requested')!r}"
                )
            ms = rec.get("opening_milestones")
            if ms is None:
                raise ValueError(f"{name}: missing opening_milestones for Random game")
            if not isinstance(ms, dict):
                raise TypeError(f"{name}: opening_milestones must be a dict")
            resolved = rec.get("opponent")
            if resolved not in RESOLVED_RACES:
                resolved = rec.get("enemy_race_resolved") or ms.get("resolved_opponent")
            if resolved not in RESOLVED_RACES:
                raise ValueError(
                    f"{name}: invalid resolved Random opponent {resolved!r}"
                )
            result = rec.get("result")
            if result not in ("Limit", "Victory"):
                raise ValueError(f"{name}: Random-opponent game ended with {result!r}")
            if (rec.get("accepted_unit_orders_per_minute") or 0) <= 0:
                raise ValueError(f"{name}: Random-opponent game lacks accepted orders")
            dispatch = ms.get("early_worker_scout_dispatch_tick")
            if dispatch is None and ms.get("worker_scout_tick") is not None:
                dispatch = int(ms["worker_scout_tick"])
            if dispatch is None and rec.get("worker_scout_tick") is not None:
                dispatch = int(rec["worker_scout_tick"])
            if dispatch is None or dispatch > MAX_RANDOM_SCOUT_DISPATCH_TICK:
                raise ValueError(
                    f"{name} vs Random({resolved}): early worker scout dispatch {dispatch} > {MAX_RANDOM_SCOUT_DISPATCH_TICK}"
                )
            contact = ms.get("early_worker_scout_contact_tick")
            reveal = ms.get("enemy_race_reveal_tick")
            if reveal is None and rec.get("enemy_race_reveal_tick") is not None:
                reveal = int(rec["enemy_race_reveal_tick"])
            earliest_reveal = (
                min(t for t in (contact, reveal) if t is not None)
                if (contact is not None or reveal is not None)
                else None
            )
            if earliest_reveal is None or earliest_reveal > MAX_RANDOM_SCOUT_CONTACT_TICK:
                raise ValueError(
                    f"{name} vs Random({resolved}): scout contact/reveal tick {earliest_reveal} > {MAX_RANDOM_SCOUT_CONTACT_TICK}"
                )
            wloss = int(ms.get("worker_losses_by_3m") or 0)
            if wloss > MAX_SCOUT_WORKER_LOSSES_3M:
                raise ValueError(
                    f"{name} vs Random({resolved}): worker_losses_by_3m {wloss} > {MAX_SCOUT_WORKER_LOSSES_3M}"
                )
            dispatch_secs.append(round(dispatch / 22.4, 1))
            contact_secs.append(round(earliest_reveal / 22.4, 1))
            by_resolved[resolved] = ms

        if len(by_resolved) < min_resolved_races:
            raise ValueError(
                f"{name}: resolved only {sorted(by_resolved)} (< {min_resolved_races} distinct races)"
            )
        opening_ids = {
            ms["opening_id"] for ms in by_resolved.values() if ms.get("opening_id")
        }
        pivot_signals = []
        if len(opening_ids) >= 2:
            pivot_signals.append(f"opening_ids={sorted(opening_ids)}")
        nat_vals = [
            ms["nat_tick"]
            for ms in by_resolved.values()
            if ms.get("nat_tick") is not None
        ]
        if len(nat_vals) >= 2 and (max(nat_vals) - min(nat_vals)) >= 224:
            pivot_signals.append(f"nat_spread_loops={max(nat_vals) - min(nat_vals)}")
        g2_vals = [
            ms["g2_tick"]
            for ms in by_resolved.values()
            if ms.get("g2_tick") is not None
        ]
        if len(g2_vals) >= 2 and (max(g2_vals) - min(g2_vals)) >= 224:
            pivot_signals.append(f"g2_spread_loops={max(g2_vals) - min(g2_vals)}")
        techs = {
            ms["first_tech_building"]
            for ms in by_resolved.values()
            if ms.get("first_tech_building")
        }
        if len(techs) >= 2:
            pivot_signals.append(f"first_tech={sorted(techs)}")
        if not pivot_signals:
            raise ValueError(
                f"{name}: no opening pivot detected across Random resolved races {sorted(by_resolved)}"
            )
        summary[name] = {
            "resolved_races": sorted(by_resolved),
            "scout_dispatch_sec_max": max(dispatch_secs),
            "scout_reveal_sec_max": max(contact_secs),
            "pivot_signals": pivot_signals,
        }
    return {
        "passed": True,
        "profiles_checked": len(summary),
        "profiles": summary,
    }


def read(path):
    return json.loads(path.read_bytes())


def package_manifests(folder, pins):
    select(folder, "refresh-" + pins["source"][:12])
    manifests = {}
    for name in RUST:
        transition = slot_transition_kind(folder, name)
        for side in ARMS:
            source = folder / side / f"{name}.zip"
            if side == "previous" and transition is not None:
                manifests[name, side] = {"transition": transition}
                continue
            with zipfile.ZipFile(source) as package:
                manifest = json.loads(package.read("native_manifest.json"))
                binary = hashlib.sha256(package.read("matchplay")).hexdigest()
            if binary != manifest["matchplay_sha256"]:
                raise ValueError(
                    f"{name}: {side} package executable differs from its manifest"
                )
            manifests[name, side] = manifest
    return manifests


def check_game(path, fixture, manifest, archive_hash):
    level, map_hash, opponent, seed = fixture
    game = read(path)
    replay = path.with_suffix(".SC2Replay")
    expected = {
        "archive_sha256": archive_hash,
        "binary_sha256": manifest["matchplay_sha256"],
        "requested": manifest["race"],
        "caps": [manifest["caps"][key] for key in CAPS],
        "player_id": 1,
        "map": level,
        "map_sha256": map_hash,
        "opponent_requested": opponent,
        "seed": seed,
        "difficulty": DIFFICULTY,
        "loop_limit": LOOP_LIMIT,
    }
    for key, value in expected.items():
        if game.get(key) != value:
            raise ValueError(f"{path}: unexpected {key}")
    if opponent == "Random":
        resolved_opp = game.get("opponent")
        if resolved_opp not in RESOLVED_RACES:
            resolved_opp = game.get("enemy_race_resolved")
        if resolved_opp not in RESOLVED_RACES:
            raise ValueError(f"{path}: unexpected resolved Random opponent")
    elif game.get("opponent") != opponent:
        raise ValueError(f"{path}: unexpected opponent")
    policy = manifest["policy"]
    policy_keys = (
        "gas",
        "expand",
        "wait_for_support",
        "rush_goal",
        "auto_opening",
        "macro_greed",
        "timing_attack",
        *([] if policy.get("auto_opening") else ["twelve_pool"]),
    )
    for key in policy_keys:
        if game.get(key, False) is not policy.get(key, False):
            raise ValueError(f"{path}: unexpected {key}")
    if isinstance(game.get("support_tech"), dict) != policy.get("support_tech", False):
        raise ValueError(f"{path}: unexpected support_tech")
    if manifest["race"] != "Random" and game["race"] != manifest["race"]:
        raise ValueError(f"{path}: unexpected race")
    end, result = game["end_tick"], game["result"]
    if (
        type(end) is not int
        or not 4 <= end <= LOOP_LIMIT
        or result not in RESULTS
        or (result == "Limit" and end != LOOP_LIMIT)
    ):
        raise ValueError(f"{path}: invalid game endpoint")
    if replay.is_symlink() or Path(game["replay_path"]).resolve() != replay.resolve():
        raise ValueError(f"{path}: replay is outside its evidence pair")

    with _streams(replay) as (data, _, protocol):
        lobby = protocol.decode_replay_initdata(data.read_file("replay.initData"))
        state = lobby["m_syncLobbyState"]
        slots = state["m_lobbyState"]["m_slots"]
        computers = [slot for slot in slots if slot["m_control"] == 3]
        if state["m_gameDescription"]["m_mapFileName"] != level.encode() or [
            slot["m_difficulty"] for slot in computers
        ] != [DIFFICULTY]:
            raise ValueError(f"{path}: replay map or computer difficulty differs")
        users = {slot["m_userId"] for slot in slots if slot["m_control"] == 2}
        events = protocol.decode_replay_game_events(
            data.read_file("replay.game.events")
        )
        if len(users) != 1 or not any(
            event["_event"].endswith(".SCmdEvent")
            and event["_userid"]["m_userId"] in users
            for event in events
        ):
            raise ValueError(f"{path}: replay lacks orders from the local player")
        if result in DECISIVE_RESULTS:
            details = protocol.decode_replay_details(data.read_file("replay.details"))
            results = [
                p["m_result"] for p in details["m_playerList"] if not p["m_observe"]
            ]
            if results != DECISIVE_RESULTS[result]:
                raise ValueError(f"{path}: decisive result differs from replay")


def pair_summary(row):
    before, after = (row[key] for key in ("before", "after"))
    counts = {key: row[key] for key in ("supply", "workers", "army_units")} | {
        "estimated_trade": [before["trade"], after["trade"]],
        "own_worker_losses": [arm["ours"]["worker_losses"] for arm in (before, after)],
        "enemy_worker_losses": [
            arm["enemy"]["worker_losses"] for arm in (before, after)
        ],
        "minerals_collected": row["mining"]["minerals"]["collected"],
        "vespene_collected": row["mining"]["vespene"]["collected"],
        **{key: [arm["apm"][key] for arm in (before, after)] for key in before["apm"]},
        "first_army_tick": [before["first_army_tick"], after["first_army_tick"]],
    }
    metrics = {
        key: {
            "previous": old,
            "candidate": new,
            "delta": None if old is None or new is None else round(new - old, 2),
        }
        for key, (old, new) in counts.items()
    }
    return {
        **{
            key: row[key]
            for key in ("map", "race", "opponent", "seed", "comparison_tick")
        },
        "first_changed_order": row["change"],
        "metrics": metrics,
        **{
            side: {
                "replay_sha256": arm["replay"],
                "end_tick": arm["end_tick"],
                "result": arm["result"],
                "rush_exit": arm["rush_exit"],
                "rejections": arm["whole_game_rejections"],
                "delayed_errors": arm["whole_game_delayed_errors"],
            }
            for side, arm in zip(ARMS, (before, after), strict=True)
        },
    }


def verify(folder, runs):
    """Require a matched opening for every scheduled opponent and Rust profile."""
    folder = Path(folder)
    plan_path = folder / "plan.json"
    plan_hash = sha256(plan_path)
    pins = read(plan_path)
    manifests = package_manifests(folder, pins)
    batches = {}
    for run in runs:
        run = Path(run).resolve()
        number = read(run / "job.json")["number"]
        if (
            type(number) is not int
            or not 0 <= number < len(STARTS)
            or number in batches
        ):
            raise ValueError(f"{run}: unexpected or duplicate opening batch")
        if read(run / "pins.json") != pins:
            raise ValueError(f"{run}: opening batch has different release pins")
        batches[number] = run
    if len(batches) != len(STARTS):
        raise ValueError("Missing scheduled Rust opening batches")

    profiles = {name: {"pairs": []} for name in sorted(RUST)}
    binaries = {
        manifest["matchplay_sha256"]
        for manifest in manifests.values()
        if isinstance(manifest, dict) and "matchplay_sha256" in manifest
    }
    for number, (level, opponent, seed) in enumerate(STARTS):
        run = batches[number]
        fixture = (level, sha256(resolve_map(ARENA, level)), opponent, seed)
        for binary in binaries:
            if sha256(run / binary) != binary:
                raise ValueError(f"{run}: frozen executable hash differs")
        for name, profile in profiles.items():
            prev_manifest = manifests[name, "previous"]
            transition = (
                "racket"
                if prev_manifest is None
                else prev_manifest.get("transition")
            )
            if transition is not None:
                cand_path = run / name / "candidate.json"
                cand_hash = sha256(cand_path)
                check_game(
                    cand_path,
                    fixture,
                    manifests[name, "candidate"],
                    pins["candidate"][name]["sha256"],
                )
                row = compare_pair(cand_path, cand_path)
                if sha256(cand_path) != cand_hash:
                    raise ValueError(
                        f"{run}/{name}: game report changed during verification"
                    )
                if row["after"]["apm"]["accepted_unit_orders_per_minute"] <= 0:
                    raise ValueError(f"{run}/{name}: missing accepted unit orders")
                evidence = dict(pair_summary(row), run=str(run), migration=True)
                evidence["first_changed_order"] = None
                for metric in evidence["metrics"].values():
                    metric["previous"] = None
                    metric["delta"] = None
                if transition == "racket":
                    evidence["previous"] = {
                        "archive_sha256": pins["previous"][name]["sha256"],
                        "migrated_from_racket": True,
                    }
                else:
                    evidence["previous"] = {
                        "archive_sha256": pins["previous"][name]["sha256"],
                        "migrated_from_profile": transition,
                    }
                evidence["candidate"].update(
                    game_sha256=cand_hash,
                    archive_sha256=pins["candidate"][name]["sha256"],
                    binary_sha256=manifests[name, "candidate"]["matchplay_sha256"],
                )
                cand_replay = cand_path.with_suffix(".SC2Replay")
                if cand_replay.is_file():
                    cand_game = read(cand_path)
                    evidence["opening_milestones"] = extract_opening_milestones(
                        cand_replay,
                        int(cand_game.get("player_id") or 1),
                        str(cand_game.get("race") or manifests[name, "candidate"]["race"]),
                        game=cand_game,
                    )
                check_opening_health(name, evidence, cheese_profiles=CHEESE)
                profile["pairs"].append(evidence)
                continue
            paths = [run / name / f"{side}.json" for side in ARMS]
            hashes = [sha256(path) for path in paths]
            for side, path in zip(ARMS, paths, strict=True):
                check_game(
                    path, fixture, manifests[name, side], pins[side][name]["sha256"]
                )
            row = compare_pair(*paths)
            if [sha256(path) for path in paths] != hashes:
                raise ValueError(
                    f"{run}/{name}: game report changed during verification"
                )
            if any(
                arm["apm"]["accepted_unit_orders_per_minute"] <= 0
                for arm in (row["before"], row["after"])
            ):
                raise ValueError(f"{run}/{name}: missing accepted unit orders")
            evidence = dict(pair_summary(row), run=str(run))
            for side, game_hash in zip(ARMS, hashes, strict=True):
                evidence[side].update(
                    game_sha256=game_hash,
                    archive_sha256=pins[side][name]["sha256"],
                    binary_sha256=manifests[name, side]["matchplay_sha256"],
                )
            cand_replay = paths[1].with_suffix(".SC2Replay")
            if cand_replay.is_file():
                cand_game = read(paths[1])
                evidence["opening_milestones"] = extract_opening_milestones(
                    cand_replay,
                    int(cand_game.get("player_id") or 1),
                    str(cand_game.get("race") or manifests[name, "candidate"]["race"]),
                    game=cand_game,
                )
            check_opening_health(name, evidence, cheese_profiles=CHEESE)
            profile["pairs"].append(evidence)
    if sha256(plan_path) != plan_hash:
        raise ValueError("Release plan changed during opening verification")
    select(folder, "refresh-" + pins["source"][:12])
    pairs = [pair for profile in profiles.values() for pair in profile["pairs"]]
    return {
        "source": pins["source"],
        "plan_sha256": plan_hash,
        "profiles": profiles,
        "pair_count": len(pairs),
        "changed_order_pairs": sum(
            pair["first_changed_order"] is not None for pair in pairs
        ),
    }
