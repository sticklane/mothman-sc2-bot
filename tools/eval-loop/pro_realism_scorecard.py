"""Symmetric 4-Pillar Pro-Realism Scorecard for evaluating BOTH P1 and P2 in SC2 drills.

Computes four unhackable evaluation pillars plus an automated per-clip anomaly report:
  - Pillar A: Active engagement validity (balanced front centering, worker-rush support,
    rejecting pure-flee Move-only and 1-click AFK clips, plus active-fight-time fraction)
  - Pillar B: Pro behavioral fidelity vs held-out pro replays (pooled + macro per-scenario
    JSD + Per-Caster Spell Activation Table for BOTH P1 & P2 with RED gate on 0% casters)
  - Pillar C: Combat quality, worker survival, and optional deterministic replay checks
  - Pillar D: Non-combat & specialized objectives (repair-hold, support-survival,
    building-cleanup, sc2-nc-*) with active-control and pro-hygiene gates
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
from spell_timeline import WIRE_ABILITY_NAMES, ability_catalog

SITE_RADIUS = 12.0
KL_EPS = 1e-4
THRASH_WINDOW = 16
RETREAT_WINDOW = 36
MAX_DRIFT_TILES = 8.0
DEFAULT_SPEED_PER_16 = 2.8125
AFK_MIN_ACTIVE_LOOPS = 112
AFK_MAX_ORDERS = 2
LOW_ACTIVE_FIGHT_THRESHOLD = 0.25
LOPSIDED_DRAW_TRADE_MIN = 500.0
WORKERS_NORM = {"scv", "probe", "drone", "droneburrowed", "mule"}
BROODLING_NAMES = {"broodling"}
TOWNHALLS_NORM = {
    "commandcenter",
    "orbitalcommand",
    "planetaryfortress",
    "commandcenterflying",
    "orbitalcommandflying",
    "nexus",
    "hatchery",
    "lair",
    "hive",
}
NON_FRONT_UTILITY = {
    "mineralfield",
    "mineralfield750",
    "richmineralfield",
    "richmineralfield750",
    "mineralcrystal",
    "vespenegeyser",
    "spaceplatformgeyser",
    "protossvespenegeyser",
    "purifiervespenegeyser",
    "shakurasvespenegeyser",
    "richvespenegeyser",
    "destructiblerock",
    "larva",
    "egg",
    "broodling",
    "kd8charge",
    "forcefield",
    "adeptphaseshift",
    "ravagercorrosivebile",
}
UNARMED_SUPPORT_NORM = {
    "overlord",
    "overlordtransport",
    "overseer",
    "overseersiegemode",
    "observer",
    "observersiegemode",
    "medivac",
    "warpprism",
    "warpprismphasing",
    "changeling",
    "changelingzealot",
    "changelingmarine",
    "changelingmarineshield",
    "changelingzergling",
    "changelingzerglingwings",
    "larva",
    "egg",
    "mule",
}
NONCOMBAT_MODES = {
    "survival",
    "support-survival",
    "non-combat",
    "noncombat",
    "repair-hold",
    "building-cleanup",
}
NONCOMBAT_CATEGORIES = {
    "support-survival",
    "noncombat",
    "non-combat",
    "repair-hold",
    "building-cleanup",
}
SCORECARD_COMBAT_ABILITIES = CONTACT_ABILITIES | {
    "Repair",
    "Revelation",
    "Neural Parasite",
    "Steady Targeting",
}
# (archetype_key, display_label, unit_types_norm, expected_abilities, req_upgrade_lower, req_mode)
EXPECTED_CASTER_ARCHETYPES = (
    ("terran_bio_stim", "Marine/Marauder (Stimpack)", frozenset({"marine", "marauder"}), frozenset({"Stimpack"}), "stimpack", None),
    ("stalker_blink", "Stalker (Blink)", frozenset({"stalker"}), frozenset({"Blink"}), "blinktech", None),
    ("adept_shade", "Adept (Psionic Transfer)", frozenset({"adept"}), frozenset({"Psionic Transfer"}), None, None),
    ("reaper_kd8", "Reaper (KD8 Charge)", frozenset({"reaper"}), frozenset({"KD8 Charge"}), None, None),
    ("ghost_snipe_emp", "Ghost (Snipe / EMP)", frozenset({"ghost"}), frozenset({"Steady Targeting", "EMP Round"}), None, None),
    ("infestor_fungal", "Infestor (Fungal / Neural)", frozenset({"infestor", "infestorburrowed"}), frozenset({"Fungal Growth", "Neural Parasite"}), None, None),
    ("queen_transfuse", "Queen (Transfuse)", frozenset({"queen"}), frozenset({"Transfuse"}), None, None),
    ("ht_storm_fb", "HighTemplar (Storm / Feedback)", frozenset({"hightemplar"}), frozenset({"Psionic Storm", "Feedback"}), None, None),
    ("ravager_bile", "Ravager (Corrosive Bile)", frozenset({"ravager"}), frozenset({"Corrosive Bile"}), None, None),
    ("sentry_spells", "Sentry (ForceField / GShield)", frozenset({"sentry"}), frozenset({"Force Field", "Guardian Shield"}), None, None),
    ("oracle_spells", "Oracle (Pulsar / Rev / Ward)", frozenset({"oracle"}), frozenset({"Pulsar Beam On", "Revelation", "Stasis Ward"}), None, None),
    ("scv_repair", "SCV (Repair on repair-hold)", frozenset({"scv"}), frozenset({"Repair"}), None, "repair-hold"),
)
QUEEN_UNIT_TYPE_ID = 126
TRANSFUSE_ABILITY_ID = 1664
# SC2 creep-generating structures (Hatchery/Lair/Hive ~12t, CreepTumor ~10t, NydusCanal ~5t).
CREEP_SOURCE_TYPES = frozenset({
    "hatchery",
    "lair",
    "hive",
    "creeptumor",
    "creeptumorburrowed",
    "creeptumorqueen",
    "nyduscanal",
})
QUEEN_CREEP_RADIUS = 14.0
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
    """Compute per-context divergence (D3) plus marginal action-mix JSD, kiting, and direct ratio."""
    raw_bot = CellSupport()
    for k in keys:
        if k in bot_cells:
            raw_bot.merge(bot_cells[k])
    total_bot_contexts = sum(1 for k in keys if k in bot_cells)
    paired = [k for k in keys if k in bot_cells and k in pro_cells and pro_cells[k].enough_pro()]
    matched_bot = CellSupport()
    matched_pro = CellSupport()
    pro_reweighted: Counter = Counter()
    close_mid_bot: Counter = Counter()
    close_mid_pro: Counter = Counter()
    per_ctx_jsd_num = 0.0
    per_ctx_tv_num = 0.0
    per_ctx_kl_num = 0.0
    per_ctx_weight = 0.0
    small_sample_contexts = 0
    small_sample_votes = 0.0

    for k in paired:
        b_cell = bot_cells[k]
        p_cell = pro_cells[k]
        matched_bot.merge(b_cell)
        matched_pro.merge(p_cell)
        b_shares_k = b_cell.shares()
        p_shares = p_cell.shares()
        b_weight = b_cell.weight
        if b_shares_k and p_shares and b_weight > 0.0:
            per_ctx_jsd_num += b_weight * js_divergence_bits(b_shares_k, p_shares)
            per_ctx_tv_num += b_weight * total_variation(b_shares_k, p_shares)
            per_ctx_kl_num += b_weight * kl_divergence(b_shares_k, p_shares)
            per_ctx_weight += b_weight
            if b_weight < MIN_VOTES - 1e-9:
                small_sample_contexts += 1
                small_sample_votes += b_weight
        for action, share in p_shares.items():
            pro_reweighted[action] += share * b_weight
        band = k[3]
        if band in (0, 1):
            close_mid_bot.update(b_cell.votes)
            for action, share in p_shares.items():
                close_mid_pro[action] += share * b_weight

    coverage = (matched_bot.weight / raw_bot.weight) if raw_bot.weight > 0.0 else None
    context_coverage = (len(paired) / total_bot_contexts) if total_bot_contexts > 0 else None
    bot_shares = matched_bot.shares()
    pro_shares = (
        {a: pro_reweighted[a] / matched_bot.weight for a in ACTIONS}
        if matched_bot.weight > 0.0
        else None
    )

    per_ctx_jsd = round(per_ctx_jsd_num / per_ctx_weight, 4) if per_ctx_weight > 0.0 else None
    per_ctx_tv = round(per_ctx_tv_num / per_ctx_weight, 4) if per_ctx_weight > 0.0 else None
    per_ctx_kl = round(per_ctx_kl_num / per_ctx_weight, 4) if per_ctx_weight > 0.0 else None
    mix_jsd = (
        round(js_divergence_bits(bot_shares, pro_shares), 4)
        if bot_shares and pro_shares
        else None
    )
    mix_tv = (
        round(total_variation(bot_shares, pro_shares), 4)
        if bot_shares and pro_shares
        else None
    )
    mix_kl = (
        round(kl_divergence(bot_shares, pro_shares), 4)
        if bot_shares and pro_shares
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
        "context_coverage": round(context_coverage, 4) if context_coverage is not None else None,
        "matched_contexts": len(paired),
        "total_bot_contexts": total_bot_contexts,
        "small_sample_contexts": small_sample_contexts,
        "small_sample_vote_share": (
            round(small_sample_votes / per_ctx_weight, 4) if per_ctx_weight > 0.0 else None
        ),
        "bot_shares_matched": (
            {a: round(v, 6) for a, v in bot_shares.items()} if bot_shares else None
        ),
        "pro_shares_reweighted": (
            {a: round(v, 6) for a, v in pro_shares.items()} if pro_shares else None
        ),
        "per_context_js_divergence_bits": per_ctx_jsd,
        "per_context_tv": per_ctx_tv,
        "per_context_kl": per_ctx_kl,
        "action_mix_jsd": mix_jsd,
        "action_mix_tv": mix_tv,
        "action_mix_kl": mix_kl,
        "js_divergence_bits": per_ctx_jsd,
        "total_variation": per_ctx_tv,
        "kl_bot_to_pro_nats": per_ctx_kl,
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


def _is_beacon_or_neutral(norm: str) -> bool:
    return norm.startswith("beacon") or norm in NON_FRONT_UTILITY


def classify_drill(row: dict) -> dict:
    """Classify drill scoring mode, combat family, worker tactics, and non-combat status."""
    cid = str(row.get("id") or "").lower()
    scoring_mode = str(row.get("scoring_mode") or "combat").lower()
    category = str(row.get("category") or "").lower()
    raw_nc_obj = row.get("non_combat_objective")
    nc_obj_name = (
        str(raw_nc_obj.get("objective_type") or raw_nc_obj.get("type") or "").lower()
        if isinstance(raw_nc_obj, dict)
        else str(raw_nc_obj or "").lower()
    )
    is_repair_hold = bool(
        scoring_mode == "repair-hold"
        or nc_obj_name == "repair-hold"
        or "repair-hold" in cid
        or "repair-hold" in category
        or ("repair" in cid and "scv" in cid)
    )
    is_worker_rush = bool(
        scoring_mode in ("worker-rush", "worker-rush-offense", "worker-rush-defense")
        or "worker-rush" in category
        or "worker-rush" in cid
        or "probe-hold" in cid
        or "drone-drill" in cid
        or "scv-hold" in cid
        or "drone-hold" in cid
        or cid.startswith("sc2-nc-06")
    )
    is_mineral_defense = scoring_mode == "mineral-defense"
    is_worker_runby = scoring_mode == "worker-runby"
    is_noncombat = bool(
        (scoring_mode in NONCOMBAT_MODES or category in NONCOMBAT_CATEGORIES or is_repair_hold)
        and not is_worker_rush
    )
    return {
        "scoring_mode": "repair-hold" if is_repair_hold else scoring_mode,
        "category": category,
        "is_repair_hold": is_repair_hold,
        "is_worker_rush": is_worker_rush,
        "is_mineral_defense": is_mineral_defense,
        "is_worker_runby": is_worker_runby,
        "is_noncombat": is_noncombat,
        "include_worker_tactics": bool(is_worker_rush or is_repair_hold or is_mineral_defense),
    }


def _balanced_center(p1_pts: list[tuple[float, float]], p2_pts: list[tuple[float, float]]) -> tuple[float, float]:
    """Compute equal-weighted midpoint between P1 and P2 centroids when both exist."""
    c1 = (sum(p[0] for p in p1_pts) / len(p1_pts), sum(p[1] for p in p1_pts) / len(p1_pts)) if p1_pts else None
    c2 = (sum(p[0] for p in p2_pts) / len(p2_pts), sum(p[1] for p in p2_pts) / len(p2_pts)) if p2_pts else None
    if c1 is not None and c2 is not None:
        return (0.5 * (c1[0] + c2[0]), 0.5 * (c1[1] + c2[1]))
    if c1 is not None:
        return c1
    if c2 is not None:
        return c2
    return (0.0, 0.0)


def required_fronts(row: dict, units: dict[int, list], start_loop: int) -> list[dict]:
    """Identify required tactical fronts and their balanced centers + starting tags."""
    drill_info = classify_drill(row)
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
                    "worker_front": False,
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
                norm = normalize_unit(unit_form(rec, start_loop))
                if _is_beacon_or_neutral(norm) or norm in WORKERS_NORM or norm in TOWNHALLS_NORM:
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
                    "worker_front": False,
                }
            )
        return fronts

    # Single-front scenario: center symmetrically on starting combat units, with clean
    # worker fallback (excluding invisible Beacon* units and anchor TownHalls).
    p1_pts: list[tuple[float, float]] = []
    p2_pts: list[tuple[float, float]] = []
    p1_tags: set[int] = set()
    p2_tags: set[int] = set()
    used_workers = False
    snap = (row.get("fight_snapshots") or {}).get("start") or {}

    def _collect_from_snap(include_workers: bool, include_halls: bool) -> None:
        for side_key, pts_out, tags_out in (("p1", p1_pts, p1_tags), ("p2", p2_pts, p2_tags)):
            if pts_out:
                continue
            for u in snap.get(side_key) or []:
                norm = normalize_unit(u.get("type", ""))
                if _is_beacon_or_neutral(norm):
                    continue
                if not include_workers and norm in WORKERS_NORM:
                    continue
                if not include_halls and norm in TOWNHALLS_NORM:
                    continue
                pts_out.append((float(u["x"]), float(u["y"])))
                if "tag" in u:
                    tags_out.add(int(u["tag"]) & 0xFFFFFFFF)

    def _collect_from_units(include_workers: bool, include_halls: bool) -> None:
        for side_id, pts_out, tags_out in ((1, p1_pts, p1_tags), (2, p2_pts, p2_tags)):
            if pts_out:
                continue
            for tag, rec in units.items():
                if rec[0] != side_id or not alive(rec, start_loop):
                    continue
                norm = normalize_unit(unit_form(rec, start_loop))
                if _is_beacon_or_neutral(norm):
                    continue
                if not include_workers and norm in WORKERS_NORM:
                    continue
                if not include_halls and norm in TOWNHALLS_NORM:
                    continue
                pts_out.append((float(rec[3]), float(rec[4])))
                tags_out.add(tag)

    if drill_info["is_repair_hold"]:
        _collect_from_snap(include_workers=True, include_halls=True)
        _collect_from_units(include_workers=True, include_halls=True)
        used_workers = True
    elif drill_info["is_worker_rush"]:
        _collect_from_snap(include_workers=True, include_halls=False)
        _collect_from_units(include_workers=True, include_halls=False)
        used_workers = True
    else:
        _collect_from_snap(include_workers=False, include_halls=False)
        if not p1_pts or not p2_pts:
            before = (bool(p1_pts), bool(p2_pts))
            _collect_from_snap(include_workers=True, include_halls=False)
            if (bool(p1_pts), bool(p2_pts)) != before:
                used_workers = True
        if not p1_pts or not p2_pts:
            _collect_from_units(include_workers=False, include_halls=False)
        if not p1_pts or not p2_pts:
            before = (bool(p1_pts), bool(p2_pts))
            _collect_from_units(include_workers=True, include_halls=False)
            if (bool(p1_pts), bool(p2_pts)) != before:
                used_workers = True
        if not p1_pts or not p2_pts:
            _collect_from_units(include_workers=True, include_halls=True)

    center = _balanced_center(p1_pts, p2_pts)
    return [
        {
            "name": "front-1",
            "center": center,
            "p1_tags": p1_tags,
            "p2_tags": p2_tags,
            "ours_first_reset": None,
            "distant_attack_moves": None,
            "worker_front": used_workers,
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

    def _count_receipts(path: Path) -> tuple[dict | None, dict[str, int]]:
        if not path.is_file():
            return None, {}
        payload = json.loads(path.read_bytes())
        accepted = 0
        rejected = 0
        wire_abils: Counter = Counter()
        for tick_str, cmds in payload.items():
            t = int(tick_str)
            if not (start <= t <= end):
                continue
            for cmd in cmds:
                res = cmd.get("result")
                if res == 1:
                    accepted += 1
                    ab_id = cmd.get("ability")
                    if ab_id in WIRE_ABILITY_NAMES:
                        wire_abils[WIRE_ABILITY_NAMES[ab_id]] += 1
                elif res is not None:
                    rejected += 1
        return {"accepted": accepted, "rejected": rejected}, dict(wire_abils)

    p1_counts, p1_wire_abils = _count_receipts(sent_path)
    p2_counts, p2_wire_abils = _count_receipts(p2_sent_path)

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
        "p1_wire_abilities": p1_wire_abils,
        "p2_wire_abilities": p2_wire_abils,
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
        upgrades_by_side: dict[int, set[str]] = {1: set(), 2: set()}
        for ev in tracker:
            ev_kind = ev["_event"]
            if ev_kind.endswith("SPlayerSetupEvent"):
                record_player(users, ev)
            elif ev_kind.endswith("SUpgradeEvent"):
                pid = ev.get("m_playerId")
                raw_up = ev.get("m_upgradeTypeName")
                if pid in (1, 2) and raw_up:
                    up_name = raw_up.decode(errors="replace") if isinstance(raw_up, bytes) else str(raw_up)
                    upgrades_by_side[pid].add(up_name.lower())
        orders = command_rows(tracker, events, build)
        data = tracker_rows(tracker, (), scenario=True)
        abilities = ability_catalog(build, include_worker_gather=True)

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

    drill_info = classify_drill(row)
    fronts = required_fronts(row, units, start_loop)
    front_local_orders: dict[tuple[str, int], int] = Counter()
    front_offensive_orders: dict[tuple[str, int], int] = Counter()
    front_first_order: dict[tuple[str, int], int] = {}
    front_leaked_units: dict[tuple[str, int], set[int]] = defaultdict(set)

    # Track behavioral counters symmetrically per side (1 = P1, 2 = P2).
    contact_rows: dict[int, list] = {1: [], 2: []}
    ability_counts: dict[int, Counter] = {1: Counter(), 2: Counter()}
    combat_order_counts: dict[int, int] = {1: 0, 2: 0}
    offensive_order_counts: dict[int, int] = {1: 0, 2: 0}
    repair_order_counts: dict[int, int] = {1: 0, 2: 0}
    mineral_walk_order_counts: dict[int, int] = {1: 0, 2: 0}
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

        is_combat_ability = abil_name in SCORECARD_COMBAT_ABILITIES or action == "blink"
        is_worker_gather = abil_name == "MineralWalk/Gather"
        is_worker_tactical = is_worker_gather and drill_info["include_worker_tactics"]
        is_combat_action = (
            action in ("target", "attack", "move", "hold", "blink")
            or is_combat_ability
            or is_worker_tactical
        )
        if not is_combat_action:
            continue
        is_offensive_action = (
            action in ("target", "attack", "blink")
            or is_combat_ability
            or is_worker_tactical
        )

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
        if is_offensive_action:
            offensive_order_counts[side] += 1
        if abil_name == "Repair":
            repair_order_counts[side] += 1
        if is_worker_gather:
            mineral_walk_order_counts[side] += 1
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
                dest_near
                or target_on_front
                or (
                    actor_near
                    and (
                        action in ("hold", "blink")
                        or is_combat_ability
                        or is_worker_tactical
                    )
                )
            ):
                front_local_orders[fname, side] += 1
                if is_offensive_action:
                    front_offensive_orders[fname, side] += 1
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
    wire_abils = {
        1: (proxy_p1 or {}).get("p1_wire_abilities") or {},
        2: (proxy_p1 or {}).get("p2_wire_abilities") or {},
    }
    for s in (1, 2):
        # Wire fallback when SC2 API emitted accepted Repair/Snipe/etc. not captured in replay links.
        for ab_name, cnt in wire_abils[s].items():
            if ab_name == "Repair":
                repair_order_counts[s] = max(repair_order_counts[s], cnt)
            elif ab_name == "MineralWalk/Gather":
                mineral_walk_order_counts[s] = max(mineral_walk_order_counts[s], cnt)
            if ab_name in SCORECARD_COMBAT_ABILITIES and ability_counts[s][ab_name] == 0 and cnt > 0:
                ability_counts[s][ab_name] = cnt

    # Starting unit types per side (excluding invisible Beacons and neutral resources).
    starting_unit_types: dict[int, Counter] = {1: Counter(), 2: Counter()}
    for side_id, side_key in ((1, "p1"), (2, "p2")):
        for u in snap_start.get(side_key) or []:
            norm = normalize_unit(u.get("type", ""))
            if norm and not _is_beacon_or_neutral(norm):
                starting_unit_types[side_id][norm] += 1
        if not starting_unit_types[side_id]:
            for rec in units.values():
                if rec[0] != side_id or not alive(rec, start_loop):
                    continue
                norm = normalize_unit(unit_form(rec, start_loop))
                if norm and not _is_beacon_or_neutral(norm):
                    starting_unit_types[side_id][norm] += 1

    # Merge any explicit scenario metadata upgrades with replay SUpgradeEvent truth.
    for side_id, up_key in ((1, "p1_upgrades"), (2, "p2_upgrades")):
        for raw_up in row.get(up_key) or []:
            upgrades_by_side[side_id].add(str(raw_up).lower())

    # Expected caster archetype activation per side.
    expected_casters: dict[int, list[dict]] = {1: [], 2: []}
    for side_id in (1, 2):
        present_types = starting_unit_types[side_id]
        for key, label, unit_set, abil_set, req_upgrade, req_mode in EXPECTED_CASTER_ARCHETYPES:
            if req_mode is not None:
                if req_mode == "repair-hold" and not drill_info["is_repair_hold"]:
                    continue
                if req_mode != "repair-hold" and drill_info["scoring_mode"] != req_mode:
                    continue
            matched_units = sum(present_types[u] for u in unit_set if u in present_types)
            if matched_units <= 0:
                continue
            if req_upgrade is not None and req_upgrade not in upgrades_by_side[side_id]:
                continue
            casts = sum(ability_counts[side_id].get(ab, 0) for ab in abil_set)
            if key == "queen_transfuse" and not queen_transfuse_eligible(
                side_id=side_id,
                row=row,
                units=units,
                start_loop=start_loop,
                end_loop=end_loop,
                snap_start=snap_start,
                pos_state=pos_state,
                casts=casts,
            ):
                continue
            expected_casters[side_id].append(
                {
                    "key": key,
                    "label": label,
                    "unit_count": matched_units,
                    "casts": casts,
                }
            )

    compat = row.get("base75689_compat") or {}
    policy_meta = {
        k: row.get(k, report.get(k))
        for k in (
            "p1_combat_policy",
            "p2_combat_policy",
            "p1_resolved_combat_policy",
            "p2_resolved_combat_policy",
            "p1_pro_weights_sha256",
            "p2_pro_weights_sha256",
            "p1_reported_pro_weights_sha256",
            "p2_reported_pro_weights_sha256",
            "p1_temperature",
            "p2_temperature",
        )
        if row.get(k, report.get(k)) is not None
    }
    active_loops = max(1, end_loop - start_loop)
    active_minutes = active_loops / 1344.0

    # Active fight time fraction (excludes dead post-wipe mining/idle tail).
    side_last_combat = {}
    last_worker_death = start_loop
    for side_id in (1, 2):
        c_tags = []
        w_tags = []
        for utag, rec in units.items():
            if rec[0] != side_id or not alive(rec, start_loop):
                continue
            norm = normalize_unit(unit_form(rec, start_loop))
            if _is_beacon_or_neutral(norm) or norm in TOWNHALLS_NORM:
                continue
            if norm in WORKERS_NORM:
                w_tags.append(utag)
                if rec[5] is not None and start_loop < rec[5] <= end_loop:
                    last_worker_death = max(last_worker_death, int(rec[5]))
            else:
                c_tags.append(utag)
        track_tags = w_tags if (drill_info["is_worker_rush"] or not c_tags) else c_tags
        if not track_tags or any(units[t][5] is None or units[t][5] > end_loop for t in track_tags):
            side_last_combat[side_id] = end_loop
        else:
            side_last_combat[side_id] = max(
                int(units[t][5]) for t in track_tags if units[t][5] is not None
            )
    fight_end_loop = max(
        min(side_last_combat[1], side_last_combat[2]),
        last_worker_death,
    )
    active_fight_loops = max(1, min(end_loop, fight_end_loop) - start_loop)
    active_fight_pct = round(min(1.0, active_fight_loops / active_loops), 4)

    # Assemble per-front engagement summary (strict active engagement + legacy raw).
    front_summaries = []
    for fr in fronts:
        fname = fr["name"]
        p1_start_n = len(fr["p1_tags"])
        p2_start_n = len(fr["p2_tags"])

        def _front_side_eval(side_id: int, tags_set: set[int], front_name: str = fname) -> dict:
            local_n = front_local_orders[front_name, side_id]
            off_n = front_offensive_orders[front_name, side_id]
            raw_eng = local_n > 0
            if tags_set:
                last_alive = max(
                    (
                        end_loop
                        if (t not in units or units[t][5] is None or units[t][5] > end_loop)
                        else int(units[t][5])
                    )
                    for t in tags_set
                )
                alive_l = max(0, min(end_loop, last_alive) - start_loop)
                has_armed = any(
                    normalize_unit(unit_form(units[t], start_loop)) not in UNARMED_SUPPORT_NORM
                    for t in tags_set
                    if t in units
                )
            else:
                alive_l = active_loops
                has_armed = True
            flee_only = raw_eng and has_armed and off_n == 0
            afk_flag = (alive_l > AFK_MIN_ACTIVE_LOOPS) and (local_n <= AFK_MAX_ORDERS)
            active_eng = raw_eng and (not flee_only) and (not afk_flag)
            return {
                "local": local_n,
                "offensive": off_n,
                "raw_engaged": raw_eng,
                "active_engaged": active_eng,
                "flee_only": flee_only,
                "afk": afk_flag,
                "alive_loops": alive_l,
                "has_armed": has_armed,
            }

        ev1 = _front_side_eval(1, fr["p1_tags"])
        ev2 = _front_side_eval(2, fr["p2_tags"])
        front_summaries.append(
            {
                "front": fname,
                "center": [round(fr["center"][0], 2), round(fr["center"][1], 2)],
                "worker_front": bool(fr.get("worker_front", False)),
                "p1_local_orders": ev1["local"],
                "p2_local_orders": ev2["local"],
                "p1_offensive_orders": ev1["offensive"],
                "p2_offensive_orders": ev2["offensive"],
                "p1_raw_engaged": ev1["raw_engaged"],
                "p2_raw_engaged": ev2["raw_engaged"],
                "p1_engaged": ev1["active_engaged"],
                "p2_engaged": ev2["active_engaged"],
                "p1_flee_only": ev1["flee_only"],
                "p2_flee_only": ev2["flee_only"],
                "p1_afk": ev1["afk"],
                "p2_afk": ev2["afk"],
                "p1_alive_loops": ev1["alive_loops"],
                "p2_alive_loops": ev2["alive_loops"],
                "p1_first_local_order_loop": front_first_order.get((fname, 1)),
                "p2_first_local_order_loop": front_first_order.get((fname, 2)),
                "p1_first_weapon_reset_loop": fr["ours_first_reset"],
                "p1_starting_units": p1_start_n,
                "p2_starting_units": p2_start_n,
                "p1_leaked_units": len(front_leaked_units[fname, 1]),
                "p2_leaked_units": len(front_leaked_units[fname, 2]),
            }
        )

    is_noncombat = drill_info["is_noncombat"]
    interrupted = (
        row.get("end_reason") in INTERRUPTED_ENDS
        or row.get("win_type") in ("error", "invalid_setup")
    )
    two_base_ok = row.get("two_base_valid", True) and not row.get("two_base_errors")
    clean_setup = (not interrupted) and (broodlings_at_release == 0) and bool(two_base_ok)
    p1_all_fronts = bool(front_summaries) and all(f["p1_engaged"] for f in front_summaries)
    p2_all_fronts = bool(front_summaries) and all(f["p2_engaged"] for f in front_summaries)
    p1_raw_all_fronts = bool(front_summaries) and all(f["p1_raw_engaged"] for f in front_summaries)
    p2_raw_all_fronts = bool(front_summaries) and all(f["p2_raw_engaged"] for f in front_summaries)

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

    raw_nc = row.get("non_combat_objective") or row.get("objective_eval")
    if isinstance(raw_nc, dict):
        nc_objective_payload = raw_nc
    elif raw_nc is not None or row.get("non_combat_score") is not None or row.get("non_combat_metrics") is not None:
        nc_objective_payload = {
            "objective_type": str(raw_nc or drill_info["scoring_mode"]),
            "score": row.get("non_combat_score"),
            "passed": row.get("win_type") == "non_combat_pass",
            "metrics": row.get("non_combat_metrics") or {},
        }
    else:
        nc_objective_payload = None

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
        "active_fight_loops": active_fight_loops,
        "active_fight_pct": active_fight_pct,
        "scoring_mode": drill_info["scoring_mode"],
        "category": drill_info["category"],
        "is_worker_rush": drill_info["is_worker_rush"],
        "is_repair_hold": drill_info["is_repair_hold"],
        "noncombat": is_noncombat,
        "non_combat_objective": nc_objective_payload,
        "clean_setup": clean_setup,
        "interrupted": interrupted,
        "broodlings_at_release": broodlings_at_release,
        "p1_all_fronts_engaged": p1_all_fronts,
        "p2_all_fronts_engaged": p2_all_fronts,
        "both_sides_engaged": clean_setup and p1_all_fronts and p2_all_fronts,
        "p1_raw_all_fronts_engaged": p1_raw_all_fronts,
        "p2_raw_all_fronts_engaged": p2_raw_all_fronts,
        "raw_both_sides_engaged": clean_setup and p1_raw_all_fronts and p2_raw_all_fronts,
        "fronts": front_summaries,
        "strict_contact_counts": {"p1": strict_counts[1], "p2": strict_counts[2]},
        "contact_rows": {1: contact_rows[1], 2: contact_rows[2]},
        "combat_orders": {1: combat_order_counts[1], 2: combat_order_counts[2]},
        "offensive_orders": {1: offensive_order_counts[1], 2: offensive_order_counts[2]},
        "repair_orders": {1: repair_order_counts[1], 2: repair_order_counts[2]},
        "mineral_walk_orders": {1: mineral_walk_order_counts[1], 2: mineral_walk_order_counts[2]},
        "ability_counts": {1: dict(ability_counts[1]), 2: dict(ability_counts[2])},
        "expected_casters": expected_casters,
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

    # Macro-averaged per-scenario JSD (equal weight per drill so 1-cmd AFK clips cannot hide).
    per_case_jsds: list[float] = []
    unmatched_combat = 0
    caster_agg: dict[str, dict] = {}
    for c in cases:
        if (c.get("base75689_compat") or {}).get("quarantine_pro_imitation"):
            continue
        c_rows = [r for s in side_ids for r in c["contact_rows"][s]]
        if c_rows:
            c_cells, _ = collect_cells(c_rows)
            c_cmp = compare_against_pro(sorted(c_cells.keys()), pro_cells, c_cells)
            if c_cmp["js_divergence_bits"] is not None:
                per_case_jsds.append(float(c_cmp["js_divergence_bits"]))
            elif not c.get("noncombat"):
                unmatched_combat += 1
        elif not c.get("noncombat"):
            unmatched_combat += 1

        exp_map = c.get("expected_casters") or {}
        for s in side_ids:
            for entry in exp_map.get(s) or ():
                key = entry["key"]
                slot = caster_agg.setdefault(
                    key,
                    {
                        "key": key,
                        "label": entry["label"],
                        "drills_present": 0,
                        "drills_cast": 0,
                        "total_casts": 0,
                    },
                )
                slot["drills_present"] += 1
                casts = int(entry.get("casts") or 0)
                slot["total_casts"] += casts
                if casts > 0:
                    slot["drills_cast"] += 1

    caster_rows = []
    red_gate_failures = []
    for key, slot in sorted(caster_agg.items()):
        dp = slot["drills_present"]
        dc = slot["drills_cast"]
        tc = slot["total_casts"]
        red = dp > 0 and tc == 0
        if red:
            red_gate_failures.append(slot["label"])
        caster_rows.append(
            {
                "key": key,
                "label": slot["label"],
                "drills_present": dp,
                "drills_cast": dc,
                "activation_rate": round(dc / dp, 4) if dp else None,
                "total_casts": tc,
                "casts_per_drill": round(tc / dp, 2) if dp else None,
                "red_gate": red,
            }
        )

    abil_total = sum(abilities.values())
    return {
        "overall": overall,
        "macro_fidelity": {
            "scored_cases": len(per_case_jsds),
            "unmatched_combat_cases": unmatched_combat,
            "macro_js_divergence_bits": (
                round(mean(per_case_jsds), 4) if per_case_jsds else None
            ),
            "median_case_js_divergence_bits": (
                round(median(per_case_jsds), 4) if per_case_jsds else None
            ),
            "max_case_js_divergence_bits": (
                round(max(per_case_jsds), 4) if per_case_jsds else None
            ),
        },
        "caster_spell_activation": {
            "archetypes": caster_rows,
            "red_gate_failures": red_gate_failures,
            "all_expected_casters_active": len(red_gate_failures) == 0,
        },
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
    raw_both = sum(c.get("raw_both_sides_engaged", c["both_sides_engaged"]) for c in combat)
    p1_raw_fronts = sum(f.get("p1_raw_engaged", f["p1_engaged"]) for f in all_fronts)
    p2_raw_fronts = sum(f.get("p2_raw_engaged", f["p2_engaged"]) for f in all_fronts)
    afk_sides = sum(
        int(bool(f.get("p1_afk"))) + int(bool(f.get("p2_afk"))) for f in all_fronts
    )
    flee_only_sides = sum(
        int(bool(f.get("p1_flee_only"))) + int(bool(f.get("p2_flee_only"))) for f in all_fronts
    )
    fight_pcts = [
        float(c["active_fight_pct"])
        for c in combat
        if c.get("active_fight_pct") is not None
    ]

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
        "cases_raw_both_sides_engaged": raw_both,
        "raw_both_sides_engaged_rate": round(raw_both / n, 4) if n else None,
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
        "p1_raw_front_engagement_rate": round(p1_raw_fronts / nf, 4) if nf else None,
        "p2_raw_front_engagement_rate": round(p2_raw_fronts / nf, 4) if nf else None,
        "afk_front_sides": afk_sides,
        "flee_only_front_sides": flee_only_sides,
        "median_active_fight_pct": round(median(fight_pcts), 4) if fight_pcts else None,
        "low_active_fight_cases": sum(p < LOW_ACTIVE_FIGHT_THRESHOLD for p in fight_pcts),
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


def _aggregate_combat_quality(cases: list[dict], *, clean_only: bool = False) -> dict:
    """Aggregate Pillar C army trades, worker survival, and roster breakdown."""
    combat_all = [c for c in cases if not c.get("noncombat")]
    if clean_only:
        combat = [c for c in combat_all if c.get("clean_setup", True)]
        unclean_excluded = len(combat_all) - len(combat)
    else:
        combat = combat_all
        unclean_excluded = sum(1 for c in combat_all if not c.get("clean_setup", True))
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
        "unclean_excluded": unclean_excluded if clean_only else 0,
        "by_race": {r: summarize_group(by_race[r]) for r in ("T", "P", "Z") if by_race[r]},
        "by_defender_roster": {
            label: summarize_group(group) for label, group in sorted(by_roster.items())
        },
    }


def _aggregate_noncombat_objectives(cases: list[dict]) -> dict:
    """Aggregate Pillar D non-combat & specialized objectives with active-control and hygiene gates."""
    selected = [
        c
        for c in cases
        if c.get("noncombat")
        or c.get("is_repair_hold")
        or c.get("non_combat_objective") is not None
    ]
    rows = []
    for c in selected:
        raw_obj = c.get("non_combat_objective")
        obj = (
            raw_obj
            if isinstance(raw_obj, dict)
            else ({"objective_type": str(raw_obj)} if raw_obj is not None else {})
        )
        metrics = obj.get("metrics") if isinstance(obj.get("metrics"), dict) else {}
        pro_hyg = metrics.get("pro_hygiene") if isinstance(metrics.get("pro_hygiene"), dict) else {}
        mode = c.get("scoring_mode") or "non-combat"
        obj_type = str(obj.get("objective_type") or obj.get("type") or mode)
        is_repair = bool(c.get("is_repair_hold") or mode == "repair-hold" or obj_type.lower() == "repair-hold")
        prox = c.get("proxy_p1") or {}
        p1_rc = prox.get("p1_receipts")
        if p1_rc is not None:
            p1_accepted = int(p1_rc["accepted"])
            p1_rejected = int(p1_rc["rejected"])
        elif "accepted_orders" in pro_hyg:
            p1_accepted = int(pro_hyg.get("accepted_orders") or 0)
            p1_rejected = int(pro_hyg.get("rejected_orders") or 0)
        else:
            p1_accepted = int(c["combat_orders"][1]) + int((c.get("mineral_walk_orders") or {}).get(1, 0))
            p1_rejected = 0
        total_rc = p1_accepted + p1_rejected
        reject_rate = (p1_rejected / total_rc) if total_rc > 0 else 0.0
        peak_apm = float(c["apm"][1]["peak_orders_60s"])
        p1_orders = max(1, int(c["combat_orders"][1]))
        thrash_rate = float(c["thrash_events"][1]) / p1_orders
        repair_p1 = max(
            int((c.get("repair_orders") or {}).get(1, 0)),
            int(metrics.get("repair_cmds") or 0),
        )
        active_control_ok = p1_accepted > 0
        repair_gate_ok = (repair_p1 >= 1) if is_repair else True
        hygiene_pass = (
            active_control_ok
            and repair_gate_ok
            and reject_rate <= 0.10
            and peak_apm <= 600.0
            and thrash_rate <= 0.15
        )
        raw_score = obj.get("score")
        winner = str((c.get("combat_outcome") or {}).get("winner") or "").lower()
        win_type = str((c.get("combat_outcome") or {}).get("win_type") or "").lower()
        raw_pass = (
            bool(obj["passed"])
            if "passed" in obj
            else (
                raw_score >= 60.0
                if raw_score is not None
                else ("p1" in winner or "mothman" in winner or "pass" in win_type)
            )
        )
        score = float(raw_score) if raw_score is not None else (100.0 if raw_pass else 0.0)
        rows.append(
            {
                "case": c["case"],
                "scoring_mode": mode,
                "objective_type": obj_type,
                "objective_score": round(score, 1),
                "raw_objective_pass": raw_pass,
                "verified_pass": raw_pass and hygiene_pass,
                "p1_accepted_orders": p1_accepted,
                "active_control_ok": active_control_ok,
                "repair_orders_p1": repair_p1,
                "repair_gate_ok": repair_gate_ok,
                "reject_rate": round(reject_rate, 4),
                "peak_apm_60s": round(peak_apm, 1),
                "thrash_rate": round(thrash_rate, 4),
                "hygiene_pass": hygiene_pass,
            }
        )
    scores = [r["objective_score"] for r in rows]
    return {
        "cases_total": len(rows),
        "raw_objective_passes": sum(r["raw_objective_pass"] for r in rows),
        "verified_passes": sum(r["verified_pass"] for r in rows),
        "hygiene_passes": sum(r["hygiene_pass"] for r in rows),
        "zero_order_failures": sum(not r["active_control_ok"] for r in rows),
        "repair_zero_failures": sum(not r["repair_gate_ok"] for r in rows),
        "mean_objective_score": round(mean(scores), 1) if scores else None,
        "rows": rows,
    }


def _collect_anomalies(cases: list[dict]) -> dict:
    """Emit automated per-clip anomaly flags covering AFK, fleeing, 0-spell casters, and draw bugs."""
    flagged_cases = []
    counts_by_code: Counter = Counter()
    visual_signoff: list[str] = []

    for c in cases:
        items: list[dict] = []
        is_nc = bool(c.get("noncombat"))
        is_repair = bool(c.get("is_repair_hold") or c.get("scoring_mode") == "repair-hold")
        active_loops = int(c.get("active_loops") or 0)
        combat_orders = c.get("combat_orders") or {1: 0, 2: 0}
        fronts = c.get("fronts") or []

        if not is_nc:
            # 1. Low-command AFK on fights > 5s (where units survived past 5s).
            for s, slabel in ((1, "P1"), (2, "P2")):
                afk_front = any(f.get(f"p{s}_afk") for f in fronts)
                alive_long = any(
                    (f.get(f"p{s}_alive_loops") or active_loops) > AFK_MIN_ACTIVE_LOOPS
                    for f in fronts
                )
                if afk_front or (
                    active_loops > AFK_MIN_ACTIVE_LOOPS
                    and alive_long
                    and int(combat_orders.get(s, 0)) <= AFK_MAX_ORDERS
                ):
                    items.append(
                        {
                            "code": "low_command_afk",
                            "severity": "RED",
                            "side": slabel,
                            "detail": f"{slabel} issued only {combat_orders.get(s, 0)} combat orders across {active_loops} loops",
                        }
                    )

            # 2. Pure-flee Move-only with 0 offensive/tactical orders.
            for s, slabel in ((1, "P1"), (2, "P2")):
                if any(f.get(f"p{s}_flee_only") for f in fronts):
                    items.append(
                        {
                            "code": "zero_offensive_flee",
                            "severity": "RED",
                            "side": slabel,
                            "detail": f"{slabel} issued local Move orders with 0 attacks/spells/tactical actions",
                        }
                    )

            # 4. Short fight followed by long empty tail (<25% active fight time).
            afp = c.get("active_fight_pct")
            if afp is not None and float(afp) < LOW_ACTIVE_FIGHT_THRESHOLD:
                items.append(
                    {
                        "code": "low_active_fight_pct",
                        "severity": "WARN",
                        "side": "Both",
                        "detail": f"active_fight_pct={100.0 * float(afp):.1f}% (<25%)",
                    }
                )

            # 5. Zero-damage stalemate.
            out = c.get("combat_outcome") or {}
            tot_loss = (
                float(out.get("arena_p1_lost") or 0.0)
                + float(out.get("arena_p2_lost") or 0.0)
                + float(out.get("tracker_p1_lost") or 0.0)
                + float(out.get("tracker_p2_lost") or 0.0)
            )
            if tot_loss <= 0.0 or str(out.get("end_reason") or "").lower() == "no_damage_stalemate":
                items.append(
                    {
                        "code": "zero_damage_stalemate",
                        "severity": "RED",
                        "side": "Both",
                        "detail": f"0 combat losses / {out.get('end_reason')}",
                    }
                )

            # 6. Lopsided timeout/Draw with |net_trade| >= 500 (only when winner is unresolved/Draw).
            winner = str(out.get("winner") or "").lower()
            net_tr = float(out.get("arena_net_trade") or 0.0)
            if winner in ("draw", "tie", "none", "") and abs(net_tr) >= LOPSIDED_DRAW_TRADE_MIN:
                items.append(
                    {
                        "code": "lopsided_timeout_draw",
                        "severity": "WARN",
                        "side": "Both",
                        "detail": f"winner={out.get('winner')} end={out.get('end_reason')} net_trade={net_tr:+.0f}",
                    }
                )

        # 3. Expected caster present with 0 spell casts (checked on BOTH combat and repair drills).
        exp_map = c.get("expected_casters") or {}
        for s, slabel in ((1, "P1"), (2, "P2")):
            for entry in exp_map.get(s) or ():
                if int(entry.get("casts") or 0) == 0:
                    items.append(
                        {
                            "code": "expected_caster_zero_casts",
                            "severity": "RED",
                            "side": slabel,
                            "detail": f"{slabel} {entry['label']} ({entry.get('unit_count', 1)} units) cast 0 spells",
                        }
                    )

        # 7. Repair-hold drill with 0 SCV Repair commands.
        if is_repair and int((c.get("repair_orders") or {}).get(1, 0)) == 0:
            items.append(
                {
                    "code": "repair_hold_zero_repair",
                    "severity": "RED",
                    "side": "P1",
                    "detail": "repair-hold drill issued 0 SCV Repair (316) commands",
                }
            )

        # 8. Non-combat / specialized objective with 0 accepted P1 orders.
        if is_nc:
            prox = c.get("proxy_p1") or {}
            p1_rc = prox.get("p1_receipts")
            p1_acc = (
                int(p1_rc["accepted"])
                if p1_rc is not None
                else int(combat_orders.get(1, 0)) + int((c.get("mineral_walk_orders") or {}).get(1, 0))
            )
            if p1_acc == 0:
                items.append(
                    {
                        "code": "noncombat_zero_orders",
                        "severity": "RED",
                        "side": "P1",
                        "detail": "non-combat objective issued 0 accepted P1 orders",
                    }
                )

        if items:
            has_red = any(it["severity"] == "RED" for it in items)
            if has_red:
                visual_signoff.append(c["case"])
            for it in items:
                counts_by_code[it["code"]] += 1
            flagged_cases.append(
                {
                    "case": c["case"],
                    "severity": "RED" if has_red else "WARN",
                    "anomalies": items,
                }
            )

    flagged_cases.sort(key=lambda x: (0 if x["severity"] == "RED" else 1, x["case"]))
    return {
        "total_cases": len(cases),
        "flagged_cases_count": len(flagged_cases),
        "red_cases_count": len(visual_signoff),
        "total_anomalies": sum(counts_by_code.values()),
        "counts_by_code": dict(sorted(counts_by_code.items())),
        "visual_signoff_required": sorted(visual_signoff),
        "flagged_cases": flagged_cases,
    }


def queen_transfuse_eligible(
    side_id: int,
    row: dict,
    units: dict[int, list],
    start_loop: int,
    end_loop: int,
    snap_start: dict | None = None,
    pos_state: dict[int, list] | None = None,
    casts: int = 0,
) -> bool:
    """Return True when Queen Transfuse (1664) is legally castable in SC2 4.10 (base75689).

    SC2 4.10 never exposes Transfuse (1664) in available_abilities off creep, while Zerg
    arena maps always have a distant corner-spawn Hatchery (50-95t away). A side's Queens
    are eligible iff Transfuse was actually cast, 1664 appeared in the side's Queen
    available_abilities windows, or a Queen was within creep radius (14t) of a live creep
    source (Hatchery/Lair/Hive/CreepTumor/NydusCanal) during the fight.
    """
    if casts > 0:
        return True
    ability_windows = row.get(f"p{side_id}_ability_windows") or ()
    for win in ability_windows:
        for grp in win.get("groups") or ():
            if int(grp.get("type") or 0) == QUEEN_UNIT_TYPE_ID:
                if TRANSFUSE_ABILITY_ID in (grp.get("available") or ()):
                    return True

    queen_pts: list[tuple[float, float]] = []
    creep_pts: list[tuple[float, float]] = []
    side_key = "p1" if side_id == 1 else "p2"
    snap = snap_start or {}
    for u in snap.get(side_key) or ():
        if normalize_unit(u.get("type", "")) == "queen" and "x" in u and "y" in u:
            queen_pts.append((float(u["x"]), float(u["y"])))
    for sk in ("p1", "p2"):
        for u in snap.get(sk) or ():
            if normalize_unit(u.get("type", "")) in CREEP_SOURCE_TYPES and "x" in u and "y" in u:
                creep_pts.append((float(u["x"]), float(u["y"])))

    for tag, rec in units.items():
        born = rec[1]
        died = rec[5]
        if born > end_loop or (died is not None and died < start_loop):
            continue
        check_loop = max(start_loop, born)
        norm = normalize_unit(unit_form(rec, check_loop))
        if rec[0] == side_id and norm == "queen":
            queen_pts.append((float(rec[3]), float(rec[4])))
            if pos_state and tag in pos_state:
                queen_pts.append((float(pos_state[tag][1]), float(pos_state[tag][2])))
        if norm in CREEP_SOURCE_TYPES or normalize_unit(unit_form(rec, end_loop)) in CREEP_SOURCE_TYPES:
            creep_pts.append((float(rec[3]), float(rec[4])))

    for qx, qy in queen_pts:
        for cx, cy in creep_pts:
            if math.hypot(qx - cx, qy - cy) <= QUEEN_CREEP_RADIUS:
                return True
    return False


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
    return_raw_cases: bool = False,
) -> dict | tuple[dict, list[dict]]:
    """Score one run (or list of run directories) across all 4 pillars and anomalies."""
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

    report = {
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
        "pillar_d_noncombat_objectives": _aggregate_noncombat_objectives(cases),
        "anomaly_report": _collect_anomalies(cases),
        "cases": case_summaries,
    }
    if return_raw_cases:
        return report, cases
    return report


def _delta(after: float | None, before: float | None, digits: int = 4) -> float | None:
    if after is None or before is None:
        return None
    return round(after - before, digits)


def compare_reports(
    base: dict,
    cand: dict,
    *,
    pro_cells: dict[tuple, CellSupport] | None = None,
    pro_shas: set[str] | None = None,
    base_raw_cases: list[dict] | None = None,
    cand_raw_cases: list[dict] | None = None,
) -> dict:
    """Build side-by-side Before vs After comparison strictly over common, clean_setup cases (D6)."""
    base_cases = {c["case"]: c for c in base["cases"]}
    cand_cases = {c["case"]: c for c in cand["cases"]}
    common = sorted(base_cases.keys() & cand_cases.keys())
    all_ids = sorted(base_cases.keys() | cand_cases.keys())

    paired_clean_ids: list[str] = []
    excluded_cases: list[dict] = []
    for cid in all_ids:
        in_b = cid in base_cases
        in_c = cid in cand_cases
        if not in_c:
            excluded_cases.append({"case": cid, "reason": "baseline_only"})
            continue
        if not in_b:
            excluded_cases.append({"case": cid, "reason": "candidate_only"})
            continue
        b_ok = bool(base_cases[cid].get("clean_setup", True))
        c_ok = bool(cand_cases[cid].get("clean_setup", True))
        if not b_ok and not c_ok:
            excluded_cases.append({"case": cid, "reason": "both_unclean_setup"})
        elif not b_ok:
            excluded_cases.append({"case": cid, "reason": "baseline_unclean_setup"})
        elif not c_ok:
            excluded_cases.append({"case": cid, "reason": "candidate_unclean_setup"})
        else:
            paired_clean_ids.append(cid)

    b_paired = [base_cases[cid] for cid in paired_clean_ids]
    c_paired = [cand_cases[cid] for cid in paired_clean_ids]

    # Recompute Pillar B strictly over paired_clean_ids whenever raw contact rows + pro cells exist.
    b_fid_map = base["pillar_b_pro_fidelity"]
    c_fid_map = cand["pillar_b_pro_fidelity"]
    fidelity_paired_recomputed = len(excluded_cases) == 0
    if pro_cells is not None and pro_shas is not None and excluded_cases:
        b_raw_by_id = {c["case"]: c for c in (base_raw_cases or base["cases"])}
        c_raw_by_id = {c["case"]: c for c in (cand_raw_cases or cand["cases"])}
        if all("contact_rows" in b_raw_by_id.get(cid, {}) for cid in paired_clean_ids) and all(
            "contact_rows" in c_raw_by_id.get(cid, {}) for cid in paired_clean_ids
        ):
            b_raw_paired = [b_raw_by_id[cid] for cid in paired_clean_ids]
            c_raw_paired = [c_raw_by_id[cid] for cid in paired_clean_ids]
            b_fid_map = {
                "p1": _aggregate_side_fidelity(b_raw_paired, (1,), pro_cells, pro_shas),
                "p2": _aggregate_side_fidelity(b_raw_paired, (2,), pro_cells, pro_shas),
                "combined": _aggregate_side_fidelity(b_raw_paired, (1, 2), pro_cells, pro_shas),
            }
            c_fid_map = {
                "p1": _aggregate_side_fidelity(c_raw_paired, (1,), pro_cells, pro_shas),
                "p2": _aggregate_side_fidelity(c_raw_paired, (2,), pro_cells, pro_shas),
                "combined": _aggregate_side_fidelity(c_raw_paired, (1, 2), pro_cells, pro_shas),
            }
            fidelity_paired_recomputed = True

    sides = {}
    for side in ("p1", "p2", "combined"):
        b_s = b_fid_map[side]
        c_s = c_fid_map[side]
        b_ov = b_s["overall"]
        c_ov = c_s["overall"]
        b_mac = b_s.get("macro_fidelity") or {}
        c_mac = c_s.get("macro_fidelity") or {}
        b_cas = b_s.get("caster_spell_activation") or {}
        c_cas = c_s.get("caster_spell_activation") or {}
        b_pjs = b_ov.get("per_context_js_divergence_bits", b_ov["js_divergence_bits"])
        c_pjs = c_ov.get("per_context_js_divergence_bits", c_ov["js_divergence_bits"])
        b_mjs = b_ov.get("action_mix_jsd")
        c_mjs = c_ov.get("action_mix_jsd")
        sides[side] = {
            "js_divergence_bits": {
                "baseline": b_pjs,
                "candidate": c_pjs,
                "delta": _delta(c_pjs, b_pjs),
            },
            "per_context_js_divergence_bits": {
                "baseline": b_pjs,
                "candidate": c_pjs,
                "delta": _delta(c_pjs, b_pjs),
            },
            "action_mix_jsd": {
                "baseline": b_mjs,
                "candidate": c_mjs,
                "delta": _delta(c_mjs, b_mjs),
            },
            "macro_js_divergence_bits": {
                "baseline": b_mac.get("macro_js_divergence_bits"),
                "candidate": c_mac.get("macro_js_divergence_bits"),
                "delta": _delta(
                    c_mac.get("macro_js_divergence_bits"),
                    b_mac.get("macro_js_divergence_bits"),
                ),
            },
            "caster_red_gate_failures": {
                "baseline": b_cas.get("red_gate_failures") or [],
                "candidate": c_cas.get("red_gate_failures") or [],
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

    # Strictly recompute Pillar A, C, D, and anomalies from paired_clean_ids ONLY (D6).
    b_eng = _aggregate_engagement(b_paired)
    c_eng = _aggregate_engagement(c_paired)
    b_cbt = _aggregate_combat_quality(b_paired, clean_only=True)["overall"]
    c_cbt = _aggregate_combat_quality(c_paired, clean_only=True)["overall"]
    b_nc = _aggregate_noncombat_objectives(b_paired)
    c_nc = _aggregate_noncombat_objectives(c_paired)
    b_anom = _collect_anomalies(b_paired)
    c_anom = _collect_anomalies(c_paired)

    return {
        "baseline_label": base["label"],
        "candidate_label": cand["label"],
        "pro_fold": cand["leakage_audit"]["pro_fold"],
        "common_cases": len(common),
        "paired_clean_cases": len(paired_clean_ids),
        "excluded_cases": excluded_cases,
        "fidelity_paired_recomputed": fidelity_paired_recomputed,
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
            "raw_both_sides_engaged_rate": {
                "baseline": b_eng.get("raw_both_sides_engaged_rate"),
                "candidate": c_eng.get("raw_both_sides_engaged_rate"),
                "delta": _delta(
                    c_eng.get("raw_both_sides_engaged_rate"),
                    b_eng.get("raw_both_sides_engaged_rate"),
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
            "median_active_fight_pct": {
                "baseline": b_eng.get("median_active_fight_pct"),
                "candidate": c_eng.get("median_active_fight_pct"),
                "delta": _delta(
                    c_eng.get("median_active_fight_pct"),
                    b_eng.get("median_active_fight_pct"),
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
        "noncombat_objectives": {
            "baseline": b_nc,
            "candidate": c_nc,
        },
        "anomalies": {
            "baseline_flagged": b_anom.get("flagged_cases_count", 0),
            "candidate_flagged": c_anom.get("flagged_cases_count", 0),
            "baseline_red": b_anom.get("red_cases_count", 0),
            "candidate_red": c_anom.get("red_cases_count", 0),
            "baseline_counts": b_anom.get("counts_by_code") or {},
            "candidate_counts": c_anom.get("counts_by_code") or {},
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
        f"| Both sides actively engaged (all fronts) | {eng['cases_both_sides_engaged']}/{eng['cases_combat']} ({_fmt_pct(eng['both_sides_engaged_rate'])}) |",
        f"| Both sides raw local-order engaged (legacy) | {eng.get('cases_raw_both_sides_engaged', eng['cases_both_sides_engaged'])}/{eng['cases_combat']} ({_fmt_pct(eng.get('raw_both_sides_engaged_rate', eng['both_sides_engaged_rate']))}) |",
        f"| P1 front active engagement (raw) | {_fmt_pct(eng['p1_front_engagement_rate'])} ({_fmt_pct(eng.get('p1_raw_front_engagement_rate', eng['p1_front_engagement_rate']))}; {eng['fronts_total']} fronts) |",
        f"| P2 front active engagement (raw) | {_fmt_pct(eng['p2_front_engagement_rate'])} ({_fmt_pct(eng.get('p2_raw_front_engagement_rate', eng['p2_front_engagement_rate']))}; {eng['fronts_total']} fronts) |",
        f"| AFK / pure-flee front-sides flagged | {eng.get('afk_front_sides', 0)} AFK / {eng.get('flee_only_front_sides', 0)} flee-only |",
        f"| Median active fight time fraction (<25% clips) | {_fmt_pct(eng.get('median_active_fight_pct'))} ({eng.get('low_active_fight_cases', 0)}) |",
        f"| Median first local order loop (P1 / P2) | {eng['p1_median_first_local_order_loop']} / {eng['p2_median_first_local_order_loop']} |",
        f"| P1 median first weapon reset loop | {eng['p1_median_first_weapon_reset_loop']} |",
        f"| Distant route leakage rate (P1 / P2) | {_fmt_pct(eng['p1_distant_route_leakage_rate'])} / {_fmt_pct(eng['p2_distant_route_leakage_rate'])} |",
        "",
        "## Pillar B: Pro Behavioral Fidelity (P1 & P2 vs Held-Out Pros)",
        "",
        "Primary JSD/TV/KL are vote-weighted per-context averages (D3); ActionMix JSD is the merged marginal mix. Lower is closer to pros.",
        "",
        "| Side | Matched votes (cov) | Ctx Cov (small) | Per-Ctx JSD | ActionMix JSD | Macro JSD | Per-Ctx TV | Per-Ctx KL | Direct/Atk (bot / pro) | Kite 0-8t (bot / pro) | Ability % | Thrash/100L | Med APM |",
        "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    for side_key, label in (("p1", "P1"), ("p2", "P2"), ("combined", "Both")):
        s = report["pillar_b_pro_fidelity"][side_key]
        ov = s["overall"]
        mac = s.get("macro_fidelity") or {}
        ctx_cov_str = f"{_fmt_pct(ov.get('context_coverage'))} ({ov.get('small_sample_contexts', 0)})"
        lines.append(
            f"| {label} | {ov['matched_bot']['votes']:.1f} ({_fmt_pct(ov['vote_coverage'])}) | "
            f"{ctx_cov_str} | "
            f"{_fmt_num(ov.get('per_context_js_divergence_bits', ov['js_divergence_bits']), 4)} | "
            f"{_fmt_num(ov.get('action_mix_jsd'), 4)} | "
            f"{_fmt_num(mac.get('macro_js_divergence_bits'), 4)} | "
            f"{_fmt_num(ov.get('per_context_tv', ov['total_variation']), 4)} | "
            f"{_fmt_num(ov.get('per_context_kl', ov['kl_bot_to_pro_nats']), 3)} | "
            f"{_fmt_pct(ov['direct_to_attack_ratio']['bot_matched'])} / {_fmt_pct(ov['direct_to_attack_ratio']['pro_reweighted'])} | "
            f"{_fmt_pct(ov['kiting_share_0_to_8']['bot_matched'])} / {_fmt_pct(ov['kiting_share_0_to_8']['pro_reweighted'])} | "
            f"{_fmt_pct(s['ability_casting']['ability_cast_rate'])} | "
            f"{_fmt_num(s['command_thrash']['thrash_per_100_loops'], 2)} | "
            f"{_fmt_num(s['apm_realism']['median_replay_apm'], 1)} |"
        )

    # Per-Caster Spell Activation Table (P1 & P2) with RED gate on 0% expected casters.
    p1_cas = (report["pillar_b_pro_fidelity"]["p1"].get("caster_spell_activation") or {})
    p2_cas = (report["pillar_b_pro_fidelity"]["p2"].get("caster_spell_activation") or {})
    p1_by_key = {a["key"]: a for a in p1_cas.get("archetypes") or ()}
    p2_by_key = {a["key"]: a for a in p2_cas.get("archetypes") or ()}
    all_caster_keys = sorted(p1_by_key.keys() | p2_by_key.keys())
    if all_caster_keys:
        lines.extend(
            [
                "",
                "### Per-Caster Spell Activation Gate (P1 & P2)",
                "",
                "| Caster Archetype | P1 Drills Cast | P1 Casts | P1 Gate | P2 Drills Cast | P2 Casts | P2 Gate |",
                "| --- | ---: | ---: | :---: | ---: | ---: | :---: |",
            ]
        )
        for ck in all_caster_keys:
            a1 = p1_by_key.get(ck)
            a2 = p2_by_key.get(ck)
            lbl = (a1 or a2)["label"]
            p1_dc = f"{a1['drills_cast']}/{a1['drills_present']} ({_fmt_pct(a1['activation_rate'])})" if a1 else "-"
            p1_tc = str(a1["total_casts"]) if a1 else "-"
            p1_gt = "RED" if (a1 and a1["red_gate"]) else ("OK" if a1 else "-")
            p2_dc = f"{a2['drills_cast']}/{a2['drills_present']} ({_fmt_pct(a2['activation_rate'])})" if a2 else "-"
            p2_tc = str(a2["total_casts"]) if a2 else "-"
            p2_gt = "RED" if (a2 and a2["red_gate"]) else ("OK" if a2 else "-")
            lines.append(f"| {lbl} | {p1_dc} | {p1_tc} | {p1_gt} | {p2_dc} | {p2_tc} | {p2_gt} |")
        red_all = [f"P1:{x}" for x in p1_cas.get("red_gate_failures") or ()] + [
            f"P2:{x}" for x in p2_cas.get("red_gate_failures") or ()
        ]
        lines.append(
            f"- Caster spell gate: **{'PASS (0 collapsed archetypes)' if not red_all else 'RED (' + ', '.join(red_all) + ')'}**"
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

    nc = report.get("pillar_d_noncombat_objectives") or {}
    if nc.get("cases_total", 0) > 0:
        lines.extend(
            [
                "",
                "## Pillar D: Non-Combat & Specialized Objectives",
                "",
                f"- Verified pass (objective + pro-hygiene): **{nc['verified_passes']}/{nc['cases_total']}** (raw objective pass: {nc['raw_objective_passes']}/{nc['cases_total']}, hygiene pass: {nc['hygiene_passes']}/{nc['cases_total']}, mean score: {_fmt_num(nc['mean_objective_score'], 1)})",
                f"- Gate failures: zero-order={nc['zero_order_failures']}, repair-zero={nc['repair_zero_failures']}",
                "",
                "| Case | Mode | Score | P1 Orders | Repair | Reject % | Peak APM | Thrash % | Hygiene | Verified |",
                "| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | :---: | :---: |",
            ]
        )
        for nr in nc.get("rows") or ():
            lines.append(
                f"| {nr['case']} | {nr['scoring_mode']} | {nr['objective_score']:.1f} | "
                f"{nr['p1_accepted_orders']} | {nr['repair_orders_p1']} | "
                f"{_fmt_pct(nr['reject_rate'])} | {nr['peak_apm_60s']:.0f} | "
                f"{_fmt_pct(nr['thrash_rate'])} | {'PASS' if nr['hygiene_pass'] else 'FAIL'} | "
                f"{'PASS' if nr['verified_pass'] else 'FAIL'} |"
            )

    anom = report.get("anomaly_report") or {}
    if anom:
        lines.extend(
            [
                "",
                "## Automated Per-Clip Anomaly Report",
                "",
                f"- Flagged clips: **{anom.get('flagged_cases_count', 0)}/{anom.get('total_cases', 0)}** (RED visual sign-off required: **{anom.get('red_cases_count', 0)}**, total anomalies: {anom.get('total_anomalies', 0)})",
                f"- Counts by code: `{anom.get('counts_by_code', {})}`",
            ]
        )
        if anom.get("flagged_cases"):
            lines.extend(
                [
                    "",
                    "| Clip | Severity | Flags |",
                    "| --- | :---: | --- |",
                ]
            )
            for fc in anom["flagged_cases"]:
                desc = "; ".join(f"[{a['code']}] {a['detail']}" for a in fc["anomalies"])
                lines.append(f"| {fc['case']} | {fc['severity']} | {desc} |")

    lines.append("")
    return "\n".join(lines)


def render_compare_markdown(comp: dict) -> str:
    """Format a Before vs After side-by-side comparison table for BOTH P1 and P2."""
    excl = comp.get("excluded_cases") or []
    lines = [
        f"# Pro-Realism Comparison: {comp['baseline_label']} vs {comp['candidate_label']}",
        "",
        f"- Pro reference fold: **{comp['pro_fold']}** | Paired clean scenarios: **{comp.get('paired_clean_cases', comp['common_cases'])}** (common: {comp['common_cases']}, excluded: {len(excl)})",
        *(
            [
                "- Excluded from paired deltas: "
                + ", ".join(f"`{e['case']}` ({e['reason']})" for e in excl[:10])
                + (" ..." if len(excl) > 10 else "")
            ]
            if excl
            else []
        ),
        "",
        "## Engagement Validity (Before vs After)",
        "",
        "| Metric | Baseline | Candidate | Delta |",
        "| --- | ---: | ---: | ---: |",
    ]
    for key, label in (
        ("both_sides_engaged_rate", "Both sides actively engaged (all fronts)"),
        ("raw_both_sides_engaged_rate", "Both sides raw local-order engaged (legacy)"),
        ("p1_front_engagement_rate", "P1 front active engagement rate"),
        ("p2_front_engagement_rate", "P2 front active engagement rate"),
        ("median_active_fight_pct", "Median active fight time fraction"),
    ):
        row = comp["engagement"].get(key)
        if not row:
            continue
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
                    f"| {slabel} | Per-Ctx JSD (bits) | {_fmt_num(s['js_divergence_bits']['baseline'], 4)} | "
                    f"{_fmt_num(s['js_divergence_bits']['candidate'], 4)} | "
                    f"{_fmt_delta(s['js_divergence_bits']['delta'], 4)} | 0.0000 |"
                ),
                (
                    f"| {slabel} | ActionMix JSD (bits) | {_fmt_num((s.get('action_mix_jsd') or {}).get('baseline'), 4)} | "
                    f"{_fmt_num((s.get('action_mix_jsd') or {}).get('candidate'), 4)} | "
                    f"{_fmt_delta((s.get('action_mix_jsd') or {}).get('delta'), 4)} | 0.0000 |"
                ),
                (
                    f"| {slabel} | Macro JSD (bits) | {_fmt_num((s.get('macro_js_divergence_bits') or {}).get('baseline'), 4)} | "
                    f"{_fmt_num((s.get('macro_js_divergence_bits') or {}).get('candidate'), 4)} | "
                    f"{_fmt_delta((s.get('macro_js_divergence_bits') or {}).get('delta'), 4)} | 0.0000 |"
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
    an = comp.get("anomalies") or {}
    if an:
        lines.extend(
            [
                "## Automated Anomalies & Caster Spell Gate (Before vs After)",
                "",
                f"- Flagged clips: baseline **{an.get('baseline_flagged', 0)}** (RED: {an.get('baseline_red', 0)}) -> candidate **{an.get('candidate_flagged', 0)}** (RED: {an.get('candidate_red', 0)})",
                f"- P1 caster RED failures: baseline `{comp['pro_fidelity']['p1'].get('caster_red_gate_failures', {}).get('baseline', [])}` -> candidate `{comp['pro_fidelity']['p1'].get('caster_red_gate_failures', {}).get('candidate', [])}`",
                f"- P2 caster RED failures: baseline `{comp['pro_fidelity']['p2'].get('caster_red_gate_failures', {}).get('baseline', [])}` -> candidate `{comp['pro_fidelity']['p2'].get('caster_red_gate_failures', {}).get('candidate', [])}`",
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
        base_rep, base_raw = evaluate_run(
            [base_dir],
            pro_cells,
            pro_shas,
            args.pro_fold,
            splits_path=args.splits,
            workers=args.workers,
            control_arena=args.check_determinism,
            label=args.baseline_label or base_dir.name,
            return_raw_cases=True,
        )
        cand_rep, cand_raw = evaluate_run(
            [cand_dir],
            pro_cells,
            pro_shas,
            args.pro_fold,
            splits_path=args.splits,
            workers=args.workers,
            control_arena=args.alternate_arena or args.check_determinism,
            label=args.candidate_label or cand_dir.name,
            return_raw_cases=True,
        )
        payload = compare_reports(
            base_rep,
            cand_rep,
            pro_cells=pro_cells,
            pro_shas=pro_shas,
            base_raw_cases=base_raw,
            cand_raw_cases=cand_raw,
        )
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
