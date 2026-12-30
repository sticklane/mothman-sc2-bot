"""Quantitative combat DPS, weapon-uptime, focus-fire, Blink, and Disruptor Nova audit.

Reads captured arena runs (arena.json, data.pb, <loop>.pb, sent.json, p2_sent.json) and
reports per-race and per-unit-type weapon efficiency, reload-move stride, stuck-moving lag,
focus-fire concentration, damaged-enemy persistence, Blink survival/CD burn, DisruptorPhased
orb steering/hit rate, and swapped-side trade breakdowns.
"""

from __future__ import annotations

import argparse
import bisect
import json
import math
import os
import sys
from collections import Counter, defaultdict
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path
from typing import Any

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import pro_macro_extract as PME

PROTOSS_UIDS: frozenset[int] = frozenset({
    4, 73, 74, 75, 76, 77, 78, 79, 80, 81, 82, 83, 84, 85, 136, 141, 311, 495, 496, 694,
})
TERRAN_UIDS: frozenset[int] = frozenset({
    32, 33, 34, 35, 45, 48, 49, 50, 51, 52, 53, 54, 55, 56, 57, 484, 498, 500, 689, 691, 692, 734,
})
ZERG_UIDS: frozenset[int] = frozenset({
    9, 104, 105, 106, 107, 108, 109, 110, 111, 112, 114, 126, 489, 493, 494, 499, 502, 503, 504, 688, 693,
})
WORKER_UIDS: frozenset[int] = frozenset({45, 84, 104})
BLINK_ABILS: frozenset[int] = frozenset({1442, 3687})
MOVE_ABILS: frozenset[int] = frozenset({16, 3794})
ATTACK_ABILS: frozenset[int] = frozenset({23, 3674})
AOE_POINT_ABILS: frozenset[int] = frozenset({
    74,    # Fungal Growth
    1036,  # Psi Storm
    1628,  # EMP Round
    2063,  # Blinding Cloud
    2338,  # Corrosive Bile
    2346,  # Purification Nova
    2542,  # Parasitic Bomb
    2558,  # Liberator AG Zone
    2588,  # KD8 Charge
    3753,  # Anti-Armor Missile
})
AOE_OVERLAP_RADIUS: float = 2.5
AOE_OVERLAP_WINDOW_LOOPS: int = 44
KITE_DIR_NAMES: tuple[str, ...] = (
    "fwd",
    "fwd_left",
    "left",
    "back_left",
    "back",
    "back_right",
    "right",
    "fwd_right",
)
DISRUPTOR_PHASED_UID: int = 733
BLINK_COOLDOWN_LOOPS: int = 157
NOVA_HIT_RADIUS: float = 2.2
NOVA_HIT_DAMAGE_MIN: float = 80.0
LOOPS_PER_SEC: float = 22.4


def race_of_uid(uid: int) -> str:
    if uid in PROTOSS_UIDS:
        return "Protoss"
    if uid in TERRAN_UIDS:
        return "Terran"
    if uid in ZERG_UIDS:
        return "Zerg"
    return "Other"


def quantile(values: list[float], q: float) -> float:
    if not values:
        return 0.0
    ordered = sorted(values)
    idx = min(len(ordered) - 1, max(0, int(q * len(ordered))))
    return float(ordered[idx])


def max_weapon_range_for(
    weapons: list[tuple[int, float, float, float]],
    target_flying: bool,
) -> float | None:
    """Return max applicable weapon range for ground (1), air (2), or any (3) targets."""
    best: float | None = None
    for wtype, wrange, _, _ in weapons:
        if (wtype == 3 or (wtype == 2 and target_flying) or (wtype == 1 and not target_flying)) and (
            best is None or wrange > best
        ):
            best = wrange
    return best


def max_weapon_damage_for(
    weapons: list[tuple[int, float, float, float]],
    target_flying: bool,
) -> float:
    """Return max applicable single-shot base damage for ground (1), air (2), or any (3) targets."""
    best = 0.0
    for wtype, _, _, wdmg in weapons:
        if (wtype == 3 or (wtype == 2 and target_flying) or (wtype == 1 and not target_flying)) and wdmg > best:
            best = float(wdmg)
    return best


def kite_direction_bin(rel_angle_rad: float) -> int:
    """Map relative move angle (-pi, pi] (0=toward enemy, pi=away) to 8 45-degree sectors."""
    return math.floor((rel_angle_rad + math.pi / 8.0) / (math.pi / 4.0)) % 8


def load_weapon_table(
    data_pb_path: Path,
) -> tuple[dict[int, str], dict[int, list[tuple[int, float, float, float]]]]:
    """Parse exact unit names and weapon profiles (type, range, speed, damage) from data.pb."""
    from s2clientprotocol import sc2api_pb2

    resp = sc2api_pb2.Response.FromString(data_pb_path.read_bytes())
    names: dict[int, str] = {}
    weapons: dict[int, list[tuple[int, float, float, float]]] = {}
    for u in resp.data.units:
        names[int(u.unit_id)] = str(u.name)
        weapons[int(u.unit_id)] = [
            (int(w.type), float(w.range), float(w.speed), float(w.damage))
            for w in u.weapons
        ]
    return names, weapons


def find_capture_dir(case_dir: Path) -> Path | None:
    replays = case_dir / "replays"
    if not replays.is_dir():
        return None
    for inp in sorted(replays.glob("*.inputs-*")):
        for sub in sorted(inp.iterdir()):
            if sub.is_dir() and (sub / "data.pb").is_file():
                return sub
    return None


def parse_obs(path: Path) -> Any:
    from s2clientprotocol import sc2api_pb2

    resp = sc2api_pb2.Response.FromString(path.read_bytes())
    if resp.HasField("observation"):
        return resp.observation.observation
    return None


def summarize_wire_cmd_mix(
    payload: dict[str, Any],
    start_loop: int,
    end_loop: int,
) -> dict[str, int]:
    """Count accepted unit-commands by action class across [start_loop, end_loop]."""
    c: Counter[str] = Counter()
    for t_str, cmds in payload.items():
        t = int(t_str)
        if not (start_loop <= t <= end_loop):
            continue
        for cmd in cmds:
            if cmd.get("result") != 1:
                continue
            ab = int(cmd.get("ability") or 0)
            n_u = max(1, len(cmd.get("units") or ()))
            if ab in ATTACK_ABILS:
                if int(cmd.get("target") or 0) > 0:
                    c["direct_target_cmds"] += 1
                    c["direct_target_unit_cmds"] += n_u
                else:
                    c["attack_point_cmds"] += 1
                    c["attack_point_unit_cmds"] += n_u
            elif ab in MOVE_ABILS:
                c["move_cmds"] += 1
                c["move_unit_cmds"] += n_u
            elif ab in BLINK_ABILS:
                c["blink_cmds"] += 1
                c["blink_unit_cmds"] += n_u
            else:
                c["other_cmds"] += 1
                c["other_unit_cmds"] += n_u
    return dict(c)


def analyze_p1_frames(
    frames: list[tuple[int, Any]],
    sent_raw: dict[str, Any],
    uid_names: dict[int, str],
    weapon_table: dict[int, list[tuple[int, float, float, float]]],
    step_loops: int = 4,
) -> dict[str, Any]:
    """Compute exact P1 frame-by-frame weapon-uptime, focus-fire, Blink, and Disruptor metrics."""
    unit_stats: dict[str, Counter[str]] = defaultdict(Counter)
    unit_streaks: dict[str, list[int]] = defaultdict(list)
    race_streaks: dict[str, list[int]] = defaultdict(list)
    all_mv_dists: list[float] = []
    reload_mv_dists: list[float] = []
    race_reload_mv_dists: dict[str, list[float]] = defaultdict(list)
    unit_reload_mv_dists: dict[str, list[float]] = defaultdict(list)

    focus_conc_sum = 0.0
    focus_ticks = 0
    distinct_tgt_sum = 0
    damaged_enemy_ticks = 0

    blink_events: list[dict[str, Any]] = []
    orb_tracks: dict[int, dict[str, Any]] = {}
    aoe_casts: list[tuple[int, int, float, float]] = []
    aoe_overlaps = 0
    overkill_total_shots = 0
    overkill_wasted_shots = 0
    overkill_multi_volleys = 0
    overkill_wasted_volleys = 0
    kite_dir_counts: list[int] = [0] * 8

    prev_cd: dict[int, float] = {}
    prev_pos: dict[int, tuple[float, float]] = {}
    last_mv_origin: dict[int, tuple[str, int, float]] = {}
    cur_streak: dict[int, tuple[int, str, str]] = {}  # tag -> (ticks, uname, race)

    ticks: list[int] = []
    alive_at_tick: dict[int, set[int]] = {}
    ground_ehp_at_tick: dict[int, dict[int, tuple[int, float, float, float]]] = {}

    for tick, obs in frames:
        if obs is None:
            continue
        ticks.append(tick)
        own_combat: list[Any] = []
        enemies: list[Any] = []
        own_tags: set[int] = set()
        ground_ehp: dict[int, tuple[int, float, float, float]] = {}

        for u in obs.raw_data.units:
            if getattr(u, "display_type", 1) != 1 or getattr(u, "is_hallucination", False) or u.health <= 0:
                continue
            ehp = float(u.health + getattr(u, "shield", 0.0))
            ux, uy = float(u.pos.x), float(u.pos.y)
            if not getattr(u, "is_flying", False) and int(u.unit_type) != DISRUPTOR_PHASED_UID:
                ground_ehp[int(u.tag)] = (int(u.alliance), ux, uy, ehp)
            if u.alliance == 1:
                own_tags.add(int(u.tag))
                if int(u.unit_type) == DISRUPTOR_PHASED_UID:
                    tr = orb_tracks.setdefault(
                        int(u.tag),
                        {
                            "tag": int(u.tag),
                            "spawn_tick": tick,
                            "last_tick": tick,
                            "last_pos": (ux, uy),
                            "steer_cmds": 0,
                        },
                    )
                    tr["last_tick"] = tick
                    tr["last_pos"] = (ux, uy)
                elif int(u.unit_type) not in WORKER_UIDS and weapon_table.get(int(u.unit_type)):
                    own_combat.append(u)
            elif u.alliance == 4:
                enemies.append(u)

        alive_at_tick[tick] = own_tags
        ground_ehp_at_tick[tick] = ground_ehp

        sent_mv: dict[int, tuple[float, float]] = {}
        sent_atk_tgt: set[int] = set()
        sent_atk_tgt_map: dict[int, int] = {}
        sent_atk_pt: set[int] = set()
        sent_blinks: list[tuple[int, float, float]] = []
        sent_aoe: list[tuple[int, float, float, int]] = []
        for cmd in sent_raw.get(str(tick), ()):
            if cmd.get("result") != 1 or cmd.get("queued"):
                continue
            ab = int(cmd.get("ability") or 0)
            utags = [int(x) for x in (cmd.get("units") or ())]
            if ab in MOVE_ABILS:
                mx, my = float(cmd.get("x") or 0.0), float(cmd.get("y") or 0.0)
                for ut in utags:
                    sent_mv[ut] = (mx, my)
                    if ut in orb_tracks:
                        orb_tracks[ut]["steer_cmds"] += 1
            elif ab in ATTACK_ABILS:
                tgt = int(cmd.get("target") or 0)
                if tgt > 0:
                    sent_atk_tgt.update(utags)
                    for ut in utags:
                        sent_atk_tgt_map[ut] = tgt
                else:
                    sent_atk_pt.update(utags)
            elif ab in BLINK_ABILS:
                bx, by = float(cmd.get("x") or 0.0), float(cmd.get("y") or 0.0)
                for ut in utags:
                    sent_blinks.append((ut, bx, by))
            elif ab in AOE_POINT_ABILS:
                ax, ay = float(cmd.get("x") or 0.0), float(cmd.get("y") or 0.0)
                atgt = int(cmd.get("target") or 0)
                for _ in utags or [0]:
                    sent_aoe.append((ab, ax, ay, atgt))

        enemy_by_tag = {int(e.tag): e for e in enemies}
        tick_targets: list[int] = []

        for u in own_combat:
            utag = int(u.tag)
            uid = int(u.unit_type)
            uname = uid_names.get(uid, f"uid_{uid}")
            urace = race_of_uid(uid)
            st = unit_stats[uname]
            st["alive_ticks"] += 1

            cd = float(u.weapon_cooldown)
            pcd = prev_cd.get(utag)
            if pcd is not None and cd > pcd + 0.05:
                st["shots_fired"] += 1
            prev_cd[utag] = cd

            u_weps = weapon_table.get(uid, [])
            ux, uy, ur = float(u.pos.x), float(u.pos.y), float(u.radius)

            in_range_enemies: list[tuple[Any, float, float]] = []
            near_enemies: list[tuple[Any, float, float]] = []
            for e in enemies:
                wrange = max_weapon_range_for(u_weps, bool(getattr(e, "is_flying", False)))
                if wrange is None:
                    continue
                edge_d = math.hypot(ux - float(e.pos.x), uy - float(e.pos.y)) - ur - float(e.radius)
                margin = edge_d - wrange
                ehp = float(e.health + getattr(e, "shield", 0.0))
                if margin <= 0.15:
                    in_range_enemies.append((e, edge_d, ehp))
                elif margin <= 3.0:
                    near_enemies.append((e, edge_d, ehp))

            if utag in sent_mv:
                mx, my = sent_mv[utag]
                mdist = math.hypot(mx - ux, my - uy)
                all_mv_dists.append(mdist)
                if cd > 0.0:
                    reload_mv_dists.append(mdist)
                    race_reload_mv_dists[urace].append(mdist)
                    unit_reload_mv_dists[uname].append(mdist)
                if not in_range_enemies:
                    orig = "sent_out_of_range"
                elif cd > 0.0:
                    orig = "sent_in_range_reloading"
                else:
                    orig = "sent_in_range_ready"
                last_mv_origin[utag] = (orig, tick, mdist)

            cur_ab = int(u.orders[0].ability_id) if u.orders else 0
            cur_tgt = int(getattr(u.orders[0], "target_unit_tag", 0)) if u.orders else 0

            def _flush_streak(tag_key: int) -> None:
                prev_st = cur_streak.pop(tag_key, None)
                if prev_st and prev_st[0] > 0:
                    dur_loops = prev_st[0] * step_loops
                    unit_streaks[prev_st[1]].append(dur_loops)
                    race_streaks[prev_st[2]].append(dur_loops)
                    race_streaks["ALL"].append(dur_loops)

            if in_range_enemies:
                st["in_range_ticks"] += 1
                if cd > 0.0:
                    _flush_streak(utag)
                    st["cd_active_in_range"] += 1
                    if cur_ab in MOVE_ABILS:
                        st["reloading_move_order"] += 1
                    if utag in sent_mv:
                        st["reloading_sent_move"] += 1
                else:
                    st["ready_in_range"] += 1
                    if cur_ab in MOVE_ABILS:
                        st["ready_move_order"] += 1
                        orig, st0, mdist = last_mv_origin.get(utag, ("prior_unknown", tick, 0.0))
                        st[orig] += 1
                        st["ready_move_age_sum"] += max(0, tick - st0)
                        if mdist >= 5.0:
                            st["ready_move_ge5t"] += 1
                        prev_cnt = cur_streak.get(utag, (0, uname, urace))[0]
                        cur_streak[utag] = (prev_cnt + 1, uname, urace)
                        pp = prev_pos.get(utag)
                        if pp is not None:
                            ne = min(in_range_enemies, key=lambda x: x[1])[0]
                            d_prev = math.hypot(pp[0] - float(ne.pos.x), pp[1] - float(ne.pos.y))
                            d_now = math.hypot(ux - float(ne.pos.x), uy - float(ne.pos.y))
                            if d_now > d_prev + 0.05:
                                st["ready_move_dir_away"] += 1
                            elif d_now < d_prev - 0.05:
                                st["ready_move_dir_fwd"] += 1
                            else:
                                st["ready_move_dir_lat"] += 1
                    else:
                        _flush_streak(utag)
                        if cur_ab in ATTACK_ABILS:
                            st["ready_atk_order"] += 1
                        else:
                            st["ready_other_order"] += 1
                    if utag in sent_mv:
                        st["ready_sent_move"] += 1
                    if utag in sent_atk_tgt:
                        st["ready_sent_direct_tgt"] += 1
                    if utag in sent_atk_pt:
                        st["ready_sent_atk_pt"] += 1

                if cur_ab in ATTACK_ABILS and cur_tgt in enemy_by_tag:
                    tick_targets.append(cur_tgt)
                    st["atk_with_tag_ticks"] += 1
                    min_ehp = min(x[2] for x in in_range_enemies)
                    tgt_e = enemy_by_tag[cur_tgt]
                    tgt_ehp = float(tgt_e.health + getattr(tgt_e, "shield", 0.0))
                    if tgt_ehp <= min_ehp + 15.0:
                        st["targeting_weakest_ticks"] += 1
            else:
                _flush_streak(utag)
                if near_enemies:
                    st["near_range_ticks"] += 1
                    if cd <= 0.0:
                        st["near_ready_ticks"] += 1
                        if cur_ab in MOVE_ABILS:
                            st["near_ready_move_order"] += 1
                            pp = prev_pos.get(utag)
                            if pp is not None:
                                ne = min(near_enemies, key=lambda x: x[1])[0]
                                d_prev = math.hypot(pp[0] - float(ne.pos.x), pp[1] - float(ne.pos.y))
                                d_now = math.hypot(ux - float(ne.pos.x), uy - float(ne.pos.y))
                                if d_now > d_prev + 0.05:
                                    st["near_ready_retreating"] += 1
                        elif cur_ab in ATTACK_ABILS:
                            st["near_ready_atk_order"] += 1

            prev_pos[utag] = (ux, uy)

        for e in enemies:
            ehp = float(e.health + getattr(e, "shield", 0.0))
            emax = max(1.0, float(getattr(e, "health_max", e.health) + getattr(e, "shield_max", getattr(e, "shield", 0.0))))
            if 0.0 < ehp / emax < 0.40:
                for u in own_combat:
                    wrange = max_weapon_range_for(weapon_table.get(int(u.unit_type), []), bool(getattr(e, "is_flying", False)))
                    if wrange is None:
                        continue
                    edge_d = (
                        math.hypot(float(u.pos.x) - float(e.pos.x), float(u.pos.y) - float(e.pos.y))
                        - float(u.radius)
                        - float(e.radius)
                    )
                    if edge_d <= wrange + 1.0:
                        damaged_enemy_ticks += 1
                        break

        if len(tick_targets) >= 2:
            tc = Counter(tick_targets)
            focus_conc_sum += tc.most_common(1)[0][1] / len(tick_targets)
            distinct_tgt_sum += len(tc)
            focus_ticks += 1

        own_map = {int(u.tag): u for u in own_combat}

        # (1) Overkill / wasted-lethal-shot tracking on same-tick direct-target volleys
        volley_by_tgt: dict[int, list[float]] = defaultdict(list)
        for utag, tgt in sent_atk_tgt_map.items():
            u = own_map.get(utag)
            e = enemy_by_tag.get(tgt)
            if u is None or e is None:
                continue
            dmg = max_weapon_damage_for(
                weapon_table.get(int(u.unit_type), []), bool(getattr(e, "is_flying", False))
            )
            if dmg > 0.0:
                volley_by_tgt[tgt].append(dmg)
        for tgt, dmgs in volley_by_tgt.items():
            e = enemy_by_tag[tgt]
            e_ehp = float(e.health + getattr(e, "shield", 0.0))
            overkill_total_shots += len(dmgs)
            if len(dmgs) >= 2:
                overkill_multi_volleys += 1
                cum = 0.0
                wasted = 0
                for d in sorted(dmgs, reverse=True):
                    if cum >= e_ehp:
                        wasted += 1
                    cum += d
                if wasted > 0:
                    overkill_wasted_shots += wasted
                    overkill_wasted_volleys += 1

        # (2) AoE spell overlap tracking (same ability within 2.5t and <= 44 loops)
        for ab, ax, ay, atgt in sent_aoe:
            if atgt > 0 and ax == 0.0 and ay == 0.0 and atgt in enemy_by_tag:
                te = enemy_by_tag[atgt]
                ax, ay = float(te.pos.x), float(te.pos.y)
            if any(
                pab == ab
                and 0 <= tick - pt <= AOE_OVERLAP_WINDOW_LOOPS
                and math.hypot(ax - px, ay - py) <= AOE_OVERLAP_RADIUS
                for pt, pab, px, py in aoe_casts
            ):
                aoe_overlaps += 1
            aoe_casts.append((tick, ab, ax, ay))

        # (3) Multimodal directional kite/flank binning relative to local enemy axis
        if enemies and sent_mv:
            for utag, (mx, my) in sent_mv.items():
                u = own_map.get(utag)
                if u is None:
                    continue
                ux, uy = float(u.pos.x), float(u.pos.y)
                if math.hypot(mx - ux, my - uy) < 0.5:
                    continue
                near_e = [
                    e for e in enemies if math.hypot(ux - float(e.pos.x), uy - float(e.pos.y)) <= 14.0
                ]
                if near_e:
                    ex = sum(float(e.pos.x) for e in near_e) / len(near_e)
                    ey = sum(float(e.pos.y) for e in near_e) / len(near_e)
                else:
                    ne = min(enemies, key=lambda e: math.hypot(ux - float(e.pos.x), uy - float(e.pos.y)))
                    ex, ey = float(ne.pos.x), float(ne.pos.y)
                enemy_ang = math.atan2(ey - uy, ex - ux)
                move_ang = math.atan2(my - uy, mx - ux)
                rel_ang = math.atan2(math.sin(move_ang - enemy_ang), math.cos(move_ang - enemy_ang))
                kite_dir_counts[kite_direction_bin(rel_ang)] += 1

        for btag, bx, by in sent_blinks:
            u = own_map.get(btag)
            if u is None or not enemies:
                continue
            ehp = float(u.health + getattr(u, "shield", 0.0))
            emax = max(1.0, float(getattr(u, "health_max", u.health) + getattr(u, "shield_max", getattr(u, "shield", 0.0))))
            ux, uy = float(u.pos.x), float(u.pos.y)
            d_before = min(math.hypot(ux - float(e.pos.x), uy - float(e.pos.y)) for e in enemies)
            d_after = min(math.hypot(bx - float(e.pos.x), by - float(e.pos.y)) for e in enemies)
            melee_after = min(
                (
                    math.hypot(bx - float(e.pos.x), by - float(e.pos.y))
                    for e in enemies
                    if max((w[1] for w in weapon_table.get(int(e.unit_type), [])), default=0.0) <= 4.5
                ),
                default=99.0,
            )
            blink_events.append({
                "tick": tick,
                "tag": btag,
                "ehp_frac": ehp / emax,
                "weapon_ready": float(u.weapon_cooldown) <= 0.0,
                "d_before": d_before,
                "d_after": d_after,
                "delta_d": d_after - d_before,
                "melee_after": melee_after,
            })

    # Flush remaining open streaks
    for _, (cnt, uname, urace) in list(cur_streak.items()):
        if cnt > 0:
            dur = cnt * step_loops
            unit_streaks[uname].append(dur)
            race_streaks[urace].append(dur)
            race_streaks["ALL"].append(dur)

    # Resolve Blink survival at +44, +88, +157 loops (7.0s Blink CD)
    if ticks:
        last_t = ticks[-1]
        for ev in blink_events:
            t0 = ev["tick"]
            t44 = min((t for t in ticks if t >= t0 + 44), default=last_t)
            t88 = min((t for t in ticks if t >= t0 + 88), default=last_t)
            t157 = min((t for t in ticks if t >= t0 + BLINK_COOLDOWN_LOOPS), default=last_t)
            ev["survived_44"] = ev["tag"] in alive_at_tick.get(t44, set())
            ev["survived_88"] = ev["tag"] in alive_at_tick.get(t88, set())
            ev["survived_157"] = ev["tag"] in alive_at_tick.get(t157, set())

    # Resolve DisruptorPhased (733) orb detonations & hit rate
    orb_results: list[dict[str, Any]] = []
    for tr in orb_tracks.values():
        lt = tr["last_tick"]
        ox, oy = tr["last_pos"]
        next_t = min((t for t in ticks if t > lt), default=None)
        prev_g = ground_ehp_at_tick.get(lt, {})
        next_g = ground_ehp_at_tick.get(next_t, {}) if next_t is not None else None
        nearest_enemy_d = min(
            (math.hypot(ox - gx, oy - gy) for al, gx, gy, _ in prev_g.values() if al == 4),
            default=99.0,
        )
        enemy_hits = 0
        friendly_hits = 0
        if next_g is not None:
            for gtag, (al, gx, gy, ehp0) in prev_g.items():
                if math.hypot(ox - gx, oy - gy) > NOVA_HIT_RADIUS:
                    continue
                if gtag not in next_g:
                    dmg = ehp0
                else:
                    dmg = ehp0 - next_g[gtag][3]
                if dmg >= NOVA_HIT_DAMAGE_MIN or (gtag not in next_g and ehp0 > 0):
                    if al == 4:
                        enemy_hits += 1
                    elif al == 1:
                        friendly_hits += 1
        orb_results.append({
            "tag": tr["tag"],
            "spawn_tick": tr["spawn_tick"],
            "detonate_tick": lt,
            "steer_cmds": tr["steer_cmds"],
            "steered": tr["steer_cmds"] > 0,
            "detonated": next_g is not None,
            "hit": enemy_hits > 0,
            "enemy_units_hit": enemy_hits,
            "friendly_units_hit": friendly_hits,
            "nearest_enemy_dist": round(nearest_enemy_d, 2),
        })

    return {
        "unit_stats": {k: dict(v) for k, v in unit_stats.items()},
        "unit_streaks": {k: list(v) for k, v in unit_streaks.items()},
        "race_streaks": {k: list(v) for k, v in race_streaks.items()},
        "all_mv_dists": all_mv_dists,
        "reload_mv_dists": reload_mv_dists,
        "race_reload_mv_dists": {k: list(v) for k, v in race_reload_mv_dists.items()},
        "unit_reload_mv_dists": {k: list(v) for k, v in unit_reload_mv_dists.items()},
        "focus_ticks": focus_ticks,
        "focus_conc_sum": focus_conc_sum,
        "distinct_tgt_sum": distinct_tgt_sum,
        "damaged_enemy_ticks": damaged_enemy_ticks,
        "blink_events": blink_events,
        "orb_results": orb_results,
        "overkill_total_shots": overkill_total_shots,
        "overkill_wasted_shots": overkill_wasted_shots,
        "overkill_multi_volleys": overkill_multi_volleys,
        "overkill_wasted_volleys": overkill_wasted_volleys,
        "aoe_casts_total": len(aoe_casts),
        "aoe_overlaps": aoe_overlaps,
        "kite_dir_counts": kite_dir_counts,
    }


def analyze_case_dir(
    case_dir: Path,
    uid_names: dict[int, str],
    weapon_table: dict[int, list[tuple[int, float, float, float]]],
) -> dict[str, Any]:
    arena = json.loads((case_dir / "arena.json").read_bytes())
    sc = arena["scenarios"][0]
    start_loop = int(sc["start_loop"])
    end_loop = int(sc["end_loop"])
    cap_dir = find_capture_dir(case_dir)
    if cap_dir is None:
        return {"id": sc["id"], "error": "no_capture"}

    sent_raw = json.loads((cap_dir / "sent.json").read_bytes()) if (cap_dir / "sent.json").is_file() else {}
    p2_sent_raw = json.loads((cap_dir / "p2_sent.json").read_bytes()) if (cap_dir / "p2_sent.json").is_file() else {}

    ticks = sorted(
        int(p.stem)
        for p in cap_dir.glob("*.pb")
        if p.stem.isdigit() and start_loop <= int(p.stem) <= end_loop
    )
    frames = [(t, parse_obs(cap_dir / f"{t}.pb")) for t in ticks]
    metrics = analyze_p1_frames(frames, sent_raw, uid_names, weapon_table)
    metrics.update({
        "id": sc["id"],
        "race": sc["race"],
        "enemy_race": sc["enemy_race"],
        "matchup": f"{sc['race'][0]}v{sc['enemy_race'][0]}",
        "terrain": sc.get("terrain", ""),
        "scoring_mode": sc.get("scoring_mode", "combat"),
        "multifront": bool(sc.get("concurrent_fights") or "multifront" in sc["id"]),
        "winner": sc["winner"],
        "p1_lost": float(sc["p1_lost_val"]),
        "p2_lost": float(sc["p2_lost_val"]),
        "p1_net": float(sc["p2_lost_val"]) - float(sc["p1_lost_val"]),
        "loops": int(end_loop - start_loop),
        "p1_cmd_mix": summarize_wire_cmd_mix(sent_raw, start_loop, end_loop),
        "p2_cmd_mix": summarize_wire_cmd_mix(p2_sent_raw, start_loop, end_loop),
    })
    return metrics


def summarize_unit_bucket(
    c: Counter[str],
    streaks: list[int],
    reload_dists: list[float],
    step_loops: int = 4,
) -> dict[str, Any]:
    ir = int(c.get("in_range_ticks", 0))
    rr = int(c.get("ready_in_range", 0))
    cd_up = int(c.get("cd_active_in_range", 0))
    rmv = int(c.get("ready_move_order", 0))
    al = int(c.get("alive_ticks", 0))
    at = int(c.get("atk_with_tag_ticks", 0))
    nr = int(c.get("near_ready_ticks", 0))
    shots = int(c.get("shots_fired", 0))
    rm_denom = max(1, rmv)
    return {
        "in_range_ticks": ir,
        "ready_in_range_ticks": rr,
        "in_range_cd_uptime_pct": round(100.0 * cd_up / max(1, ir), 1),
        "ready_move_order_pct": round(100.0 * rmv / max(1, rr), 1),
        "ready_move_from_reload_pct": round(100.0 * c.get("sent_in_range_reloading", 0) / rm_denom, 1),
        "ready_move_from_ready_pct": round(100.0 * c.get("sent_in_range_ready", 0) / rm_denom, 1),
        "ready_move_from_out_of_range_pct": round(100.0 * c.get("sent_out_of_range", 0) / rm_denom, 1),
        "reloading_move_order_pct": round(100.0 * c.get("reloading_move_order", 0) / max(1, cd_up), 1),
        "reload_move_stride_med_t": round(quantile(reload_dists, 0.5), 2),
        "reload_move_stride_p90_t": round(quantile(reload_dists, 0.9), 2),
        "stuck_moving_lag_med_loops": round(quantile([float(x) for x in streaks], 0.5)),
        "stuck_moving_lag_p90_loops": round(quantile([float(x) for x in streaks], 0.9)),
        "mean_move_age_loops": round(c.get("ready_move_age_sum", 0) / rm_denom, 1),
        "shots_fired": shots,
        "shots_per_alive_sec": round(shots / max(1e-6, al * step_loops / LOOPS_PER_SEC), 2),
        "shots_per_in_range_sec": round(shots / max(1e-6, ir * step_loops / LOOPS_PER_SEC), 2),
        "near_range_ready_retreat_pct": round(100.0 * c.get("near_ready_retreating", 0) / max(1, nr), 1),
        "targeting_weakest_pct": round(100.0 * c.get("targeting_weakest_ticks", 0) / max(1, at), 1),
    }


def summarize_blink_events(events: list[dict[str, Any]]) -> dict[str, Any]:
    n = len(events)
    if not n:
        return {"total": 0}
    rescue = [e for e in events if e["ehp_frac"] < 0.45]
    mid = [e for e in events if 0.45 <= e["ehp_frac"] < 0.75]
    healthy = [e for e in events if e["ehp_frac"] >= 0.75]
    away = [e for e in events if e["delta_d"] > 1.5]
    fwd = [e for e in events if e["delta_d"] < -1.5]
    fwd_melee = [e for e in fwd if e["ehp_frac"] >= 0.65 and e.get("melee_after", 99.0) < 4.0]
    hlth_out = [e for e in healthy if e["d_before"] <= 7.0 and e["d_after"] > 7.0]
    hlth_died_cd = [e for e in healthy if not e.get("survived_157", True)]
    rdy = [e for e in events if e["weapon_ready"]]
    return {
        "total": n,
        "rescue_lt45": len(rescue),
        "rescue_surv44_pct": round(100.0 * sum(1 for e in rescue if e.get("survived_44")) / max(1, len(rescue)), 1),
        "mid_45_75": len(mid),
        "healthy_ge75": len(healthy),
        "healthy_out_of_range": len(hlth_out),
        "healthy_died_on_7s_cd": len(hlth_died_cd),
        "healthy_died_on_7s_cd_pct": round(100.0 * len(hlth_died_cd) / max(1, len(healthy)), 1),
        "away": len(away),
        "forward": len(fwd),
        "forward_into_melee_lt4t": len(fwd_melee),
        "forward_surv44_pct": round(100.0 * sum(1 for e in fwd if e.get("survived_44")) / max(1, len(fwd)), 1),
        "weapon_ready_blink_pct": round(100.0 * len(rdy) / n, 1),
        "surv44_pct": round(100.0 * sum(1 for e in events if e.get("survived_44")) / n, 1),
        "surv88_pct": round(100.0 * sum(1 for e in events if e.get("survived_88")) / n, 1),
    }


def summarize_orb_results(orbs: list[dict[str, Any]]) -> dict[str, Any]:
    n = len(orbs)
    if not n:
        return {"orbs_spawned": 0}
    steered = sum(1 for o in orbs if o["steered"])
    detonated = [o for o in orbs if o["detonated"]]
    hits = sum(1 for o in detonated if o["hit"])
    return {
        "orbs_spawned": n,
        "orbs_steered": steered,
        "steer_rate_pct": round(100.0 * steered / n, 1),
        "total_steer_cmds": sum(int(o["steer_cmds"]) for o in orbs),
        "orbs_detonated": len(detonated),
        "orbs_hit": hits,
        "hit_rate_pct": round(100.0 * hits / max(1, len(detonated)), 1),
        "enemy_units_hit": sum(int(o["enemy_units_hit"]) for o in detonated),
        "friendly_units_hit": sum(int(o["friendly_units_hit"]) for o in detonated),
        "mean_detonation_nearest_enemy_dist": round(
            sum(float(o["nearest_enemy_dist"]) for o in orbs) / n, 2
        ),
    }


def summarize_coordination_and_multimodality(
    overkill_total_shots: int,
    overkill_wasted_shots: int,
    overkill_multi_volleys: int,
    overkill_wasted_volleys: int,
    aoe_casts_total: int,
    aoe_overlaps: int,
    kite_dir_counts: list[int],
) -> dict[str, Any]:
    """Summarize shot overkill, AoE overlap, and 8-sector directional kite/flank entropy."""
    bins = list(kite_dir_counts) if len(kite_dir_counts) == 8 else [0] * 8
    tot_mv = sum(bins)
    entropy = 0.0
    if tot_mv > 0:
        for cnt in bins:
            if cnt > 0:
                p = cnt / tot_mv
                entropy -= p * math.log2(p)
    left_cnt = bins[1] + bins[2] + bins[3]
    right_cnt = bins[5] + bins[6] + bins[7]
    lat_cnt = left_cnt + right_cnt
    bimodality = (2.0 * min(left_cnt, right_cnt) / lat_cnt) if lat_cnt > 0 else 0.0
    return {
        "total_direct_shots": int(overkill_total_shots),
        "wasted_lethal_shots": int(overkill_wasted_shots),
        "overkill_rate_pct": round(
            100.0 * overkill_wasted_shots / max(1, overkill_total_shots), 2
        ),
        "multi_shooter_volleys": int(overkill_multi_volleys),
        "wasted_volleys": int(overkill_wasted_volleys),
        "aoe_casts_total": int(aoe_casts_total),
        "aoe_overlaps": int(aoe_overlaps),
        "aoe_overlap_rate_pct": round(
            100.0 * aoe_overlaps / max(1, aoe_casts_total), 2
        ),
        "kite_move_cmds": int(tot_mv),
        "kite_dir_entropy_bits": round(entropy, 3),
        "lateral_flank_pct": round(100.0 * lat_cnt / max(1, tot_mv), 1),
        "flank_bimodality": round(bimodality, 3),
        "kite_dir_bins": {
            KITE_DIR_NAMES[i]: int(bins[i]) for i in range(8)
        },
    }


def summarize_arm(
    records: dict[str, dict[str, Any]],
    uid_names: dict[int, str],
    min_unit_ir: int = 80,
) -> dict[str, Any]:
    name_to_race = {uname: race_of_uid(uid) for uid, uname in uid_names.items()}
    by_race_c: dict[str, Counter[str]] = defaultdict(Counter)
    by_unit_c: dict[str, Counter[str]] = defaultdict(Counter)
    by_race_s: dict[str, list[int]] = defaultdict(list)
    by_unit_s: dict[str, list[int]] = defaultdict(list)
    by_race_d: dict[str, list[float]] = defaultdict(list)
    by_unit_d: dict[str, list[float]] = defaultdict(list)
    all_mv: list[float] = []
    rel_mv: list[float] = []
    blinks: list[dict[str, Any]] = []
    orbs: list[dict[str, Any]] = []
    ok_shots = 0
    ok_wasted = 0
    ok_mvol = 0
    ok_wvol = 0
    aoe_tot = 0
    aoe_ov = 0
    kite_bins = [0] * 8

    focus_by_race: dict[str, dict[str, float]] = defaultdict(lambda: defaultdict(float))
    p1_wire: Counter[str] = Counter()

    for rec in records.values():
        if rec.get("error"):
            continue
        all_mv.extend(rec["all_mv_dists"])
        rel_mv.extend(rec["reload_mv_dists"])
        blinks.extend(rec["blink_events"])
        orbs.extend(rec["orb_results"])
        ok_shots += int(rec.get("overkill_total_shots", 0))
        ok_wasted += int(rec.get("overkill_wasted_shots", 0))
        ok_mvol += int(rec.get("overkill_multi_volleys", 0))
        ok_wvol += int(rec.get("overkill_wasted_volleys", 0))
        aoe_tot += int(rec.get("aoe_casts_total", 0))
        aoe_ov += int(rec.get("aoe_overlaps", 0))
        rec_bins = rec.get("kite_dir_counts") or [0] * 8
        for idx_b in range(min(8, len(rec_bins))):
            kite_bins[idx_b] += int(rec_bins[idx_b])
        p1_wire.update(rec.get("p1_cmd_mix") or {})

        for r, ls in rec["race_streaks"].items():
            by_race_s[r].extend(ls)
        for u, ls in rec["unit_streaks"].items():
            by_unit_s[u].extend(ls)
        for r, ds in rec["race_reload_mv_dists"].items():
            by_race_d[r].extend(ds)
        for u, ds in rec["unit_reload_mv_dists"].items():
            by_unit_d[u].extend(ds)
        for uname, st in rec["unit_stats"].items():
            r = name_to_race.get(uname, "Other")
            by_unit_c[uname].update(st)
            by_race_c[r].update(st)
            by_race_c["ALL"].update(st)

        for grp in ("ALL", rec["race"]):
            focus_by_race[grp]["ticks"] += rec["focus_ticks"]
            focus_by_race[grp]["conc_sum"] += rec["focus_conc_sum"]
            focus_by_race[grp]["dtgt_sum"] += rec["distinct_tgt_sum"]
            focus_by_race[grp]["damaged_enemy_ticks"] += rec["damaged_enemy_ticks"]

    races_out = {}
    for r in ("Protoss", "Terran", "Zerg", "ALL"):
        dists = rel_mv if r == "ALL" else by_race_d[r]
        races_out[r] = summarize_unit_bucket(by_race_c[r], by_race_s[r], dists)

    units_out = {}
    for uname in sorted(by_unit_c, key=lambda u: -by_unit_c[u].get("in_range_ticks", 0)):
        if by_unit_c[uname].get("in_range_ticks", 0) < min_unit_ir:
            continue
        units_out[uname] = summarize_unit_bucket(by_unit_c[uname], by_unit_s[uname], by_unit_d[uname])

    focus_out = {}
    for grp in ("ALL", "Protoss", "Terran", "Zerg"):
        d = focus_by_race[grp]
        ft = max(1.0, d["ticks"])
        focus_out[grp] = {
            "focus_ticks": int(d["ticks"]),
            "focus_concentration": round(d["conc_sum"] / ft, 3),
            "mean_distinct_targets": round(d["dtgt_sum"] / ft, 2),
            "damaged_enemy_persistence_ticks": int(d["damaged_enemy_ticks"]),
        }

    tot_u = max(
        1,
        p1_wire["direct_target_unit_cmds"]
        + p1_wire["attack_point_unit_cmds"]
        + p1_wire["move_unit_cmds"]
        + p1_wire["blink_unit_cmds"]
        + p1_wire["other_unit_cmds"],
    )
    wire_out = {
        "total_unit_cmds": tot_u,
        "direct_target_pct": round(100.0 * p1_wire["direct_target_unit_cmds"] / tot_u, 1),
        "attack_point_pct": round(100.0 * p1_wire["attack_point_unit_cmds"] / tot_u, 1),
        "move_pct": round(100.0 * p1_wire["move_unit_cmds"] / tot_u, 1),
        "blink_pct": round(100.0 * p1_wire["blink_unit_cmds"] / tot_u, 1),
        "other_pct": round(100.0 * p1_wire["other_unit_cmds"] / tot_u, 1),
    }

    return {
        "cases": sum(1 for r in records.values() if not r.get("error")),
        "all_move_stride_med_t": round(quantile(all_mv, 0.5), 2),
        "all_move_stride_p90_t": round(quantile(all_mv, 0.9), 2),
        "reload_move_stride_med_t": round(quantile(rel_mv, 0.5), 2),
        "reload_move_stride_p90_t": round(quantile(rel_mv, 0.9), 2),
        "by_race": races_out,
        "by_unit": units_out,
        "focus": focus_out,
        "p1_wire_cmd_mix": wire_out,
        "blink": summarize_blink_events(blinks),
        "disruptor_orbs": summarize_orb_results(orbs),
        "coordination": summarize_coordination_and_multimodality(
            ok_shots, ok_wasted, ok_mvol, ok_wvol, aoe_tot, aoe_ov, kite_bins
        ),
    }


def summarize_swapped_trade(
    arm_p1_recs: dict[str, dict[str, Any]],
    base_p1_recs: dict[str, dict[str, Any]],
) -> dict[str, Any]:
    """Summarize 2N-game swapped-side trade (arm minus baseline) across matched scenario IDs."""
    shared = sorted(set(arm_p1_recs) & set(base_p1_recs))
    by_race: dict[str, dict[str, float]] = defaultdict(lambda: defaultdict(float))
    by_mu: dict[str, dict[str, float]] = defaultdict(lambda: defaultdict(float))
    by_mode: dict[str, dict[str, float]] = defaultdict(lambda: defaultdict(float))
    per_scenario: list[dict[str, Any]] = []

    for cid in shared:
        a = arm_p1_recs[cid]
        b = base_p1_recs[cid]
        if a.get("error") or b.get("error"):
            continue
        net_p1 = float(a["p1_net"])
        net_p2 = -float(b["p1_net"])
        comb = net_p1 + net_p2
        mu = a["matchup"]
        mode = (
            "multifront"
            if a["multifront"]
            else (a["scoring_mode"] if a["scoring_mode"] != "combat" else f"combat-{a['terrain']}")
        )
        w1 = 1 if a["winner"] == "Mothman-P1" else 0
        l1 = 1 if a["winner"] == "Mothman-P2" else 0
        w2 = 1 if b["winner"] == "Mothman-P2" else 0
        l2 = 1 if b["winner"] == "Mothman-P1" else 0

        by_race[a["race"]]["games"] += 1
        by_race[a["race"]]["net"] += net_p1
        by_race[a["race"]]["wins"] += w1
        by_race[a["race"]]["losses"] += l1

        by_race[a["enemy_race"]]["games"] += 1
        by_race[a["enemy_race"]]["net"] += net_p2
        by_race[a["enemy_race"]]["wins"] += w2
        by_race[a["enemy_race"]]["losses"] += l2

        for bucket, key in ((by_mu, mu), (by_mode, mode)):
            bucket[key]["games"] += 2
            bucket[key]["net"] += comb
            bucket[key]["wins"] += w1 + w2
            bucket[key]["losses"] += l1 + l2

        per_scenario.append({
            "id": cid,
            "matchup": mu,
            "mode": mode,
            "net_as_p1": round(net_p1, 1),
            "net_as_p2": round(net_p2, 1),
            "combined_net": round(comb, 1),
            "winner_as_p1": a["winner"],
            "winner_as_p2": b["winner"],
        })

    per_scenario.sort(key=lambda r: r["combined_net"])
    total_net = sum(r["combined_net"] for r in per_scenario)
    total_games = 2 * len(per_scenario)
    total_wins = sum(int(d["wins"]) for d in by_race.values())
    total_losses = sum(int(d["losses"]) for d in by_race.values())

    def _clean(m: dict[str, dict[str, float]]) -> dict[str, dict[str, Any]]:
        return {
            k: {
                "games": int(v["games"]),
                "wins": int(v["wins"]),
                "losses": int(v["losses"]),
                "net": round(v["net"], 1),
                "net_per_game": round(v["net"] / max(1, v["games"]), 1),
            }
            for k, v in sorted(m.items())
        }

    return {
        "games": total_games,
        "wins": total_wins,
        "losses": total_losses,
        "draws": total_games - total_wins - total_losses,
        "combined_net": round(total_net, 1),
        "net_per_game": round(total_net / max(1, total_games), 1),
        "by_controlled_race": _clean(by_race),
        "by_matchup": _clean(by_mu),
        "by_mode": _clean(by_mode),
        "worst_scenarios": per_scenario[:10],
        "best_scenarios": list(reversed(per_scenario[-5:])),
    }


def load_arm_dir(
    run_dir: Path,
    uid_names: dict[int, str],
    weapon_table: dict[int, list[tuple[int, float, float, float]]],
) -> dict[str, dict[str, Any]]:
    recs: dict[str, dict[str, Any]] = {}
    for p in sorted(run_dir.iterdir()):
        if p.is_dir() and (p / "arena.json").is_file():
            recs[p.name] = analyze_case_dir(p, uid_names, weapon_table)
    return recs


def render_markdown(report: dict[str, Any], top_units: int = 12) -> str:
    lines: list[str] = ["# Combat DPS, Focus-Fire, Blink, and Disruptor Audit", ""]
    swapped = report.get("swapped_trade")
    if swapped:
        lines.append(
            f"## Swapped-Side Trade ({report['primary_label']} vs {report['baseline_label']}: "
            f"{swapped['games']} games, {swapped['wins']}W-{swapped['losses']}L-{swapped['draws']}D, "
            f"net {swapped['combined_net']:+.1f} / {swapped['net_per_game']:+.1f}/g)"
        )
        lines.append("")
        lines.append("| Controlled Race | Games | W-L | Net Trade | Net/Game |")
        lines.append("| :--- | ---: | :---: | ---: | ---: |")
        for r in ("Protoss", "Terran", "Zerg"):
            d = swapped["by_controlled_race"].get(r, {})
            if d:
                lines.append(f"| {r} | {d['games']} | {d['wins']}-{d['losses']} | {d['net']:+.1f} | {d['net_per_game']:+.1f} |")
        lines.append("")

    arms = report["arms"]
    lines.append("## Per-Race Weapon Uptime, Ready-Move Waste, Stride, Lag, Focus, Blink & Disruptor")
    lines.append("")
    lines.append(
        "| Arm | Race | CD Uptime | RdyMvOrd | FromReload | RelStride med/p90 | Lag med/p90 | Shots/s | Focus | LowHP Ticks |"
    )
    lines.append("| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |")
    for label, arm in arms.items():
        for r in ("ALL", "Protoss", "Terran", "Zerg"):
            b = arm["by_race"][r]
            f = arm["focus"][r]
            lines.append(
                f"| {label} | {r} | {b['in_range_cd_uptime_pct']:.1f}% | {b['ready_move_order_pct']:.1f}% "
                f"| {b['ready_move_from_reload_pct']:.1f}% | {b['reload_move_stride_med_t']:.2f}/{b['reload_move_stride_p90_t']:.2f}t "
                f"| {b['stuck_moving_lag_med_loops']}/{b['stuck_moving_lag_p90_loops']}L | {b['shots_per_alive_sec']:.2f} "
                f"| {f['focus_concentration']:.3f} | {f['damaged_enemy_persistence_ticks']} |"
            )
    lines.append("")

    lines.append("## Blink & DisruptorPhased Orb Summary")
    lines.append("")
    lines.append(
        "| Arm | Blinks | Rescue (<45%) surv44 | Healthy (>=75%) | Died on 7s CD | Fwd Melee (<4t) | Orbs | Steer % | Hit % | Det Dist |"
    )
    lines.append("| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |")
    for label, arm in arms.items():
        bl = arm["blink"]
        ob = arm["disruptor_orbs"]
        b_tot = bl.get("total", 0)
        b_res = f"{bl.get('rescue_lt45', 0)} ({bl.get('rescue_surv44_pct', 0.0):.1f}%)" if b_tot else "-"
        b_hlth = str(bl.get("healthy_ge75", 0)) if b_tot else "-"
        b_cd = f"{bl.get('healthy_died_on_7s_cd', 0)} ({bl.get('healthy_died_on_7s_cd_pct', 0.0):.1f}%)" if bl.get("healthy_ge75") else "-"
        b_fm = str(bl.get("forward_into_melee_lt4t", 0)) if b_tot else "-"
        o_tot = ob.get("orbs_spawned", 0)
        o_st = f"{ob.get('steer_rate_pct', 0.0):.1f}%" if o_tot else "-"
        o_ht = f"{ob.get('hit_rate_pct', 0.0):.1f}%" if o_tot else "-"
        o_dt = f"{ob.get('mean_detonation_nearest_enemy_dist', 0.0):.2f}t" if o_tot else "-"
        lines.append(f"| {label} | {b_tot} | {b_res} | {b_hlth} | {b_cd} | {b_fm} | {o_tot} | {o_st} | {o_ht} | {o_dt} |")
    lines.append("")

    lines.append("## Coordination & Multimodal Movement Summary")
    lines.append("")
    lines.append(
        "| Arm | Direct Shots | Wasted Lethal | Overkill % | AoE Casts | AoE Overlaps | Overlap % | Kite Moves | Dir Entropy (bits) | Lateral % | Flank Bimodality |"
    )
    lines.append("| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |")
    for label, arm in arms.items():
        co = arm.get("coordination") or {}
        lines.append(
            f"| {label} | {co.get('total_direct_shots', 0)} | {co.get('wasted_lethal_shots', 0)} "
            f"| {co.get('overkill_rate_pct', 0.0):.2f}% | {co.get('aoe_casts_total', 0)} "
            f"| {co.get('aoe_overlaps', 0)} | {co.get('aoe_overlap_rate_pct', 0.0):.2f}% "
            f"| {co.get('kite_move_cmds', 0)} | {co.get('kite_dir_entropy_bits', 0.0):.3f} "
            f"| {co.get('lateral_flank_pct', 0.0):.1f}% | {co.get('flank_bimodality', 0.0):.3f} |"
        )
    lines.append("")

    # Per-unit table for the primary arm (or all arms side-by-side)
    arm_labels = list(arms.keys())
    all_units = sorted(
        {u for a in arms.values() for u in a["by_unit"]},
        key=lambda u: -sum(a["by_unit"].get(u, {}).get("in_range_ticks", 0) for a in arms.values()),
    )[:top_units]
    if all_units:
        lines.append(f"## Top {len(all_units)} Unit Types (P1 Matched Metrics)")
        lines.append("")
        lines.append("| Unit | Arm | IR Ticks | CD Uptime | RdyMvOrd | RelStride med | Lag med/p90 | Shots | Shots/s | NearRet | WeakTgt |")
        lines.append("| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |")
        for uname in all_units:
            for label in arm_labels:
                b = arms[label]["by_unit"].get(uname)
                if not b:
                    continue
                lines.append(
                    f"| {uname} | {label} | {b['in_range_ticks']} | {b['in_range_cd_uptime_pct']:.1f}% "
                    f"| {b['ready_move_order_pct']:.1f}% | {b['reload_move_stride_med_t']:.2f}t "
                    f"| {b['stuck_moving_lag_med_loops']}/{b['stuck_moving_lag_p90_loops']}L | {b['shots_fired']} "
                    f"| {b['shots_per_alive_sec']:.2f} | {b['near_range_ready_retreat_pct']:.1f}% | {b['targeting_weakest_pct']:.1f}% |"
                )
        lines.append("")
    return "\n".join(lines)


KEY_UPGRADES_BY_RACE: dict[str, tuple[str, ...]] = {
    "Protoss": (
        "BlinkTech",
        "Charge",
        "ResonatingGlaives",
        "ExtendedThermalLance",
        "PsiStormTech",
        "ProtossGroundWeaponsLevel1",
        "ProtossGroundWeaponsLevel2",
        "ProtossGroundWeaponsLevel3",
        "ProtossGroundArmorsLevel1",
        "ProtossGroundArmorsLevel2",
        "ProtossGroundArmorsLevel3",
        "ProtossShieldsLevel1",
        "ObserverGraviticBooster",
    ),
    "Terran": (
        "Stimpack",
        "ShieldWall",
        "PunisherGrenades",
        "TerranInfantryWeaponsLevel1",
        "TerranInfantryWeaponsLevel2",
        "TerranInfantryWeaponsLevel3",
        "TerranInfantryArmorsLevel1",
        "TerranInfantryArmorsLevel2",
        "TerranInfantryArmorsLevel3",
        "TerranVehicleWeaponsLevel1",
        "TerranShipWeaponsLevel1",
        "PersonalCloaking",
        "BansheeCloak",
        "DrillClaws",
        "SmartServos",
    ),
    "Zerg": (
        "zerglingmovementspeed",
        "zerglingattackspeed",
        "GlialReconstitution",
        "CentrificalHooks",
        "EvolveGroovedSpines",
        "EvolveMuscularAugments",
        "ZergMeleeWeaponsLevel1",
        "ZergMeleeWeaponsLevel2",
        "ZergMissileWeaponsLevel1",
        "ZergMissileWeaponsLevel2",
        "ZergGroundArmorsLevel1",
        "ZergGroundArmorsLevel2",
        "ChitinousPlating",
        "LurkerRange",
        "DiggingClaws",
        "overlordspeed",
    ),
}

RACE_LETTER_TO_NAME: dict[str, str] = {"P": "Protoss", "T": "Terran", "Z": "Zerg"}

ECO_TIME_BUCKETS: tuple[tuple[str, int, int], ...] = (
    ("8-12m", 10752, 16128),
    ("12-16m", 16128, 21504),
    ("16-20m", 21504, 26880),
    ("20m+", 26880, 10**9),
)
ECO_METRIC_KEYS: tuple[str, ...] = (
    "active_mining_bases",
    "workers",
    "workers_at_180plus",
    "active_gas_geysers",
    "orbitals",
    "planetaries",
    "prod_sites",
    "minerals_bank",
    "gas_bank",
)
INTEL_FRESHNESS_KEYS: tuple[str, ...] = (
    "enemy_main_freshness_post3m",
    "enemy_exp_freshness_post5m",
    "enemy_main_rescout_gap_med_sec",
    "mean_vision_spread_post5m",
)
INTEL_TOOLS_BY_RACE: dict[str, tuple[str, ...]] = {
    "Protoss": (
        "hallucinated_phoenix",
        "observers",
        "adept_shades",
        "oracles_or_revelation",
        "spotter_pylons_or_depots",
        "exp_blockers_planted",
    ),
    "Terran": (
        "info_scans",
        "sensor_towers",
        "ravens",
        "spotter_pylons_or_depots",
        "exp_blockers_planted",
    ),
    "Zerg": (
        "changelings",
        "overseers",
        "overlord_perimeter_peak",
        "exp_blockers_planted",
    ),
}
INTEL_TOOL_KEYS_ALL: tuple[str, ...] = (
    "info_scans",
    "changelings",
    "hallucinated_phoenix",
    "observers",
    "overseers",
    "sensor_towers",
    "ravens",
    "adept_shades",
    "oracles_or_revelation",
    "spotter_pylons_or_depots",
    "overlord_perimeter_peak",
    "exp_blockers_planted",
)
EXP_BLOCKER_UNIT_TYPES: frozenset[str] = frozenset({
    "ZerglingBurrowed",
    "WidowMineBurrowed",
    "OracleStasisTrap",
})
GAME_CMD_EVENTS: frozenset[str] = frozenset({
    "NNet.Game.SCmdEvent",
    "NNet.Game.SCmdUpdateTargetPointEvent",
    "NNet.Game.SCmdUpdateTargetUnitEvent",
})
GAS_STRUCT_ALL_TYPES: frozenset[str] = frozenset({
    "Assimilator",
    "AssimilatorRich",
    "Refinery",
    "RefineryRich",
    "Extractor",
    "ExtractorRich",
})
GHOST_UNIT_TYPES: frozenset[str] = frozenset({"Ghost", "GhostAlternate", "GhostNova"})
WIDOW_MINE_UNIT_TYPES: frozenset[str] = frozenset({"WidowMine", "WidowMineBurrowed"})
DRILL_CLAWS_UPGRADE_NAMES: frozenset[str] = frozenset({"DrillClaws", "DrillingClaws"})
OVERLORD_SPEED_UPGRADE_NAMES: frozenset[str] = frozenset({"overlordspeed", "PneumatizedCarapace"})
PERSONAL_CLOAKING_MIN_GHOSTS: int = 2
DRILL_CLAWS_MIN_MINES: int = 3
GAS_5M_TICK: int = 6720
GAS_7M_TICK: int = 9408
BURST_BUCKET_LOOPS: int = 224

# Base75689 (SC2 4.10) replay.game.events m_abilLink mappings for burst attribution.
BASE75689_ABIL_LINK_FAMILIES: dict[int, str] = {
    42: "Move",
    45: "Attack",
    102: "RallyBuilding",
    119: "Harvest",
    120: "Harvest",
    121: "Harvest",
    147: "TrainOrMorph",
    155: "TrainOrMorph",
    159: "TrainOrMorph",
    172: "TrainOrMorph",
    184: "TrainOrMorph",
    193: "TrainOrMorph",
}
POST50_ATTACK_LINKS: frozenset[int] = frozenset({45, 46, 47, 48})
POST50_MOVE_LINKS: frozenset[int] = frozenset({42, 43})


def classify_game_cmd_family(
    abil: dict[str, Any] | None,
    *,
    base_build: int = 75689,
    abil_catalog: dict[tuple[int, int], Any] | None = None,
) -> str:
    """Map an SC2 replay.game.events m_abil dict into a readable command family."""
    if not isinstance(abil, dict):
        return "Smart"
    link = abil.get("m_abilLink")
    cmd_idx = abil.get("m_abilCmdIndex")
    if not isinstance(link, int):
        return "Smart"
    if base_build == 75689 and link in BASE75689_ABIL_LINK_FAMILIES:
        return BASE75689_ABIL_LINK_FAMILIES[link]
    if abil_catalog and isinstance(cmd_idx, int):
        spec = abil_catalog.get((link, cmd_idx))
        if spec is not None:
            name = getattr(spec, "name", None) or str(spec)
            if name:
                return str(name)
    if base_build != 75689:
        if link in POST50_MOVE_LINKS and cmd_idx == 0:
            return "Move"
        if link in POST50_ATTACK_LINKS and cmd_idx == 0:
            return "Attack"
    return f"Abil:{link}:{cmd_idx if cmd_idx is not None else 0}"

# Verified from 358 non-HSC28 pro replays (Dallas 2025, EWC 2025, FEL 2025, HSC27, IEM Katowice 2024).
PRO_APM_BENCHMARKS: dict[str, dict[str, Any]] = {
    "All": {
        "apm_p25": 278.0,
        "apm_median": 333.5,
        "apm_p75": 401.0,
        "effective_cmds_per_min": 130.1,
        "selections_per_min": 60.4,
        "control_groups_per_min": 139.5,
        "camera_per_min": 133.4,
        "peak_10s_cmds_per_min": 264.0,
        "peak_10s_apm": 558.0,
    },
    "Protoss": {
        "apm_p25": 245.0,
        "apm_median": 281.0,
        "apm_p75": 338.0,
        "effective_cmds_per_min": 130.4,
        "selections_per_min": 41.5,
        "control_groups_per_min": 103.5,
        "camera_per_min": 126.0,
        "peak_10s_cmds_per_min": 246.0,
        "gas_5m_range": "2.19..3.49",
        "shield_batteries_per_game": 3.74,
    },
    "Terran": {
        "apm_p25": 288.0,
        "apm_median": 303.9,
        "apm_p75": 368.0,
        "effective_cmds_per_min": 121.5,
        "selections_per_min": 55.7,
        "control_groups_per_min": 137.7,
        "camera_per_min": 133.5,
        "peak_10s_cmds_per_min": 246.0,
        "gas_5m_range": "2.61..3.13",
    },
    "Zerg": {
        "apm_p25": 385.0,
        "apm_median": 421.1,
        "apm_p75": 461.0,
        "effective_cmds_per_min": 142.8,
        "selections_per_min": 104.9,
        "control_groups_per_min": 162.5,
        "camera_per_min": 159.1,
        "peak_10s_cmds_per_min": 342.0,
        "gas_5m_range": "2.75..3.29",
    },
}


def extract_apm_burst_metrics(
    game_events: Any,
    our_user_id: int,
    end_tick: int,
    *,
    base_build: int = 75689,
    abil_catalog: dict[tuple[int, int], Any] | None = None,
) -> dict[str, Any]:
    """Compute SC2 APM, effective Cmds/min, Peak 10s bursts, ability breakdown, and Camera/min."""
    n_cmd = 0
    n_sel = 0
    n_grp = 0
    n_cam = 0
    cmd_buckets: Counter[int] = Counter()
    apm_buckets: Counter[int] = Counter()
    bucket_abilities: dict[int, Counter[str]] = defaultdict(Counter)
    last_abil: dict[str, Any] | None = None

    for ev in game_events or ():
        uid = (ev.get("_userid") or {}).get("m_userId")
        if uid != our_user_id:
            continue
        et = ev.get("_event")
        bucket = int(ev.get("_gameloop") or 0) // BURST_BUCKET_LOOPS
        if et == "NNet.Game.SCommandManagerResetEvent":
            last_abil = None
        elif et == "NNet.Game.SCmdEvent":
            n_cmd += 1
            cmd_buckets[bucket] += 1
            apm_buckets[bucket] += 1
            ab = ev.get("m_abil")
            data = ev.get("m_data") or {}
            if "TargetPoint" in data or "TargetUnit" in data:
                last_abil = ab
            else:
                last_abil = None
            fam = classify_game_cmd_family(
                ab, base_build=base_build, abil_catalog=abil_catalog
            )
            bucket_abilities[bucket][fam] += 1
        elif et in (
            "NNet.Game.SCmdUpdateTargetPointEvent",
            "NNet.Game.SCmdUpdateTargetUnitEvent",
        ):
            n_cmd += 1
            cmd_buckets[bucket] += 1
            apm_buckets[bucket] += 1
            fam = classify_game_cmd_family(
                last_abil, base_build=base_build, abil_catalog=abil_catalog
            )
            bucket_abilities[bucket][fam] += 1
        elif et == "NNet.Game.SSelectionDeltaEvent":
            n_sel += 1
            apm_buckets[bucket] += 1
        elif et == "NNet.Game.SControlGroupUpdateEvent":
            n_grp += 1
            apm_buckets[bucket] += 1
        elif et == "NNet.Game.SCameraUpdateEvent":
            n_cam += 1

    empty_breakdown: dict[str, Any] = {
        "bucket_sec": None,
        "total_cmds": 0,
        "rally_cmds": 0,
        "rally_pct": 0.0,
        "top_abilities": [],
        "by_ability": {},
    }
    if end_tick <= 0:
        return {
            "apm": 0.0,
            "effective_cmds_per_min": 0.0,
            "selections_per_min": 0.0,
            "control_groups_per_min": 0.0,
            "camera_per_min": 0.0,
            "peak_10s_cmds_per_min": 0.0,
            "peak_10s_apm": 0.0,
            "cmd_events": 0,
            "selection_events": 0,
            "control_group_events": 0,
            "camera_events": 0,
            "peak_10s_ability_breakdown": empty_breakdown,
        }

    dur_min = float(end_tick) / (LOOPS_PER_SEC * 60.0)
    peak_10s_cmds = 0.0
    breakdown = empty_breakdown
    if cmd_buckets:
        peak_b, peak_n = max(cmd_buckets.items(), key=lambda kv: (kv[1], -kv[0]))
        peak_10s_cmds = float(peak_n * 6)
        ab_cnt = bucket_abilities.get(peak_b) or Counter()
        rally_n = int(ab_cnt.get("RallyBuilding", 0))
        top5 = [
            {
                "ability": ab_name,
                "count": int(cnt),
                "pct": round(100.0 * cnt / max(1, peak_n), 1),
            }
            for ab_name, cnt in ab_cnt.most_common(5)
        ]
        breakdown = {
            "bucket_sec": int(peak_b * 10),
            "total_cmds": int(peak_n),
            "rally_cmds": rally_n,
            "rally_pct": round(100.0 * rally_n / max(1, peak_n), 1),
            "top_abilities": top5,
            "by_ability": dict(ab_cnt.most_common()),
        }
    peak_10s_apm = float(max(apm_buckets.values()) * 6) if apm_buckets else 0.0
    return {
        "apm": round((n_cmd + n_sel + n_grp) / dur_min, 1),
        "effective_cmds_per_min": round(n_cmd / dur_min, 1),
        "selections_per_min": round(n_sel / dur_min, 1),
        "control_groups_per_min": round(n_grp / dur_min, 1),
        "camera_per_min": round(n_cam / dur_min, 1),
        "peak_10s_cmds_per_min": round(peak_10s_cmds, 1),
        "peak_10s_apm": round(peak_10s_apm, 1),
        "cmd_events": n_cmd,
        "selection_events": n_sel,
        "control_group_events": n_grp,
        "camera_events": n_cam,
        "peak_10s_ability_breakdown": breakdown,
    }


def extract_early_gas_and_hygiene_metrics(
    our_race: str,
    end_tick: int,
    gas_init_ticks_by_tag: dict[int, int],
    upgrade_names: set[str],
    ghost_count: int,
    widow_mine_count: int,
    shield_battery_count: int,
) -> dict[str, Any]:
    """Compute 5m/7m gas counts, wasted Terran upgrades, and Protoss Shield Batteries."""
    gas_5m = (
        sum(1 for t in gas_init_ticks_by_tag.values() if t <= GAS_5M_TICK)
        if end_tick >= GAS_5M_TICK
        else None
    )
    gas_7m = (
        sum(1 for t in gas_init_ticks_by_tag.values() if t <= GAS_7M_TICK)
        if end_tick >= GAS_7M_TICK
        else None
    )
    cloak_done = "PersonalCloaking" in upgrade_names
    cloak_wasted = bool(cloak_done and ghost_count < PERSONAL_CLOAKING_MIN_GHOSTS)
    drill_done = bool(upgrade_names & DRILL_CLAWS_UPGRADE_NAMES)
    drill_wasted = bool(drill_done and widow_mine_count < DRILL_CLAWS_MIN_MINES)
    overlord_speed_done = bool(upgrade_names & OVERLORD_SPEED_UPGRADE_NAMES)
    wasted: list[str] = []
    if cloak_wasted:
        wasted.append("PersonalCloaking")
    if drill_wasted:
        wasted.append("DrillClaws")
    return {
        "our_race": our_race,
        "gas_started_by_5m": gas_5m,
        "gas_started_by_7m": gas_7m,
        "personal_cloaking_researched": cloak_done,
        "personal_cloaking_wasted": cloak_wasted,
        "drill_claws_researched": drill_done,
        "drill_claws_wasted": drill_wasted,
        "overlord_speed_researched": overlord_speed_done,
        "ghost_count": int(ghost_count),
        "widow_mine_count": int(widow_mine_count),
        "wasted_upgrades": wasted,
        "wasted_upgrade_count": len(wasted),
        "shield_batteries": int(shield_battery_count),
    }


def _cluster_mineral_bases(
    mineral_patches: list[tuple[float, float, int | None]],
) -> list[tuple[float, float, list[int | None]]]:
    """Cluster neutral mineral patches into per-base (cx, cy, [died_ticks]) sites."""
    clusters: list[list[Any]] = []
    for mx, my, mdied in mineral_patches:
        placed = False
        for cl in clusters:
            if math.hypot(mx - cl[0], my - cl[1]) <= 10.0:
                cnt = cl[2] + 1
                cl[0] = (cl[0] * cl[2] + mx) / cnt
                cl[1] = (cl[1] * cl[2] + my) / cnt
                cl[2] = cnt
                cl[3].append(mdied)
                placed = True
                break
        if not placed:
            clusters.append([mx, my, 1, [mdied]])
    return [(float(c[0]), float(c[1]), list(c[3])) for c in clusters]


def extract_intel_and_eco_metrics(
    parsed: dict[str, Any],
    our_pid: int,
    our_race: str,
    *,
    step_loops: int = 112,
) -> dict[str, Any]:
    """Compute per-game fog-of-war intel freshness, active recon cadence, and endgame eco curves."""
    opp_pid = 3 - our_pid
    end_tick = int(parsed.get("end_tick") or 0)
    units = parsed.get("units") or []
    pos_ticks = parsed.get("pos_ticks") or {}
    pos_xy = parsed.get("pos_xy") or {}
    econ_pts = (parsed.get("econ_by_side") or {}).get(our_pid) or []
    econ_ts = [int(e[0]) for e in econ_pts]
    mineral_patches = parsed.get("mineral_patches") or []
    recon_cmds = (parsed.get("recon_cmds_by_side") or {}).get(our_pid) or []

    def _pos_at(tag: int, tick: int, bx: float, by: float) -> tuple[float, float]:
        ts = pos_ticks.get(tag)
        if not ts:
            return bx, by
        idx = bisect.bisect_right(ts, tick) - 1
        if idx < 0:
            return bx, by
        return pos_xy[tag][idx]

    def _unit_type_at(ut0: str, morphs: list[Any], tick: int) -> str:
        cur = ut0
        for mt, mname in morphs:
            if int(mt) <= tick:
                cur = mname
            else:
                break
        return cur

    # Main bases and clustered mineral expansion locations
    own_halls0 = sorted(
        (int(born), float(ux), float(uy))
        for _, o, born, _, ut, ux, uy, _ in units
        if o == our_pid and ut in PME.TOWNHALL_TYPES
    )
    opp_halls0 = sorted(
        (int(born), float(ux), float(uy))
        for _, o, born, _, ut, ux, uy, _ in units
        if o == opp_pid and ut in PME.TOWNHALL_TYPES
    )
    home_x, home_y = (own_halls0[0][1], own_halls0[0][2]) if own_halls0 else (30.0, 30.0)
    opp_x, opp_y = (opp_halls0[0][1], opp_halls0[0][2]) if opp_halls0 else (150.0, 150.0)
    min_clusters = _cluster_mineral_bases(mineral_patches)
    all_exp_pts = [(cx, cy) for cx, cy, _ in min_clusters]
    opp_exp_pts: list[tuple[float, float]] = sorted(
        (
            (cx, cy)
            for cx, cy in all_exp_pts
            if math.hypot(cx - opp_x, cy - opp_y) > 10.0
            and math.hypot(cx - opp_x, cy - opp_y) <= math.hypot(cx - home_x, cy - home_y) + 12.0
        ),
        key=lambda pt: math.hypot(pt[0] - opp_x, pt[1] - opp_y),
    )[:6]

    # Collect recon tool counts & first-use timestamps
    tool_events: dict[str, list[int]] = {k: [] for k in INTEL_TOOL_KEYS_ALL}
    scan_cmds: list[tuple[int, float, float]] = []
    for t_c, ab_name, tx, ty in recon_cmds:
        it_c = int(t_c)
        if ab_name == "Scanner Sweep" and tx is not None and ty is not None:
            scan_cmds.append((it_c, float(tx), float(ty)))
            # Classify info scan: no enemy cloak/burrow unit within 14t at cast tick
            near_cloak = False
            for tag_e, o_e, b_e, d_e, ut_e, ux_e, uy_e, m_e in units:
                if o_e != opp_pid or b_e > it_c or (d_e is not None and d_e <= it_c):
                    continue
                cur_e = _unit_type_at(ut_e, m_e, it_c)
                if cur_e in PME.CLOAK_BURROW_THREAT_TYPES:
                    ex_p, ey_p = _pos_at(tag_e, it_c, ux_e, uy_e)
                    if math.hypot(ex_p - float(tx), ey_p - float(ty)) <= 14.0:
                        near_cloak = True
                        break
            if not near_cloak:
                tool_events["info_scans"].append(it_c)
        elif ab_name == "Revelation":
            tool_events["oracles_or_revelation"].append(it_c)
        elif ab_name == "Hallucinate Phoenix":
            tool_events["hallucinated_phoenix"].append(it_c)
        elif ab_name == "Spawn Changeling":
            tool_events["changelings"].append(it_c)

    # Own hall positions indexed by time for spotter Pylon/Depot distance checks
    own_hall_records = [
        (int(born), int(died) if died is not None else None, float(ux), float(uy))
        for _, o, born, died, ut, ux, uy, _ in units
        if o == our_pid and ut in PME.TOWNHALL_TYPES
    ]
    for tag_u, o_u, b_u, _d_u, ut_u, ux_u, uy_u, m_u in units:
        if o_u != our_pid:
            continue
        ib = int(b_u)
        if ut_u in PME.CHANGELING_TYPES and not tool_events["changelings"]:
            tool_events["changelings"].append(ib)
        elif ut_u == "HallucinatedPhoenix" and not tool_events["hallucinated_phoenix"]:
            tool_events["hallucinated_phoenix"].append(ib)
        elif ut_u == "Observer":
            tool_events["observers"].append(ib)
        elif ut_u == "Overseer":
            tool_events["overseers"].append(ib)
        elif ut_u == "SensorTower":
            tool_events["sensor_towers"].append(ib)
        elif ut_u == "Raven":
            tool_events["ravens"].append(ib)
        elif ut_u == "AdeptPhaseShift":
            tool_events["adept_shades"].append(ib)
        elif ut_u == "Oracle":
            tool_events["oracles_or_revelation"].append(ib)
        elif ut_u in ("Pylon", "SupplyDepot"):
            live_h = [
                (hx, hy)
                for hb, hd, hx, hy in own_hall_records
                if hb <= ib and (hd is None or hd > ib)
            ] or [(home_x, home_y)]
            if min(math.hypot(ux_u - hx, uy_u - hy) for hx, hy in live_h) > 18.0:
                tool_events["spotter_pylons_or_depots"].append(ib)
        elif ut_u in EXP_BLOCKER_UNIT_TYPES and any(
            math.hypot(ux_u - cx, uy_u - cy) <= 7.5 for cx, cy in all_exp_pts
        ):
            tool_events["exp_blockers_planted"].append(ib)
        for mt, mname in m_u:
            imt = int(mt)
            if mname == "Overseer":
                tool_events["overseers"].append(imt)
            elif mname in EXP_BLOCKER_UNIT_TYPES:
                mx_p, my_p = _pos_at(tag_u, imt, ux_u, uy_u)
                if any(math.hypot(mx_p - cx, my_p - cy) <= 7.5 for cx, cy in all_exp_pts):
                    tool_events["exp_blockers_planted"].append(imt)

    # Step through 5s ticks to compute fog freshness, vision spread, and endgame eco curves
    last_seen_opp_main = -99999
    last_seen_opp_exps = [-99999] * len(opp_exp_pts)
    main_fresh_post3m: list[float] = []
    exp_fresh_post5m: list[float] = []
    vision_spread_post5m: list[float] = []
    main_seen_ticks_post3m: list[int] = []
    ov_perimeter_peak = 0
    ov_perimeter_first_tick: int | None = None

    bucket_samples: dict[str, dict[str, list[float]]] = {
        bname: {k: [] for k in ECO_METRIC_KEYS} for bname, _, _ in ECO_TIME_BUCKETS
    }
    fog_r2 = PME.FOG_SIGHT_RADIUS * PME.FOG_SIGHT_RADIUS
    scan_r2 = PME.SCAN_VISION_RADIUS * PME.SCAN_VISION_RADIUS

    for tick in range(0, end_tick + 1, step_loops):
        vis_cells: dict[tuple[int, int], tuple[float, float]] = {}
        own_halls_now: list[tuple[float, float]] = []
        workers_now = 0
        gas_now = 0
        oc_now = 0
        pf_now = 0
        prod_now = 0
        ov_perim_now = 0
        vision_score_now = 0
        own_ov_pts: list[tuple[float, float]] = []
        own_spot_pts: list[tuple[float, float]] = []
        own_static_spot_pts: list[tuple[float, float]] = []

        for tag_u, o_u, b_u, d_u, ut_u, ux_u, uy_u, m_u in units:
            if o_u != our_pid or b_u > tick or (d_u is not None and d_u <= tick):
                continue
            cur = _unit_type_at(ut_u, m_u, tick)
            px, py = _pos_at(tag_u, tick, ux_u, uy_u)
            vis_cells[(int(px // 4), int(py // 4))] = (px, py)
            if cur in PME.TOWNHALL_TYPES:
                own_halls_now.append((px, py))
                if cur == "OrbitalCommand":
                    oc_now += 1
                elif cur == "PlanetaryFortress":
                    pf_now += 1
            if cur in PME.WORKER_TYPES:
                workers_now += 1
            if cur in PME.GAS_STRUCT_TYPES or cur in ("AssimilatorRich", "RefineryRich", "ExtractorRich"):
                gas_now += 1
            if cur in PME.PROD_STRUCT_TYPES:
                prod_now += 1
            if cur in (
                "Observer",
                "ObserverSiegeMode",
                "Overseer",
                "OverseerSiegeMode",
                "SensorTower",
                "Raven",
                "HallucinatedPhoenix",
                "Oracle",
                "AdeptPhaseShift",
            ) or cur in PME.CHANGELING_TYPES:
                vision_score_now += 1
            elif cur == "Overlord":
                own_ov_pts.append((px, py))
            elif cur in ("Pylon", "SupplyDepot"):
                own_static_spot_pts.append((px, py))
            elif cur in PME.SPOTTER_PATROL_TYPES:
                own_spot_pts.append((px, py))

        halls_ref = own_halls_now or [(home_x, home_y)]
        for ox, oy in own_ov_pts:
            if min(math.hypot(ox - hx, oy - hy) for hx, hy in halls_ref) > 22.0:
                ov_perim_now += 1
        if tick >= 4032 and ov_perim_now > 0:
            if ov_perimeter_first_tick is None:
                ov_perimeter_first_tick = tick
            ov_perimeter_peak = max(ov_perimeter_peak, ov_perim_now)
        vision_score_now += min(4, ov_perim_now)
        for sx, sy in own_static_spot_pts:
            if min(math.hypot(sx - hx, sy - hy) for hx, hy in halls_ref) > 18.0:
                vision_score_now += 1
        spot_out = sum(
            1
            for sx, sy in own_spot_pts
            if min(math.hypot(sx - hx, sy - hy) for hx, hy in halls_ref) > 22.0
        )
        vision_score_now += min(3, spot_out)

        vis_pts = list(vis_cells.values())
        scan_now = [(sx, sy) for t_s, sx, sy in scan_cmds if t_s <= tick <= t_s + PME.SCAN_VISION_LOOPS]

        def _vis(
            tx_v: float,
            ty_v: float,
            _vp: list[tuple[float, float]] = vis_pts,
            _sp: list[tuple[float, float]] = scan_now,
        ) -> bool:
            if any((ax - tx_v) * (ax - tx_v) + (ay - ty_v) * (ay - ty_v) <= fog_r2 for ax, ay in _vp):
                return True
            return bool(_sp and any((sx - tx_v) * (sx - tx_v) + (sy - ty_v) * (sy - ty_v) <= scan_r2 for sx, sy in _sp))

        if _vis(opp_x, opp_y):
            last_seen_opp_main = tick
            if tick >= 4032:
                main_seen_ticks_post3m.append(tick)
        for ei, (ecx, ecy) in enumerate(opp_exp_pts):
            if _vis(ecx, ecy):
                last_seen_opp_exps[ei] = tick

        if tick >= 4032:
            fresh_m = max(0.0, 1.0 - (tick - last_seen_opp_main) / 2688.0) if last_seen_opp_main >= 0 else 0.0
            main_fresh_post3m.append(fresh_m)
        if tick >= 6720:
            if opp_exp_pts:
                ef_vals = [
                    max(0.0, 1.0 - (tick - ls) / 2688.0) if ls >= 0 else 0.0
                    for ls in last_seen_opp_exps
                ]
                exp_fresh_post5m.append(sum(ef_vals) / len(ef_vals))
            vision_spread_post5m.append(float(vision_score_now))

        # Endgame eco bucket sampling
        bname_hit: str | None = None
        for bname, blo, bhi in ECO_TIME_BUCKETS:
            if blo <= tick < bhi:
                bname_hit = bname
                break
        if bname_hit is not None:
            active_bases_now = 0
            for hx, hy in own_halls_now:
                for cx, cy, died_list in min_clusters:
                    if math.hypot(hx - cx, hy - cy) <= 12.0:
                        alive_patches = sum(1 for dt in died_list if dt is None or dt > tick)
                        if alive_patches >= 2:
                            active_bases_now += 1
                        break
            if not min_clusters:
                active_bases_now = len(own_halls_now)
            mins_now, gas_bank_now, sup_used_now = 0.0, 0.0, 0.0
            if econ_ts:
                ei_ec = max(0, bisect.bisect_right(econ_ts, tick) - 1)
                mins_now = float(econ_pts[ei_ec][1])
                gas_bank_now = float(econ_pts[ei_ec][2])
                sup_used_now = float(econ_pts[ei_ec][5])
            bs = bucket_samples[bname_hit]
            bs["active_mining_bases"].append(float(active_bases_now))
            bs["workers"].append(float(workers_now))
            if sup_used_now >= 180.0:
                bs["workers_at_180plus"].append(float(workers_now))
            bs["active_gas_geysers"].append(float(gas_now))
            bs["orbitals"].append(float(oc_now))
            bs["planetaries"].append(float(pf_now))
            bs["prod_sites"].append(float(prod_now))
            bs["minerals_bank"].append(mins_now)
            bs["gas_bank"].append(gas_bank_now)

    # Compute enemy main re-scout gap (seconds) post-3m
    rescout_gap_med: float | None = None
    if end_tick >= 4032:
        # Collapse contiguous vision streaks (<= 224L) into distinct scout visits
        visits: list[int] = []
        for vt in main_seen_ticks_post3m:
            if not visits or vt - visits[-1] > 224:
                visits.append(vt)
        gaps_sec: list[float] = []
        prev_t = 4032
        for vt in visits:
            if vt > prev_t:
                gaps_sec.append((vt - prev_t) / LOOPS_PER_SEC)
            prev_t = vt
        if end_tick > prev_t + 224:
            gaps_sec.append((end_tick - prev_t) / LOOPS_PER_SEC)
        rescout_gap_med = round(quantile(gaps_sec, 0.50), 1) if gaps_sec else 0.0

    tools_summary: dict[str, dict[str, Any]] = {}
    for tname in INTEL_TOOL_KEYS_ALL:
        if tname == "overlord_perimeter_peak":
            tools_summary[tname] = {
                "count": int(ov_perimeter_peak),
                "first_sec": round(ov_perimeter_first_tick / LOOPS_PER_SEC, 1)
                if ov_perimeter_first_tick is not None
                else None,
            }
        else:
            ev_ts = sorted(tool_events[tname])
            tools_summary[tname] = {
                "count": len(ev_ts),
                "first_sec": round(ev_ts[0] / LOOPS_PER_SEC, 1) if ev_ts else None,
            }

    eco_buckets_out: dict[str, dict[str, float | None]] = {}
    for bname, _, _ in ECO_TIME_BUCKETS:
        bs = bucket_samples[bname]
        if not bs["workers"]:
            continue
        eco_buckets_out[bname] = {
            k: (round(sum(bs[k]) / len(bs[k]), 2) if bs[k] else None)
            for k in ECO_METRIC_KEYS
        }

    return {
        "our_race": our_race,
        "intel": {
            "enemy_main_freshness_post3m": round(sum(main_fresh_post3m) / len(main_fresh_post3m), 3)
            if main_fresh_post3m
            else None,
            "enemy_exp_freshness_post5m": round(sum(exp_fresh_post5m) / len(exp_fresh_post5m), 3)
            if exp_fresh_post5m
            else None,
            "enemy_main_rescout_gap_med_sec": rescout_gap_med,
            "mean_vision_spread_post5m": round(sum(vision_spread_post5m) / len(vision_spread_post5m), 2)
            if vision_spread_post5m
            else None,
            "tools": tools_summary,
        },
        "eco_buckets": eco_buckets_out,
    }


def _ensure_pylibs_on_path() -> None:
    pylibs = Path.home() / "sc2-local-arena" / "pylibs"
    if pylibs.is_dir() and str(pylibs) not in sys.path:
        sys.path.insert(0, str(pylibs))


def _decode_str(raw: Any) -> str:
    if isinstance(raw, bytes):
        return raw.decode("utf-8", errors="replace")
    return str(raw or "")


def _infer_bot_pid_and_race(
    rpath: Path,
    details: dict[str, Any] | None,
    bot_prefix: str = "Mothman",
) -> tuple[int, str, str, str]:
    """Identify (our_pid, our_race, opp_name, result_str) from replay details or filename."""
    players = (details or {}).get("m_playerList") or ()
    our_pid = 0
    our_race = ""
    opp_name = ""
    result_str = "unknown"

    parsed_players: list[tuple[int, str, str, int]] = []
    for idx, pl in enumerate(players, 1):
        slot_raw = pl.get("m_workingSetSlotId")
        pid = (int(slot_raw) if slot_raw is not None else (idx - 1)) + 1
        pname = _decode_str(pl.get("m_name"))
        prace = _decode_str(pl.get("m_race"))
        pres = int(pl.get("m_result") or 0)
        parsed_players.append((pid, pname, prace, pres))

    for pid, pname, prace, pres in parsed_players:
        if bot_prefix.lower() in pname.lower():
            our_pid = pid
            our_race = prace
            result_str = "win" if pres == 1 else ("loss" if pres == 2 else "tie")
            break
    if our_pid == 0 and parsed_players:
        # Fall back to filename prefix e.g. 001_Mothman-Z_vs_oberon_...
        fname = rpath.name
        if f"{bot_prefix}-" in fname:
            our_pid = parsed_players[0][0]
            our_race = parsed_players[0][2]
            pres = parsed_players[0][3]
            result_str = "win" if pres == 1 else ("loss" if pres == 2 else "tie")
        else:
            our_pid, _, our_race, pres = parsed_players[0]
            result_str = "win" if pres == 1 else ("loss" if pres == 2 else "tie")
    for pid, pname, _, _ in parsed_players:
        if pid != our_pid:
            opp_name = pname
            break
    if our_race not in ("Protoss", "Terran", "Zerg"):
        for r_let, r_name in RACE_LETTER_TO_NAME.items():
            if f"{bot_prefix}-{r_let}" in rpath.name:
                our_race = r_name
                break
    return our_pid or 1, our_race or "Unknown", opp_name or "Unknown", result_str


def _extract_remax_latencies(
    econ_series: list[tuple[int, float, float, float]],
) -> list[float]:
    """Compute remax latency (seconds) after major army drops (>=35 supply) with >=1000m banked.

    Each element of econ_series is (tick, minerals, army_supply, total_supply).
    """
    latencies: list[float] = []
    n = len(econ_series)
    i = 0
    while i < n:
        t_i, mins_i, army_i, _ = econ_series[i]
        # Look back up to 30s (672L) for peak army supply before a big trade
        peak_army = army_i
        j = i - 1
        while j >= 0 and t_i - econ_series[j][0] <= 672:
            peak_army = max(peak_army, econ_series[j][2])
            j -= 1
        if (peak_army - army_i) >= 35.0 and mins_i >= 1000.0:
            # Measure seconds until army rebounds >= 25 supply or total supply >= 175
            rebound_sec: float | None = None
            for k in range(i + 1, n):
                t_k, _, army_k, tot_k = econ_series[k]
                if t_k - t_i > 2688:  # 120s cap
                    break
                if (army_k - army_i) >= 25.0 or tot_k >= 175.0:
                    rebound_sec = (t_k - t_i) / LOOPS_PER_SEC
                    break
            latencies.append(round(rebound_sec if rebound_sec is not None else 120.0, 2))
            # Skip past this trade window (30s cooldown)
            while i < n and econ_series[i][0] - t_i < 672:
                i += 1
            continue
        i += 1
    return latencies


def parse_replay_upgrades_and_endgame(
    rpath: Path,
    bot_prefix: str = "Mothman",
) -> dict[str, Any] | None:
    """Parse one full-game SC2Replay for non-cosmetic upgrades and endgame health metrics."""
    if not rpath.is_file():
        return None
    _ensure_pylibs_on_path()
    try:
        from clips import _streams

        with _streams(rpath) as (archive, header, proto):
            end_tick = int(header["m_elapsedGameLoops"])
            details_raw = archive.read_file("replay.details")
            details = proto.decode_replay_details(details_raw) if details_raw else None
            our_pid, our_race, opp_name, result_str = _infer_bot_pid_and_race(rpath, details, bot_prefix)
            tracker_raw = archive.read_file("replay.tracker.events")
            if not tracker_raw:
                return None

            real_upgrades: list[tuple[int, float, str]] = []
            seen_upg_names: set[str] = set()
            econ_pts: list[tuple[int, float, float, float, float]] = []
            own_workers_life: list[tuple[int, int | None]] = []
            own_static_life: list[tuple[int, int | None]] = []
            unit_types_by_tag: dict[int, tuple[int, str]] = {}
            t3_built: Counter[str] = Counter()
            pid_to_uid: dict[int, int] = {}
            gas_init_ticks: dict[int, int] = {}
            shield_battery_tags: set[int] = set()
            ghost_tags: set[int] = set()
            widow_mine_tags: set[int] = set()

            for ev in proto.decode_replay_tracker_events(tracker_raw):
                et = ev["_event"]
                t = int(ev["_gameloop"])
                if et == "NNet.Replay.Tracker.SPlayerSetupEvent":
                    uid_ev = ev.get("m_userId")
                    pid_ev = ev.get("m_playerId")
                    if isinstance(uid_ev, int) and pid_ev in (1, 2):
                        pid_to_uid[int(pid_ev)] = int(uid_ev)
                elif et == "NNet.Replay.Tracker.SUpgradeEvent":
                    pid = int(ev.get("m_playerId") or 0)
                    if pid == our_pid:
                        uname = _decode_str(ev.get("m_upgradeTypeName"))
                        if PME.is_real_upgrade(uname) and uname not in seen_upg_names:
                            seen_upg_names.add(uname)
                            real_upgrades.append((t, round(t / LOOPS_PER_SEC, 1), uname))
                elif et == "NNet.Replay.Tracker.SPlayerStatsEvent":
                    pid = int(ev.get("m_playerId") or 0)
                    if pid == our_pid:
                        st = ev.get("m_stats") or {}
                        mins = float(st.get("m_scoreValueMineralsCurrent", 0))
                        gas = float(st.get("m_scoreValueVespeneCurrent", 0))
                        s_used = float(st.get("m_scoreValueFoodUsed", 0)) / 4096.0
                        s_cap = float(st.get("m_scoreValueFoodMade", 0)) / 4096.0
                        econ_pts.append((t, mins, gas, s_used, s_cap))
                elif et in ("NNet.Replay.Tracker.SUnitBornEvent", "NNet.Replay.Tracker.SUnitInitEvent"):
                    pid = int(ev.get("m_controlPlayerId") or 0)
                    if pid != our_pid:
                        continue
                    tag = (int(ev["m_unitTagIndex"]) << 18) | int(ev["m_unitTagRecycle"])
                    ut = _decode_str(ev.get("m_unitTypeName"))
                    unit_types_by_tag[tag] = (len(own_workers_life) if ut in PME.WORKER_TYPES else -1, ut)
                    if ut in PME.WORKER_TYPES:
                        own_workers_life.append((t, None))
                    if ut in PME.STATIC_DEF_TYPES:
                        unit_types_by_tag[tag] = (len(own_static_life), f"STATIC:{ut}")
                        own_static_life.append((t, None))
                    if ut in PME.HIGH_TIER_SWITCH_UNITS:
                        t3_built[ut] += 1
                    if ut in GAS_STRUCT_ALL_TYPES:
                        prev_t = gas_init_ticks.get(tag)
                        if prev_t is None or t < prev_t:
                            gas_init_ticks[tag] = t
                    elif ut == "ShieldBattery":
                        shield_battery_tags.add(tag)
                    elif ut in GHOST_UNIT_TYPES:
                        ghost_tags.add(tag)
                    elif ut in WIDOW_MINE_UNIT_TYPES:
                        widow_mine_tags.add(tag)
                elif et == "NNet.Replay.Tracker.SUnitTypeChangeEvent":
                    tag = (int(ev["m_unitTagIndex"]) << 18) | int(ev["m_unitTagRecycle"])
                    if tag in unit_types_by_tag:
                        ut = _decode_str(ev.get("m_unitTypeName"))
                        if ut in PME.HIGH_TIER_SWITCH_UNITS:
                            t3_built[ut] += 1
                        if ut in PME.STATIC_DEF_TYPES and not unit_types_by_tag[tag][1].startswith("STATIC:"):
                            unit_types_by_tag[tag] = (len(own_static_life), f"STATIC:{ut}")
                            own_static_life.append((t, None))
                        if ut in GHOST_UNIT_TYPES:
                            ghost_tags.add(tag)
                        elif ut in WIDOW_MINE_UNIT_TYPES:
                            widow_mine_tags.add(tag)
                elif et == "NNet.Replay.Tracker.SUnitDiedEvent":
                    tag = (int(ev["m_unitTagIndex"]) << 18) | int(ev["m_unitTagRecycle"])
                    info = unit_types_by_tag.get(tag)
                    if info is not None:
                        idx_l, kind_s = info
                        if kind_s.startswith("STATIC:") and idx_l >= 0:
                            b0, _ = own_static_life[idx_l]
                            own_static_life[idx_l] = (b0, t)
                        elif kind_s in PME.WORKER_TYPES and idx_l >= 0:
                            b0, _ = own_workers_life[idx_l]
                            own_workers_life[idx_l] = (b0, t)

            our_uid = pid_to_uid.get(our_pid, our_pid - 1)
            base_build = int((header.get("m_version") or {}).get("m_baseBuild") or 75689)
            abil_cat = None
            try:
                import pro_combat_extract as PCE

                abil_cat = PCE.ability_catalog(base_build)
            except (ImportError, OSError, KeyError, ValueError, RuntimeError):
                abil_cat = None
            opp_race = "Unknown"
            for idx_p, pl in enumerate((details or {}).get("m_playerList") or (), 1):
                slot_raw = pl.get("m_workingSetSlotId")
                pid_p = (int(slot_raw) if slot_raw is not None else (idx_p - 1)) + 1
                if pid_p != our_pid:
                    opp_race = _decode_str(pl.get("m_race")) or "Unknown"
                    break
            matchup_str = (
                f"{our_race[0]}v{opp_race[0]}"
                if our_race in ("Protoss", "Terran", "Zerg")
                and opp_race in ("Protoss", "Terran", "Zerg")
                else "Unknown"
            )
            game_raw = archive.read_file("replay.game.events")
            apm_burst = (
                extract_apm_burst_metrics(
                    proto.decode_replay_game_events(game_raw),
                    our_uid,
                    end_tick,
                    base_build=base_build,
                    abil_catalog=abil_cat,
                )
                if game_raw
                else None
            )
            macro_hygiene = extract_early_gas_and_hygiene_metrics(
                our_race,
                end_tick,
                gas_init_ticks,
                seen_upg_names,
                len(ghost_tags),
                len(widow_mine_tags),
                len(shield_battery_tags),
            )

        def _workers_at(target_t: int) -> int | None:
            if end_tick < target_t:
                return None
            return sum(1 for b, d in own_workers_life if b <= target_t and (d is None or d > target_t))

        def _supply_at(target_t: int) -> float | None:
            if end_tick < target_t or not econ_pts:
                return None
            ts = [e[0] for e in econ_pts]
            idx = max(0, bisect.bisect_right(ts, target_t) - 1)
            return econ_pts[idx][3]

        w_10m = _workers_at(13440)
        w_15m = _workers_at(20160)
        w_20m = _workers_at(26880)
        s_15m = _supply_at(20160)
        s_20m = _supply_at(26880)
        army_15m = round(max(0.0, s_15m - (w_15m or 0)), 1) if s_15m is not None else None
        army_20m = round(max(0.0, s_20m - (w_20m or 0)), 1) if s_20m is not None else None

        remax_series: list[tuple[int, float, float, float]] = []
        post15_mins: list[float] = []
        under185_steps = 0
        float_gt2k_under185 = 0
        for t, mins, _, s_used, _ in econ_pts:
            w_t = sum(1 for b, d in own_workers_life if b <= t and (d is None or d > t))
            remax_series.append((t, mins, max(0.0, s_used - w_t), s_used))
            if t >= 20160:
                post15_mins.append(mins)
            if t >= 10752 and s_used < 185.0:
                under185_steps += 1
                if mins >= 2000.0:
                    float_gt2k_under185 += 1

        remax_lats = _extract_remax_latencies(remax_series)
        late_static_peak = 0
        if end_tick >= 16128:
            for check_t in range(16128, end_tick + 1, 672):
                cnt = sum(1 for b, d in own_static_life if b <= check_t and (d is None or d > check_t))
                late_static_peak = max(late_static_peak, cnt)

        parsed_full = PME._parse_tracker_replay(rpath, parse_game_events=True)
        intel_eco = (
            extract_intel_and_eco_metrics(parsed_full, our_pid, our_race)
            if parsed_full is not None
            else {"intel": None, "eco_buckets": {}}
        )

        return {
            "replay": rpath.name,
            "our_race": our_race,
            "opp_race": opp_race,
            "matchup": matchup_str,
            "opponent": opp_name,
            "result": result_str,
            "end_tick": end_tick,
            "duration_sec": round(end_tick / LOOPS_PER_SEC, 1),
            "max_supply_used": round(max((e[3] for e in econ_pts), default=0.0), 1),
            "workers_at_10m": w_10m,
            "workers_at_15m": w_15m,
            "workers_at_20m": w_20m,
            "army_supply_at_15m": army_15m,
            "army_supply_at_20m": army_20m,
            "max_minerals_bank_after_15m": round(max(post15_mins), 1) if post15_mins else None,
            "mean_minerals_bank_after_15m": round(sum(post15_mins) / len(post15_mins), 1) if post15_mins else None,
            "floating_gt2k_under185_pct": round(100.0 * float_gt2k_under185 / max(1, under185_steps), 1),
            "remax_latencies_sec": remax_lats,
            "late_static_defense_peak": late_static_peak,
            "t3_units_built": dict(t3_built),
            "real_upgrades": [
                {"tick": t, "sec": sec, "name": uname} for t, sec, uname in real_upgrades
            ],
            "intel": intel_eco["intel"],
            "eco_buckets": intel_eco["eco_buckets"],
            "apm_burst": apm_burst,
            "macro_hygiene": macro_hygiene,
        }
    except (OSError, KeyError, ValueError, TypeError, RuntimeError):
        return None


def _pro_upgrade_worker(
    job: tuple[str, list[tuple[int, str]]],
) -> list[tuple[str, int, list[tuple[str, float]]]] | None:
    rpath_str, sides_races = job
    rpath = Path(rpath_str)
    if not rpath.is_file():
        return None
    _ensure_pylibs_on_path()
    try:
        from clips import _streams

        with _streams(rpath) as (archive, header, proto):
            end_tick = int(header["m_elapsedGameLoops"])
            raw = archive.read_file("replay.tracker.events")
            if not raw:
                return None
            seen_by_side: dict[int, dict[str, float]] = {1: {}, 2: {}}
            for ev in proto.decode_replay_tracker_events(raw):
                if ev["_event"] != "NNet.Replay.Tracker.SUpgradeEvent":
                    continue
                pid = int(ev.get("m_playerId") or 0)
                if pid not in (1, 2):
                    continue
                uname = _decode_str(ev.get("m_upgradeTypeName"))
                if PME.is_real_upgrade(uname) and uname not in seen_by_side[pid]:
                    seen_by_side[pid][uname] = int(ev["_gameloop"]) / LOOPS_PER_SEC
        out: list[tuple[str, int, list[tuple[str, float]]]] = []
        for pid, rname in sides_races:
            out.append((rname, end_tick, list(seen_by_side[pid].items())))
        return out
    except (OSError, KeyError, ValueError, TypeError, RuntimeError):
        return None


def compute_pro_upgrade_benchmarks(
    pro_manifest_path: Path,
    splits_path: Path,
    expansion_contacts_path: Path,
    *,
    workers: int = 8,
) -> dict[str, Any]:
    """Compute leak-free pro median/IQR upgrade timing benchmarks strictly on train/validation."""
    splits_map = json.loads(splits_path.read_text(encoding="utf-8"))
    reserved: set[str] = set()
    if expansion_contacts_path.is_file():
        ec = json.loads(expansion_contacts_path.read_text(encoding="utf-8"))
        for sc in ec.get("scenarios") or ():
            if sc.get("origin_match_id"):
                reserved.add(str(sc["origin_match_id"]))

    by_sha: dict[str, dict[str, Any]] = {}
    with pro_manifest_path.open("r", encoding="utf-8") as fh:
        for line in fh:
            if not line.strip():
                continue
            row = json.loads(line)
            sha = str(row.get("sha") or row.get("sha256") or "")
            sp = splits_map.get(sha)
            coh = str(row.get("cohort") or "")
            rpath = str(row.get("path") or row.get("replay") or "")
            if (
                not sha
                or sp not in ("train", "validation")
                or sha in reserved
                or "HSC28" in coh
                or "HSC28" in rpath
                or not rpath
                or not Path(rpath).is_file()
            ):
                continue
            pid = int(row.get("side") or 0)
            rname = str(row.get("race") or "")
            if pid in (1, 2) and rname in ("Protoss", "Terran", "Zerg"):
                entry = by_sha.setdefault(sha, {"path": rpath, "sides": {}})
                entry["sides"][pid] = rname

    jobs = [
        (entry["path"], sorted(entry["sides"].items()))
        for _, entry in sorted(by_sha.items())
        if entry["sides"]
    ]
    race_games: Counter[str] = Counter()
    race_games_ge8m: Counter[str] = Counter()
    upg_times: dict[str, dict[str, list[float]]] = {
        r: defaultdict(list) for r in ("Protoss", "Terran", "Zerg")
    }
    upg_counts_per_game: dict[str, list[int]] = defaultdict(list)

    def _consume(res: list[tuple[str, int, list[tuple[str, float]]]] | None) -> None:
        if not res:
            return
        for rname, end_t, items in res:
            race_games[rname] += 1
            if end_t >= 10752:
                race_games_ge8m[rname] += 1
            upg_counts_per_game[rname].append(len(items))
            for uname, sec in items:
                upg_times[rname][uname].append(sec)

    if workers > 1 and len(jobs) > 4:
        with ProcessPoolExecutor(max_workers=min(workers, os.cpu_count() or 4)) as pool:
            for res in pool.map(_pro_upgrade_worker, jobs, chunksize=8):
                _consume(res)
    else:
        for job in jobs:
            _consume(_pro_upgrade_worker(job))

    by_race: dict[str, Any] = {}
    for rname in ("Protoss", "Terran", "Zerg"):
        g_tot = race_games[rname]
        upgrades_summary: dict[str, Any] = {}
        for uname in KEY_UPGRADES_BY_RACE[rname]:
            vals = upg_times[rname].get(uname) or []
            if not vals:
                continue
            upgrades_summary[uname] = {
                "count": len(vals),
                "rate_pct": round(100.0 * len(vals) / max(1, g_tot), 1),
                "p25_sec": round(quantile(vals, 0.25), 1),
                "median_sec": round(quantile(vals, 0.50), 1),
                "p75_sec": round(quantile(vals, 0.75), 1),
            }
        cnts = upg_counts_per_game[rname]
        by_race[rname] = {
            "games": g_tot,
            "games_ge_8m": race_games_ge8m[rname],
            "mean_real_upgrades": round(sum(cnts) / max(1, len(cnts)), 2),
            "upgrades": upgrades_summary,
        }
    return {
        "pro_replays_parsed": len(jobs),
        "leakage_audit": {"test_origins": 0, "reserved_origins": 0, "hsc28_origins": 0},
        "by_race": by_race,
    }


def _pro_intel_eco_worker(
    job: tuple[str, list[tuple[int, str]]],
) -> list[dict[str, Any]] | None:
    rpath_str, sides_races = job
    parsed = PME._parse_tracker_replay(Path(rpath_str), parse_game_events=True)
    if parsed is None:
        return None
    out: list[dict[str, Any]] = []
    for pid, rname in sides_races:
        out.append(extract_intel_and_eco_metrics(parsed, pid, rname))
    return out


def _iqr_summary(vals: list[float], *, ndigits: int = 2) -> dict[str, Any]:
    if not vals:
        return {"n": 0, "p25": None, "median": None, "p75": None, "mean": None}
    return {
        "n": len(vals),
        "p25": round(quantile(vals, 0.25), ndigits),
        "median": round(quantile(vals, 0.50), ndigits),
        "p75": round(quantile(vals, 0.75), ndigits),
        "mean": round(sum(vals) / len(vals), ndigits),
    }


def compute_pro_intel_eco_benchmarks(
    pro_manifest_path: Path,
    splits_path: Path,
    expansion_contacts_path: Path,
    *,
    workers: int = 4,
    max_replays: int = 0,
) -> dict[str, Any]:
    """Compute leak-free pro intel-freshness, active recon cadence, and endgame eco IQR benchmarks."""
    splits_map = json.loads(splits_path.read_text(encoding="utf-8"))
    reserved: set[str] = set()
    if expansion_contacts_path.is_file():
        ec = json.loads(expansion_contacts_path.read_text(encoding="utf-8"))
        for sc in ec.get("scenarios") or ():
            if sc.get("origin_match_id"):
                reserved.add(str(sc["origin_match_id"]))

    by_sha: dict[str, dict[str, Any]] = {}
    with pro_manifest_path.open("r", encoding="utf-8") as fh:
        for line in fh:
            if not line.strip():
                continue
            row = json.loads(line)
            sha = str(row.get("sha") or row.get("sha256") or "")
            sp = splits_map.get(sha)
            coh = str(row.get("cohort") or "")
            rpath = str(row.get("path") or row.get("replay") or "")
            if (
                not sha
                or sp not in ("train", "validation")
                or sha in reserved
                or "HSC28" in coh
                or "HSC28" in rpath
                or not rpath
                or not Path(rpath).is_file()
            ):
                continue
            pid = int(row.get("side") or 0)
            rname = str(row.get("race") or "")
            if pid in (1, 2) and rname in ("Protoss", "Terran", "Zerg"):
                entry = by_sha.setdefault(sha, {"path": rpath, "sides": {}})
                entry["sides"][pid] = rname

    jobs = [
        (entry["path"], sorted(entry["sides"].items()))
        for _, entry in sorted(by_sha.items())
        if entry["sides"]
    ]
    if max_replays > 0 and len(jobs) > max_replays:
        jobs = jobs[:max_replays]

    per_race_rows: dict[str, list[dict[str, Any]]] = defaultdict(list)

    def _consume(res: list[dict[str, Any]] | None) -> None:
        if not res:
            return
        for row in res:
            per_race_rows[row["our_race"]].append(row)

    if workers > 1 and len(jobs) > 4:
        with ProcessPoolExecutor(max_workers=min(workers, os.cpu_count() or 4)) as pool:
            for res in pool.map(_pro_intel_eco_worker, jobs, chunksize=4):
                _consume(res)
    else:
        for job in jobs:
            _consume(_pro_intel_eco_worker(job))

    by_race: dict[str, Any] = {}
    for rname in ("Protoss", "Terran", "Zerg"):
        rows = per_race_rows.get(rname) or []
        fresh_summary: dict[str, Any] = {}
        for fkey in INTEL_FRESHNESS_KEYS:
            vals = [float(r["intel"][fkey]) for r in rows if r["intel"].get(fkey) is not None]
            fresh_summary[fkey] = _iqr_summary(vals, ndigits=3 if "freshness" in fkey else 1)

        tools_summary: dict[str, Any] = {}
        for tname in INTEL_TOOLS_BY_RACE[rname]:
            cnts = [float(r["intel"]["tools"][tname]["count"]) for r in rows]
            used = [c for c in cnts if c > 0.0]
            firsts = [
                float(r["intel"]["tools"][tname]["first_sec"])
                for r in rows
                if r["intel"]["tools"][tname]["first_sec"] is not None
            ]
            tools_summary[tname] = {
                "games_used": len(used),
                "use_rate_pct": round(100.0 * len(used) / max(1, len(rows)), 1),
                "count_all": _iqr_summary(cnts, ndigits=2),
                "first_sec": _iqr_summary(firsts, ndigits=1),
            }

        eco_summary: dict[str, Any] = {}
        for bname, _, _ in ECO_TIME_BUCKETS:
            b_rows = [r["eco_buckets"][bname] for r in rows if bname in r["eco_buckets"]]
            if not b_rows:
                continue
            b_metrics: dict[str, Any] = {"games": len(b_rows)}
            for mkey in ECO_METRIC_KEYS:
                vals = [float(br[mkey]) for br in b_rows if br.get(mkey) is not None]
                b_metrics[mkey] = _iqr_summary(vals, ndigits=2)
            eco_summary[bname] = b_metrics

        by_race[rname] = {
            "games": len(rows),
            "intel_freshness": fresh_summary,
            "recon_tools": tools_summary,
            "endgame_eco": eco_summary,
        }

    return {
        "pro_replays_parsed": len(jobs),
        "leakage_audit": {"test_origins": 0, "reserved_origins": 0, "hsc28_origins": 0},
        "by_race": by_race,
    }


def _ladder_replay_worker(job: tuple[str, str]) -> dict[str, Any] | None:
    rp_str, bot_prefix = job
    return parse_replay_upgrades_and_endgame(Path(rp_str), bot_prefix=bot_prefix)


def _summarize_peak_ability_group(a_rows: list[dict[str, Any]]) -> dict[str, Any]:
    """Aggregate peak-10s ability family shares across a list of apm_burst records."""
    tot_cmds = 0
    rally_cmds = 0
    rally_pcts: list[float] = []
    ab_totals: Counter[str] = Counter()
    for row in a_rows:
        bd = row.get("peak_10s_ability_breakdown")
        if not isinstance(bd, dict):
            continue
        t_c = int(bd.get("total_cmds") or 0)
        if t_c <= 0:
            continue
        tot_cmds += t_c
        rally_cmds += int(bd.get("rally_cmds") or 0)
        rally_pcts.append(float(bd.get("rally_pct") or 0.0))
        for ab_name, cnt in (bd.get("by_ability") or {}).items():
            ab_totals[str(ab_name)] += int(cnt)
    top5 = [
        {
            "ability": ab_name,
            "count": int(cnt),
            "pct": round(100.0 * cnt / max(1, tot_cmds), 1),
        }
        for ab_name, cnt in ab_totals.most_common(5)
    ]
    return {
        "games_with_breakdown": len(rally_pcts),
        "total_peak_cmds": tot_cmds,
        "rally_cmds": rally_cmds,
        "rally_share_pct": round(100.0 * rally_cmds / max(1, tot_cmds), 1) if tot_cmds else 0.0,
        "rally_pct_median": round(quantile(rally_pcts, 0.50), 1) if rally_pcts else 0.0,
        "top_5_abilities": top5,
    }


def summarize_apm_burst_and_hygiene(
    records: list[dict[str, Any]],
) -> tuple[dict[str, Any], dict[str, Any]]:
    """Aggregate APM/burst/camera telemetry and early-gas/wasted-upgrade/ShieldBattery hygiene."""
    by_race: dict[str, list[dict[str, Any]]] = defaultdict(list)
    by_matchup: dict[str, list[dict[str, Any]]] = defaultdict(list)
    for rec in records:
        by_race[str(rec.get("our_race") or "Unknown")].append(rec)
        mu = str(rec.get("matchup") or "")
        if mu and mu != "Unknown":
            by_matchup[mu].append(rec)

    apm_burst_audit: dict[str, Any] = {}
    for label, recs in (
        ("All", records),
        ("Protoss", by_race.get("Protoss") or []),
        ("Terran", by_race.get("Terran") or []),
        ("Zerg", by_race.get("Zerg") or []),
    ):
        a_rows = [r["apm_burst"] for r in recs if r.get("apm_burst")]
        if not a_rows:
            continue
        apms = [float(a["apm"]) for a in a_rows]
        cmds = [float(a["effective_cmds_per_min"]) for a in a_rows]
        sels = [float(a["selections_per_min"]) for a in a_rows]
        grps = [float(a["control_groups_per_min"]) for a in a_rows]
        cams = [float(a["camera_per_min"]) for a in a_rows]
        p10c = [float(a["peak_10s_cmds_per_min"]) for a in a_rows]
        p10a = [float(a["peak_10s_apm"]) for a in a_rows]
        entry: dict[str, Any] = {
            "games": len(a_rows),
            "apm": _iqr_summary(apms, ndigits=1),
            "effective_cmds_per_min": _iqr_summary(cmds, ndigits=1),
            "selections_per_min": _iqr_summary(sels, ndigits=1),
            "control_groups_per_min": _iqr_summary(grps, ndigits=1),
            "camera_per_min": _iqr_summary(cams, ndigits=1),
            "peak_10s_cmds_per_min": {
                **_iqr_summary(p10c, ndigits=1),
                "max": round(max(p10c), 1),
            },
            "peak_10s_apm": {
                **_iqr_summary(p10a, ndigits=1),
                "max": round(max(p10a), 1),
            },
            "peak_10s_ability_breakdown": _summarize_peak_ability_group(a_rows),
        }
        pro_ref = PRO_APM_BENCHMARKS.get(label)
        if pro_ref:
            entry["pro_ref"] = dict(pro_ref)
        apm_burst_audit[label] = entry

    if by_matchup:
        mu_summary: dict[str, Any] = {}
        for mu, recs in sorted(by_matchup.items()):
            a_rows = [r["apm_burst"] for r in recs if r.get("apm_burst")]
            if not a_rows:
                continue
            p10c = [float(a["peak_10s_cmds_per_min"]) for a in a_rows]
            mu_summary[mu] = {
                "games": len(a_rows),
                "peak_10s_cmds_per_min": _iqr_summary(p10c, ndigits=1),
                "peak_10s_ability_breakdown": _summarize_peak_ability_group(a_rows),
            }
        if mu_summary:
            apm_burst_audit["by_matchup"] = mu_summary

    macro_hygiene_audit: dict[str, Any] = {}
    for label, recs in (
        ("Protoss", by_race.get("Protoss") or []),
        ("Terran", by_race.get("Terran") or []),
        ("Zerg", by_race.get("Zerg") or []),
        ("All", records),
    ):
        h_rows = [r["macro_hygiene"] for r in recs if r.get("macro_hygiene")]
        if not h_rows:
            continue
        g5 = [float(h["gas_started_by_5m"]) for h in h_rows if h.get("gas_started_by_5m") is not None]
        g7 = [float(h["gas_started_by_7m"]) for h in h_rows if h.get("gas_started_by_7m") is not None]
        batts = [int(h.get("shield_batteries") or 0) for h in h_rows]
        cloak_n = sum(1 for h in h_rows if h.get("personal_cloaking_researched"))
        cloak_w = sum(1 for h in h_rows if h.get("personal_cloaking_wasted"))
        drill_n = sum(1 for h in h_rows if h.get("drill_claws_researched"))
        drill_w = sum(1 for h in h_rows if h.get("drill_claws_wasted"))
        tot_w = sum(int(h.get("wasted_upgrade_count") or 0) for h in h_rows)
        games_w = sum(1 for h in h_rows if int(h.get("wasted_upgrade_count") or 0) > 0)
        entry_h: dict[str, Any] = {
            "games": len(h_rows),
            "games_ge_5m": len(g5),
            "games_ge_7m": len(g7),
            "gas_5m_mean": round(sum(g5) / len(g5), 2) if g5 else None,
            "gas_5m_median": round(quantile(g5, 0.50), 2) if g5 else None,
            "gas_7m_mean": round(sum(g7) / len(g7), 2) if g7 else None,
            "gas_7m_median": round(quantile(g7, 0.50), 2) if g7 else None,
            "personal_cloaking_games": cloak_n,
            "personal_cloaking_wasted_games": cloak_w,
            "drill_claws_games": drill_n,
            "drill_claws_wasted_games": drill_w,
            "total_wasted_upgrades": tot_w,
            "games_with_wasted_upgrade": games_w,
            "shield_batteries_total": sum(batts),
            "shield_batteries_mean": round(sum(batts) / len(batts), 2),
        }
        pro_ref = PRO_APM_BENCHMARKS.get(label) or {}
        if "gas_5m_range" in pro_ref:
            entry_h["pro_gas_5m_range"] = pro_ref["gas_5m_range"]
        if "shield_batteries_per_game" in pro_ref:
            entry_h["pro_shield_batteries_per_game"] = pro_ref["shield_batteries_per_game"]
        macro_hygiene_audit[label] = entry_h

    return apm_burst_audit, macro_hygiene_audit


def audit_ladder_replays(
    replay_paths: list[Path],
    *,
    pro_benchmarks: dict[str, Any] | None = None,
    pro_intel_eco_benchmarks: dict[str, Any] | None = None,
    bot_prefix: str = "Mothman",
    workers: int = 1,
) -> dict[str, Any]:
    """Audit full-game ladder replays for pro upgrade timings, intel freshness, endgame eco, APM/burst, and hygiene."""
    sorted_paths = sorted(replay_paths)
    records: list[dict[str, Any]] = []
    if workers > 1 and len(sorted_paths) > 4:
        jobs = [(str(rp), bot_prefix) for rp in sorted_paths]
        with ProcessPoolExecutor(max_workers=min(workers, os.cpu_count() or 4)) as pool:
            for rec in pool.map(_ladder_replay_worker, jobs, chunksize=1):
                if rec is not None:
                    records.append(rec)
    else:
        for rp in sorted_paths:
            rec = parse_replay_upgrades_and_endgame(rp, bot_prefix=bot_prefix)
            if rec is not None:
                records.append(rec)

    by_race_recs: dict[str, list[dict[str, Any]]] = defaultdict(list)
    for rec in records:
        by_race_recs[rec["our_race"]].append(rec)

    upgrade_audit: dict[str, Any] = {}
    endgame_audit: dict[str, Any] = {}
    intel_audit: dict[str, Any] = {}
    eco_curve_audit: dict[str, Any] = {}
    pro_by_race = (pro_benchmarks or {}).get("by_race") or {}
    pro_ie_by_race = (pro_intel_eco_benchmarks or {}).get("by_race") or {}

    for rname in ("Protoss", "Terran", "Zerg"):
        recs = by_race_recs.get(rname) or []
        if not recs:
            continue
        ge8 = [r for r in recs if r["end_tick"] >= 10752]
        ge12 = [r for r in recs if r["end_tick"] >= 16128]
        ge15 = [r for r in recs if r["end_tick"] >= 20160]
        ge20 = [r for r in recs if r["end_tick"] >= 26880]
        zero_upg_ge8 = sum(1 for r in ge8 if len(r["real_upgrades"]) == 0)

        # Upgrade timings vs pro reference windows
        bot_upg_secs: dict[str, list[float]] = defaultdict(list)
        for r in recs:
            for u in r["real_upgrades"]:
                bot_upg_secs[u["name"]].append(float(u["sec"]))
        pro_upgs = (pro_by_race.get(rname) or {}).get("upgrades") or {}
        upg_table: dict[str, Any] = {}
        for uname in KEY_UPGRADES_BY_RACE[rname]:
            vals = bot_upg_secs.get(uname) or []
            pinfo = pro_upgs.get(uname)
            # Eligible games = games lasting at least to pro p75 (or >=8m if no pro benchmark)
            elig_sec = float(pinfo["p75_sec"]) if pinfo else 480.0
            elig_games = sum(1 for r in recs if r["duration_sec"] >= elig_sec)
            entry: dict[str, Any] = {
                "completed_count": len(vals),
                "eligible_games": elig_games,
                "completion_rate_pct": round(100.0 * len(vals) / max(1, elig_games), 1) if elig_games else None,
                "bot_median_sec": round(quantile(vals, 0.50), 1) if vals else None,
            }
            if pinfo:
                entry["pro_p25_sec"] = pinfo["p25_sec"]
                entry["pro_median_sec"] = pinfo["median_sec"]
                entry["pro_p75_sec"] = pinfo["p75_sec"]
                entry["pro_rate_pct"] = pinfo["rate_pct"]
                if vals:
                    entry["delta_vs_pro_med_sec"] = round(quantile(vals, 0.50) - float(pinfo["median_sec"]), 1)
            upg_table[uname] = entry

        upgrade_audit[rname] = {
            "games": len(recs),
            "games_ge_8m": len(ge8),
            "games_ge_12m": len(ge12),
            "mean_real_upgrades": round(sum(len(r["real_upgrades"]) for r in recs) / len(recs), 2),
            "zero_upgrade_games_ge_8m": zero_upg_ge8,
            "upgrades": upg_table,
        }

        all_remax = [lat for r in recs for lat in r["remax_latencies_sec"]]
        t3_totals: Counter[str] = Counter()
        for r in recs:
            t3_totals.update(r["t3_units_built"])
        w15_vals = [r["workers_at_15m"] for r in recs if r["workers_at_15m"] is not None]
        w20_vals = [r["workers_at_20m"] for r in recs if r["workers_at_20m"] is not None]
        a15_vals = [r["army_supply_at_15m"] for r in recs if r["army_supply_at_15m"] is not None]
        a20_vals = [r["army_supply_at_20m"] for r in recs if r["army_supply_at_20m"] is not None]
        endgame_audit[rname] = {
            "games": len(recs),
            "games_ge_15m": len(ge15),
            "games_ge_20m": len(ge20),
            "mean_duration_min": round(sum(r["duration_sec"] for r in recs) / (60.0 * len(recs)), 2),
            "mean_max_supply": round(sum(r["max_supply_used"] for r in recs) / len(recs), 1),
            "mean_workers_15m": round(sum(w15_vals) / len(w15_vals), 1) if w15_vals else None,
            "mean_workers_20m": round(sum(w20_vals) / len(w20_vals), 1) if w20_vals else None,
            "mean_army_supply_15m": round(sum(a15_vals) / len(a15_vals), 1) if a15_vals else None,
            "mean_army_supply_20m": round(sum(a20_vals) / len(a20_vals), 1) if a20_vals else None,
            "remax_events": len(all_remax),
            "median_remax_latency_sec": round(quantile(all_remax, 0.50), 1) if all_remax else None,
            "mean_late_static_peak": round(sum(r["late_static_defense_peak"] for r in ge12) / len(ge12), 2) if ge12 else None,
            "mean_floating_gt2k_under185_pct": round(sum(r["floating_gt2k_under185_pct"] for r in recs) / len(recs), 1),
            "t3_units_built": dict(t3_totals),
        }

        # Intel-freshness & active recon cadence audit vs Pro IQR
        pro_ie_r = pro_ie_by_race.get(rname) or {}
        pro_fresh = pro_ie_r.get("intel_freshness") or {}
        pro_tools = pro_ie_r.get("recon_tools") or {}
        pro_eco = pro_ie_r.get("endgame_eco") or {}

        intel_recs = [r["intel"] for r in recs if r.get("intel")]
        if intel_recs:
            fresh_cmp: dict[str, Any] = {}
            for fkey in INTEL_FRESHNESS_KEYS:
                vals = [float(ir[fkey]) for ir in intel_recs if ir.get(fkey) is not None]
                nd = 3 if "freshness" in fkey else 1
                entry_f: dict[str, Any] = {
                    "bot_n": len(vals),
                    "bot_median": round(quantile(vals, 0.50), nd) if vals else None,
                    "bot_mean": round(sum(vals) / len(vals), nd) if vals else None,
                }
                pf = pro_fresh.get(fkey) or {}
                if pf.get("median") is not None:
                    entry_f["pro_p25"] = pf["p25"]
                    entry_f["pro_median"] = pf["median"]
                    entry_f["pro_p75"] = pf["p75"]
                    if vals:
                        entry_f["delta_vs_pro_med"] = round(quantile(vals, 0.50) - float(pf["median"]), nd)
                fresh_cmp[fkey] = entry_f

            tools_cmp: dict[str, Any] = {}
            for tname in INTEL_TOOLS_BY_RACE[rname]:
                cnts = [float(ir["tools"][tname]["count"]) for ir in intel_recs]
                used_n = sum(1 for c in cnts if c > 0.0)
                firsts = [
                    float(ir["tools"][tname]["first_sec"])
                    for ir in intel_recs
                    if ir["tools"][tname]["first_sec"] is not None
                ]
                entry_t: dict[str, Any] = {
                    "bot_games_used": used_n,
                    "bot_use_rate_pct": round(100.0 * used_n / len(intel_recs), 1),
                    "bot_mean_count": round(sum(cnts) / len(cnts), 2),
                    "bot_first_med_sec": round(quantile(firsts, 0.50), 1) if firsts else None,
                }
                pt = pro_tools.get(tname) or {}
                if pt:
                    entry_t["pro_use_rate_pct"] = pt.get("use_rate_pct")
                    entry_t["pro_mean_count"] = (pt.get("count_all") or {}).get("mean")
                    entry_t["pro_first_med_sec"] = (pt.get("first_sec") or {}).get("median")
                tools_cmp[tname] = entry_t

            intel_audit[rname] = {
                "games": len(intel_recs),
                "freshness": fresh_cmp,
                "tools": tools_cmp,
            }

        eco_race_cmp: dict[str, Any] = {}
        for bname, _, _ in ECO_TIME_BUCKETS:
            b_recs = [r["eco_buckets"][bname] for r in recs if bname in (r.get("eco_buckets") or {})]
            if not b_recs:
                continue
            pb = pro_eco.get(bname) or {}
            b_cmp: dict[str, Any] = {"games": len(b_recs)}
            for mkey in ECO_METRIC_KEYS:
                vals = [float(br[mkey]) for br in b_recs if br.get(mkey) is not None]
                pm = pb.get(mkey) or {}
                entry_e: dict[str, Any] = {
                    "bot_n": len(vals),
                    "bot_mean": round(sum(vals) / len(vals), 2) if vals else None,
                    "bot_median": round(quantile(vals, 0.50), 2) if vals else None,
                }
                if pm.get("median") is not None:
                    entry_e["pro_p25"] = pm["p25"]
                    entry_e["pro_median"] = pm["median"]
                    entry_e["pro_p75"] = pm["p75"]
                    entry_e["pro_mean"] = pm["mean"]
                    if vals:
                        entry_e["delta_vs_pro_med"] = round(quantile(vals, 0.50) - float(pm["median"]), 2)
                b_cmp[mkey] = entry_e
            eco_race_cmp[bname] = b_cmp
        if eco_race_cmp:
            eco_curve_audit[rname] = eco_race_cmp

    apm_burst_audit, macro_hygiene_audit = summarize_apm_burst_and_hygiene(records)

    return {
        "replays_audited": len(records),
        "upgrade_audit": upgrade_audit,
        "endgame_audit": endgame_audit,
        "intel_audit": intel_audit,
        "eco_curve_audit": eco_curve_audit,
        "apm_burst_audit": apm_burst_audit,
        "macro_hygiene_audit": macro_hygiene_audit,
        "replays": records,
    }


def render_upgrade_endgame_markdown(report: dict[str, Any]) -> str:
    """Render concise Markdown summary of Pro Upgrade Timing, APM/Burst, Hygiene, and Endgame Replay Audit."""
    lines: list[str] = [
        f"# Ladder Pro Upgrade Timing & Endgame Audit ({report['replays_audited']} replays)",
        "",
    ]

    apm_audit = report.get("apm_burst_audit") or {}
    if apm_audit:
        lines.append("## APM, Effective Commands, Peak 10s Burst & Camera Cadence vs Pro IQR")
        lines.append("")
        lines.append(
            "| Group | n | Bot APM Med [p25..p75] | Pro APM Med [p25..p75] | "
            "Cmds/m (Bot/Pro) | Peak10s Cmds/m (Bot/Pro) | Peak10s APM | Cam/m (Bot/Pro) |"
        )
        lines.append("| :--- | ---: | :---: | :---: | :---: | :---: | ---: | :---: |")
        for lbl in ("All", "Protoss", "Terran", "Zerg"):
            row = apm_audit.get(lbl)
            if not row:
                continue
            pr = row.get("pro_ref") or PRO_APM_BENCHMARKS.get(lbl) or {}
            apm_s = row["apm"]
            b_apm = f"{apm_s['median']:.1f} [{apm_s['p25']:.0f}..{apm_s['p75']:.0f}]"
            p_apm = (
                f"{pr['apm_median']:.1f} [{pr['apm_p25']:.0f}..{pr['apm_p75']:.0f}]"
                if "apm_median" in pr
                else "-"
            )
            b_cmd = f"{row['effective_cmds_per_min']['median']:.1f}"
            p_cmd = f"{pr['effective_cmds_per_min']:.1f}" if "effective_cmds_per_min" in pr else "-"
            b_p10c = f"{row['peak_10s_cmds_per_min']['median']:.0f}"
            p_p10c = f"{pr['peak_10s_cmds_per_min']:.0f}" if "peak_10s_cmds_per_min" in pr else "-"
            b_p10a = f"{row['peak_10s_apm']['median']:.0f}"
            b_cam = f"{row['camera_per_min']['median']:.1f}"
            p_cam = f"{pr['camera_per_min']:.1f}" if "camera_per_min" in pr else "-"
            lines.append(
                f"| {lbl} | {row['games']} | {b_apm} | {p_apm} | {b_cmd}/{p_cmd} "
                f"| {b_p10c}/{p_p10c} | {b_p10a} | {b_cam}/{p_cam} |"
            )
        lines.append("")

        has_bd = any(
            ((apm_audit.get(lbl) or {}).get("peak_10s_ability_breakdown") or {}).get("total_peak_cmds", 0) > 0
            for lbl in ("All", "Protoss", "Terran", "Zerg")
        )
        if has_bd:
            lines.append("### Peak 10s Burst Ability Breakdown (RallyBuilding 3673 & Top 5)")
            lines.append("")
            lines.append("| Group | n | Peak10s Cmds/m | RallyBuilding % | Top 5 Burst Abilities |")
            lines.append("| :--- | ---: | ---: | ---: | :--- |")
            for lbl in ("All", "Protoss", "Terran", "Zerg"):
                row = apm_audit.get(lbl)
                if not row:
                    continue
                bd = row.get("peak_10s_ability_breakdown") or {}
                if not bd.get("total_peak_cmds"):
                    continue
                top_str = ", ".join(
                    f"{t['ability']} {t['pct']:.1f}%" for t in (bd.get("top_5_abilities") or [])
                )
                lines.append(
                    f"| {lbl} | {row['games']} | {row['peak_10s_cmds_per_min']['median']:.0f} "
                    f"| {bd['rally_share_pct']:.1f}% | {top_str} |"
                )
            for mu, mrow in sorted((apm_audit.get("by_matchup") or {}).items()):
                bd = mrow.get("peak_10s_ability_breakdown") or {}
                if not bd.get("total_peak_cmds"):
                    continue
                top_str = ", ".join(
                    f"{t['ability']} {t['pct']:.1f}%" for t in (bd.get("top_5_abilities") or [])
                )
                lines.append(
                    f"| {mu} | {mrow['games']} | {mrow['peak_10s_cmds_per_min']['median']:.0f} "
                    f"| {bd['rally_share_pct']:.1f}% | {top_str} |"
                )
            lines.append("")

    hyg_audit = report.get("macro_hygiene_audit") or {}
    if hyg_audit:
        lines.append("## Early Gas (5:00/7:00), Wasted Upgrades & Protoss Shield Batteries")
        lines.append("")
        lines.append(
            "| Race | Games | Gas@5m Mean (Med) | Pro Gas@5m | Gas@7m Mean (Med) | "
            "Wasted Cloak (<2 Ghost) | Wasted DrillClaws (<3 Mine) | Shield Batteries/g |"
        )
        lines.append("| :--- | ---: | :---: | :---: | :---: | :---: | :---: | :---: |")
        for lbl in ("Protoss", "Terran", "Zerg"):
            hr = hyg_audit.get(lbl)
            if not hr:
                continue
            g5_s = (
                f"{hr['gas_5m_mean']:.2f} ({hr['gas_5m_median']:.1f})"
                if hr.get("gas_5m_mean") is not None
                else "-"
            )
            g7_s = (
                f"{hr['gas_7m_mean']:.2f} ({hr['gas_7m_median']:.1f})"
                if hr.get("gas_7m_mean") is not None
                else "-"
            )
            pg5 = str(hr.get("pro_gas_5m_range") or "-")
            clk_s = (
                f"{hr['personal_cloaking_wasted_games']}/{hr['personal_cloaking_games']}"
                if lbl == "Terran"
                else "-"
            )
            drl_s = (
                f"{hr['drill_claws_wasted_games']}/{hr['drill_claws_games']}"
                if lbl == "Terran"
                else "-"
            )
            bat_s = (
                f"{hr['shield_batteries_mean']:.2f} (pro {hr['pro_shield_batteries_per_game']:.2f})"
                if lbl == "Protoss" and hr.get("pro_shield_batteries_per_game") is not None
                else (f"{hr['shield_batteries_mean']:.2f}" if lbl == "Protoss" else "-")
            )
            lines.append(
                f"| {lbl} | {hr['games']} | {g5_s} | {pg5} | {g7_s} | {clk_s} | {drl_s} | {bat_s} |"
            )
        lines.append("")
    for rname in ("Protoss", "Terran", "Zerg"):
        ua = (report.get("upgrade_audit") or {}).get(rname)
        ea = (report.get("endgame_audit") or {}).get(rname)
        if not ua:
            continue
        lines.append(
            f"## {rname} ({ua['games']} games, {ua['games_ge_8m']} >=8m, "
            f"mean {ua['mean_real_upgrades']:.2f} real upgs/game, "
            f"0-upg >=8m: {ua['zero_upgrade_games_ge_8m']})"
        )
        lines.append("")
        lines.append("| Upgrade | Bot Done / Elig | Bot Med (s) | Pro IQR [p25..p75] (s) | Pro Med (s) | Delta (s) |")
        lines.append("| :--- | :---: | ---: | :---: | ---: | ---: |")
        for uname, u in ua["upgrades"].items():
            if u["completed_count"] == 0 and (u.get("pro_rate_pct") or 0.0) < 15.0:
                continue
            b_med = f"{u['bot_median_sec']:.1f}" if u["bot_median_sec"] is not None else "-"
            p_iqr = f"{u['pro_p25_sec']:.0f}..{u['pro_p75_sec']:.0f}" if "pro_p25_sec" in u else "-"
            p_med = f"{u['pro_median_sec']:.1f}" if "pro_median_sec" in u else "-"
            delta = f"{u['delta_vs_pro_med_sec']:+.1f}" if "delta_vs_pro_med_sec" in u else "-"
            lines.append(f"| {uname} | {u['completed_count']}/{u['eligible_games']} | {b_med} | {p_iqr} | {p_med} | {delta} |")
        lines.append("")
        if ea:
            lines.append(
                f"Endgame ({rname}): >=15m={ea['games_ge_15m']}, >=20m={ea['games_ge_20m']}, "
                f"meanMaxSup={ea['mean_max_supply']}, float>2k@<185={ea['mean_floating_gt2k_under185_pct']}%, "
                f"remaxEvents={ea['remax_events']} (med={ea['median_remax_latency_sec']}s), "
                f"lateStaticPeak={ea['mean_late_static_peak']}, T3={ea['t3_units_built']}"
            )
            lines.append("")

        ia = (report.get("intel_audit") or {}).get(rname)
        if ia:
            lines.append(f"### {rname} Intel Freshness & Active Recon Cadence vs Pro IQR")
            lines.append("")
            lines.append("| Signal | Bot Med (Mean) | Pro IQR [p25..p75] | Pro Med | Delta |")
            lines.append("| :--- | ---: | :---: | ---: | ---: |")
            for fkey in INTEL_FRESHNESS_KEYS:
                fc = ia["freshness"].get(fkey) or {}
                b_s = f"{fc['bot_median']} ({fc['bot_mean']})" if fc.get("bot_median") is not None else "-"
                p_iqr = f"{fc['pro_p25']}..{fc['pro_p75']}" if "pro_p25" in fc else "-"
                p_med = str(fc["pro_median"]) if "pro_median" in fc else "-"
                dlt = f"{fc['delta_vs_pro_med']:+}" if "delta_vs_pro_med" in fc else "-"
                lines.append(f"| {fkey} | {b_s} | {p_iqr} | {p_med} | {dlt} |")
            lines.append("")
            lines.append("| Recon Tool | Bot Use % | Bot Mean/g | Bot 1st (s) | Pro Use % | Pro Mean/g | Pro 1st (s) |")
            lines.append("| :--- | ---: | ---: | ---: | ---: | ---: | ---: |")
            for tname, tc in ia["tools"].items():
                b1 = f"{tc['bot_first_med_sec']:.0f}" if tc.get("bot_first_med_sec") is not None else "-"
                pu = f"{tc['pro_use_rate_pct']:.1f}%" if tc.get("pro_use_rate_pct") is not None else "-"
                pm = f"{tc['pro_mean_count']:.2f}" if tc.get("pro_mean_count") is not None else "-"
                p1 = f"{tc['pro_first_med_sec']:.0f}" if tc.get("pro_first_med_sec") is not None else "-"
                lines.append(
                    f"| {tname} | {tc['bot_use_rate_pct']:.1f}% | {tc['bot_mean_count']:.2f} | {b1} "
                    f"| {pu} | {pm} | {p1} |"
                )
            lines.append("")

        eca = (report.get("eco_curve_audit") or {}).get(rname)
        if eca:
            lines.append(f"### {rname} Endgame Eco Curves vs Pro IQR")
            lines.append("")
            lines.append("| Window | Games | ActiveBases (Bot/Pro) | Workers (Bot/Pro) | Wrk@180+ (Bot/Pro) | Gas (Bot/Pro) | OC+PF (Bot/Pro) | ProdSites (Bot/Pro) |")
            lines.append("| :--- | ---: | :---: | :---: | :---: | :---: | :---: | :---: |")
            for bname, _, _ in ECO_TIME_BUCKETS:
                bc = eca.get(bname)
                if not bc:
                    continue

                def _bp(mkey: str, _bc: dict[str, Any] = bc) -> str:
                    m = _bc.get(mkey) or {}
                    bv = f"{m['bot_mean']:.1f}" if m.get("bot_mean") is not None else "-"
                    pv = f"{m['pro_mean']:.1f}" if m.get("pro_mean") is not None else "-"
                    return f"{bv}/{pv}"

                oc_m = bc.get("orbitals") or {}
                pf_m = bc.get("planetaries") or {}
                if rname == "Terran":
                    b_ocpf = (
                        f"{(oc_m.get('bot_mean') or 0.0) + (pf_m.get('bot_mean') or 0.0):.1f}"
                        if oc_m.get("bot_mean") is not None
                        else "-"
                    )
                    p_ocpf = (
                        f"{(oc_m.get('pro_mean') or 0.0) + (pf_m.get('pro_mean') or 0.0):.1f}"
                        if oc_m.get("pro_mean") is not None
                        else "-"
                    )
                    ocpf_str = f"{b_ocpf}/{p_ocpf}"
                else:
                    ocpf_str = "-"
                lines.append(
                    f"| {bname} | {bc['games']} | {_bp('active_mining_bases')} | {_bp('workers')} "
                    f"| {_bp('workers_at_180plus')} | {_bp('active_gas_geysers')} | {ocpf_str} | {_bp('prod_sites')} |"
                )
            lines.append("")
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--arm",
        action="append",
        default=[],
        help="Arm run directory in LABEL=PATH format (repeatable).",
    )
    parser.add_argument(
        "--v-vs-base",
        type=Path,
        default=None,
        help="Swapped-side run dir where candidate is P1 and baseline is P2.",
    )
    parser.add_argument(
        "--base-vs-v",
        type=Path,
        default=None,
        help="Swapped-side run dir where baseline is P1 and candidate is P2.",
    )
    parser.add_argument("--label", default="candidate", help="Candidate label for swapped-side mode.")
    parser.add_argument("--base-label", default="default", help="Baseline label for swapped-side mode.")
    parser.add_argument("--min-unit-ir", type=int, default=80, help="Min in-range ticks to include unit type.")
    parser.add_argument("--top-units", type=int, default=12, help="Max unit types in Markdown table.")
    parser.add_argument("--json-out", type=Path, default=None, help="Optional JSON output path.")
    parser.add_argument("--md-out", type=Path, default=None, help="Optional Markdown output path.")
    parser.add_argument("--ladder-replays-dir", type=Path, default=None, help="Directory of ladder SC2Replay files to audit for pro upgrade timing and endgame health.")
    parser.add_argument("--pro-manifest", type=Path, default=None, help="Optional professional.jsonl path to compute leak-free pro upgrade timing benchmarks.")
    parser.add_argument("--splits", type=Path, default=None, help="Path to splits.json (required with --pro-manifest).")
    parser.add_argument("--expansion-contacts", type=Path, default=None, help="Path to expansion_contacts.json (required with --pro-manifest).")
    parser.add_argument("--pro-benchmarks-cache", type=Path, default=None, help="Optional JSON cache path for computed pro upgrade benchmarks.")
    parser.add_argument("--pro-intel-eco-cache", type=Path, default=None, help="Optional JSON cache path for computed pro intel-freshness and endgame eco benchmarks.")
    parser.add_argument("--bot-prefix", default="Mothman", help="Bot player name prefix for ladder replay audit.")
    parser.add_argument("--workers", type=int, default=8, help="Worker processes for pro benchmark computation.")
    args = parser.parse_args(argv)

    if args.ladder_replays_dir is not None or args.pro_intel_eco_cache is not None:
        pro_bench: dict[str, Any] | None = None
        if args.pro_benchmarks_cache is not None and args.pro_benchmarks_cache.is_file():
            pro_bench = json.loads(args.pro_benchmarks_cache.read_text(encoding="utf-8"))
        elif args.pro_manifest is not None and args.ladder_replays_dir is not None:
            if args.splits is None or args.expansion_contacts is None:
                parser.error("--pro-manifest requires --splits and --expansion-contacts")
            pro_bench = compute_pro_upgrade_benchmarks(
                args.pro_manifest,
                args.splits,
                args.expansion_contacts,
                workers=args.workers,
            )
            if args.pro_benchmarks_cache is not None:
                args.pro_benchmarks_cache.parent.mkdir(parents=True, exist_ok=True)
                args.pro_benchmarks_cache.write_text(json.dumps(pro_bench, indent=2) + "\n", encoding="utf-8")

        pro_ie_bench: dict[str, Any] | None = None
        if args.pro_intel_eco_cache is not None and args.pro_intel_eco_cache.is_file():
            pro_ie_bench = json.loads(args.pro_intel_eco_cache.read_text(encoding="utf-8"))
        elif args.pro_manifest is not None and args.pro_intel_eco_cache is not None:
            if args.splits is None or args.expansion_contacts is None:
                parser.error("--pro-manifest requires --splits and --expansion-contacts")
            pro_ie_bench = compute_pro_intel_eco_benchmarks(
                args.pro_manifest,
                args.splits,
                args.expansion_contacts,
                workers=args.workers,
            )
            args.pro_intel_eco_cache.parent.mkdir(parents=True, exist_ok=True)
            args.pro_intel_eco_cache.write_text(json.dumps(pro_ie_bench, indent=2) + "\n", encoding="utf-8")

        if args.ladder_replays_dir is None:
            print(json.dumps({
                "pro_intel_eco_cache": str(args.pro_intel_eco_cache),
                "pro_replays_parsed": (pro_ie_bench or {}).get("pro_replays_parsed", 0),
                "leakage_audit": (pro_ie_bench or {}).get("leakage_audit", {}),
            }, indent=2))
            return 0

        replays = sorted(args.ladder_replays_dir.rglob("*.SC2Replay"))
        report = audit_ladder_replays(
            replays,
            pro_benchmarks=pro_bench,
            pro_intel_eco_benchmarks=pro_ie_bench,
            bot_prefix=args.bot_prefix,
            workers=args.workers,
        )
        md = render_upgrade_endgame_markdown(report)
        if args.json_out is not None:
            args.json_out.parent.mkdir(parents=True, exist_ok=True)
            args.json_out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
        if args.md_out is not None:
            args.md_out.parent.mkdir(parents=True, exist_ok=True)
            args.md_out.write_text(md + "\n", encoding="utf-8")
        print(md)
        return 0

    arm_specs: list[tuple[str, Path]] = []
    if args.v_vs_base is not None:
        arm_specs.append((args.label, args.v_vs_base))
    if args.base_vs_v is not None:
        arm_specs.append((args.base_label, args.base_vs_v))
    for raw in args.arm:
        if "=" not in raw:
            parser.error(f"--arm requires LABEL=PATH, got {raw!r}")
        lbl, pth = raw.split("=", 1)
        arm_specs.append((lbl.strip(), Path(pth.strip())))
    if not arm_specs:
        parser.error("Provide --v-vs-base/--base-vs-v and/or at least one --arm LABEL=PATH")

    # Locate data.pb from any arm directory
    data_pb: Path | None = None
    for _, rdir in arm_specs:
        found = next(rdir.glob("*/replays/*.inputs-*/*-1/data.pb"), None)
        if found is not None:
            data_pb = found
            break
    if data_pb is None:
        raise FileNotFoundError("Could not find data.pb inside any supplied arm directory")

    uid_names, weapon_table = load_weapon_table(data_pb)
    loaded: dict[str, dict[str, dict[str, Any]]] = {}
    arms_summary: dict[str, Any] = {}
    for lbl, rdir in arm_specs:
        recs = load_arm_dir(rdir, uid_names, weapon_table)
        loaded[lbl] = recs
        arms_summary[lbl] = summarize_arm(recs, uid_names, min_unit_ir=args.min_unit_ir)

    report: dict[str, Any] = {
        "primary_label": arm_specs[0][0],
        "baseline_label": arm_specs[1][0] if len(arm_specs) > 1 else "",
        "arms": arms_summary,
    }
    if args.v_vs_base is not None and args.base_vs_v is not None:
        report["swapped_trade"] = summarize_swapped_trade(loaded[args.label], loaded[args.base_label])

    md = render_markdown(report, top_units=args.top_units)
    if args.json_out is not None:
        args.json_out.parent.mkdir(parents=True, exist_ok=True)
        args.json_out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    if args.md_out is not None:
        args.md_out.parent.mkdir(parents=True, exist_ok=True)
        args.md_out.write_text(md + "\n", encoding="utf-8")
    print(md)
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
