"""Symmetric Pro-Realism Scorecard for evaluating BOTH P1 and P2 in SC2 tactics drills.

Computes three evaluation pillars directly from saved SC2 drill directories:
  - Pillar A: Engagement validity (both sides issuing local combat orders on every front)
  - Pillar B: Pro behavioral fidelity vs held-out pro replays (default: validation fold)
  - Pillar C: Combat quality, worker survival, and optional deterministic replay checks
"""

from __future__ import annotations

import argparse
import asyncio
import gzip
import hashlib
import json
import math
import sys
from collections import Counter, defaultdict
from concurrent.futures import ProcessPoolExecutor
from dataclasses import dataclass, field
from pathlib import Path
from statistics import mean, median

HERE = Path(__file__).resolve().parent
TOOLS = HERE.parent
for entry in (str(HERE), str(TOOLS)):
    if entry not in sys.path:
        sys.path.insert(0, entry)

from clips import _streams
from drill_comparison import unit as normalize_unit
from drill_decision_audit import CONTACT_ABILITIES
from formation_orders import command_rows
from interactions import form as unit_form
from loss_sources import UNITS
from micro_imitation import (
    ACTIONS,
    NONCOMBAT,
    PREVIOUS,
    RADIUS,
    WINDOW,
    alive,
    direction,
    geometry,
    vocabulary,
)
from micro_imitation import (
    contacts as strict_contacts,
)
from micro_receipts import capture_games, observation
from micro_roster import MIN_GAMES, MIN_VOTES
from micro_roster import RACES as RACE_NAMES
from micro_transfer import INTERRUPTED_ENDS, is_guard
from pair_events import extract as tracker_rows
from replay_apm import EVENTS as APM_EVENTS
from replay_apm import peak as peak_window
from replay_commands import COMMAND, expand_commands, record_player
from spell_timeline import ability_catalog

SITE_RADIUS = 12.0
KL_EPS = 1e-4
THRASH_WINDOW = 16
RETREAT_WINDOW = 36
MAX_DRIFT_TILES = 8.0
DEFAULT_SPEED_PER_16 = 2.8125
WORKERS_NORM = {"scv", "probe", "drone", "droneburrowed", "mule"}
BROODLING_NAMES = {"broodling"}
DEFAULT_ARENA_ROOT = Path("/home/sjaconette/sc2-local-arena")
DEFAULT_PRO_FILES = (
    DEFAULT_ARENA_ROOT / "eval-loop/runtime/checks/unlock-1514/micro/clean-old.gz",
    DEFAULT_ARENA_ROOT / "eval-loop/runtime/checks/unlock-1514/micro/clean-modern.gz",
)
DEFAULT_SPLITS = (
    DEFAULT_ARENA_ROOT
    / "eval-loop/runtime/checks/foundation-1801/combat/confirmed/splits.json"
)
RESERVED_CATALOG = HERE / "expansion_contacts.json"

# Fallback LotV movement speeds (SC2 speed units = tiles per 16 game loops)
# used only when no data.pb unit catalog is available alongside a replay.
FALLBACK_SPEEDS = {
    "marine": 3.15,
    "marauder": 3.15,
    "reaper": 5.25,
    "ghost": 3.94,
    "hellion": 5.95,
    "hellbat": 3.15,
    "widowmine": 3.94,
    "siegetank": 3.15,
    "siegetanksieged": 0.0,
    "cyclone": 4.73,
    "thor": 2.62,
    "thorap": 2.62,
    "vikingfighter": 3.85,
    "vikingassault": 3.15,
    "medivac": 3.50,
    "liberator": 4.725,
    "liberatorag": 0.0,
    "raven": 4.13,
    "banshee": 3.85,
    "battlecruiser": 2.625,
    "scv": 3.94,
    "zealot": 3.15,
    "stalker": 4.13,
    "adept": 3.50,
    "sentry": 3.15,
    "hightemplar": 2.62,
    "darktemplar": 3.94,
    "archon": 3.94,
    "immortal": 3.15,
    "colossus": 3.15,
    "disruptor": 3.15,
    "phoenix": 5.95,
    "voidray": 3.50,
    "oracle": 5.60,
    "tempest": 3.15,
    "carrier": 2.62,
    "mothership": 2.62,
    "warpprism": 4.13,
    "observer": 2.62,
    "probe": 3.94,
    "zergling": 4.13,
    "baneling": 3.50,
    "roach": 3.15,
    "ravager": 3.85,
    "hydralisk": 3.15,
    "lurkermp": 4.13,
    "lurkermpburrowed": 0.0,
    "queen": 1.31,
    "mutalisk": 5.60,
    "corruptor": 4.725,
    "broodlord": 1.97,
    "viper": 4.13,
    "infestor": 3.15,
    "ultralisk": 4.13,
    "swarmhostmp": 3.15,
    "overlord": 0.902,
    "overseer": 2.62,
    "drone": 3.94,
}


def unit_cost(name: str) -> float:
    """Return estimated mineral+gas value for a unit name."""
    if name in UNITS:
        return float(UNITS[name])
    norm = normalize_unit(name)
    for key, val in UNITS.items():
        if normalize_unit(key) == norm:
            return float(val)
    return 0.0


def kl_divergence(p: dict[str, float], q: dict[str, float], eps: float = KL_EPS) -> float:
    """Compute smoothed KL(p || q) in nats over a shared action dictionary."""
    keys = list(p.keys())
    if not keys:
        return 0.0
    denom_p = sum(max(p[k], 0.0) for k in keys) + eps * len(keys)
    denom_q = sum(max(q.get(k, 0.0), 0.0) for k in keys) + eps * len(keys)
    total = 0.0
    for k in keys:
        pk = (max(p[k], 0.0) + eps) / denom_p
        qk = (max(q.get(k, 0.0), 0.0) + eps) / denom_q
        total += pk * math.log(pk / qk)
    return total


def js_divergence_bits(p: dict[str, float], q: dict[str, float]) -> float:
    """Compute base-2 Jensen-Shannon divergence bounded in [0, 1]."""
    keys = list(p.keys())
    if not keys:
        return 0.0
    m = {k: 0.5 * (max(p[k], 0.0) + max(q.get(k, 0.0), 0.0)) for k in keys}
    js_nats = 0.0
    for dist_map in (p, q):
        for k in keys:
            val = max(dist_map.get(k, 0.0), 0.0)
            if val > 0.0 and m[k] > 0.0:
                js_nats += 0.5 * val * math.log(val / m[k])
    return max(0.0, min(1.0, js_nats / math.log(2.0)))


def total_variation(p: dict[str, float], q: dict[str, float]) -> float:
    """Compute Total Variation distance bounded in [0, 1]."""
    keys = list(p.keys())
    return 0.5 * sum(abs(p[k] - q.get(k, 0.0)) for k in keys)


def direct_to_attack_ratio(shares: dict[str, float] | None) -> float | None:
    """Return target / (target + attack) share when attack orders exist."""
    if not shares:
        return None
    denom = shares.get("target", 0.0) + shares.get("attack", 0.0)
    if denom <= 1e-12:
        return None
    return shares.get("target", 0.0) / denom


@dataclass
class CellSupport:
    rows: int = 0
    games: set = field(default_factory=set)
    commands: set = field(default_factory=set)
    votes: Counter = field(default_factory=Counter)

    def add(self, sha: str, side: int, order_idx: int, action: str, weight: float) -> None:
        self.rows += 1
        self.games.add(sha)
        self.commands.add((sha, side, order_idx))
        self.votes[action] += weight

    def merge(self, other: CellSupport) -> None:
        self.rows += other.rows
        self.games.update(other.games)
        self.commands.update(other.commands)
        self.votes.update(other.votes)

    @property
    def weight(self) -> float:
        return math.fsum(self.votes.values())

    def enough_pro(self) -> bool:
        return len(self.games) >= MIN_GAMES and self.weight >= MIN_VOTES - 1e-9

    def shares(self) -> dict[str, float] | None:
        total = self.weight
        if total <= 0.0:
            return None
        return {a: self.votes[a] / total for a in ACTIONS}

    def record(self) -> dict:
        return {
            "rows": self.rows,
            "games": len(self.games),
            "commands": len(self.commands),
            "votes": round(self.weight, 4),
            "shares": (
                {a: round(v, 6) for a, v in self.shares().items()}
                if self.weight > 0.0
                else None
            ),
        }


def collect_cells(rows) -> tuple[dict[tuple, CellSupport], set[str]]:
    """Bucket contact rows by (matchup, actor_kind, nearest_foe_kind, distance_band)."""
    cells: dict[tuple, CellSupport] = defaultdict(CellSupport)
    shas: set[str] = set()
    for row in rows:
        sha, _, matchup, _, side, order_idx, actor, nearest, _, geom, action_id, weight = row
        distance = geom[0] * RADIUS
        if not (0.0 <= distance <= RADIUS + 1e-6):
            continue
        band = 0 if distance < 4.0 else 1 if distance < 8.0 else 2
        action = ACTIONS[action_id]
        cells[matchup, actor, nearest, band].add(sha, side, order_idx, action, weight)
        shas.add(sha)
    return cells, shas


def load_pro_cells(pro_paths: list[Path], fold: str) -> tuple[dict[tuple, CellSupport], set[str]]:
    """Load pro contact rows for the requested split fold into matched-context cells."""
    cells: dict[tuple, CellSupport] = defaultdict(CellSupport)
    shas: set[str] = set()
    for path in pro_paths:
        opener = gzip.open if path.suffix == ".gz" else Path.open
        with opener(path, "rt") as stream:
            for line in stream:
                row = json.loads(line)
                if row[1] != fold:
                    continue
                sha, _, matchup, _, side, order_idx, actor, nearest, _, geom, action_id, weight = row
                distance = geom[0] * RADIUS
                if not (0.0 <= distance <= RADIUS + 1e-6):
                    continue
                band = 0 if distance < 4.0 else 1 if distance < 8.0 else 2
                cells[matchup, actor, nearest, band].add(
                    sha, side, order_idx, ACTIONS[action_id], weight
                )
                shas.add(sha)
    if not cells:
        raise ValueError(f"No pro contact rows found for fold '{fold}' in {pro_paths}")
    return cells, shas


def compare_against_pro(
    keys: list[tuple],
    pro_cells: dict[tuple, CellSupport],
    bot_cells: dict[tuple, CellSupport],
) -> dict:
    """Compute matched-context divergence metrics (JSD, TV, KL, kiting, direct ratio)."""
    raw_bot = CellSupport()
    for k in keys:
        if k in bot_cells:
            raw_bot.merge(bot_cells[k])
    paired = [k for k in keys if k in bot_cells and k in pro_cells and pro_cells[k].enough_pro()]
    matched_bot = CellSupport()
    matched_pro = CellSupport()
    pro_reweighted: Counter = Counter()
    close_mid_bot: Counter = Counter()
    close_mid_pro: Counter = Counter()

    for k in paired:
        b_cell = bot_cells[k]
        p_cell = pro_cells[k]
        matched_bot.merge(b_cell)
        matched_pro.merge(p_cell)
        p_shares = p_cell.shares()
        b_weight = b_cell.weight
        for action, share in p_shares.items():
            pro_reweighted[action] += share * b_weight
        band = k[3]
        if band in (0, 1):
            close_mid_bot.update(b_cell.votes)
            for action, share in p_shares.items():
                close_mid_pro[action] += share * b_weight

    coverage = (matched_bot.weight / raw_bot.weight) if raw_bot.weight > 0.0 else None
    bot_shares = matched_bot.shares()
    pro_shares = (
        {a: pro_reweighted[a] / matched_bot.weight for a in ACTIONS}
        if matched_bot.weight > 0.0
        else None
    )

    cm_bot_total = math.fsum(close_mid_bot.values())
    cm_pro_total = math.fsum(close_mid_pro.values())
    bot_kite = (
        (close_mid_bot["back"] + close_mid_bot["side"]) / cm_bot_total
        if cm_bot_total > 0.0
        else None
    )
    pro_kite = (
        (close_mid_pro["back"] + close_mid_pro["side"]) / cm_pro_total
        if cm_pro_total > 0.0
        else None
    )

    raw_shares = raw_bot.shares()
    return {
        "raw_bot": raw_bot.record(),
        "matched_bot": matched_bot.record(),
        "matched_pro_support": matched_pro.record(),
        "vote_coverage": round(coverage, 4) if coverage is not None else None,
        "matched_contexts": len(paired),
        "total_bot_contexts": sum(1 for k in keys if k in bot_cells),
        "bot_shares_matched": (
            {a: round(v, 6) for a, v in bot_shares.items()} if bot_shares else None
        ),
        "pro_shares_reweighted": (
            {a: round(v, 6) for a, v in pro_shares.items()} if pro_shares else None
        ),
        "js_divergence_bits": (
            round(js_divergence_bits(bot_shares, pro_shares), 4)
            if bot_shares and pro_shares
            else None
        ),
        "total_variation": (
            round(total_variation(bot_shares, pro_shares), 4)
            if bot_shares and pro_shares
            else None
        ),
        "kl_bot_to_pro_nats": (
            round(kl_divergence(bot_shares, pro_shares), 4)
            if bot_shares and pro_shares
            else None
        ),
        "direct_to_attack_ratio": {
            "bot_matched": (
                round(direct_to_attack_ratio(bot_shares), 4)
                if direct_to_attack_ratio(bot_shares) is not None
                else None
            ),
            "pro_reweighted": (
                round(direct_to_attack_ratio(pro_shares), 4)
                if direct_to_attack_ratio(pro_shares) is not None
                else None
            ),
            "bot_raw": (
                round(direct_to_attack_ratio(raw_shares), 4)
                if direct_to_attack_ratio(raw_shares) is not None
                else None
            ),
        },
        "kiting_share_0_to_8": {
            "bot_matched": round(bot_kite, 4) if bot_kite is not None else None,
            "pro_reweighted": round(pro_kite, 4) if pro_kite is not None else None,
            "matched_votes": round(cm_bot_total, 4),
        },
    }


def load_speeds_from_data_pb(run_dirs: list[Path]) -> dict[str, float]:
    """Read exact unit movement speeds from any captured data.pb, falling back to LotV defaults."""
    speeds = dict(FALLBACK_SPEEDS)
    for root in run_dirs:
        candidates = sorted(root.rglob("data.pb"))
        if not candidates:
            continue
        try:
            from s2clientprotocol import sc2api_pb2

            resp = sc2api_pb2.Response.FromString(candidates[0].read_bytes())
            for entry in resp.data.units:
                if entry.HasField("movement_speed"):
                    speeds[normalize_unit(entry.name)] = float(entry.movement_speed)
            break
        except (ImportError, OSError, ValueError):
            pass
    return speeds


def discover_cases(run_dirs: list[Path]) -> list[tuple[Path, dict, dict, Path]]:
    """Find all drill cases across one or more run directories."""
    found = []
    seen_folders: set[Path] = set()
    for root in run_dirs:
        root = root.resolve()
        arena_files = []
        if (root / "arena.json").is_file():
            arena_files = [root / "arena.json"]
        else:
            arena_files = sorted(root.glob("*/arena.json"))
            if not arena_files:
                arena_files = sorted(root.rglob("arena.json"))
        for arena_path in arena_files:
            folder = arena_path.parent
            if folder in seen_folders:
                continue
            seen_folders.add(folder)
            report = json.loads(arena_path.read_bytes())
            scenarios = report.get("scenarios") or []
            replays = sorted((folder / "replays").glob("*.SC2Replay"))
            if not replays:
                replays = sorted(folder.glob("*.SC2Replay"))
            for row in scenarios:
                replay_path = None
                if len(replays) == 1:
                    replay_path = replays[0]
                elif row.get("duel_inputs"):
                    stem = row["duel_inputs"].split(".inputs-", 1)[0] + ".SC2Replay"
                    cand = folder / "replays" / stem
                    if cand.is_file():
                        replay_path = cand
                elif replays:
                    for rp in replays:
                        if row["id"] in rp.name:
                            replay_path = rp
                            break
                    if replay_path is None:
                        replay_path = replays[0]
                if replay_path is not None and replay_path.is_file():
                    found.append((folder, report, row, replay_path))
    return found


def case_origins(folder: Path, row: dict) -> list[str]:
    """Collect all pro/source origin IDs referenced by a scenario (solo or multi-front)."""
    origins: list[str] = []
    if row.get("origin_match_id"):
        origins.append(str(row["origin_match_id"]))
    for fight in (row.get("concurrent") or {}).get("fights") or []:
        src = fight.get("source") or {}
        origin = src.get("origin_match_id") or src.get("origin") or src.get("sha")
        if origin:
            origins.append(str(origin))
    case_path = folder / "case.json"
    if case_path.is_file():
        try:
            case_data = json.loads(case_path.read_bytes())
            for sc in case_data.get("scenarios", []):
                if sc.get("origin_match_id"):
                    origins.append(str(sc["origin_match_id"]))
                for fight in sc.get("fights") or []:
                    src = fight.get("source") or {}
                    origin = src.get("origin_match_id") or src.get("origin") or src.get("sha")
                    if origin:
                        origins.append(str(origin))
        except (OSError, ValueError, TypeError):
            pass
    return sorted(set(origins))


def required_fronts(row: dict, units: dict[int, list], start_loop: int) -> list[dict]:
    """Identify required tactical fronts and their centers + starting tags."""
    concurrent = (row.get("concurrent") or {}).get("fights") or []
    if concurrent:
        fronts = []
        for idx, fight in enumerate(concurrent, 1):
            center = tuple(fight["site"])
            raw_tags = fight.get("starting_tags") or [[], []]
            p1_tags = {int(t) & 0xFFFFFFFF for t in raw_tags[0]}
            p2_tags = {int(t) & 0xFFFFFFFF for t in raw_tags[1]}
            fronts.append(
                {
                    "name": (fight.get("source") or {}).get("drill_id") or f"front-{idx}",
                    "center": center,
                    "p1_tags": p1_tags,
                    "p2_tags": p2_tags,
                    "ours_first_reset": fight.get("ours_first_reset"),
                    "distant_attack_moves": fight.get("distant_attack_moves"),
                }
            )
        return fronts

    two_base = row.get("two_base_setup") or {}
    if "main" in two_base and "natural" in two_base:
        fronts = []
        centers = {
            site: tuple(two_base[site]["xy"])
            for site in ("main", "natural")
            if two_base[site].get("xy")
        }
        tb_stats = row.get("two_base") or {}
        for site, center in centers.items():
            p1_tags: set[int] = set()
            p2_tags: set[int] = set()
            for tag, rec in units.items():
                if not alive(rec, start_loop):
                    continue
                if normalize_unit(unit_form(rec, start_loop)) in WORKERS_NORM:
                    continue
                closest = min(centers, key=lambda s: math.dist(centers[s], (rec[3], rec[4])))
                if closest == site:
                    if rec[0] == 1:
                        p1_tags.add(tag)
                    elif rec[0] == 2:
                        p2_tags.add(tag)
            fronts.append(
                {
                    "name": site,
                    "center": center,
                    "p1_tags": p1_tags,
                    "p2_tags": p2_tags,
                    "ours_first_reset": (tb_stats.get(site) or {}).get(
                        "first_guard_reset_loop"
                    ),
                    "distant_attack_moves": None,
                }
            )
        return fronts

    # Single-front scenario: center on starting combat units.
    pts = []
    p1_tags = set()
    p2_tags = set()
    snap = (row.get("fight_snapshots") or {}).get("start") or {}
    for side_key, target_set in (("p1", p1_tags), ("p2", p2_tags)):
        for u in snap.get(side_key) or []:
            if normalize_unit(u.get("type", "")) in WORKERS_NORM:
                continue
            pts.append((float(u["x"]), float(u["y"])))
            if "tag" in u:
                target_set.add(int(u["tag"]) & 0xFFFFFFFF)
    if not pts:
        for tag, rec in units.items():
            if not alive(rec, start_loop):
                continue
            if normalize_unit(unit_form(rec, start_loop)) in WORKERS_NORM:
                continue
            pts.append((float(rec[3]), float(rec[4])))
            if rec[0] == 1:
                p1_tags.add(tag)
            elif rec[0] == 2:
                p2_tags.add(tag)
    center = (
        (sum(p[0] for p in pts) / len(pts), sum(p[1] for p in pts) / len(pts))
        if pts
        else (0.0, 0.0)
    )
    return [
        {
            "name": "front-1",
            "center": center,
            "p1_tags": p1_tags,
            "p2_tags": p2_tags,
            "ours_first_reset": None,
            "distant_attack_moves": None,
        }
    ]


def _extract_proxy_telemetry(folder: Path, row: dict) -> dict | None:
    """Read P1 (and optional P2) proxy receipts + P1 ranged reload-step kiting."""
    try:
        captures = list(capture_games(folder))
    except (OSError, ValueError, KeyError, TypeError):
        return None
    if not captures:
        return None
    _, _, game, frames = captures[0]
    sent_path = frames / "sent.json"
    p2_sent_path = frames / "p2_sent.json"
    if not sent_path.is_file() and not p2_sent_path.is_file():
        return None
    start = int(row["start_loop"])
    end = int(row["end_loop"])

    def _count_receipts(path: Path) -> dict | None:
        if not path.is_file():
            return None
        payload = json.loads(path.read_bytes())
        accepted = 0
        rejected = 0
        for tick_str, cmds in payload.items():
            t = int(tick_str)
            if not (start <= t <= end):
                continue
            for cmd in cmds:
                res = cmd.get("result")
                if res == 1:
                    accepted += 1
                elif res is not None:
                    rejected += 1
        return {"accepted": accepted, "rejected": rejected}

    p1_counts = _count_receipts(sent_path)
    p2_counts = _count_receipts(p2_sent_path)

    reload_intervals = 0
    kited_intervals = 0
    first_reset: int | None = None
    if sent_path.is_file():
        sent = json.loads(sent_path.read_bytes())
        ticks = [t for t in game["wire_ticks"] if start <= t <= end]
        if len(ticks) >= 2:
            prev_cd: dict[int, float] = {}
            in_reload: dict[int, bool] = {}
            stepped_in_reload: dict[int, bool] = {}
            for tick in ticks:
                obs_path = frames / f"{tick}.pb"
                if not obs_path.is_file():
                    continue
                frame = observation(obs_path, tick)
                own = {
                    u.tag: u
                    for u in frame.raw_data.units
                    if u.alliance == 1
                    and u.display_type == 1
                    and not u.is_hallucination
                    and u.health > 0
                }
                moved_tags: set[int] = set()
                for order in sent.get(str(tick), ()):
                    if (
                        order.get("result") == 1
                        and not order.get("queued")
                        and order.get("ability") in (16, 3794)
                    ):
                        moved_tags.update(order.get("units", ()))

                for tag, u in own.items():
                    if not u.HasField("weapon_cooldown"):
                        continue
                    cd = float(u.weapon_cooldown)
                    old = prev_cd.get(tag)
                    if old is not None and cd > old:
                        if first_reset is None:
                            first_reset = tick - start
                        if in_reload.get(tag):
                            reload_intervals += 1
                            if stepped_in_reload.get(tag):
                                kited_intervals += 1
                        in_reload[tag] = True
                        stepped_in_reload[tag] = False
                    if in_reload.get(tag) and cd > 0.0 and tag in moved_tags:
                        stepped_in_reload[tag] = True
                    prev_cd[tag] = cd

    return {
        "p1_receipts": p1_counts,
        "p2_receipts": p2_counts,
        "first_weapon_reset_loop": first_reset,
        "reload_intervals": reload_intervals,
        "kited_intervals": kited_intervals,
        "reload_step_rate": (
            round(kited_intervals / reload_intervals, 4) if reload_intervals > 0 else None
        ),
    }


def _extrapolate_pos(
    state: list,
    target_tick: int,
    speed_per_loop: float,
) -> tuple[float, float]:
    """Causally advance a unit from its last known position to target_tick (t <= target_tick)."""
    last_tick, x, y, goal = state
    if goal is None or target_tick <= last_tick or speed_per_loop <= 0.0:
        return x, y
    dt = target_tick - last_tick
    dist_step = min(MAX_DRIFT_TILES, dt * speed_per_loop)
    gx, gy = goal
    dx, dy = gx - x, gy - y
    total = math.hypot(dx, dy)
    if total <= 1e-6:
        return x, y
    if dist_step >= total:
        return gx, gy
    scale = dist_step / total
    return x + dx * scale, y + dy * scale


def analyze_case(task: tuple[Path, dict, dict, Path, dict[str, float]]) -> dict:
    """Decode one SC2 drill replay and score Pillars A, B, and C symmetrically for P1 & P2."""
    folder, report, row, replay_path, speeds = task
    kinds = vocabulary()
    sha = hashlib.sha256(replay_path.read_bytes()).hexdigest()
    start_loop = int(row.get("start_loop") or 0)
    end_loop = int(row.get("end_loop") or 0)

    with _streams(replay_path) as (archive, header, protocol):
        build = header["m_version"]["m_baseBuild"]
        elapsed = int(header["m_elapsedGameLoops"])
        if end_loop <= 0 or end_loop > elapsed:
            end_loop = elapsed
        details = protocol.decode_replay_details(archive.read_file("replay.details"))
        names = {side: p["m_name"].decode() for side, p in enumerate(details["m_playerList"], 1)}
        meta_players = {
            p["PlayerID"]: p
            for p in json.loads(archive.read_file("replay.gamemetadata.json"))["Players"]
        }
        tracker = list(
            protocol.decode_replay_tracker_events(archive.read_file("replay.tracker.events"))
        )
        events = list(
            protocol.decode_replay_game_events(archive.read_file("replay.game.events"))
        )
        users: dict[int, int] = {}
        for ev in tracker:
            if ev["_event"].endswith("SPlayerSetupEvent"):
                record_player(users, ev)
        orders = command_rows(tracker, events, build)
        data = tracker_rows(tracker, (), scenario=True)
        abilities = ability_catalog(build)

        # Align expanded raw command events with decoded orders to identify all combat spells.
        raw_cmds = [
            ev
            for ev in expand_commands(events)
            if ev["_event"] == COMMAND and (ev.get("_userid") or {}).get("m_userId") in users
        ]
        order_abilities: list[str | None] = []
        for ev in raw_cmds:
            abil = ev.get("m_abil") or {}
            code = (abil.get("m_abilLink"), abil.get("m_abilCmdIndex"))
            spec = abilities.get(code)
            order_abilities.append(spec.name if spec is not None else None)

        # Replay APM / active-window order cadence per side (symmetric P1 & P2).
        active_cmd_ticks: dict[int, list[int]] = {1: [], 2: []}
        active_events: dict[int, Counter] = {1: Counter(), 2: Counter()}
        for ev in events:
            side = users.get((ev.get("_userid") or {}).get("m_userId"))
            if side not in (1, 2):
                continue
            tick = ev["_gameloop"]
            if not (start_loop <= tick <= end_loop):
                continue
            ev_name = ev["_event"].rsplit(".", 1)[-1]
            mapped = APM_EVENTS.get(ev_name)
            if mapped:
                active_events[side][mapped] += 1
                if mapped in ("command", "target_update"):
                    active_cmd_ticks[side].append(tick)

    units = {int(k): v for k, v in data["units"].items()}
    race_p1 = (row.get("race") or meta_players.get(1, {}).get("AssignedRace", "T"))[0].upper()
    race_p2 = (row.get("enemy_race") or meta_players.get(2, {}).get("AssignedRace", "T"))[0].upper()
    matchups = {1: f"{race_p1}v{race_p2}", 2: f"{race_p2}v{race_p1}"}

    # Check for setup Broodlings alive at release.
    broodlings_at_release = sum(
        1
        for rec in units.values()
        if alive(rec, start_loop)
        and normalize_unit(unit_form(rec, start_loop)) in BROODLING_NAMES
    )

    # Build causal position state initialized from SUnitBorn/Init and refined by fight_snapshots.start.
    pos_state: dict[int, list] = {}
    for tag, rec in units.items():
        pos_state[tag] = [rec[1], float(rec[3]), float(rec[4]), None]
    snap_start = (row.get("fight_snapshots") or {}).get("start") or {}
    for side_key in ("p1", "p2"):
        for u in snap_start.get(side_key) or []:
            if "tag" in u and "x" in u and "y" in u:
                t_low = int(u["tag"]) & 0xFFFFFFFF
                if t_low in pos_state:
                    pos_state[t_low] = [start_loop, float(u["x"]), float(u["y"]), None]

    # Index tracker position updates by tick.
    pos_by_tick: dict[int, list[tuple[int, float, float]]] = defaultdict(list)
    for tick, tag, x, y in data["positions"]:
        pos_by_tick[tick].append((tag, float(x), float(y)))
    pos_ticks = sorted(pos_by_tick)
    pos_cursor = 0

    fronts = required_fronts(row, units, start_loop)
    front_local_orders: dict[tuple[str, int], int] = Counter()
    front_first_order: dict[tuple[str, int], int] = {}
    front_leaked_units: dict[tuple[str, int], set[int]] = defaultdict(set)

    # Track behavioral counters symmetrically per side (1 = P1, 2 = P2).
    contact_rows: dict[int, list] = {1: [], 2: []}
    ability_counts: dict[int, Counter] = {1: Counter(), 2: Counter()}
    combat_order_counts: dict[int, int] = {1: 0, 2: 0}
    thrash_events: dict[int, int] = {1: 0, 2: 0}
    disengage_ratios: dict[int, list[float]] = {1: [], 2: []}
    past_action: dict[tuple[int, int], tuple[int, str]] = {}
    past_dir_action: dict[tuple[int, int], tuple[int, str]] = {}
    consecutive_back: dict[tuple[int, int], tuple[int, int]] = {}

    def speed_of(tag: int, tick: int) -> float:
        rec = units[tag]
        norm = normalize_unit(unit_form(rec, tick))
        return speeds.get(norm, DEFAULT_SPEED_PER_16) / 16.0

    # Walk all orders chronologically while advancing tracker snapshots strictly causally (t <= tick).
    for idx, order in enumerate(orders):
        tick, side, tags, action, target, point, queued, snap_pt = order
        abil_name = order_abilities[idx] if idx < len(order_abilities) else None

        while pos_cursor < len(pos_ticks) and pos_ticks[pos_cursor] <= tick:
            ptick = pos_ticks[pos_cursor]
            for utag, ux, uy in pos_by_tick[ptick]:
                if utag in pos_state:
                    pos_state[utag][0] = ptick
                    pos_state[utag][1] = ux
                    pos_state[utag][2] = uy
            pos_cursor += 1

        if side not in (1, 2) or tick > end_loop:
            continue

        # Pre-release orders only update causal goals; never score before start_loop.
        if tick < start_loop:
            if not queued and tags and action in ("move", "attack", "target"):
                dest = point or snap_pt
                if dest is not None:
                    for utag in tags:
                        if utag in pos_state and alive(units[utag], tick):
                            cx, cy = _extrapolate_pos(pos_state[utag], tick, speed_of(utag, tick))
                            pos_state[utag] = [tick, cx, cy, dest]
            continue

        if queued or not tags:
            continue

        # Update causal snapshot point of targeted enemy if observed at this exact loop.
        if action == "target" and target in pos_state and snap_pt is not None:
            pos_state[target][0] = tick
            pos_state[target][1] = float(snap_pt[0])
            pos_state[target][2] = float(snap_pt[1])

        is_combat_ability = abil_name in CONTACT_ABILITIES or action == "blink"
        is_combat_action = action in ("target", "attack", "move", "hold", "blink") or is_combat_ability
        if not is_combat_action:
            continue

        # Causally snapshot all living units at tick.
        cur_pos: dict[int, tuple[float, float]] = {}
        side_units: dict[int, list[tuple[int, int, float, float]]] = {1: [], 2: []}
        for utag, rec in units.items():
            if rec[0] not in (1, 2) or not alive(rec, tick):
                continue
            cx, cy = _extrapolate_pos(pos_state[utag], tick, speed_of(utag, tick))
            cur_pos[utag] = (cx, cy)
            ukind = kinds.get(normalize_unit(unit_form(rec, tick)))
            if ukind:
                side_units[rec[0]].append((utag, ukind, cx, cy))

        # Check front engagement and distant-route leakage symmetrically for P1 and P2.
        live_selected = [t for t in tags if t in cur_pos and units[t][0] == side]
        if not live_selected:
            continue
        dest_pt = point or snap_pt
        if action == "target" and target in cur_pos and dest_pt is None:
            dest_pt = cur_pos[target]

        combat_order_counts[side] += 1
        if is_combat_ability:
            ability_counts[side][abil_name or "Blink"] += 1

        # Determine if this command engages each required front (actor or target within 12t).
        for fr in fronts:
            fname = fr["name"]
            center = fr["center"]
            own_tags = fr["p1_tags"] if side == 1 else fr["p2_tags"]
            foe_tags = fr["p2_tags"] if side == 1 else fr["p1_tags"]
            foe_alive_here = [t for t in foe_tags if t in cur_pos]
            actor_near = any(math.dist(cur_pos[t], center) <= SITE_RADIUS for t in live_selected)
            dest_near = dest_pt is not None and math.dist(dest_pt, center) <= SITE_RADIUS
            member_selected = any(t in own_tags for t in live_selected)
            # An order counts as local combat on a front if a front unit or nearby unit acts
            # with actor or destination within SITE_RADIUS, OR targets a living enemy on that front.
            target_on_front = action == "target" and target in foe_tags
            if (actor_near or dest_near or target_on_front) and (
                dest_near or target_on_front or (actor_near and (action in ("hold", "blink") or is_combat_ability))
            ):
                front_local_orders[fname, side] += 1
                front_first_order.setdefault((fname, side), tick - start_loop)
            elif (
                member_selected
                and dest_pt is not None
                and math.dist(dest_pt, center) > SITE_RADIUS
                and foe_alive_here
                and action in ("attack", "target", "move")
            ):
                for t in live_selected:
                    if t in own_tags and math.dist(cur_pos[t], center) <= SITE_RADIUS:
                        front_leaked_units[fname, side].add(t)

        # Build matched-context contact rows (7-class micro_imitation schema) symmetrically.
        if action in PREVIOUS[1:] and side_units[3 - side]:
            valid_target = True
            if action == "target":
                victim = units.get(target)
                if victim is None or victim[0] != 3 - side or not alive(victim, tick):
                    valid_target = False
            if valid_target:
                per_actor_rows = []
                thrash_hit = False
                disengage_triggered = False
                disengage_anchor: tuple[float, float] | None = None
                for utag in sorted(set(live_selected)):
                    rec = units[utag]
                    ukind = kinds.get(normalize_unit(unit_form(rec, tick)))
                    if not ukind or ukind in NONCOMBAT:
                        continue
                    origin = cur_pos[utag]
                    info = geometry(
                        origin,
                        (entry[1:] for entry in side_units[side] if entry[0] != utag),
                        side_units[3 - side],
                    )
                    if info is None:
                        continue
                    foe_kind, vec, axis = info
                    label = direction(dest_pt, origin, axis) if action == "move" else action
                    if not label:
                        continue
                    then, prev = past_action.get((side, utag), (-1000, "unknown"))
                    if tick - then > WINDOW or prev not in PREVIOUS:
                        prev_name = "unknown"
                    else:
                        prev_name = prev
                    # Thrash detection uses uncollapsed directional history so close<->back
                    # and back->attack/target reversals are detected symmetrically.
                    dir_then, prev_dir = past_dir_action.get((side, utag), (-1000, "unknown"))
                    if is_thrash_reversal(prev_dir, label, tick - dir_then):
                        thrash_hit = True
                    # Retreat/disengage onset: >= 2 consecutive back moves within 36 loops.
                    if label == "back":
                        prev_b_tick, prev_b_cnt = consecutive_back.get((side, utag), (-1000, 0))
                        if tick - prev_b_tick <= RETREAT_WINDOW:
                            new_cnt = prev_b_cnt + 1
                        else:
                            new_cnt = 1
                        consecutive_back[side, utag] = (tick, new_cnt)
                        if new_cnt == 2:
                            disengage_triggered = True
                            disengage_anchor = origin
                    elif label in ("target", "attack", "close"):
                        consecutive_back.pop((side, utag), None)

                    per_actor_rows.append(
                        [
                            sha,
                            "drill",
                            matchups[side],
                            tick,
                            side,
                            idx,
                            ukind,
                            foe_kind,
                            PREVIOUS.index(prev_name),
                            vec,
                            ACTIONS.index(label),
                        ]
                    )
                    past_action[side, utag] = (
                        tick,
                        "move" if label in ("close", "back", "side") else label,
                    )
                    past_dir_action[side, utag] = (tick, label)
                if per_actor_rows:
                    w = 1.0 / len(per_actor_rows)
                    for r in per_actor_rows:
                        contact_rows[side].append([*r, w])
                if thrash_hit:
                    thrash_events[side] += 1
                if disengage_triggered and disengage_anchor is not None:
                    own_val = sum(
                        unit_cost(unit_form(units[t], tick))
                        for t, _, ux, uy in side_units[side]
                        if math.dist(disengage_anchor, (ux, uy)) <= RADIUS
                    )
                    foe_val = sum(
                        unit_cost(unit_form(units[t], tick))
                        for t, _, ux, uy in side_units[3 - side]
                        if math.dist(disengage_anchor, (ux, uy)) <= RADIUS
                    )
                    if own_val + foe_val > 0.0:
                        disengage_ratios[side].append(own_val / (own_val + foe_val))

        # Update causal destination state AFTER scoring the order at tick.
        if action in ("move", "attack", "target") and dest_pt is not None:
            for utag in live_selected:
                pos_state[utag] = [tick, cur_pos[utag][0], cur_pos[utag][1], dest_pt]
        elif action == "hold":
            for utag in live_selected:
                pos_state[utag] = [tick, cur_pos[utag][0], cur_pos[utag][1], None]

    # Strict SUnitPositionsEvent contact count diagnostic (exact micro_imitation.contacts).
    strict_game = {
        "sha": sha,
        "sides": [[1, matchups[1], "drill", elapsed], [2, matchups[2], "drill", elapsed]],
        "units": data["units"],
        "positions": data["positions"],
        "orders": [o for o in orders if start_loop <= o[0] <= end_loop],
        "build": build,
    }
    strict_counts = Counter(r[4] for r in strict_contacts(strict_game, kinds))

    # Price tracker-verified losses between start_loop and end_loop.
    p1_tracker_lost = 0.0
    p2_tracker_lost = 0.0
    for rec in units.values():
        died = rec[5]
        if died is not None and start_loop < died <= end_loop:
            val = unit_cost(unit_form(rec, died))
            if rec[0] == 1:
                p1_tracker_lost += val
            elif rec[0] == 2:
                p2_tracker_lost += val

    proxy_p1 = _extract_proxy_telemetry(folder, row)
    compat = row.get("base75689_compat") or {}
    policy_meta = {
        k: row.get(k, report.get(k))
        for k in (
            "p1_combat_policy",
            "p2_combat_policy",
            "p1_pro_weights_sha256",
            "p2_pro_weights_sha256",
            "p1_temperature",
            "p2_temperature",
        )
        if row.get(k, report.get(k)) is not None
    }
    active_loops = max(1, end_loop - start_loop)
    active_minutes = active_loops / 1344.0

    # Assemble per-front engagement summary.
    front_summaries = []
    for fr in fronts:
        fname = fr["name"]
        p1_start_n = len(fr["p1_tags"])
        p2_start_n = len(fr["p2_tags"])
        front_summaries.append(
            {
                "front": fname,
                "p1_local_orders": front_local_orders[fname, 1],
                "p2_local_orders": front_local_orders[fname, 2],
                "p1_engaged": front_local_orders[fname, 1] > 0,
                "p2_engaged": front_local_orders[fname, 2] > 0,
                "p1_first_local_order_loop": front_first_order.get((fname, 1)),
                "p2_first_local_order_loop": front_first_order.get((fname, 2)),
                "p1_first_weapon_reset_loop": fr["ours_first_reset"],
                "p1_starting_units": p1_start_n,
                "p2_starting_units": p2_start_n,
                "p1_leaked_units": len(front_leaked_units[fname, 1]),
                "p2_leaked_units": len(front_leaked_units[fname, 2]),
            }
        )

    is_noncombat = bool(
        row.get("scoring_mode") in ("survival", "support-survival")
        or row.get("category") in ("support-survival", "noncombat")
    )
    interrupted = (
        row.get("end_reason") in INTERRUPTED_ENDS
        or row.get("win_type") in ("error", "invalid_setup")
    )
    two_base_ok = row.get("two_base_valid", True) and not row.get("two_base_errors")
    clean_setup = (not interrupted) and (broodlings_at_release == 0) and bool(two_base_ok)
    p1_all_fronts = bool(front_summaries) and all(f["p1_engaged"] for f in front_summaries)
    p2_all_fronts = bool(front_summaries) and all(f["p2_engaged"] for f in front_summaries)

    # Defender roster label (for stratified Pillar C reporting).
    roster_counts = row.get("p1_start_types")
    if not roster_counts:
        roster_counts = Counter(u["type"] for u in snap_start.get("p1", []))
    guards = sorted(
        k
        for k, cnt in (roster_counts or {}).items()
        if isinstance(cnt, int) and cnt > 0 and is_guard({"side": "p1", "type": k})
    )
    defender_roster = " + ".join(guards) if guards else "no guards"

    apm_by_side = {}
    for side in (1, 2):
        ev_c = active_events[side]
        cmd_n = ev_c["command"] + ev_c["target_update"]
        apm_by_side[side] = {
            "replay_apm": float(meta_players.get(side, {}).get("APM", 0.0)),
            "active_orders_per_min": round(cmd_n / active_minutes, 2),
            "active_camera_per_min": round(ev_c["camera"] / active_minutes, 2),
            "peak_orders_5s": peak_window(active_cmd_ticks[side], 112),
            "peak_orders_60s": peak_window(active_cmd_ticks[side], 1344),
        }

    # Economy / worker metrics if present.
    has_workers = (
        row.get("workers_lost") is not None
        or bool(row.get("two_base"))
        or row.get("scoring_mode") == "mineral-defense"
    )
    econ = None
    if has_workers:
        tb = row.get("two_base") or {}
        uptimes = [
            tb[s]["mining_uptime_pct"]
            for s in ("main", "natural")
            if s in tb and tb[s].get("mining_uptime_pct") is not None
        ]
        if not uptimes and row.get("mining_uptime_pct") is not None:
            uptimes = [row["mining_uptime_pct"]]
        halls = Counter()
        for s in ("main", "natural"):
            if s in tb and tb[s].get("hall"):
                state = (tb[s]["hall"] or [{}])[-1].get("state")
                halls[
                    "survived"
                    if state in ("grounded", "flying")
                    else "destroyed"
                    if state == "destroyed"
                    else "unknown"
                ] += 1
        econ = {
            "workers_lost": int(row.get("workers_lost") or 0),
            "minerals_gathered": float(row.get("minerals_gathered") or 0.0),
            "econ_pass": row.get("win_type") == "econ_pass",
            "mean_mining_uptime_pct": round(mean(uptimes), 2) if uptimes else None,
            "hall_outcomes": dict(halls),
        }

    return {
        "case": row["id"],
        "folder": str(folder),
        "replay_sha256": sha,
        "build": build,
        "origins": case_origins(folder, row),
        "matchup_p1": matchups[1],
        "matchup_p2": matchups[2],
        "p1_bot": row.get("p1_bot") or names.get(1, "p1"),
        "p2_bot": row.get("p2_bot") or names.get(2, "p2"),
        "start_loop": start_loop,
        "end_loop": end_loop,
        "active_loops": active_loops,
        "noncombat": is_noncombat,
        "clean_setup": clean_setup,
        "interrupted": interrupted,
        "broodlings_at_release": broodlings_at_release,
        "p1_all_fronts_engaged": p1_all_fronts,
        "p2_all_fronts_engaged": p2_all_fronts,
        "both_sides_engaged": clean_setup and p1_all_fronts and p2_all_fronts,
        "fronts": front_summaries,
        "strict_contact_counts": {"p1": strict_counts[1], "p2": strict_counts[2]},
        "contact_rows": {1: contact_rows[1], 2: contact_rows[2]},
        "combat_orders": {1: combat_order_counts[1], 2: combat_order_counts[2]},
        "ability_counts": {1: dict(ability_counts[1]), 2: dict(ability_counts[2])},
        "thrash_events": {1: thrash_events[1], 2: thrash_events[2]},
        "disengage_ratios": {1: disengage_ratios[1], 2: disengage_ratios[2]},
        "apm": apm_by_side,
        "proxy_p1": proxy_p1,
        "base75689_compat": compat or None,
        "policy_meta": policy_meta or None,
        "combat_outcome": {
            "winner": row.get("winner"),
            "win_type": row.get("win_type"),
            "end_reason": row.get("end_reason"),
            "defender_roster": defender_roster,
            "arena_p1_lost": float(row.get("p1_lost_val") or 0.0),
            "arena_p2_lost": float(row.get("p2_lost_val") or 0.0),
            "arena_net_trade": float(row.get("p2_lost_val") or 0.0)
            - float(row.get("p1_lost_val") or 0.0),
            "tracker_p1_lost": round(p1_tracker_lost, 1),
            "tracker_p2_lost": round(p2_tracker_lost, 1),
            "tracker_net_trade": round(p2_tracker_lost - p1_tracker_lost, 1),
            "econ": econ,
        },
    }


def _aggregate_side_fidelity(
    cases: list[dict],
    side_ids: tuple[int, ...],
    pro_cells: dict[tuple, CellSupport],
    pro_shas: set[str],
) -> dict:
    """Aggregate Pillar B pro-realism metrics for P1, P2, or Combined."""
    rows = []
    total_orders = 0
    total_loops = 0
    abilities = Counter()
    thrash = 0
    case_thrash_rates: list[float] = []
    disengage: list[float] = []
    apms, opms, cpms, p5s, p60s = [], [], [], [], []
    proxy_reload_n = 0
    proxy_kited_n = 0
    proxy_accepted = 0
    proxy_rejected = 0
    proxy_cases = 0

    for c in cases:
        if (c.get("base75689_compat") or {}).get("quarantine_pro_imitation"):
            continue
        for s in side_ids:
            rows.extend(c["contact_rows"][s])
            total_orders += c["combat_orders"][s]
            total_loops += c["active_loops"]
            abilities.update(c["ability_counts"][s])
            thrash += c["thrash_events"][s]
            case_thrash_rates.append(100.0 * c["thrash_events"][s] / max(1, c["active_loops"]))
            disengage.extend(c["disengage_ratios"][s])
            apm = c["apm"][s]
            apms.append(apm["replay_apm"])
            opms.append(apm["active_orders_per_min"])
            cpms.append(apm["active_camera_per_min"])
            p5s.append(apm["peak_orders_5s"])
            p60s.append(apm["peak_orders_60s"])
            prox = c.get("proxy_p1")
            if prox:
                rc = prox.get("p1_receipts") if s == 1 else prox.get("p2_receipts")
                if rc is not None:
                    proxy_accepted += rc["accepted"]
                    proxy_rejected += rc["rejected"]
                    proxy_cases += 1
                if s == 1:
                    proxy_reload_n += prox["reload_intervals"]
                    proxy_kited_n += prox["kited_intervals"]

    bot_cells, bot_shas = collect_cells(rows)
    overlap = bot_shas & pro_shas
    if overlap:
        raise ValueError(f"Leakage error: bot and pro cohorts share replay SHAs: {sorted(overlap)[:3]}")

    all_keys = sorted(bot_cells.keys())
    by_race: dict[str, list[tuple]] = defaultdict(list)
    by_matchup: dict[str, list[tuple]] = defaultdict(list)
    for k in all_keys:
        by_race[k[0][0]].append(k)
        by_matchup[k[0]].append(k)

    overall = compare_against_pro(all_keys, pro_cells, bot_cells)
    races = {
        r: compare_against_pro(by_race[r], pro_cells, bot_cells) | {"name": RACE_NAMES[r]}
        for r in ("T", "P", "Z")
    }
    matchups = {
        mu: compare_against_pro(keys, pro_cells, bot_cells)
        for mu, keys in sorted(by_matchup.items())
    }

    abil_total = sum(abilities.values())
    return {
        "overall": overall,
        "by_race": races,
        "by_matchup": matchups,
        "ability_casting": {
            "combat_orders": total_orders,
            "ability_orders": abil_total,
            "ability_cast_rate": round(abil_total / total_orders, 4) if total_orders else None,
            "by_ability": dict(abilities.most_common(20)),
        },
        "command_thrash": {
            "thrash_events": thrash,
            "thrash_per_100_loops": round(100.0 * thrash / total_loops, 3) if total_loops else None,
            "median_case_thrash_per_100_loops": (
                round(median(case_thrash_rates), 3) if case_thrash_rates else None
            ),
            "thrash_pct_of_orders": round(100.0 * thrash / total_orders, 2) if total_orders else None,
        },
        "retreat_disengage": {
            "sustained_disengages": len(disengage),
            "median_friendly_value_ratio": round(median(disengage), 3) if disengage else None,
            "mean_friendly_value_ratio": round(mean(disengage), 3) if disengage else None,
        },
        "proxy_reload_kiting": (
            {
                "reload_intervals": proxy_reload_n,
                "kited_intervals": proxy_kited_n,
                "reload_step_rate": round(proxy_kited_n / proxy_reload_n, 4),
            }
            if proxy_reload_n > 0
            else None
        ),
        "proxy_receipts": (
            {
                "cases": proxy_cases,
                "accepted": proxy_accepted,
                "rejected": proxy_rejected,
            }
            if proxy_cases > 0
            else None
        ),
        "apm_realism": {
            "median_replay_apm": round(median(apms), 1) if apms else None,
            "mean_replay_apm": round(mean(apms), 1) if apms else None,
            "median_active_orders_per_min": round(median(opms), 1) if opms else None,
            "mean_active_orders_per_min": round(mean(opms), 1) if opms else None,
            "median_active_camera_per_min": round(median(cpms), 1) if cpms else None,
            "max_peak_orders_5s": max(p5s) if p5s else None,
            "max_peak_orders_60s": max(p60s) if p60s else None,
        },
    }


def _aggregate_engagement(cases: list[dict]) -> dict:
    """Aggregate Pillar A engagement validity metrics across all cases."""
    combat = [c for c in cases if not c["noncombat"]]
    noncombat = [c for c in cases if c["noncombat"]]
    n = len(combat)

    all_fronts = [f for c in combat for f in c["fronts"]]
    nf = len(all_fronts)
    p1_first = [f["p1_first_local_order_loop"] for f in all_fronts if f["p1_first_local_order_loop"] is not None]
    p2_first = [f["p2_first_local_order_loop"] for f in all_fronts if f["p2_first_local_order_loop"] is not None]
    p1_resets = []
    for c in combat:
        for f in c["fronts"]:
            if f["p1_first_weapon_reset_loop"] is not None:
                p1_resets.append(f["p1_first_weapon_reset_loop"])
        if c.get("proxy_p1") and c["proxy_p1"]["first_weapon_reset_loop"] is not None:
            p1_resets.append(c["proxy_p1"]["first_weapon_reset_loop"])

    p1_start_units = sum(f["p1_starting_units"] for f in all_fronts)
    p2_start_units = sum(f["p2_starting_units"] for f in all_fronts)
    p1_leaked = sum(f["p1_leaked_units"] for f in all_fronts)
    p2_leaked = sum(f["p2_leaked_units"] for f in all_fronts)

    return {
        "cases_total": len(cases),
        "cases_combat": n,
        "cases_noncombat": len(noncombat),
        "cases_clean_setup": sum(c["clean_setup"] for c in combat),
        "cases_interrupted": sum(c["interrupted"] for c in combat),
        "broodling_violations": sum(c["broodlings_at_release"] > 0 for c in combat),
        "cases_both_sides_engaged": sum(c["both_sides_engaged"] for c in combat),
        "both_sides_engaged_rate": (
            round(sum(c["both_sides_engaged"] for c in combat) / n, 4) if n else None
        ),
        "p1_all_fronts_engaged_rate": (
            round(sum(c["p1_all_fronts_engaged"] for c in combat) / n, 4) if n else None
        ),
        "p2_all_fronts_engaged_rate": (
            round(sum(c["p2_all_fronts_engaged"] for c in combat) / n, 4) if n else None
        ),
        "fronts_total": nf,
        "p1_front_engagement_rate": (
            round(sum(f["p1_engaged"] for f in all_fronts) / nf, 4) if nf else None
        ),
        "p2_front_engagement_rate": (
            round(sum(f["p2_engaged"] for f in all_fronts) / nf, 4) if nf else None
        ),
        "p1_median_first_local_order_loop": round(median(p1_first), 1) if p1_first else None,
        "p2_median_first_local_order_loop": round(median(p2_first), 1) if p2_first else None,
        "p1_median_first_weapon_reset_loop": round(median(p1_resets), 1) if p1_resets else None,
        "p1_distant_route_leakage_rate": (
            round(p1_leaked / p1_start_units, 4) if p1_start_units else None
        ),
        "p2_distant_route_leakage_rate": (
            round(p2_leaked / p2_start_units, 4) if p2_start_units else None
        ),
        "p1_leaked_units": p1_leaked,
        "p2_leaked_units": p2_leaked,
    }


def _aggregate_combat_quality(cases: list[dict]) -> dict:
    """Aggregate Pillar C army trades, worker survival, and roster breakdown."""
    combat = [c for c in cases if not c["noncombat"]]
    winners = Counter(c["combat_outcome"]["winner"] or "unknown" for c in combat)
    by_race: dict[str, list[dict]] = defaultdict(list)
    by_roster: dict[str, list[dict]] = defaultdict(list)
    for c in combat:
        by_race[c["matchup_p1"][0]].append(c)
        by_roster[c["combat_outcome"]["defender_roster"]].append(c)

    def summarize_group(group: list[dict]) -> dict:
        arena_trades = [c["combat_outcome"]["arena_net_trade"] for c in group]
        tracker_trades = [c["combat_outcome"]["tracker_net_trade"] for c in group]
        econs = [c["combat_outcome"]["econ"] for c in group if c["combat_outcome"]["econ"]]
        uptimes = [
            e["mean_mining_uptime_pct"]
            for e in econs
            if e["mean_mining_uptime_pct"] is not None
        ]
        halls = Counter()
        for e in econs:
            halls.update(e["hall_outcomes"])
        return {
            "cases": len(group),
            "winners": dict(Counter(c["combat_outcome"]["winner"] or "unknown" for c in group)),
            "arena_net_trade_total": round(sum(arena_trades), 1),
            "arena_net_trade_mean": round(mean(arena_trades), 1) if arena_trades else None,
            "tracker_net_trade_total": round(sum(tracker_trades), 1),
            "tracker_net_trade_mean": round(mean(tracker_trades), 1) if tracker_trades else None,
            "economy": (
                {
                    "cases": len(econs),
                    "econ_passes": sum(e["econ_pass"] for e in econs),
                    "workers_lost_total": sum(e["workers_lost"] for e in econs),
                    "minerals_gathered_total": round(sum(e["minerals_gathered"] for e in econs), 1),
                    "mean_mining_uptime_pct": round(mean(uptimes), 2) if uptimes else None,
                    "hall_outcomes": dict(halls),
                }
                if econs
                else None
            ),
        }

    return {
        "overall": summarize_group(combat),
        "winners": dict(winners),
        "by_race": {r: summarize_group(by_race[r]) for r in ("T", "P", "Z") if by_race[r]},
        "by_defender_roster": {
            label: summarize_group(group) for label, group in sorted(by_roster.items())
        },
    }


def is_thrash_reversal(prev_dir: str, label: str, dt: int) -> bool:
    """Return True when a unit rapidly reverses between forward/attack and back within THRASH_WINDOW."""
    if dt > THRASH_WINDOW or dt < 0:
        return False
    return (prev_dir in ("target", "attack", "close") and label == "back") or (
        prev_dir == "back" and label in ("target", "attack", "close")
    )


def _audit_leakage(cases: list[dict], splits_path: Path | None, pro_fold: str) -> dict:
    """Verify split hygiene and flag any test/RESERVED origin exposure."""
    splits = json.loads(splits_path.read_bytes()) if splits_path and splits_path.is_file() else {}
    reserved = (
        {
            s["origin_match_id"]
            for s in json.loads(RESERVED_CATALOG.read_bytes()).get("scenarios", [])
            if s.get("origin_match_id")
        }
        if RESERVED_CATALOG.is_file()
        else set()
    )
    origin_folds = Counter()
    reserved_hits: set[str] = set()
    all_origins: set[str] = set()
    for c in cases:
        for origin in c["origins"]:
            all_origins.add(origin)
            origin_folds[splits.get(origin, "non_pro_or_unknown")] += 1
            if origin in reserved:
                reserved_hits.add(origin)
    compat_counts = Counter(
        (c.get("base75689_compat") or {}).get("tier")
        or (c.get("base75689_compat") or {}).get("status", "untagged")
        for c in cases
    )
    quarantined = sum(
        1 for c in cases if (c.get("base75689_compat") or {}).get("quarantine_pro_imitation")
    )
    return {
        "pro_fold": pro_fold,
        "splits_manifest": str(splits_path) if splits_path else None,
        "unique_drill_origins": len(all_origins),
        "drill_origin_folds": dict(origin_folds),
        "reserved_catalog_origin_hits": sorted(reserved_hits),
        "base75689_compat_counts": dict(compat_counts),
        "quarantined_from_pro_fidelity": quarantined,
        "test_fold_warning": (
            "BLIND_2026_TEST_FOLD_USED_FOR_EVALUATION" if pro_fold == "test" else None
        ),
    }


async def _run_determinism_check(
    cases: list[dict],
    control_arena: Path,
    alternate_arena: Path | None,
) -> dict:
    """Run duel_replay.py self-reproduction (and optional alternate diff) on captured cases."""
    from duel_replay import replay
    from micro_duels import entrypoint, load_roster

    ctrl_roster = load_roster(control_arena)
    alt_roster = load_roster(alternate_arena) if alternate_arena else None
    checked = 0
    passed = 0
    changed_alt = 0
    errors = []
    for c in cases:
        folder = Path(c["folder"])
        try:
            captures = list(capture_games(folder))
            if not captures:
                continue
            _, _, _, frames = captures[0]
            if not (frames / "exchanges.json").is_file():
                continue
            bot_name = c["p1_bot"]
            if bot_name not in ctrl_roster:
                continue
            pkgs = [entrypoint(control_arena, ctrl_roster[bot_name])]
            if alt_roster is not None and bot_name in alt_roster:
                pkgs.append(entrypoint(alternate_arena, alt_roster[bot_name]))
            checked += 1
            rep = await replay(folder, pkgs)
            passed += 1
            if len(rep["runs"]) > 1 and rep["runs"][1]["first_difference"] is not None:
                changed_alt += 1
        except (KeyError, OSError, RuntimeError, TypeError, ValueError) as exc:
            errors.append({"case": c["case"], "error": str(exc)})
    return {
        "control_arena": str(control_arena),
        "alternate_arena": str(alternate_arena) if alternate_arena else None,
        "cases_checked": checked,
        "byte_exact_passed": passed,
        "alternate_first_diff_cases": changed_alt if alternate_arena else None,
        "errors": errors,
    }


def evaluate_run(
    run_dirs: list[Path],
    pro_cells: dict[tuple, CellSupport],
    pro_shas: set[str],
    pro_fold: str,
    *,
    splits_path: Path | None = DEFAULT_SPLITS,
    workers: int = 4,
    control_arena: Path | None = None,
    alternate_arena: Path | None = None,
    label: str | None = None,
) -> dict:
    """Score one run (or list of run directories) across Pillars A, B, and C."""
    discovered = discover_cases(run_dirs)
    if not discovered:
        raise ValueError(f"No drill cases with replays found under {run_dirs}")
    speeds = load_speeds_from_data_pb(run_dirs)
    tasks = [(folder, report, row, rp, speeds) for folder, report, row, rp in discovered]

    if workers > 1 and len(tasks) > 1:
        with ProcessPoolExecutor(max_workers=min(workers, len(tasks))) as pool:
            cases = list(pool.map(analyze_case, tasks))
    else:
        cases = [analyze_case(t) for t in tasks]

    determinism = (
        asyncio.run(_run_determinism_check(cases, control_arena, alternate_arena))
        if control_arena is not None
        else None
    )

    # Strip raw per-order contact rows from the JSON summary to keep output compact.
    case_summaries = [
        {
            k: v
            for k, v in c.items()
            if k not in ("contact_rows", "disengage_ratios")
        }
        | {
            "causal_contact_counts": {
                "p1": len(c["contact_rows"][1]),
                "p2": len(c["contact_rows"][2]),
            }
        }
        for c in cases
    ]

    return {
        "label": label or "+".join(p.name for p in run_dirs),
        "run_dirs": [str(p.resolve()) for p in run_dirs],
        "leakage_audit": _audit_leakage(cases, splits_path, pro_fold),
        "pillar_a_engagement": _aggregate_engagement(cases),
        "pillar_b_pro_fidelity": {
            "p1": _aggregate_side_fidelity(cases, (1,), pro_cells, pro_shas),
            "p2": _aggregate_side_fidelity(cases, (2,), pro_cells, pro_shas),
            "combined": _aggregate_side_fidelity(cases, (1, 2), pro_cells, pro_shas),
        },
        "pillar_c_combat_quality": _aggregate_combat_quality(cases)
        | {"determinism": determinism},
        "cases": case_summaries,
    }


def _delta(after: float | None, before: float | None, digits: int = 4) -> float | None:
    if after is None or before is None:
        return None
    return round(after - before, digits)


def compare_reports(base: dict, cand: dict) -> dict:
    """Build side-by-side Before vs After comparison for BOTH P1 and P2."""
    base_cases = {c["case"]: c for c in base["cases"]}
    cand_cases = {c["case"]: c for c in cand["cases"]}
    common = sorted(base_cases.keys() & cand_cases.keys())

    sides = {}
    for side in ("p1", "p2", "combined"):
        b_s = base["pillar_b_pro_fidelity"][side]
        c_s = cand["pillar_b_pro_fidelity"][side]
        b_ov = b_s["overall"]
        c_ov = c_s["overall"]
        sides[side] = {
            "js_divergence_bits": {
                "baseline": b_ov["js_divergence_bits"],
                "candidate": c_ov["js_divergence_bits"],
                "delta": _delta(c_ov["js_divergence_bits"], b_ov["js_divergence_bits"]),
            },
            "total_variation": {
                "baseline": b_ov["total_variation"],
                "candidate": c_ov["total_variation"],
                "delta": _delta(c_ov["total_variation"], b_ov["total_variation"]),
            },
            "kl_bot_to_pro_nats": {
                "baseline": b_ov["kl_bot_to_pro_nats"],
                "candidate": c_ov["kl_bot_to_pro_nats"],
                "delta": _delta(c_ov["kl_bot_to_pro_nats"], b_ov["kl_bot_to_pro_nats"]),
            },
            "direct_to_attack_ratio": {
                "baseline": b_ov["direct_to_attack_ratio"]["bot_matched"],
                "candidate": c_ov["direct_to_attack_ratio"]["bot_matched"],
                "pro_reference": c_ov["direct_to_attack_ratio"]["pro_reweighted"],
                "delta": _delta(
                    c_ov["direct_to_attack_ratio"]["bot_matched"],
                    b_ov["direct_to_attack_ratio"]["bot_matched"],
                ),
            },
            "kiting_share_0_to_8": {
                "baseline": b_ov["kiting_share_0_to_8"]["bot_matched"],
                "candidate": c_ov["kiting_share_0_to_8"]["bot_matched"],
                "pro_reference": c_ov["kiting_share_0_to_8"]["pro_reweighted"],
                "delta": _delta(
                    c_ov["kiting_share_0_to_8"]["bot_matched"],
                    b_ov["kiting_share_0_to_8"]["bot_matched"],
                ),
            },
            "ability_cast_rate": {
                "baseline": b_s["ability_casting"]["ability_cast_rate"],
                "candidate": c_s["ability_casting"]["ability_cast_rate"],
                "delta": _delta(
                    c_s["ability_casting"]["ability_cast_rate"],
                    b_s["ability_casting"]["ability_cast_rate"],
                ),
            },
            "thrash_per_100_loops": {
                "baseline": b_s["command_thrash"]["thrash_per_100_loops"],
                "candidate": c_s["command_thrash"]["thrash_per_100_loops"],
                "delta": _delta(
                    c_s["command_thrash"]["thrash_per_100_loops"],
                    b_s["command_thrash"]["thrash_per_100_loops"],
                    digits=3,
                ),
            },
            "median_replay_apm": {
                "baseline": b_s["apm_realism"]["median_replay_apm"],
                "candidate": c_s["apm_realism"]["median_replay_apm"],
                "delta": _delta(
                    c_s["apm_realism"]["median_replay_apm"],
                    b_s["apm_realism"]["median_replay_apm"],
                    digits=1,
                ),
            },
            "by_race_js_bits": {
                r: {
                    "baseline": b_s["by_race"][r]["js_divergence_bits"],
                    "candidate": c_s["by_race"][r]["js_divergence_bits"],
                    "delta": _delta(
                        c_s["by_race"][r]["js_divergence_bits"],
                        b_s["by_race"][r]["js_divergence_bits"],
                    ),
                }
                for r in ("T", "P", "Z")
            },
        }

    b_eng = base["pillar_a_engagement"]
    c_eng = cand["pillar_a_engagement"]
    b_cbt = base["pillar_c_combat_quality"]["overall"]
    c_cbt = cand["pillar_c_combat_quality"]["overall"]
    return {
        "baseline_label": base["label"],
        "candidate_label": cand["label"],
        "pro_fold": cand["leakage_audit"]["pro_fold"],
        "common_cases": len(common),
        "baseline_only_cases": sorted(base_cases.keys() - cand_cases.keys()),
        "candidate_only_cases": sorted(cand_cases.keys() - base_cases.keys()),
        "engagement": {
            "both_sides_engaged_rate": {
                "baseline": b_eng["both_sides_engaged_rate"],
                "candidate": c_eng["both_sides_engaged_rate"],
                "delta": _delta(
                    c_eng["both_sides_engaged_rate"], b_eng["both_sides_engaged_rate"]
                ),
            },
            "p1_front_engagement_rate": {
                "baseline": b_eng["p1_front_engagement_rate"],
                "candidate": c_eng["p1_front_engagement_rate"],
                "delta": _delta(
                    c_eng["p1_front_engagement_rate"], b_eng["p1_front_engagement_rate"]
                ),
            },
            "p2_front_engagement_rate": {
                "baseline": b_eng["p2_front_engagement_rate"],
                "candidate": c_eng["p2_front_engagement_rate"],
                "delta": _delta(
                    c_eng["p2_front_engagement_rate"], b_eng["p2_front_engagement_rate"]
                ),
            },
        },
        "pro_fidelity": sides,
        "combat_quality": {
            "arena_net_trade_total": {
                "baseline": b_cbt["arena_net_trade_total"],
                "candidate": c_cbt["arena_net_trade_total"],
                "delta": _delta(
                    c_cbt["arena_net_trade_total"], b_cbt["arena_net_trade_total"], digits=1
                ),
            },
            "tracker_net_trade_total": {
                "baseline": b_cbt["tracker_net_trade_total"],
                "candidate": c_cbt["tracker_net_trade_total"],
                "delta": _delta(
                    c_cbt["tracker_net_trade_total"],
                    b_cbt["tracker_net_trade_total"],
                    digits=1,
                ),
            },
            "baseline_winners": b_cbt["winners"],
            "candidate_winners": c_cbt["winners"],
        },
        "baseline": base,
        "candidate": cand,
    }


def _fmt_pct(val: float | None) -> str:
    return "n/a" if val is None else f"{100.0 * val:.1f}%"


def _fmt_num(val: float | None, digits: int = 3) -> str:
    return "n/a" if val is None else f"{val:.{digits}f}"


def _fmt_delta(val: float | None, digits: int = 3, pct: bool = False) -> str:
    if val is None:
        return "n/a"
    if pct:
        return f"{100.0 * val:+.1f}pp"
    return f"{val:+.{digits}f}"


def _fmt_shares(shares: dict[str, float] | None) -> str:
    if not shares:
        return "n/a"
    return " / ".join(f"{100.0 * shares[a]:.1f}%" for a in ACTIONS)


def render_single_markdown(report: dict) -> str:
    """Format a single-run Pro-Realism Scorecard in clean ASCII Markdown."""
    eng = report["pillar_a_engagement"]
    leak = report["leakage_audit"]
    cbt = report["pillar_c_combat_quality"]
    lines = [
        f"# Pro-Realism Scorecard: {report['label']}",
        "",
        f"- Pro reference fold: **{leak['pro_fold']}** (unique drill origins: {leak['unique_drill_origins']}, folds: `{leak['drill_origin_folds']}`)",
        f"- Reserved catalog origin hits: {len(leak['reserved_catalog_origin_hits'])}",
        "",
        "## Pillar A: Engagement Validity (Both Sides, All Required Fronts)",
        "",
        "| Metric | Value |",
        "| --- | ---: |",
        f"| Combat drills (noncombat) | {eng['cases_combat']} ({eng['cases_noncombat']}) |",
        f"| Clean setups (Broodling violations) | {eng['cases_clean_setup']} ({eng['broodling_violations']}) |",
        f"| Both sides engaged on every front | {eng['cases_both_sides_engaged']}/{eng['cases_combat']} ({_fmt_pct(eng['both_sides_engaged_rate'])}) |",
        f"| P1 front engagement rate | {_fmt_pct(eng['p1_front_engagement_rate'])} ({eng['fronts_total']} fronts) |",
        f"| P2 front engagement rate | {_fmt_pct(eng['p2_front_engagement_rate'])} ({eng['fronts_total']} fronts) |",
        f"| Median first local order loop (P1 / P2) | {eng['p1_median_first_local_order_loop']} / {eng['p2_median_first_local_order_loop']} |",
        f"| P1 median first weapon reset loop | {eng['p1_median_first_weapon_reset_loop']} |",
        f"| Distant route leakage rate (P1 / P2) | {_fmt_pct(eng['p1_distant_route_leakage_rate'])} / {_fmt_pct(eng['p2_distant_route_leakage_rate'])} |",
        "",
        "## Pillar B: Pro Behavioral Fidelity (P1 & P2 vs Held-Out Pros)",
        "",
        "Lower JSD (bits), TV, and KL(bot||pro) mean play closer to held-out pros.",
        "",
        "| Side | Matched votes (cov) | JSD (bits) | TV | KL(bot||pro) | Direct/Atk (bot / pro) | Kite 0-8t (bot / pro) | Ability % | Thrash/100L | Med APM |",
        "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    for side_key, label in (("p1", "P1"), ("p2", "P2"), ("combined", "Both")):
        s = report["pillar_b_pro_fidelity"][side_key]
        ov = s["overall"]
        lines.append(
            f"| {label} | {ov['matched_bot']['votes']:.1f} ({_fmt_pct(ov['vote_coverage'])}) | "
            f"{_fmt_num(ov['js_divergence_bits'], 4)} | {_fmt_num(ov['total_variation'], 4)} | "
            f"{_fmt_num(ov['kl_bot_to_pro_nats'], 3)} | "
            f"{_fmt_pct(ov['direct_to_attack_ratio']['bot_matched'])} / {_fmt_pct(ov['direct_to_attack_ratio']['pro_reweighted'])} | "
            f"{_fmt_pct(ov['kiting_share_0_to_8']['bot_matched'])} / {_fmt_pct(ov['kiting_share_0_to_8']['pro_reweighted'])} | "
            f"{_fmt_pct(s['ability_casting']['ability_cast_rate'])} | "
            f"{_fmt_num(s['command_thrash']['thrash_per_100_loops'], 2)} | "
            f"{_fmt_num(s['apm_realism']['median_replay_apm'], 1)} |"
        )

    lines.extend(
        [
            "",
            "### Action-Family Mix by Side and Race (target / attack / close / back / side / hold / blink)",
            "",
            "| Side | Race | Cov | JSD (bits) | TV | Bot Matched Mix | Reweighted Pro Mix |",
            "| --- | --- | ---: | ---: | ---: | --- | --- |",
        ]
    )
    for side_key, label in (("p1", "P1"), ("p2", "P2")):
        races = report["pillar_b_pro_fidelity"][side_key]["by_race"]
        for r in ("T", "P", "Z"):
            rv = races[r]
            lines.append(
                f"| {label} | {rv['name']} | {_fmt_pct(rv['vote_coverage'])} | "
                f"{_fmt_num(rv['js_divergence_bits'], 4)} | {_fmt_num(rv['total_variation'], 4)} | "
                f"{_fmt_shares(rv['bot_shares_matched'])} | {_fmt_shares(rv['pro_shares_reweighted'])} |"
            )

    ov_c = cbt["overall"]
    lines.extend(
        [
            "",
            "## Pillar C: Combat Quality & Economy",
            "",
            f"- Winners: `{ov_c['winners']}`",
            f"- Arena net trade (P2 lost - P1 lost): total **{ov_c['arena_net_trade_total']:+.1f}**, mean **{_fmt_num(ov_c['arena_net_trade_mean'], 1)}**",
            f"- Tracker-verified net trade: total **{ov_c['tracker_net_trade_total']:+.1f}**, mean **{_fmt_num(ov_c['tracker_net_trade_mean'], 1)}**",
        ]
    )
    if ov_c["economy"]:
        ec = ov_c["economy"]
        lines.append(
            f"- Economy ({ec['cases']} drills): passes {ec['econ_passes']}/{ec['cases']}, "
            f"workers lost {ec['workers_lost_total']}, minerals {ec['minerals_gathered_total']:.0f}, "
            f"mean uptime {_fmt_num(ec['mean_mining_uptime_pct'], 1)}%"
            + (f", halls `{ec['hall_outcomes']}`" if ec["hall_outcomes"] else "")
        )
    if cbt["determinism"]:
        det = cbt["determinism"]
        lines.append(
            f"- Determinism (`duel_replay.py`): {det['byte_exact_passed']}/{det['cases_checked']} byte-exact"
            + (
                f", alternate diffs: {det['alternate_first_diff_cases']}"
                if det["alternate_first_diff_cases"] is not None
                else ""
            )
        )
    lines.append("")
    return "\n".join(lines)


def render_compare_markdown(comp: dict) -> str:
    """Format a Before vs After side-by-side comparison table for BOTH P1 and P2."""
    lines = [
        f"# Pro-Realism Comparison: {comp['baseline_label']} vs {comp['candidate_label']}",
        "",
        f"- Pro reference fold: **{comp['pro_fold']}** | Common scenarios: **{comp['common_cases']}**",
        "",
        "## Engagement Validity (Before vs After)",
        "",
        "| Metric | Baseline | Candidate | Delta |",
        "| --- | ---: | ---: | ---: |",
    ]
    for key, label in (
        ("both_sides_engaged_rate", "Both sides engaged (all fronts)"),
        ("p1_front_engagement_rate", "P1 front engagement rate"),
        ("p2_front_engagement_rate", "P2 front engagement rate"),
    ):
        row = comp["engagement"][key]
        lines.append(
            f"| {label} | {_fmt_pct(row['baseline'])} | {_fmt_pct(row['candidate'])} | "
            f"{_fmt_delta(row['delta'], pct=True)} |"
        )

    lines.extend(
        [
            "",
            "## Pro Behavioral Fidelity (BOTH Sides vs Held-Out Pros)",
            "",
            "Negative delta on JSD/TV/KL/Thrash = closer to pros. Positive delta on Kiting 0-8t and Ability % (when under-used) = closer to pros.",
            "",
            "| Side | Metric | Baseline | Candidate | Delta | Pro Ref |",
            "| --- | --- | ---: | ---: | ---: | ---: |",
        ]
    )
    for side, slabel in (("p1", "P1"), ("p2", "P2"), ("combined", "Both")):
        s = comp["pro_fidelity"][side]
        lines.extend(
            [
                (
                    f"| {slabel} | JSD (bits) | {_fmt_num(s['js_divergence_bits']['baseline'], 4)} | "
                    f"{_fmt_num(s['js_divergence_bits']['candidate'], 4)} | "
                    f"{_fmt_delta(s['js_divergence_bits']['delta'], 4)} | 0.0000 |"
                ),
                (
                    f"| {slabel} | Total Variation | {_fmt_num(s['total_variation']['baseline'], 4)} | "
                    f"{_fmt_num(s['total_variation']['candidate'], 4)} | "
                    f"{_fmt_delta(s['total_variation']['delta'], 4)} | 0.0000 |"
                ),
                (
                    f"| {slabel} | KL(bot||pro) | {_fmt_num(s['kl_bot_to_pro_nats']['baseline'], 3)} | "
                    f"{_fmt_num(s['kl_bot_to_pro_nats']['candidate'], 3)} | "
                    f"{_fmt_delta(s['kl_bot_to_pro_nats']['delta'], 3)} | 0.000 |"
                ),
                (
                    f"| {slabel} | Direct/Attack ratio | {_fmt_pct(s['direct_to_attack_ratio']['baseline'])} | "
                    f"{_fmt_pct(s['direct_to_attack_ratio']['candidate'])} | "
                    f"{_fmt_delta(s['direct_to_attack_ratio']['delta'], pct=True)} | "
                    f"{_fmt_pct(s['direct_to_attack_ratio']['pro_reference'])} |"
                ),
                (
                    f"| {slabel} | Kiting 0-8t share | {_fmt_pct(s['kiting_share_0_to_8']['baseline'])} | "
                    f"{_fmt_pct(s['kiting_share_0_to_8']['candidate'])} | "
                    f"{_fmt_delta(s['kiting_share_0_to_8']['delta'], pct=True)} | "
                    f"{_fmt_pct(s['kiting_share_0_to_8']['pro_reference'])} |"
                ),
                (
                    f"| {slabel} | Ability cast rate | {_fmt_pct(s['ability_cast_rate']['baseline'])} | "
                    f"{_fmt_pct(s['ability_cast_rate']['candidate'])} | "
                    f"{_fmt_delta(s['ability_cast_rate']['delta'], pct=True)} | - |"
                ),
                (
                    f"| {slabel} | Thrash / 100 loops | {_fmt_num(s['thrash_per_100_loops']['baseline'], 2)} | "
                    f"{_fmt_num(s['thrash_per_100_loops']['candidate'], 2)} | "
                    f"{_fmt_delta(s['thrash_per_100_loops']['delta'], 2)} | - |"
                ),
                (
                    f"| {slabel} | Median replay APM | {_fmt_num(s['median_replay_apm']['baseline'], 1)} | "
                    f"{_fmt_num(s['median_replay_apm']['candidate'], 1)} | "
                    f"{_fmt_delta(s['median_replay_apm']['delta'], 1)} | - |"
                ),
            ]
        )

    cq = comp["combat_quality"]
    lines.extend(
        [
            "",
            "## Combat Quality (Before vs After)",
            "",
            (
                f"- Arena net trade: {cq['arena_net_trade_total']['baseline']:+.1f} -> "
                f"{cq['arena_net_trade_total']['candidate']:+.1f} "
                f"({_fmt_delta(cq['arena_net_trade_total']['delta'], 1)})"
            ),
            (
                f"- Tracker net trade: {cq['tracker_net_trade_total']['baseline']:+.1f} -> "
                f"{cq['tracker_net_trade_total']['candidate']:+.1f} "
                f"({_fmt_delta(cq['tracker_net_trade_total']['delta'], 1)})"
            ),
            f"- Winners: baseline `{cq['baseline_winners']}` vs candidate `{cq['candidate_winners']}`",
            "",
        ]
    )
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "runs",
        type=Path,
        nargs="*",
        help="One or more drill run directories (omitted when using --compare).",
    )
    parser.add_argument(
        "--compare",
        type=Path,
        nargs=2,
        metavar=("BASELINE_RUN", "CANDIDATE_RUN"),
        help="Compare two drill runs side-by-side for both P1 and P2.",
    )
    parser.add_argument("--baseline-label", type=str)
    parser.add_argument("--candidate-label", type=str)
    parser.add_argument(
        "--pro",
        type=Path,
        nargs="+",
        default=list(DEFAULT_PRO_FILES),
        help="Pro contact .gz files (default: unlock-1514 clean-old.gz + clean-modern.gz).",
    )
    parser.add_argument(
        "--pro-fold",
        choices=("validation", "test"),
        default="validation",
        help="Held-out pro fold (default: validation; use test ONLY for blind sign-off).",
    )
    parser.add_argument(
        "--allow-test-fold",
        action="store_true",
        help="Explicit acknowledgement required when evaluating against the blind 2026 test fold.",
    )
    parser.add_argument("--splits", type=Path, default=DEFAULT_SPLITS)
    parser.add_argument("--workers", type=int, default=4)
    parser.add_argument("--check-determinism", type=Path, metavar="CONTROL_ARENA")
    parser.add_argument("--alternate-arena", type=Path, metavar="ALT_ARENA")
    parser.add_argument("--out-json", type=Path)
    parser.add_argument("--out-md", type=Path)
    args = parser.parse_args(argv)

    if args.pro_fold == "test" and not args.allow_test_fold:
        parser.error("Refusing --pro-fold test without explicit --allow-test-fold flag.")
    if not args.compare and not args.runs:
        parser.error("Provide at least one run directory or --compare BASELINE CANDIDATE.")
    if args.compare and args.runs:
        parser.error("Cannot combine positional run directories with --compare.")

    pro_cells, pro_shas = load_pro_cells(args.pro, args.pro_fold)
    if args.compare:
        base_dir, cand_dir = args.compare
        base_rep = evaluate_run(
            [base_dir],
            pro_cells,
            pro_shas,
            args.pro_fold,
            splits_path=args.splits,
            workers=args.workers,
            control_arena=args.check_determinism,
            label=args.baseline_label or base_dir.name,
        )
        cand_rep = evaluate_run(
            [cand_dir],
            pro_cells,
            pro_shas,
            args.pro_fold,
            splits_path=args.splits,
            workers=args.workers,
            control_arena=args.alternate_arena or args.check_determinism,
            label=args.candidate_label or cand_dir.name,
        )
        payload = compare_reports(base_rep, cand_rep)
        md_text = render_compare_markdown(payload)
    else:
        payload = evaluate_run(
            args.runs,
            pro_cells,
            pro_shas,
            args.pro_fold,
            splits_path=args.splits,
            workers=args.workers,
            control_arena=args.check_determinism,
            alternate_arena=args.alternate_arena,
        )
        md_text = render_single_markdown(payload)

    if args.out_json:
        args.out_json.parent.mkdir(parents=True, exist_ok=True)
        args.out_json.write_text(json.dumps(payload, indent=2, allow_nan=False) + "\n")
    if args.out_md:
        args.out_md.parent.mkdir(parents=True, exist_ok=True)
        args.out_md.write_text(md_text)
    if not args.out_json and not args.out_md:
        print(md_text)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
