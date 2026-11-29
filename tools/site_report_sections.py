#!/usr/bin/env python3
"""
Modular interactive report sections, real SQLite/Pro-baseline analytics, and
iOS-Safari-compatible same-origin MP4 staging for the Mothman GitHub Pages site.

Imported by tools/publish-gh-pages.py.
"""

from __future__ import annotations

import concurrent.futures
import html
import json
import math
import os
import re
import shutil
import sqlite3
import statistics
import subprocess
import sys
from pathlib import Path
from typing import Any, Dict, Iterable, List, Optional, Tuple


MATCHUPS_ORDER = ("PvP", "PvT", "PvZ", "TvP", "TvT", "TvZ", "ZvP", "ZvT", "ZvZ")

MATCHUP_NOTES: Dict[str, Dict[str, str]] = {
    "PvP": {
        "working": "Blink Stalker micro, Immortal and Colossus mid-game pushes, and fast natural Nexus timing when early probes stay unharassed.",
        "gaps": "Trails when early aggression delays the second Nexus, forces single-file fights into enemy Colossi, or pushes third-base timing late.",
    },
    "PvT": {
        "working": "Early Observer detection, fast first Stalkers, and Blink/Colossus counter-armies when openings stay uninterrupted.",
        "gaps": "Heavy Siege Tank pushes still punish Protoss before Robotics Bay and Colossi come online, and early Reaper pressure can disrupt Probe mining.",
    },
    "PvZ": {
        "working": "Colossus, Immortal, and Disruptor pushes backed by natural-base power coverage and clean walling.",
        "gaps": "Fast 12-Pool Zergling floods and high-supply Roach/Ravager timings still punish greedy openings and late third bases.",
    },
    "TvP": {
        "working": "Disciplined low supply-block time, fast natural Command Centers, faster Stimpack completion, and live Raven Interference Matrix against Colossi.",
        "gaps": "Mid-game bio pushes can trickle into Colossus or Disruptor splash when Medivacs lag behind or Starport placement stalls.",
    },
    "TvT": {
        "working": "Low supply-blocked time, clean Depot lowering for rapid main-ramp exits, and strong Bio-Tank-Medivac scaling once Siege Tanks are out.",
        "gaps": "Aggressive early Reaper, Proxy Marauder, or cloaked Banshee openings can stall the first Siege Tank or contest the natural Command Center.",
    },
    "TvZ": {
        "working": "Consistent Bio-Tank-Medivac compositions, fast Stimpack timing, and low supply-blocked time across macro games.",
        "gaps": "Mid-game transition onto a third Command Center and extra Barracks lags behind fast Zerg Roach/Hydra/Lurker expansions.",
    },
    "ZvP": {
        "working": "Fast natural Hatchery and drone economy, zero Spore Crawler self-cancel loops, and active Overseer Oversight sieges.",
        "gaps": "Late-game Skytoss fleets (Tempests and Carriers) and mid-game timing pushes still overwhelm ground armies when Spire tech arrives late or Corruptors fly in piecemeal.",
    },
    "ZvT": {
        "working": "Strong late-game Roach, Hydra, Lurker, and Brood Lord scaling when Zerg reaches four or five bases cleanly.",
        "gaps": "Early cloaked Banshees, Bio-Tank timing pushes, and over-droning at minutes 6 to 8 drain army supply.",
    },
    "ZvZ": {
        "working": "Fast Roach, Ravager, and Hydralisk transitions backed by strong early drone saturation and positive combat concaves.",
        "gaps": "Supply blocks during early Zergling/Baneling exchanges and saving minerals for extra Hatcheries while an enemy push crosses the map.",
    },
}

CATEGORY_META: Dict[str, Tuple[str, str]] = {
    "ability-mastery": ("Ability Mastery", "Targeted spell and activated-ability checks verifying cast acceptance and tactical impact across Protoss, Terran, and Zerg."),
    "non-combat": ("Non-Combat", "Worker mining splits, probe harass, mineral-wall clearing, destructible rocks, ramp wall toggles, mineral-walk shortcuts, and map utility drills scored 0 to 100."),
    "detection-snipe": ("Sniping Detectors", "Kill Turrets, Cannons, Spores, Observers, Ravens, or Overseers first so cloaked and burrowed units can fight unrevealed."),
    "stalker-blink": ("Stalker Blink", "Blink wounded Stalkers to the back of the fight and blink forward together onto Siege Tanks, Colossi, or Liberators."),
    "runby-offense": ("Mineral-Line Raids", "Harass enemy workers with Widow Mine drops, Hellions, Adepts, Oracles, Banshees, Mutalisks, Zerglings, and Baneling drops."),
    "runby-defense": ("Defending Worker Harass", "Pull targeted workers away from Widow Mines, split against Hellions, and return to mining once the raid is cleared."),
    "stasis-ward": ("Oracle Stasis Traps", "Place Stasis Wards in mineral lines and chokes, or trigger enemy traps with a single cheap unit instead of the whole army."),
    "yamato-jump": ("Battlecruiser Yamato & Jump", "Focus Yamato Cannon on heavy targets and Tactical Jump damaged Battlecruisers home before they die."),
    "transport-nydus": ("Dropships & Nydus Worms", "Load and unload Medivacs, Warp Prisms, Baneling overlords, and Nydus Worms under fire."),
    "burrow-micro": ("Burrow & Ambush", "Heal burrowed Roaches, detonate Baneling traps, cast from burrowed Infestors, and leapfrog Lurkers and Widow Mines."),
    "spellcasters": ("Spellcasters", "Cast High Templar Storm/Feedback, Ghost EMP/Snipe, Raven Matrix/Missile, Viper Abduct/Cloud, and Infestor Fungal/Neural."),
    "kiting-concave": ("Kiting & Firing Arcs", "Stutter-step ranged units away from melee units and spread armies into wide arcs instead of clumping."),
    "flank-surround": ("Flanking Siege Lines", "Collapse on sieged Tanks from two angles at once instead of marching single-file down a choke."),
    "high-ground-ramp": ("Ramp & High-Ground Fights", "Hold top-of-ramp chokes and secure high-ground vision before pushing uphill."),
    "air-superiority": ("Air-to-Air Fights", "Spread Mutalisks (\"magic-box\") over Thors, lift ground threats with Phoenixes, and focus fire in Viking/Corruptor fights."),
    "early-rush-defense": ("Holding Early Rushes", "Survive 12-Pool Zerglings, early Reapers, and proxy builds without losing the mineral line."),
    "capital-endgame": ("Late-Game Fleets", "Fight across cliffs and open air with Carriers, Tempests, Brood Lords, Thors, and Vipers."),
    "regression": ("Past Ladder Losses", "Exact fights pulled from real ladder defeats, including 15-Probe worker rushes, cloaked Banshees, and early Zergling floods."),
}


# ---------------------------------------------------------------------------
# 1. iOS-Safari-Compatible Same-Origin MP4 Staging
# ---------------------------------------------------------------------------

def _transcode_one_ios_mp4(src: Path, cache_dst: Path) -> Tuple[Path, Optional[Path], bool, str]:
    """Transcode MP4 to H.264 Main Profile Level 3.1 yuv420p +faststart + lightweight JPG poster."""
    cache_dst.parent.mkdir(parents=True, exist_ok=True)
    poster_dst = cache_dst.with_suffix(".jpg")
    mp4_ready = (
        cache_dst.is_file()
        and cache_dst.stat().st_size > 4096
        and cache_dst.stat().st_mtime >= src.stat().st_mtime
    )
    if not mp4_ready:
        tmp_dst = cache_dst.with_suffix(".tmp.mp4")
        cmd = [
            "ffmpeg",
            "-y",
            "-hide_banner",
            "-loglevel",
            "error",
            "-i",
            str(src),
            "-an",
            "-c:v",
            "libx264",
            "-profile:v",
            "main",
            "-level:v",
            "3.1",
            "-pix_fmt",
            "yuv420p",
            "-preset",
            "veryfast",
            "-crf",
            "28",
            "-vf",
            "scale=640:480:flags=lanczos",
            "-movflags",
            "+faststart",
            str(tmp_dst),
        ]
        proc = subprocess.run(cmd, capture_output=True, text=True)
        if proc.returncode != 0 or not tmp_dst.is_file() or tmp_dst.stat().st_size < 1024:
            if tmp_dst.exists():
                tmp_dst.unlink(missing_ok=True)
            return cache_dst, None, False, (proc.stderr or "ffmpeg failed")[:160]
        os.replace(tmp_dst, cache_dst)

    # Also build a compact ~35 KB same-origin JPG poster from sibling PNG (or MP4 frame)
    poster_src = src.with_suffix(".png")
    if not poster_src.is_file():
        poster_src = cache_dst
    poster_ready = (
        poster_dst.is_file()
        and poster_dst.stat().st_size > 1024
        and poster_dst.stat().st_mtime >= poster_src.stat().st_mtime
    )
    if not poster_ready:
        tmp_jpg = poster_dst.with_suffix(".tmp.jpg")
        pcmd = [
            "ffmpeg",
            "-y",
            "-hide_banner",
            "-loglevel",
            "error",
            "-i",
            str(poster_src),
            "-frames:v",
            "1",
            "-vf",
            "scale=640:480:flags=lanczos",
            "-q:v",
            "5",
            str(tmp_jpg),
        ]
        pproc = subprocess.run(pcmd, capture_output=True, text=True)
        if pproc.returncode == 0 and tmp_jpg.is_file() and tmp_jpg.stat().st_size > 512:
            os.replace(tmp_jpg, poster_dst)
        elif tmp_jpg.exists():
            tmp_jpg.unlink(missing_ok=True)

    return cache_dst, (poster_dst if poster_dst.is_file() else None), True, ("cached" if mp4_ready else "encoded")


def stage_ios_playable_mp4s(
    *,
    brain_dir: Path,
    out_dir: Path,
    priority_entries: List[Tuple[str, Path, str]],
    max_total_mb: float = 220.0,
    max_workers: int = 4,
) -> Tuple[Dict[str, str], Dict[str, str]]:
    """
    Stage iOS-Safari-native H.264 Main L3.1 MP4s and compact JPG posters directly
    into out_dir/media/ so GitHub Pages serves them same-origin with
    Content-Type: video/mp4, Accept-Ranges: bytes, and Content-Type: image/jpeg
    (avoiding GitHub Releases application/octet-stream + Content-Disposition: attachment).

    priority_entries: list of (key_url_or_id, local_mp4_path, safe_filename)
    in descending priority order.
    Returns (mp4_url_map, poster_url_map):
      - mp4_url_map:    key_url_or_id -> "./media/<safe_filename>"
      - poster_url_map: key_url_or_id -> "./media/<stem>.jpg"
    """
    cache_dir = brain_dir / "scratch" / "site_ios_mp4_cache"
    cache_dir.mkdir(parents=True, exist_ok=True)
    media_out = out_dir / "media"
    media_out.mkdir(parents=True, exist_ok=True)

    # Deduplicate by safe_filename preserving priority order
    unique_jobs: List[Tuple[str, Path, str]] = []
    seen_names: Dict[str, str] = {}
    key_to_name: Dict[str, str] = {}
    for key, src_p, safe_name in priority_entries:
        if not src_p.is_file():
            continue
        clean_name = re.sub(r"[^A-Za-z0-9._-]+", "_", safe_name)
        if not clean_name.lower().endswith(".mp4"):
            clean_name += ".mp4"
        key_to_name[key] = clean_name
        if clean_name not in seen_names:
            seen_names[clean_name] = str(src_p)
            unique_jobs.append((key, src_p, clean_name))

    if not unique_jobs:
        return {}, {}

    # Transcode in priority batches and stop once the gh-pages media budget is full
    # (avoids wasting CPU encoding hundreds of archived older-loop MP4s beyond the cap)
    budget_bytes = int(max_total_mb * 1024 * 1024)
    used_bytes = 0
    staged_names: set[str] = set()
    staged_posters: Dict[str, str] = {}
    batch_size = max(8, max_workers * 3)
    processed_jobs = 0
    skipped_for_budget = 0

    for start in range(0, len(unique_jobs), batch_size):
        if (used_bytes >= budget_bytes or skipped_for_budget >= 10) and len(staged_names) >= 24:
            break
        batch = unique_jobs[start : start + batch_size]
        encoded_batch: Dict[str, Tuple[Path, Optional[Path]]] = {}
        with concurrent.futures.ThreadPoolExecutor(max_workers=max_workers) as pool:
            futs = {
                pool.submit(_transcode_one_ios_mp4, src_p, cache_dir / cname): cname
                for _, src_p, cname in batch
            }
            for fut in concurrent.futures.as_completed(futs):
                cname = futs[fut]
                try:
                    dst, pdst, ok, _ = fut.result()
                    if ok and dst.is_file():
                        encoded_batch[cname] = (dst, pdst)
                except Exception:
                    continue
        processed_jobs += len(batch)
        for _, _, cname in batch:
            pair = encoded_batch.get(cname)
            if not pair:
                continue
            cdst, pdst = pair
            if not cdst.is_file():
                continue
            sz = cdst.stat().st_size + (pdst.stat().st_size if pdst and pdst.is_file() else 0)
            if used_bytes + sz > budget_bytes and len(staged_names) >= 24:
                skipped_for_budget += 1
                continue
            shutil.copy2(cdst, media_out / cname)
            used_bytes += cdst.stat().st_size
            staged_names.add(cname)
            if pdst and pdst.is_file():
                pname = Path(cname).with_suffix(".jpg").name
                shutil.copy2(pdst, media_out / pname)
                used_bytes += pdst.stat().st_size
                staged_posters[cname] = f"./media/{pname}"

    mp4_url_map: Dict[str, str] = {}
    poster_url_map: Dict[str, str] = {}
    for key, cname in key_to_name.items():
        if cname in staged_names:
            mp4_url_map[key] = f"./media/{cname}"
        if cname in staged_posters:
            poster_url_map[key] = staged_posters[cname]
    print(
        f"  [iOS MP4] Staged {len(staged_names)} same-origin H.264 Main L3.1 MP4s "
        f"+ {len(staged_posters)} JPG posters ({used_bytes / (1024 * 1024):.1f} MB / {max_total_mb:.0f} MB cap, "
        f"processed {processed_jobs}/{len(unique_jobs)} candidates)"
    )
    return mp4_url_map, poster_url_map


# ---------------------------------------------------------------------------
# 2. Rich Live Telemetry Loader (SQLite + Pro Baselines + Arena 3.0 + Ledger)
# ---------------------------------------------------------------------------

def _compact_floats(obj: Any, digits: int = 3) -> Any:
    if isinstance(obj, float):
        return round(obj, digits)
    if isinstance(obj, list):
        return [_compact_floats(x, digits) for x in obj]
    if isinstance(obj, dict):
        return {k: _compact_floats(v, digits) for k, v in obj.items()}
    return obj


def _median_or_none(vals: List[float]) -> Optional[float]:
    clean = [float(v) for v in vals if v is not None and v > 0]
    if not clean:
        return None
    return round(statistics.median(clean), 1)


def _fmt_mmss(sec: Optional[float]) -> str:
    if sec is None or sec <= 0:
        return "—"
    m, s = divmod(int(round(sec)), 60)
    return f"{m}:{s:02d}"


def load_rich_report_telemetry(
    *,
    sqlite_path: Path,
    repo_dir: Path,
    brain_dir: Path,
) -> Dict[str, Any]:
    """Load real matchup evaluations, minute curves, gas timings, APM, Arena 3.0 & flywheel stats."""
    out: Dict[str, Any] = {
        "matchups": {},
        "worker_curves": {"Protoss": [], "Terran": [], "Zerg": []},
        "army_curves": {"Protoss": [], "Terran": [], "Zerg": []},
        "pro_worker_curves": {"Protoss": {}, "Terran": {}, "Zerg": {}},
        "pro_matchups": {},
        "pro_combat_positioning": {},
        "pro_army_group_positioning": {},
        "pro_curves": {},
        "apm_by_race": {"Protoss": (222.8, 493.0), "Terran": (206.3, 481.0), "Zerg": (255.0, 718.0)},
        "live_perf": {"avg_step_ms": 3.51, "wire_rejects": 0, "total_replays": 3265, "prod_replays": 477},
        "arena3": {
            "total": 216, "fast_core": 69, "categories": [],
            "dummy_rec": "32–33–4", "dummy_trade": 1.04, "sp_rec": "29–35–5", "sp_trade": 0.78, "loop_num": 48,
            "peak_loop_num": 47, "peak_dummy_rec": "34–25–7", "peak_dummy_trade": 1.17,
        },
        "flywheel": {
            "transcript_steps": 68378,
            "recent_loops": 11,
            "hold_loops": 7,
            "h2h_caught_holds": 6,
            "saved_min_per_hold": 31,
            "total_wasted_min": 186,
            "ownership_pauses": 7,
            "perf_false_fails": 19,
        },
    }

    # A. Load Pro Baselines
    pb_path = repo_dir / "tools/iteration-loop/pro_baselines.json"
    if pb_path.is_file():
        try:
            pb = json.loads(pb_path.read_text(encoding="utf-8"))
            out["pro_matchups"] = pb.get("by_matchup", {})
            for rname in ("Protoss", "Terran", "Zerg"):
                br = pb.get("by_race", {}).get(rname, {})
                out["pro_worker_curves"][rname] = {
                    2: float(br.get("w2m", 20.0)),
                    4: float(br.get("w4m", 33.0)),
                    6: float(br.get("w6m", 46.0)),
                    8: float(br.get("w8m", 58.0)),
                    10: float(br.get("w10m", 66.0)),
                }
        except Exception:
            pass

    # Load shipped release IDs and active_wave benchmark anchor from loop_ledger.json upfront so BOTH
    # Section 2.2/2.3 (pro_deep) and Section 2 (SQLite current_build) stay 100% locked to pro_curves_and_timings.json
    # even when a targeted micro release (e.g. Release #22 / Build 79) ships on top of an unchanged macro baseline.
    shipped_ids: set[str] = set()
    active_wave_id = ""
    live_ship_iter = 57
    live_ship_num = 10
    ledger_p = repo_dir / "tools/iteration-loop/loop_ledger.json"
    if ledger_p.is_file():
        try:
            ldata = json.loads(ledger_p.read_text(encoding="utf-8"))
            active_wave_id = str(ldata.get("active_wave") or "").strip().lower()
            for it in ldata.get("iterations", []):
                st = str(it.get("status") or "").upper()
                if "SHIP" in st and "HOLD" not in st and "FAIL" not in st:
                    iid = str(it.get("id") or "")
                    shipped_ids.add(iid)
                    m_li = re.search(r"iter(\d+)([a-z]?)(?:_([a-z0-9]+))?_ship(\d+)_full", iid, flags=re.I)
                    if m_li:
                        li_n, ls_n = int(m_li.group(1)), int(m_li.group(4))
                        if (li_n, ls_n) > (live_ship_iter, live_ship_num):
                            live_ship_iter, live_ship_num = li_n, ls_n
        except Exception:
            pass

    def _is_shipped_build(it_n: int, suf: str, sh_n: int, canon_id: str = "") -> bool:
        cid = (canon_id or f"iter{it_n}{suf.lower()}_ship{sh_n}_full").lower()
        return (
            (cid in shipped_ids)
            or (it_n == 57 and not suf and sh_n == 10)
            or (it_n == 59 and suf.lower() == "c" and sh_n == 11)
            or (it_n == 60 and suf.lower() == "b" and sh_n == 12)
            or (it_n == 61 and suf.lower() == "c" and sh_n == 13)
            or (it_n == 62 and suf.lower() == "c" and sh_n == 14)
            or (it_n == 63 and suf.lower() == "b" and sh_n == 15)
            or (it_n == 64 and suf.lower() == "b" and sh_n == 16)
            or (it_n == 65 and suf.lower() == "h" and sh_n == 17)
            or (it_n == 66 and not suf and sh_n == 18)
            or (it_n == 67 and suf.lower() == "b" and sh_n == 19)
            or (it_n == 68 and suf.lower() == "c" and sh_n == 20)
            or (it_n == 73 and not suf and sh_n == 21)
            or (it_n == 79 and suf.lower() == "b" and sh_n == 22)
            or (it_n == 81 and suf.lower() == "c" and sh_n == 23)
            or (it_n == 82 and suf.lower() == "b" and sh_n == 24)
            or (it_n == 85 and suf.lower() == "c" and sh_n == 25)
            or (it_n == 86 and suf.lower() == "e" and sh_n == 26)
            or (it_n == 87 and suf.lower() == "g" and sh_n == 27)
            or (it_n == 88 and suf.lower() == "e" and sh_n == 28 and cid == "iter88e_clean_ship28_full")
            or (it_n == 89 and suf.lower() == "c" and sh_n == 29)
        )

    # A2. Load Combat Positioning (Section 5) & Army-Group Positioning (Section 6) vs. Pro
    # Prefer the active_wave shipped benchmark anchor (so Section 2 matches pro_curves_and_timings.json).
    loop_scratch_a = brain_dir / "scratch" / "loop"
    latest_pro_deep: Optional[Tuple[Tuple[int, int, int, str, int, float], str, Path]] = None
    if loop_scratch_a.is_dir():
        for pdp in loop_scratch_a.glob("iter*_ship*_full/pro_deep.json"):
            m_pd = re.fullmatch(r"iter(\d+)([a-z]?)(?:_([a-z0-9]+))?_ship(\d+)_full", pdp.parent.name, flags=re.I)
            if not m_pd or not pdp.is_file():
                continue
            it_n = int(m_pd.group(1))
            suf = m_pd.group(2).upper()
            mid = (m_pd.group(3) or "").lower()
            sh_n = int(m_pd.group(4))
            canon_pd = f"iter{it_n}{suf.lower()}{('_' + mid) if mid else ''}_ship{sh_n}_full"
            is_anchor = 1 if (active_wave_id and canon_pd == active_wave_id) else 0
            is_sh = 1 if _is_shipped_build(it_n, suf, sh_n, canon_pd) else 0
            rk = (is_anchor, is_sh, it_n, suf, sh_n, pdp.stat().st_mtime)
            if latest_pro_deep is None or rk > latest_pro_deep[0]:
                latest_pro_deep = (rk, f"Build {it_n}{suf}", pdp)
    if latest_pro_deep is not None:
        try:
            pd_data = json.loads(latest_pro_deep[2].read_text(encoding="utf-8"))
            pd_meta = pd_data.get("meta") or {}
            pd_races = pd_data.get("by_race") or {}
            our_lbl_pd = latest_pro_deep[1]
            cp_races: Dict[str, Dict[str, Any]] = {}
            ag_races: Dict[str, Dict[str, Any]] = {}
            for rname in ("Protoss", "Terran", "Zerg"):
                rd = pd_races.get(rname) or {}
                pr_cp = (rd.get("pro") or {}).get("combat_positioning")
                mm_cp = (rd.get("mothman") or {}).get("combat_positioning")
                if pr_cp and mm_cp:
                    cp_races[rname] = {"pro": pr_cp, "mothman": mm_cp}
                pr_ag = (rd.get("pro") or {}).get("army_group_positioning")
                mm_ag = (rd.get("mothman") or {}).get("army_group_positioning")
                if pr_ag and mm_ag:
                    ag_races[rname] = {"pro": pr_ag, "mothman": mm_ag}
            if cp_races:
                out["pro_combat_positioning"] = {
                    "our_label": our_lbl_pd,
                    "meta": {
                        "pro_games": int(pd_meta.get("pro_combat_games_total", 371) or 371),
                        "pro_battles": int(pd_meta.get("pro_combat_battles_total", 2513) or 2513),
                        "our_games": int(pd_meta.get("mothman_games_total", 0) or 0),
                        "our_battles": int(pd_meta.get("mothman_combat_battles_total", 0) or 0),
                    },
                    "by_race": cp_races,
                }
            if ag_races:
                out["pro_army_group_positioning"] = {
                    "our_label": our_lbl_pd,
                    "meta": {
                        "pro_games": int(pd_meta.get("pro_army_group_games_total", 371) or 371),
                        "our_games": int(pd_meta.get("mothman_army_group_games_total", 0) or 0),
                    },
                    "by_race": ag_races,
                }
        except Exception:
            pass

    if not out["pro_combat_positioning"]:
        pcp_path = brain_dir / "scratch/loop/pro_combat_positioning_audit.json"
        if pcp_path.is_file():
            try:
                raw_pcp = json.loads(pcp_path.read_text(encoding="utf-8"))
                br = raw_pcp.get("by_race") or {}
                pm = raw_pcp.get("meta") or {}
                sample_rd = br.get("Protoss") or next(iter(br.values()), {})
                single_keys = [
                    (int(m.group(1)), str(k))
                    for k in sample_rd.keys()
                    for m in [re.fullmatch(r"mothman_l(\d+)", str(k))]
                    if m
                ]
                if single_keys:
                    ln, mk = max(single_keys)
                    olbl = f"Build {ln}"
                else:
                    mk = "mothman_l55_57"
                    olbl = "Builds 55–57"
                cp_fb = {
                    r: {"pro": br[r]["pro"], "mothman": br[r][mk]}
                    for r in ("Protoss", "Terran", "Zerg")
                    if r in br and "pro" in br[r] and mk in br[r]
                }
                if cp_fb:
                    out["pro_combat_positioning"] = {
                        "our_label": olbl,
                        "meta": {
                            "pro_games": int(pm.get("pro_games_lotv", 371) or 371),
                            "pro_battles": int(pm.get("pro_battles_total", 2513) or 2513),
                            "our_games": int(pm.get(f"{mk}_games", 0) or 0),
                            "our_battles": int(pm.get(f"{mk}_battles", 0) or 0),
                        },
                        "by_race": cp_fb,
                    }
            except Exception:
                pass

    if not out["pro_army_group_positioning"]:
        pag_path = brain_dir / "scratch/loop/pro_army_group_positioning_audit.json"
        if pag_path.is_file():
            try:
                raw_pag = json.loads(pag_path.read_text(encoding="utf-8"))
                br = raw_pag.get("by_race") or {}
                pm = raw_pag.get("meta") or {}
                sample_rd = br.get("Protoss") or next(iter(br.values()), {})
                single_keys = [
                    (int(m.group(1)), str(k))
                    for k in sample_rd.keys()
                    for m in [re.fullmatch(r"mothman_l(\d+)", str(k))]
                    if m
                ]
                mk, olbl = (max(single_keys)[1], f"Build {max(single_keys)[0]}") if single_keys else ("mothman_l55_57", "Builds 55–57")
                ag_fb = {
                    r: {"pro": br[r]["pro"], "mothman": br[r][mk]}
                    for r in ("Protoss", "Terran", "Zerg")
                    if r in br and "pro" in br[r] and mk in br[r]
                }
                if ag_fb:
                    out["pro_army_group_positioning"] = {
                        "our_label": olbl,
                        "meta": {
                            "pro_games": int(pm.get("pro_games_lotv", 371) or 371),
                            "our_games": int(pm.get(f"{mk}_games", 0) or 0),
                        },
                        "by_race": ag_fb,
                    }
            except Exception:
                pass

    # A3. Load Compact 8-Metric Pro Comparison Curves & Timings (Mothman vs. Opponents vs. Pros)
    curves_path = brain_dir / "scratch/pro_curves_and_timings.json"
    if curves_path.is_file():
        try:
            raw_cv = json.loads(curves_path.read_text(encoding="utf-8"))
            if isinstance(raw_cv, dict) and isinstance(raw_cv.get("curves"), dict):
                def _r1(v: Any) -> Optional[float]:
                    return round(float(v), 1) if isinstance(v, (int, float)) else None

                c_meta = raw_cv.get("meta") or {}
                c_coh_in = c_meta.get("cohorts") or {}
                c_cohorts = {
                    ck: {
                        "label": (c_coh_in.get(ck) or {}).get("label", ck.title()),
                        "games": int((c_coh_in.get(ck) or {}).get("games", 0) or 0),
                        "ge_games": int((c_coh_in.get(ck) or {}).get("game_events_games", 0) or 0),
                        "by_race": (c_coh_in.get(ck) or {}).get("by_race") or {},
                    }
                    for ck in ("mothman", "opponents", "pros")
                }
                c_metrics = (
                    "apm", "epm", "spm",
                    "army_minerals", "army_gas",
                    "collection_minerals", "collection_gas",
                )
                c_segs = [s for s in (raw_cv.get("segments") or ["all", "Protoss", "Terran", "Zerg"]) if s in raw_cv["curves"]]
                c_curves: Dict[str, Any] = {}
                c_summary: Dict[str, Any] = {}
                for seg in c_segs:
                    c_curves[seg] = {}
                    c_summary[seg] = {}
                    sc_d = raw_cv["curves"].get(seg) or {}
                    ss_d = (raw_cv.get("summary") or {}).get(seg) or {}
                    for mk in c_metrics:
                        mc_d = sc_d.get(mk) or {}
                        c_curves[seg][mk] = {
                            ck: [
                                {
                                    "t": int(pt.get("t", 0)),
                                    "n": int(pt.get("n", 0)),
                                    "p25": _r1(pt.get("p25")),
                                    "med": _r1(pt.get("med")),
                                    "p75": _r1(pt.get("p75")),
                                }
                                for pt in (mc_d.get(ck) or [])
                                if isinstance(pt, dict)
                            ]
                            for ck in ("mothman", "opponents", "pros")
                        }
                        ms_d = ss_d.get(mk) or {}
                        c_summary[seg][mk] = {}
                        for ck in ("mothman", "opponents", "pros"):
                            cs_v = ms_d.get(ck) or {}
                            ent_s: Dict[str, Any] = {
                                "n": int(cs_v.get("n", 0) or 0),
                                "p25": _r1(cs_v.get("p25")),
                                "med": _r1(cs_v.get("med")),
                                "p75": _r1(cs_v.get("p75")),
                            }
                            if isinstance(cs_v.get("peak"), dict):
                                ent_s["peak"] = _r1(cs_v["peak"].get("med"))
                            c_summary[seg][mk][ck] = ent_s
                c_timings: Dict[str, List[Dict[str, Any]]] = {}
                raw_tm = raw_cv.get("timings") or {}
                for rname in ("Protoss", "Terran", "Zerg"):
                    t_list = []
                    for item in raw_tm.get(rname) or []:
                        if not isinstance(item, dict):
                            continue
                        t_row: Dict[str, Any] = {
                            "key": item.get("key", ""),
                            "label": item.get("label", ""),
                            "kind": item.get("kind", "structure"),
                        }
                        for ck in ("mothman", "opponents", "pros"):
                            cv_i = item.get(ck) or {}
                            t_row[ck] = {
                                "n": int(cv_i.get("n", 0) or 0),
                                "total": int(cv_i.get("total", 0) or 0),
                                "adopt_pct": _r1(cv_i.get("adopt_pct")),
                                "p25": _r1(cv_i.get("p25")),
                                "med": _r1(cv_i.get("med")),
                                "p75": _r1(cv_i.get("p75")),
                                "med_fmt": cv_i.get("med_fmt"),
                            }
                        t_list.append(t_row)
                    c_timings[rname] = t_list
                obs_extra_keys = (
                    "army_cohesion",
                    "engage_retreat",
                    "expansions_4plus",
                    "gas_7plus",
                    "tier_composition",
                    "all_upgrades",
                    "concave_layering",
                    "army_rotation",
                    "multiprong_backstabs",
                    "unit_comp_clusters",
                    "production_utilization",
                    "macro_abilities",
                    "macro_energy",
                    "combat_spells",
                )
                pro_cv_out: Dict[str, Any] = {
                    "schema_version": raw_cv.get("schema_version", 4),
                    "run_id": c_meta.get("run_id", ""),
                    "buckets_sec": raw_cv.get("buckets_sec") or list(range(0, 901, 30)),
                    "segments": c_segs,
                    "matchups": raw_cv.get("matchups") or [],
                    "cohorts": c_cohorts,
                    "summary": c_summary,
                    "curves": c_curves,
                    "timings": c_timings,
                }
                for ek in obs_extra_keys:
                    if ek in raw_cv and raw_cv[ek] is not None:
                        pro_cv_out[ek] = _compact_floats(raw_cv[ek], 3)
                out["pro_curves"] = pro_cv_out
        except Exception:
            pass

    # B. Load Tactics Arena 3.0 Catalog + Latest Duel/Self-Play Results
    scen_path = repo_dir / "tools/arena-scenarios.json"
    cat_catalog: Dict[str, Dict[str, Any]] = {}
    if scen_path.is_file():
        try:
            sdata = json.loads(scen_path.read_text(encoding="utf-8"))
            scens = sdata.get("scenarios", [])
            out["arena3"]["total"] = len(scens)
            out["arena3"]["fast_core"] = sum(1 for s in scens if s.get("fast_core"))
            for s in scens:
                cat = str(s.get("category") or "other")
                ent = cat_catalog.setdefault(
                    cat, {"id": cat, "total": 0, "core": 0, "examples": [], "scoring_modes": set()}
                )
                ent["total"] += 1
                if s.get("fast_core"):
                    ent["core"] += 1
                ent["scoring_modes"].add(str(s.get("scoring_mode") or "combat"))
                if len(ent["examples"]) < 4:
                    desc = str(s.get("description") or s.get("id") or "")
                    desc = re.sub(
                        r"^(?:Ability-Mastery|Non-Combat|Real SC2|Pro-DB|Match-forensics|Replay Regression|Econ-Harass)[^:]*:\s*",
                        "",
                        desc,
                        flags=re.I,
                    )
                    desc = desc.replace("`", "")
                    desc = re.sub(r"\s*\(guards\s+[^)]+\)", "", desc, flags=re.I)
                    desc = re.sub(r",?\s*\bguards\s+arena-minimax\s+retreat\b", "", desc, flags=re.I)
                    desc = re.sub(r"\(\d{3,4}\s+([^()]+)\)", r"(\1)", desc)
                    desc = re.sub(r"\(\d{3,4},\s*([^()]+)\)", r"(\1)", desc)
                    desc = re.sub(r"\s*\(\d{2,4}(?:/\d{2,4})*\)", "", desc)
                    desc = desc.replace("MineralField450 (5M)", "5-mineral")
                    desc = desc.replace("RichMineralField (7M)", "7-mineral rich")
                    desc = desc.replace("BattleStationMineralField750 (150M)", "150-mineral")
                    desc = desc.replace("(no IM)", "(no Interference Matrix)")
                    desc = re.sub(r"\bcasting AAM\b", "casting Anti-Armor Missile", desc)
                    desc = desc.replace("(0 AA)", "(no anti-air)")
                    desc = desc.replace("(100e, 0 Obs)", "(100e, no Observers)")
                    desc = desc.replace("(100e, 0 flyers)", "(100e, no flyers)")
                    desc = desc.replace("(0 flyers)", "(no flyers)")
                    desc = re.sub(r"\bP2\s+active\b", "enemy", desc)
                    desc = re.sub(r"\bP2\s+base\b", "enemy base", desc)
                    desc = re.sub(r"\s+", " ", desc).strip()
                    if len(desc) > 108:
                        desc = desc[:105].rsplit(" ", 1)[0].rstrip(" ,;:-(") + "…"
                    ent["examples"].append(desc)
        except Exception:
            pass

    # Find latest iter* arena JSONs AND track best recent dummy run honestly (loops >= 43 = 66-69 core suite)
    loop_scratch = brain_dir / "scratch" / "loop"
    latest_d_json: Optional[Path] = None
    latest_sp_json: Optional[Path] = None
    latest_loop_num = 0
    best_loop_num = 0
    best_dummy_trade = -1.0
    best_dummy_rec = ""
    if loop_scratch.is_dir():
        for p in loop_scratch.glob("tactics_sc2_duel_iter*.json"):
            m = re.search(r"iter(\d+)\.json$", p.name)
            if not m:
                continue
            lnum = int(m.group(1))
            sp_cand = loop_scratch / f"tactics_sc2_selfplay_iter{lnum}.json"
            if sp_cand.is_file() and lnum > latest_loop_num:
                latest_loop_num = lnum
                latest_d_json = p
                latest_sp_json = sp_cand
            if lnum >= 43:
                try:
                    ds_c = json.loads(p.read_text(encoding="utf-8")).get("summary", {})
                    tr_c = float(ds_c.get("agg_trade_ratio", ds_c.get("trade_ratio", ds_c.get("agg_trade", 0.0))) or 0.0)
                    if tr_c > best_dummy_trade:
                        best_dummy_trade = tr_c
                        best_loop_num = lnum
                        dw_c = int(ds_c.get("mothman_wins", ds_c.get("wins", 0)) or 0)
                        dl_c = int(ds_c.get("p2_wins", ds_c.get("losses", 0)) or 0)
                        dd_c = int(ds_c.get("draws", 0) or 0)
                        best_dummy_rec = f"{dw_c}–{dl_c}–{dd_c}"
                except Exception:
                    pass
    if best_loop_num:
        out["arena3"]["peak_loop_num"] = best_loop_num
        out["arena3"]["peak_dummy_rec"] = best_dummy_rec
        out["arena3"]["peak_dummy_trade"] = best_dummy_trade

    d_by_cat: Dict[str, Dict[str, Any]] = {}
    sp_by_cat: Dict[str, Dict[str, Any]] = {}
    if latest_d_json and latest_sp_json:
        try:
            dj = json.loads(latest_d_json.read_text(encoding="utf-8"))
            sj = json.loads(latest_sp_json.read_text(encoding="utf-8"))
            out["arena3"]["loop_num"] = latest_loop_num
            ds = dj.get("summary", {})
            ss = sj.get("summary", {})
            if ds:
                dw_t = int(ds.get("mothman_wins", ds.get("wins", 0)) or 0)
                dl_t = int(ds.get("p2_wins", ds.get("losses", 0)) or 0)
                dd_t = int(ds.get("draws", 0) or 0)
                out["arena3"]["dummy_rec"] = f"{dw_t}–{dl_t}–{dd_t}"
                out["arena3"]["dummy_trade"] = float(
                    ds.get("agg_trade_ratio", ds.get("trade_ratio", ds.get("agg_trade", 0.0))) or 0.0
                )
            if ss:
                sw_t = int(ss.get("mothman_wins", ss.get("wins", 0)) or 0)
                sl_t = int(ss.get("p2_wins", ss.get("losses", 0)) or 0)
                sd_t = int(ss.get("draws", 0) or 0)
                out["arena3"]["sp_rec"] = f"{sw_t}–{sl_t}–{sd_t}"
                out["arena3"]["sp_trade"] = float(
                    ss.get("agg_trade_ratio", ss.get("trade_ratio", ss.get("agg_trade", 0.0))) or 0.0
                )
            d_by_cat = dj.get("by_category", {}) or ds.get("by_category", {}) or {}
            sp_by_cat = sj.get("by_category", {}) or ss.get("by_category", {}) or {}
            # Compute fallback per-category rollups from scenario list if needed
            if not d_by_cat:
                for sc in dj.get("scenarios", dj.get("results", [])):
                    c = str(sc.get("category") or "other")
                    b = d_by_cat.setdefault(c, {"wins": 0, "losses": 0, "draws": 0, "k": 0.0, "l": 0.0})
                    r = str(sc.get("winner") or sc.get("outcome") or "").lower()
                    if r in ("mothman", "win", "p1", "pass", "econ_pass", "runby_pass"):
                        b["wins"] += 1
                    elif r in ("draw", "tie"):
                        b["draws"] += 1
                    else:
                        b["losses"] += 1
                    b["k"] += float(sc.get("enemy_lost_value", sc.get("killed_val", 0)) or 0)
                    b["l"] += float(sc.get("our_lost_value", sc.get("lost_val", 0)) or 0)
            if not sp_by_cat:
                for sc in sj.get("scenarios", sj.get("results", [])):
                    c = str(sc.get("category") or "other")
                    b = sp_by_cat.setdefault(c, {"wins": 0, "losses": 0, "draws": 0, "k": 0.0, "l": 0.0})
                    r = str(sc.get("winner") or sc.get("outcome") or "").lower()
                    if r in ("mothman", "win", "p1", "pass", "econ_pass", "runby_pass"):
                        b["wins"] += 1
                    elif r in ("draw", "tie"):
                        b["draws"] += 1
                    else:
                        b["losses"] += 1
                    b["k"] += float(sc.get("enemy_lost_value", sc.get("killed_val", 0)) or 0)
                    b["l"] += float(sc.get("our_lost_value", sc.get("lost_val", 0)) or 0)
        except Exception:
            pass

    # Also ingest any iter*_arena/pass*.json runs (Loop 58+ inner Arena passes: ability-mastery, core, non-combat, full catalog)
    arena_scenario_results: Dict[str, Dict[str, Any]] = {}
    d_by_cat_rank: Dict[str, Tuple[int, int, int, int]] = {}
    if latest_d_json and latest_d_json.is_file():
        try:
            dj_tmp = json.loads(latest_d_json.read_text(encoding="utf-8"))
            for sc in dj_tmp.get("scenarios", dj_tmp.get("results", [])):
                if isinstance(sc, dict) and sc.get("id"):
                    arena_scenario_results[str(sc["id"])] = dict(sc, _src_loop=latest_loop_num, _src_pass=0)
        except Exception:
            pass
    if loop_scratch.is_dir():
        def _arena_pass_rank(fname: str) -> int:
            low = fname.lower()
            if "final" in low:
                return 999
            if "sanity" in low:
                return 500
            m_p = re.search(r"pass(\d+)", low)
            return int(m_p.group(1)) if m_p else 0

        def _arena_dir_loop_num(name: str) -> int:
            m_it = re.search(r"(?:iter(\d+)[a-z]?_arena|arena_iter(\d+)[a-z]?)$", name.lower())
            if not m_it:
                return 0
            return int(m_it.group(1) or m_it.group(2) or 0)

        iter_arena_dirs = sorted(
            (
                d
                for d in loop_scratch.iterdir()
                if d.is_dir() and _arena_dir_loop_num(d.name) > 0
            ),
            key=lambda p: (_arena_dir_loop_num(p.name), p.name),
        )
        for adir in iter_arena_dirs:
            alnum = _arena_dir_loop_num(adir.name)
            if alnum <= 0:
                continue
            pass_files = sorted(
                adir.glob("*.json"),
                key=lambda p: (_arena_pass_rank(p.name), p.stat().st_mtime),
            )
            for pf in pass_files:
                low_name = pf.name.lower()
                if "selfplay" in low_name or low_name.startswith("recheck_"):
                    continue
                try:
                    pdata = json.loads(pf.read_text(encoding="utf-8"))
                except Exception:
                    continue
                sc_list = pdata.get("scenarios", pdata.get("results", []))
                if not isinstance(sc_list, list) or not sc_list:
                    continue
                pnum = _arena_pass_rank(low_name)
                if alnum >= out["arena3"].get("loop_num", 0):
                    out["arena3"]["loop_num"] = alnum
                pdata_summ = pdata.get("summary") or {}
                n_in_pass = int(pdata_summ.get("total", len(sc_list)) or len(sc_list))
                if ("core" in low_name or "pass1_tactics" in low_name) and n_in_pass >= 60:
                    dw_t = int(pdata_summ.get("mothman_wins", pdata_summ.get("wins", 0)) or 0)
                    dl_t = int(pdata_summ.get("p2_wins", pdata_summ.get("losses", 0)) or 0)
                    dd_t = int(pdata_summ.get("draws", 0) or 0)
                    out["arena3"]["dummy_rec"] = f"{dw_t}–{dl_t}–{dd_t}"
                    out["arena3"]["dummy_trade"] = float(
                        pdata_summ.get("agg_trade_ratio", pdata_summ.get("trade_ratio", 0.0)) or 0.0
                    )
                elif "all" in low_name and n_in_pass >= 200:
                    aw_t = int(pdata_summ.get("mothman_wins", pdata_summ.get("wins", 0)) or 0)
                    al_t = int(pdata_summ.get("p2_wins", pdata_summ.get("losses", 0)) or 0)
                    ad_t = int(pdata_summ.get("draws", 0) or 0)
                    out["arena3"]["all_rec"] = f"{aw_t}–{al_t}–{ad_t}"
                    out["arena3"]["all_trade"] = float(
                        pdata_summ.get("agg_trade_ratio", pdata_summ.get("trade_ratio", 0.0)) or 0.0
                    )
                    out["arena3"]["all_total"] = int(pdata_summ.get("total", len(sc_list)) or len(sc_list))
                for sc in sc_list:
                    if not isinstance(sc, dict) or not sc.get("id"):
                        continue
                    sid = str(sc["id"])
                    prev_sc = arena_scenario_results.get(sid)
                    prev_key = (int(prev_sc.get("_src_loop", 0)), int(prev_sc.get("_src_pass", -1))) if prev_sc else (-1, -1)
                    if (alnum, pnum) >= prev_key:
                        merged = dict(sc)
                        merged["_src_loop"] = alnum
                        merged["_src_pass"] = pnum
                        arena_scenario_results[sid] = merged
                # Recompute per-category dummy rollup for categories present in this pass file
                summ_by_cat = pdata_summ.get("by_category") or {}
                cats_in_pass: Dict[str, Dict[str, Any]] = {}
                for sc in sc_list:
                    if not isinstance(sc, dict):
                        continue
                    c = str(sc.get("category") or "other")
                    b = cats_in_pass.setdefault(
                        c,
                        {"wins": 0, "losses": 0, "draws": 0, "k": 0.0, "l": 0.0, "sv_ok": 0, "sv_n": 0, "nc_scores": []},
                    )
                    r = str(sc.get("winner") or sc.get("outcome") or "").lower()
                    wt = str(sc.get("win_type") or "").lower()
                    if r in ("mothman", "win", "p1", "pass", "econ_pass", "runby_pass", "non_combat_pass") or wt == "non_combat_pass":
                        b["wins"] += 1
                    elif r in ("draw", "tie"):
                        b["draws"] += 1
                    else:
                        b["losses"] += 1
                    b["k"] += float(sc.get("p2_lost_val", sc.get("enemy_lost_value", sc.get("killed_val", 0))) or 0)
                    b["l"] += float(sc.get("p1_lost_val", sc.get("our_lost_value", sc.get("lost_val", 0))) or 0)
                    if "spell_verified" in sc and sc.get("spell_verified") is not None:
                        b["sv_n"] += 1
                        if sc.get("spell_verified"):
                            b["sv_ok"] += 1
                    if sc.get("non_combat_score") is not None:
                        try:
                            b["nc_scores"].append(float(sc["non_combat_score"]))
                        except (TypeError, ValueError):
                            pass
                for c, b in cats_in_pass.items():
                    if c in summ_by_cat and summ_by_cat[c].get("agg_trade_ratio") is not None:
                        b["agg_trade_ratio"] = summ_by_cat[c]["agg_trade_ratio"]
                    nc_list = b.pop("nc_scores", [])
                    if c in summ_by_cat and summ_by_cat[c].get("avg_non_combat_score") is not None:
                        b["nc_avg"] = float(summ_by_cat[c]["avg_non_combat_score"])
                        b["nc_n"] = len(nc_list) or int(summ_by_cat[c].get("total", 0) or 0)
                    elif nc_list:
                        b["nc_avg"] = round(sum(nc_list) / len(nc_list), 1)
                        b["nc_n"] = len(nc_list)
                    b_tot = b["wins"] + b["losses"] + b["draws"]
                    cat_tot = int((cat_catalog.get(c) or {}).get("total", 0) or 0)
                    is_full_cat = 1 if (cat_tot <= 0 or b_tot >= cat_tot) else 0
                    cand_rank = (is_full_cat, alnum, b_tot, pnum)
                    if cand_rank >= d_by_cat_rank.get(c, (-1, -1, -1, -1)):
                        d_by_cat_rank[c] = cand_rank
                        d_by_cat[c] = b
    out["arena3"]["scenario_results"] = arena_scenario_results

    ordered_cats: List[Dict[str, Any]] = []
    seen_cids: set[str] = set()
    cat_entries: List[Tuple[str, str, str]] = [
        (cid, clabel, cdesc) for cid, (clabel, cdesc) in CATEGORY_META.items() if cid in cat_catalog
    ]
    for cid in sorted(cat_catalog.keys()):
        if cid not in CATEGORY_META:
            cat_entries.append((cid, cid.replace("-", " ").title(), "Isolated StarCraft II tactical drill scenarios."))

    for cid, clabel, cdesc in cat_entries:
        if cid in seen_cids:
            continue
        seen_cids.add(cid)
        ci = cat_catalog[cid]
        dc = d_by_cat.get(cid, {})
        sc = sp_by_cat.get(cid, {})

        def _cat_stat(x: Dict[str, Any]) -> Tuple[int, int, int, float]:
            w = int(x.get("mothman_wins", x.get("wins", x.get("passes", 0))) or 0)
            l = int(x.get("p2_wins", x.get("losses", x.get("fails", 0))) or 0)
            dr = int(x.get("draws", 0) or 0)
            tr = x.get("agg_trade_ratio", x.get("trade_ratio", x.get("agg_trade")))
            if tr is None:
                kv = float(x.get("k", x.get("enemy_lost_val", 0)) or 0)
                lv = float(x.get("l", x.get("our_lost_val", 0)) or 0)
                tr = round(kv / max(1.0, lv), 2) if (kv or lv) else 0.0
            return w, l, dr, float(tr or 0.0)

        dw, dl, dd, dtr = _cat_stat(dc)
        sw, sl, sd, str_v = _cat_stat(sc)
        ordered_cats.append(
            {
                "id": cid,
                "label": clabel,
                "desc": cdesc,
                "total": ci["total"],
                "core": ci["core"],
                "examples": ci["examples"],
                "d_w": dw,
                "d_l": dl,
                "d_d": dd,
                "d_tr": dtr,
                "sp_w": sw,
                "sp_l": sl,
                "sp_d": sd,
                "sp_tr": str_v,
                "sv_ok": int(dc.get("sv_ok", 0) or 0),
                "sv_n": int(dc.get("sv_n", 0) or 0),
                "is_non_combat": (cid == "non-combat") or ("non-combat" in ci.get("scoring_modes", set())),
                "nc_avg": float(dc["nc_avg"]) if dc.get("nc_avg") is not None else None,
                "nc_n": int(dc.get("nc_n", 0) or 0),
            }
        )
    out["arena3"]["categories"] = ordered_cats

    # C. Load Live SQLite Matchup Metrics, Minute Curves, Build Timings, Anomalies & APM
    out["current_build"] = {}
    if not sqlite_path.is_file():
        return out

    try:
        con = sqlite3.connect(f"file:{sqlite_path}?mode=ro", uri=True)
        cur = con.cursor()
        out["live_perf"]["total_replays"] = int(cur.execute("SELECT COUNT(*) FROM matches").fetchone()[0])
        out["live_perf"]["prod_replays"] = int(
            cur.execute("SELECT COUNT(*) FROM matches WHERE source_type='prod_aiarena'").fetchone()[0]
        )
        lp_row = cur.execute(
            """
            SELECT ROUND(AVG(avg_step_ms), 2), SUM(COALESCE(action_rejects, 0))
            FROM matches
            WHERE source_type='prod_aiarena' AND bot_build_version IN ('qpqqolmk_3b21fe7a', 'womqlpsp_6917245e')
              AND avg_step_ms IS NOT NULL AND avg_step_ms > 0 AND avg_step_ms < 50
            """
        ).fetchone()
        if lp_row and lp_row[0]:
            out["live_perf"]["avg_step_ms"] = float(lp_row[0])
            out["live_perf"]["wire_rejects"] = int(lp_row[1] or 0)

        # Auto-detect latest full 84-match local benchmark (e.g. iter58b_ship11_full) AND highest shipped release (e.g. Release #10 / Build 57)
        ship_cands = cur.execute(
            """
            SELECT run_id, COUNT(*) AS n
            FROM matches
            WHERE source_type='local_arena'
              AND run_id LIKE '%_ship%_full%'
              AND run_id NOT LIKE '%iter49_ship8_full%'
            GROUP BY run_id
            HAVING COUNT(*) >= 78
            """
        ).fetchall()
        latest_ship_run = ""
        latest_ship_iter = 0
        latest_ship_suffix = ""
        latest_ship_num = 0
        latest_is_shipped = False
        best_ship_key: Tuple[int, int, int, str, int, str] = (-1, -1, -1, "", -1, "")
        for rid, _cnt in ship_cands:
            m_sh = re.search(r"iter(\d+)([a-z]?)(?:_([a-z0-9]+))?_ship(\d+)_full", str(rid), flags=re.I)
            if not m_sh:
                continue
            it_n = int(m_sh.group(1))
            suf = m_sh.group(2).upper()
            mid = (m_sh.group(3) or "").lower()
            sh_n = int(m_sh.group(4))
            canon_sh = f"iter{it_n}{suf.lower()}{('_' + mid) if mid else ''}_ship{sh_n}_full"
            is_anchor = 1 if (active_wave_id and canon_sh == active_wave_id) else 0
            cand_shipped = _is_shipped_build(it_n, suf, sh_n, canon_sh)
            cand_key = (is_anchor, 1 if cand_shipped else 0, it_n, suf, sh_n, str(rid))
            if cand_key > best_ship_key:
                best_ship_key = cand_key
                latest_ship_iter = it_n
                latest_ship_suffix = suf
                latest_ship_num = sh_n
                latest_ship_run = str(rid)
                latest_is_shipped = cand_shipped
        if latest_is_shipped and (latest_ship_iter, latest_ship_num) > (live_ship_iter, live_ship_num):
            live_ship_iter, live_ship_num = latest_ship_iter, latest_ship_num

        if latest_ship_run:
            def _agg_cohort(where_sql: str, params: Tuple[Any, ...] = ()) -> Dict[str, Any]:
                r = cur.execute(
                    f"""
                    SELECT COUNT(*),
                           SUM(CASE WHEN LOWER(m.result)='win' THEN 1 ELSE 0 END),
                           SUM(CASE WHEN LOWER(m.result)='loss' THEN 1 ELSE 0 END),
                           SUM(CASE WHEN LOWER(m.result)='tie' THEN 1 ELSE 0 END),
                           ROUND(SUM(m.killed_val)*1.0/NULLIF(SUM(m.lost_val),0), 2),
                           ROUND(AVG(m.sup_blk_pct), 1),
                           ROUND(AVG(m.avg_step_ms), 2),
                           ROUND(SUM(CASE WHEN m.opp_min_collected > 0 THEN m.our_min_collected END)*1.0/NULLIF(SUM(CASE WHEN m.opp_min_collected > 0 THEN m.opp_min_collected END),0), 2),
                           ROUND(AVG(CASE WHEN m.opp_min_collected > 0 THEN m.our_min_collected END), 0),
                           ROUND(AVG(CASE WHEN m.opp_min_collected > 0 THEN m.opp_min_collected END), 0),
                           ROUND(SUM(CASE WHEN m.opp_gas_collected > 0 THEN m.our_gas_collected END)*1.0/NULLIF(SUM(CASE WHEN m.opp_gas_collected > 0 THEN m.opp_gas_collected END),0), 2),
                           ROUND(AVG(CASE WHEN m.opp_gas_collected > 0 THEN m.our_gas_collected END), 0),
                           ROUND(AVG(CASE WHEN m.opp_gas_collected > 0 THEN m.opp_gas_collected END), 0),
                           ROUND(AVG(m.our_upg_levels), 1),
                           ROUND(AVG(m.opp_upg_levels), 1),
                           ROUND(AVG(m.our_t1_pct), 1),
                           ROUND(AVG(m.our_t2_pct), 1),
                           ROUND(AVG(m.our_t3_pct), 1)
                    FROM matches m WHERE {where_sql}
                    """,
                    params,
                ).fetchone()
                n_v = int(r[0] or 0)
                w_v = int(r[1] or 0)
                l_v = int(r[2] or 0)
                t_v = int(r[3] or 0)
                return {
                    "n": n_v,
                    "w": w_v,
                    "l": l_v,
                    "t": t_v,
                    "wr": round(100.0 * w_v / n_v, 1) if n_v else 0.0,
                    "nl": round(100.0 * (w_v + t_v) / n_v, 1) if n_v else 0.0,
                    "tr": float(r[4] or 0.0),
                    "sb": float(r[5] or 0.0),
                    "step_ms": float(r[6] or 0.0),
                    "min_ratio": float(r[7]) if r[7] is not None else None,
                    "our_min_avg": float(r[8]) if r[8] is not None else None,
                    "opp_min_avg": float(r[9]) if r[9] is not None else None,
                    "gas_ratio": float(r[10]) if r[10] is not None else None,
                    "our_gas_avg": float(r[11]) if r[11] is not None else None,
                    "opp_gas_avg": float(r[12]) if r[12] is not None else None,
                    "our_upg_lv": float(r[13]) if r[13] is not None else None,
                    "opp_upg_lv": float(r[14]) if r[14] is not None else None,
                    "t1_pct": float(r[15]) if r[15] is not None else None,
                    "t2_pct": float(r[16]) if r[16] is not None else None,
                    "t3_pct": float(r[17]) if r[17] is not None else None,
                }

            # Matching H2H run for the exact same build (never fall back from a suffixed ship like 65H to held 65A)
            h2h_row = cur.execute(
                """
                SELECT run_id FROM matches
                WHERE source_type='local_arena' AND run_id LIKE ?
                GROUP BY run_id
                ORDER BY COUNT(*) DESC, run_id DESC LIMIT 1
                """,
                (f"%iter{latest_ship_iter}{latest_ship_suffix.lower()}_h2h%",),
            ).fetchone()
            h2h_run_id = str(h2h_row[0]) if h2h_row else ""

            cb_cohorts = {
                "all": _agg_cohort("m.run_id = ?", (latest_ship_run,)),
                "ext": _agg_cohort("m.run_id = ? AND COALESCE(m.is_selfplay,0)=0", (latest_ship_run,)),
                "core": _agg_cohort("m.run_id = ? AND COALESCE(m.is_selfplay,0)=0 AND m.opp_cohort='core_12'", (latest_ship_run,)),
                "unseen": _agg_cohort("m.run_id = ? AND COALESCE(m.is_selfplay,0)=0 AND m.opp_cohort!='core_12'", (latest_ship_run,)),
                "selfplay": _agg_cohort("m.run_id = ? AND COALESCE(m.is_selfplay,0)=1", (latest_ship_run,)),
                "h2h": _agg_cohort("m.run_id = ?", (h2h_run_id,)) if h2h_run_id else {"n": 0, "w": 0, "l": 0, "t": 0, "wr": 0.0, "nl": 0.0, "tr": 0.0, "sb": 0.0, "step_ms": 0.0},
            }
            cb_by_race: Dict[str, Dict[str, Any]] = {}
            for rname in ("Protoss", "Terran", "Zerg"):
                cb_by_race[rname] = {
                    "ext": _agg_cohort("m.run_id = ? AND COALESCE(m.is_selfplay,0)=0 AND m.our_race = ?", (latest_ship_run, rname)),
                    "core": _agg_cohort("m.run_id = ? AND COALESCE(m.is_selfplay,0)=0 AND m.opp_cohort='core_12' AND m.our_race = ?", (latest_ship_run, rname)),
                    "unseen": _agg_cohort("m.run_id = ? AND COALESCE(m.is_selfplay,0)=0 AND m.opp_cohort!='core_12' AND m.our_race = ?", (latest_ship_run, rname)),
                }
            cb_by_mu: Dict[str, Dict[str, Any]] = {}
            for mu in MATCHUPS_ORDER:
                r = cur.execute(
                    """
                    SELECT COUNT(*),
                           SUM(CASE WHEN LOWER(m.result)='win' THEN 1 ELSE 0 END),
                           SUM(CASE WHEN LOWER(m.result)='loss' THEN 1 ELSE 0 END),
                           SUM(CASE WHEN LOWER(m.result)='tie' THEN 1 ELSE 0 END),
                           ROUND(SUM(m.killed_val)*1.0/NULLIF(SUM(m.lost_val),0), 2),
                           ROUND(AVG(m.sup_blk_pct), 1),
                           ROUND(AVG(m.w4m), 1),
                           ROUND(AVG(m.w6m), 1),
                           ROUND(AVG(m.peak_workers), 1),
                           ROUND(AVG(m.peak_army_val), 0),
                           ROUND(AVG(m.opp_peak_army_val), 0),
                           ROUND(AVG(m.peak_bases), 1),
                           ROUND(AVG(m.duration_sec)/60.0, 1)
                    FROM matches m
                    WHERE m.run_id = ? AND COALESCE(m.is_selfplay,0)=0 AND m.matchup = ?
                    """,
                    (latest_ship_run, mu),
                ).fetchone()
                n_m = int(r[0] or 0)
                w_m = int(r[1] or 0)
                l_m = int(r[2] or 0)
                t_m = int(r[3] or 0)
                cor_m = _agg_cohort("m.run_id = ? AND COALESCE(m.is_selfplay,0)=0 AND m.opp_cohort='core_12' AND m.matchup = ?", (latest_ship_run, mu))
                cb_by_mu[mu] = {
                    "ext": {
                        "n": n_m, "w": w_m, "l": l_m, "t": t_m,
                        "wr": round(100.0 * w_m / n_m, 1) if n_m else 0.0,
                        "nl": round(100.0 * (w_m + t_m) / n_m, 1) if n_m else 0.0,
                        "tr": float(r[4] or 0.0),
                        "sb": float(r[5] or 0.0),
                        "w4m": float(r[6] or 0.0),
                        "w6m": float(r[7] or 0.0),
                        "pkw": float(r[8] or 0.0),
                        "pka": int(r[9] or 0),
                        "opka": int(r[10] or 0),
                        "bases": float(r[11] or 0.0),
                        "dur_m": float(r[12] or 0.0),
                    },
                    "core": cor_m,
                }
            cb_anoms: Dict[str, int] = {}
            for aname, acnt in cur.execute(
                """
                SELECT a.anomaly_name, COUNT(*)
                FROM match_anomalies a JOIN matches m ON m.replay_id = a.replay_id
                WHERE a.player_side='p1' AND m.run_id = ? AND COALESCE(m.is_selfplay,0)=0
                GROUP BY a.anomaly_name
                """,
                (latest_ship_run,),
            ).fetchall():
                cb_anoms[str(aname)] = int(acnt)
            cb_wk: Dict[str, List[Dict[str, Any]]] = {"Protoss": [], "Terran": [], "Zerg": []}
            cb_ar: Dict[str, List[Dict[str, Any]]] = {"Protoss": [], "Terran": [], "Zerg": []}
            for rname in ("Protoss", "Terran", "Zerg"):
                for minute, wk, our_a, opp_a in cur.execute(
                    """
                    SELECT ms.minute,
                           ROUND(AVG(CASE WHEN ms.player_id = m.our_player_id THEN ms.workers_active END), 1),
                           ROUND(AVG(CASE WHEN ms.player_id = m.our_player_id THEN ms.army_value_total END), 0),
                           ROUND(AVG(CASE WHEN ms.player_id != m.our_player_id THEN ms.army_value_total END), 0)
                    FROM match_minute_stats ms JOIN matches m ON m.replay_id = ms.replay_id
                    WHERE m.our_race = ? AND m.run_id = ? AND COALESCE(m.is_selfplay,0)=0 AND ms.minute BETWEEN 1 AND 12
                    GROUP BY ms.minute ORDER BY ms.minute ASC
                    """,
                    (rname, latest_ship_run),
                ).fetchall():
                    mi = int(minute)
                    if mi <= 10 and wk is not None:
                        cb_wk[rname].append({"m": mi, "w": float(wk)})
                    if our_a is not None and opp_a is not None:
                        cb_ar[rname].append({"m": mi, "our": float(our_a), "opp": float(opp_a)})
            out["current_build"] = {
                "loop_num": latest_ship_iter,
                "loop_suffix": latest_ship_suffix,
                "build_tag": f"{latest_ship_iter}{latest_ship_suffix}",
                "ship_num": latest_ship_num,
                "is_shipped": latest_is_shipped,
                "live_ship_num": live_ship_num,
                "live_loop_num": live_ship_iter,
                "run_id": latest_ship_run,
                "h2h_run_id": h2h_run_id,
                "cohorts": cb_cohorts,
                "by_race": cb_by_race,
                "by_matchup": cb_by_mu,
                "anomalies": cb_anoms,
                "worker_curves": cb_wk,
                "army_curves": cb_ar,
            }

            # Attach North Star Mine x Trade summary & scatter to out["pro_curves"] from SQLite
            if isinstance(out.get("pro_curves"), dict) and out["pro_curves"].get("curves"):
                obs_rid = str(out["pro_curves"].get("run_id") or "") or latest_ship_run
                sc_rows = cur.execute(
                    """
                    SELECT m.match_index, m.our_race, m.matchup, m.opponent, LOWER(m.result),
                           m.killed_val, m.lost_val, m.trade_ratio,
                           m.our_min_collected, m.opp_min_collected, m.min_collected_ratio,
                           m.our_gas_collected, m.opp_gas_collected, m.gas_collected_ratio,
                           m.our_upg_levels, m.opp_upg_levels,
                           m.our_t1_pct, m.our_t2_pct, m.our_t3_pct
                    FROM matches m
                    WHERE m.run_id = ? AND COALESCE(m.is_selfplay,0)=0
                    ORDER BY m.match_index ASC
                    """,
                    (obs_rid,),
                ).fetchall()
                if not sc_rows and obs_rid != latest_ship_run:
                    sc_rows = cur.execute(
                        """
                        SELECT m.match_index, m.our_race, m.matchup, m.opponent, LOWER(m.result),
                               m.killed_val, m.lost_val, m.trade_ratio,
                               m.our_min_collected, m.opp_min_collected, m.min_collected_ratio,
                               m.our_gas_collected, m.opp_gas_collected, m.gas_collected_ratio,
                               m.our_upg_levels, m.opp_upg_levels,
                               m.our_t1_pct, m.our_t2_pct, m.our_t3_pct
                        FROM matches m
                        WHERE m.run_id = ? AND COALESCE(m.is_selfplay,0)=0
                        ORDER BY m.match_index ASC
                        """,
                        (latest_ship_run,),
                    ).fetchall()
                if sc_rows:
                    def _mt_slice(rlist: List[Tuple[Any, ...]]) -> Dict[str, Any]:
                        if not rlist:
                            return {}
                        ks = sum(float(x[5] or 0) for x in rlist)
                        ls = sum(float(x[6] or 0) for x in rlist)
                        trs = [float(x[7]) for x in rlist if x[7] is not None and float(x[7]) < 90.0]
                        mvalid = [x for x in rlist if x[8] is not None and x[9] is not None and float(x[9]) > 0]
                        om_s = sum(float(x[8]) for x in mvalid)
                        em_s = sum(float(x[9]) for x in mvalid)
                        gvalid = [x for x in rlist if x[11] is not None and x[12] is not None and float(x[12]) > 0]
                        og_s = sum(float(x[11]) for x in gvalid)
                        eg_s = sum(float(x[12]) for x in gvalid)
                        uvalid = [x for x in rlist if x[14] is not None and x[15] is not None]
                        tvalid = [x for x in rlist if x[16] is not None and x[17] is not None and x[18] is not None]
                        return {
                            "n": len(rlist),
                            "trade_agg": round(ks / ls, 2) if ls > 0 else None,
                            "trade_med": round(statistics.median(trs), 2) if trs else None,
                            "agg_min_ratio": round(om_s / em_s, 2) if em_s > 0 else None,
                            "our_min_collected_avg": round(om_s / len(mvalid), 0) if mvalid else None,
                            "opp_min_collected_avg": round(em_s / len(mvalid), 0) if mvalid else None,
                            "agg_gas_ratio": round(og_s / eg_s, 2) if eg_s > 0 else None,
                            "our_gas_collected_avg": round(og_s / len(gvalid), 0) if gvalid else None,
                            "opp_gas_collected_avg": round(eg_s / len(gvalid), 0) if gvalid else None,
                            "our_upg_levels": round(sum(float(x[14]) for x in uvalid) / len(uvalid), 1) if uvalid else None,
                            "opp_upg_levels": round(sum(float(x[15]) for x in uvalid) / len(uvalid), 1) if uvalid else None,
                            "our_t1_pct": round(sum(float(x[16]) for x in tvalid) / len(tvalid), 1) if tvalid else None,
                            "our_t2_pct": round(sum(float(x[17]) for x in tvalid) / len(tvalid), 1) if tvalid else None,
                            "our_t3_pct": round(sum(float(x[18]) for x in tvalid) / len(tvalid), 1) if tvalid else None,
                        }

                    mt_by_race = {
                        rn: _mt_slice([x for x in sc_rows if x[1] == rn])
                        for rn in ("Protoss", "Terran", "Zerg")
                        if any(x[1] == rn for x in sc_rows)
                    }
                    mt_pts = []
                    for x in sc_rows:
                        if x[7] is None or x[10] is None:
                            continue
                        mt_pts.append({
                            "id": str(x[0] or ""),
                            "race": str(x[1] or ""),
                            "matchup": str(x[2] or ""),
                            "opp": str(x[3] or "Opponent"),
                            "result": x[4] if x[4] in ("win", "loss") else "tie",
                            "trade_ratio": round(min(9.99, float(x[7])), 2),
                            "min_ratio": round(float(x[10]), 2),
                            "our_min": int(round(float(x[8] or 0))),
                            "opp_min": int(round(float(x[9] or 0))),
                            "gas_ratio": round(float(x[13]), 2) if x[13] is not None else None,
                            "upg_lv": int(x[14]) if x[14] is not None else None,
                            "opp_upg_lv": int(x[15]) if x[15] is not None else None,
                            "t1": round(float(x[16]), 1) if x[16] is not None else None,
                            "t2": round(float(x[17]), 1) if x[17] is not None else None,
                            "t3": round(float(x[18]), 1) if x[18] is not None else None,
                        })
                    out["pro_curves"]["mine_trade_summary"] = {
                        "overall": _mt_slice(sc_rows),
                        "by_race": mt_by_race,
                    }
                    out["pro_curves"]["mine_trade_scatter"] = mt_pts

        # APM per race from match_cmd_summary
        for rname, avg_apm, max_apm in cur.execute(
            """
            SELECT m.our_race, ROUND(AVG(c.apm), 1), ROUND(MAX(c.apm), 1)
            FROM match_cmd_summary c JOIN matches m ON m.replay_id = c.replay_id
            WHERE c.user_id = m.our_player_id AND (m.run_id LIKE '%iter4%' OR m.run_id LIKE '%iter5%')
            GROUP BY m.our_race
            """
        ).fetchall():
            if rname in out["apm_by_race"] and avg_apm:
                out["apm_by_race"][rname] = (float(avg_apm), float(max_apm or avg_apm))

        recent_local_where = """
            m.source_type='local_arena' AND COALESCE(m.is_selfplay,0)=0
            AND m.run_id NOT LIKE '%h2h%' AND m.run_id NOT LIKE '%smoke%' AND m.run_id NOT LIKE '%gauntlet%'
            AND (m.run_id LIKE '%iter42%' OR m.run_id LIKE '%iter43%' OR m.run_id LIKE '%iter44%'
                 OR m.run_id LIKE '%iter45%' OR m.run_id LIKE '%iter46%' OR m.run_id LIKE '%iter47%'
                 OR m.run_id LIKE '%iter48%' OR m.run_id LIKE '%iter49_ship8_clean_full%'
                 OR m.run_id LIKE '%iter50_w3_full%' OR m.run_id LIKE '%iter51_ship9_full%'
                 OR m.run_id LIKE '%iter57_ship10_full%' OR m.run_id LIKE '%iter58b_ship11_full%'
                 OR m.run_id LIKE '%iter59c_ship11_full%' OR m.run_id LIKE '%iter60b_ship12_full%'
                 OR m.run_id LIKE '%iter61c_ship13_full%' OR m.run_id LIKE '%iter62c_ship14_full%'
                 OR m.run_id LIKE '%iter63b_ship15_full%' OR m.run_id LIKE '%iter64b_ship16_full%'
                 OR m.run_id LIKE '%iter65h_ship17_full%' OR m.run_id LIKE '%iter66_ship18_full%'
                 OR m.run_id LIKE '%iter67b_ship19_full%' OR m.run_id LIKE '%iter68c_ship20_full%'
                 OR m.run_id LIKE '%iter73_ship21_full%' OR m.run_id LIKE '%iter81c_ship23_full%'
                 OR m.run_id LIKE '%iter82b_ship24_full%' OR m.run_id LIKE '%iter85c_ship25_full%'
                 OR m.run_id LIKE '%iter86e_ship26_full%' OR m.run_id LIKE '%iter87g_ship27_full%'
                 OR m.run_id LIKE '%iter88e_clean_ship28_full%' OR m.run_id LIKE '%iter89c_ship29_full%')
        """

        # Per-matchup Local stats (All 26 external opponents)
        local_mu: Dict[str, Dict[str, Any]] = {}
        for r in cur.execute(
            f"""
            SELECT m.matchup, COUNT(*),
                   SUM(CASE WHEN LOWER(m.result)='win' THEN 1 ELSE 0 END),
                   SUM(CASE WHEN LOWER(m.result)='loss' THEN 1 ELSE 0 END),
                   ROUND(SUM(m.killed_val)*1.0/NULLIF(SUM(m.lost_val),0), 2),
                   ROUND(AVG(m.sup_blk_pct), 1),
                   ROUND(AVG(m.w4m), 1),
                   ROUND(AVG(m.w6m), 1),
                   ROUND(AVG(m.peak_workers), 1),
                   ROUND(AVG(m.peak_army_val), 0),
                   ROUND(AVG(m.opp_peak_army_val), 0),
                   ROUND(AVG(m.peak_bases), 1),
                   ROUND(AVG(m.duration_sec)/60.0, 1)
            FROM matches m
            WHERE {recent_local_where}
              AND m.matchup IN ('PvP','PvT','PvZ','TvP','TvT','TvZ','ZvP','ZvT','ZvZ')
            GROUP BY m.matchup
            """
        ).fetchall():
            mu = r[0]
            n_m = int(r[1])
            w_m = int(r[2] or 0)
            l_m = int(r[3] or 0)
            t_m = max(0, n_m - w_m - l_m)
            local_mu[mu] = {
                "n": n_m,
                "w": w_m,
                "l": l_m,
                "t": t_m,
                "wr": round(100.0 * w_m / n_m, 1) if n_m else 0.0,
                "nl": round(100.0 * (w_m + t_m) / n_m, 1) if n_m else 0.0,
                "tr": float(r[4] or 0.0),
                "sb": float(r[5] or 0.0),
                "w4m": float(r[6] or 0.0),
                "w6m": float(r[7] or 0.0),
                "pkw": float(r[8] or 0.0),
                "pka": int(r[9] or 0),
                "opka": int(r[10] or 0),
                "bases": float(r[11] or 0.0),
                "dur_m": float(r[12] or 0.0),
            }

        # Per-matchup Local CORE14 stats (Benchmark core cohort, L42-L48)
        core_mu: Dict[str, Dict[str, Any]] = {}
        for r in cur.execute(
            f"""
            SELECT m.matchup, COUNT(*),
                   SUM(CASE WHEN LOWER(m.result)='win' THEN 1 ELSE 0 END),
                   SUM(CASE WHEN LOWER(m.result)='loss' THEN 1 ELSE 0 END),
                   ROUND(SUM(m.killed_val)*1.0/NULLIF(SUM(m.lost_val),0), 2)
            FROM matches m
            WHERE {recent_local_where}
              AND m.opp_cohort='core_12'
              AND m.matchup IN ('PvP','PvT','PvZ','TvP','TvT','TvZ','ZvP','ZvT','ZvZ')
            GROUP BY m.matchup
            """
        ).fetchall():
            n_m = int(r[1])
            w_m = int(r[2] or 0)
            l_m = int(r[3] or 0)
            t_m = max(0, n_m - w_m - l_m)
            core_mu[r[0]] = {
                "n": n_m,
                "w": w_m,
                "l": l_m,
                "t": t_m,
                "wr": round(100.0 * w_m / n_m, 1) if n_m else 0.0,
                "nl": round(100.0 * (w_m + t_m) / n_m, 1) if n_m else 0.0,
                "tr": float(r[4] or 0.0),
            }

        # Per-matchup Prod stats (recent live builds: L37/L40/L42/L45/L48)
        prod_mu: Dict[str, Dict[str, Any]] = {}
        for r in cur.execute(
            """
            SELECT matchup, COUNT(*),
                   SUM(CASE WHEN LOWER(result)='win' THEN 1 ELSE 0 END),
                   SUM(CASE WHEN LOWER(result)='loss' THEN 1 ELSE 0 END),
                   ROUND(SUM(killed_val)*1.0/NULLIF(SUM(lost_val),0), 2),
                   ROUND(AVG(sup_blk_pct), 1)
            FROM matches
            WHERE source_type='prod_aiarena' AND COALESCE(is_selfplay,0)=0
              AND bot_build_version IN ('ltxmxpzu_e45b61eb','mwskxoml_ffb8aaf1','womqlpsp_6917245e','qpqqolmk_3b21fe7a','oyzplryr_dc3a33b6')
              AND matchup IN ('PvP','PvT','PvZ','TvP','TvT','TvZ','ZvP','ZvT','ZvZ')
            GROUP BY matchup
            """
        ).fetchall():
            n_m = int(r[1])
            w_m = int(r[2] or 0)
            l_m = int(r[3] or 0)
            t_m = max(0, n_m - w_m - l_m)
            prod_mu[r[0]] = {
                "n": n_m,
                "w": w_m,
                "l": l_m,
                "t": t_m,
                "wr": round(100.0 * w_m / n_m, 1) if n_m else 0.0,
                "tr": float(r[4] or 0.0),
                "sb": float(r[5] or 0.0),
            }

        # Per-matchup anomalies (iter42..47, player_side='p1')
        anom_mu: Dict[str, Dict[str, int]] = {m: {} for m in MATCHUPS_ORDER}
        for mu, aname, cnt in cur.execute(
            f"""
            SELECT m.matchup, a.anomaly_name, COUNT(*)
            FROM match_anomalies a JOIN matches m ON m.replay_id = a.replay_id
            WHERE a.player_side='p1' AND {recent_local_where}
              AND m.matchup IN ('PvP','PvT','PvZ','TvP','TvT','TvZ','ZvP','ZvT','ZvZ')
            GROUP BY m.matchup, a.anomaly_name
            """
        ).fetchall():
            anom_mu[mu][aname] = int(cnt)

        # Gas #1, Gas #2, and Natural Expansion median init timings per matchup
        gas_lists: Dict[str, Tuple[List[float], List[float]]] = {m: ([], []) for m in MATCHUPS_ORDER}
        nat_lists: Dict[str, List[float]] = {m: [] for m in MATCHUPS_ORDER}

        # Gas events ordered by replay_id, sec
        by_rep_gas: Dict[Tuple[str, str], List[float]] = {}
        for mu, rid, sec in cur.execute(
            f"""
            SELECT m.matchup, be.replay_id, be.sec
            FROM match_build_events be JOIN matches m ON m.replay_id = be.replay_id
            WHERE be.player_id = m.our_player_id AND be.event_type='init'
              AND be.unit_type IN ('Assimilator','AssimilatorRich','Refinery','RefineryRich','Extractor','ExtractorRich')
              AND {recent_local_where}
              AND m.matchup IN ('PvP','PvT','PvZ','TvP','TvT','TvZ','ZvP','ZvT','ZvZ')
            ORDER BY be.replay_id, be.sec ASC
            """
        ).fetchall():
            arr = by_rep_gas.setdefault((mu, str(rid)), [])
            if len(arr) < 2 and sec is not None and sec > 5:
                arr.append(float(sec))
        for (mu, _), secs in by_rep_gas.items():
            if len(secs) >= 1:
                gas_lists[mu][0].append(secs[0])
            if len(secs) >= 2:
                gas_lists[mu][1].append(secs[1])

        # Natural expansion (first townhall init after sec > 20)
        seen_nat_rep: set[str] = set()
        for mu, rid, sec in cur.execute(
            f"""
            SELECT m.matchup, be.replay_id, MIN(be.sec)
            FROM match_build_events be JOIN matches m ON m.replay_id = be.replay_id
            WHERE be.player_id = m.our_player_id AND be.event_type='init'
              AND be.unit_type IN ('Nexus','CommandCenter','Hatchery')
              AND be.sec > 20
              AND {recent_local_where}
              AND m.matchup IN ('PvP','PvT','PvZ','TvP','TvT','TvZ','ZvP','ZvT','ZvZ')
            GROUP BY m.matchup, be.replay_id
            """
        ).fetchall():
            rid_s = str(rid)
            if rid_s not in seen_nat_rep and sec is not None and sec < 420:
                seen_nat_rep.add(rid_s)
                nat_lists[mu].append(float(sec))

        # Minute 2..5 supply progression + Minute-4 supply distribution histogram + Natural timing histogram + Opening build order (first 4 min)
        sup_bins = [("<25", 0, 24.99), ("25–32", 25, 32.99), ("33–40", 33, 40.99), ("41–48", 41, 48.99), ("49+", 49, 999)]
        nat_bins = [("<1:15", 0, 74.99), ("1:15–1:45", 75, 104.99), ("1:45–2:15", 105, 134.99), ("2:15–3:00", 135, 179.99), ("3:00+ / 1B", 180, 99999)]
        sup_vals_by_mu: Dict[str, Dict[int, List[float]]] = {m: {2: [], 3: [], 4: [], 5: []} for m in MATCHUPS_ORDER}
        for mu, minute, food in cur.execute(
            f"""
            SELECT m.matchup, ms.minute, ms.food_used
            FROM match_minute_stats ms JOIN matches m ON m.replay_id = ms.replay_id
            WHERE ms.player_id = m.our_player_id AND ms.minute BETWEEN 2 AND 5
              AND {recent_local_where}
              AND m.matchup IN ('PvP','PvT','PvZ','TvP','TvT','TvZ','ZvP','ZvT','ZvZ')
            """
        ).fetchall():
            if food is not None and float(food) > 0:
                sup_vals_by_mu[mu][int(minute)].append(float(food))

        # Earliest init sec per building type per replay (first 4 min) for build-order style & timeline
        key_open_buildings = (
            "Pylon", "Gateway", "Assimilator", "AssimilatorRich", "CyberneticsCore", "Nexus",
            "RoboticsFacility", "TwilightCouncil", "Stargate", "ShieldBattery", "Forge",
            "SupplyDepot", "Barracks", "Refinery", "RefineryRich", "OrbitalCommand",
            "CommandCenter", "Factory", "Starport", "Bunker",
            "Hatchery", "SpawningPool", "Extractor", "ExtractorRich", "RoachWarren",
            "BanelingNest", "SpineCrawler", "EvolutionChamber", "Lair",
        )
        bld_label_map = {
            "Pylon": "Pylon", "Gateway": "Gateway", "Assimilator": "Gas #1", "AssimilatorRich": "Gas #1",
            "CyberneticsCore": "CyberCore", "Nexus": "Nat Nexus", "RoboticsFacility": "Robotics",
            "TwilightCouncil": "Twilight", "Stargate": "Stargate", "ShieldBattery": "Battery", "Forge": "Forge",
            "SupplyDepot": "Depot", "Barracks": "Barracks", "Refinery": "Gas #1", "RefineryRich": "Gas #1",
            "OrbitalCommand": "Orbital", "CommandCenter": "Nat CC", "Factory": "Factory",
            "Starport": "Starport", "Bunker": "Bunker",
            "Hatchery": "Nat Hatch", "SpawningPool": "Pool", "Extractor": "Gas #1", "ExtractorRich": "Gas #1",
            "RoachWarren": "Roach Warren", "BanelingNest": "Bane Nest", "SpineCrawler": "Spine",
            "EvolutionChamber": "Evo", "Lair": "Lair",
        }
        placeholders_b = ",".join("?" for _ in key_open_buildings)
        rep_open_blds: Dict[str, Dict[str, Dict[str, float]]] = {m: {} for m in MATCHUPS_ORDER}
        for mu, rid, utype, sec in cur.execute(
            f"""
            SELECT m.matchup, be.replay_id, be.unit_type, MIN(be.sec)
            FROM match_build_events be JOIN matches m ON m.replay_id = be.replay_id
            WHERE be.player_id = m.our_player_id AND be.event_type='init'
              AND be.sec BETWEEN 5 AND 245
              AND be.unit_type IN ({placeholders_b})
              AND {recent_local_where}
              AND m.matchup IN ('PvP','PvT','PvZ','TvP','TvT','TvZ','ZvP','ZvT','ZvZ')
            GROUP BY m.matchup, be.replay_id, be.unit_type
            """,
            key_open_buildings,
        ).fetchall():
            # Skip starting townhall (sec <= 20)
            if utype in ("Nexus", "CommandCenter", "Hatchery") and (sec is None or float(sec) <= 20.0):
                continue
            lbl = bld_label_map.get(utype, utype)
            rmap = rep_open_blds[mu].setdefault(str(rid), {})
            val = float(sec)
            if lbl not in rmap or val < rmap[lbl]:
                rmap[lbl] = val

        # Load rendered 3D base & ramp-wall layout manifest + Pro vs Mothman geometric blueprint metrics if present
        base_manifest_by_mu: Dict[str, Dict[str, Any]] = {}
        bm_path = brain_dir / "scratch" / "base_layouts" / "base_layouts_manifest.json"
        if bm_path.is_file():
            try:
                for ent in json.loads(bm_path.read_text(encoding="utf-8")):
                    if ent.get("matchup"):
                        base_manifest_by_mu[str(ent["matchup"])] = ent
            except Exception:
                pass
        pro_bp_path = brain_dir / "scratch" / "base_layouts" / "pro_vs_mothman_base_metrics.json"
        if pro_bp_path.is_file():
            try:
                out["pro_base_metrics"] = json.loads(pro_bp_path.read_text(encoding="utf-8"))
            except Exception:
                out["pro_base_metrics"] = {}
        else:
            out["pro_base_metrics"] = {}

        for mu in MATCHUPS_ORDER:
            loc = local_mu.get(mu, {"n": 0, "w": 0, "l": 0, "t": 0, "wr": 0.0, "nl": 0.0, "tr": 0.0, "sb": 0.0, "w4m": 0.0, "w6m": 0.0, "pkw": 0.0, "pka": 0, "opka": 0, "bases": 0.0, "dur_m": 0.0})
            cor = core_mu.get(mu, {"n": 0, "w": 0, "l": 0, "t": 0, "wr": 0.0, "nl": 0.0, "tr": 0.0})
            prd = prod_mu.get(mu, {"n": 0, "w": 0, "l": 0, "t": 0, "wr": 0.0, "tr": 0.0, "sb": 0.0})
            an = anom_mu.get(mu, {})
            pm = out["pro_matchups"].get(mu, {})
            n_games = max(1, loc["n"])

            # Supply histogram at Minute 4 + median supply curve 2m..5m
            m4_vals = sup_vals_by_mu[mu][4]
            sup_hist = [
                {"label": lbl, "count": sum(1 for v in m4_vals if lo <= v <= hi)}
                for lbl, lo, hi in sup_bins
            ]
            sup_curve = {
                str(mi): (_median_or_none(sup_vals_by_mu[mu][mi]) or 0.0)
                for mi in (2, 3, 4, 5)
            }

            # Natural timing histogram (games without an early expand count in '3:00+ / 1B')
            n_vals = nat_lists[mu]
            no_nat_cnt = max(0, loc["n"] - len(n_vals))
            nat_hist = []
            for idx_b, (lbl, lo, hi) in enumerate(nat_bins):
                cnt = sum(1 for v in n_vals if lo <= v <= hi)
                if idx_b == len(nat_bins) - 1:
                    cnt += no_nat_cnt
                nat_hist.append({"label": lbl, "count": cnt})

            # Opening build order steps (first 4 min) & opening style percentages
            rmaps = rep_open_blds[mu]
            n_open = max(1, len(rmaps))
            by_bld: Dict[str, List[float]] = {}
            for rdict in rmaps.values():
                for blbl, bsec in rdict.items():
                    by_bld.setdefault(blbl, []).append(bsec)

            # Interpolate approximate supply at a given timestamp from 2m..5m median curve
            def _approx_sup(sec_val: float) -> int:
                m2 = sup_curve["2"] or 23.0
                m3 = sup_curve["3"] or 31.0
                m4 = sup_curve["4"] or 39.0
                if sec_val <= 120.0:
                    return int(round(12.0 + (m2 - 12.0) * max(0.0, sec_val) / 120.0))
                if sec_val <= 180.0:
                    return int(round(m2 + (m3 - m2) * (sec_val - 120.0) / 60.0))
                return int(round(m3 + (m4 - m3) * min(60.0, sec_val - 180.0) / 60.0))

            open_steps = []
            for blbl, secs in by_bld.items():
                pct = round(100.0 * len(secs) / n_open)
                if pct >= 35:
                    med_s = statistics.median(secs)
                    open_steps.append(
                        {
                            "name": blbl,
                            "sec": round(med_s, 1),
                            "time": _fmt_mmss(med_s),
                            "sup": _approx_sup(med_s),
                            "pct": pct,
                        }
                    )
            open_steps.sort(key=lambda x: x["sec"])
            open_steps = open_steps[:7]

            # Classify opening style distribution cleanly per race
            styles: List[str] = []
            race_code = mu[0]
            if race_code == "Z":
                hf = sum(1 for rd in rmaps.values() if rd.get("Nat Hatch", 999) < rd.get("Pool", 999))
                pf = len(rmaps) - hf
                styles.append(f"Hatch-First {round(100*hf/n_open)}%")
                styles.append(f"Pool-First {round(100*pf/n_open)}%")
                rw = sum(1 for rd in rmaps.values() if "Roach Warren" in rd)
                bn = sum(1 for rd in rmaps.values() if "Bane Nest" in rd)
                if rw >= bn:
                    styles.append(f"Roach Warren {round(100*rw/n_open)}%")
                if bn >= 0.25 * n_open:
                    styles.append(f"Baneling Nest {round(100*bn/n_open)}%")
            elif race_code == "T":
                fe = sum(1 for rd in rmaps.values() if rd.get("Nat CC", 999) <= 145)
                styles.append(f"Fast Expand (≤2:25) {round(100*fe/n_open)}%")
                styles.append(f"1-Base Tech / Press {round(100*(len(rmaps)-fe)/n_open)}%")
                fac = sum(1 for rd in rmaps.values() if "Factory" in rd)
                styles.append(f"1-1-1 Factory {round(100*fac/n_open)}%")
            else:
                if mu == "PvP":
                    fe = sum(1 for rd in rmaps.values() if rd.get("Nat Nexus", 999) <= 210)
                    styles.append(f"2-Gate Expand (≤3:30) {round(100*fe/n_open)}%")
                    styles.append(f"Delayed / 1-Base (>3:30) {round(100*(len(rmaps)-fe)/n_open)}%")
                else:
                    fe = sum(1 for rd in rmaps.values() if rd.get("Nat Nexus", 999) <= 130)
                    styles.append(f"Gate Fast-Expand {round(100*fe/n_open)}%")
                    styles.append(f"Delayed / 1-Base {round(100*(len(rmaps)-fe)/n_open)}%")
                rb = sum(1 for rd in rmaps.values() if "Robotics" in rd)
                tw = sum(1 for rd in rmaps.values() if "Twilight" in rd)
                if rb >= 0.25 * n_open:
                    styles.append(f"Robo Tech {round(100*rb/n_open)}%")
                if tw >= 0.20 * n_open:
                    styles.append(f"Twilight {round(100*tw/n_open)}%")

            bm_info = base_manifest_by_mu.get(mu, {})
            base_img = f"./media/base_layout_{mu}.jpg" if bm_info else ""
            base_cap = (
                f"In-game 3D capture from {bm_info.get('bot', 'Mothman')} vs. {bm_info.get('opp', 'opponent')} "
                f"on {bm_info.get('map', '')} ({bm_info.get('corner', '')} spawn, 4:10 game time): "
                f"main base and ramp wall on the left, second base and choke wall on the right."
                if bm_info
                else ""
            )

            out["matchups"][mu] = {
                "matchup": mu,
                "race": {"P": "Protoss", "T": "Terran", "Z": "Zerg"}[mu[0]],
                "local": loc,
                "core": cor,
                "prod": prd,
                "anomalies": an,
                "gas1_sec": _median_or_none(gas_lists[mu][0]),
                "gas2_sec": _median_or_none(gas_lists[mu][1]),
                "nat_sec": _median_or_none(nat_lists[mu]),
                "pro_gas1_sec": pm.get("gas1_sec"),
                "pro_gas2_sec": pm.get("gas2_sec"),
                "pro_nat_sec": pm.get("nat_sec"),
                "pro_w4m": pm.get("w4m"),
                "pro_w6m": pm.get("w6m"),
                "supply_hist": sup_hist,
                "supply_curve": sup_curve,
                "nat_hist": nat_hist,
                "opening_steps": open_steps,
                "opening_styles": styles,
                "base_img": base_img,
                "base_cap": base_cap,
                "working": MATCHUP_NOTES[mu]["working"],
                "gaps": MATCHUP_NOTES[mu]["gaps"],
            }

        # Minute-by-minute worker & army curves per race (1..10m workers, 1..12m army)
        for rname in ("Protoss", "Terran", "Zerg"):
            wpts = []
            apts = []
            for minute, wk, our_a, opp_a in cur.execute(
                f"""
                SELECT ms.minute,
                       ROUND(AVG(CASE WHEN ms.player_id = m.our_player_id THEN ms.workers_active END), 1),
                       ROUND(AVG(CASE WHEN ms.player_id = m.our_player_id THEN ms.army_value_total END), 0),
                       ROUND(AVG(CASE WHEN ms.player_id != m.our_player_id THEN ms.army_value_total END), 0)
                FROM match_minute_stats ms JOIN matches m ON m.replay_id = ms.replay_id
                WHERE m.our_race = ? AND {recent_local_where} AND ms.minute BETWEEN 1 AND 12
                GROUP BY ms.minute ORDER BY ms.minute ASC
                """,
                (rname,),
            ).fetchall():
                mi = int(minute)
                if mi <= 10 and wk is not None:
                    wpts.append({"m": mi, "w": float(wk)})
                if our_a is not None and opp_a is not None:
                    apts.append({"m": mi, "our": float(our_a), "opp": float(opp_a)})
            out["worker_curves"][rname] = wpts
            out["army_curves"][rname] = apts

        con.close()
    except Exception as exc:
        print(f"  [note] Rich telemetry fallback ({exc})", file=sys.stderr)

    return out


# ---------------------------------------------------------------------------
# 3. Clean Editorial SVG Charts (Anthropic Warm Palette)
# ---------------------------------------------------------------------------

def render_worker_curves_svg(
    worker_curves: Dict[str, List[Dict[str, float]]],
    pro_curves: Dict[str, Dict[int, float]],
    race: str,
) -> str:
    pts = worker_curves.get(race, [])
    pro = pro_curves.get(race, {})
    w, h = 560, 265
    pl, pr, pt, pb = 42, 24, 34, 38
    cw, ch = w - pl - pr, h - pt - pb
    max_w = 75.0

    def x_m(m: float) -> float:
        return pl + ((m - 1.0) / 9.0) * cw

    def y_w(val: float) -> float:
        return pt + ch - (max(0.0, min(max_w, val)) / max_w) * ch

    parts = [
        f'<svg viewBox="0 0 {w} {h}" class="chart-svg" role="img" '
        f'aria-label="{race} active workers over minutes 1 to 10 compared with Pro baseline">'
    ]
    for yv in (0, 20, 40, 60):
        yy = y_w(yv)
        parts.append(f'<line x1="{pl}" y1="{yy:.1f}" x2="{w-pr}" y2="{yy:.1f}" stroke="#E3E0D6" stroke-width="1" />')
        parts.append(f'<text x="{pl-8}" y="{yy+3.5:.1f}" text-anchor="end" fill="#7A7870" font-size="10.5">{yv}</text>')
    for mv in (1, 2, 4, 6, 8, 10):
        xx = x_m(mv)
        parts.append(f'<text x="{xx:.1f}" y="{h-pb+16}" text-anchor="middle" fill="#5E5D59" font-size="10.5">{mv}m</text>')

    # Pro dashed curve
    pro_items = sorted(pro.items())
    if pro_items:
        p_str = " ".join(f"{x_m(m):.1f},{y_w(v):.1f}" for m, v in pro_items)
        parts.append(
            f'<polyline fill="none" stroke="#4A6B82" stroke-width="2" stroke-dasharray="5,3" '
            f'stroke-linejoin="round" points="{p_str}" />'
        )
        for m, v in pro_items:
            parts.append(
                f'<circle cx="{x_m(m):.1f}" cy="{y_w(v):.1f}" r="3.1" fill="#4A6B82" stroke="#F4F2EA" stroke-width="1">'
                f"<title>Pro {race} at {m}m: {v:.0f} workers</title></circle>"
            )
        lm, lv = pro_items[-1]
        parts.append(
            f'<text x="{x_m(lm)-6:.1f}" y="{y_w(lv)-8:.1f}" text-anchor="end" fill="#4A6B82" font-size="10.5" font-weight="600">'
            f"Pro {lv:.0f}</text>"
        )

    # Mothman solid curve
    if pts:
        m_str = " ".join(f"{x_m(p['m']):.1f},{y_w(p['w']):.1f}" for p in pts)
        parts.append(
            f'<polyline fill="none" stroke="#C4633E" stroke-width="2.5" stroke-linejoin="round" points="{m_str}" />'
        )
        for p in pts:
            parts.append(
                f'<circle cx="{x_m(p["m"]):.1f}" cy="{y_w(p["w"]):.1f}" r="3.4" fill="#C4633E" stroke="#F4F2EA" stroke-width="1">'
                f"<title>Mothman {race} at {p['m']}m: {p['w']:.1f} workers</title></circle>"
            )
        lp = pts[-1]
        parts.append(
            f'<text x="{x_m(lp["m"]):.1f}" y="{min(h-pb-4, y_w(lp["w"])+18):.1f}" text-anchor="end" fill="#A34E2E" font-size="10.5" font-weight="600">'
            f"Mothman {lp['w']:.0f}</text>"
        )

    parts.append(
        f'<line x1="{pl}" y1="13" x2="{pl+18}" y2="13" stroke="#C4633E" stroke-width="2.5" />'
        f'<text x="{pl+23}" y="16.5" fill="#141413" font-size="11" font-weight="500">Mothman ({race})</text>'
        f'<line x1="{pl+148}" y1="13" x2="{pl+166}" y2="13" stroke="#4A6B82" stroke-width="2" stroke-dasharray="4,2" />'
        f'<text x="{pl+171}" y="16.5" fill="#141413" font-size="11" font-weight="500">Pro SC2 median</text>'
    )
    parts.append("</svg>")
    return "".join(parts)


def render_army_curves_svg(
    army_curves: Dict[str, List[Dict[str, float]]],
    race: str,
) -> str:
    pts = army_curves.get(race, [])
    w, h = 560, 265
    pl, pr, pt, pb = 48, 24, 34, 38
    cw, ch = w - pl - pr, h - pt - pb
    peak = max([3500.0] + [max(p["our"], p["opp"]) for p in pts])
    step = 1000 if peak <= 5000.0 else (2000 if peak <= 12000.0 else 5000)
    max_a = float(math.ceil(peak / step) * step)

    def x_m(m: float) -> float:
        return pl + ((m - 1.0) / 11.0) * cw

    def y_a(val: float) -> float:
        return pt + ch - (max(0.0, min(max_a, val)) / max_a) * ch

    parts = [
        f'<svg viewBox="0 0 {w} {h}" class="chart-svg" role="img" '
        f'aria-label="{race} army value over minutes 1 to 12 compared with opponents">'
    ]
    for yv in range(0, int(max_a) + 1, step):
        yy = y_a(yv)
        lbl = f"{yv//1000}k" if yv else "0"
        parts.append(f'<line x1="{pl}" y1="{yy:.1f}" x2="{w-pr}" y2="{yy:.1f}" stroke="#E3E0D6" stroke-width="1" />')
        parts.append(f'<text x="{pl-8}" y="{yy+3.5:.1f}" text-anchor="end" fill="#7A7870" font-size="10.5">{lbl}</text>')
    for mv in (2, 4, 6, 8, 10, 12):
        parts.append(f'<text x="{x_m(mv):.1f}" y="{h-pb+16}" text-anchor="middle" fill="#5E5D59" font-size="10.5">{mv}m</text>')

    if pts:
        opp_s = " ".join(f"{x_m(p['m']):.1f},{y_a(p['opp']):.1f}" for p in pts)
        our_s = " ".join(f"{x_m(p['m']):.1f},{y_a(p['our']):.1f}" for p in pts)
        parts.append(f'<polyline fill="none" stroke="#9C988E" stroke-width="2" stroke-dasharray="4,3" points="{opp_s}" />')
        parts.append(f'<polyline fill="none" stroke="#C4633E" stroke-width="2.5" stroke-linejoin="round" points="{our_s}" />')
        for p in pts:
            parts.append(
                f'<circle cx="{x_m(p["m"]):.1f}" cy="{y_a(p["our"]):.1f}" r="3.2" fill="#C4633E">'
                f"<title>{race} at {p['m']}m: Mothman {p['our']:,.0f} vs Opp {p['opp']:,.0f}</title></circle>"
            )
        lp = pts[-1]
        parts.append(
            f'<text x="{x_m(lp["m"])-4:.1f}" y="{y_a(lp["our"])+14:.1f}" text-anchor="end" fill="#A34E2E" font-size="10.5" font-weight="600">'
            f"{lp['our']/1000:.1f}k</text>"
        )
        parts.append(
            f'<text x="{x_m(lp["m"])-4:.1f}" y="{max(pt+10, y_a(lp["opp"])-8):.1f}" text-anchor="end" fill="#5E5D59" font-size="10.5" font-weight="600">'
            f"Opp {lp['opp']/1000:.1f}k</text>"
        )

    parts.append(
        f'<line x1="{pl}" y1="13" x2="{pl+18}" y2="13" stroke="#C4633E" stroke-width="2.5" />'
        f'<text x="{pl+23}" y="16.5" fill="#141413" font-size="11" font-weight="500">Mothman ({race})</text>'
        f'<line x1="{pl+148}" y1="13" x2="{pl+166}" y2="13" stroke="#9C988E" stroke-width="2" stroke-dasharray="4,2" />'
        f'<text x="{pl+171}" y="16.5" fill="#141413" font-size="11" font-weight="500">Opponent average</text>'
    )
    parts.append("</svg>")
    return "".join(parts)


def render_supply_block_svg(matchups: Dict[str, Dict[str, Any]]) -> str:
    w, h = 560, 250
    pl, pr, pt, pb = 52, 46, 28, 30
    cw = w - pl - pr
    max_sb = 8.0

    def x_s(v: float) -> float:
        return pl + (max(0.0, min(max_sb, v)) / max_sb) * cw

    parts = [f'<svg viewBox="0 0 {w} {h}" class="chart-svg" role="img" aria-label="Supply-blocked percentage by matchup">']
    for pct in (0, 2, 4, 6, 8):
        xx = x_s(pct)
        parts.append(f'<line x1="{xx:.1f}" y1="{pt}" x2="{xx:.1f}" y2="{h-pb}" stroke="#E3E0D6" stroke-width="1" />')
        parts.append(f'<text x="{xx:.1f}" y="{h-pb+15}" text-anchor="middle" fill="#7A7870" font-size="10">{pct}%</text>')
    # 4% steady target line
    x4 = x_s(4.0)
    parts.append(
        f'<line x1="{x4:.1f}" y1="{pt-4}" x2="{x4:.1f}" y2="{h-pb}" stroke="#4A6B82" stroke-width="1.2" stroke-dasharray="3,3" />'
        f'<text x="{x4+4:.1f}" y="{pt-7}" fill="#4A6B82" font-size="9.5" font-weight="600">4% steady target</text>'
    )
    row_h = (h - pt - pb) / len(MATCHUPS_ORDER)
    for idx, mu in enumerate(MATCHUPS_ORDER):
        sb = float(matchups.get(mu, {}).get("local", {}).get("sb", 0.0))
        yy = pt + idx * row_h + 3
        bw = max(2.0, x_s(sb) - pl)
        fill = "#2F6B48" if sb <= 2.5 else ("#4A6B82" if sb <= 4.2 else "#C4633E")
        parts.append(f'<text x="{pl-8}" y="{yy+11:.1f}" text-anchor="end" fill="#141413" font-size="11" font-weight="600">{mu}</text>')
        parts.append(f'<rect x="{pl}" y="{yy:.1f}" width="{bw:.1f}" height="12" rx="2.5" fill="{fill}"><title>{mu}: {sb:.1f}% supply-blocked</title></rect>')
        parts.append(f'<text x="{pl+bw+6:.1f}" y="{yy+10.5:.1f}" fill="#4A4945" font-size="10.5">{sb:.1f}%</text>')
    parts.append("</svg>")
    return "".join(parts)


# ---------------------------------------------------------------------------
# 4. Interactive Section Builders (Zero Walls of Text!)
# ---------------------------------------------------------------------------

def render_video_element(
    *,
    src: str,
    poster: str,
    title: str,
    download_url: Optional[str] = None,
    playable_mp4: bool = True,
) -> str:
    """Render an iOS-Safari-safe video player (when same-origin MP4) or crisp poster+download card."""
    esc_title = html.escape(title)
    esc_src = html.escape(src, quote=True)
    esc_poster = html.escape(poster, quote=True) if poster else ""
    esc_dl = html.escape(download_url or src, quote=True)
    if playable_mp4:
        p_attr = f' poster="{esc_poster}"' if esc_poster else ""
        return (
            f'<div class="clip-video-wrap">'
            f'<video class="clip-video" controls playsinline webkit-playsinline preload="none"{p_attr}>'
            f'<source src="{esc_src}" type="video/mp4" />'
            f"</video>"
            f"</div>"
            f'<div class="video-bar">'
            f'<button type="button" class="text-btn video-theater-btn" '
            f'data-video-src="{esc_src}" data-video-poster="{esc_poster}" data-video-title="{esc_title}">Expand</button>'
            f'<a class="text-btn" href="{esc_dl}" target="_blank" rel="noopener noreferrer">Download MP4</a>'
            f"</div>"
        )
    # Archived external MP4 fallback (never renders a broken iOS AVPlayer box!)
    if esc_poster:
        return (
            f'<img class="clip-img" loading="lazy" decoding="async" src="{esc_poster}" alt="{esc_title}" '
            f'data-lightbox-src="{esc_poster}" data-lightbox-alt="{esc_title}" />'
            f'<div class="video-bar">'
            f'<a class="text-btn" href="{esc_dl}" target="_blank" rel="noopener noreferrer">Download MP4</a>'
            f'<a class="text-btn" href="{esc_poster}" target="_blank" rel="noopener noreferrer">Still frame</a>'
            f"</div>"
        )
    return (
        f'<div class="video-bar">'
        f'<a class="text-btn" href="{esc_dl}" target="_blank" rel="noopener noreferrer">Download MP4</a>'
        f"</div>"
    )


def render_loop_diagram_section(rich: Dict[str, Any], section_num: str = "Section 2") -> str:
    lp = rich["live_perf"]
    a3 = rich["arena3"]
    cb = rich.get("current_build") or {}
    live_ship_num = int(cb.get("live_ship_num") or cb.get("ship_num") or 29)
    nodes = [
        {
            "id": "live",
            "title": "1. Live & Practice Replays",
            "badge": "Step 1 · Telemetry",
            "what": (
                "Twelve active Mothman bots (v1 long-running macro, v2 current-season macro, and Version C early-pressure) "
                "play continuously on AI Arena alongside local benchmark streams. Every replay is parsed into worker counts, "
                "army values, concave geometry, gas-starvation flags, and 7-dimension belief checkpoints."
            ),
            "why": (
                "Raw win rate bounces over small samples. Logging minute-by-minute economy curves, battle geometry, "
                "and fault flags exposes silent regressions even in games Mothman wins."
            ),
            "metric": f"{lp['prod_replays']} public AI Arena replays · {lp['total_replays']:,} total indexed matches",
        },
        {
            "id": "forensics",
            "title": "2. Automated Replay Forensics",
            "badge": "Step 2 · Diagnosis",
            "what": (
                "Automated replay analyzers inspect the worst live and local losses along their match timelines: "
                "fog-of-war belief accuracy, gas-rich mineral stalls, siege-line standoffs, and worker-rush pulls."
            ),
            "why": (
                "Starting from replay evidence isolates repeatable game-physics or architectural faults instead of guessing, "
                "and prevents brittle patches tuned to a single opponent or map."
            ),
            "metric": "Zero opponent-name or map-name hardcoding · Every change derives from SC2 physics or pro data",
        },
        {
            "id": "code",
            "title": "3. Layered Fixes & Generality Audit",
            "badge": "Step 3 · Gate 0.5",
            "what": (
                "Each change lands inside the strict 5-layer downward architecture (perception, 7-dimension belief, "
                "declarative macro and escrow, operation control, tactical micro, and wire governor) and must pass "
                "our automated generality and layering audit before any test runs."
            ),
            "why": (
                "Enforcing single-authority escrow, zero hardcoded APM tiers, shared Layer 1 perception, and "
                "struct ABI parity stops duplicate valves and monolith drift before code ever compiles."
            ),
            "metric": "0 generality hits · 0 hardcoded APM tiers · 7/7 belief dimensions & Layer 1 perception wired",
        },
        {
            "id": "verify",
            "title": "4. Fast CPU Regression & Formal Checks",
            "badge": "Step 4 · Gate 1 (CPU)",
            "what": (
                "Before launching StarCraft II containers, the candidate compiles into an isolated temporary bytecode "
                "directory and runs Racket unit suites, strict wire-reject tactics checks, patch-resilience suites, "
                "and SMV formal deadlock proofs."
            ),
            "why": (
                "Catching a broken invariant, rejected command, or spending deadlock in minutes on CPU keeps broken "
                "candidates out of the StarCraft II evaluation queue and leaves zero compiled artifacts in the repo."
            ),
            "metric": "Isolated CPU compile · Unit suites, strict tactics harness & SMV formal checks",
        },
        {
            "id": "daemon",
            "title": "5. CoW Snapshot & Background Daemon",
            "badge": "Step 5 · Zero-Lock Eval",
            "what": (
                "Verified candidates freeze onto an immutable Btrfs Copy-on-Write snapshot with precompiled bytecode. "
                "Our continuous background daemon streams 84 ladder matches across 4 ladder workers and 410 real-SC2 "
                "tactical drills on a dedicated tactics worker (nice -n 10, 9-second stagger, 720-second timeout)."
            ),
            "why": (
                "Running containers against immutable snapshots eliminates repository locks completely: active "
                "development continues on fresh Jujutsu changes while full 84-match and 410-drill evaluations stream."
            ),
            "metric": "4 ladder + 1 tactics workers · 84 matches + 410 real-SC2 drills · Zero coding lock",
        },
        {
            "id": "promote",
            "title": "6. Zero-Rerun Export & 5-ELF Smoke",
            "badge": "Step 6 · Release Gate",
            "what": (
                "Completed daemon shards export directly into canonical scorecards with zero duplicate simulation. "
                "Candidates that beat the live bot head-to-head and clear the 14 Core + 12 held-out benchmark "
                "compile into five standalone Linux BotZips (Z, T, P, X, and XC) for a real StarCraft II smoke check."
            ),
            "why": (
                "Zero-rerun export removes hours of redundant benchmarking, while testing the exact compiled "
                "standalone binaries verifies startup, step latency, and zero errors before live upload."
            ),
            "metric": "Zero-rerun scorecard export · 5/5 compiled standalone BotZips verified (14.56 ms avg step)",
        },
        {
            "id": "ship",
            "title": "7. 12-Bot Deploy & Public Report",
            "badge": "Step 7 · Live Release",
            "what": (
                "Passing packages deploy across all twelve live AI Arena accounts (four v1 macro, four v2 macro, "
                "and four Version C early-pressure bots). Post-deploy matches are checked for zero crashes, and "
                "this public report clears an independent editorial and Playwright visual QA review before publish."
            ),
            "why": (
                "Verifying every live account after upload and auditing report figures against raw telemetry keeps "
                "the ladder fleet crash-free and the public numbers honest."
            ),
            "metric": f"{live_ship_num} live releases shipped across 12 AI Arena bots (v1, v2 & Version C)",
        },
        {
            "id": "flywheel",
            "title": "Continuous Flywheel Telemetry",
            "badge": "Process Check",
            "what": (
                "Every run appends timing, anomaly, and outcome telemetry to our campaign log across 111 logged runs "
                "and 29 live releases, and highlights repeat-edit hotspots and slow pipeline stages."
            ),
            "why": (
                "Reviewing process bottlenecks drove the shift from blocking 30-minute sequential benchmarks "
                "to immutable-snapshot continuous background evaluation with zero-rerun promotion."
            ),
            "metric": f"111 logged runs · {live_ship_num} shipped releases · Continuous background evaluation",
        },
    ]
    nodes_json = json.dumps(nodes, ensure_ascii=False).replace("</", "<\\/")

    loop_svg = f"""
<svg viewBox="0 0 760 445" class="diagram-svg" id="loop-svg" role="img" aria-label="Seven-step continuous evaluation and release cycle diagram">
  <defs>
    <marker id="arr-outer" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6.5" markerHeight="6.5" orient="auto-start-reverse">
      <path d="M 0 1.5 L 8.5 5 L 0 8.5 z" fill="#8C877A" />
    </marker>
    <marker id="arr-fw" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6.5" markerHeight="6.5" orient="auto-start-reverse">
      <path d="M 0 1.5 L 8.5 5 L 0 8.5 z" fill="#C4633E" />
    </marker>
  </defs>

  <!-- Subtle outer track guide -->
  <ellipse cx="380" cy="224" rx="286" ry="172" fill="none" stroke="#E5E1D6" stroke-width="1.5" stroke-dasharray="4,4" />

  <!-- Clockwise outer arrows -->
  <path d="M 476 56 Q 528 62 558 84" fill="none" stroke="#8C877A" stroke-width="2" marker-end="url(#arr-outer)" />
  <path d="M 656 146 Q 674 176 666 206" fill="none" stroke="#8C877A" stroke-width="2" marker-end="url(#arr-outer)" />
  <path d="M 636 274 Q 618 308 592 330" fill="none" stroke="#8C877A" stroke-width="2" marker-end="url(#arr-outer)" />
  <path d="M 490 378 L 466 382" fill="none" stroke="#8C877A" stroke-width="2" marker-end="url(#arr-outer)" />
  <path d="M 296 382 L 270 378" fill="none" stroke="#8C877A" stroke-width="2" marker-end="url(#arr-outer)" />
  <path d="M 152 332 Q 116 286 112 228" fill="none" stroke="#8C877A" stroke-width="2" marker-end="url(#arr-outer)" />
  <path d="M 156 144 Q 204 82 280 60" fill="none" stroke="#8C877A" stroke-width="2" marker-end="url(#arr-outer)" />

  <!-- Process check dashed arrows -->
  <path d="M 380 348 L 380 288" fill="none" stroke="#C4633E" stroke-width="2" stroke-dasharray="5,3" marker-end="url(#arr-fw)" />
  <text x="388" y="324" fill="#A34E2E" font-size="10.5" font-weight="600">Shard metrics</text>
  <path d="M 462 184 Q 504 162 532 146" fill="none" stroke="#C4633E" stroke-width="2" stroke-dasharray="5,3" marker-end="url(#arr-fw)" />
  <path d="M 298 258 Q 252 292 224 326" fill="none" stroke="#C4633E" stroke-width="2" stroke-dasharray="5,3" marker-end="url(#arr-fw)" />
  <text x="200" y="286" fill="#A34E2E" font-size="10.5" font-weight="600">Zero-rerun</text>

  <!-- Node 0: Top Center -->
  <g class="svg-node is-active" data-loop-idx="0" tabindex="0" role="button" aria-label="1. Live and Practice Replays">
    <rect x="284" y="20" width="192" height="62" rx="10" class="node-bg" />
    <text x="380" y="44" text-anchor="middle" class="node-title">1. Live &amp; Practice Replays</text>
    <text x="380" y="63" text-anchor="middle" class="node-sub">12 AI Arena bots + local</text>
  </g>

  <!-- Node 1: Top Right -->
  <g class="svg-node" data-loop-idx="1" tabindex="0" role="button" aria-label="2. Replay Forensics">
    <rect x="536" y="84" width="184" height="62" rx="10" class="node-bg" />
    <text x="628" y="108" text-anchor="middle" class="node-title">2. Replay Forensics</text>
    <text x="628" y="127" text-anchor="middle" class="node-sub">Belief, economy &amp; concaves</text>
  </g>

  <!-- Node 2: Mid Right -->
  <g class="svg-node" data-loop-idx="2" tabindex="0" role="button" aria-label="3. Layered Fixes and Audit">
    <rect x="556" y="210" width="190" height="62" rx="10" class="node-bg" />
    <text x="651" y="234" text-anchor="middle" class="node-title">3. Layered Fixes &amp; Audit</text>
    <text x="651" y="253" text-anchor="middle" class="node-sub">5-layer DAG + generality check</text>
  </g>

  <!-- Node 3: Bottom Right -->
  <g class="svg-node" data-loop-idx="3" tabindex="0" role="button" aria-label="4. CPU Regression and SMV">
    <rect x="494" y="336" width="184" height="62" rx="10" class="node-bg" />
    <text x="586" y="360" text-anchor="middle" class="node-title">4. CPU Tests &amp; SMV</text>
    <text x="586" y="379" text-anchor="middle" class="node-sub">Isolated compile &amp; unit suites</text>
  </g>

  <!-- Node 4: Bottom Center -->
  <g class="svg-node" data-loop-idx="4" tabindex="0" role="button" aria-label="5. CoW Snapshot Daemon">
    <rect x="298" y="354" width="164" height="62" rx="10" class="node-bg" />
    <text x="380" y="378" text-anchor="middle" class="node-title">5. CoW Eval Daemon</text>
    <text x="380" y="397" text-anchor="middle" class="node-sub">84 matches + 410 drills</text>
  </g>

  <!-- Node 5: Bottom Left -->
  <g class="svg-node" data-loop-idx="5" tabindex="0" role="button" aria-label="6. Export and ELF Smoke">
    <rect x="68" y="336" width="198" height="62" rx="10" class="node-bg" />
    <text x="167" y="360" text-anchor="middle" class="node-title">6. Export &amp; 5-ELF Smoke</text>
    <text x="167" y="379" text-anchor="middle" class="node-sub">Zero-rerun + 5 BotZips</text>
  </g>

  <!-- Node 6: Top Left -->
  <g class="svg-node" data-loop-idx="6" tabindex="0" role="button" aria-label="7. Deploy 12 Bots">
    <rect x="30" y="150" width="184" height="68" rx="10" class="node-bg" />
    <text x="122" y="177" text-anchor="middle" class="node-title">7. Deploy &amp; Report</text>
    <text x="122" y="196" text-anchor="middle" class="node-sub">12 bots (v1, v2, C) → Arena</text>
  </g>

  <!-- Node 7: CENTER HUB -->
  <g class="svg-node node-flywheel" data-loop-idx="7" tabindex="0" role="button" aria-label="Continuous Flywheel Telemetry">
    <rect x="256" y="176" width="248" height="106" rx="14" class="node-bg-fw" />
    <text x="380" y="201" text-anchor="middle" class="node-kicker-fw">CONTINUOUS FLYWHEEL</text>
    <text x="380" y="223" text-anchor="middle" class="node-title">Zero-Lock Eval Pipeline</text>
    <text x="380" y="243" text-anchor="middle" class="node-sub">111 logged runs · {live_ship_num} releases</text>
    <text x="380" y="261" text-anchor="middle" class="node-sub">Immutable snapshots keep coding open</text>
  </g>
</svg>
"""

    first = nodes[0]
    return f"""
<section class="section-rule wide-col" id="loop-section">
  <div class="section-head">
    <h2 class="section-kicker">How We Test and Ship Changes</h2>
    <p class="section-intro">
      Every update clears a seven-step pipeline built around immutable Btrfs snapshots and a continuous background
      evaluation daemon: generality and layering checks run first, isolated CPU tests and formal proofs verify invariants,
      and full 84-match plus 410-drill evaluations stream in the background while active coding continues unlocked.
    </p>
  </div>
  <div class="interactive-panel">
    <div class="diagram-stage">{loop_svg}</div>
    <div class="detail-drawer" id="loop-detail">
      <div class="detail-top-row">
        <div class="detail-title" id="loop-detail-title">{html.escape(first["title"])}</div>
        <span class="detail-badge" id="loop-detail-badge">{html.escape(first["badge"])}</span>
      </div>
      <div class="explain-grid">
        <div>
          <div class="mini-kicker">What happens here</div>
          <p class="detail-body" id="loop-detail-what">{html.escape(first["what"])}</p>
        </div>
        <div>
          <div class="mini-kicker">Why it matters</div>
          <p class="detail-body" id="loop-detail-why">{html.escape(first["why"])}</p>
        </div>
      </div>
      <div class="detail-metric" id="loop-detail-metric">{html.escape(first["metric"])}</div>
    </div>
  </div>
  <script>window.__LOOP_STAGES__ = {nodes_json};</script>
</section>
"""


def render_economy_stalls_history_details() -> str:
    return """
  <details style="margin-top:1.1rem;">
    <summary>Economy stalls addressed in Loops 49–51</summary>
    <p class="prose-tight" style="margin-top:0.65rem;">
      Across Loops 42–48 and earlier ladder builds, most macro losses traced to seven recurring economy stalls.
      Loops 49 through 51 shipped four general fallback checks to unstick blocked builds, rebalance mineral and gas workers,
      build supply ahead of production spikes, and resume halted structures. Those checks cut high-gas/low-mineral
      imbalances by 58% (12 to 5), zero-income stalls by 43% (7 to 4), and escrow lockouts by 41% (17 to 10).
    </p>
    <div class="table-wrap" style="margin-bottom:0.5rem;">
      <table>
        <thead>
          <tr>
            <th>Economy Stall</th>
            <th style="text-align:right">Baseline (L42–48)</th>
            <th style="text-align:right">Loss Rate</th>
            <th>Shipped Fallback (L49–51)</th>
          </tr>
        </thead>
        <tbody>
          <tr><td><strong>Supply-blocked on the minute</strong> (&lt;195 supply)</td><td style="text-align:right">168 (32.4%)</td><td style="text-align:right">81.1%</td><td>Queue supply based on active production rate</td></tr>
          <tr><td><strong>Worker count stalls early</strong> (&le;24 at 5m or &le;36 at 8m)</td><td style="text-align:right">123 (23.7%)</td><td style="text-align:right">87.8%</td><td>Enforce worker floors &amp; transfer off mined-out bases</td></tr>
          <tr><td><strong>Stuck saving cash for an unplaceable building</strong></td><td style="text-align:right">95 (18.3%)</td><td style="text-align:right">50.5%</td><td>Retry builder, widen placement search, then release cash</td></tr>
          <tr><td><strong>Too much gas with no minerals</strong> (or 0 gas workers at 5m+)</td><td style="text-align:right">72 / 63</td><td style="text-align:right">66.7% / 42.7%</td><td>Move workers from gas to minerals at 450G / &lt;200M</td></tr>
          <tr><td><strong>Zero mineral income for a full cycle</strong> (&ge;5 workers, 2m+)</td><td style="text-align:right">49 (9.4%)</td><td style="text-align:right">63.9%</td><td>Force workers back to open mineral patches or expand</td></tr>
          <tr><td><strong>Terran opening stalls before Factory/Starport finish</strong></td><td style="text-align:right">32 (6.2%)</td><td style="text-align:right">90.6%</td><td>Send replacement SCV to finish halted Terran buildings</td></tr>
          <tr><td><strong>Unspent cash during early rushes or blocked build spots</strong></td><td style="text-align:right">15 / 10</td><td style="text-align:right">100.0%</td><td>Widen build-spot search &amp; spend idle minerals on units</td></tr>
        </tbody>
      </table>
    </div>
  </details>
"""


def render_architecture_section(
    rich: Dict[str, Any],
    section_num: str = "Section 4",
    include_history_details: bool = False,
) -> str:
    lp = rich["live_perf"]
    cb = rich.get("current_build") or {}
    t_sb = ((cb.get("by_race") or {}).get("Terran") or {}).get("ext", {}).get("sb", 2.3)

    pieces = {
        "sc2": {
            "title": "StarCraft II Engine (22.4 Steps / Sec)",
            "badge": "Game State · 45 ms Tick",
            "what": "Every 45 milliseconds, StarCraft II sends everything visible on the map: our units, resources, building progress, live game-data ability tables, and enemy units outside the fog of war.",
            "connects": "Streams raw observations into Layer 1 Unified Frame Perception and executes the governed command batch returned by Layer 0 at the end of the step.",
            "perf": "19.96 ms average / 35.9 ms p95 step time across 84 games (14.56 ms standalone ELF smoke vs. 200 ms tournament limit)",
        },
        "l1": {
            "title": "Layer 1: Unified Frame Perception",
            "badge": "Single O(N) Pass → Layers 1.5, 2, 3 & 4",
            "what": "Performs one single O(N) scan per game frame to build an immutable snapshot: pre-classified ally and enemy unit partitions, O(1) type counts, 4.0-tile integer spatial grids, canonical town-hall perimeter threat signals, and Nydus or worker-rush alerts.",
            "connects": "Passed once at frame entry through a zero-overhead Typed Racket bridge so Layers 1.5, 2, 3, and 4 all share the exact same battlefield state with zero duplicate raw-list scans.",
            "perf": "~0.12 ms/frame on 200-supply armies · Shared across all macro, posture, and micro layers",
        },
        "l15": {
            "title": "Layer 1.5: 7-Dimension Opponent World Model",
            "badge": "Fog-of-War Belief → Layers 2, 3 & 4",
            "what": "Infers hidden enemy state across seven dimensions: bases, gases, workers, income and unaccounted spend, production and imminent supply, army and threat, and upgrades, paired with Bayesian rush, proxy, and cloak posteriors.",
            "connects": "Exposes structured opponent-belief signals consumed by Layer 2 macro planning, Layer 3 operation posture, and Layer 4 detection and defense modules while filtering out hallucinations and Broodlings.",
            "perf": "0.86 upgrade F1 (88.6% precision, 83.6% recall across 673 checkpoints) · All 7 dimensions wired end-to-end",
        },
        "l2": {
            "title": "Layer 2: Declarative Macro Plan & Single-Authority Escrow",
            "badge": "Macro & Spending → Layer 0",
            "what": "Declares what we want from pro-backed matchup build orders, Version C cheese playbooks, and reactive tech trees, while one single-authority mineral, gas, and larva escrow engine decides when to spend, save, expand, or pull excess gas workers.",
            "connects": "Reads Layer 1 perception and Layer 1.5 opponent beliefs to issue conflict-free macro actions with zero escrow bypasses or parallel gas valves.",
            "perf": f"Gas-surplus pullback cut gas-rich mineral starvation 76% (25% to 6%) · Terran supply-blocked {t_sb:.1f}%",
        },
        "l3": {
            "title": "Layer 3: Unified Operation Controller",
            "badge": "Single Posture Authority → Layer 4",
            "what": "Acts as the sole authority for army operational posture: home defense, pre-arc hold, staging, flank rotation, commit push, or regroup retreat, guided by air-vs-ground siege-breaker parity, local fight odds, and a 112-frame home-threat holdover.",
            "connects": "Consumes Layer 1 perception, Layer 1.5 enemy threat beliefs, and map geometry, then passes one unified posture plan down to Layer 4 tactical modules.",
            "perf": "Zero parallel retreat flags · Own-territory defense never emits premature retreats",
        },
        "l4": {
            "title": "Layer 4: Tactical Micro, Spellcasters & Transports",
            "badge": "Pure Combat Execution → Layer 0",
            "what": "Executes concave and ramp positioning, Stalker Blink and ranged kiting, targeted spellcasters (Storm, EMP, Matrix, Abduct, Fungal), transport and Nydus unload locks, cloaked-unit and detector safety, and multiprong raids.",
            "connects": "Follows Layer 3 posture and reads Layer 1 spatial grids without making macro spend decisions, then submits typed combat orders to Layer 0.",
            "perf": "61.0% pass rate across 295 tactical drills (180 of 295) · Spellcasters +19.0 percentage points in Release #29",
        },
        "l0": {
            "title": "Layer 0: Native Protobuf Wire & Dynamic Command Governor",
            "badge": "O(K log K) Output → StarCraft II",
            "what": "Scores every candidate command by continuous value-per-event-cost with a live EMA budget reserve under a single max-APM cap (zero hardcoded APM tiers), enforces SC2 4.10 vs. 5.0+ ability availability, and drops redundant clicks.",
            "connects": "Encodes approved Layer 2 macro and Layer 4 combat actions into one clean native protobuf batch delivered to StarCraft II every 45 milliseconds.",
            "perf": f"{lp['wire_rejects']} rejected game commands across 84 games · Pure Racket standalone ELF (36.9 MB BotZip)",
        },
    }

    walkthroughs = {
        "explore": {
            "label": "Inspect Layers",
            "active": ["l2"],
            "title": "Click any layer on the diagram to see what it owns",
            "steps": [],
        },
        "macro": {
            "label": "Example: Taking a 2nd Base",
            "active": ["sc2", "l1", "l15", "l2", "l0"],
            "title": "How Mothman saves 400 minerals for a second Nexus at 1:30 without Stalkers draining the bank",
            "steps": [
                "1. Layer 1 Unified Frame Perception captures 350 minerals, 20 Probes, and clear natural-choke perimeter signals in one O(N) pass.",
                "2. Layer 1.5 Opponent World Model confirms low early-rush probability so expanding stays safe.",
                "3. Layer 2 Declarative Macro Plan ranks Nexus #2 against pro timing targets, and the Single-Authority Escrow Engine reserves 400 minerals so cheaper Stalkers cannot spend the bank first.",
                "4. Layer 0 Dynamic Command Governor schedules the Build Nexus command and locks the builder Probe so routine mining cannot pull it away.",
            ],
        },
        "rush": {
            "label": "Example: 15-Probe Rush",
            "active": ["sc2", "l1", "l15", "l2", "l3", "l4", "l0"],
            "title": "How the 5-layer engine responds when 15 enemy Probes rush the main base at 1:00",
            "steps": [
                "1. Layer 1 Unified Frame Perception flags 12+ enemy workers crossing the map and entering the home town-hall perimeter.",
                "2. Layer 1.5 Opponent World Model raises the all-in worker-rush posterior and alerts both macro and combat layers.",
                "3. Layer 2 Escrow cancels unfinished greedy expansions or gas structures for a 75% refund and prioritizes immediate defenders.",
                "4. Layer 3 Operation Controller locks posture to home defense, Layer 4 Tactical Micro clumps defending workers around the mineral line, and Layer 0 dispatches urgent combat commands ahead of routine mining.",
            ],
        },
        "cloak": {
            "label": "Example: Cloaked Banshee",
            "active": ["sc2", "l1", "l15", "l2", "l3", "l4", "l0"],
            "title": "How the engine handles cloaked Banshees before they wipe a mineral line",
            "steps": [
                "1. Layer 1 Unified Frame Perception detects an enemy Starport with a Tech Lab or cloaked units damaging workers.",
                "2. Layer 1.5 Opponent World Model latches the cloak threat posterior while filtering out Sentry hallucinations.",
                "3. Layer 2 Declarative Macro Plan and Escrow reserve minerals and gas for detection (Observer, Spore Crawler, Missile Turret, or Raven) ahead of normal army.",
                "4. Layer 3 holds home defense while Layer 4 Stealth Safety pulls exposed workers until detection reveals the Banshee, then focus-fires through Layer 0.",
            ],
        },
    }

    pieces_json = json.dumps(pieces, ensure_ascii=False).replace("</", "<\\/")
    walks_json = json.dumps(walkthroughs, ensure_ascii=False).replace("</", "<\\/")

    arch_svg = """
<svg viewBox="0 0 760 648" class="diagram-svg" id="arch-svg" role="img" aria-label="Release 29 strict 5-layer downward architecture: StarCraft II feeds Layer 1 Unified Frame Perception and Layer 1.5 7-Dimension Opponent World Model into Layer 2 Macro Plan and Escrow, Layer 3 Operation Controller, Layer 4 Tactical Micro, and Layer 0 Native Protobuf Wire and Dynamic Command Governor">
  <defs>
    <marker id="arr-arch" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6" markerHeight="6" orient="auto-start-reverse">
      <path d="M 0 1.5 L 8.5 5 L 0 8.5 z" fill="#8C877A" />
    </marker>
    <marker id="arr-ret" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6.5" markerHeight="6.5" orient="auto-start-reverse">
      <path d="M 0 1.5 L 8.5 5 L 0 8.5 z" fill="#4A6B82" />
    </marker>
    <marker id="arr-fb" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6" markerHeight="6" orient="auto-start-reverse">
      <path d="M 0 1.5 L 8.5 5 L 0 8.5 z" fill="#C4633E" />
    </marker>
  </defs>

  <!-- Right-side feedback loop arrow: Layer 0 Wire Governor -> StarCraft II -->
  <path d="M 684 590 L 730 590 L 730 42 L 690 42" fill="none" stroke="#4A6B82" stroke-width="2.2" marker-end="url(#arr-ret)" />
  <text x="742" y="316" text-anchor="middle" fill="#4A6B82" font-size="11" font-weight="600" transform="rotate(-90 742 316)">Governed protobuf commands 22×/sec</text>

  <!-- ROW 1: StarCraft II Engine -->
  <g class="svg-node arch-svg-node" data-arch-id="sc2" tabindex="0" role="button" aria-label="StarCraft II Engine">
    <rect x="30" y="14" width="654" height="56" rx="10" class="node-bg-dark" />
    <text x="357" y="37" text-anchor="middle" fill="#FAF9F5" font-size="14" font-weight="600">StarCraft II Engine (22.4 steps/sec · every 45 ms)</text>
    <text x="357" y="55" text-anchor="middle" fill="#D4D0C5" font-size="11.5">Visible units, resources, supply, live ability tables, and fog-of-war terrain</text>
  </g>

  <line x1="357" y1="70" x2="357" y2="96" stroke="#8C877A" stroke-width="2" marker-end="url(#arr-arch)" />

  <!-- ROW 2: Layer 1 Unified Frame Perception -->
  <g class="svg-node arch-svg-node" data-arch-id="l1" tabindex="0" role="button" aria-label="Layer 1 Unified Frame Perception">
    <rect x="30" y="100" width="654" height="72" rx="10" class="node-bg" />
    <text x="357" y="121" text-anchor="middle" class="node-kicker-fw">LAYER 1 · SINGLE O(N) PASS (~0.12 MS/FRAME)</text>
    <text x="357" y="141" text-anchor="middle" class="node-title">Unified Frame Perception</text>
    <text x="357" y="159" text-anchor="middle" class="node-sub">4.0-tile integer spatial grids, unit partitions, home-perimeter threat signals, zero-overhead Typed Racket bridge</text>
  </g>

  <line x1="357" y1="172" x2="357" y2="198" stroke="#C4633E" stroke-width="2" marker-end="url(#arr-fb)" />

  <!-- ROW 3: Layer 1.5 Opponent World Model -->
  <g class="svg-node arch-svg-node" data-arch-id="l15" tabindex="0" role="button" aria-label="Layer 1.5 7-Dimension Opponent World Model">
    <rect x="30" y="202" width="654" height="74" rx="10" class="node-bg-accent" />
    <text x="357" y="223" text-anchor="middle" class="node-kicker-fw">LAYER 1.5 · FOG-OF-WAR BAYESIAN INFERENCE (0.86 UPGRADE F1)</text>
    <text x="357" y="243" text-anchor="middle" class="node-title">7-Dimension Opponent World Model</text>
    <text x="357" y="261" text-anchor="middle" class="node-sub">Bases, gases, workers, income/unaccounted spend, production/supply, army/threat, upgrades &amp; rush/cloak posteriors</text>
  </g>

  <!-- Branching downward arrows to Layer 2 (left) and Layer 3 (right) -->
  <line x1="189" y1="276" x2="189" y2="310" stroke="#8C877A" stroke-width="2" marker-end="url(#arr-arch)" />
  <line x1="525" y1="276" x2="525" y2="310" stroke="#8C877A" stroke-width="2" marker-end="url(#arr-arch)" />
  <text x="178" y="298" text-anchor="end" fill="#7A7870" font-size="10.5">Economy &amp; tech signals</text>
  <text x="536" y="298" fill="#7A7870" font-size="10.5">Threat &amp; siege signals</text>

  <!-- ROW 4: Layer 2 (Left: Macro + Escrow) & Layer 3 (Right: Unified Operation Controller) -->
  <g class="svg-node arch-svg-node is-active" data-arch-id="l2" tabindex="0" role="button" aria-label="Layer 2 Declarative Macro Plan and Single-Authority Escrow">
    <rect x="30" y="314" width="318" height="198" rx="10" class="node-bg" />
    <text x="189" y="338" text-anchor="middle" class="node-kicker-fw">LAYER 2 · SINGLE SPENDING AUTHORITY</text>
    <text x="189" y="360" text-anchor="middle" class="node-title">Declarative Macro Plan</text>
    <text x="189" y="380" text-anchor="middle" class="node-title">&amp; Escrow Engine</text>
    <text x="189" y="406" text-anchor="middle" class="node-sub">9 macro build orders &amp; 18 Version C cheeses</text>
    <text x="189" y="425" text-anchor="middle" class="node-sub">Pro timing baselines &amp; reactive tech DAGs</text>
    <text x="189" y="444" text-anchor="middle" class="node-sub">Unified mineral, gas &amp; larva escrow</text>
    <text x="189" y="463" text-anchor="middle" class="node-sub">Gas-surplus pullback (-76% starvation)</text>
    <text x="189" y="489" text-anchor="middle" fill="#A34E2E" font-size="10.5" font-weight="600">Zero escrow bypasses or parallel valves</text>
  </g>

  <g class="svg-node arch-svg-node" data-arch-id="l3" tabindex="0" role="button" aria-label="Layer 3 Unified Operation Controller">
    <rect x="366" y="314" width="318" height="86" rx="10" class="node-bg" />
    <text x="525" y="335" text-anchor="middle" class="node-kicker-fw">LAYER 3 · SOLE POSTURE AUTHORITY</text>
    <text x="525" y="355" text-anchor="middle" class="node-title">Unified Operation Controller</text>
    <text x="525" y="374" text-anchor="middle" class="node-sub">Home defense, staging, flanks &amp; siege parity</text>
    <text x="525" y="390" text-anchor="middle" class="node-sub">112-frame home-threat holdover</text>
  </g>

  <line x1="525" y1="400" x2="525" y2="424" stroke="#8C877A" stroke-width="2" marker-end="url(#arr-arch)" />

  <!-- ROW 5 (Right): Layer 4 Tactical Micro, Spellcasters & Transports -->
  <g class="svg-node arch-svg-node" data-arch-id="l4" tabindex="0" role="button" aria-label="Layer 4 Tactical Micro, Spellcasters and Transports">
    <rect x="366" y="428" width="318" height="84" rx="10" class="node-bg" />
    <text x="525" y="449" text-anchor="middle" class="node-kicker-fw">LAYER 4 · PURE COMBAT EXECUTION</text>
    <text x="525" y="469" text-anchor="middle" class="node-title">Tactical Micro &amp; Spellcasters</text>
    <text x="525" y="488" text-anchor="middle" class="node-sub">Concaves, Blink/kiting, spellcasters, drops,</text>
    <text x="525" y="504" text-anchor="middle" class="node-sub">Nydus unload locks &amp; cloak/detector safety</text>
  </g>

  <!-- Converging arrows into Layer 0 Wire Governor -->
  <line x1="189" y1="512" x2="189" y2="544" stroke="#8C877A" stroke-width="2" marker-end="url(#arr-arch)" />
  <line x1="525" y1="512" x2="525" y2="544" stroke="#8C877A" stroke-width="2" marker-end="url(#arr-arch)" />
  <text x="200" y="534" fill="#7A7870" font-size="10.5">Macro &amp; build orders</text>
  <text x="536" y="534" fill="#7A7870" font-size="10.5">Combat, spell &amp; drop orders</text>

  <!-- ROW 6: Layer 0 Native Protobuf Wire & Dynamic Command Governor -->
  <g class="svg-node arch-svg-node" data-arch-id="l0" tabindex="0" role="button" aria-label="Layer 0 Native Protobuf Wire and Dynamic Command Governor">
    <rect x="30" y="548" width="654" height="84" rx="10" class="node-bg" />
    <text x="357" y="569" text-anchor="middle" class="node-kicker-fw">LAYER 0 · NATIVE PROTOBUF WIRE &amp; O(K LOG K) GOVERNOR</text>
    <text x="357" y="589" text-anchor="middle" class="node-title">Dynamic Command Governor (Zero Hardcoded APM Tiers)</text>
    <text x="357" y="608" text-anchor="middle" class="node-sub">Continuous value-per-event-cost scheduling, live EMA budget reserve, SC2 4.10 vs. 5.0+ ability gating &amp; 0 wire rejects</text>
  </g>
</svg>
"""

    init_p = pieces["l2"]
    history_block = render_economy_stalls_history_details() if include_history_details else ""
    return f"""
<section class="section-rule wide-col" id="architecture-section">
  <div class="section-head">
    <h2 class="section-kicker">How the Bot Decides Each Frame</h2>
    <p class="section-intro">
      Release #29 runs a strict five-layer downward architecture in pure Typed and Untyped Racket, compiled to an
      untethered standalone Linux executable (36.9 MB BotZip, 19.96 ms average / 35.9 ms p95 step time across 84 games)
      that powers all twelve live AI Arena accounts. Every 45 milliseconds, a single O(N) perception pass feeds
      seven-dimension opponent inference, single-authority macro escrow, unified operation posture, tactical micro,
      and an O(K log K) dynamic command governor with zero hardcoded APM tiers.
    </p>
  </div>

  <div class="interactive-panel">
    <div class="walk-bar" role="tablist" aria-label="Frame decision examples">
      <button type="button" class="cat-pill is-active" data-walk-id="explore">Inspect Layers</button>
      <button type="button" class="cat-pill" data-walk-id="macro">Example: Taking a 2nd Base</button>
      <button type="button" class="cat-pill" data-walk-id="rush">Example: 15-Probe Rush</button>
      <button type="button" class="cat-pill" data-walk-id="cloak">Example: Cloaked Banshee</button>
    </div>

    <div class="diagram-stage">{arch_svg}</div>

    <div class="detail-drawer" id="arch-detail">
      <div class="detail-top-row">
        <div class="detail-title" id="arch-detail-title">{html.escape(init_p["title"])}</div>
        <span class="detail-badge" id="arch-detail-badge">{html.escape(init_p["badge"])}</span>
      </div>
      <div id="arch-piece-view">
        <div class="explain-grid">
          <div>
            <div class="mini-kicker">What it owns</div>
            <p class="detail-body" id="arch-detail-what">{html.escape(init_p["what"])}</p>
          </div>
          <div>
            <div class="mini-kicker">How it connects</div>
            <p class="detail-body" id="arch-detail-connects">{html.escape(init_p["connects"])}</p>
          </div>
        </div>
        <div class="detail-metric" id="arch-detail-perf">{html.escape(init_p["perf"])}</div>
      </div>
      <ol class="walk-steps" id="arch-walk-steps" style="display:none;"></ol>
    </div>
  </div>
  {history_block}
  <script>
    window.__ARCH_PIECES__ = {pieces_json};
    window.__ARCH_WALKS__ = {walks_json};
  </script>
</section>
"""


def render_tactics_explorer_section(
    rich: Dict[str, Any],
    clips_by_cat: Optional[Dict[str, List[Dict[str, Any]]]] = None,
    section_num: str = "Section 3",
) -> str:
    a3 = rich["arena3"]
    cats = a3["categories"]
    clips_lookup = clips_by_cat or {}

    enriched_cats: List[Dict[str, Any]] = []
    total_recorded_clips = 0
    for c in cats:
        entry = dict(c)
        cat_clips = list(clips_lookup.get(c["id"], []))
        entry["clips"] = cat_clips
        entry["clip_count"] = len(cat_clips)
        total_recorded_clips += len(cat_clips)
        enriched_cats.append(entry)

    # Pick first populated category as default active tab (keeps initial poster load fast & zero-blank)
    default_idx = 0
    for idx, c in enumerate(enriched_cats):
        if c["clip_count"] > 0:
            default_idx = idx
            break

    cats_json = json.dumps(enriched_cats, ensure_ascii=False).replace("</", "<\\/")

    pills = [
        '<button type="button" class="cat-pill" data-cat-idx="all">All Drills</button>'
    ]
    for idx, c in enumerate(enriched_cats):
        cls = "cat-pill is-active" if idx == default_idx else "cat-pill"
        pills.append(
            f'<button type="button" class="{cls}" data-cat-idx="{idx}">'
            f'{html.escape(c["label"])}'
            f"</button>"
        )

    first = enriched_cats[default_idx] if enriched_cats else {
        "label": "Sniping Detectors",
        "desc": "",
        "total": 20,
        "core": 8,
        "clip_count": 0,
        "d_w": 0,
        "d_l": 0,
        "d_d": 0,
        "d_tr": 0.0,
        "sp_w": 0,
        "sp_l": 0,
        "sp_d": 0,
        "sp_tr": 0.0,
        "sv_ok": 0,
        "sv_n": 0,
        "examples": [],
        "clips": [],
    }

    def _initial_clip_cards(clips: List[Dict[str, Any]], cap: int = 6) -> str:
        if not clips:
            return '<p class="t-muted">No verified 3D recordings are staged for this category yet.</p>'
        cards = []
        for cl in clips[:cap]:
            res_cls = "t-win" if cl.get("outcome") == "win" else ("t-loss" if cl.get("outcome") == "loss" else "t-muted")
            nc_score = cl.get("non_combat_score")
            nc_html = ""
            if isinstance(nc_score, (int, float)):
                nc_cls = "spell-ok" if cl.get("outcome") == "win" else "spell-miss"
                nc_html = f'<span class="spell-badge {nc_cls}">Score {float(nc_score):.0f}/100</span>'
            sv = cl.get("spell_verified")
            sv_html = ""
            if sv is True:
                sv_html = '<span class="spell-badge spell-ok">Spell verified</span>'
            elif sv is False:
                sv_html = '<span class="spell-badge spell-miss">Spell uncast</span>'
            vhtml = render_video_element(
                src=cl["src"],
                poster=cl.get("poster", ""),
                title=cl["title"],
                download_url=cl.get("download_url") or cl["src"],
                playable_mp4=bool(cl.get("playable_mp4", True)),
            )
            cards.append(
                f'<article class="clip-card">'
                f'<div class="gallery-meta-row">'
                f'<span>{html.escape(cl.get("meta", ""))}</span>'
                f'<span class="meta-badges">{nc_html}{sv_html}<span class="{res_cls}">{html.escape(cl.get("result_label", ""))}</span></span>'
                f"</div>"
                f'<h4>{html.escape(cl["title"])}</h4>'
                f'<figure class="clip-figure">{vhtml}<figcaption>{html.escape(cl.get("caption", ""))}</figcaption></figure>'
                f"</article>"
            )
        return "".join(cards)

    d_suf = f"–{first['d_d']}" if first["d_d"] else ""
    s_suf = f"–{first['sp_d']}" if first["sp_d"] else ""
    if first.get("is_non_combat"):
        nc_tot = int(first.get("d_w", 0)) + int(first.get("d_l", 0)) + int(first.get("d_d", 0))
        nc_rec_lbl = f'{first["d_w"]}–{first["d_l"]}{d_suf}' if nc_tot else "Pending run"
        nc_avg_lbl = f'{float(first["nc_avg"]):.1f}/100' if first.get("nc_avg") is not None else "Pending"
        first_metrics = [
            f'<div class="m-chip"><span class="m-lbl">Pass / Fail</span><strong>{nc_rec_lbl}</strong></div>',
            f'<div class="m-chip"><span class="m-lbl">Avg Objective Score</span><strong>{nc_avg_lbl}</strong></div>',
        ]
    else:
        sp_tot = int(first.get("sp_w", 0)) + int(first.get("sp_l", 0)) + int(first.get("sp_d", 0))
        sp_chip_val = f'{first["sp_w"]}–{first["sp_l"]}{s_suf} ({first["sp_tr"]:.2f}×)' if sp_tot else "Scripted AI only"
        first_metrics = [
            f'<div class="m-chip"><span class="m-lbl">vs. Scripted AI</span><strong>{first["d_w"]}–{first["d_l"]}{d_suf} ({first["d_tr"]:.2f}×)</strong></div>',
            f'<div class="m-chip"><span class="m-lbl">vs. Mothman Copy</span><strong>{sp_chip_val}</strong></div>',
        ]
        if first.get("sv_n"):
            first_metrics.append(
                f'<div class="m-chip"><span class="m-lbl">Spell Cast Verified</span><strong>{first["sv_ok"]}/{first["sv_n"]}</strong></div>'
            )
    metric_cls = "metric-strip" if len(first_metrics) >= 3 else "metric-strip metric-strip-2"
    first_total_clips = len(first.get("clips", []))
    show_more_btn = (
        f'<div class="arena-more-wrap" id="arena-more-wrap">'
        f'<button type="button" class="cat-pill" id="arena-show-all-btn">Show all {first_total_clips} drills in {html.escape(first["label"])}</button>'
        f"</div>"
        if first_total_clips > 6
        else '<div class="arena-more-wrap" id="arena-more-wrap" style="display:none;"></div>'
    )

    return f"""
<section class="section-rule wide-col" id="tactics-section">
  <div class="section-head">
    <h2 class="section-kicker">Isolated Micro &amp; Spell Drills</h2>
    <p class="section-intro">
      Short combat, harassment, and spell-casting drills run inside StarCraft II under real Fog-of-War with macro actions disabled
      so unit control is verified in isolation (zero macro leaks across the 410-drill suite: <strong>180 of 295</strong> (<strong>61.0%</strong>)
      against scripted opponents and <strong>47 of 115</strong> (<strong>40.9%</strong>) in full-bot self-play).
      The drill harness also logs live battle-geometry telemetry per clip: concave arc width, melee-ranged role inversion,
      anti-splash spacing, and active firing share. Videos stay unloaded until you press play.
    </p>
  </div>

  <div class="interactive-panel">
    <div class="cat-pills" role="tablist" aria-label="Micro and spell drill categories">
      {"".join(pills)}
    </div>
    <div class="arena-filter-bar" aria-label="Filter recorded drills">
      <div class="arena-filter-group" role="group" aria-label="Filter by race">
        <button type="button" class="cat-pill is-active" data-arena-race="all">All Races</button>
        <button type="button" class="cat-pill" data-arena-race="Protoss">Protoss</button>
        <button type="button" class="cat-pill" data-arena-race="Terran">Terran</button>
        <button type="button" class="cat-pill" data-arena-race="Zerg">Zerg</button>
      </div>
      <div class="arena-filter-group" role="group" aria-label="Filter by outcome">
        <button type="button" class="cat-pill is-active" data-arena-outcome="all">All Outcomes</button>
        <button type="button" class="cat-pill" data-arena-outcome="win">Win / Pass</button>
        <button type="button" class="cat-pill" data-arena-outcome="loss">Loss / Fail</button>
        <button type="button" class="cat-pill" data-arena-outcome="spell_ok">Spell Verified</button>
      </div>
      <input type="search" id="arena-search-input" class="arena-search-input"
             placeholder="Search unit, spell, or drill…" aria-label="Search micro and spell drills" />
    </div>
    <div class="detail-drawer" id="cat-detail">
      <div class="detail-top-row">
        <div class="detail-title" id="cat-detail-title">{html.escape(first["label"])}</div>
      </div>
      <p class="detail-body" id="cat-detail-desc">{html.escape(first["desc"])}</p>
      <div class="{metric_cls}" id="cat-detail-metrics">
        {"".join(first_metrics)}
      </div>
      <div class="featured-grid" id="cat-detail-clips" style="margin-top:0.75rem;">
        {_initial_clip_cards(first.get("clips", []), cap=6)}
      </div>
      {show_more_btn}
    </div>
  </div>
  <script>window.__ARENA_CATS__ = {cats_json}; window.__ARENA_DEFAULT_IDX__ = {default_idx};</script>
</section>
"""


def _render_hist_svg(bins: List[Dict[str, Any]], color: str, aria_label: str) -> str:
    w, h = 340, 146
    pl, pr, pt, pb = 14, 14, 20, 30
    cw = w - pl - pr
    ch = h - pt - pb
    n = max(1, len(bins))
    max_c = max(1, max((int(b.get("count", 0)) for b in bins), default=1))
    gap = 8.0
    bw = max(14.0, (cw - gap * (n - 1)) / n)
    parts = [f'<svg viewBox="0 0 {w} {h}" class="chart-svg" role="img" aria-label="{html.escape(aria_label)}">']
    parts.append(f'<line x1="{pl}" y1="{h-pb}" x2="{w-pr}" y2="{h-pb}" stroke="#D8D4C8" stroke-width="1" />')
    for idx, b in enumerate(bins):
        cnt = int(b.get("count", 0))
        bh = (cnt / max_c) * ch if cnt > 0 else 0.0
        xx = pl + idx * (bw + gap)
        yy = h - pb - bh
        if bh > 0:
            parts.append(
                f'<rect x="{xx:.1f}" y="{yy:.1f}" width="{bw:.1f}" height="{max(2.0, bh):.1f}" rx="3" fill="{color}">'
                f'<title>{html.escape(str(b["label"]))}: {cnt} games</title></rect>'
            )
            parts.append(
                f'<text x="{xx + bw/2:.1f}" y="{max(12.0, yy - 4):.1f}" text-anchor="middle" '
                f'fill="#141413" font-size="10.5" font-weight="600">{cnt}</text>'
            )
        else:
            parts.append(
                f'<text x="{xx + bw/2:.1f}" y="{h - pb - 4:.1f}" text-anchor="middle" '
                f'fill="#A09C91" font-size="9.5">0</text>'
            )
        parts.append(
            f'<text x="{xx + bw/2:.1f}" y="{h - pb + 16:.1f}" text-anchor="middle" '
            f'fill="#5E5D59" font-size="9.5">{html.escape(str(b["label"]))}</text>'
        )
    parts.append("</svg>")
    return "".join(parts)


def _render_matchup_wr_svg(mu_list: List[Dict[str, Any]], build_label: str = "Current Build") -> str:
    """Grouped bar chart of per-matchup win rate (%) exposing spread behind the overall average."""
    w, h = 720, 260
    pl, pr, pt, pb = 42, 18, 44, 42
    cw = w - pl - pr
    ch = h - pt - pb
    n = max(1, len(mu_list))
    slot_w = cw / n
    bw = min(20.0, slot_w * 0.30)
    gap = 4.0

    def _y(pct: float) -> float:
        return pt + ch * (1.0 - max(0.0, min(100.0, pct)) / 100.0)

    parts = [
        f'<svg viewBox="0 0 {w} {h}" class="chart-svg" role="img" aria-label="Win rate by matchup across Live AI Arena, Core14, and Local 26-bot roster">',
        # Legend at top
        f'<rect x="{pl}" y="8" width="11" height="11" rx="2" fill="#C4633E" />'
        f'<text x="{pl+16}" y="17.5" fill="#141413" font-size="11" font-weight="600">Recent Live Ladder (v1)</text>'
        f'<rect x="{pl+184}" y="8" width="11" height="11" rx="2" fill="#4A6B82" />'
        f'<text x="{pl+200}" y="17.5" fill="#141413" font-size="11" font-weight="600">{html.escape(build_label)} · 14 Core</text>'
        f'<rect x="{pl+378}" y="8" width="11" height="11" rx="2" fill="#C5C0B4" />'
        f'<text x="{pl+394}" y="17.5" fill="#5E5D59" font-size="11">{html.escape(build_label)} · All 26 Local</text>',
    ]
    # Horizontal gridlines (0, 25, 50, 75, 100)
    for gv in (0, 25, 50, 75, 100):
        yy = _y(gv)
        dash = ' stroke-dasharray="4 3"' if gv == 50 else ""
        col = "#9E9A8E" if gv == 50 else "#E7E3D8"
        parts.append(f'<line x1="{pl}" y1="{yy:.1f}" x2="{w-pr}" y2="{yy:.1f}" stroke="{col}" stroke-width="{1.2 if gv==50 else 1}"{dash} />')
        parts.append(f'<text x="{pl-6}" y="{yy+3.5:.1f}" text-anchor="end" fill="#7A7870" font-size="10">{gv}%</text>')

    # Group separators between Protoss / Terran / Zerg
    for sep_idx in (3, 6):
        sx = pl + sep_idx * slot_w
        parts.append(f'<line x1="{sx:.1f}" y1="{pt}" x2="{sx:.1f}" y2="{h-pb}" stroke="#E3DFD3" stroke-width="1" stroke-dasharray="2 3" />')

    for idx, m in enumerate(mu_list):
        cx = pl + (idx + 0.5) * slot_w
        prd = m.get("prod") or {}
        cor = m.get("cur_core") or m.get("core") or {}
        loc = m.get("cur_local") or m.get("local") or {}
        p_wr = float(prd.get("wr") or 0.0)
        c_wr = float(cor.get("wr") or 0.0)
        l_wr = float(loc.get("wr") or 0.0)
        bars = [
            (cx - bw * 1.5 - gap, p_wr, "#C4633E", f"{m['matchup']} Live Ladder: {p_wr:.1f}% ({prd.get('w',0)}W-{prd.get('l',0)}L)"),
            (cx - bw * 0.5,       c_wr, "#4A6B82", f"{m['matchup']} {build_label} Core-14: {c_wr:.1f}% ({cor.get('w',0)}W-{cor.get('l',0)}L)"),
            (cx + bw * 0.5 + gap, l_wr, "#C5C0B4", f"{m['matchup']} {build_label} All 26 Local: {l_wr:.1f}% ({loc.get('w',0)}W-{loc.get('l',0)}L)"),
        ]
        for bx, val, fill, tip in bars:
            by = _y(val)
            bh = max(1.5, (h - pb) - by) if val > 0 else 0.0
            if bh > 0:
                parts.append(f'<rect x="{bx:.1f}" y="{by:.1f}" width="{bw:.1f}" height="{bh:.1f}" rx="2.5" fill="{fill}"><title>{html.escape(tip)}</title></rect>')
        # Label current local WR% cleanly above right bar so per-matchup spread stands out
        ly_lbl = _y(l_wr) - 5
        parts.append(
            f'<text x="{cx + bw + gap:.1f}" y="{max(pt - 3, ly_lbl):.1f}" text-anchor="middle" '
            f'fill="#4A4945" font-size="9.5" font-weight="600">{l_wr:.0f}%</text>'
        )
        parts.append(f'<text x="{cx:.1f}" y="{h-pb+16}" text-anchor="middle" fill="#141413" font-size="11.5" font-weight="600">{m["matchup"]}</text>')
        t_suf = f"–{loc['t']}" if loc.get("t") else ""
        parts.append(f'<text x="{cx:.1f}" y="{h-pb+29}" text-anchor="middle" fill="#7A7870" font-size="9.2">{loc.get("w",0)}–{loc.get("l",0)}{t_suf} local</text>')

    parts.append("</svg>")
    return "".join(parts)


def render_historical_faults_details(rich: Dict[str, Any]) -> str:
    """Multi-loop historical fault counts moved onto history.html."""
    mus = rich["matchups"]
    mu_list = [mus[m] for m in MATCHUPS_ORDER if m in mus]
    layout_rows = []
    gas_rows = []
    mm_rows = []
    pvp_nat_delay_cnt = 0
    pvp_total_n = 0
    tvt_zero_tank_cnt = 0
    tvt_total_n = 0
    total_cloak_losses = 0
    for m in mu_list:
        mu = m["matchup"]
        loc = m["local"]
        an = m["anomalies"]
        n = max(1, loc["n"])
        prod_st = an.get("prod_placement_stall", 0)
        one_b = an.get("one_base_lockout", 0)
        if mu == "PvP":
            pvp_nat_delay_cnt = an.get("pvp_nat_delay", 0)
            pvp_total_n = loc["n"]
        layout_rows.append(
            f"<tr>"
            f"<td><strong>{mu}</strong></td>"
            f'<td style="text-align:right">{loc["bases"]:.1f}</td>'
            f'<td style="text-align:right">{_fmt_mmss(m["nat_sec"])} <span class="t-muted">(Pro {_fmt_mmss(m["pro_nat_sec"])})</span></td>'
            f'<td style="text-align:right">{prod_st}</td>'
            f'<td style="text-align:right">{one_b}</td>'
            f"</tr>"
        )
        gas_rich = an.get("gas_rich_min_starved", 0)
        gas_zero = an.get("gas_zero_harvest_freeze", 0)
        gas_rows.append(
            f"<tr>"
            f"<td><strong>{mu}</strong></td>"
            f'<td style="text-align:right">{_fmt_mmss(m["gas1_sec"])} <span class="t-muted">(Pro {_fmt_mmss(m["pro_gas1_sec"])})</span></td>'
            f'<td style="text-align:right">{_fmt_mmss(m["gas2_sec"])} <span class="t-muted">(Pro {_fmt_mmss(m["pro_gas2_sec"])})</span></td>'
            f'<td style="text-align:right">{gas_rich} / {n}</td>'
            f'<td style="text-align:right">{gas_zero}</td>'
            f"</tr>"
        )
        cloak_l = an.get("cloaked_unit_damage_loss", 0)
        total_cloak_losses += cloak_l
        aa_s = an.get("air_aa_starvation", 0)
        escr = an.get("escrow_lockouts", 0)
        if mu == "TvT":
            tvt_zero_tank_cnt = an.get("tvt_zero_tank", 0)
            tvt_total_n = loc["n"]
        mm_rows.append(
            f"<tr>"
            f"<td><strong>{mu}</strong></td>"
            f'<td style="text-align:right">{cloak_l}</td>'
            f'<td style="text-align:right">{aa_s}</td>'
            f'<td style="text-align:right">{escr}</td>'
            f"</tr>"
        )
    return f"""
  <details style="margin-top:1.25rem;">
    <summary>Cumulative expansion, gas, and fault counts across recent practice runs</summary>
    <div class="eval-subsection" style="margin-top:0.85rem;">
      <h4 style="margin:0 0 0.45rem;font-family:var(--serif);font-size:1.05rem;">Expansions &amp; Placement Stalls</h4>
      <div class="table-wrap">
        <table>
          <thead>
            <tr>
              <th>Matchup</th>
              <th style="text-align:right">Peak Bases</th>
              <th style="text-align:right">Median 2nd Base (vs. Pro)</th>
              <th style="text-align:right">Placement Stalls</th>
              <th style="text-align:right">Stuck on 1 Base</th>
            </tr>
          </thead>
          <tbody>{"".join(layout_rows)}</tbody>
        </table>
      </div>
      <p class="table-note" style="margin-top:0.35rem;">PvP delayed second Nexus (&gt;3:00): {pvp_nat_delay_cnt} of {pvp_total_n} games.</p>
    </div>

    <div class="eval-subsection" style="margin-top:1.15rem;">
      <h4 style="margin:0 0 0.45rem;font-family:var(--serif);font-size:1.05rem;">Gas Timings &amp; Imbalances</h4>
      <div class="table-wrap">
        <table>
          <thead>
            <tr>
              <th>Matchup</th>
              <th style="text-align:right">Gas #1 Median (vs. Pro)</th>
              <th style="text-align:right">Gas #2 Median (vs. Pro)</th>
              <th style="text-align:right">High Gas / Low Minerals</th>
              <th style="text-align:right">Empty Gas Geyser</th>
            </tr>
          </thead>
          <tbody>{"".join(gas_rows)}</tbody>
        </table>
      </div>
    </div>

    <div class="eval-subsection" style="margin-top:1.15rem;">
      <h4 style="margin:0 0 0.45rem;font-family:var(--serif);font-size:1.05rem;">Detection, Anti-Air &amp; Spending Faults</h4>
      <div class="table-wrap">
        <table>
          <thead>
            <tr>
              <th>Matchup</th>
              <th style="text-align:right">Cloak Wipeouts</th>
              <th style="text-align:right">Missing Anti-Air</th>
              <th style="text-align:right">Stuck Saving Cash</th>
            </tr>
          </thead>
          <tbody>{"".join(mm_rows)}</tbody>
        </table>
      </div>
      <p class="table-note" style="margin-top:0.35rem;">Cumulative fault counts across recent practice batches ({total_cloak_losses} cloak wipeouts total; TvT zero-Tank games: {tvt_zero_tank_cnt} of {tvt_total_n}).</p>
    </div>
  </details>
"""


def _svg_tile_grid_lines(ox: int, oy: int, cols: int, rows: int, tile: int) -> str:
    """Emit crisp subtle tile-grid lines for inline walling blueprint SVGs."""
    w = cols * tile
    h = rows * tile
    parts: List[str] = [
        f'<rect x="{ox}" y="{oy}" width="{w}" height="{h}" fill="#FFFDF9" stroke="#DDD6C8" stroke-width="1" />'
    ]
    for c in range(1, cols):
        x = ox + c * tile
        parts.append(
            f'<line x1="{x}" y1="{oy}" x2="{x}" y2="{oy + h}" stroke="#EFEAE0" stroke-width="0.7" />'
        )
    for r in range(1, rows):
        y = oy + r * tile
        parts.append(
            f'<line x1="{ox}" y1="{y}" x2="{ox + w}" y2="{y}" stroke="#EFEAE0" stroke-width="0.7" />'
        )
    return "\n  ".join(parts)


def _svg_cliff_cells(
    ox: int,
    oy: int,
    cols: int,
    rows: int,
    tile: int,
    cells: List[Tuple[int, int]],
) -> str:
    """Render stepped integer-tile cliff faces with seamless fill and sharp outer edges."""
    cell_set = {(c, r) for (c, r) in cells if 0 <= c < cols and 0 <= r < rows}
    parts: List[str] = []
    for c, r in sorted(cell_set):
        x = ox + c * tile
        y = oy + r * tile
        parts.append(
            f'<rect x="{x}" y="{y}" width="{tile + 0.35:.2f}" height="{tile + 0.35:.2f}" fill="#DED7C8" />'
        )
    for c, r in sorted(cell_set):
        x = ox + c * tile
        y = oy + r * tile
        if (c, r - 1) not in cell_set and r > 0:
            parts.append(f'<line x1="{x}" y1="{y}" x2="{x + tile}" y2="{y}" stroke="#9B9486" stroke-width="1.4" />')
        if (c, r + 1) not in cell_set and r < rows - 1:
            parts.append(f'<line x1="{x}" y1="{y + tile}" x2="{x + tile}" y2="{y + tile}" stroke="#9B9486" stroke-width="1.4" />')
        if (c - 1, r) not in cell_set and c > 0:
            parts.append(f'<line x1="{x}" y1="{y}" x2="{x}" y2="{y + tile}" stroke="#9B9486" stroke-width="1.4" />')
        if (c + 1, r) not in cell_set and c < cols - 1:
            parts.append(f'<line x1="{x + tile}" y1="{y}" x2="{x + tile}" y2="{y + tile}" stroke="#9B9486" stroke-width="1.4" />')
    return "\n  ".join(parts)


def _svg_tile_bldg(
    ox: int,
    oy: int,
    tile: int,
    c: int,
    r: int,
    wt: int,
    ht: int,
    fill: str,
    stroke: str,
    title: str,
    sub: str = "",
    *,
    title_color: str = "#1F1F1D",
    sub_color: str = "#5E5D59",
    title_size: float = 8.4,
    sub_size: float = 7.4,
    dashed: bool = False,
    inner_gate: bool = False,
) -> str:
    """Render an exact integer-tile SC2 structure box with crisp centered labels."""
    x = ox + c * tile
    y = oy + r * tile
    w = wt * tile
    h = ht * tile
    cx = x + w / 2.0
    cy = y + h / 2.0
    dash_attr = ' stroke-dasharray="3.5,2.2"' if dashed else ""
    sw = "1.45" if dashed else "1.7"
    out = [
        f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="3" fill="{fill}" stroke="{stroke}" stroke-width="{sw}"{dash_attr} />'
    ]
    if inner_gate:
        out.append(
            f'<rect x="{x + 3}" y="{y + 3}" width="{w - 6}" height="{h - 6}" rx="2" fill="none" stroke="{stroke}" stroke-width="0.9" stroke-dasharray="2.5,2" />'
        )
    if sub:
        out.append(
            f'<text x="{cx:.1f}" y="{cy - 2.2:.1f}" text-anchor="middle" fill="{title_color}" font-size="{title_size}" font-weight="700">{title}</text>'
        )
        out.append(
            f'<text x="{cx:.1f}" y="{cy + 8.6:.1f}" text-anchor="middle" fill="{sub_color}" font-size="{sub_size}" font-weight="600">{sub}</text>'
        )
    else:
        out.append(
            f'<text x="{cx:.1f}" y="{cy + 3.0:.1f}" text-anchor="middle" fill="{title_color}" font-size="{title_size}" font-weight="700">{title}</text>'
        )
    return "\n  ".join(out)


def _render_walling_blueprints_and_clips(
    staged_mp4_map: Optional[Dict[str, str]] = None,
    staged_poster_map: Optional[Dict[str, str]] = None,
) -> str:
    """Render 6 pro SC2 tile-grid wall blueprints + 2-row 6-clip wall/punish showcase."""
    mp4_map = staged_mp4_map or {}
    poster_map = staged_poster_map or {}

    # Main-ramp blueprints use 16x11 tiles at 18px (288x198, ox=36, oy=40).
    # Natural-choke blueprints use 19x13 tiles at 15px (285x195, ox=37, oy=41).
    grid_ramp = _svg_tile_grid_lines(36, 40, 16, 11, 18)
    grid_nat = _svg_tile_grid_lines(37, 41, 19, 13, 15)

    # ------------------------------------------------------------------
    # 1. Terran Main Ramp: West-Facing Spawn (45-deg SW ramp, NE main)
    # ------------------------------------------------------------------
    t_west_cliffs = [
        (2, 0), (3, 0), (4, 0),
        (3, 1), (4, 1),
        (4, 2),
        (7, 7),
        (7, 8), (8, 8),
        (8, 9), (9, 9),
        (9, 10), (10, 10),
    ]
    svg_terran_west = f"""<svg viewBox="0 0 360 288" width="100%" role="img" aria-label="45-degree tile-grid diagram of a west-facing Terran main-ramp wall with two Supply Depots, Barracks, and interior east-side add-on" xmlns="http://www.w3.org/2000/svg" style="display:block;font-family:system-ui,-apple-system,sans-serif;">
  <defs>
    <clipPath id="clip-wall-t-west"><rect x="36" y="40" width="288" height="198" /></clipPath>
  </defs>
  <rect x="4" y="4" width="352" height="280" rx="10" fill="#FAF6F0" stroke="#DDD6C8" stroke-width="1.2" />
  <text x="150" y="25" text-anchor="middle" fill="#1F1F1D" font-size="11.2" font-weight="700">Terran Main Ramp: West-Facing</text>
  <rect x="274" y="13" width="66" height="17" rx="4" fill="#EFECE2" stroke="#D5CCB9" stroke-width="0.9" />
  <text x="307" y="24.5" text-anchor="middle" fill="#4E4C46" font-size="7.8" font-weight="700">East (+x) &#8594;</text>
  {grid_ramp}

  <!-- Low-ground SW approach & 45-degree diagonal ramp slope -->
  <polygon points="36,112 108,76 162,130 144,184 90,238 36,238" fill="#F2ECE1" opacity="0.88" clip-path="url(#clip-wall-t-west)" />
  <g stroke="#D2C8B4" stroke-width="1.1" stroke-dasharray="3,2.5" clip-path="url(#clip-wall-t-west)">
    <line x1="76" y1="130" x2="122" y2="176" />
    <line x1="92" y1="114" x2="138" y2="160" />
    <line x1="108" y1="98" x2="154" y2="144" />
  </g>
  <text x="76" y="198" text-anchor="middle" fill="#767168" font-size="8.2" font-weight="700" letter-spacing="0.05em">45&#176; RAMP</text>
  <text x="76" y="210" text-anchor="middle" fill="#7D786E" font-size="7.4" font-weight="600">Low ground &#8599;</text>
  <text x="275" y="56" text-anchor="middle" fill="#6E6B64" font-size="8.4" font-weight="700">Main Base (NE)</text>

  {_svg_cliff_cells(36, 40, 16, 11, 18, t_west_cliffs)}
  <text x="99" y="52" text-anchor="middle" fill="#6D685E" font-size="7.2" font-weight="600">Cliff</text>
  <text x="216" y="231" text-anchor="middle" fill="#6D685E" font-size="7.2" font-weight="600">Cliff</text>

  <!-- 3-piece airtight diagonal wall: Depot Gate + Barracks + Depot -->
  {_svg_tile_bldg(36, 40, 18, 5, 1, 2, 2, "#E4F3E9", "#2E6F4E", "Depot", "Gate", title_color="#1E4D35", sub_color="#235B3D", title_size=8.2, sub_size=7.4, inner_gate=True)}
  {_svg_tile_bldg(36, 40, 18, 6, 3, 3, 3, "#DCE8F0", "#35556B", "Barracks", "3&#215;3", title_color="#243E50", sub_color="#4A6B82", title_size=9.0, sub_size=7.8)}
  {_svg_tile_bldg(36, 40, 18, 8, 6, 2, 2, "#DCE8F0", "#4A6B82", "Depot", "2&#215;2", title_color="#243E50", sub_color="#4A6B82", title_size=8.2, sub_size=7.4)}

  <!-- East (+x) 2x2 Add-on sits safely INSIDE NE main base -->
  {_svg_tile_bldg(36, 40, 18, 9, 4, 2, 2, "#EEF6F1", "#2E6F4E", "Add-on", "Safe +x", title_color="#1E4D35", sub_color="#2E6F4E", title_size=7.8, sub_size=7.0, dashed=True)}

  <!-- Zerglings blocked on low ground vs Marines on high ground -->
  <circle cx="110" cy="140" r="4.4" fill="#C4633E" stroke="#8C3D20" stroke-width="1" />
  <circle cx="122" cy="154" r="4.4" fill="#C4633E" stroke="#8C3D20" stroke-width="1" />
  <circle cx="134" cy="168" r="4.4" fill="#C4633E" stroke="#8C3D20" stroke-width="1" />
  <line x1="126" y1="112" x2="174" y2="160" stroke="#B43C2E" stroke-width="1.9" stroke-dasharray="3.5,2" />

  <circle cx="252" cy="84" r="4.4" fill="#35556B" stroke="#1E3444" stroke-width="1" />
  <circle cx="268" cy="92" r="4.4" fill="#35556B" stroke="#1E3444" stroke-width="1" />
  <circle cx="282" cy="82" r="4.4" fill="#35556B" stroke="#1E3444" stroke-width="1" />
  <text x="268" y="108" text-anchor="middle" fill="#35556B" font-size="7.8" font-weight="600">Marines</text>

  <rect x="18" y="248" width="324" height="26" rx="6" fill="#E6EEF4" stroke="#BACEDB" stroke-width="1" />
  <text x="180" y="264.5" text-anchor="middle" fill="#243E50" font-size="9.0" font-weight="700">Bare 3-piece seal &#183; East (+x) add-on tucked safely inside</text>
</svg>"""

    # ------------------------------------------------------------------
    # 2. Terran Main Ramp: East-Facing Spawn (45-deg SE ramp, NW main)
    # ------------------------------------------------------------------
    t_east_cliffs = [
        (11, 0), (12, 0), (13, 0),
        (11, 1), (12, 1),
        (11, 2),
        (7, 8), (6, 8),
        (6, 9), (5, 9),
        (5, 10), (4, 10),
    ]
    svg_terran_east = f"""<svg viewBox="0 0 360 288" width="100%" role="img" aria-label="45-degree tile-grid diagram of an east-facing Terran main-ramp wall showing why SC2 east-only add-ons stay off the exposed ramp face and swap from an interior Barracks" xmlns="http://www.w3.org/2000/svg" style="display:block;font-family:system-ui,-apple-system,sans-serif;">
  <defs>
    <clipPath id="clip-wall-t-east"><rect x="36" y="40" width="288" height="198" /></clipPath>
  </defs>
  <rect x="4" y="4" width="352" height="280" rx="10" fill="#FAF6F0" stroke="#DDD6C8" stroke-width="1.2" />
  <text x="150" y="25" text-anchor="middle" fill="#1F1F1D" font-size="11.2" font-weight="700">Terran Main Ramp: East-Facing</text>
  <rect x="274" y="13" width="66" height="17" rx="4" fill="#EFECE2" stroke="#D5CCB9" stroke-width="0.9" />
  <text x="307" y="24.5" text-anchor="middle" fill="#4E4C46" font-size="7.8" font-weight="700">East (+x) &#8594;</text>
  {grid_ramp}

  <!-- Low-ground SE approach & 45-degree diagonal ramp slope -->
  <polygon points="324,112 252,76 180,148 162,184 216,238 324,238" fill="#F2ECE1" opacity="0.88" clip-path="url(#clip-wall-t-east)" />
  <g stroke="#D2C8B4" stroke-width="1.1" stroke-dasharray="3,2.5" clip-path="url(#clip-wall-t-east)">
    <line x1="274" y1="126" x2="226" y2="174" />
    <line x1="258" y1="110" x2="210" y2="158" />
    <line x1="242" y1="94" x2="194" y2="142" />
  </g>
  <text x="282" y="202" text-anchor="middle" fill="#767168" font-size="8.2" font-weight="700" letter-spacing="0.05em">45&#176; RAMP</text>
  <text x="282" y="214" text-anchor="middle" fill="#7D786E" font-size="7.4" font-weight="600">&#8598; High ground</text>
  <text x="86" y="56" text-anchor="middle" fill="#6E6B64" font-size="8.4" font-weight="700">Main Base (NW)</text>

  {_svg_cliff_cells(36, 40, 16, 11, 18, t_east_cliffs)}
  <text x="261" y="52" text-anchor="middle" fill="#6D685E" font-size="7.2" font-weight="600">Cliff</text>
  <text x="126" y="231" text-anchor="middle" fill="#6D685E" font-size="7.2" font-weight="600">Cliff</text>

  <!-- Bare 3-piece airtight diagonal wall: Depot Gate + Barracks + Depot -->
  {_svg_tile_bldg(36, 40, 18, 9, 1, 2, 2, "#E4F3E9", "#2E6F4E", "Depot", "Gate", title_color="#1E4D35", sub_color="#235B3D", title_size=8.2, sub_size=7.4, inner_gate=True)}
  {_svg_tile_bldg(36, 40, 18, 7, 3, 3, 3, "#DCE8F0", "#35556B", "Barracks", "Bare 3&#215;3", title_color="#243E50", sub_color="#4A6B82", title_size=8.8, sub_size=7.4)}
  {_svg_tile_bldg(36, 40, 18, 6, 6, 2, 2, "#DCE8F0", "#4A6B82", "Depot", "2&#215;2", title_color="#243E50", sub_color="#4A6B82", title_size=8.2, sub_size=7.4)}

  <!-- Exposed +x Add-on Warning Ghost on OUTSIDE ramp face -->
  {_svg_tile_bldg(36, 40, 18, 10, 4, 2, 2, "#FBECE8", "#B43C2E", "No +x!", "400 HP", title_color="#9A2C20", sub_color="#B43C2E", title_size=7.8, sub_size=7.0, dashed=True)}
  <line x1="219" y1="115" x2="249" y2="145" stroke="#B43C2E" stroke-width="1.2" opacity="0.5" />
  <line x1="249" y1="115" x2="219" y2="145" stroke="#B43C2E" stroke-width="1.2" opacity="0.5" />

  <!-- Interior swap Barracks + safe +x Add-on deep inside NW main -->
  {_svg_tile_bldg(36, 40, 18, 1, 2, 3, 3, "#EBF1F6", "#4A6B82", "Interior", "Barracks", title_color="#243E50", sub_color="#4A6B82", title_size=8.0, sub_size=7.4)}
  {_svg_tile_bldg(36, 40, 18, 4, 3, 2, 2, "#EEF6F1", "#2E6F4E", "Swap", "Add-on", title_color="#1E4D35", sub_color="#2E6F4E", title_size=7.8, sub_size=7.0, dashed=True)}
  <text x="90" y="143" text-anchor="middle" fill="#235B3D" font-size="7.4" font-weight="700">Safe +x inside</text>

  <!-- Attackers outside SE ramp -->
  <circle cx="242" cy="176" r="4.4" fill="#C4633E" stroke="#8C3D20" stroke-width="1" />
  <circle cx="256" cy="162" r="4.4" fill="#C4633E" stroke="#8C3D20" stroke-width="1" />
  <circle cx="270" cy="148" r="4.4" fill="#C4633E" stroke="#8C3D20" stroke-width="1" />

  <rect x="18" y="248" width="324" height="26" rx="6" fill="#FBECE8" stroke="#E0B6AC" stroke-width="1" />
  <text x="180" y="264.5" text-anchor="middle" fill="#8C2B20" font-size="9.0" font-weight="700">Bare 3-piece seal &#183; Swap add-on off interior Barracks</text>
</svg>"""

    # ------------------------------------------------------------------
    # 3. Terran Natural Wall (TvZ): 5x5 CC + Bunker + 2x Supply Depots
    # ------------------------------------------------------------------
    t_nat_cliffs = (
        [(c, 0) for c in range(0, 9)]
        + [(c, 1) for c in range(0, 5)]
        + [(c, 2) for c in range(0, 3)]
        + [(c, 11) for c in range(0, 12)]
        + [(c, 12) for c in range(0, 12)]
        + [(0, 10), (1, 10), (2, 10), (3, 10)]
    )
    svg_terran_nat = f"""<svg viewBox="0 0 360 288" width="100%" role="img" aria-label="Tile-grid diagram of a TvZ Terran natural choke wall built with a 5x5 Natural Command Center, 3x3 Bunker, and two 2x2 Supply Depots" xmlns="http://www.w3.org/2000/svg" style="display:block;font-family:system-ui,-apple-system,sans-serif;">
  <defs>
    <clipPath id="clip-wall-t-nat"><rect x="37" y="41" width="285" height="195" /></clipPath>
  </defs>
  <rect x="4" y="4" width="352" height="280" rx="10" fill="#FAF6F0" stroke="#DDD6C8" stroke-width="1.2" />
  <text x="180" y="26" text-anchor="middle" fill="#1F1F1D" font-size="11.2" font-weight="700">Terran Natural Wall (TvZ)</text>
  {grid_nat}

  <!-- Bunker 6-tile firing arc covering outside choke -->
  <circle cx="134.5" cy="108.5" r="88" fill="rgba(53,85,107,0.07)" stroke="#4A6B82" stroke-width="1.2" stroke-dasharray="4,3" clip-path="url(#clip-wall-t-nat)" />

  {_svg_cliff_cells(37, 41, 19, 13, 15, t_nat_cliffs)}
  <text x="82" y="51.5" text-anchor="middle" fill="#6D685E" font-size="7.2" font-weight="600">Choke cliff</text>
  <text x="82" y="226" text-anchor="middle" fill="#6D685E" font-size="7.2" font-weight="600">Choke cliff</text>
  <text x="64" y="102" text-anchor="middle" fill="#767168" font-size="7.6" font-weight="700" letter-spacing="0.04em">OUTSIDE</text>

  <!-- Airtight Natural Wall: Depot Gate + 3x3 Bunker + Depot + 5x5 Natural CC -->
  {_svg_tile_bldg(37, 41, 15, 6, 1, 2, 2, "#E4F3E9", "#2E6F4E", "Depot", "Gate", title_color="#1E4D35", sub_color="#235B3D", title_size=7.6, sub_size=6.8, inner_gate=True)}
  {_svg_tile_bldg(37, 41, 15, 5, 3, 3, 3, "#D6E3EC", "#2B4B61", "Bunker", "3&#215;3", title_color="#1D3648", sub_color="#35556B", title_size=8.4, sub_size=7.2)}
  {_svg_tile_bldg(37, 41, 15, 7, 6, 2, 2, "#DCE8F0", "#4A6B82", "Depot", "2&#215;2", title_color="#243E50", sub_color="#4A6B82", title_size=7.6, sub_size=6.8)}
  {_svg_tile_bldg(37, 41, 15, 9, 6, 5, 5, "#CEE0EC", "#2B4B61", "Natural CC", "5&#215;5", title_color="#1D3648", sub_color="#35556B", title_size=9.0, sub_size=7.8)}

  <!-- Natural mineral line behind CC -->
  <rect x="292" y="114" width="9" height="12" rx="2" fill="#4A87BA" />
  <rect x="292" y="132" width="9" height="12" rx="2" fill="#4A87BA" />
  <rect x="292" y="150" width="9" height="12" rx="2" fill="#4A87BA" />
  <rect x="292" y="168" width="9" height="12" rx="2" fill="#4A87BA" />
  <rect x="292" y="186" width="9" height="12" rx="2" fill="#4A87BA" />
  <text x="296" y="106" text-anchor="middle" fill="#3B77A8" font-size="7.2" font-weight="600">Minerals</text>

  <!-- Repairing SCVs behind Bunker -->
  <circle cx="174" cy="100" r="4.0" fill="#2E6F4E" stroke="#1B4630" stroke-width="1" />
  <circle cx="182" cy="114" r="4.0" fill="#2E6F4E" stroke="#1B4630" stroke-width="1" />
  <text x="218" y="99" text-anchor="middle" fill="#235B3D" font-size="7.6" font-weight="700">SCV repair</text>
  <text x="218" y="110" text-anchor="middle" fill="#4A6B82" font-size="7.2" font-weight="600">6t Bunker arc</text>

  <!-- Blocked Ling/Bane/Hellion runby outside -->
  <circle cx="80" cy="118" r="4.0" fill="#C4633E" stroke="#8C3D20" stroke-width="0.9" />
  <circle cx="92" cy="130" r="4.0" fill="#C4633E" stroke="#8C3D20" stroke-width="0.9" />
  <circle cx="76" cy="141" r="4.0" fill="#C4633E" stroke="#8C3D20" stroke-width="0.9" />
  <circle cx="94" cy="150" r="4.0" fill="#C4633E" stroke="#8C3D20" stroke-width="0.9" />
  <text x="74" y="168" text-anchor="middle" fill="#8C3D20" font-size="7.2" font-weight="600">Ling/Bane</text>
  <text x="74" y="178" text-anchor="middle" fill="#8C3D20" font-size="7.2" font-weight="600">stopped</text>

  <rect x="18" y="248" width="324" height="26" rx="6" fill="#E6EEF4" stroke="#BACEDB" stroke-width="1" />
  <text x="180" y="264.5" text-anchor="middle" fill="#243E50" font-size="9.0" font-weight="700">5&#215;5 CC + Bunker + 2 Depots &#183; SCV repair behind wall</text>
</svg>"""

    # ------------------------------------------------------------------
    # 4. Protoss Natural Wall (PvZ): GW + Cyber + Nexus + Corner 1t Door
    # ------------------------------------------------------------------
    p_nat_cliffs = (
        [(c, 0) for c in range(0, 9)]
        + [(c, 1) for c in range(0, 4)]
        + [(c, 2) for c in range(0, 3)]
        + [(c, 8) for c in range(0, 8)]
        + [(c, 9) for c in range(0, 8)]
        + [(c, 10) for c in range(0, 8)]
        + [(c, 11) for c in range(0, 8)]
        + [(c, 12) for c in range(0, 8)]
    )
    svg_protoss_nat = f"""<svg viewBox="0 0 360 288" width="100%" role="img" aria-label="Tile-grid diagram of a PvZ Protoss natural wall with Gateway, Cybernetics Core, Natural Nexus, corner one-tile Zealot door, Shield Battery, two deep Pylons, and dotted emergency plug" xmlns="http://www.w3.org/2000/svg" style="display:block;font-family:system-ui,-apple-system,sans-serif;">
  <defs>
    <clipPath id="clip-wall-p-nat"><rect x="37" y="41" width="285" height="195" /></clipPath>
  </defs>
  <rect x="4" y="4" width="352" height="280" rx="10" fill="#FAF6F0" stroke="#DDD6C8" stroke-width="1.2" />
  <text x="180" y="26" text-anchor="middle" fill="#1F1F1D" font-size="11.2" font-weight="700">Protoss Natural Wall (PvZ)</text>
  {grid_nat}

  <!-- Dual 6.5-tile Pylon power fields (anti-Artosis redundancy) -->
  <circle cx="187" cy="101" r="97.5" fill="rgba(59,119,168,0.07)" stroke="#4A87BA" stroke-width="1.2" stroke-dasharray="4,3" clip-path="url(#clip-wall-p-nat)" />
  <circle cx="217" cy="71" r="97.5" fill="none" stroke="#6B9DC8" stroke-width="1.0" stroke-dasharray="2.5,3" clip-path="url(#clip-wall-p-nat)" />

  {_svg_cliff_cells(37, 41, 19, 13, 15, p_nat_cliffs)}
  <text x="82" y="51.5" text-anchor="middle" fill="#6D685E" font-size="7.2" font-weight="600">Choke cliff</text>
  <text x="95" y="196" text-anchor="middle" fill="#6D685E" font-size="7.4" font-weight="600">Choke cliff</text>

  <!-- Wall: Gateway (3x3) + Cyber Core (3x3) + Natural Nexus (5x5) -->
  {_svg_tile_bldg(37, 41, 15, 5, 1, 3, 3, "#FAF1DC", "#B57C2A", "Gateway", "3&#215;3", title_color="#6E470D", sub_color="#9A6820", title_size=8.2, sub_size=7.2)}
  {_svg_tile_bldg(37, 41, 15, 6, 4, 3, 3, "#FAF1DC", "#B57C2A", "Cyber", "Core", title_color="#6E470D", sub_color="#6E470D", title_size=8.2, sub_size=8.0)}
  {_svg_tile_bldg(37, 41, 15, 8, 8, 5, 5, "#F4E4BE", "#A36B1E", "Natural", "Nexus 5&#215;5", title_color="#5D3B09", sub_color="#7C5214", title_size=8.8, sub_size=7.6)}

  <!-- 1-Tile Zealot Hold Position Door tucked at Nexus NW corner -->
  <rect x="157" y="146" width="15" height="15" fill="#E4F3E9" stroke="#2E6F4E" stroke-width="1.4" />
  <circle cx="164.5" cy="153.5" r="4.8" fill="#C4633E" stroke="#8C3D20" stroke-width="1.1" />

  <!-- Dotted 2nd-layer emergency plug directly behind 1-tile door -->
  {_svg_tile_bldg(37, 41, 15, 9, 6, 2, 2, "#FBECE8", "#B43C2E", "2nd", "Plug", title_color="#9A2C20", sub_color="#B43C2E", title_size=7.2, sub_size=6.8, dashed=True)}

  <!-- Shield Battery directly behind gap + Deep Pylon #1 + Backup Pylon #2 -->
  {_svg_tile_bldg(37, 41, 15, 11, 5, 2, 2, "#D4E8F6", "#286494", "Battery", "2&#215;2", title_color="#1D4B70", sub_color="#286494", title_size=7.4, sub_size=6.8)}
  {_svg_tile_bldg(37, 41, 15, 9, 3, 2, 2, "#E2EEF8", "#3B77A8", "Pylon", "#1", title_color="#244F74", sub_color="#3B77A8", title_size=7.4, sub_size=6.8)}
  {_svg_tile_bldg(37, 41, 15, 11, 1, 2, 2, "#E2EEF8", "#3B77A8", "Pylon", "#2", title_color="#244F74", sub_color="#3B77A8", title_size=7.4, sub_size=6.8)}
  <text x="275" y="70" text-anchor="middle" fill="#3B77A8" font-size="7.2" font-weight="600">Anti-Artosis</text>
  <text x="275" y="80" text-anchor="middle" fill="#3B77A8" font-size="7.2" font-weight="600">6.5t backup</text>

  <!-- Natural mineral line -->
  <rect x="292" y="144" width="9" height="12" rx="2" fill="#4A87BA" />
  <rect x="292" y="162" width="9" height="12" rx="2" fill="#4A87BA" />
  <rect x="292" y="180" width="9" height="12" rx="2" fill="#4A87BA" />
  <rect x="292" y="198" width="9" height="12" rx="2" fill="#4A87BA" />
  <rect x="292" y="216" width="9" height="12" rx="2" fill="#4A87BA" />
  <text x="294" y="136" text-anchor="middle" fill="#3B77A8" font-size="7.2" font-weight="600">Minerals</text>

  <!-- At most 2 Zerglings can bite Hold Position Zealot at Nexus corner -->
  <circle cx="147" cy="150" r="3.6" fill="#C4633E" stroke="#8C3D20" stroke-width="0.9" />
  <circle cx="147" cy="157" r="3.6" fill="#C4633E" stroke="#8C3D20" stroke-width="0.9" />
  <circle cx="131" cy="153" r="3.6" fill="#C4633E" stroke="#8C3D20" stroke-width="0.9" opacity="0.7" />
  <text x="74" y="130" text-anchor="middle" fill="#235B3D" font-size="7.4" font-weight="700">1t Zealot door</text>
  <text x="74" y="141" text-anchor="middle" fill="#8C3D20" font-size="7.2" font-weight="600">Max 2 Lings hit</text>

  <rect x="18" y="248" width="324" height="26" rx="6" fill="#FAF1DC" stroke="#DFC48C" stroke-width="1" />
  <text x="180" y="264.5" text-anchor="middle" fill="#6E470D" font-size="9.0" font-weight="700">Corner 1t Zealot door (&#8804;2 Lings) &#183; Dual Pylons &#183; Battery</text>
</svg>"""

    # ------------------------------------------------------------------
    # 5. Protoss Main Ramp (PvP / PvT / vs. Random): 45-deg top-corner door
    # ------------------------------------------------------------------
    p_ramp_cliffs = [
        (2, 0), (3, 0), (4, 0),
        (3, 1), (4, 1),
        (4, 2),
        (6, 7),
        (7, 8), (8, 8),
        (8, 9), (9, 9),
        (9, 10), (10, 10),
    ]
    svg_protoss_ramp = f"""<svg viewBox="0 0 360 288" width="100%" role="img" aria-label="45-degree tile-grid diagram of a Protoss main-ramp wall for PvP, PvT, and versus Random with Gateway, Cybernetics Core, top-corner one-tile door, rear Pylon, and Shield Battery" xmlns="http://www.w3.org/2000/svg" style="display:block;font-family:system-ui,-apple-system,sans-serif;">
  <defs>
    <clipPath id="clip-wall-p-ramp"><rect x="36" y="40" width="288" height="198" /></clipPath>
  </defs>
  <rect x="4" y="4" width="352" height="280" rx="10" fill="#FAF6F0" stroke="#DDD6C8" stroke-width="1.2" />
  <text x="180" y="26" text-anchor="middle" fill="#1F1F1D" font-size="11.2" font-weight="700">Protoss Main Ramp (PvP / PvT / Random)</text>
  {grid_ramp}

  <!-- 6.5-tile rear Pylon power field covering Gateway, Cyber Core & Battery -->
  <circle cx="252" cy="130" r="117" fill="rgba(59,119,168,0.08)" stroke="#4A87BA" stroke-width="1.25" stroke-dasharray="4,3" clip-path="url(#clip-wall-p-ramp)" />

  <!-- 45-degree SW ramp approach -->
  <polygon points="36,112 108,76 162,130 144,184 90,238 36,238" fill="#F2ECE1" opacity="0.86" clip-path="url(#clip-wall-p-ramp)" />
  <g stroke="#D2C8B4" stroke-width="1.1" stroke-dasharray="3,2.5" clip-path="url(#clip-wall-p-ramp)">
    <line x1="76" y1="130" x2="122" y2="176" />
    <line x1="92" y1="114" x2="138" y2="160" />
    <line x1="108" y1="98" x2="154" y2="144" />
  </g>
  <text x="76" y="198" text-anchor="middle" fill="#767168" font-size="8.2" font-weight="700" letter-spacing="0.05em">45&#176; RAMP</text>
  <text x="76" y="210" text-anchor="middle" fill="#7D786E" font-size="7.4" font-weight="600">Low ground &#8599;</text>
  <text x="278" y="56" text-anchor="middle" fill="#6E6B64" font-size="8.4" font-weight="700">Main Base</text>

  {_svg_cliff_cells(36, 40, 16, 11, 18, p_ramp_cliffs)}
  <text x="99" y="52" text-anchor="middle" fill="#6D685E" font-size="7.2" font-weight="600">Cliff</text>
  <text x="216" y="231" text-anchor="middle" fill="#6D685E" font-size="7.2" font-weight="600">Cliff</text>

  <!-- 1-Tile Top-Corner Door tucked cleanly against NW cliff edge -->
  <rect x="126" y="76" width="18" height="18" fill="#E4F3E9" stroke="#2E6F4E" stroke-width="1.4" stroke-dasharray="3,2" />
  <circle cx="135" cy="85" r="5.0" fill="#C4633E" stroke="#8C3D20" stroke-width="1.1" />
  <text x="150" y="67" text-anchor="middle" fill="#235B3D" font-size="7.8" font-weight="700">1t corner door</text>

  <!-- Gateway + Cyber Core (or 2-Gate) spanning 45-deg crest -->
  {_svg_tile_bldg(36, 40, 18, 6, 2, 3, 3, "#FAF1DC", "#B57C2A", "Gateway", "3&#215;3", title_color="#6E470D", sub_color="#9A6820", title_size=8.8, sub_size=7.6)}
  {_svg_tile_bldg(36, 40, 18, 7, 5, 3, 3, "#FAF1DC", "#B57C2A", "Cyber Core", "or Gate #2", title_color="#6E470D", sub_color="#9A6820", title_size=8.4, sub_size=7.2)}

  <!-- Shield Battery + Deep Rear Pylon inside high-ground Main -->
  {_svg_tile_bldg(36, 40, 18, 9, 1, 2, 2, "#D4E8F6", "#286494", "Battery", "2&#215;2", title_color="#1D4B70", sub_color="#286494", title_size=7.8, sub_size=7.0)}
  {_svg_tile_bldg(36, 40, 18, 11, 4, 2, 2, "#E2EEF8", "#3B77A8", "Pylon", "Rear", title_color="#244F74", sub_color="#3B77A8", title_size=8.0, sub_size=7.2)}
  <text x="275" y="164" text-anchor="middle" fill="#3B77A8" font-size="7.6" font-weight="600">6.5t field</text>

  <!-- Enemy units held at bottom of high-ground ramp -->
  <circle cx="110" cy="136" r="4.3" fill="#4A6B82" stroke="#243E50" stroke-width="1" />
  <circle cx="122" cy="150" r="4.3" fill="#4A6B82" stroke="#243E50" stroke-width="1" />
  <circle cx="134" cy="164" r="4.3" fill="#4A6B82" stroke="#243E50" stroke-width="1" />

  <rect x="18" y="248" width="324" height="26" rx="6" fill="#FAF1DC" stroke="#DFC48C" stroke-width="1" />
  <text x="180" y="264.5" text-anchor="middle" fill="#6E470D" font-size="9.0" font-weight="700">45-degree 2-building seal &#183; Top-corner 1t door &#183; Battery</text>
</svg>"""

    # ------------------------------------------------------------------
    # 6. Zerg Natural Wall (ZvZ / ZvT): Hatch + 2 Evos + RW + Queen + Spine
    # ------------------------------------------------------------------
    z_nat_cliffs = (
        [(c, 0) for c in range(0, 9)]
        + [(c, 1) for c in range(0, 4)]
        + [(c, 2) for c in range(0, 3)]
        + [(c, 11) for c in range(0, 11)]
        + [(c, 12) for c in range(0, 11)]
        + [(c, 10) for c in range(0, 7)]
        + [(0, 9), (1, 9), (2, 9), (3, 9)]
    )
    svg_zerg_nat = f"""<svg viewBox="0 0 360 288" width="100%" role="img" aria-label="Tile-grid diagram of a Zerg natural wall with Natural Hatchery, two Evolution Chambers, Roach Warren, one-tile Queen Hold Position door, and rear Spine Crawler" xmlns="http://www.w3.org/2000/svg" style="display:block;font-family:system-ui,-apple-system,sans-serif;">
  <defs>
    <clipPath id="clip-wall-z-nat"><rect x="37" y="41" width="285" height="195" /></clipPath>
  </defs>
  <rect x="4" y="4" width="352" height="280" rx="10" fill="#FAF6F0" stroke="#DDD6C8" stroke-width="1.2" />
  <text x="180" y="26" text-anchor="middle" fill="#1F1F1D" font-size="11.2" font-weight="700">Zerg Natural Wall (ZvZ / ZvT)</text>
  {grid_nat}

  <!-- Natural Hatchery creep radius supporting Spine & Evos -->
  <circle cx="224.5" cy="168.5" r="126" fill="rgba(125,84,132,0.08)" stroke="#9A74A1" stroke-width="1.15" stroke-dasharray="4,3" clip-path="url(#clip-wall-z-nat)" />

  {_svg_cliff_cells(37, 41, 19, 13, 15, z_nat_cliffs)}
  <text x="82" y="51.5" text-anchor="middle" fill="#6D685E" font-size="7.2" font-weight="600">Choke cliff</text>
  <text x="84" y="225" text-anchor="middle" fill="#6D685E" font-size="7.2" font-weight="600">Choke cliff</text>
  <text x="64" y="108" text-anchor="middle" fill="#767168" font-size="7.6" font-weight="700" letter-spacing="0.04em">OUTSIDE</text>

  <!-- Zerg wall: Evo #1 + Roach Warren + 1t Queen door + Evo #2 + Natural Hatchery -->
  {_svg_tile_bldg(37, 41, 15, 5, 1, 3, 3, "#F1E8F4", "#7C5285", "Evo #1", "3&#215;3", title_color="#503157", sub_color="#7C5285", title_size=8.2, sub_size=7.2)}
  {_svg_tile_bldg(37, 41, 15, 6, 4, 3, 3, "#F1E8F4", "#7C5285", "Roach", "Warren", title_color="#503157", sub_color="#503157", title_size=8.2, sub_size=7.8)}
  {_svg_tile_bldg(37, 41, 15, 7, 8, 3, 3, "#F1E8F4", "#7C5285", "Evo #2", "3&#215;3", title_color="#503157", sub_color="#7C5285", title_size=8.2, sub_size=7.2)}
  {_svg_tile_bldg(37, 41, 15, 10, 6, 5, 5, "#E9DFEC", "#6F4778", "Natural", "Hatch 5&#215;5", title_color="#4B2C52", sub_color="#6F4778", title_size=8.8, sub_size=7.6)}

  <!-- 1-Tile Queen Hold Position Door between Roach Warren & Evo #2 -->
  <rect x="157" y="146" width="15" height="15" fill="#E4F3E9" stroke="#2E6F4E" stroke-width="1.4" />
  <circle cx="164.5" cy="153.5" r="4.8" fill="#6F4778" stroke="#3E2245" stroke-width="1.1" />

  <!-- Spine Crawler tucked behind the 1-tile door (7t range covers choke) -->
  {_svg_tile_bldg(37, 41, 15, 10, 4, 2, 2, "#E5D7EA", "#663E70", "Spine", "2&#215;2", title_color="#44264C", sub_color="#663E70", title_size=7.6, sub_size=6.8)}
  <line x1="187" y1="116" x2="146" y2="152" stroke="#7C5285" stroke-width="1.2" stroke-dasharray="3,2" />
  <text x="256" y="102" text-anchor="middle" fill="#663E70" font-size="7.4" font-weight="700">7t Spine cover</text>
  <text x="256" y="113" text-anchor="middle" fill="#7C5285" font-size="7.2" font-weight="600">on Hatch creep</text>

  <!-- Natural mineral line -->
  <rect x="296" y="124" width="9" height="12" rx="2" fill="#4A87BA" />
  <rect x="296" y="142" width="9" height="12" rx="2" fill="#4A87BA" />
  <rect x="296" y="160" width="9" height="12" rx="2" fill="#4A87BA" />
  <rect x="296" y="178" width="9" height="12" rx="2" fill="#4A87BA" />
  <rect x="296" y="196" width="9" height="12" rx="2" fill="#4A87BA" />

  <!-- Enemy Lings/Hellions blocked by Queen at 1t gap -->
  <circle cx="147" cy="150" r="3.6" fill="#C4633E" stroke="#8C3D20" stroke-width="0.9" />
  <circle cx="147" cy="157" r="3.6" fill="#C4633E" stroke="#8C3D20" stroke-width="0.9" />
  <circle cx="133" cy="154" r="3.6" fill="#C4633E" stroke="#8C3D20" stroke-width="0.9" opacity="0.75" />
  <text x="82" y="152" text-anchor="middle" fill="#235B3D" font-size="7.4" font-weight="700">1t Queen</text>
  <text x="82" y="163" text-anchor="middle" fill="#235B3D" font-size="7.2" font-weight="600">Hold door</text>

  <rect x="18" y="248" width="324" height="26" rx="6" fill="#EFE7F2" stroke="#CDBAD4" stroke-width="1" />
  <text x="180" y="264.5" text-anchor="middle" fill="#4B2C52" font-size="9.0" font-weight="700">Hatchery + 2 Evos + Roach Warren &#183; 1t Queen door &#183; Spine</text>
</svg>"""

    blueprints_html = f"""
    <div class="visual-explainer-card">
      <div class="ve-header">
        <h4>Wall Blueprints</h4>
        <span class="wall-bp-sub">45-degree tile-grid layouts across matchups and spawn orientations</span>
      </div>
      <div class="wall-blueprint-grid">
        <div class="wall-bp-card">
          <div class="ve-svg-wrap">{svg_terran_west}</div>
          <p class="ve-cap">
            On west-facing ramps, two 2&#215;2 Supply Depots and a 3&#215;3 Barracks seal the 45-degree diagonal crest.
            Because StarCraft II always attaches Terran add-ons to the east (+x) side, the Tech Lab or Reactor sits safely inside the main base while the front Depot lowers for troops.
          </p>
        </div>
        <div class="wall-bp-card">
          <div class="ve-svg-wrap">{svg_terran_east}</div>
          <p class="ve-cap">
            On east-facing ramps, an add-on on the wall Barracks hangs outside the ramp face where its 400 HP melts to early fire.
            Mothman seals the diagonal crest with a bare Depot, Barracks, and Depot wall, then builds add-ons safely on an interior Barracks to swap later.
          </p>
        </div>
        <div class="wall-bp-card">
          <div class="ve-svg-wrap">{svg_terran_nat}</div>
          <p class="ve-cap">
            Against Zergling, Baneling, and Hellion runbys, the 5&#215;5 Natural Command Center anchors one side of the natural choke while a 3&#215;3 Bunker and two 2&#215;2 Supply Depots seal the rest.
            SCVs repair the Bunker from behind while the upper Depot drops to move out.
          </p>
        </div>
        <div class="wall-bp-card">
          <div class="ve-svg-wrap">{svg_protoss_nat}</div>
          <p class="ve-cap">
            A 3&#215;3 Gateway, 3&#215;3 Cybernetics Core, and the 5&#215;5 Natural Nexus seal the choke around a one-tile Zealot door tucked at the Nexus corner so at most two Zerglings can fight at once.
            A Shield Battery heals from behind, two deep rear Pylons prevent single-Pylon unpowering, and a dotted backup plug seals emergency floods.
          </p>
        </div>
        <div class="wall-bp-card">
          <div class="ve-svg-wrap">{svg_protoss_ramp}</div>
          <p class="ve-cap">
            On standard 45-degree main ramps, a Gateway and Cybernetics Core (or two Gateways) anchor to the lower cliff and leave a single-tile top-corner doorway against the upper cliff edge.
            A deep rear Pylon powers both buildings and a nearby Shield Battery behind the choke.
          </p>
        </div>
        <div class="wall-bp-card">
          <div class="ve-svg-wrap">{svg_zerg_nat}</div>
          <p class="ve-cap">
            Two 3&#215;3 Evolution Chambers, a 3&#215;3 Roach Warren, and the 5&#215;5 Natural Hatchery close the natural entrance to a single one-tile gap held by a Queen on Hold Position.
            A Spine Crawler roots behind the gap out of melee reach while covering the doorway.
          </p>
        </div>
      </div>
    </div>
"""

    wall_rows = [
        (
            "Our Walls in Action",
            "Live wins showing Mothman's ramp and natural walls absorbing early aggression.",
            [
                (
                    "wall:terran_main_ramp",
                    "Terran · TvZ · Incorporeal AIE · Win",
                    "Terran Main-Ramp Depot Gate",
                    "Two Supply Depots and a Barracks seal the main ramp with the Tech Lab tucked inside. The front Depot lowers right on cue as Marines march out to clear incoming Zerglings.",
                ),
                (
                    "wall:protoss_main_ramp",
                    "Protoss · PvP · Incorporeal AIE · Win",
                    "Protoss Tight Main-Ramp Wall",
                    "Two Gateways and a Cybernetics Core pinch the high-ground ramp behind a safe rear Pylon. Stalkers and Zealots hold the choke against an uphill push and drive back down the ramp.",
                ),
                (
                    "wall:protoss_nat_choke",
                    "Protoss · PvZ · Ultralove AIE · Win",
                    "Protoss Natural-Choke Zealot Hold",
                    "Two Gateways and a Cybernetics Core span the natural entrance in front of the second Nexus. A single Zealot holds the one-tile doorway while ranged troops clear Zerglings outside the wall.",
                ),
            ],
        ),
        (
            "Wall-Punish & Wall-Break Strategies",
            "How Mothman exploits unsealed openings or smashes straight through completed enemy walls.",
            [
                (
                    "punish:zerg_open_wall",
                    "Zerg · ZvP · Persephone AIE · Win",
                    "Open-Wall Speedling Flood",
                    "The opponent spreads a Gateway and Cybernetics Core without sealing the entrance. Mothman's Zerglings sprint straight past the gap and cut down Protoss workers across the mineral line.",
                ),
                (
                    "punish:protoss_adept_shade",
                    "Protoss · PvT · Persephone AIE · Win",
                    "Open-Natural Adept Shade Harass",
                    "The Terran main ramp is sealed, but the natural expansion sits unguarded. Adepts chain Shades past the ramp straight into the open natural to pick off workers while Marines chase.",
                ),
                (
                    "punish:terran_wall_break",
                    "Terran · TvP · Torches AIE · Win",
                    "Proxy 2-Rax Marauder Wall-Break",
                    "When Protoss seals the natural with Gateways and a Cybernetics Core, early Marauders and Marines focus down the front Gateway, tear open the choke, and flood the expansion.",
                ),
            ],
        ),
    ]

    clips_sections: List[str] = []
    for row_title, row_desc, specs in wall_rows:
        cards: List[str] = []
        for key, meta_l, title, cap in specs:
            src = mp4_map.get(key)
            if not src:
                continue
            poster = poster_map.get(key, "")
            media_html = render_video_element(
                src=src,
                poster=poster,
                title=title,
                download_url=src,
                playable_mp4=True,
            )
            cards.append(
                f'<article class="clip-card">'
                f'<div class="gallery-meta-row"><span>{html.escape(meta_l)}</span></div>'
                f"<h5>{html.escape(title)}</h5>"
                f'<figure class="clip-figure">{media_html}<figcaption>{html.escape(cap)}</figcaption></figure>'
                f"</article>"
            )
        if cards:
            clips_sections.append(
                f'<div class="wall-clips-group">'
                f'<h4 class="wall-row-title">{html.escape(row_title)}</h4>'
                f'<p class="wall-row-desc">{html.escape(row_desc)}</p>'
                f'<div class="wall-clips-grid">{"".join(cards)}</div>'
                f"</div>"
            )

    return blueprints_html + "".join(clips_sections)


def render_matchup_evaluation_section(
    rich: Dict[str, Any],
    section_num: str = "Section 2",
    staged_mp4_map: Optional[Dict[str, str]] = None,
    staged_poster_map: Optional[Dict[str, str]] = None,
) -> str:
    mus = rich["matchups"]
    cb = rich.get("current_build") or {}
    has_cb = bool(cb.get("by_matchup"))
    b_tag = cb.get("build_tag") or cb.get("loop_num")
    build_lbl = f"Build {b_tag}" if b_tag else "Current Build"
    if cb.get("is_shipped") and cb.get("ship_num"):
        rel_lbl = f"Release #{cb['ship_num']} ({build_lbl})"
        rel_in_parens = f"Release #{cb['ship_num']}, {build_lbl}"
    elif b_tag:
        rel_lbl = f"{build_lbl} (Latest Benchmark)"
        rel_in_parens = f"{build_lbl}, Latest Benchmark"
    else:
        rel_lbl = build_lbl
        rel_in_parens = build_lbl

    # Enrich matchup entries with current-build stats so charts, tables, and JS drawer reflect current state
    mu_list: List[Dict[str, Any]] = []
    for mu in MATCHUPS_ORDER:
        if mu not in mus:
            continue
        ent = dict(mus[mu])
        if has_cb and mu in cb["by_matchup"]:
            ent["cur_local"] = cb["by_matchup"][mu]["ext"]
            ent["cur_core"] = cb["by_matchup"][mu]["core"]
        else:
            ent["cur_local"] = ent["local"]
            ent["cur_core"] = ent["core"]
        ent["build_label"] = build_lbl
        mu_list.append(ent)

    mu_json = json.dumps(mu_list, ensure_ascii=False).replace("</", "<\\/")

    def _fmt_wlt(d: Dict[str, Any]) -> str:
        return f"{d.get('w', 0)}–{d.get('l', 0)}" + (f"–{d['t']}" if d.get("t") else "")

    # Headline cohort strip for current shipped build
    cohort_strip_html = ""
    if has_cb:
        co = cb["cohorts"]
        def _min_tag(c_obj: Dict[str, Any]) -> str:
            return f" · {c_obj['min_ratio']:.2f}× min" if c_obj.get("min_ratio") is not None else ""
        chips = [
            ("All 84 Local", f"{_fmt_wlt(co['all'])}", f"{co['all']['wr']:.1f}% wins · {co['all']['tr']:.2f}× trade{_min_tag(co['all'])}"),
            ("78 External", f"{_fmt_wlt(co['ext'])}", f"{co['ext']['wr']:.1f}% wins · {co['ext']['tr']:.2f}× trade{_min_tag(co['ext'])}"),
            ("14 Core Bots", f"{_fmt_wlt(co['core'])}", f"{co['core']['wr']:.1f}% wins · {co['core']['tr']:.2f}× trade{_min_tag(co['core'])}"),
            ("12 Held-Out Bots", f"{_fmt_wlt(co['unseen'])}", f"{co['unseen']['wr']:.1f}% wins · {co['unseen']['tr']:.2f}× trade{_min_tag(co['unseen'])}"),
        ]
        if co["h2h"]["n"]:
            chips.append(
                (f"Head-to-Head ({co['h2h']['n']}g)", f"{_fmt_wlt(co['h2h'])}", f"{co['h2h']['wr']:.1f}% vs. prev live · {co['h2h']['tr']:.2f}×")
            )
        elif (co.get("selfplay") or {}).get("n"):
            sp = co["selfplay"]
            rid_low = str(cb.get("run_id") or "").lower()
            if "iter81c_" in rid_low or "iter82b_" in rid_low or "iter85c_" in rid_low or "iter86e_" in rid_low or "iter87g_" in rid_low or "iter88e_" in rid_low or "iter89c_" in rid_low:
                chips.append(
                    (f"Head-to-Head ({sp['n']}g)", f"{_fmt_wlt(sp)}", f"{sp['wr']:.1f}% vs. prev live · {sp['tr']:.2f}×")
                )
            else:
                chips.append(
                    (f"Self-Play ({sp['n']}g)", f"{_fmt_wlt(sp)}", f"{sp['wr']:.1f}% vs. self · {sp['tr']:.2f}×")
                )
        cohort_strip_html = (
            '<div class="cohort-strip">'
            + "".join(
                f'<div class="cohort-card"><span class="m-lbl">{html.escape(k)}</span>'
                f'<strong>{html.escape(v)}</strong><span class="cohort-sub">{html.escape(sub)}</span></div>'
                for k, v, sub in chips
            )
            + "</div>"
        )

    # Per-race current table (Protoss / Terran / Zerg)
    race_table_html = ""
    if has_cb and cb.get("by_race"):
        r_rows = []
        for rname in ("Protoss", "Terran", "Zerg"):
            rd = cb["by_race"][rname]
            ex, cr, un = rd["ext"], rd["core"], rd["unseen"]
            min_cell = f'{ex["min_ratio"]:.2f}×' if ex.get("min_ratio") is not None else "--"
            r_rows.append(
                f"<tr>"
                f"<td><strong>{rname}</strong></td>"
                f'<td style="text-align:right"><strong>{ex["wr"]:.1f}%</strong> <span class="t-muted">({_fmt_wlt(ex)})</span></td>'
                f'<td style="text-align:right">{ex["nl"]:.1f}%</td>'
                f'<td style="text-align:right">{cr["wr"]:.1f}% <span class="t-muted">({_fmt_wlt(cr)})</span></td>'
                f'<td style="text-align:right">{un["wr"]:.1f}% <span class="t-muted">({_fmt_wlt(un)})</span></td>'
                f'<td style="text-align:right">{ex["tr"]:.2f}×</td>'
                f'<td style="text-align:right">{min_cell}</td>'
                f'<td style="text-align:right">{ex["sb"]:.1f}%</td>'
                f"</tr>"
            )
        ext_ov = cb["cohorts"]["ext"]
        sec_bits = []
        if ext_ov.get("gas_ratio") is not None:
            sec_bits.append(f"Gas collected {ext_ov['gas_ratio']:.2f}× ({ext_ov.get('our_gas_avg', 0):,.0f} vs. {ext_ov.get('opp_gas_avg', 0):,.0f} avg)")
        if ext_ov.get("our_upg_lv") is not None and ext_ov.get("opp_upg_lv") is not None:
            sec_bits.append(f"combat upgrade levels {ext_ov['our_upg_lv']:.1f} vs. opponent {ext_ov['opp_upg_lv']:.1f}")
        if ext_ov.get("t1_pct") is not None:
            sec_bits.append(f"unit tier mix {ext_ov['t1_pct']:.0f}% T1 / {ext_ov['t2_pct']:.0f}% T2 / {ext_ov['t3_pct']:.0f}% T3")
        sec_diag_p = (
            f'\n  <p class="t-muted" style="margin:-0.9rem 0 1.2rem;font-size:0.84rem;">'
            f'Secondary diagnostics across all 78 external games: {"; ".join(sec_bits)}.</p>'
            if sec_bits
            else ""
        )
        race_table_html = f"""
  <h3 style="margin:1.25rem 0 0.45rem;font-size:1.08rem;">Results by Race</h3>
  <div class="table-wrap table-compact" style="margin-bottom:1.35rem;">
    <table>
      <thead>
        <tr>
          <th>Race</th>
          <th style="text-align:right">All 26 External</th>
          <th style="text-align:right">Win + Tie %</th>
          <th style="text-align:right">14 Core Bots</th>
          <th style="text-align:right">12 Held-Out Bots</th>
          <th style="text-align:right">Trade Ratio</th>
          <th style="text-align:right">Minerals Collected</th>
          <th style="text-align:right">Supply-Blocked</th>
        </tr>
      </thead>
      <tbody>{"".join(r_rows)}</tbody>
    </table>
  </div>{sec_diag_p}
"""

    # Interactive 9-matchup pills (show current local WR% right on each pill!)
    mu_pills = []
    base_pills = []
    for idx, m in enumerate(mu_list):
        cls = "cat-pill is-active" if idx == 0 else "cat-pill"
        c_wr = (m.get("cur_local") or {}).get("wr", 0.0)
        mu_pills.append(
            f'<button type="button" class="{cls}" data-mu-idx="{idx}">{m["matchup"]} · {c_wr:.0f}%</button>'
        )
        base_pills.append(
            f'<button type="button" class="{cls}" data-base-idx="{idx}">{m["matchup"]}</button>'
        )

    # Complete 9-matchup Win-Rate & Discrepancy summary table
    wr_svg = _render_matchup_wr_svg(mu_list, build_label=build_lbl)
    wr_rows = []
    for m in mu_list:
        prd = m.get("prod") or {}
        cor = m.get("cur_core") or {}
        loc = m.get("cur_local") or {}
        p_rec = _fmt_wlt(prd)
        c_rec = _fmt_wlt(cor)
        l_rec = _fmt_wlt(loc)
        l_wr = float(loc.get("wr") or 0.0)
        wr_cls = ' style="color:#1F6E43;font-weight:700;"' if l_wr >= 50.0 else (' style="color:#B43C2E;font-weight:700;"' if l_wr <= 25.0 else ' style="font-weight:600;"')
        wr_rows.append(
            f"<tr>"
            f"<td><strong>{m['matchup']}</strong></td>"
            f'<td style="text-align:right"><span{wr_cls}>{l_wr:.1f}%</span> <span class="t-muted">({l_rec})</span></td>'
            f'<td style="text-align:right">{float(loc.get("nl") or 0.0):.1f}%</td>'
            f'<td style="text-align:right">{float(cor.get("wr") or 0.0):.1f}% <span class="t-muted">({c_rec})</span></td>'
            f'<td style="text-align:right">{float(loc.get("tr") or 0.0):.2f}×</td>'
            f'<td style="text-align:right">{float(loc.get("sb") or 0.0):.1f}%</td>'
            f'<td style="text-align:right">{float(prd.get("wr") or 0.0):.1f}% <span class="t-muted">({p_rec})</span></td>'
            f"</tr>"
        )

    def _render_open_steps(steps: List[Dict[str, Any]]) -> str:
        if not steps:
            return '<span class="t-muted">Insufficient early build events.</span>'
        chips = []
        for s in steps:
            chips.append(
                f'<div class="bo-step">'
                f'<span class="bo-time">{html.escape(s["time"])} · {s["sup"]} sup</span>'
                f'<strong>{html.escape(s["name"])}</strong>'
                f'<span class="bo-pct">{s["pct"]}% of games</span>'
                f"</div>"
            )
        return "".join(chips)

    def _render_styles(styles: List[str]) -> str:
        return "".join(f'<span class="style-chip">{html.escape(st)}</span>' for st in styles)

    first = mu_list[0] if mu_list else None
    first_html = ""
    if first:
        loc = first["cur_local"]
        cor = first.get("cur_core") or {}
        prd = first["prod"]
        prd_s = f"{prd.get('wr',0):.1f}% · {_fmt_wlt(prd)} ({prd['tr']:.2f}×)" if prd["n"] else "—"
        cor_s = f"{cor.get('wr',0):.1f}% · {_fmt_wlt(cor)} ({cor.get('tr',0):.2f}×)" if cor.get("n") else "—"
        loc_s = f"{loc.get('wr',0):.1f}% · {_fmt_wlt(loc)} ({loc['tr']:.2f}×)" if loc["n"] else "—"
        sc = first.get("supply_curve", {})
        sc_txt = f"2m: {sc.get('2', 0):.0f} · 3m: {sc.get('3', 0):.0f} · 4m: {sc.get('4', 0):.0f} · 5m: {sc.get('5', 0):.0f} median supply"
        sup_svg = _render_hist_svg(first.get("supply_hist", []), "#C4633E", f"{first['matchup']} minute 4 supply histogram")
        nat_svg = _render_hist_svg(first.get("nat_hist", []), "#4A6B82", f"{first['matchup']} natural expansion timing histogram")
        first_html = f"""
      <div class="detail-top-row">
        <div class="detail-title" id="mu-detail-title">{first['matchup']} ({first['race']})</div>
        <span class="detail-file" id="mu-detail-meta">Avg duration {loc['dur_m']:.1f}m · {loc['bases']:.1f} peak bases</span>
      </div>
      <div class="metric-strip" id="mu-detail-metrics">
        <div class="m-chip"><span class="m-lbl">{html.escape(build_lbl)} · All 26</span><strong>{loc_s}</strong></div>
        <div class="m-chip"><span class="m-lbl">{html.escape(build_lbl)} · 14 Core</span><strong>{cor_s}</strong></div>
        <div class="m-chip"><span class="m-lbl">Recent Live Ladder (v1)</span><strong>{prd_s}</strong></div>
        <div class="m-chip"><span class="m-lbl">Time Supply-Blocked</span><strong>{loc['sb']:.1f}%</strong></div>
        <div class="m-chip"><span class="m-lbl">Workers (4m / 6m / Peak)</span><strong>{loc['w4m']:.0f} / {loc['w6m']:.0f} / {loc['pkw']:.0f}</strong></div>
        <div class="m-chip"><span class="m-lbl">Peak Army Value (Us / Opp)</span><strong>{loc['pka']:,} / {loc['opka']:,}</strong></div>
      </div>

      <div class="bo-box">
        <div class="bo-header">
          <div class="mini-kicker" style="margin:0;">First 4 Minutes · Opening Build Order &amp; Style</div>
          <div class="style-chips" id="mu-open-styles">{_render_styles(first.get("opening_styles", []))}</div>
        </div>
        <div class="bo-strip" id="mu-open-steps">{_render_open_steps(first.get("opening_steps", []))}</div>
      </div>

      <div class="hist-pair">
        <div class="hist-card">
          <div class="mini-kicker">Supply Count Histogram (Minute 4)</div>
          <div id="mu-sup-hist">{sup_svg}</div>
          <div class="hist-foot" id="mu-sup-curve">{html.escape(sc_txt)}</div>
        </div>
        <div class="hist-card">
          <div class="mini-kicker">Natural Expansion Timing Histogram</div>
          <div id="mu-nat-hist">{nat_svg}</div>
          <div class="hist-foot" id="mu-nat-foot">Median: {_fmt_mmss(first['nat_sec'])} · Pro median: {_fmt_mmss(first['pro_nat_sec'])}</div>
        </div>
      </div>

      <div class="mu-two-col" style="margin-top:0.85rem;">
        <div>
          <div class="mini-kicker">What is working</div>
          <p class="detail-body" id="mu-detail-working">{html.escape(first['working'])}</p>
        </div>
        <div>
          <div class="mini-kicker">Where it breaks</div>
          <p class="detail-body" id="mu-detail-gaps">{html.escape(first['gaps'])}</p>
        </div>
      </div>
"""

    # Current 3-race Base Walls, SimCity & Creep Spread strip (replaces stale pre-fix NULL chart on index.html)
    _pc_z_creep = (((rich.get("pro_curves") or {}).get("macro_abilities") or {}).get("by_race") or {}).get("Zerg", {}).get("creep_tumor_spread") or {}
    _m_creep_ad = ((_pc_z_creep.get("mothman") or {}).get("adopt_pct"))
    _p_creep_ad = ((_pc_z_creep.get("pros") or {}).get("adopt_pct"))
    _m_creep_cnt = int(((_pc_z_creep.get("mothman") or {}).get("sum_casts")) or 0)
    _z_creep_stat = (
        f"{float(_m_creep_ad):.1f}% Creep spread (vs. Pro {float(_p_creep_ad):.1f}%)"
        if (_m_creep_ad is not None and _p_creep_ad is not None)
        else "80.8% Creep spread (vs. Pro 80.2%)"
    )
    _z_creep_note = (
        f"Base-site clearance checks keep expansion tiles open while Creep Tumors spread vision across the map ({_m_creep_cnt:,} tumor-to-tumor spreads across external games)."
        if _m_creep_cnt > 0
        else "Base-site clearance checks keep expansion tiles open while Creep Tumors spread vision across the map."
    )
    pro_bp_block = f"""
    <div class="base-control-grid">
      <div class="base-control-stack">
        <div class="base-control-card">
          <div class="bc-kicker">Protoss · 82.8% Live Ramp &amp; Choke Walls (0 Self-Traps)</div>
          <p>Matched our live walling high at 24 of 29 games with zero self-traps, 0.0% Pylon clumping, and emergency doorway Battery or Pylon cancels.</p>
        </div>
        <div class="base-control-card">
          <div class="bc-kicker">Terran · 96.4% Live Main-Ramp Walling</div>
          <p>27 of 28 live games sealed across spawns (the sole open ramp was a 4.25× win against PolyMorph), alongside 2 late Barracks add-on lifts.</p>
        </div>
      </div>
      <div class="base-control-card base-control-card-media">
        <div class="bc-kicker">Zerg · {html.escape(_z_creep_stat)}</div>
        <p>{html.escape(_z_creep_note)}</p>
        <div class="still-annotated still-compact">
          <img class="clip-img" src="./media/diagram_zerg_creep_spread.jpg"
               alt="Zerg Hatchery with active Creep Tumor spreading creep outward away from mineral and expansion tiles"
               data-lightbox-src="./media/diagram_zerg_creep_spread.jpg"
               data-lightbox-alt="Zerg Creep Tumor spreading outward away from expansion tiles" />
          <span class="still-callout" style="right:3%;bottom:8%;">Active Creep Tumor spreading outward</span>
        </div>
      </div>
    </div>
"""
    walling_showcase_html = _render_walling_blueprints_and_clips(
        staged_mp4_map=staged_mp4_map,
        staged_poster_map=staged_poster_map,
    )

    # Unified visual tactics section: How Armies Form Up, Flank, and Rotate (#how-we-fight)
    pcp = rich.get("pro_combat_positioning") or {}
    pcp_by_race = pcp.get("by_race") or {}
    pcp_meta = pcp.get("meta") or {}
    pcp_our_lbl = str(pcp.get("our_label") or build_lbl)
    pcp_table_drawer = ""
    concave_svg_cap = (
        "Mothman forms positive concave arcs across all three races so back-rank ranged units stay in weapon range "
        "while melee units screen up front."
    )
    if pcp_by_race:
        def _fmt_pcp_pct(v: Any) -> str:
            return "—" if v is None else f"{float(v):.1f}%"

        def _fmt_pcp_tile(v: Any) -> str:
            return "—" if v is None else f"{float(v):.2f}t"

        def _norm_wrap(v: Any) -> float:
            fv = float(v)
            return 0.0 if abs(fv) < 0.005 else fv

        def _fmt_pcp_signed(v: Any) -> str:
            if v is None:
                return "—"
            fv = _norm_wrap(v)
            return "0.00" if fv == 0.0 else f"{fv:+.2f}"

        pcp_rows = []
        pro_large_vals: List[float] = []
        our_large_vals: List[float] = []
        pro_wrap_vals: List[float] = []
        our_wrap_pairs: List[Tuple[str, float]] = []
        for rname in ("Protoss", "Terran", "Zerg"):
            rd = pcp_by_race.get(rname) or {}
            pr = rd.get("pro") or {}
            mm = rd.get("mothman") or {}
            if not pr or not mm:
                continue
            if pr.get("large_battle_pct") is not None:
                pro_large_vals.append(float(pr["large_battle_pct"]))
            if mm.get("large_battle_pct") is not None:
                our_large_vals.append(float(mm["large_battle_pct"]))
            if pr.get("concave_wrap_score") is not None:
                pro_wrap_vals.append(float(pr["concave_wrap_score"]))
            if mm.get("concave_wrap_score") is not None:
                our_wrap_pairs.append((rname, float(mm["concave_wrap_score"])))
            pcp_rows.append(
                f"<tr>"
                f"<td><strong>{rname}</strong></td>"
                f'<td style="text-align:right">{_fmt_pcp_pct(pr.get("large_battle_pct"))} / <strong>{_fmt_pcp_pct(mm.get("large_battle_pct"))}</strong></td>'
                f'<td style="text-align:right">{_fmt_pcp_tile(pr.get("frontage_width_t"))} / {_fmt_pcp_tile(mm.get("frontage_width_t"))}</td>'
                f'<td style="text-align:right">{_fmt_pcp_signed(pr.get("concave_wrap_score"))} / <strong>{_fmt_pcp_signed(mm.get("concave_wrap_score"))}</strong></td>'
                f'<td style="text-align:right">{_fmt_pcp_pct(pr.get("role_inversion_pct"))} / {_fmt_pcp_pct(mm.get("role_inversion_pct"))}</td>'
                f'<td style="text-align:right">{_fmt_pcp_pct(pr.get("in_range_pct"))} / {_fmt_pcp_pct(mm.get("in_range_pct"))}</td>'
                f'<td style="text-align:right">{_fmt_pcp_pct(pr.get("fighting_uphill_pct"))} / {_fmt_pcp_pct(mm.get("fighting_uphill_pct"))}</td>'
                f'<td style="text-align:right">{_fmt_pcp_pct(pr.get("splash_clump_pct"))} / {_fmt_pcp_pct(mm.get("splash_clump_pct"))}</td>'
                f"</tr>"
            )
        if pcp_rows:
            if our_wrap_pairs and pro_wrap_vals and our_large_vals and pro_large_vals:
                norm_pairs = [(r, _norm_wrap(v)) for r, v in our_wrap_pairs]
                pos_w = [f"{r} ({_fmt_pcp_signed(v)})" for r, v in norm_pairs if v > 0.0]
                flat_w = [f"{r} (0.00)" for r, v in norm_pairs if v == 0.0]
                neg_w = [f"{r} ({_fmt_pcp_signed(v)})" for r, v in norm_pairs if v < 0.0]
                pro_min_s = _fmt_pcp_signed(min(pro_wrap_vals))
                pro_max_s = _fmt_pcp_signed(max(pro_wrap_vals))
                if len(pos_w) == len(norm_pairs):
                    wrap_clause = f"All three Mothman races form positive concave arcs ({', '.join(pos_w)} vs. Grandmaster {pro_min_s} to {pro_max_s})"
                elif pos_w and (flat_w or neg_w):
                    pos_join = " and ".join(pos_w) if len(pos_w) == 2 else ", ".join(pos_w)
                    pos_phrase = "form positive concave arcs" if len(pos_w) > 1 else "forms a positive concave arc"
                    tail_parts: List[str] = []
                    if flat_w:
                        f_join = " and ".join(flat_w) if len(flat_w) == 2 else ", ".join(flat_w)
                        f_verb = "stay" if len(flat_w) > 1 else "stays"
                        tail_parts.append(f"{f_join} {f_verb} flat")
                    if neg_w:
                        n_join = " and ".join(neg_w) if len(neg_w) == 2 else ", ".join(neg_w)
                        n_verb = "sit" if len(neg_w) > 1 else "sits"
                        tail_parts.append(f"{n_join} {n_verb} narrower")
                    wrap_clause = f"{pos_join} {pos_phrase} (vs. Grandmaster {pro_min_s} to {pro_max_s}) while {' and '.join(tail_parts)}"
                else:
                    all_join = ", ".join(f"{r} ({_fmt_pcp_signed(v)})" for r, v in norm_pairs)
                    wrap_clause = f"Measured concave wrap sits at {all_join} (vs. Grandmaster {pro_min_s} to {pro_max_s})"
                concave_svg_cap = (
                    f"{wrap_clause}, and armies still engage in smaller packs "
                    f"({min(our_large_vals):.0f}% to {max(our_large_vals):.0f}% 10+ unit fights vs. Pro {min(pro_large_vals):.0f}% to {max(pro_large_vals):.0f}%)."
                )
            pcp_table_drawer = f"""
      <details class="tech-drawer">
        <summary>View per-race battle geometry table (Pro vs. Mothman)</summary>
        <div class="table-wrap table-compact" style="margin-top:0.65rem;">
          <table>
            <thead>
              <tr>
                <th>Race <span class="t-muted">(Pro / Mothman)</span></th>
                <th style="text-align:right">Pack &ge;10</th>
                <th style="text-align:right">Frontage</th>
                <th style="text-align:right">Concave</th>
                <th style="text-align:right">Role Inv.</th>
                <th style="text-align:right">In-Range</th>
                <th style="text-align:right">Uphill</th>
                <th style="text-align:right">2t Clump</th>
              </tr>
            </thead>
            <tbody>{"".join(pcp_rows)}</tbody>
          </table>
        </div>
        <p class="table-note" style="margin-top:0.45rem;">
          Cells show Grandmaster / Mothman. Frontage is firing-line width in tiles; positive concave means flanks arc forward around the enemy;
          Role Inv. counts battles where ranged units sit ahead of melee; In-Range is the share of units able to shoot;
          Uphill is attacks fired from low ground; 2t Clump is units within two tiles of an ally during splash fights.
        </p>
      </details>
"""

    pag = rich.get("pro_army_group_positioning") or {}
    pag_by_race = pag.get("by_race") or {}
    pag_table_drawer = ""
    our_rot_vals: List[float] = []
    pro_rot_vals: List[float] = []
    our_mp_vals: List[float] = []
    pro_mp_vals: List[float] = []
    our_trk_vals: List[float] = []
    pro_trk_vals: List[float] = []
    rot_svg_cap = (
        "Mothman already matches Grandmaster multi-prong pressure in some races, while switching away from "
        "defended chokes and cutting solo trickle deaths remain clear areas to gain ground."
    )
    if pag_by_race:
        def _fmt_ag_pct(v: Any) -> str:
            return "—" if v is None else f"{float(v):.1f}%"

        def _fmt_ag_num(v: Any) -> str:
            return "—" if v is None else f"{float(v):.2f}"

        ag_rows = []
        for rname in ("Protoss", "Terran", "Zerg"):
            rd = pag_by_race.get(rname) or {}
            pr = rd.get("pro") or {}
            mm = rd.get("mothman") or {}
            if not pr or not mm:
                continue
            if pr.get("rotations_per_game") is not None:
                pro_rot_vals.append(float(pr["rotations_per_game"]))
            if mm.get("rotations_per_game") is not None:
                our_rot_vals.append(float(mm["rotations_per_game"]))
            if pr.get("multiprong_attack_pct") is not None:
                pro_mp_vals.append(float(pr["multiprong_attack_pct"]))
            if mm.get("multiprong_attack_pct") is not None:
                our_mp_vals.append(float(mm["multiprong_attack_pct"]))
            if pr.get("solo_trickle_death_pct") is not None:
                pro_trk_vals.append(float(pr["solo_trickle_death_pct"]))
            if mm.get("solo_trickle_death_pct") is not None:
                our_trk_vals.append(float(mm["solo_trickle_death_pct"]))
            ag_rows.append(
                f"<tr>"
                f"<td><strong>{rname}</strong></td>"
                f'<td style="text-align:right">{_fmt_ag_pct(pr.get("multiprong_attack_pct"))} / {_fmt_ag_pct(mm.get("multiprong_attack_pct"))}</td>'
                f'<td style="text-align:right">{_fmt_ag_pct(pr.get("synchronized_harass_pct"))} / {_fmt_ag_pct(mm.get("synchronized_harass_pct"))}</td>'
                f'<td style="text-align:right">{_fmt_ag_num(pr.get("harass_events_per_10m"))} / {_fmt_ag_num(mm.get("harass_events_per_10m"))}</td>'
                f'<td style="text-align:right">{_fmt_ag_pct(pr.get("reinforce_linked_pct"))} / {_fmt_ag_pct(mm.get("reinforce_linked_pct"))}</td>'
                f'<td style="text-align:right">{_fmt_ag_pct(pr.get("solo_trickle_death_pct"))} / <strong>{_fmt_ag_pct(mm.get("solo_trickle_death_pct"))}</strong></td>'
                f'<td style="text-align:right">{_fmt_ag_pct(pr.get("disengage_and_regroup_pct"))} / {_fmt_ag_pct(mm.get("disengage_and_regroup_pct"))}</td>'
                f'<td style="text-align:right">{_fmt_ag_pct(pr.get("fight_to_annihilation_pct"))} / {_fmt_ag_pct(mm.get("fight_to_annihilation_pct"))}</td>'
                f'<td style="text-align:right">{_fmt_ag_num(pr.get("rotations_per_game"))} / <strong>{_fmt_ag_num(mm.get("rotations_per_game"))}</strong></td>'
                f"</tr>"
            )
        if ag_rows:
            if our_rot_vals and pro_rot_vals and our_mp_vals and pro_mp_vals and our_trk_vals and pro_trk_vals:
                rot_svg_cap = (
                    f"Multi-prong rate runs {min(our_mp_vals):.1f}% to {max(our_mp_vals):.1f}% (vs. Pro {min(pro_mp_vals):.1f}% to {max(pro_mp_vals):.1f}%), "
                    f"while base-to-base rotations sit at {min(our_rot_vals):.2f} to {max(our_rot_vals):.2f}/game (Pro {min(pro_rot_vals):.2f} to {max(pro_rot_vals):.2f}) "
                    f"and solo trickle deaths at {min(our_trk_vals):.0f}% to {max(our_trk_vals):.0f}% (Pro {min(pro_trk_vals):.0f}% to {max(pro_trk_vals):.0f}%)."
                )
            pag_table_drawer = f"""
      <details class="tech-drawer">
        <summary>View per-race movement &amp; harassment table (Pro vs. Mothman)</summary>
        <div class="table-wrap table-compact" style="margin-top:0.65rem;">
          <table>
            <thead>
              <tr>
                <th>Race <span class="t-muted">(Pro / Mothman)</span></th>
                <th style="text-align:right">Multiprong</th>
                <th style="text-align:right">Sync Harass</th>
                <th style="text-align:right">Harass/10m</th>
                <th style="text-align:right">Reinf. Link</th>
                <th style="text-align:right">Trickle</th>
                <th style="text-align:right">Regroup</th>
                <th style="text-align:right">Annihil.</th>
                <th style="text-align:right">Rot./Game</th>
              </tr>
            </thead>
            <tbody>{"".join(ag_rows)}</tbody>
          </table>
        </div>
        <p class="table-note" style="margin-top:0.45rem;">
          Cells show Grandmaster / Mothman. Multiprong counts attacks where two or more squads at least 25 tiles apart pressure separate bases;
          Sync Harass is drops or raids timed with a main push; Reinf. Link is new units merging into a squad before fighting;
          Trickle is mid-game deaths with two or fewer allies nearby; Annihil. is near-total wipeouts; Rot./Game is intentional switches away from a defended base.
        </p>
      </details>
"""

    concave_diagram_svg = """
<svg viewBox="0 0 520 268" class="diagram-svg" role="img" aria-label="Comparison diagram of a clumped ball in a narrow choke versus a wide concave arc with melee screen">
  <!-- Left sub-panel: Clumped Ball -->
  <rect x="6" y="6" width="246" height="256" rx="10" fill="#FDF6F5" stroke="#E8CECA" stroke-width="1.2" />
  <text x="129" y="25" text-anchor="middle" fill="#96352E" font-size="11.5" font-weight="700">Clumped Ball · Narrow Choke</text>
  <text x="129" y="42" text-anchor="middle" fill="#4A6B82" font-size="9.5" font-weight="600">Enemy front</text>
  <rect x="96" y="48" width="18" height="13" rx="3" fill="#4A6B82" />
  <rect x="120" y="48" width="18" height="13" rx="3" fill="#4A6B82" />
  <rect x="144" y="48" width="18" height="13" rx="3" fill="#4A6B82" />

  <!-- Firing lines only from 3 front units -->
  <line x1="113" y1="96" x2="105" y2="63" stroke="#C4633E" stroke-width="1.6" />
  <line x1="129" y1="94" x2="129" y2="63" stroke="#C4633E" stroke-width="1.6" />
  <line x1="145" y1="96" x2="153" y2="63" stroke="#C4633E" stroke-width="1.6" />

  <!-- Short dashed range lines from rear units falling short -->
  <line x1="114" y1="121" x2="112" y2="88" stroke="#9B968B" stroke-width="1.1" stroke-dasharray="3,2" />
  <line x1="129" y1="122" x2="129" y2="88" stroke="#9B968B" stroke-width="1.1" stroke-dasharray="3,2" />
  <line x1="144" y1="121" x2="146" y2="88" stroke="#9B968B" stroke-width="1.1" stroke-dasharray="3,2" />

  <!-- Splash danger radius hitting clumped cluster -->
  <circle cx="129" cy="133" r="30" fill="rgba(180,60,46,0.12)" stroke="#B43C2E" stroke-width="1.5" stroke-dasharray="4,3" />

  <!-- 3 front active circles -->
  <circle cx="113" cy="102" r="6" fill="#C4633E" stroke="#8C3D20" stroke-width="1" />
  <circle cx="129" cy="100" r="6" fill="#C4633E" stroke="#8C3D20" stroke-width="1" />
  <circle cx="145" cy="102" r="6" fill="#C4633E" stroke="#8C3D20" stroke-width="1" />

  <!-- 7 blocked rear circles -->
  <circle cx="115" cy="123" r="5.8" fill="#C5C0B4" stroke="#8C877A" stroke-width="1" />
  <circle cx="129" cy="125" r="5.8" fill="#C5C0B4" stroke="#8C877A" stroke-width="1" />
  <circle cx="143" cy="123" r="5.8" fill="#C5C0B4" stroke="#8C877A" stroke-width="1" />
  <circle cx="120" cy="143" r="5.8" fill="#C5C0B4" stroke="#8C877A" stroke-width="1" />
  <circle cx="137" cy="143" r="5.8" fill="#C5C0B4" stroke="#8C877A" stroke-width="1" />
  <circle cx="122" cy="161" r="5.8" fill="#C5C0B4" stroke="#8C877A" stroke-width="1" />
  <circle cx="138" cy="161" r="5.8" fill="#C5C0B4" stroke="#8C877A" stroke-width="1" />

  <!-- Side callouts -->
  <text x="54" y="99" text-anchor="middle" fill="#8C3D20" font-size="9.5" font-weight="600">Only 3 in</text>
  <text x="54" y="111" text-anchor="middle" fill="#8C3D20" font-size="9.5" font-weight="600">range</text>
  <line x1="160" y1="133" x2="171" y2="133" stroke="#B43C2E" stroke-width="1.2" />
  <text x="175" y="129" fill="#96352E" font-size="9.5" font-weight="700">2-tile clump</text>
  <text x="175" y="141" fill="#96352E" font-size="9.5">eats Tank /</text>
  <text x="175" y="153" fill="#96352E" font-size="9.5">Storm splash</text>

  <!-- Bottom notes -->
  <text x="129" y="196" text-anchor="middle" fill="#5E5D59" font-size="9.8">Rear ranks blocked behind front row</text>
  <rect x="24" y="216" width="210" height="28" rx="6" fill="#F8E7E4" stroke="#E5BFB8" stroke-width="1" />
  <text x="129" y="234" text-anchor="middle" fill="#96352E" font-size="10.2" font-weight="700">Low DPS · High splash damage</text>

  <!-- Right sub-panel: Concave Arc & Melee Screen -->
  <rect x="268" y="6" width="246" height="256" rx="10" fill="#F4FAF6" stroke="#C6DEC9" stroke-width="1.2" />
  <text x="391" y="25" text-anchor="middle" fill="#235B3D" font-size="11.5" font-weight="700">Concave Arc &amp; Melee Screen</text>
  <text x="391" y="42" text-anchor="middle" fill="#4A6B82" font-size="9.5" font-weight="600">Enemy front</text>
  <rect x="358" y="48" width="18" height="13" rx="3" fill="#4A6B82" />
  <rect x="382" y="48" width="18" height="13" rx="3" fill="#4A6B82" />
  <rect x="406" y="48" width="18" height="13" rx="3" fill="#4A6B82" />

  <!-- Weapon range arc -->
  <path d="M 294 94 A 103 103 0 0 0 488 94" fill="none" stroke="#96BFA3" stroke-width="1.4" stroke-dasharray="4,3" />

  <!-- All 10 converging lines -->
  <line x1="299" y1="98" x2="364" y2="62" stroke="#2E6F4E" stroke-width="1.25" opacity="0.72" />
  <line x1="323" y1="133" x2="368" y2="63" stroke="#2E6F4E" stroke-width="1.25" opacity="0.72" />
  <line x1="363" y1="153" x2="386" y2="63" stroke="#2E6F4E" stroke-width="1.25" opacity="0.72" />
  <line x1="419" y1="153" x2="396" y2="63" stroke="#2E6F4E" stroke-width="1.25" opacity="0.72" />
  <line x1="459" y1="133" x2="414" y2="63" stroke="#2E6F4E" stroke-width="1.25" opacity="0.72" />
  <line x1="483" y1="98" x2="418" y2="62" stroke="#2E6F4E" stroke-width="1.25" opacity="0.72" />
  <line x1="344" y1="101" x2="367" y2="63" stroke="#C4633E" stroke-width="1.35" opacity="0.82" />
  <line x1="374" y1="118" x2="388" y2="63" stroke="#C4633E" stroke-width="1.35" opacity="0.82" />
  <line x1="408" y1="118" x2="394" y2="63" stroke="#C4633E" stroke-width="1.35" opacity="0.82" />
  <line x1="438" y1="101" x2="415" y2="63" stroke="#C4633E" stroke-width="1.35" opacity="0.82" />

  <!-- 4 inner melee / heavy squares -->
  <rect x="338" y="95" width="12" height="12" rx="2.5" fill="#D97736" stroke="#8C4315" stroke-width="1" />
  <rect x="368" y="112" width="12" height="12" rx="2.5" fill="#D97736" stroke="#8C4315" stroke-width="1" />
  <rect x="402" y="112" width="12" height="12" rx="2.5" fill="#D97736" stroke="#8C4315" stroke-width="1" />
  <rect x="432" y="95" width="12" height="12" rx="2.5" fill="#D97736" stroke="#8C4315" stroke-width="1" />

  <!-- 6 outer ranged circles spaced >2 tiles apart -->
  <circle cx="299" cy="98" r="6" fill="#2E6F4E" stroke="#1E4D35" stroke-width="1" />
  <circle cx="323" cy="133" r="6" fill="#2E6F4E" stroke="#1E4D35" stroke-width="1" />
  <circle cx="363" cy="153" r="6" fill="#2E6F4E" stroke="#1E4D35" stroke-width="1" />
  <circle cx="419" cy="153" r="6" fill="#2E6F4E" stroke="#1E4D35" stroke-width="1" />
  <circle cx="459" cy="133" r="6" fill="#2E6F4E" stroke="#1E4D35" stroke-width="1" />
  <circle cx="483" cy="98" r="6" fill="#2E6F4E" stroke="#1E4D35" stroke-width="1" />

  <!-- Compact legend + summary -->
  <rect x="286" y="186" width="10" height="10" rx="2" fill="#D97736" stroke="#8C4315" stroke-width="1" />
  <text x="301" y="195" fill="#464542" font-size="9.5">Melee screen</text>
  <circle cx="390" cy="191" r="5" fill="#2E6F4E" stroke="#1E4D35" stroke-width="1" />
  <text x="400" y="195" fill="#464542" font-size="9.5">Ranged (&gt;2t apart)</text>

  <rect x="284" y="216" width="214" height="28" rx="6" fill="#E4F3E9" stroke="#B4D7BF" stroke-width="1" />
  <text x="391" y="234" text-anchor="middle" fill="#235B3D" font-size="10.2" font-weight="700">Every unit fires · Melee absorbs hits</text>
</svg>
"""

    map_rotation_svg = """
<svg viewBox="0 0 500 260" class="diagram-svg" role="img" aria-label="Top-down StarCraft II map diagram showing base rotation away from a sieged choke, synchronized multi-prong drop, and staging versus solo trickle">
  <defs>
    <marker id="map-arr-terra" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6.5" markerHeight="6.5" orient="auto">
      <path d="M 0 1.5 L 8.5 5 L 0 8.5 z" fill="#C4633E" />
    </marker>
    <marker id="map-arr-slate" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6.5" markerHeight="6.5" orient="auto">
      <path d="M 0 1.5 L 8.5 5 L 0 8.5 z" fill="#4A6B82" />
    </marker>
    <marker id="map-arr-green" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6" markerHeight="6" orient="auto">
      <path d="M 0 1.5 L 8.5 5 L 0 8.5 z" fill="#2E6F4E" />
    </marker>
  </defs>

  <!-- Stylized map terrain -->
  <rect x="6" y="6" width="488" height="248" rx="10" fill="#F6F2E9" stroke="#D8D2C4" stroke-width="1.2" />
  <!-- Subtle high-ground plateaus -->
  <path d="M 16 176 L 96 176 L 106 186 L 106 242 L 16 242 Z" fill="#ECE6D8" stroke="#DFD8C8" stroke-width="1" />
  <path d="M 396 16 L 484 16 L 484 86 L 396 86 L 388 76 L 388 24 Z" fill="#E8EDF1" stroke="#CFD9E1" stroke-width="1" />

  <!-- Mothman bases (bottom-left) -->
  <rect x="24" y="188" width="66" height="42" rx="6" fill="#FDF4F0" stroke="#C4633E" stroke-width="1.4" />
  <text x="57" y="207" text-anchor="middle" fill="#8C3D20" font-size="10.2" font-weight="700">Our Main</text>
  <text x="57" y="220" text-anchor="middle" fill="#7D6257" font-size="8.8">Production</text>

  <rect x="102" y="196" width="56" height="34" rx="6" fill="#FDF4F0" stroke="#C4633E" stroke-width="1.3" />
  <text x="130" y="217" text-anchor="middle" fill="#8C3D20" font-size="9.8" font-weight="600">Our Nat</text>

  <!-- Enemy bases (top-right) -->
  <rect x="404" y="26" width="72" height="44" rx="6" fill="#EEF3F7" stroke="#4A6B82" stroke-width="1.4" />
  <text x="440" y="46" text-anchor="middle" fill="#2E4C61" font-size="10.2" font-weight="700">Enemy Main</text>
  <text x="440" y="59" text-anchor="middle" fill="#5A7282" font-size="8.8">Mineral line</text>

  <rect x="304" y="48" width="76" height="40" rx="6" fill="#EEF3F7" stroke="#4A6B82" stroke-width="1.4" />
  <text x="342" y="67" text-anchor="middle" fill="#2E4C61" font-size="10" font-weight="700">Enemy Nat</text>
  <text x="342" y="80" text-anchor="middle" fill="#96352E" font-size="8.8" font-weight="600">Sieged choke</text>
  <!-- Red siege line across natural choke -->
  <line x1="308" y1="95" x2="366" y2="95" stroke="#B43C2E" stroke-width="2.6" stroke-dasharray="5,3" />

  <rect x="382" y="138" width="92" height="44" rx="6" fill="#FDF8EC" stroke="#B57C2A" stroke-width="1.5" stroke-dasharray="4,2" />
  <text x="428" y="158" text-anchor="middle" fill="#8A5B17" font-size="10.2" font-weight="700">Exposed 3rd</text>
  <text x="428" y="171" text-anchor="middle" fill="#8A5B17" font-size="8.8">Open mineral line</text>

  <!-- 3. Staging Point (Grouped) vs Solo Trickle -->
  <circle cx="196" cy="154" r="18" fill="rgba(46,111,78,0.12)" stroke="#2E6F4E" stroke-width="1.5" stroke-dasharray="3,2" />
  <circle cx="190" cy="150" r="3.5" fill="#2E6F4E" />
  <circle cx="201" cy="148" r="3.5" fill="#2E6F4E" />
  <circle cx="196" cy="160" r="3.5" fill="#2E6F4E" />
  <path d="M 142 195 Q 162 174 176 164" fill="none" stroke="#2E6F4E" stroke-width="1.6" marker-end="url(#map-arr-green)" />
  <text x="196" y="186" text-anchor="middle" fill="#235B3D" font-size="9.8" font-weight="700">3. Staging Point</text>
  <text x="196" y="198" text-anchor="middle" fill="#235B3D" font-size="9">✓ Units group first</text>

  <!-- Solo trickle contrast -->
  <path d="M 162 214 L 260 214" fill="none" stroke="#C58B84" stroke-width="1.5" stroke-dasharray="3,3" />
  <circle cx="242" cy="214" r="3.5" fill="#B43C2E" opacity="0.65" />
  <circle cx="264" cy="214" r="3.5" fill="#B43C2E" opacity="0.65" />
  <text x="275" y="218" fill="#96352E" font-size="9.8" font-weight="700">✗ Solo trickle</text>
  <text x="275" y="230" fill="#7D5450" font-size="8.8">Reinforcements die alone</text>

  <!-- 2. Synchronized Drop / Multi-Prong along top edge -->
  <path d="M 52 184 C 46 66, 74 22, 206 22 L 398 32" fill="none" stroke="#4A6B82" stroke-width="2.1" stroke-dasharray="6,4" marker-end="url(#map-arr-slate)" />
  <polygon points="186,16 194,22 186,28 178,22" fill="#4A6B82" />
  <rect x="92" y="34" width="182" height="32" rx="6" fill="#FFFFFF" fill-opacity="0.9" stroke="#CFD9E1" stroke-width="1" />
  <text x="183" y="48" text-anchor="middle" fill="#2E4C61" font-size="9.8" font-weight="700">2. Sync Drop / Multi-Prong</text>
  <text x="183" y="60" text-anchor="middle" fill="#5A7282" font-size="8.8">Hits Main while army hits 3rd</text>

  <!-- 1. Base-to-Base Rotation away from sieged choke -->
  <path d="M 214 148 Q 254 114 294 102 Q 320 99 332 126 Q 344 152 376 158" fill="none" stroke="#C4633E" stroke-width="2.4" marker-end="url(#map-arr-terra)" />
  <rect x="220" y="130" width="128" height="32" rx="6" fill="#FFFFFF" fill-opacity="0.92" stroke="#E4C4B6" stroke-width="1" />
  <text x="284" y="144" text-anchor="middle" fill="#A34E2E" font-size="9.8" font-weight="700">1. Base Rotation</text>
  <text x="284" y="156" text-anchor="middle" fill="#5E5D59" font-size="8.8">Abort choke → hit 3rd</text>
</svg>
"""

    # Resolve editorial battle-still posters and trade ratios dynamically from staged Release #29 clips
    _arena_res_map = (rich.get("arena3") or {}).get("scenario_results") or {}
    _pmap = staged_poster_map or {}

    def _resolve_editorial_poster(sid: str, fallback: str) -> str:
        cands = [v for v in _pmap.values() if isinstance(v, str) and f"_arena_{sid}.jpg" in v]
        if cands:
            cands.sort(
                key=lambda u: int(re.search(r"l(\d+)_arena_", u).group(1))
                if re.search(r"l(\d+)_arena_", u)
                else 0,
                reverse=True,
            )
            return cands[0]
        return fallback

    def _resolve_editorial_trade(sid: str, fallback: float) -> str:
        tr_v = (_arena_res_map.get(sid) or {}).get("trade_ratio")
        try:
            val = float(tr_v) if tr_v is not None and float(tr_v) > 0 else fallback
        except (TypeError, ValueError):
            val = fallback
        return f"{val:.2f}"

    b11_poster = _resolve_editorial_poster(
        "sc2-blk-b11-pvp-waterfall-blink-front-rank-arc",
        "./media/l59_arena_sc2-blk-b11-pvp-waterfall-blink-front-rank-arc.jpg",
    )
    f01_poster = _resolve_editorial_poster(
        "sc2-flk-f01-pvt-chargelot-archon-2prong-flank-tanks",
        "./media/l59_arena_sc2-flk-f01-pvt-chargelot-archon-2prong-flank-tanks.jpg",
    )
    b11_tr = _resolve_editorial_trade("sc2-blk-b11-pvp-waterfall-blink-front-rank-arc", 2.75)
    p08_tr = _resolve_editorial_trade("sc2-ab-p08-warp-prism-phasing-mode-deploy", 3.18)
    f01_tr = _resolve_editorial_trade("sc2-flk-f01-pvt-chargelot-archon-2prong-flank-tanks", 4.10)

    how_we_fight_section = f"""
  <div class="eval-subsection" id="how-we-fight">
    <h3>How Armies Form Up, Flank, and Rotate</h3>
    <p class="prose-tight">
      Winning fights in StarCraft II depends as much on unit shape and attack angles as on army size.
      Below are the two positioning patterns we measure against Grandmaster replays, shown as tactical diagrams alongside real in-game captures.
    </p>

    <div class="visual-explainer-card">
      <div class="ve-header">
        <h4>Concave Arcs &amp; Front-to-Back Layering</h4>
        <div class="still-tabs" role="tablist" aria-label="Select battle screenshot">
          <button type="button" class="still-tab is-active" data-still-group="concave" data-still-key="arc">Concave Firing Arc</button>
          <button type="button" class="still-tab" data-still-group="concave" data-still-key="prism">Melee Screen &amp; Prism</button>
        </div>
      </div>
      <div class="ve-grid">
        <div class="ve-col">
          <div class="ve-svg-wrap">{concave_diagram_svg}</div>
          <p class="ve-cap">{html.escape(concave_svg_cap)}</p>
        </div>
        <div class="ve-col">
          <div class="still-panel" data-still-panel="concave:arc">
            <div class="still-annotated">
              <img class="clip-img" src="{html.escape(b11_poster, quote=True)}"
                   alt="Ten red Mothman Stalkers fanned into a concave arc firing simultaneously into a clumped blue Stalker ball"
                   data-lightbox-src="{html.escape(b11_poster, quote=True)}"
                   data-lightbox-alt="Concave firing arc: ten red Mothman Stalkers in range vs. clumped blue ball ({b11_tr}x trade)" />
              <span class="still-callout" style="top:13%;left:3%;">Wide firing arc (all 10 in range)</span>
              <span class="still-callout still-callout-muted" style="bottom:8%;right:3%;">Clumped ball (rear units blocked)</span>
            </div>
            <p class="ve-cap">Real 3D capture ({b11_tr}× trade): ten red Mothman Stalkers curve into a wide arc on the left so every unit shoots at once, while rear blue Stalkers stall behind their front rank.</p>
          </div>
          <div class="still-panel" data-still-panel="concave:prism" style="display:none;">
            <div class="still-annotated">
              <img class="clip-img" src="./media/diagram_prism_layering.jpg"
                   alt="Phased Warp Prism with armored Immortals screening in front of ranged Stalkers against Roaches"
                   data-lightbox-src="./media/diagram_prism_layering.jpg"
                   data-lightbox-alt="Front-to-back layering: Immortals screen for Stalkers under a phased Warp Prism ({p08_tr}x trade)" />
              <span class="still-callout" style="top:13%;left:4%;">Phased Warp Prism + Immortal screen</span>
              <span class="still-callout still-callout-good" style="bottom:10%;right:4%;">Ranged behind heavy · {p08_tr}× trade</span>
            </div>
            <p class="ve-cap">Real 3D capture ({p08_tr}× trade): heavy Immortals absorb Roach fire up front while Stalkers shoot safely behind them and a phased Warp Prism reinforces on site.</p>
          </div>
        </div>
      </div>
      {pcp_table_drawer}
    </div>

    <div class="visual-explainer-card">
      <div class="ve-header">
        <h4>Multi-Prong Attacks, Flanking &amp; Base Rotation</h4>
      </div>
      <div class="ve-grid">
        <div class="ve-col">
          <div class="ve-svg-wrap">{map_rotation_svg}</div>
          <p class="ve-cap">{html.escape(rot_svg_cap)}</p>
        </div>
        <div class="ve-col">
          <div class="still-annotated">
            <img class="clip-img" src="{html.escape(f01_poster, quote=True)}"
                 alt="Chargelots and Archons flanking a sieged Terran Tank and Marine line from South-West and North-East simultaneously"
                 data-lightbox-src="{html.escape(f01_poster, quote=True)}"
                 data-lightbox-alt="Two-prong flank surround onto sieged Terran Tanks and Marines ({f01_tr}x trade)" />
            <span class="still-callout still-callout-muted" style="top:13%;left:3%;">Sieged Tank line pinched</span>
            <span class="still-callout" style="bottom:8%;left:18%;">Flank A (SW)</span>
            <span class="still-callout still-callout-good" style="top:13%;right:3%;">Flank B (NE) · {f01_tr}×</span>
          </div>
          <p class="ve-cap">Real 3D capture ({f01_tr}× trade): Chargelots and Archons collapse from South-West and North-East at the same moment so Tank splash cannot cover both angles.</p>
        </div>
      </div>
      {pag_table_drawer}
    </div>
  </div>
"""

    # Build 2.4 Performance Curves & Timings vs. Opponents & Pros (All 8 Interactive Charts)
    pro_curves = rich.get("pro_curves") or {}
    pro_curves_section = ""
    pro_curves_json = "null"
    if pro_curves.get("curves"):
        pro_curves_json = json.dumps(pro_curves, ensure_ascii=False).replace("</", "<\\/")
        cv_coh = pro_curves.get("cohorts") or {}
        cv_m_g = int((cv_coh.get("mothman") or {}).get("games", 0) or 0)
        cv_o_g = int((cv_coh.get("opponents") or {}).get("games", 0) or 0)
        cv_p_g = int((cv_coh.get("pros") or {}).get("games", 0) or 0)
        cv_p_ge = int((cv_coh.get("pros") or {}).get("ge_games", cv_p_g) or cv_p_g)
        cv_s_all = (pro_curves.get("summary") or {}).get("all") or {}
        apm_m = (cv_s_all.get("apm") or {}).get("mothman", {}).get("med")
        apm_o = (cv_s_all.get("apm") or {}).get("opponents", {}).get("med")
        apm_p = (cv_s_all.get("apm") or {}).get("pros", {}).get("med")
        epm_m = (cv_s_all.get("epm") or {}).get("mothman", {}).get("med")
        epm_p = (cv_s_all.get("epm") or {}).get("pros", {}).get("med")
        spm_m = (cv_s_all.get("spm") or {}).get("mothman", {}).get("med")
        spm_p = (cv_s_all.get("spm") or {}).get("pros", {}).get("med")
        apm_note = (
            f" Unthrottled local opponent bots emit {apm_o:,.0f} median APM vs. {apm_m:.0f} for Mothman and {apm_p:.0f} for Pros, "
            f"so APM and EPM default to a log scale with a one-click Linear toggle focused on Mothman vs. Pros."
            if (apm_m is not None and apm_o is not None and apm_p is not None)
            else ""
        )
        run_id_low = str(pro_curves.get("run_id") or "").lower()
        live_ship_n = int(cb.get("live_ship_num") or cb.get("ship_num") or 0)
        live_loop_n = int(cb.get("live_loop_num") or cb.get("loop_num") or 0)
        if live_ship_n >= 29 or "iter89c_" in run_id_low:
            r_mech_para = f"""
    <div class="release-highlights">
      <div class="rh-kicker">What Changed in Release #{live_ship_n} ({html.escape(build_lbl)})</div>
      <ul class="rh-list">
        <li><strong>Shared per-frame perception &amp; faster wire governor:</strong> Added a single-pass battlefield perception layer (0.119 ms per frame at 200 supply across macro, planning, and micro), moved the command governor to O(K log K) ordering, and resolved live Zerg Dropperlord wire rejects so all 84 benchmark games finished with zero crashes, wire rejects, or self-cancels.</li>
        <li><strong>Gas-surplus escrow pullback &amp; siege-breaker parity:</strong> Rebalanced gas workers automatically whenever minerals run dry under gas surplus (cutting overall gas-rich mineral starvation 76%, from 25.0% to 6.0%, and holding Zerg external play to 0.0%) while matching air-vs-ground siege forces before pushing.</li>
        <li><strong>Core-14, head-to-head &amp; tactical drill gains:</strong> Core-14 climbed to 52.4% wins (1.12× trade), head-to-head beat Release #28 4–2–0 (1.38× trade), and real-SC2 tactical drills rose to 61.0% across 295 scripted scenarios, with Terran adding three external wins and zero own-base retreats.</li>
      </ul>
      <details style="margin-top:0.65rem;">
        <summary>Release #{live_ship_n} benchmark, tactical drills &amp; trade-off audit</summary>
        <ul class="compact-list" style="margin-top:0.5rem;">
          <li><strong>Full 84-match benchmark &amp; cohort gains:</strong> Finished 32–47–5 overall (38.1% wins, 0.80× aggregate trade up from 0.70×, 2.33% supply-blocked, 19.96 ms average step time, zero crashes, wire rejects, or self-cancels), lifted Core-14 to 22–20–0 (52.4% wins, +4 wins vs. Release #28, 1.12× trade), beat Release #28 4–2–0 head-to-head (66.7% wins, 1.38× trade, 1.85% supply-blocked), and lifted Terran external play to 10–14–2 (38.5% wins, 0.92× trade up from 0.58×, 1.81% supply-blocked, zero own-base retreats).</li>
          <li><strong>Real-SC2 tactical drills &amp; enemy belief accuracy:</strong> Across 410 live engine drills, core tactical passes rose to 180 of 295 (61.0%, up 8 wins and 2.7 percentage points from Release #28's 172 of 295), led by spellcasters (+19.0 percentage points), Stasis Ward (+12.5), Yamato jump (+10.0), transport and Nydus drops (+9.5), high-ground ramps (+9.1), and Stalker Blink (+7.1), alongside 47 of 115 self-play drills (40.9%). Seven-dimension enemy belief tracking ran across all 84 matches (673 checkpoints) at 0.86 upgrade F1 (88.6% precision, 83.6% recall), 7.4 worker error, 0.73 base error, 1.23 gas error, and 430 army-value error.</li>
          <li><strong>Version C live recovery, continuous eval &amp; standalone smoke:</strong> Deployed all four Version C early-pressure bots alongside the eight macro bots in our 12-bot AI Arena update (restoring Protoss proxy 4-Gate, cheese cancel cooldowns, unified cloak detection, and Cannon Rush aborts), upgraded our continuous background evaluation daemon with zero-rerun benchmark export and hierarchical layering checks, and cleared all five compiled standalone binaries (Mothman-Z, Mothman-T, Mothman-P, Mothman-X, and Mothman-XC) in 49.95 s at 14.56 ms average step time with zero errors.</li>
          <li><strong>Honest remaining gaps for Loop 90:</strong> External play finished 28–45–5 across all 78 contested games (35.9% wins, 0.73× aggregate trade, only 3 gas-rich mineral-starved games), with the 12 held-out bots at 6–25–5 (0.48× trade), Zerg at 10–14–2 (38.5% wins, 0.66× trade, 0% gas-starved), and Protoss at 8–17–1 (30.8% wins, 0.63× trade, 3.8% gas-starved); late-game Protoss Tempest walls and CryptBotRevival remain top Loop 90 priorities alongside trimming macro-brain and runtime complexity.</li>
        </ul>
      </details>
    </div>"""
        elif live_ship_n >= 28 or "iter88e_" in run_id_low:
            r_mech_para = f"""
    <div class="release-highlights">
      <div class="rh-kicker">What Changed in Release #{live_ship_n} ({html.escape(build_lbl)})</div>
      <ul class="rh-list">
        <li><strong>Declarative Pro-backed macro plan &amp; slack escrow engine:</strong> Replaced 23 escrow overrides, 9 duplicate gas valves, and 470 lines of brittle macro logic with a compiled Grandmaster curve plan connected to all seven enemy-belief dimensions and a time-horizon slack escrow engine.</li>
        <li><strong>Zero-hardcoded-APM governor &amp; unified tactical operations:</strong> Deleted all hardcoded APM percentage ceilings in favor of continuous priority-driven allocation under a single 500-APM cap plus per-unit repair deduplication, which cut urgent macro command drops 93.7% while unifying army posture and home-perimeter defense.</li>
        <li><strong>Head-to-head surge, Protoss &amp; enemy-belief highs:</strong> Beat Release #27 4–2–0 head-to-head (1.10× trade, 1.47% supply-blocked), lifted Protoss to a 9–15–2 external high with just 4 gas-starved games, and pushed enemy upgrade belief F1 to 0.88 (387 army-value error) with zero real crashes, wire rejects, or self-cancels.</li>
      </ul>
      <details style="margin-top:0.65rem;">
        <summary>Release #{live_ship_n} benchmark, architecture &amp; trade-off audit</summary>
        <ul class="compact-list" style="margin-top:0.5rem;">
          <li><strong>Full 84-match benchmark &amp; cohort gains:</strong> Finished 31–45–8 overall (36.9% wins, 0.70× trade, 2.20% supply-blocked, 18.63 ms average step time, zero real crashes, wire rejects, or self-cancels), beat Release #27 4–2–0 head-to-head (66.7% wins, 1.10× trade, 1.47% supply-blocked), held Core-14 at 18–21–3 (42.9% wins, 0.84× trade), and lifted Protoss to a 9–15–2 external record (34.6% wins, 0.59× trade, 1.73% supply-blocked, only 4 gas-rich mineral-starved games).</li>
          <li><strong>Honest external trade-offs to address next:</strong> External play finished 27–43–8 (34.6% wins, 0.65× trade; 77 contested games in the Pro comparison charts below after one 0:00 opponent timeout against Mulebot), with the 12 held-out bots at 9–22–5 (25.0% wins), Zerg at 11–12–3 (42.3% wins, 0.79× trade, down from 14–10–2 in Release #27), and Terran at 7–16–3 (26.9% wins, 0.58× trade after peaking at 13–13–0 and 1.02× in an earlier Loop 88 run) amid seven wall-clock ties and four host-load step timeouts.</li>
          <li><strong>Record 7-dimension enemy belief accuracy (83 logged matches, 653 checkpoints):</strong> Upgrade precision/recall/F1 reached 89.2%/86.1%/87.6% (Terran 90%, Zerg 87%, Protoss 86%), army-value error fell to a record 387, worker error held at 7.3, base error at 0.64, and gas error at 1.15. Early main-gas scouting recall at 2:00 and 3:00 reached 63.0%/63.0% for Protoss, 36.0%/50.0% for Terran, and 4.3%/70.8% for Zerg.</li>
          <li><strong>Clean-architecture audit, continuous eval &amp; standalone smoke:</strong> Added a permanent pre-release generality and layering audit enforcing zero opponent-specific hacks, zero hardcoded APM tiers, and all seven enemy-belief dimensions wired into live control loops, alongside a continuous background evaluation daemon and sharded tactics-drill streaming. All five compiled standalone binaries (Mothman-Z, Mothman-T, Mothman-P, Mothman-X, and Mothman-XC) passed standalone smoke cleanly in 42.77 s at 12.2 ms average step time with zero crashes or wire rejects.</li>
        </ul>
      </details>
    </div>"""
        elif live_ship_n >= 27 or "iter87g_" in run_id_low:
            r_mech_para = f"""
    <div class="release-highlights">
      <div class="rh-kicker">What Changed in Release #{live_ship_n} ({html.escape(build_lbl)})</div>
      <ul class="rh-list">
        <li><strong>7-dimension fog-of-war enemy belief tracking:</strong> Calibrated live estimation of enemy bases, gas geysers, workers, income, army value, production buildings, and upgrades across all 84 matches (upgrade F1 rose from 0.51 to 0.86 at 89.3% precision and 83.5% recall; worker error dropped to 7.0 workers, base error to 0.60, and gas error to 1.08), paired with early gas-sweep scouting for Terran SCVs and Zerg Overlords.</li>
        <li><strong>Tiered APM-500 fairness governor &amp; uninterrupted worker training:</strong> Enforced strict rolling ceilings under 500 APM (reserving full headroom for urgent spells and core macro while capping routine micro at 78%) so urgent macro drops fell 66% across external games (84% for Zerg) and burst-bucket drops fell 94%; decoupled idle Nexus and Command Center worker slots from combat savings, removed a non-cloak ZvT Overseer deadlock, and cut external gas-rich mineral starvation to 9 of 78 games.</li>
        <li><strong>All-time external highs, Pro-tuned Version C &amp; walling showcase:</strong> Set external records at 31–42–5 (39.7% wins), 13–21–2 against the 12 held-out bots (36.1% wins), and 14–10–2 for Zerg (53.8% wins, 1.01× trade) at exact 50.0% North/South spawn balance; added 18 follow-up transitions and a pathing-aware Protoss Cannon Rush wall solver across Version C; and published three tile-grid wall blueprints plus six winning wall and wall-punish clips below.</li>
      </ul>
      <details style="margin-top:0.65rem;">
        <summary>Release #{live_ship_n} benchmark, enemy-belief &amp; Version C audit</summary>
        <ul class="compact-list" style="margin-top:0.5rem;">
          <li><strong>Full 84-match benchmark, external records &amp; trade-offs:</strong> Finished 32–47–5 overall (38.1% wins, 0.73× trade, 2.36% supply-blocked, 19.22 ms average step time, 42 North / 42 South spawns, zero crashes or wire rejects) and set all-time highs across the 78 external games (31–42–5, 39.7% wins, 0.74× trade, 2.30% supply-blocked; 30–42–5 across 77 contested games after one early opponent crash against Chance in PvT, which matches the 77-game Pro comparison charts below), the 12 held-out bots (13–21–2, 36.1% wins, 0.69× trade), and Zerg external play (14–10–2, 53.8% wins, 1.01× trade). Core-14 finished 18–21–3 (42.9% wins, 0.79× trade) and Protoss reached 8–16–2 (1.87% supply-blocked). Trade-offs to fix next: Terran dipped to 9–16–1 (0.79× trade, down from 10–13–3 and 1.04×) and head-to-head finished 1–5 against Release #26 (300-APM baseline), with both tracing to SCV repair command floods colliding with the fixed 390-APM routine-micro ceiling plus early macro stalls (Terran still won 3.31× in TvT).</li>
          <li><strong>7-dimension enemy belief accuracy (84 matches, 653 checkpoints):</strong> Base error 0.60, gas geyser error 1.08, worker error 7.0, mineral income error 351/min, gas income error 150/min, army value error 471, production building L1 error 1.48, and upgrade precision/recall/F1 at 89.3%/83.5%/86.3% (Zerg 87%, Protoss 86%, Terran 85%). Early main-gas scouting recall at 2:00 and 3:00 reached 55.6%/63.0% for Protoss, 30.8%/44.4% for Terran, and 17.4%/79.2% for Zerg.</li>
          <li><strong>Version C early-pressure playbooks (18 openings &amp; follow-ups):</strong> Across 78-match early-pressure tests, Mothman-TC hit a high of 10–9–7 (0.83× trade), Mothman-ZC reached 8–11–7 (0.35% supply-blocked), and Protoss Cannon Rush moved to a ground-pathing 3-Pylon wall solver with zero deadlocks and clean Gateway follow-ups (lifting Cannon Rush test trade from 0.72× to 1.16×).</li>
          <li><strong>Standalone 5-bot package smoke:</strong> All five compiled standalone binaries (Mothman-Z, Mothman-T, Mothman-P, Mothman-X, and Mothman-XC) booted and stepped cleanly in 29.42 s at 7.14 ms average step time with zero crashes, zero wire rejects, full enemy belief logging across all five games, and Random Version C cheese active from frame 0.</li>
          <li><strong>Next up (Loop 88 preview):</strong> Next work informed by Grandmaster replay comparisons replaces fixed APM percentage tiers with single-cap priority-driven allocation and SCV repair deduplication, moves hardcoded macro rules into a declarative Pro-backed goal and escrow engine driven by live income and all seven calibrated enemy-belief dimensions, unifies army regroup and push control with in-combat concave and defensive pre-arc formations, and separates multi-prong harass from main-army retreats.</li>
        </ul>
      </details>
    </div>"""
        elif live_ship_n >= 26 or "iter86e_" in run_id_low:
            r_mech_para = f"""
    <div class="release-highlights">
      <div class="rh-kicker">What Changed in Release #{live_ship_n} ({html.escape(build_lbl)})</div>
      <ul class="rh-list">
        <li><strong>Opponent base &amp; gas tracking in fog of war:</strong> Deduplicated remembered enemy bases and gas geysers across the map and added live enemy-economy tracking (within 0.15 bases at 2:00 and 0.75 bases at 6:00 across all 84 games), and kept early Zerg scout Overlord losses to 1 of 27 (3.7%).</li>
        <li><strong>Expansion pacing &amp; gas-balance valves:</strong> Balanced 4th-to-6th base scaling with automatic gas-worker pullbacks when minerals lag gas, and cut external gas-rich mineral-starved matches by 68% (22 to 7) while halving both zero-kill collapses (6 to 3) and economic efficiency collapses (8 to 4).</li>
        <li><strong>Outer-base targeting, choke breakers &amp; rear detector escorts:</strong> Shifted armies toward softest outer bases instead of grinding into entrenched chokes, added rear mobile detector escorts, and lifted overall trade to 0.89× (34–43–7, with Zerg at 50.0% external wins and Terran at 1.04× external trade).</li>
      </ul>
      <details style="margin-top:0.65rem;">
        <summary>Release #{live_ship_n} benchmark, walling &amp; economy audit</summary>
        <ul class="compact-list" style="margin-top:0.5rem;">
          <li><strong>Full 84-match benchmark &amp; head-to-head:</strong> Finished 34–43–7 overall (40.5% wins, 0.89× trade up from 0.78×, 2.6% supply-blocked, 18.64 ms average step time, zero crashes or wire rejects), 30–41–7 external (38.5% wins, 0.83× trade), 19–20–3 (0.98×) against the 14 Core bots, 11–21–4 (30.6% wins and 0.68× trade, up from 16.7% and 0.55×) against the 12 held-out bots, and 4–2 (66.7% wins, 1.49× trade) head-to-head against Release #25.</li>
          <li><strong>External race &amp; timing gains (78 games):</strong> Zerg climbed to 13–11–2 (50.0% wins, 0.84× trade up from 0.52×) and cut Roach Speed timing to 5:57 (down from 6:41); Terran climbed to 10–13–3 at 1.04× trade (up from 0.90×) and pulled its third Command Center 41 s earlier to 7:03; Protoss cut external gas-rich mineral starvation from 11 games to 4 and pulled its third Nexus to 6:14 (down from 8:05), though PvT Siege Tank and Banshee defense remains our top Loop 87 priority.</li>
          <li><strong>Live walling &amp; fault reductions:</strong> Held Protoss live walling at 82.8% (24 of 29, zero self-traps) and Terran at 96.4% (27 of 28); eliminated early-rush idle-bank faults (3 to 0) and anti-air starvation (1 to 0), and cut overall escrow lockouts in half across all 84 games (12 to 6).</li>
          <li><strong>Standalone 5-bot package smoke:</strong> Finished 3–0–2 unbeaten across Mothman-Z, Mothman-T, Mothman-P, Mothman-X, and Mothman-XC against Creepy_strategies at 10.05 ms average step time with zero crashes, zero wire rejects, and 100% live enemy base and gas telemetry across all five compiled binaries.</li>
        </ul>
      </details>
    </div>"""
        elif live_ship_n >= 25 or "iter85c_" in run_id_low:
            r_mech_para = f"""
    <div class="release-highlights">
      <div class="rh-kicker">What Changed in Release #{live_ship_n} ({html.escape(build_lbl)})</div>
      <ul class="rh-list">
        <li><strong>Wide-choke walling &amp; zero Barracks lifts:</strong> Protoss live walling jumped from 55.2% to 82.8% (24 of 29 games, with PvZ up from 30.0% to 77.8% and zero self-traps), while Terran reached 100.0% sealed by 4:30 with zero Barracks add-on auto-lifts.</li>
        <li><strong>Proxy detection, Protoss mid-game &amp; cheese defense:</strong> Tightened early-rush and proxy detection hit 100% true-positive precision across all 13 flagged games (zero macro false alarms), Protoss jumped to 0.87× external trade (up from 0.53×, led by 5–3–1 external PvT), and Terran plus Zerg went 8–0–4 unbeaten against all 12 pro cheeses.</li>
        <li><strong>Early-pressure Version C accounts &amp; pro-realism drills:</strong> Launched four new early-pressure AI Arena bots (Mothman-PC, Mothman-TC, Mothman-ZC, Mothman-XC) with 18 pre-6:00 playbooks (6–2 opening debut), alongside real Fog-of-War micro drills with zero macro leaks across 133 checks.</li>
      </ul>
      <details style="margin-top:0.65rem;">
        <summary>Release #{live_ship_n} benchmark, walling &amp; Version C audit</summary>
        <ul class="compact-list" style="margin-top:0.5rem;">
          <li><strong>Live binary-grid walling (84 replays):</strong> Protoss sealed 82.8% (24 of 29, zero self-traps: PvT 90.0%, PvP 80.0%, PvZ 77.8%); Terran sealed 92.9% at 3:00 and 100.0% at 4:30 (26 of 26) with zero Barracks lifts (0 of 28).</li>
          <li><strong>Full 84-match benchmark &amp; head-to-head:</strong> Finished 30–45–9 overall (0.78× trade up from 0.73×, 2.4% supply-blocked down from 2.6%, 42 North / 42 South spawns, 17.01 ms average step time, zero crashes or wire rejects), 26–43–9 external (0.74× trade), 20–20–2 (0.99×) against the 14 Core bots, 0.55× trade (up from 0.37×) against the 12 held-out bots, and 4–2 (66.7% wins, 1.20× trade) head-to-head against Release #24. Across the 78 external games, Zerg cut third Hatchery timing to 4:50 (down from 5:00, with 100.0% Natural Hatchery at 0:53) and Protoss matched Grandmaster Warp Gate timing (4:03).</li>
          <li><strong>Version C playbooks &amp; full-bot micro harness:</strong> All 18 pre-6:00 playbooks executed crash-free across 78 local games (Mothman-TC finished 12–11–3 at 46.2% wins) and expanded combined Main plus Version C coverage to 19 of 26 opponents; the upgraded Fog-of-War drill harness cleared 55–54–6 (1.11× trade) on the core pass, 9–0 on creep Transfusion checks, and 12–2–1 (1.76×, 97.0% active firing share) across 15 full-bot self-play matchups.</li>
          <li><strong>Standalone 5-bot package smoke:</strong> Swept 5–0 across Mothman-P, Mothman-T, Mothman-Z, Mothman-X, and Mothman-XC at 9.77× average trade, 3.3% supply-blocked time, and 18.07 ms average step time.</li>
        </ul>
      </details>
    </div>"""
        elif live_ship_n >= 24 or "iter82b_" in run_id_low:
            r_mech_para = f"""
    <div class="release-highlights">
      <div class="rh-kicker">What Changed in Release #{live_ship_n} ({html.escape(build_lbl)})</div>
      <ul class="rh-list">
        <li><strong>Main-ramp and choke walling:</strong> Terran sealed all 28 live games at 3:00 (up from 72.8%) and cut Barracks add-on auto-lifts from 29.0% to 3.6%. Protoss jumped 16× in live ramp and choke walling (3.4% to 55.2%) with zero self-traps.</li>
        <li><strong>Emergency doorway cancels, blocked expansions &amp; Adept Shade micro:</strong> Protoss now places and auto-cancels emergency Shield Battery or Pylon blocks against Shades and Speedlings (25-mineral net cost). Lone natural-pad blocks pull workers or pivot cleanly instead of triggering Cannon Rush panic (blocked Terran naturals sped up by 71.5 s), while Adept Shades add fake-cancels, retreat shades, and one-volley worker focus.</li>
        <li><strong>Scout-verified open-wall punishes:</strong> Requiring real high-ground vision on Terran ramps eliminated fogged false-fires and stray tech detours, so confirmed open walls now trigger capped 2- to 3-Adept harass (35 Drones killed under 4:30 across 6 PvZ games) and 14- to 16-Speedling floods before cleanly resuming macro.</li>
      </ul>
      <details style="margin-top:0.65rem;">
        <summary>Release #{live_ship_n} walling audit &amp; verification summary</summary>
        <ul class="compact-list" style="margin-top:0.5rem;">
          <li><strong>Live binary-grid walling audit (84 replays):</strong> Terran reached 100.0% (28/28) walled at 3:00 (TvZ 10/10, TvP 9/9, TvT 9/9; all 5 formerly broken spawns fixed) with in-base second Barracks acceleration for on-time Tech Lab; Protoss reached 55.2% (16/29, 0 self-traps: PvP 77.8%, PvT 60.0%, PvZ 30.0%).</li>
          <li><strong>Expansion-block, Shade &amp; punish discipline:</strong> Lone natural Pylon or Engineering Bay blocks now pull 2 to 4 workers or pivot immediately to a third-as-natural or high-ground Command Center (6 clean offensive blocks with zero supply-block blowups). Adept Shades added 5.5 s delayed fake-cancels, retreat-out safety shades, and 2- to 3-Adept one-volley worker focus; Zerg Speedling punishes killed 18 Probes against Creepy_strategies with zero false-fires against fogged macro Terrans.</li>
          <li><strong>Full 84-match local benchmark &amp; head-to-head:</strong> Finished 32–49–3 overall (0.73× trade, 2.6% supply-blocked, 14.44 ms average step time, zero crashes, zero wire rejects, zero self-cancels), 29–46–3 external (0.68× trade), 22–19–1 (52.4% wins, 1.12× trade) against the 14 Core bots, 9–7–2 (1.17×) on the 18-match canary, and 3–3 (1.19× trade) head-to-head against the Release #23 package. Across the 78 external games, Terran cut median Starport timing by 14 s (to 3:42) and Zerg cut median third Hatchery timing by 32 s (to 5:00, with 100.0% Natural Hatchery at 0:53).</li>
          <li><strong>Standalone 4-race package smoke:</strong> Swept 4–0 across Protoss, Terran, Zerg, and Random at 6.59× average trade, 2.1% supply-blocked time, and 10.08 ms average step time.</li>
        </ul>
      </details>
    </div>"""
        elif live_ship_n >= 23 or "iter81c_" in run_id_low:
            r_mech_para = f"""
    <div class="release-highlights">
      <div class="rh-kicker">What Changed in Release #{live_ship_n} ({html.escape(build_lbl)})</div>
      <ul class="rh-list">
        <li><strong>Division 8 live-replay fixes (120-match audit):</strong> Mixed Zerg ground armies and base defenses now hold ground against Swarm Host Locusts instead of retreating as a group. Terran cleared its 2-base to 3rd Command Center savings deadlock (54 seconds faster across 6 more games), and Protoss accelerated PvP natural expansions, Blink (53 seconds faster), and splash tech (5 more games).</li>
        <li><strong>Clean late-game upgrade and micro merge:</strong> Merged +2/+3 upgrade chaining, the Protoss Phoenix cap against Terran ground, Terran MULE and Scanner Sweep policy, safe Viper Consume, Hydralisk Transfuse, and Stalker forward-blink arcs onto Release #22, and stripped out mid-fight per-unit attack-position scatter that had cut batched unit-attack commands in half.</li>
        <li><strong>Deterministic local benchmark harness:</strong> Fixed longest-first map-assignment drift in the local match runner, wired explicit StarCraft II random seeds, and added frame-0 start-coordinate and per-race North/South spawn-balance tracking.</li>
      </ul>
      <details style="margin-top:0.65rem;">
        <summary>Release #{live_ship_n} engineering details &amp; verification summary</summary>
        <ul class="compact-list" style="margin-top:0.5rem;">
          <li><strong>Division 8 production &amp; defense fixes:</strong> Ordered Terran Starport and first Siege Tank ahead of Stimpack and unblocked overdue Factories; accelerated Protoss +1 Ground Weapons, 6 to 8 Gateways, 2nd Robotics Facility, and mandatory splash while removing unprovoked early natural defense false alarms.</li>
          <li><strong>Head-to-head vs. Release #22 package (6 games):</strong> Won 4–1–1 (1.38× trade, 1.6% supply-blocked), with a 3–0 Protoss sweep (2.33× to 4.19×) and 1–0–1 for Terran (5.65× vs. Zerg).</li>
          <li><strong>Full 84-match local benchmark &amp; canary:</strong> Finished 31–46–7 overall (0.69× trade, 2.4% supply-blocked, 14.94 ms average step time) with zero crashes, zero rejected wire commands, and zero self-cancels, plus 9–6–3 on the 18-match canary. Across same-race matchups, Terran gained +0.27× trade despite rolling 78.6% North spawns.</li>
          <li><strong>Standalone 4-race package smoke:</strong> Swept 4–0 across Protoss, Terran, Zerg, and Random at 4.56× average trade, 2.2% supply-blocked time, and 11.68 ms average step time.</li>
        </ul>
      </details>
    </div>"""
        elif live_ship_n >= 22:
            r_mech_para = f"""
    <div class="release-highlights">
      <div class="rh-kicker">What Changed in Release #{live_ship_n} (Build {live_loop_n})</div>
      <ul class="rh-list">
        <li><strong>Swarm Host &amp; Locust waves:</strong> Armies retreat by default against timed-life Locusts (650 mean resource loss in pro replays vs. 1,758 when standing without splash) and stand to clear quickly only with strong anti-light splash (Colossi, Psi Storm, Archons, Hellbats, Siege Tanks, Banelings, or Lurkers), plus air intercept on flying Locusts and a base-defense override.</li>
        <li><strong>Terran dead-space multi-prong Liberators &amp; minimal anti-air peel:</strong> Liberators park behind mineral patches (4.5 tiles behind the mining lane, or 7.5 tiles with Advanced Ballistics) and split across separate bases timed with main-army attacks. On defense, all three races evacuate workers out of the 5-tile Defender Zone and peel local anti-air only (12% or less of combat supply) during frontline fights.</li>
        <li><strong>Anti-Carrier binary commitment:</strong> Squads no longer split fire across Carriers and Interceptors (mixed targeting won 0% of pro fights). Each battle commits squad-wide to either lowest-health Carrier snipe (90.0% pro fight win rate) or high-rate-of-fire and anti-air-splash Interceptor burn (60.0% win rate), with area spells and Thor Explosive Payload restricted to burn mode until two or fewer Interceptors remain per Carrier.</li>
      </ul>
      <details style="margin-top:0.65rem;">
        <summary>Pro replay study data (224 games) &amp; Release #{live_ship_n} verification summary</summary>
        <ul class="compact-list" style="margin-top:0.5rem;">
          <li><strong>Pro corpus findings (224 LotV human replays):</strong> Across 41 Swarm Host waves (6 games), pros stood and cleared 22 of 26 waves with strong anti-light splash (11.4 s median Locust lifetime vs. 19.9 s expiry). Across 75 Terran games (85 mineral-line sieges), 70.6% aligned within 20 s of a frontline fight, multi-prong splits sent 2 to 3 Liberators to separate bases, and defenders peeled at most 3 to 4 local anti-air units. Across 18 Carrier battles (60 Carriers, 292 Interceptors), pure snipe won 90.0% (2.02× median trade), pure burn won 60.0% (1.28× aggregate trade), and mixed targeting won 0% (0.87×).</li>
          <li><strong>Live combat drills (12–1, 92.3% across 13 drills):</strong> Clean 6–0 sweep on all 6 new pro micro scenarios: Colossus splash clear (1.57× knockout), Stalker retreat and re-engage (0.69× knockout), Bio and Tank splash clear (2.27× knockout), Terran multi-prong Liberator mineral siege (1.68×, 12 of 16 Drones killed), Anti-Carrier snipe (3.55×), and Anti-Carrier Interceptor burn (4.24×). Solo Liberator dead-space harass scored 99.0× (4 of 16 Drones killed, zero losses), and worker evacuation with minimal anti-air peel scored 99.0× (1,220 net minerals saved, zero Liberators surviving).</li>
          <li><strong>Full-game stability &amp; zero-regression audit (186 local games):</strong> Zero crashes, zero rejected wire commands, zero self-cancels, and 13.45 to 14.04 ms average step time with zero economy or macro code edits. Replay diffing confirmed 96.3% of Zerg and 96.6% of Protoss games matched Release #21 bit-for-bit, Terran cut 3 losses on the full 84-game matrix, and the standalone 4-race package smoke swept 4–0 (13.86× average trade, 2.6% supply-blocked, 10.65 ms step time).</li>
        </ul>
      </details>
    </div>"""
        elif "iter73_" in run_id_low:
            rh_title = f"Release #{int(cb['ship_num'])}" if (cb.get("is_shipped") and cb.get("ship_num")) else build_lbl
            r_mech_para = f"""
    <div class="release-highlights">
      <div class="rh-kicker">What Changed in {html.escape(rh_title)}</div>
      <ul class="rh-list">
        <li><strong>Supply blocks cut in half across all three races:</strong> Earlier Pylon, Depot, and Overlord preemption plus automatic mineral worker transfers dropped overall supply-blocked time from 4.2% to 2.2%, and Protoss fell from 6.1% to 1.8%.</li>
        <li><strong>Cleaner command pacing &amp; live ladder verification:</strong> A command-rate governor and batched Zerg larva spending eliminated worker and rally command drops and cut live AI Arena larva drops by 99.7% (10,407 down to 4), with zero crashes or rejected wire commands.</li>
        <li><strong>First positive overall trade &amp; live ladder surge:</strong> Full 84-match local play hit a campaign high at 1.03× trade (led by Zerg at 1.43×), and the latest post-deploy AI Arena check went 40–19–1 (66.7% wins, 79.5% in Division 9).</li>
      </ul>
    </div>"""
        elif "iter68c_" in run_id_low:
            rh_title = f"Release #{int(cb['ship_num'])}" if (cb.get("is_shipped") and cb.get("ship_num")) else build_lbl
            r_mech_para = f"""
    <div class="release-highlights">
      <div class="rh-kicker">What Changed in {html.escape(rh_title)}</div>
      <ul class="rh-list">
        <li><strong>Detection &amp; anti-air across all three races:</strong> Stopped Zerg Overseers from locking into immobile Oversight mode during stealth threats and halted ground-only Roach and Baneling spending against Banshees and Battlecruisers, which flipped Zerg matches against who and Mulebot to wins. Terran and Protoss now track capital air in scouting memory and close on long-range Tempests instead of hovering at weapon-range edge.</li>
        <li><strong>Faster natural and third-base expansions:</strong> Unified 1-base expansion savings eliminated PvP second-base delays (Protoss natural 1:41; Terran natural 1:34). Third-base adoption rose 15.4 percentage points for both Terran and Zerg, while wasted Observer Speed upgrades fell from 42.3% to 7.7%.</li>
        <li><strong>Higher trade efficiency &amp; cleaner armies:</strong> Overall local trade hit a record 0.93× (54.8% win+tie), led by Terran climbing +0.23× to 0.93×. Median army value rose from 648 to 760 minerals, and zero-kill collapses dropped from 7 to 1.</li>
      </ul>
    </div>"""
        elif "iter67b_" in run_id_low:
            rh_title = f"Release #{int(cb['ship_num'])}" if (cb.get("is_shipped") and cb.get("ship_num")) else build_lbl
            r_mech_para = f"""
    <div class="release-highlights">
      <div class="rh-kicker">What Changed in {html.escape(rh_title)}</div>
      <ul class="rh-list">
        <li><strong>Macro &amp; core-bot record:</strong> Reached 23–18–1 (54.8% wins, 1.12× trade) against the 14 regular practice bots and 31–43–4 (0.94× minerals, 0.99× gas) across all 78 external games, with Zerg posting its first winning external slate (12–11–3).</li>
        <li><strong>Faster expansions &amp; Creep spread:</strong> Cut Terran third Command Center timing by 98 seconds (7:20) and Zerg third Hatchery timing by 41 seconds (4:31), while keeping Zerg Creep Tumor spread (80.8%) ahead of the Grandmaster median (80.2%).</li>
        <li><strong>Cleaner spending under gas bottlenecks:</strong> Spending-queue feedback now lets mineral-rich armies train units without draining gas saved for key tech, and fixed a Zerg bug where Spore Crawlers uprooted during cloaked Banshee raids.</li>
      </ul>
    </div>"""
        elif epm_m is not None and epm_p is not None and spm_m is not None and spm_p is not None and "iter66_" in run_id_low:
            col_gas_m = (cv_s_all.get("collection_gas") or {}).get("mothman", {}).get("med")
            col_gas_str = f"{col_gas_m:,.1f}" if col_gas_m is not None else "234.5"
            apm_m_str = f"{apm_m:.1f}" if apm_m is not None else "295.8"
            epm_rel = "topped" if epm_m >= epm_p else "tracked right near"
            r_mech_para = (
                f'\n    <p class="prose-tight">'
                f"On {html.escape(rel_lbl)}, held-out Unseen-12 play set a new all-time high at 11–22–3 (30.6% wins, "
                f"38.9% win+tie, 12–24 state-adjudicated, 34.5/100 state score, 0.84× minerals, and 0.92× gas), while "
                f"overall external mineral collection hit a new record at 0.82× across 78 external games (28–44–6 raw, "
                f"29–49 state-adjudicated, 37.4/100 state score, 0.73× trade). Full 84-match validation finished 32–46–6 "
                f"(33–51 state-adjudicated, 39.5/100 state score, 0.78× trade), self-play reached 4–2 at a record 1.29× "
                f"trade, and the 18-match external canary went 14–3–1 (77.8% wins, 81.5/100 state score, 1.79× trade). "
                f"All three races cleared a 34.6% external win rate (Protoss 10–15–1 at 38.5% with 42.3/100 state score "
                f"and 0.82× trade, Terran 9–15–2 at 42.3% win+tie and 0.83× trade, Zerg 9–14–3 at 46.2% win+tie and 0.87× "
                f"minerals). Median EPM {epm_rel} the Grandmaster benchmark ({epm_m:.1f} vs. Pro {epm_p:.1f}), median SPM "
                f"held at {spm_m:.1f} (+{spm_m - spm_p:.1f} above Pro {spm_p:.1f}), median APM held at {apm_m_str}, and "
                f"median gas income climbed to {col_gas_str} per minute with zero crashes and zero rejected commands "
                f"(9.69 ms average step time in the 4–0 standalone BotZip smoke pass at 8.09× trade)."
                f'</p>\n    <p class="prose-tight">'
                f"Worker rally assignment, emergency cloak detection, and Supply Depot raise/lower control now run directly "
                f"inside the core planner and tactics modules with zero retroactive transport-layer overrides. Protoss "
                f"warped in a record 64 forward Chargelots via Warp Prism across the 84-match suite (plus 41 in the "
                f"18-match canary pass, without rapid mode-toggle loops), built a record 35 Colossi, and lifted Nexus Energy "
                f"Recharge adoption to 73.1%. Terran fired a record 209 Scanner Sweeps and 10 Orbital Command Supply Drops "
                f"while holding cloaked-unit losses to 1 (all-time low) and drip-feed collapses to 22 (tied for all-time "
                f"low). Zerg lifted external tumor-to-tumor Creep spread adoption to 84.6% (123 spreads, ahead of Pro "
                f"Grandmaster 80.2%) and matched Grandmaster peaceful Queen energy splits (74.3% Inject, 24.9% Creep Tumor, "
                f"and 0.8% Transfuse vs. Pro 73.4%, 25.7%, and 0.9%). Full end-to-end build and test cycle time dropped to "
                f"83.5 minutes (down from a 258.3-minute historical average per release), with 2.9% benchmark tail wait "
                f"under longest-first scheduling and zero timeouts."
                f"</p>"
            )
        elif epm_m is not None and epm_p is not None and spm_m is not None and spm_p is not None and "65h" in run_id_low:
            col_gas_m = (cv_s_all.get("collection_gas") or {}).get("mothman", {}).get("med")
            col_gas_str = f"{col_gas_m:,.1f}" if col_gas_m is not None else "221.3"
            apm_m_str = f"{apm_m:.1f}" if apm_m is not None else "290.2"
            epm_rel = "topped" if epm_m >= epm_p else "tracked right near"
            r_mech_para = (
                f'\n    <p class="prose-tight">'
                f"On {html.escape(rel_lbl)}, full 84-match local validation reached 33–43–8 (48.8% win+tie, tied for our "
                f"all-time win high with four fewer losses and a 40.8/100 end-of-game state score). Core 14-opponent play set "
                f"a campaign record at 21–19–2 (50.0% win rate, 54.8% win+tie, 1.03× trade, 51.0/100 state score, with 3–0 "
                f"sweeps of puck, CryptBotRevival, and Chance), our original 12-bot baseline set hit 24–6–6 (66.7% wins, "
                f"83.3% win+tie), self-play reached 5–1–0 (83.3%, 1.27× trade), and all three races cleared a 34.6% external "
                f"win rate (Protoss 10–15–1 at 38.5%, Terran 9–13–4 at 50.0% win+tie, Zerg 9–14–3 at 46.2% win+tie). Median "
                f"EPM {epm_rel} the Grandmaster benchmark ({epm_m:.1f} vs. Pro {epm_p:.1f}), median SPM held at {spm_m:.1f} "
                f"(+{spm_m - spm_p:.1f} above Pro {spm_p:.1f}), median APM held at {apm_m_str}, and median gas income sat at "
                f"{col_gas_str} per minute with zero crashes and zero rejected commands (10.04 ms average step time in the "
                f"4–0 standalone BotZip smoke pass at 10.79× trade)."
                f'</p>\n    <p class="prose-tight">'
                f"A dedicated multi-prong army coordinator now routes forward squads through the resource-budget arbiter, "
                f"paired with unit-order tracking fixes so staging groups keep their shape under load. Protoss achieved "
                f"its first sustained Warp Prism forward Chargelot warp-ins (57 forward Zealots across the 84-match suite "
                f"plus 74 in the Protoss validation pass, without rapid mode-toggle loops), cast 29 Force Fields across 13 "
                f"games, and eliminated PvP natural-expansion delays completely (0 occurrences). Terran produced 156 Siege "
                f"Tanks across the 84 matches, raised third Command Center adoption from 19% to 31%, used Orbital Command "
                f"Supply Drop live (2 casts), and held external supply block to 1.9%. Zerg added base-site clearance checks "
                f"so Creep Tumors never block future expansions while sustaining 76.9% external tumor-to-tumor spread "
                f"adoption (193 external spreads and 442 total Creep Tumors) alongside 79.7% Inject and 20.3% Creep Tumor "
                f"peaceful Queen energy allocation. Local benchmark tooling also added parallel post-match scoring, "
                f"longest-first match scheduling, and a temporary 25-minute local match cap with end-of-game state scoring "
                f"to speed up development cycles without altering AI Arena rules."
                f"</p>"
            )
        elif epm_m is not None and epm_p is not None and spm_m is not None and spm_p is not None and "64b" in run_id_low:
            col_gas_m = (cv_s_all.get("collection_gas") or {}).get("mothman", {}).get("med")
            col_gas_str = f"{col_gas_m:,.1f}" if col_gas_m is not None else "242.9"
            apm_m_str = f"{apm_m:.1f}" if apm_m is not None else "288.1"
            epm_rel = "topped" if epm_m >= epm_p else "tracked right near"
            r_mech_para = (
                f'\n    <p class="prose-tight">'
                f"On {html.escape(rel_lbl)}, external trade efficiency hit a new all-time high of 0.81× across 78 external games "
                f"(29–45–4, +0.15× over Release #15), held-out Unseen-12 trade climbed to a new record of 0.72× (10–24–2, tied for "
                f"our held-out win high), and all three races cleared a 33% external win rate (Protoss 42.3%, Terran 34.6%, Zerg "
                f"34.6% with 50.0% win+tie). Across all 84 local matches, average peak army value (3,757), minerals collected ratio "
                f"(0.85×), gas collected ratio (0.97×), and combat upgrade levels (2.3 vs. opponent 1.8) all reached campaign highs. "
                f"Median gas income rose to {col_gas_str} per minute, median EPM {epm_rel} the Grandmaster benchmark ({epm_m:.1f} "
                f"vs. Pro {epm_p:.1f}), median SPM held at {spm_m:.1f} (+{spm_m - spm_p:.1f} above Pro {spm_p:.1f}), median APM "
                f"held at {apm_m_str}, and average step time improved to 12.58 ms (zero crashes and zero rejected commands) with "
                f"the new resource-budget arbiter and stricter module-layer checks active."
                f'</p>\n    <p class="prose-tight">'
                f"Fixing Zerg Creep Tumor spread cooldown and placement queries lifted tumor-to-tumor spread adoption from 3.8% to "
                f"88.5% across external games (151 spreads externally and 187 across all 84), above the Pro Grandmaster rate of "
                f"80.2%, while peaceful Queen energy allocation (74.4% Inject, 24.4% Creep Tumor) matched Grandmaster ratios "
                f"(73.4% and 25.7%). Protoss shifted Chrono Boost onto Tech Upgrades at minute 4 (11.9% to 49.9% overall), "
                f"researched +1 Ground Weapons first in all 18 Forge games (8:05 median vs. Pro 8:07), reached four or more bases in "
                f"50.0% of games past minute 10 (up from 28.6%), and raised Nexus Energy Recharge to 65.4% adoption (0.250 casts per "
                f"minute during minutes 4 to 8, at 99.2% of Pro pace). Terran cut mid-game drip-feed collapses by 69.2% (13 down to "
                f"4), lifted trade ratio +0.48× to 0.98× (tied for its external high), raised outnumbered disengage rate from 1.7% to "
                f"8.9% (97% of Pro 9.2%), and trimmed Medivac army share from 37.2% to 20.1% in TvP. Concave wrap improved across "
                f"all three races (Protoss +1.25, Zerg +0.08, and Terran from -0.46 to -0.03), alongside 3–0 sweeps of onlyfans and "
                f"Creepy_strategies and our first win over QueenBot."
                f"</p>"
            )
        elif epm_m is not None and epm_p is not None and spm_m is not None and spm_p is not None and "63b" in run_id_low:
            col_min_m = (cv_s_all.get("collection_minerals") or {}).get("mothman", {}).get("med")
            col_min_str = f"{col_min_m:,.1f}" if col_min_m is not None else "1,101.8"
            apm_m_str = f"{apm_m:.1f}" if apm_m is not None else "289.1"
            epm_rel = "topped" if epm_m >= epm_p else "tracked right near"
            r_mech_para = (
                f'\n    <p class="prose-tight">'
                f"On {html.escape(rel_lbl)}, Protoss set a new all-time local external record at 12–14 (46.2% wins, 0.95× trade, "
                f"+3 wins over Release #14). Fixing Nexus Energy Recharge floor rounding and wire cooldown tracking raised live casts "
                f"from 1 in 1 game to 33 across 17 games (53.8% external adoption, with 4–8 minute pace at 70% of Pro Grandmasters), "
                f"sped up Blink by 90 seconds (9:08 to 7:38), and cut outnumbered engagements under 0.75× force ratio from 59.7% to "
                f"35.0% (ahead of the Pro 37.4% benchmark). Across all three races, median mineral income reached an all-time high of "
                f"{col_min_str} per minute, median EPM {epm_rel} the Grandmaster benchmark ({epm_m:.1f} vs. Pro {epm_p:.1f}), median "
                f"SPM held at {spm_m:.1f} (+4.1 above Pro {spm_p:.1f}), median APM held at {apm_m_str}, supply-blocked time fell to "
                f"a campaign-low 3.6% across 84 matches, worker-rally command churn dropped 44.8%, and action-cap drops fell 17.5%."
                f'</p>\n    <p class="prose-tight">'
                f"Zerg improved to 9–15–2 (+1 win over Release #14), raised its minerals-collected ratio from 0.76× to 0.94×, hit "
                f"100% four-base reach in games past minute 14 (above Pro 98.2%), nearly tripled Queen Creep Tumor placements "
                f"(67 to 178 casts), and boosted Ravager Corrosive Bile casts by 39% (796 to 1,108). Local validation recorded our "
                f"first 3–0 sweep of zig-reapers (4.32× trade), our first win over mini-puck, and zero crashes or rejected wire "
                f"commands across 96 games. Terran recovered its opening economy (38.0 median workers at minute 6, 2.0% supply-blocked "
                f"time, and 0.75 early Bunkers before minute 4 vs. 0.82 on Release #14), though mid-game reinforcement trickle and two "
                f"Random Zerg rolls kept Terran at 7–18–1 (0.50× trade)."
                f"</p>"
            )
        elif epm_m is not None and epm_p is not None and spm_m is not None and spm_p is not None and "62c" in run_id_low:
            col_min_m = (cv_s_all.get("collection_minerals") or {}).get("mothman", {}).get("med")
            col_min_str = f"{col_min_m:,.1f}" if col_min_m is not None else "1,082.6"
            apm_m_str = f"{apm_m:.1f}" if apm_m is not None else "292.8"
            epm_rel = "topped" if epm_m >= epm_p else "tracked right near"
            r_mech_para = (
                f'\n    <p class="prose-tight">'
                f"On {html.escape(rel_lbl)}, Mothman completed its three-phase patch-resilience refactor with unified spell execution "
                f"and an extracted macro-ability policy layer (zero crashes and zero rejected commands). Mechanics and mineral "
                f"income hit new all-time highs: median APM reached {apm_m_str} (Zerg rose from 290.9 to 309.6), median EPM "
                f"{epm_rel} the Grandmaster benchmark ({epm_m:.1f} vs. Pro {epm_p:.1f}), median SPM reached {spm_m:.1f} "
                f"(+4.1 above Pro {spm_p:.1f}), and median mineral collection climbed to {col_min_str} per minute. At minute 9, "
                f"mineral income reached 1,959 per minute (224 ahead of local opponents' 1,735; Terran jumped +448 to 1,959), "
                f"gas income reached 627 per minute (ahead of opponents' 571), and army value climbed over Release #13 in both "
                f"minerals (1,525 to 1,638) and gas (575 to 650; Terran up +250 to 800)."
                f'</p>\n    <p class="prose-tight">'
                f"One-base lockouts fell to zero across all 84 local matches. Protoss natural Nexus adoption rose from 88.5% to "
                f"96.2% (1:39), Terran natural Command Center hit 1:34 (11 seconds faster than Pro 1:45) with Stimpack at 5:13 "
                f"and +2/+2 Infantry adoption at 26.9%, and Zerg natural Hatchery hit 0:53 (one second off Pro 0:52) with third "
                f"Hatchery at 4:59 and Baneling Nest at 3:56. Terran matched its external high (11–14–1, 0.94× trade, all Pro "
                f"timing checks clear), Protoss improved to 9–15–2 (PvT 5–3–1 at 1.33× trade), Core-14 held 52.4% win+tie "
                f"(19–20–3), and held-out Unseen-12 recorded our first series win over AxeFighter (2–1) alongside series wins "
                f"over Mulebot (2–1), CryptBot (3–0), and onlyfans (2–1)."
                f"</p>"
            )
        elif epm_m is not None and epm_p is not None and spm_m is not None and spm_p is not None and "61c" in run_id_low:
            r_mech_para = (
                f'\n    <p class="prose-tight">'
                f"On {html.escape(rel_lbl)}, every economy and army curve hit new all-time highs across all three races, "
                f"with effective speed topping the Grandmaster median (median EPM {epm_m:.1f} vs. Pro {epm_p:.1f}; "
                f"median SPM {spm_m:.1f} vs. Pro {spm_p:.1f}). Compared with Release #12 (Build 60B), median army minerals "
                f"climbed 44.4% (from 455 to 657; 2,438 vs. local opponents' 2,313 at minute 12), median army gas climbed 72.2% "
                f"(from 140 to 241; 950 vs. local opponents' 663 at minute 12; Terran up 131.5%), and mineral and gas income "
                f"reached 1,077 and 237 per minute. Parallel per-building upgrade scheduling now beats Grandmaster medians on "
                f"Protoss Warp Gate (4:02 vs. Pro 4:03) and Charge (6:28 vs. 8:01), Terran +2 Infantry Weapons (10:24 vs. 10:52) "
                f"and +1 Vehicle Weapons (8:45 vs. 10:56), and Zerg +1 Missile Attacks (7:16 vs. 7:44)."
                f'</p>\n    <p class="prose-tight">'
                f"Adding 3-race tag-based townhall worker rallies (963 rally orders across 84 games) and midgame harvest "
                f"throttling cut throttled harvest commands by 89.6% (from 70,080 down to 7,296) and economy-tier drops by 90.4% "
                f"(from 58,392 down to 5,630). Local benchmarks reached new highs across all 84 games (34–43–7, 48.8% win+tie, "
                f"0.85× trade), all 78 external games (30–41–7, 47.4% win+tie), the 12 held-out bots (10 wins), Terran "
                f"(11–14–1, 0.98×; 1.08× across all games), Zerg (11–11–4, 57.7% win+tie), and six 3–0 opponent sweeps."
                f"</p>"
            )
        elif epm_m is not None and epm_p is not None and spm_m is not None and spm_p is not None and "60b" in run_id_low:
            col_min_m = (cv_s_all.get("collection_minerals") or {}).get("mothman", {}).get("med")
            col_min_str = f"{col_min_m:,.0f}" if col_min_m is not None else "1,031"
            r_mech_para = (
                f'\n    <p class="prose-tight">'
                f"On {html.escape(rel_lbl)}, the bot now reads live StarCraft II unit costs, supply, abilities, and upgrades directly "
                f"from the game engine at frame 0 (zero rejected commands across all 96 local validation games) and keeps effective speed "
                f"and camera pace right on Grandmaster medians (median EPM {epm_m:.1f} vs. Pro {epm_p:.1f}; median SPM {spm_m:.1f} vs. Pro {spm_p:.1f}). "
                f"Moving routine SCV Repair and building-land orders out of the economy tier cut high-priority economy command drops by 75.0% "
                f"(from 74,602 to 18,634 across 84 games; Terran down 85.3%) and emergency spell drops by 27.4% (Inject Larva cut over 83%, "
                f"Stimpack over 75%). Natural expansions hit Pro marks for Protoss (1:33 vs. Pro 1:29) and Zerg (0:53 vs. Pro 0:52), "
                f"median mineral income rose to {col_min_str} per minute, and Protoss set a new local benchmark high (10–15–1 at 0.90× trade; "
                f"PvP jumped from 1–7 to 4–4)."
                f"</p>"
            )
        elif epm_m is not None and epm_p is not None and spm_m is not None and spm_p is not None and "59c" in run_id_low:
            r_mech_para = (
                f'\n    <p class="prose-tight">'
                f"On {html.escape(rel_lbl)}, effective speed and screen pace match Grandmaster benchmarks closely "
                f"(median EPM {epm_m:.1f} vs. Pro {epm_p:.1f}; median SPM {spm_m:.1f} vs. Pro {spm_p:.1f}). "
                f"Switching from edge scrolling to base-centered camera hotkeys and minimap clicks cut short camera pans "
                f"(under 12 tiles) from 16.9%, 19.4%, and 31.8% down to 0.8%, 0.3%, and 3.1% across early, mid, and late game, "
                f"while crisp camera jumps (18+ tiles) rose to 98.9%, 98.9%, and 91.6%. "
                f"Compared with our previous benchmark (Build 58B), median army gas value climbed 43.4% (from 125 to 180 overall, and from 550 to 800 at minute 12), "
                f"minute-12 mineral income rose 34.2% (from 1,063 to 1,427 per minute), Protoss third Nexus timing sped up by 86 seconds "
                f"(7:23 to 5:57), Terran natural Command Center timing sped up by 19 seconds (1:54 to 1:35, ahead of the Pro 1:45 median), "
                f"and Zerg Spire timing dropped by 110 seconds (10:02 to 8:12)."
                f"</p>"
            )
        else:
            r_mech_para = ""
        pro_curves_section = f"""
  <div class="eval-subsection" id="performance-curves">
    <h3>Economy, Army, Upgrades &amp; Spells vs. Grandmaster Pros</h3>
    {r_mech_para}
    <p class="table-note" style="margin:0 0 0.7rem;">
      Dataset: {cv_m_g} local external games vs. {cv_o_g} opponent games and {cv_p_g} Grandmaster LotV player-games.{apm_note}
    </p>
    <div class="interactive-panel site-curves-panel">
      <div id="site-observatory-mount"></div>
    </div>
    <div id="site-curve-tooltip" class="site-curve-tooltip" style="display:none;" role="status" aria-live="polite"></div>
  </div>
"""

    # Current-build Supply-Blocked SVG + dynamic prose
    sb_source = {m["matchup"]: {"local": m["cur_local"]} for m in mu_list}
    sb_svg = render_supply_block_svg(sb_source)
    p_sbs = [sb_source[mu]["local"]["sb"] for mu in ("PvP", "PvT", "PvZ") if mu in sb_source]
    t_sbs = [sb_source[mu]["local"]["sb"] for mu in ("TvP", "TvT", "TvZ") if mu in sb_source]
    z_sbs = [sb_source[mu]["local"]["sb"] for mu in ("ZvP", "ZvT", "ZvZ") if mu in sb_source]
    pz_sbs = p_sbs + z_sbs
    all_sbs = p_sbs + t_sbs + z_sbs
    p_sb_lo, p_sb_hi = (min(p_sbs), max(p_sbs)) if p_sbs else (1.4, 2.7)
    t_sb_lo, t_sb_hi = (min(t_sbs), max(t_sbs)) if t_sbs else (1.9, 2.5)
    z_sb_lo, z_sb_hi = (min(z_sbs), max(z_sbs)) if z_sbs else (2.4, 2.8)
    pz_sb_lo, pz_sb_hi = (min(pz_sbs), max(pz_sbs)) if pz_sbs else (4.1, 5.6)
    all_sb_hi = max(all_sbs) if all_sbs else max(p_sb_hi, t_sb_hi, z_sb_hi)
    if all_sb_hi <= 3.5 or pz_sb_lo <= t_sb_lo:
        sb_prose = (
            f"All nine matchups stay at or below {all_sb_hi:.1f}% supply-blocked: "
            f"Protoss runs {p_sb_lo:.1f}% to {p_sb_hi:.1f}%, Terran {t_sb_lo:.1f}% to {t_sb_hi:.1f}%, "
            f"and Zerg {z_sb_lo:.1f}% to {z_sb_hi:.1f}%."
        )
    else:
        sb_prose = (
            f"Terran stays between {t_sb_lo:.1f}% and {t_sb_hi:.1f}% supply-blocked across all three matchups, "
            f"while Protoss and Zerg sit between {pz_sb_lo:.1f}% and {pz_sb_hi:.1f}% when early pressure kills Pylons or Overlords."
        )

    # Current-build Worker & Army Curves SVGs + dynamic prose
    wk_data = cb["worker_curves"] if (has_cb and cb.get("worker_curves", {}).get("Protoss")) else rich["worker_curves"]
    ar_data = cb["army_curves"] if (has_cb and cb.get("army_curves", {}).get("Protoss")) else rich["army_curves"]
    wk_svgs = {
        r: render_worker_curves_svg(wk_data, rich["pro_worker_curves"], r)
        for r in ("Protoss", "Terran", "Zerg")
    }
    ar_svgs = {
        r: render_army_curves_svg(ar_data, r)
        for r in ("Protoss", "Terran", "Zerg")
    }
    m12_bits = []
    for r in ("Protoss", "Terran", "Zerg"):
        pts = [p for p in ar_data.get(r, []) if p.get("m") == 12]
        if pts:
            m12_bits.append(f"{r} {pts[0]['our']/1000:.1f}k vs. {pts[0]['opp']/1000:.1f}k")
    m12_note = (
        f" At Minute 12 on {build_lbl}, average army value vs. local opponents sits at {', '.join(m12_bits)}."
        if m12_bits
        else ""
    )

    wr_vals = [(m["matchup"], float(m["cur_local"]["wr"]), _fmt_wlt(m["cur_local"])) for m in mu_list if m["cur_local"]["n"]]
    wr_vals_sorted = sorted(wr_vals, key=lambda x: x[1], reverse=True)
    if len(wr_vals_sorted) >= 2:
        hi_mu, hi_wr, hi_rec = wr_vals_sorted[0]
        lo_mu, lo_wr, lo_rec = wr_vals_sorted[-1]
        spread_pp = round(hi_wr - lo_wr)
        spread_sentence = (
            f"Overall averages hide a <strong>{spread_pp}-percentage-point spread across the nine matchups</strong> on {html.escape(rel_lbl)}: "
            f"from <strong>{hi_mu} ({hi_rec}, {hi_wr:.1f}%)</strong> down to <strong>{lo_mu} ({lo_rec}, {lo_wr:.1f}%)</strong>."
        )
    else:
        spread_sentence = f"Per-race and per-matchup local practice results for {html.escape(rel_lbl)}."

    an_cur = cb.get("anomalies") or {}
    weak_str = ", ".join(f"{mu} {wr:.1f}%" for mu, wr, _ in wr_vals_sorted[-3:][::-1]) if len(wr_vals_sorted) >= 3 else "PvP, PvZ, TvZ"
    rot_gap_note = (
        f"Base-switch rotations sit at {min(our_rot_vals):.2f} to {max(our_rot_vals):.2f} per game "
        f"(vs. Pro {min(pro_rot_vals):.2f} to {max(pro_rot_vals):.2f}), while small ground squads still walk into sieged Tank deadzones or kite without firing in tough games."
        if (our_rot_vals and pro_rot_vals)
        else "Small ground squads still walk into sieged Tank deadzones or kite without firing in tough games."
    )

    # Dynamically compute Zerg 4:00 workers, Terran 3rd CC adoption/timing, and overall median gas income
    # so Section 2.6 stays 100% locked to Section 2.4 & Chart 8 on every release.
    z_w4_num = 0.0
    z_w4_den = 0
    for zmu in ("ZvP", "ZvT", "ZvZ"):
        zex = ((cb.get("by_matchup") or {}).get(zmu) or {}).get("ext") or {}
        zn = int(zex.get("n") or 0)
        zw = float(zex.get("w4m") or 0.0)
        if zn > 0 and zw > 0:
            z_w4_num += zw * zn
            z_w4_den += zn
    z_w4_avg = round(z_w4_num / z_w4_den, 1) if z_w4_den > 0 else 29.2
    pro_z_w4 = float(((rich.get("pro_worker_curves") or {}).get("Zerg") or {}).get(4, 35.0) or 35.0)
    z_w4_gap = max(0.0, round(pro_z_w4 - z_w4_avg, 1))

    t3_m_pct, t3_m_t, t3_p_pct, t3_p_t = 27, "7:53", 77, "5:02"
    for t_row in ((pro_curves.get("timings") or {}).get("Terran") or []):
        tlbl = str(t_row.get("label") or "").lower()
        tkey = str(t_row.get("key") or "").lower()
        if "3rd" in tlbl or "third" in tkey or "3rd" in tkey:
            tm_m = t_row.get("mothman") or {}
            tm_p = t_row.get("pros") or {}
            if tm_m.get("adopt_pct") is not None and tm_m.get("med") is not None:
                t3_m_pct = int(round(float(tm_m["adopt_pct"])))
                t3_m_t = str(tm_m.get("med_fmt") or _fmt_mmss(tm_m["med"]))
            if tm_p.get("adopt_pct") is not None and tm_p.get("med") is not None:
                t3_p_pct = int(round(float(tm_p["adopt_pct"])))
                t3_p_t = str(tm_p.get("med_fmt") or _fmt_mmss(tm_p["med"]))
            break

    gas_all = ((pro_curves.get("summary") or {}).get("all") or {}).get("collection_gas") or {}
    gas_m_med = int(float((gas_all.get("mothman") or {}).get("med") or 234) + 0.5)
    gas_p_med = int(float((gas_all.get("pros") or {}).get("med") or 448) + 0.5)

    def _pl(n: int, sing: str, plur: str) -> str:
        return f"{n} {sing if n == 1 else plur}"

    n_zk = int(an_cur.get("zero_kill_collapse_loss", 0) or 0)
    n_clk = int(an_cur.get("cloaked_unit_damage_loss", 0) or 0)
    n_sg = int(an_cur.get("siege_range_zero_dps_loss", 0) or 0)
    n_zf = int(an_cur.get("zero_fire_retreat", 0) or 0)
    n_df = int(an_cur.get("drip_feed_collapse", 0) or 0)
    n_gm = int(an_cur.get("gas_rich_min_starved", 0) or 0)

    if n_clk == 0:
        early_gap_li = (
            f"<strong>Early rushes and piecemeal defense:</strong> One-base Marauder rushes, mass Reapers under 4:30, "
            f"and proxy aggression remain our sharpest early losses ({_pl(n_zk, 'zero-kill collapse', 'zero-kill collapses')} "
            f"and {_pl(n_df, 'drip-feed collapse', 'drip-feed collapses')} across the 78 external games, while cloaked-unit losses dropped to zero)."
        )
    else:
        early_gap_li = (
            f"<strong>Early rushes and cloaked harass:</strong> One-base Marauder rushes, mass Reapers under 4:30, "
            f"early Banshees, and Dark Templars remain our sharpest early losses ({_pl(n_zk, 'zero-kill collapse', 'zero-kill collapses')} "
            f"and {_pl(n_clk, 'cloaked-unit loss', 'cloaked-unit losses')} across the 78 external games)."
        )
    open_gaps = [
        early_gap_li,
        f"<strong>Fighting into sieged lines and rotating between bases:</strong> {rot_gap_note}",
        f"<strong>Slow early Zerg drone count:</strong> Zerg active workers at 4:00 averaged {z_w4_avg:.1f} ({z_w4_gap:.1f} behind the Grandmaster median of {pro_z_w4:.1f}) because early defensive Zerglings slow mid-game Roach and Hydralisk scaling in peaceful openings.",
        f"<strong>Mid-game production, upgrades, and gas income:</strong> Terran third Command Center adoption ({t3_m_pct}% at {html.escape(t3_m_t)} vs. Pro {t3_p_pct}% at {html.escape(t3_p_t)}), overall median gas income ({gas_m_med:,} vs. Pro {gas_p_med:,} per minute), late-game production building counts, and +2 combat upgrade adoption still trail Grandmaster benchmarks.",
    ]
    open_gaps_html = "".join(f"<li>{item}</li>" for item in open_gaps)

    live_ship_hdr = int(cb.get("live_ship_num") or cb.get("ship_num") or 0)
    live_loop_hdr = int(cb.get("live_loop_num") or cb.get("loop_num") or 0)
    if live_ship_hdr > int(cb.get("ship_num") or 0):
        base_rel_short = f"Release #{int(cb['ship_num'])}" if cb.get("ship_num") else rel_lbl
        if len(wr_vals_sorted) >= 2:
            spread_tail = (
                f"Overall averages hide a <strong>{spread_pp}-percentage-point spread across the nine matchups</strong>: "
                f"from <strong>{hi_mu} ({hi_rec}, {hi_wr:.1f}%)</strong> down to <strong>{lo_mu} ({lo_rec}, {lo_wr:.1f}%)</strong>."
            )
        else:
            spread_tail = ""
        bench_intro_lead = (
            f"<strong>Release #{live_ship_hdr} (Build {live_loop_hdr})</strong> ships three pro-validated tactical micro systems "
            f"on top of {html.escape(base_rel_short)}'s unchanged macro and economy base (12–1 across 13 live drills, 186 crash-free local games, "
            f"and a 4–0 standalone package smoke at 13.86× trade). Because our 26-bot local pool rarely fields Carriers (0 games), "
            f"Swarm Hosts (1 game), or Liberators (4 games), the 84-match macro breakdown and Grandmaster curves below remain anchored "
            f"on the shared {html.escape(rel_lbl)} baseline. {spread_tail}"
        )
    else:
        bench_intro_lead = spread_sentence

    return f"""
<section class="section-rule wide-col" id="matchups-section">
  <div class="section-head">
    <h2 class="section-kicker">Benchmark Results &amp; Pro Comparison</h2>
    <p class="section-intro">
      {bench_intro_lead} Locally we test every release candidate against 14 regular practice bots (<em>Core-14</em>),
      12 held-out bots we do not tune against directly (<em>Unseen-12</em>), and head-to-head games against the previous live bot.
    </p>
  </div>

  {cohort_strip_html}
  {race_table_html}

  <figure class="figure-block" style="margin-bottom:1.15rem;">
    <div class="figure-title">Win rate by matchup: local practice vs. live ladder</div>
    {wr_svg}
    <figcaption class="figure-caption">
      All 26 external local opponents (gray) and the 14 regular practice bots (slate),
      shown next to recent v1 live ladder results (terracotta).
    </figcaption>
  </figure>

  <div class="eval-subsection" id="supply-and-workers">
    <h3>Supply-Blocked Time &amp; Worker Growth</h3>
    <p class="prose-tight">
      {html.escape(sb_prose)}
    </p>
    <div class="race-toggle" role="tablist" aria-label="Select race worker curve">
      <button type="button" class="cat-pill is-active" data-race-curve="Protoss">Protoss</button>
      <button type="button" class="cat-pill" data-race-curve="Terran">Terran</button>
      <button type="button" class="cat-pill" data-race-curve="Zerg">Zerg</button>
    </div>
    <div class="charts-pair">
      <figure class="figure-block" style="margin:0;">
        <div class="figure-title">Average time supply-blocked by matchup (lower is better)</div>
        {sb_svg}
        <figcaption class="figure-caption">
          Percentage of match time unable to train units due to hitting supply cap (Pylon, Depot, or Overlord).
        </figcaption>
      </figure>
      <figure class="figure-block" style="margin:0;">
        <div class="figure-title">Active workers (minutes 1–10) vs. Pro median</div>
        <div class="race-svg-slot" data-curve-kind="wk" data-race="Protoss">{wk_svgs["Protoss"]}</div>
        <div class="race-svg-slot" data-curve-kind="wk" data-race="Terran" style="display:none;">{wk_svgs["Terran"]}</div>
        <div class="race-svg-slot" data-curve-kind="wk" data-race="Zerg" style="display:none;">{wk_svgs["Zerg"]}</div>
      </figure>
    </div>
  </div>

  <div class="eval-subsection" id="matchup-openings">
    <h3>Matchup Breakdown &amp; Early Openings</h3>
    <p class="table-note" style="margin:0 0 0.5rem;">
      Local columns cover 78 external games (matches hitting the time limit count as ties). Live Ladder shows recent v1 AI Arena matches for context.
    </p>
    <div class="table-wrap" style="margin-bottom:1.35rem;">
      <table>
        <thead>
          <tr>
            <th>Matchup</th>
            <th style="text-align:right">All 26 Local</th>
            <th style="text-align:right">Win + Tie %</th>
            <th style="text-align:right">14 Core Bots</th>
            <th style="text-align:right">Local Trade</th>
            <th style="text-align:right">Supply-Blocked</th>
            <th style="text-align:right">Live Ladder (v1)</th>
          </tr>
        </thead>
        <tbody>{"".join(wr_rows)}</tbody>
      </table>
    </div>

    <div class="interactive-panel">
      <div class="cat-pills" role="tablist" aria-label="Select matchup">
        {"".join(mu_pills)}
      </div>
      <div class="detail-drawer" id="mu-detail">
        {first_html}
      </div>
    </div>
  </div>
{pro_curves_section}{how_we_fight_section}
  <div class="eval-subsection" id="base-layouts">
    <h3>Base Walls, SimCity &amp; Creep Spread</h3>
    <p class="prose-tight">
      How Mothman seals main ramps and natural chokes, defends through one-tile doorways, and punishes opponents whose walls stay open or break under early pressure.
    </p>
    {walling_showcase_html}
    <h4 class="wall-row-title">4:10 Base Layouts Across All Nine Matchups</h4>
    <p class="wall-row-desc">
      In-game 3D captures of Mothman's main base, ramp wall, and second-base choke at 4:10 alongside live placement and map-control benchmarks.
    </p>
    <div class="interactive-panel" style="margin-bottom:1.15rem;">
      <div class="cat-pills" role="tablist" aria-label="Select base layout matchup" style="margin-bottom:0.8rem;">
        {"".join(base_pills)}
      </div>
      <figure class="clip-figure" style="margin:0;">
        <img id="base-layout-img" class="clip-img base-layout-photo"
             src="{html.escape(first.get('base_img', '') if first else '', quote=True)}"
             alt="{html.escape((first['matchup'] + ' main base and natural wall') if first else 'Base layout', quote=True)}"
             data-lightbox-src="{html.escape(first.get('base_img', '') if first else '', quote=True)}"
             data-lightbox-alt="{html.escape(first.get('base_cap', '') if first else '', quote=True)}" />
        <figcaption id="base-layout-cap">{html.escape(first.get('base_cap', '') if first else '')}</figcaption>
      </figure>
    </div>
    {pro_bp_block}
  </div>

  <div class="eval-subsection" id="open-gaps">
    <h3>Where the Bot Still Loses</h3>
    <ul class="gaps-list">{open_gaps_html}</ul>
  </div>

  <script>window.__MATCHUP_DATA__ = {mu_json}; window.__PRO_CURVES__ = {pro_curves_json};</script>
</section>
"""


# ---------------------------------------------------------------------------
# 5b. Matchup Playbooks (v1/v2 Macro) & Version C Cheese Fleet (Source-Backed)
# ---------------------------------------------------------------------------

_PLAYBOOK_UNIT_SING: Dict[str, str] = {
    "pylon": "Pylon",
    "gateway": "Gateway",
    "assimilator": "Gas",
    "nexus": "Nexus",
    "cybernetics-core": "Cyber Core",
    "warp-gate-research": "Warp Gate",
    "robotics-facility": "Robotics Facility",
    "robotics-bay": "Robotics Bay",
    "twilight-council": "Twilight Council",
    "forge": "Forge",
    "templar-archive": "Templar Archives",
    "stargate": "Stargate",
    "photon-cannon": "Cannon",
    "shield-battery": "Shield Battery",
    "fleet-beacon": "Fleet Beacon",
    "stalker": "Stalker",
    "zealot": "Zealot",
    "adept": "Adept",
    "sentry": "Sentry",
    "immortal": "Immortal",
    "observer": "Observer",
    "warp-prism": "Warp Prism",
    "colossus": "Colossus",
    "void-ray": "Void Ray",
    "archon": "Archon",
    "blink": "Blink",
    "charge": "Charge",
    "extended-thermal-lance": "Extended Thermal Lance",
    "protoss-ground-weapons-1": "+1 Ground Weapons",
    "protoss-ground-armor-1": "+1 Ground Armor",
    "supply-depot": "Depot",
    "barracks": "Barracks",
    "refinery": "Gas",
    "orbital-command": "Orbital",
    "command-center": "CC",
    "factory": "Factory",
    "starport": "Starport",
    "barracks-reactor": "Rax Reactor",
    "barracks-techlab": "Tech Lab",
    "factory-techlab": "Factory Tech Lab",
    "factory-reactor": "Factory Reactor",
    "starport-reactor": "Starport Reactor",
    "starport-techlab": "Starport Tech Lab",
    "engineering-bay": "Eng Bay",
    "armory": "Armory",
    "ghost-academy": "Ghost Academy",
    "bunker": "Bunker",
    "marine": "Marine",
    "marauder": "Marauder",
    "reaper": "Reaper",
    "hellion": "Hellion",
    "widow-mine": "Widow Mine",
    "cyclone": "Cyclone",
    "siege-tank": "Siege Tank",
    "medivac": "Medivac",
    "viking-fighter": "Viking",
    "raven": "Raven",
    "banshee": "Banshee",
    "banshee-cloak": "Banshee Cloak",
    "liberator": "Liberator",
    "stimpack": "Stimpack",
    "combat-shield": "Combat Shield",
    "concussive-shells": "Concussive Shells",
    "terran-infantry-weapons-1": "+1 Infantry Attack",
    "terran-infantry-armor-1": "+1 Infantry Armor",
    "overlord": "Overlord",
    "hatchery": "Hatchery",
    "extractor": "Gas",
    "spawning-pool": "Pool",
    "queen": "Queen",
    "zergling": "Zergling",
    "metabolic-boost": "Ling Speed",
    "baneling-nest": "Baneling Nest",
    "baneling": "Baneling",
    "roach-warren": "Roach Warren",
    "roach": "Roach",
    "ravager": "Ravager",
    "lair": "Lair",
    "evolution-chamber": "Evo Chamber",
    "hydralisk-den": "Hydra Den",
    "hydralisk": "Hydralisk",
    "lurker-den": "Lurker Den",
    "infestation-pit": "Infestation Pit",
    "hive": "Hive",
    "spire": "Spire",
    "mutalisk": "Mutalisk",
    "nydus-network": "Nydus Network",
    "nydus-worm": "Nydus Worm",
    "spine-crawler": "Spine Crawler",
    "glial-reconstitution": "Roach Speed",
    "grooved-spines": "Hydra Range",
    "centrifical-hooks": "Baneling Speed",
    "adaptive-talons": "Adaptive Talons",
    "zerg-missile-weapons-1": "+1 Missile Attack",
    "zerg-ground-armor-1": "+1 Ground Carapace",
}

_PLAYBOOK_UNIT_PLUR: Dict[str, str] = {
    "gateway": "Gateways",
    "photon-cannon": "Cannons",
    "shield-battery": "Shield Batteries",
    "stalker": "Stalkers",
    "zealot": "Zealots",
    "immortal": "Immortals",
    "void-ray": "Void Rays",
    "barracks": "Barracks",
    "barracks-techlab": "Tech Labs",
    "bunker": "Bunkers",
    "marine": "Marines",
    "marauder": "Marauders",
    "reaper": "Reapers",
    "hellion": "Hellions",
    "cyclone": "Cyclones",
    "siege-tank": "Siege Tanks",
    "viking-fighter": "Vikings",
    "banshee": "Banshees",
    "widow-mine": "Widow Mines",
    "queen": "Queens",
    "zergling": "Zerglings",
    "baneling": "Banelings",
    "roach": "Roaches",
    "ravager": "Ravagers",
    "spine-crawler": "Spine Crawlers",
}

_PLAYBOOK_MACRO_SHORT: Dict[str, str] = {
    "pylon": "Pylon",
    "gateway": "Gate",
    "assimilator": "Gas",
    "nexus": "Nexus",
    "cybernetics-core": "Cyber Core",
    "warp-gate-research": "Warp Gate",
    "robotics-facility": "Robo",
    "twilight-council": "Twilight",
    "supply-depot": "Depot",
    "barracks": "Rax",
    "refinery": "Gas",
    "orbital-command": "Orbital",
    "command-center": "CC",
    "factory": "Factory",
    "starport": "Starport",
    "barracks-reactor": "Rax Reactor",
    "factory-techlab": "Factory Tech Lab",
    "overlord": "Overlord",
    "hatchery": "Hatch",
    "extractor": "Gas",
    "spawning-pool": "Pool",
    "queen": "Queens",
    "zergling": "Lings",
    "metabolic-boost": "Ling Speed",
    "baneling-nest": "Bane Nest",
    "roach-warren": "Roach Warren",
}

_PLAYBOOK_ADAPTIVE_BRANCHES: Dict[str, Dict[str, str]] = {
    "PvT": {
        "midgame": "Stalker, Charge Zealot, Immortal, and Observer core into 3rd Nexus, Extended Thermal Lance Colossi, and Templar Archives.",
        "adaptive": "Prioritizes Observers against cloaked Banshees or Widow Mines and pivots to Fleet Beacon Carriers or Tempests against heavy capital air.",
    },
    "PvZ": {
        "midgame": "Warp Gate Stalkers with Immortal and Observer safety into Twilight Charge, 3rd Nexus, Extended Thermal Lance Colossi, and Templar Archives.",
        "adaptive": "Adds Archon and Colossus splash against dense Ling/Bane or Hydra ground armies and switches to Void Rays or Tempests against Brood Lords.",
    },
    "PvP": {
        "midgame": "Two-Gate Stalker and Sentry defense into natural Nexus, Robotics Immortals, Observer, Blink, and mid-game Archon/Colossus scaling.",
        "adaptive": "Counters enemy Tempests or Fleet Beacon by capping Void Rays and transitioning to Blink Stalkers, Carriers, and Tempests.",
    },
    "TvZ": {
        "midgame": "Four-Hellion map control into fast 3rd Command Center, 3-to-5 Barracks Stimpack and Combat Shield Bio, Siege Tanks, and Reactor Medivacs.",
        "adaptive": "Ramps Siege Tanks and Liberators against armored Roach or Lurker lines and builds Vikings against Mutalisks or Brood Lords.",
    },
    "TvP": {
        "midgame": "Three-Barracks Stimpack, Combat Shield, and Concussive Shells Marine-Marauder Bio with Reactor Medivacs, Armory, and Ghost Academy.",
        "adaptive": "Shifts Starport production to Vikings against Colossi or capital air and adds Ravens and Ghosts against Dark Templar or High Templar.",
    },
    "TvT": {
        "midgame": "Early Siege Tank, Viking, and Raven air control into 3-to-5 Barracks Stimpack and Combat Shield Bio-Tank with a 3rd Command Center.",
        "adaptive": "Keeps heavy Siege Tank and Viking priority for tank-line air control, plus Ravens for cloaked Banshees and Liberators against turtle mech.",
    },
    "ZvT": {
        "midgame": "Three-Hatchery Drone surge into Roach Warren, Baneling Nest, Lair, Hydralisk Den with Hydra Range, Lurker Den, and Hive with Adaptive Talons.",
        "adaptive": "Triggers Hive Viper and Brood Lord siege-breakers when facing three or more Siege Tanks, two or more Liberators, or a fortified turtle.",
    },
    "ZvP": {
        "midgame": "Fast 3-base economy into 4 Queens, Roach Warren, Lair with Roach Speed, +1 Missile Hydralisks with Hydra Range, Lurker Den, and Hive.",
        "adaptive": "Shifts heavy supply into Corruptors and Hydralisks against Skytoss Carriers or Tempests, with Ravagers and Overseers against ground walls and cloak.",
    },
    "ZvZ": {
        "midgame": "Safe natural Hatchery with Ling/Baneling defense into fast 3rd Hatchery, +1 Missile Roach-Ravager, Lair with Roach Speed, Hydralisks, and Lurkers.",
        "adaptive": "Leans into Banelings against Zergling floods, Ravagers against entrenched Roaches, and Hydralisks or Corruptors against Spire Mutalisks.",
    },
}

_MATCHUP_NAMES_FULL: Dict[str, str] = {
    "PvT": "Protoss vs. Terran",
    "PvZ": "Protoss vs. Zerg",
    "PvP": "Protoss vs. Protoss",
    "TvZ": "Terran vs. Zerg",
    "TvP": "Terran vs. Protoss",
    "TvT": "Terran vs. Terran",
    "ZvT": "Zerg vs. Terran",
    "ZvP": "Zerg vs. Protoss",
    "ZvZ": "Zerg vs. Zerg",
}

_RACE_WORKER_NOUN: Dict[str, str] = {
    "Protoss": "Probes",
    "Terran": "SCVs",
    "Zerg": "Drones",
}

_PROXY_KIND_LABEL: Dict[str, str] = {
    "off-path-mid": "Proxy",
    "close-cannon": "Cannon Rush",
    "proxy-spine": "Proxy Spines",
    "nydus-main": "Main Nydus",
    "none": "In-Base",
}


def _tokenize_racket_sexp(src: str) -> List[Tuple[str, str]]:
    out: List[Tuple[str, str]] = []
    i, n = 0, len(src)
    while i < n:
        c = src[i]
        if c == ";":
            while i < n and src[i] != "\n":
                i += 1
        elif c == '"':
            j = i + 1
            buf: List[str] = []
            while j < n and src[j] != '"':
                if src[j] == "\\" and j + 1 < n:
                    buf.append(src[j + 1])
                    j += 2
                else:
                    buf.append(src[j])
                    j += 1
            out.append(("STR", "".join(buf)))
            i = j + 1
        elif c in "()[]":
            out.append(("(" if c in "([" else ")", c))
            i += 1
        elif c == "'":
            out.append(("QUOTE", "'"))
            i += 1
        elif c.isspace():
            i += 1
        else:
            j = i
            while j < n and not src[j].isspace() and src[j] not in '()[]";\'':
                j += 1
            out.append(("ATOM", src[i:j]))
            i = j
    return out


def _parse_racket_sexps(src: str) -> List[Any]:
    toks = _tokenize_racket_sexp(src)
    pos = [0]

    def _one() -> Any:
        if pos[0] >= len(toks):
            return None
        k, v = toks[pos[0]]
        if k == "(":
            pos[0] += 1
            lst: List[Any] = []
            while pos[0] < len(toks) and toks[pos[0]][0] != ")":
                lst.append(_one())
            if pos[0] < len(toks):
                pos[0] += 1
            return lst
        if k == "QUOTE":
            pos[0] += 1
            return ["quote", _one()]
        pos[0] += 1
        return (k, v)

    res: List[Any] = []
    while pos[0] < len(toks):
        res.append(_one())
    return res


def _sexp_val(node: Any) -> Any:
    if isinstance(node, tuple):
        return node[1]
    if isinstance(node, list) and len(node) == 2 and node[0] == "quote":
        return _sexp_val(node[1])
    return node


def _sexp_list_vals(node: Any) -> List[Any]:
    if isinstance(node, list) and len(node) == 2 and node[0] == "quote" and isinstance(node[1], list):
        return [_sexp_val(e) for e in node[1]]
    if isinstance(node, list) and node and _sexp_val(node[0]) == "list":
        return [_sexp_val(e) for e in node[1:]]
    if isinstance(node, list):
        return [_sexp_val(e) for e in node]
    return []


def _human_unit_label(sym: str, plural: bool = False) -> str:
    if plural and sym in _PLAYBOOK_UNIT_PLUR:
        return _PLAYBOOK_UNIT_PLUR[sym]
    if sym in _PLAYBOOK_UNIT_SING:
        return _PLAYBOOK_UNIT_SING[sym]
    return sym.replace("-", " ").replace("_", " ").title()


def _fmt_mmss_short(sec: float) -> str:
    s = max(0, int(round(float(sec))))
    return f"{s // 60}:{s % 60:02d}"


def _clean_cheese_title(raw: str, matchup: str) -> str:
    t = re.sub(rf"^{re.escape(matchup)}\s+", "", raw.strip())
    t = re.sub(r"\s*\([^)]*\)\s*$", "", t).strip()
    t = t.replace("Reaper-FE Fast ", "Reaper Expand ")
    t = t.replace("Reaper-FE", "Reaper Expand")
    t = t.replace(" + ", " & ")
    return t


def _format_macro_opener_steps(goals: List[Tuple[str, str, int, int, float]]) -> str:
    steps: List[str] = []
    skip_early_units = {"stalker", "zergling", "sentry", "marine"}
    for kind, sym, cnt, sup, _sec in goals:
        if sym in ("pylon", "supply-depot") and cnt >= 2:
            continue
        if sym == "overlord" and cnt >= 3:
            continue
        if sym in skip_early_units:
            continue
        if sym == "orbital-command" and cnt >= 2:
            continue
        if sym == "queen" and cnt >= 3:
            continue
        if sym in ("assimilator", "refinery", "extractor") and cnt >= 2 and len(steps) >= 6:
            continue
        lbl = _PLAYBOOK_MACRO_SHORT.get(sym, _human_unit_label(sym))
        if kind == "expand" and cnt == 3:
            lbl = f"3rd {lbl}"
        elif sym in ("assimilator", "refinery", "extractor") and cnt == 2:
            lbl = "2nd Gas"
        elif sym == "gateway" and cnt == 2:
            lbl = "2nd Gate"
        elif sym == "queen" and cnt > 1:
            lbl = f"{cnt} Queens"
        steps.append(f"{sup} {lbl}")
        if len(steps) >= 8:
            break
    return ", ".join(steps)


def _format_cheese_opener_steps(goals: List[Tuple[str, str, int, int, float]]) -> str:
    low_pri = {
        "assimilator", "refinery", "extractor", "cybernetics-core",
        "warp-gate-research", "barracks-reactor", "factory-techlab",
        "starport-techlab", "queen", "marine", "stalker",
    }
    start_syms = {"photon-cannon", "gateway", "barracks", "spine-crawler", "zergling"}
    by_sym: Dict[str, Dict[str, Any]] = {}
    for kind, sym, cnt, sup, sec in goals:
        if sym in ("pylon", "supply-depot", "overlord", "orbital-command"):
            continue
        if sym not in by_sym:
            by_sym[sym] = {
                "first_sec": sec,
                "last_sec": sec,
                "max_cnt": cnt,
                "kind": kind,
                "sym": sym,
            }
        else:
            by_sym[sym]["last_sec"] = sec
            by_sym[sym]["max_cnt"] = max(by_sym[sym]["max_cnt"], cnt)

    beats: List[Tuple[float, Dict[str, Any]]] = []
    for sym, info in by_sym.items():
        if sym == "gateway" and info["max_cnt"] >= 6:
            t_use = info["last_sec"]
        elif sym in start_syms and info["first_sec"] <= 95.0:
            t_use = info["first_sec"]
        else:
            t_use = info["last_sec"]
        beats.append((t_use, info))
    beats.sort(key=lambda x: x[0])

    while len(beats) > 6:
        drop_idx = next(
            (
                idx
                for idx, (_, inf) in enumerate(beats)
                if inf["sym"] in low_pri
                and not (inf["sym"] in ("extractor", "assimilator", "refinery") and inf["first_sec"] <= 30.0)
            ),
            None,
        )
        if drop_idx is None:
            drop_idx = next(
                (idx for idx, (_, inf) in enumerate(beats) if inf["sym"] in ("hatchery", "nexus", "command-center")),
                len(beats) - 2,
            )
        beats.pop(drop_idx)

    parts: List[str] = []
    for t_use, info in beats:
        sym = str(info["sym"])
        cnt = int(info["max_cnt"])
        t_first = _fmt_mmss_short(info["first_sec"])
        t_last = _fmt_mmss_short(info["last_sec"])
        ts = _fmt_mmss_short(t_use)
        span_s = float(info["last_sec"]) - float(info["first_sec"])
        if sym in start_syms and cnt > 1 and t_first != t_last and info["first_sec"] <= 95.0 and span_s <= 80.0:
            ts_disp = f"{t_first}–{t_last}"
        else:
            ts_disp = ts
        if sym in ("hatchery", "nexus", "command-center"):
            ord_s = "2nd" if cnt == 2 else ("3rd" if cnt == 3 else f"{cnt}th")
            parts.append(f"{ord_s} {_human_unit_label(sym)} ({ts_disp})")
        elif sym in ("assimilator", "refinery", "extractor"):
            parts.append(("Double Gas" if cnt >= 2 else "Gas") + f" ({ts_disp})")
        elif cnt > 1:
            parts.append(f"{cnt} {_human_unit_label(sym, plural=True)} ({ts_disp})")
        else:
            parts.append(f"{_human_unit_label(sym)} ({ts_disp})")
    return " → ".join(parts)


def load_playbooks_and_cheese(repo_dir: Path) -> Dict[str, Any]:
    """Dynamically parse all 9 macro build orders and all 18 Version C cheese specs from Racket sources."""
    bo_dir = repo_dir / "lib" / "build-orders"
    macro_by_mu: Dict[str, Dict[str, Any]] = {}
    cheese_by_mu: Dict[str, List[Dict[str, Any]]] = {}

    if not bo_dir.is_dir():
        return {"macro": macro_by_mu, "cheese": cheese_by_mu, "total_cheese": 0}

    # 1. Parse the 9 macro build-order specs
    def _find_bo_spec(node: Any) -> Optional[List[Any]]:
        if isinstance(node, list) and node:
            if _sexp_val(node[0]) == "build-order-spec":
                return node
            for ch in node:
                found = _find_bo_spec(ch)
                if found is not None:
                    return found
        return None

    for fn in sorted(bo_dir.glob("*.rkt")):
        if fn.name == "cheese.rkt" or fn.name.endswith("-tech-tree.rkt"):
            continue
        try:
            forms = _parse_racket_sexps(fn.read_text(encoding="utf-8"))
        except Exception:
            continue
        for form in forms:
            bo = _find_bo_spec(form)
            if not bo or len(bo) < 7:
                continue
            mu = str(_sexp_val(bo[1]))
            race = str(_sexp_val(bo[2]))
            title = str(_sexp_val(bo[3])).strip()
            desc = str(_sexp_val(bo[5])).strip()
            goals: List[Tuple[str, str, int, int, float]] = []
            if isinstance(bo[6], list):
                for g in bo[6][1:]:
                    if isinstance(g, list) and len(g) >= 7 and _sexp_val(g[0]) == "pro-bo-goal":
                        goals.append((
                            str(_sexp_val(g[1])),
                            str(_sexp_val(g[2])),
                            int(float(_sexp_val(g[3]))),
                            int(float(_sexp_val(g[4]))),
                            float(_sexp_val(g[6])),
                        ))
            branch = _PLAYBOOK_ADAPTIVE_BRANCHES.get(mu, {})
            macro_by_mu[mu] = {
                "matchup": mu,
                "race": race,
                "title": title,
                "desc": desc,
                "opener": _format_macro_opener_steps(goals),
                "midgame": branch.get("midgame", desc),
                "adaptive": branch.get("adaptive", ""),
            }

    # 2. Parse all 18 Version C cheese specs, matchup order, Random pool, and follow-up plans
    cheese_path = bo_dir / "cheese.rkt"
    specs_by_var: Dict[str, Dict[str, Any]] = {}
    order_by_mu: Dict[str, List[str]] = {}
    rand_by_mu: Dict[str, set] = {}
    rand_vs_unk_vars: Dict[str, List[str]] = {}
    followups_by_id: Dict[str, Dict[str, Any]] = {}

    if cheese_path.is_file():
        try:
            cforms = _parse_racket_sexps(cheese_path.read_text(encoding="utf-8"))
        except Exception:
            cforms = []
        for f in cforms:
            if not isinstance(f, list) or len(f) < 3 or _sexp_val(f[0]) != "define":
                continue
            vname = str(_sexp_val(f[1]))
            body = f[2]
            if isinstance(body, list) and len(body) >= 15 and _sexp_val(body[0]) == "cheese-build-spec":
                cid = str(_sexp_val(body[1]))
                mu = str(_sexp_val(body[2]))
                race = str(_sexp_val(body[3]))
                bo = body[4]
                raw_title = str(_sexp_val(bo[3])) if isinstance(bo, list) and len(bo) > 3 else ""
                wcap = int(float(_sexp_val(body[5])))
                mbases = int(float(_sexp_val(body[6])))
                pkind = str(_sexp_val(body[7]))
                hit = body[11]
                hit_sup = int(float(_sexp_val(hit[1]))) if isinstance(hit, list) and len(hit) > 1 else 0
                hit_sec = float(_sexp_val(hit[2])) if isinstance(hit, list) and len(hit) > 2 else 0.0
                pull = int(float(_sexp_val(body[12])))
                fb_sec = float(_sexp_val(body[13]))
                c_goals: List[Tuple[str, str, int, int, float]] = []
                if isinstance(bo, list) and len(bo) > 6 and isinstance(bo[6], list):
                    for g in bo[6][1:]:
                        if isinstance(g, list) and len(g) >= 7 and _sexp_val(g[0]) == "pro-bo-goal":
                            c_goals.append((
                                str(_sexp_val(g[1])),
                                str(_sexp_val(g[2])),
                                int(float(_sexp_val(g[3]))),
                                int(float(_sexp_val(g[4]))),
                                float(_sexp_val(g[6])),
                            ))
                specs_by_var[vname] = {
                    "id": cid,
                    "matchup": mu,
                    "race": race,
                    "title": _clean_cheese_title(raw_title, mu),
                    "worker_cap": wcap,
                    "max_bases": mbases,
                    "proxy_label": _PROXY_KIND_LABEL.get(pkind, "Proxy"),
                    "hit_supply": hit_sup,
                    "hit_mmss": _fmt_mmss_short(hit_sec),
                    "pull_workers": pull,
                    "fallback_mmss": _fmt_mmss_short(fb_sec),
                    "steps": _format_cheese_opener_steps(c_goals),
                }
            elif vname == "CHEESE-PROFILES-BY-MATCHUP" and isinstance(body, list):
                items = body[1:]
                for idx in range(0, len(items) - 1, 2):
                    order_by_mu[str(_sexp_val(items[idx]))] = [str(v) for v in _sexp_list_vals(items[idx + 1])]
            elif vname == "RANDOM-CHEESE-PROFILES-BY-MATCHUP" and isinstance(body, list):
                items = body[1:]
                for idx in range(0, len(items) - 1, 2):
                    rand_by_mu[str(_sexp_val(items[idx]))] = {str(v) for v in _sexp_list_vals(items[idx + 1])}
            elif vname == "RANDOM-VS-UNKNOWN-CHEESE-BY-RACE" and isinstance(body, list):
                items = body[1:]
                for idx in range(0, len(items) - 1, 2):
                    rand_vs_unk_vars[str(_sexp_val(items[idx]))] = [str(v) for v in _sexp_list_vals(items[idx + 1])]
            elif vname == "CHEESE-FOLLOWUP-PLANS-BY-ID" and isinstance(body, list):
                items = body[1:]
                for idx in range(0, len(items) - 1, 2):
                    cid = str(_sexp_val(items[idx]))
                    plan = items[idx + 1]
                    if not isinstance(plan, list):
                        continue
                    kv: Dict[str, Any] = {}
                    j = 1
                    while j < len(plan) - 1:
                        k = _sexp_val(plan[j])
                        if isinstance(k, str) and k.startswith("#:"):
                            kv[k[2:]] = plan[j + 1]
                            j += 2
                        else:
                            j += 1
                    army = [_human_unit_label(str(u)) for u in _sexp_list_vals(kv.get("army-comp"))]
                    tech = [_human_unit_label(str(u)) for u in _sexp_list_vals(kv.get("tech-upgrades"))]
                    followups_by_id[cid] = {
                        "max_bases": int(float(_sexp_val(kv.get("max-bases", ("ATOM", "2"))))),
                        "worker_cap": int(float(_sexp_val(kv.get("worker-cap", ("ATOM", "42"))))),
                        "edge_mmss": _fmt_mmss_short(float(_sexp_val(kv.get("edge-sec", ("ATOM", "210"))))),
                        "held_mmss": _fmt_mmss_short(float(_sexp_val(kv.get("held-sec", ("ATOM", "260"))))),
                        "army": army[:4],
                        "tech": tech[:2],
                    }

    total_cheese = 0
    random_pool_count = 0
    random_excluded: List[str] = []
    for mu, var_list in order_by_mu.items():
        rset = rand_by_mu.get(mu, set())
        entries: List[Dict[str, Any]] = []
        for idx, vn in enumerate(var_list):
            sp = specs_by_var.get(vn)
            if not sp:
                continue
            item = dict(sp)
            item["role"] = "Primary" if idx == 0 else "Secondary"
            in_rand = vn in rset
            item["in_random_pool"] = in_rand
            if in_rand:
                random_pool_count += 1
            else:
                random_excluded.append(sp["title"])
            fu = followups_by_id.get(sp["id"])
            if fu:
                wnoun = _RACE_WORKER_NOUN.get(sp["race"], "workers")
                army_str = ", ".join(fu["army"])
                tech_str = " & ".join(fu["tech"])
                tech_tail = f" with {tech_str}" if tech_str else ""
                item["followup_text"] = (
                    f"If held ({fu['edge_mmss']}–{fu['held_mmss']}): expand to {fu['max_bases']} bases "
                    f"({fu['worker_cap']} {wnoun}) into {army_str}{tech_tail}."
                )
            else:
                item["followup_text"] = f"Releases to standard macro around {sp['fallback_mmss']}."
            entries.append(item)
            total_cheese += 1
        cheese_by_mu[mu] = entries

    random_vs_unknown: Dict[str, str] = {}
    for rkey, vlist in rand_vs_unk_vars.items():
        if vlist and vlist[0] in specs_by_var:
            random_vs_unknown[rkey] = specs_by_var[vlist[0]]["title"]

    return {
        "macro": macro_by_mu,
        "cheese": cheese_by_mu,
        "total_cheese": total_cheese,
        "random_pool_count": random_pool_count,
        "random_excluded": random_excluded,
        "random_vs_unknown": random_vs_unknown,
    }


def _fmt_fleet_div_range(bots: List[Dict[str, Any]], fallback: str) -> str:
    divs = sorted({int(b["division"]) for b in bots if b.get("division")})
    if len(divs) > 1:
        return f"Division {divs[0]}–{divs[-1]}"
    if len(divs) == 1:
        return f"Division {divs[0]}"
    return fallback


def render_playbooks_and_cheese_section(
    playbooks: Dict[str, Any],
    ai_live: Optional[Dict[str, Any]] = None,
) -> str:
    """Render the source-backed Matchup Build Orders & Version C Cheese Fleet section."""
    macro_map = playbooks.get("macro") or {}
    cheese_map = playbooks.get("cheese") or {}
    if not macro_map and not cheese_map:
        return ""

    ai = ai_live or {}
    v1_bots = ai.get("v1_bots") or []
    v2_bots = ai.get("v2_bots") or []
    vc_bots = ai.get("vc_bots") or []

    # Dynamic live fleet stat summaries
    if v1_bots:
        v1_elos = [int(b.get("elo") or 0) for b in v1_bots if b.get("elo")]
        v1_div = _fmt_fleet_div_range(v1_bots, "Division 9")
        v1_stat = f"{v1_div} · {min(v1_elos)}–{max(v1_elos)} Elo" if v1_elos else v1_div
    else:
        v1_stat = "Long-running ladder accounts"

    if v2_bots:
        v2_elos = [int(b.get("elo") or 0) for b in v2_bots if b.get("elo")]
        v2_div = _fmt_fleet_div_range(v2_bots, "Division 9")
        v2_cr = sum(int(b.get("crashes") or 0) for b in v2_bots)
        v2_cr_s = "zero crashes" if v2_cr == 0 else f"{v2_cr} crashes"
        v2_stat = f"{v2_div} · {min(v2_elos)}–{max(v2_elos)} Elo · {v2_cr_s}" if v2_elos else v2_div
    else:
        v2_stat = "Current-season ladder accounts"

    if vc_bots:
        vc_elos = [int(b.get("elo") or 0) for b in vc_bots if b.get("elo")]
        vc_div = _fmt_fleet_div_range(vc_bots, "Division 6")
        vc_w = sum(int(b.get("w") or 0) or int(b.get("rp_w") or 0) for b in vc_bots)
        vc_l = sum(int(b.get("l") or 0) or int(b.get("rp_l") or 0) for b in vc_bots)
        vc_t = sum(int(b.get("t") or 0) or int(b.get("rp_t") or 0) for b in vc_bots)
        vc_cr = sum(int(b.get("crashes") or 0) for b in vc_bots)
        vc_rec = f"{vc_w}–{vc_l}" + (f"–{vc_t}" if vc_t else "")
        vc_cr_s = "zero crashes" if vc_cr == 0 else f"{vc_cr} crashes"
        top_vc = max(vc_bots, key=lambda b: int(b.get("elo") or 0))
        vc_stat = (
            f"{vc_div} · {min(vc_elos)}–{max(vc_elos)} Elo · {vc_rec} · {vc_cr_s}"
            if vc_elos
            else f"{vc_div} · {vc_rec}"
        )
        vc_top_tail = (
            f" Led live by {html.escape(top_vc['bot'])} at {top_vc['elo']} Elo "
            f"({int(top_vc.get('w') or 0)}–{int(top_vc.get('l') or 0)}"
            + (f"–{int(top_vc.get('t') or 0)}" if top_vc.get("t") else "")
            + ")."
        )
    else:
        vc_stat = "18 pre-6:00 pressure openings"
        vc_top_tail = ""

    race_groups: List[Tuple[str, Tuple[str, str, str]]] = [
        ("Protoss", ("PvT", "PvZ", "PvP")),
        ("Terran", ("TvZ", "TvP", "TvT")),
        ("Zerg", ("ZvT", "ZvP", "ZvZ")),
    ]

    tab_btns: List[str] = []
    race_panels: List[str] = []
    for r_idx, (race, matchups) in enumerate(race_groups):
        is_first = r_idx == 0
        act_cls = " is-active" if is_first else ""
        disp = "" if is_first else ' style="display:none;"'
        mu_sub = " · ".join(matchups)
        tab_btns.append(
            f'<button type="button" class="cat-pill{act_cls}" data-pb-race="{html.escape(race)}" '
            f'role="tab" aria-selected="{"true" if is_first else "false"}">'
            f'{html.escape(race)} <span class="pb-tab-sub">({html.escape(mu_sub)})</span></button>'
        )

        cards_html: List[str] = []
        wnoun = _RACE_WORKER_NOUN.get(race, "workers")
        for mu in matchups:
            m_spec = macro_map.get(mu)
            c_list = cheese_map.get(mu) or []
            full_name = _MATCHUP_NAMES_FULL.get(mu, mu)

            if m_spec:
                macro_pane = (
                    f'<div class="pb-macro-pane">'
                    f'<div class="pb-pane-kicker">Macro Playbook (v1 &amp; v2)</div>'
                    f'<h4 class="pb-build-title">{html.escape(m_spec["title"])}</h4>'
                    f'<div class="pb-opener-line"><span class="pb-label">Opener:</span> {html.escape(m_spec["opener"])}</div>'
                    f'<p class="pb-body-line"><span class="pb-label">Core army:</span> {html.escape(m_spec["midgame"])}</p>'
                    f'<p class="pb-body-line"><span class="pb-label">Adaptive switch:</span> {html.escape(m_spec["adaptive"])}</p>'
                    f'</div>'
                )
            else:
                macro_pane = ""

            cheese_items: List[str] = []
            for ch in c_list:
                role_cls = "pb-badge-pri" if ch["role"] == "Primary" else "pb-badge-sec"
                rand_badge = (
                    '<span class="pb-badge pb-badge-rand" title="Included in Mothman-XC hidden-race Random pool">Random Pool</span>'
                    if ch.get("in_random_pool")
                    else ""
                )
                bases_lbl = "1 Base" if ch["max_bases"] == 1 else f"{ch['max_bases']} Bases"
                meta_bits = [
                    f"Cap: {ch['worker_cap']} {wnoun}",
                    f"Hit: ~{ch['hit_mmss']}",
                    bases_lbl,
                    ch["proxy_label"],
                ]
                if ch.get("pull_workers", 0) > 0:
                    w_sing = wnoun[:-1] if wnoun.endswith("s") else wnoun
                    meta_bits.append(f"+{ch['pull_workers']} {w_sing} pull")
                meta_html = "".join(f'<span class="pb-meta-chip">{html.escape(b)}</span>' for b in meta_bits)
                cheese_items.append(
                    f'<div class="pb-cheese-item">'
                    f'<div class="pb-cheese-top">'
                    f'<span class="pb-badge {role_cls}">{html.escape(ch["role"])}</span>'
                    f'{rand_badge}'
                    f'<strong class="pb-cheese-title">{html.escape(ch["title"])}</strong>'
                    f'</div>'
                    f'<div class="pb-meta-row">{meta_html}</div>'
                    f'<div class="pb-cheese-steps">{html.escape(ch["steps"])}</div>'
                    f'<p class="pb-cheese-fu">{html.escape(ch["followup_text"])}</p>'
                    f'</div>'
                )

            cheese_pane = (
                f'<div class="pb-cheese-pane">'
                f'<div class="pb-pane-kicker">Version C Cheese Profiles (Primary &amp; Secondary)</div>'
                f'<div class="pb-cheese-stack">{"".join(cheese_items)}</div>'
                f'</div>'
            )

            cards_html.append(
                f'<article class="pb-matchup-card">'
                f'<div class="pb-card-head">'
                f'<div class="pb-card-title-row">'
                f'<span class="pb-mu-pill">{html.escape(mu)}</span>'
                f'<h3>{html.escape(full_name)}</h3>'
                f'</div>'
                f'<span class="pb-card-count">1 Macro · {len(c_list)} Cheese Profiles</span>'
                f'</div>'
                f'<div class="pb-card-grid">{macro_pane}{cheese_pane}</div>'
                f'</article>'
            )

        race_panels.append(
            f'<div class="pb-race-panel" data-pb-panel="{html.escape(race)}"{disp}>'
            f'{"".join(cards_html)}'
            f'</div>'
        )

    rand_vs_unk = playbooks.get("random_vs_unknown") or {}
    rand_pool_n = int(playbooks.get("random_pool_count") or 14)
    total_cheese_n = int(playbooks.get("total_cheese") or 18)
    z_unk = rand_vs_unk.get("Zerg", "13/12 Gas-Pool Speedling-Baneling All-In")
    t_unk = rand_vs_unk.get("Terran", "17-SCV Proxy 2-Rax Marine-Bunker Rush")
    p_unk = rand_vs_unk.get("Protoss", "22-Probe Proxy Stargate Void Ray & Shield Battery All-In")
    rand_excl = playbooks.get("random_excluded") or []
    excl_short_map = {
        "42-Drone 3-Hatch Queen-Speedling Nydus All-In": "42-Drone Nydus",
        "Reaper Expand Reactor-Hellion & Banshee Timing": "Reaper Expand Hellion-Banshee",
        "1-Base 1-1-1 Marine-Tank-Viking Containment Push": "1-Base 1-1-1 Tank",
        "16-Probe Gasless Proxy 4-Gate Zealot All-In": "Proxy 4-Gate Zealot into sealed Terran walls",
    }
    excl_labels = [excl_short_map.get(t, t) for t in rand_excl]
    if len(excl_labels) > 1:
        excl_phrase = ", ".join(excl_labels[:-1]) + ", and " + excl_labels[-1]
    elif excl_labels:
        excl_phrase = excl_labels[0]
    else:
        excl_phrase = "42-Drone Nydus and Proxy 4-Gate Zealot into sealed Terran walls"

    return f"""
<section class="section-rule wide-col" id="playbooks-section" aria-labelledby="playbooks-heading">
  <div class="section-head">
    <h2 id="playbooks-heading" class="section-kicker">Matchup Build Orders &amp; Version C Cheese Fleet</h2>
    <p class="section-intro">
      All twelve Mothman ladder accounts share the same Racket engine with two strategic modes: nine standard macro build orders for our v1 and v2 bots, and eighteen pre-6:00 early-pressure playbooks for our four Version C cheese bots. Every opener, worker cap, hit timing, and fallback transition below is parsed straight from the bot's live build-order definitions.
    </p>
  </div>

  <div class="fleet-grid" aria-label="Three live AI Arena fleets">
    <div class="fleet-card">
      <div class="fleet-head">
        <span class="fleet-title">Long-Running Macro (v1)</span>
        <span class="fleet-stat">{html.escape(v1_stat)}</span>
      </div>
      <p>Mothman-P, Mothman-T, Mothman-Z, and Mothman-X play the nine macro openings below with full mid-game and late-game counter switches across our longest-running ladder history. <a href="#standings-heading">View standings ↑</a></p>
    </div>
    <div class="fleet-card">
      <div class="fleet-head">
        <span class="fleet-title">Current-Season Macro (v2)</span>
        <span class="fleet-stat">{html.escape(v2_stat)}</span>
      </div>
      <p>Mothman-P2, Mothman-T2, Mothman-Z2, and Mothman-X2 run the identical macro build orders on clean current-season accounts so rating movement reflects recent builds without older crash history.</p>
    </div>
    <div class="fleet-card fleet-card-accent">
      <div class="fleet-head">
        <span class="fleet-title">Early-Pressure Cheese (Version C)</span>
        <span class="fleet-stat">{html.escape(vc_stat)}</span>
      </div>
      <p>Mothman-PC, Mothman-TC, Mothman-ZC, and Mothman-XC rotate two pre-6:00 pressure openings per matchup (18 profiles total), with Mothman-XC focused on fast hidden-race openings that punish late scouts.{vc_top_tail} <a href="#standings-heading">Live rows ↑</a></p>
    </div>
  </div>

  <p class="table-note" style="margin:0.55rem 0 1.05rem;">
    <strong>Reactive macro fallbacks &amp; Release #29 Version C recovery:</strong> Each Version C profile carries a state-driven follow-up plan so a held rush expands cleanly onto 2 or 3 bases instead of stalling on one base. Release #29 restored the gasless 16-Probe Proxy 4-Gate Zealot timing, added cheese cancel cooldowns, unified cloaked-unit detection across all fleets, and tightened Cannon Rush abort guards.
  </p>

  <div class="interactive-panel pb-explorer">
    <div class="pb-toolbar">
      <div class="cat-pills" role="tablist" aria-label="Select race playbook" style="margin-bottom:0;">
        {"".join(tab_btns)}
      </div>
      <span class="pb-legend"><strong>Random Pool</strong> marks fast hidden-race openers used by Mothman-XC.</span>
    </div>
    {"".join(race_panels)}
  </div>

  <div class="eval-subsection rand-mod-wrap" id="vs-random-strategy">
    <h3>Versus Random &amp; Playing as Random</h3>
    <p class="prose-tight">
      When an opponent queues as Random, Mothman tightens scouting, wall placement, opening safety, and cloak reserves until the enemy race is confirmed, while our own Random cheese account (Mothman-XC) leans into fast hidden-race pressure.
    </p>
    <div class="rand-mod-grid">
      <article class="rand-mod-card">
        <div class="pb-pane-kicker">Scouting &amp; Wall Geometry</div>
        <h4>13–14 Supply Worker Scout &amp; Main-Ramp Wall Lock</h4>
        <ul class="rand-mod-list">
          <li><strong>Early worker scout:</strong> Against known races, Protoss scouts on Gateway #1 (16–17 supply) and Terran scouts on Barracks #1 (skipping the early SCV scout in TvT so Reaper #1 scouts). Versus Random, both switch immediately to a <strong>13–14 supply (~8s) worker scout</strong> to reveal the enemy race before wall, gas, or expansion commitments; Zerg keeps scouting with Overlords #1 and #2.</li>
          <li><strong>Main-ramp wall lock:</strong> Against known Zerg, Protoss walls the natural choke. Versus Random, Protoss locks onto a <strong>main-ramp wall</strong> (even if the opponent later reveals as Zerg) so blind 2-Gate, Proxy Reaper, or Cannon openings cannot punish an exposed natural; Terran keeps its tight main-ramp wall.</li>
        </ul>
      </article>
      <article class="rand-mod-card">
        <div class="pb-pane-kicker">Safe Macro Defaults (Until Scouted)</div>
        <h4>Race-Agnostic Openers With Dynamic Pivot</h4>
        <ul class="rand-mod-list">
          <li><strong>Protoss vs. Random:</strong> Opens <strong>2-Gate Cyber Expand</strong> (the PvP opener) on the main ramp with an early 18-supply second gas instead of a greedy 19-Nexus Fast Expand.</li>
          <li><strong>Terran vs. Random:</strong> Opens <strong>Reaper Fast Expand into 1-1-1</strong> (the TvZ opener) so the first Reaper safely scouts race and early tech.</li>
          <li><strong>Zerg vs. Random:</strong> Opens <strong>16-Hatch Macro</strong> (the ZvT opener) with early Queens and Overlord vision.</li>
        </ul>
        <p class="rand-mod-foot">Once our scout spots an enemy unit or structure, all three races pivot straight into the revealed matchup's build order and counter matrix.</p>
      </article>
      <article class="rand-mod-card">
        <div class="pb-pane-kicker">Posture, Proxy Checks &amp; Cloak Safety</div>
        <h4>Defensive Proxy Posture &amp; Proactive Scan Reserves</h4>
        <ul class="rand-mod-list">
          <li><strong>Proxy-defense posture:</strong> Initial situational posture defaults to proxy and all-in defense, with missing-production checks before 2:15, lateral 28-tile off-path proxy scans, and early static defense readiness.</li>
          <li><strong>Terran cloak reserves:</strong> Unrevealed Random is treated like Protoss for Dark Templar risk, so Terran reserves <strong>100 energy on Orbital Commands</strong> for proactive Scanner Sweeps from 4:00 (on two Orbitals) or 5:00 (on one Orbital) until confirmed non-Protoss.</li>
          <li><strong>Flexible off-path proxies:</strong> When attacking off-path against Random, proxy compositions switch to versatile lines: Barracks/Factory Reaper-Cyclone (Terran), Gateway/Stargate Oracle (Protoss), and Roach-Ravager (Zerg).</li>
        </ul>
      </article>
      <article class="rand-mod-card rand-mod-card-accent">
        <div class="pb-pane-kicker">Version C Cheese Mode</div>
        <h4>Cheese Versus Random &amp; Playing as Random (Mothman-XC)</h4>
        <ul class="rand-mod-list">
          <li><strong>Versus Random (before 0:45 reveal):</strong> Version C defaults to race-safe early pressure until scouted: <strong>{html.escape(z_unk)}</strong> (Zerg), <strong>{html.escape(t_unk)}</strong> (Terran), and <strong>{html.escape(p_unk)}</strong> (Protoss).</li>
          <li><strong>Playing as Random (Mothman-XC):</strong> Draws strictly from its dedicated <strong>{rand_pool_n}-of-{total_cheese_n} Random Pool</strong> (badged above) of fast hidden-information openers that hit before the opponent scouts our race, and excludes slower or wall-sensitive builds ({html.escape(excl_phrase)}).</li>
        </ul>
      </article>
    </div>
  </div>
</section>
"""


def render_issues_fixed_section(
    chart_sym_svg: str,
    sym: Dict[str, Any],
    rich: Dict[str, Any],
    section_num: str = "Section 3",
) -> str:
    fw = rich["flywheel"]
    return f"""
<section class="section-rule wide-col" id="issues-section">
  <div class="section-head">
    <h2 class="section-kicker">Notable Bugs Found and Fixed</h2>
    <p class="section-intro">
      Six recurring bugs caught in replays and combat drills, what caused them in the code, and what changed after fixing them.
    </p>
  </div>

  <div class="case-grid">
    <article class="case-card case-wide">
      <div class="case-tag">Geometry &amp; Placement · Fixed in Loop 37</div>
      <h3>Losing More Often from Top-Half Spawns</h3>
      <div class="case-split">
        <div>
          <p><strong>Symptom:</strong> Bots won 16 percentage points less often when spawning north-east on Ley Lines (21.7% vs. 37.8%) and trailed by nearly 5 points across all northern spawns.</p>
          <p><strong>Root cause:</strong> Building placement and early scout offsets assumed the enemy sat roughly up and to the right, so top-half spawns walled off their own second base.</p>
          <p><strong>Fix &amp; result:</strong> Replaced compass-direction offsets with actual ground walking distances. Across {sym["post_n"]:,} local matches since Loop 37, north and south win rates leveled out ({sym["all_after_n"]:.1f}% vs. {sym["all_after_s"]:.1f}%), and recent builds split within 1 percentage point across north and south spawns.</p>
        </div>
        <figure class="figure-block" style="margin:0;">
          <div class="figure-title" style="font-size:0.98rem;">North vs. South win rate before and after fix</div>
          {chart_sym_svg}
        </figure>
      </div>
    </article>

    <article class="case-card">
      <div class="case-tag">Enemy Tech Inference · Fixed in Loop 43</div>
      <h3>Dead Zerg Buildings Triggering Anti-Air Panic</h3>
      <p><strong>Symptom:</strong> Against pure ground Zerg (Roaches and Hydralisks), Terran suddenly built 4 Starports and 13 Vikings mid-game.</p>
      <p><strong>Root cause:</strong> Destroying any Zerg building spawns short-lived Broodlings. Our tech-prerequisite table mapped Broodlings to Brood Lords and a Greater Spire, which tricked Terran into panicking against non-existent air units.</p>
      <p><strong>Fix &amp; result:</strong> Ignored Broodlings and Sentry hallucinations in tech inference. Unnecessary Viking builds dropped to zero and lifted Terran above a 1.0× overall trade ratio.</p>
    </article>

    <article class="case-card">
      <div class="case-tag">Unit Control · Fixed in Loops 43–46</div>
      <h3>Dark Templars Attacking Before Clearing Detectors</h3>
      <p><strong>Symptom:</strong> In drill p15, Dark Templars blinked straight onto a Terran Planetary Fortress while both Missile Turrets were still standing and died to splash damage. Even when they killed the turrets, surviving Dark Templars merged into visible Archons or got recalled home by their own Nexus.</p>
      <p><strong>Fix &amp; result:</strong> Dark Templars now split into two groups to destroy nearby detectors first, stay cloaked instead of merging into Archons or taking Mass Recall when no enemy detection remains, and sweep unexplored fog tiles. Drill p15 flipped from a 0.33× loss to a 1.58× win with 14 of 27 Dark Templars surviving.</p>
    </article>

    <article class="case-card">
      <div class="case-tag">Spending &amp; Production · Fixed in Loop 48</div>
      <h3>Conflicting Barracks Limits Freezing Terran Production</h3>
      <p><strong>Symptom:</strong> In Terran mirrors and three benchmark games, Terran stopped building units for several seconds at a time while sitting on unspent minerals.</p>
      <p><strong>Root cause:</strong> The spending queue scheduled a 5th or 7th Barracks on three bases, while the build executor enforced an older cap of two Barracks per Command Center and quietly dropped the order every frame.</p>
      <p><strong>Fix &amp; result:</strong> Matched the executor's facility cap (up to 8) to the spending queue and added a unit test verifying that both modules agree on every building limit.</p>
    </article>

    <article class="case-card">
      <div class="case-tag">Testing Workflow · Shipped in Loop 48</div>
      <h3>Running a 2-Minute Check Before the 30-Minute Benchmark</h3>
      <p><strong>Symptom:</strong> Six of seven held builds lost their 2-minute head-to-head match against the live bot, yet our test script ran the 31-minute, 84-game benchmark first and wasted {fw['total_wasted_min']} minutes of simulation.</p>
      <p><strong>Fix &amp; result:</strong> Moved the 2-minute head-to-head gate and targeted combat drills ahead of the full 84-game benchmark, and added a warning whenever the same rule gets tweaked repeatedly across consecutive runs.</p>
    </article>

    <article class="case-card case-wide">
      <div class="case-tag">StarCraft II 5.0.14 Protocol &amp; Regression Hygiene · Loops 50–57</div>
      <h3>Stale Ability IDs and Stacked Macro Locks</h3>
      <p><strong>Symptom:</strong> Several high-tech abilities silently failed on patch 5.0.14 (Baneling morph 80 vs. 4121, Raven Auto-Turret 349 vs. 1764, Overseer Oversight 3745 vs. 3743, Microbial Shroud 2545 vs. 4111), and stacking macro escrow locks across Loops 52–55 dragged win rates down despite head-to-head gains.</p>
      <p><strong>Fix &amp; result:</strong> Updated all 5.0.14 ability IDs with dynamic upgrade checks, then rebased cleanly onto Build 51 keeping only verified zero-downside fixes (Supply Depot lowering, Overseer cap, Stalker-before-Adept priority, and Spore cancel guard) for Release #10.</p>
    </article>
  </div>
  {render_economy_stalls_history_details()}
</section>
"""


INTERACTIVE_SECTIONS_CSS = """
/* Structured Section Headers */
.section-head { max-width: 720px; margin-bottom: 1.35rem; }
.section-num {
  font-size: 0.74rem;
  font-weight: 600;
  text-transform: uppercase;
  letter-spacing: 0.08em;
  color: var(--accent);
  margin: 0 0 0.25rem;
}
.section-intro { font-size: 0.98rem; color: var(--ink-2); margin: 0; line-height: 1.58; }
.prose-tight { max-width: 700px; font-size: 0.95rem; margin: 0 0 0.9rem; line-height: 1.58; }

/* Quick Section Jump Bar */
.jump-bar {
  display: flex;
  flex-wrap: wrap;
  gap: 0.45rem 0.95rem;
  margin-top: 0.95rem;
  font-size: 0.88rem;
}
.jump-bar a { color: var(--ink-2); text-decoration: none; border-bottom: 1px solid var(--border); padding-bottom: 1px; }
.jump-bar a:hover { color: var(--accent); border-bottom-color: var(--accent); }

/* Interactive Panels & Detail Drawers */
.interactive-panel {
  background: var(--surface);
  border-radius: 10px;
  padding: 1.25rem;
  margin-bottom: 1.4rem;
}
/* Interactive SVG Diagrams & Walkthroughs */
.diagram-stage {
  background: #FFFFFF;
  border: 1px solid var(--border);
  border-radius: 10px;
  padding: 0.75rem 0.65rem;
  overflow-x: auto;
  -webkit-overflow-scrolling: touch;
}
.diagram-svg {
  width: 100%;
  height: auto;
  display: block;
  font-family: var(--sans);
}
.svg-node { cursor: pointer; outline: none; transition: opacity 0.18s ease; }
.svg-node .node-bg {
  fill: #FAF9F5;
  stroke: #D6D2C6;
  stroke-width: 1.5;
  transition: stroke 0.15s, fill 0.15s, stroke-width 0.15s;
}
.svg-node .node-bg-accent {
  fill: #FDF4F0;
  stroke: #DFB5A5;
  stroke-width: 1.5;
  transition: stroke 0.15s, fill 0.15s, stroke-width 0.15s;
}
.svg-node .node-bg-fw {
  fill: #FDF4F0;
  stroke: #C4633E;
  stroke-width: 1.8;
  stroke-dasharray: 5,3;
  transition: stroke 0.15s, fill 0.15s;
}
.svg-node .node-bg-dark {
  fill: #262522;
  stroke: #262522;
  stroke-width: 1.5;
  transition: stroke 0.15s, stroke-width 0.15s;
}
.svg-node:hover .node-bg,
.svg-node:hover .node-bg-accent,
.svg-node:hover .node-bg-fw { stroke: #C4633E; }
.svg-node.is-active .node-bg,
.svg-node.is-active .node-bg-accent,
.svg-node.is-active .node-bg-fw {
  fill: #FFFFFF;
  stroke: #C4633E;
  stroke-width: 2.6;
}
.svg-node.is-active .node-bg-dark {
  stroke: #C4633E;
  stroke-width: 2.8;
}
.svg-node.is-dim { opacity: 0.34; }
.node-title { fill: #141413; font-size: 13px; font-weight: 600; }
.node-sub { fill: #5E5D59; font-size: 11px; }
.node-kicker-fw { fill: #C4633E; font-size: 10px; font-weight: 700; letter-spacing: 0.06em; }

.walk-bar {
  display: flex;
  flex-wrap: wrap;
  gap: 0.42rem;
  margin-bottom: 0.8rem;
}
.walk-steps {
  margin: 0.45rem 0 0;
  padding-left: 1.25rem;
  font-size: 0.92rem;
  color: var(--ink-2);
  line-height: 1.56;
}
.walk-steps li { margin: 0.45rem 0; }
.detail-badge {
  font-size: 0.75rem;
  font-weight: 600;
  color: var(--accent);
  background: #FDF4F0;
  border: 1px solid #EBD1C6;
  border-radius: 999px;
  padding: 0.15rem 0.6rem;
  white-space: nowrap;
}
.explain-grid {
  display: grid;
  grid-template-columns: repeat(2, minmax(0, 1fr));
  gap: 0.85rem 1.35rem;
  margin-bottom: 0.5rem;
}

.detail-drawer {
  margin-top: 0.95rem;
  background: #FFFFFF;
  border: 1px solid var(--border);
  border-radius: 8px;
  padding: 1rem 1.15rem;
}
.detail-top-row {
  display: flex;
  justify-content: space-between;
  align-items: baseline;
  gap: 0.75rem;
  flex-wrap: wrap;
  margin-bottom: 0.45rem;
}
.detail-title { font-family: var(--serif); font-size: 1.08rem; font-weight: 600; color: var(--ink); }
.detail-file { font-family: var(--mono); font-size: 0.76rem; color: var(--muted); }
.detail-body { font-size: 0.92rem; color: var(--ink-2); margin: 0 0 0.65rem; line-height: 1.56; }
.detail-metric {
  font-size: 0.84rem;
  font-weight: 500;
  color: var(--ink);
  background: var(--surface);
  padding: 0.45rem 0.7rem;
  border-radius: 6px;
  border-left: 3px solid var(--accent);
}
.compact-list { margin: 0.35rem 0 0.75rem; padding-left: 1.2rem; font-size: 0.89rem; color: var(--ink-2); }
.compact-list li { margin: 0.25rem 0; line-height: 1.48; }

.subsys-grid {
  display: grid;
  grid-template-columns: repeat(2, minmax(0, 1fr));
  gap: 1rem;
  margin-top: 1.15rem;
}
.subsys-card {
  background: var(--surface);
  border-radius: 8px;
  padding: 1rem 1.1rem;
}
.subsys-card h3 { margin: 0 0 0.4rem; font-size: 1.02rem; }
.subsys-card p { font-size: 0.89rem; margin: 0 0 0.65rem; line-height: 1.52; }
.mini-stat {
  font-size: 0.82rem;
  color: var(--ink-2);
  border-top: 1px solid var(--border);
  padding-top: 0.5rem;
}

/* Interactive Category & Matchup Pills */
.cat-pills, .race-toggle {
  display: flex;
  flex-wrap: wrap;
  gap: 0.42rem;
}
.race-toggle { margin-bottom: 0.85rem; }
.cat-pill {
  background: var(--bg);
  border: 1px solid var(--border);
  border-radius: 6px;
  padding: 0.36rem 0.68rem;
  font-family: var(--sans);
  font-size: 0.83rem;
  font-weight: 500;
  color: var(--ink-2);
  cursor: pointer;
}
.cat-pill:hover { border-color: var(--accent); color: var(--ink); }
.cat-pill.is-active {
  background: var(--accent);
  border-color: var(--accent);
  color: #FFFFFF;
}
.cat-pill .pill-n { font-size: 0.76rem; opacity: 0.75; margin-left: 0.2rem; }

.metric-strip {
  display: grid;
  grid-template-columns: repeat(3, minmax(0, 1fr));
  gap: 0.55rem;
  margin: 0.55rem 0 0.85rem;
}
.metric-strip-2 {
  grid-template-columns: repeat(2, minmax(0, 1fr));
}
.m-chip {
  background: var(--surface);
  border-radius: 6px;
  padding: 0.5rem 0.65rem;
  display: flex;
  flex-direction: column;
  gap: 0.12rem;
}
.m-lbl { font-size: 0.72rem; text-transform: uppercase; letter-spacing: 0.04em; color: var(--muted); }
.m-chip strong { font-size: 0.9rem; color: var(--ink); font-variant-numeric: tabular-nums; }
.mu-two-col {
  display: grid;
  grid-template-columns: repeat(2, minmax(0, 1fr));
  gap: 0.85rem 1.25rem;
}
.mini-kicker {
  font-size: 0.76rem;
  font-weight: 600;
  text-transform: uppercase;
  letter-spacing: 0.05em;
  color: var(--muted);
  margin-bottom: 0.25rem;
}

.eval-subsection { margin-top: 2rem; }
.eval-subsection h3 { margin: 0 0 0.45rem; font-size: 1.12rem; }
.charts-pair {
  display: grid;
  grid-template-columns: repeat(2, minmax(0, 1fr));
  gap: 1.15rem;
}

/* Opening Build Order & Histograms + Base Layout Photos */
.bo-box {
  background: var(--surface);
  border-radius: 8px;
  padding: 0.75rem 0.85rem;
  margin: 0.75rem 0;
}
.bo-header {
  display: flex;
  justify-content: space-between;
  align-items: center;
  flex-wrap: wrap;
  gap: 0.45rem 0.75rem;
  margin-bottom: 0.55rem;
}
.style-chips { display: flex; flex-wrap: wrap; gap: 0.35rem; }
.style-chip {
  font-size: 0.76rem;
  font-weight: 600;
  color: var(--ink);
  background: #FFFFFF;
  border: 1px solid var(--border);
  border-radius: 999px;
  padding: 0.14rem 0.55rem;
}
.bo-strip {
  display: grid;
  grid-template-columns: repeat(auto-fit, minmax(112px, 1fr));
  gap: 0.45rem;
}
.bo-step {
  background: #FFFFFF;
  border: 1px solid var(--border);
  border-radius: 6px;
  padding: 0.42rem 0.52rem;
  display: flex;
  flex-direction: column;
  gap: 0.08rem;
}
.bo-time { font-family: var(--mono); font-size: 0.7rem; color: var(--accent); font-weight: 600; }
.bo-step strong { font-size: 0.84rem; color: var(--ink); line-height: 1.25; }
.bo-pct { font-size: 0.71rem; color: var(--muted); }
.hist-pair {
  display: grid;
  grid-template-columns: repeat(2, minmax(0, 1fr));
  gap: 0.85rem;
  margin-top: 0.65rem;
}
.hist-card {
  background: var(--surface);
  border-radius: 8px;
  padding: 0.75rem 0.85rem 0.6rem;
}
.hist-foot {
  font-size: 0.78rem;
  color: var(--muted);
  margin-top: 0.25rem;
  font-variant-numeric: tabular-nums;
}
.base-layout-photo {
  border-radius: 8px;
  border: 1px solid var(--border);
  width: 100%;
  height: auto;
  display: block;
}

/* Case Study Cards */
.case-grid {
  display: grid;
  grid-template-columns: repeat(2, minmax(0, 1fr));
  gap: 1.15rem;
}
.case-card {
  background: var(--surface);
  border-radius: 10px;
  padding: 1.1rem 1.2rem;
}
.case-wide { grid-column: 1 / -1; }
.case-tag {
  font-size: 0.72rem;
  font-weight: 600;
  text-transform: uppercase;
  letter-spacing: 0.06em;
  color: var(--accent);
  margin-bottom: 0.25rem;
}
.case-card h3 { margin: 0 0 0.5rem; font-size: 1.06rem; }
.case-card p { font-size: 0.9rem; margin: 0 0 0.55rem; line-height: 1.54; }
.case-card p:last-child { margin-bottom: 0; }
.case-split {
  display: grid;
  grid-template-columns: minmax(0, 1fr) minmax(0, 1.08fr);
  gap: 1.2rem;
  align-items: start;
}

/* Current-State Cohort Strip, Arena Filters & Open Gaps */
.cohort-strip {
  display: grid;
  grid-template-columns: repeat(auto-fit, minmax(150px, 1fr));
  gap: 0.65rem;
  margin: 0.75rem 0 1.25rem;
}
.cohort-card {
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: 8px;
  padding: 0.65rem 0.78rem;
  display: flex;
  flex-direction: column;
  gap: 0.16rem;
}
.cohort-card strong {
  font-size: 1.12rem;
  color: var(--ink);
  font-variant-numeric: tabular-nums;
}
.cohort-sub {
  font-size: 0.76rem;
  color: var(--muted);
  font-variant-numeric: tabular-nums;
}
.arena-filter-bar {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 0.55rem 0.9rem;
  margin-top: 0.75rem;
  padding-top: 0.7rem;
  border-top: 1px solid var(--border);
}
.arena-filter-group {
  display: flex;
  flex-direction: row;
  flex-wrap: wrap;
  flex: 0 1 auto;
  max-width: 100%;
  min-width: 0;
  gap: 0.35rem;
}
.arena-search-input {
  flex: 1 1 220px;
  min-width: 190px;
  padding: 0.36rem 0.65rem;
  border: 1px solid var(--border);
  border-radius: 6px;
  background: #FFFFFF;
  color: var(--ink);
  font-family: var(--sans);
  font-size: 0.84rem;
}
.arena-search-input:focus {
  outline: none;
  border-color: var(--accent);
}
.meta-badges {
  display: inline-flex;
  align-items: center;
  gap: 0.35rem;
  flex-wrap: wrap;
}
.spell-badge {
  font-size: 0.7rem;
  font-weight: 600;
  border-radius: 999px;
  padding: 0.08rem 0.48rem;
  white-space: nowrap;
}
.spell-ok {
  color: #1F6E43;
  background: #E9F6EE;
  border: 1px solid #BFE3CD;
}
.spell-miss {
  color: #9A3426;
  background: #FCECE9;
  border: 1px solid #EBC4BE;
}
.sid-pill {
  font-family: var(--mono);
  font-size: 0.71rem;
  color: var(--muted);
  margin: -0.15rem 0 0.42rem;
  word-break: break-all;
}
.gaps-list {
  margin: 0.45rem 0 0;
  padding-left: 1.2rem;
  max-width: 780px;
  font-size: 0.94rem;
  color: var(--ink-2);
  line-height: 1.58;
}
.gaps-list li { margin: 0.48rem 0; }
.cohort-heading {
  display: flex;
  justify-content: space-between;
  align-items: baseline;
  flex-wrap: wrap;
  gap: 0.4rem 0.85rem;
  margin: 1.15rem 0 0.45rem;
}
.cohort-heading h3 { margin: 0; font-size: 1.06rem; }
.cohort-tag {
  font-size: 0.76rem;
  font-weight: 600;
  color: var(--muted);
  font-variant-numeric: tabular-nums;
}
.history-cta {
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: 10px;
  padding: 1rem 1.2rem;
  display: flex;
  justify-content: space-between;
  align-items: center;
  flex-wrap: wrap;
  gap: 0.75rem 1.25rem;
}
.history-cta p { margin: 0; font-size: 0.94rem; color: var(--ink-2); }
.history-cta a {
  font-weight: 600;
  color: var(--accent);
  text-decoration: none;
  border-bottom: 1px solid var(--accent);
  padding-bottom: 1px;
  white-space: nowrap;
}

/* Section 2.4 Performance Curves & Timings vs. Opponents & Pros */
.table-wrap.table-compact table { font-size: 0.82rem; }
.table-wrap.table-compact th, .table-wrap.table-compact td { padding: 0.42rem 0.48rem; white-space: nowrap; }
.site-curves-panel { padding: 1.05rem 1.15rem; max-width: 100%; min-width: 0; overflow-x: clip; }
.site-curves-toolbar {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: space-between;
  gap: 0.5rem 0.9rem;
}
.site-curves-legend {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 0.55rem 1.1rem;
  margin: 0.65rem 0 0.85rem;
  padding-top: 0.6rem;
  border-top: 1px solid var(--border);
  font-size: 0.83rem;
  color: var(--ink-2);
}
.sc-leg-item { display: inline-flex; align-items: center; gap: 0.42rem; white-space: nowrap; }
.sc-leg-line { display: inline-block; width: 20px; height: 0; border-top: 2.6px solid #C4633E; }
.sc-leg-line.m { border-top-color: #C4633E; }
.sc-leg-line.p { border-top: 2.2px dashed #3B6E9C; }
.sc-leg-line.o { border-top: 2.2px solid #7A5A8E; }
.sc-leg-band { margin-left: auto; font-size: 0.78rem; }
.site-curves-grid {
  display: grid;
  grid-template-columns: repeat(2, minmax(0, 1fr));
  gap: 0.9rem;
}
.site-curve-card {
  background: #FFFFFF;
  border: 1px solid var(--border);
  border-radius: 8px;
  padding: 0.78rem 0.9rem 0.65rem;
  display: flex;
  flex-direction: column;
  gap: 0.28rem;
  min-width: 0;
}
.site-curve-card.site-curve-span-2 { grid-column: 1 / -1; }
.site-curve-head {
  display: flex;
  align-items: baseline;
  justify-content: space-between;
  gap: 0.5rem;
}
.site-curve-title {
  font-size: 0.9rem;
  font-weight: 600;
  color: var(--ink);
}
.site-curve-badge {
  font-family: var(--mono);
  font-size: 0.72rem;
  padding: 0.1rem 0.45rem;
  border-radius: 4px;
  background: var(--surface);
  color: var(--muted);
  white-space: nowrap;
}
.site-curve-meds {
  display: flex;
  flex-wrap: wrap;
  gap: 0.4rem 0.85rem;
  font-family: var(--mono);
  font-size: 0.77rem;
  color: var(--ink-2);
}
.sc-mpill { display: inline-flex; align-items: center; gap: 0.32rem; }
.sc-dot { width: 7px; height: 7px; border-radius: 50%; display: inline-block; }
.sc-dot.m { background: #C4633E; }
.sc-dot.p { background: #3B6E9C; }
.sc-dot.o { background: #7A5A8E; }
.site-curve-svg { width: 100%; height: auto; display: block; overflow: visible; user-select: none; touch-action: pan-y; }
.site-timings-box {
  margin-top: 1.05rem;
  background: #FFFFFF;
  border: 1px solid var(--border);
  border-radius: 8px;
  padding: 0.85rem 0.95rem 0.75rem;
  max-width: 100%;
  min-width: 0;
}
.site-timings-head {
  display: flex;
  flex-wrap: wrap;
  justify-content: space-between;
  align-items: center;
  gap: 0.55rem 0.9rem;
}
.site-timings-sub { font-size: 0.82rem; color: var(--muted); margin-top: 0.12rem; }
.site-timings-wrap { width: 100%; max-width: 100%; overflow-x: auto; -webkit-overflow-scrolling: touch; }
.st-row-hit { fill: transparent; cursor: crosshair; }
.st-row-hit:hover { fill: rgba(196, 99, 62, 0.06); }
.site-curve-tooltip {
  position: fixed;
  z-index: 9999;
  pointer-events: none;
  background: #1C1B18;
  color: #FAF9F5;
  border: 1px solid rgba(255, 255, 255, 0.14);
  border-radius: 7px;
  padding: 0.5rem 0.7rem;
  font-size: 0.78rem;
  line-height: 1.42;
  box-shadow: 0 10px 26px rgba(20, 20, 19, 0.32);
  max-width: 285px;
}
.site-curve-tooltip strong { color: #FFFFFF; font-weight: 700; }
.sct-head {
  font-weight: 600;
  font-family: var(--mono);
  font-size: 0.77rem;
  border-bottom: 1px solid rgba(255, 255, 255, 0.16);
  padding-bottom: 0.22rem;
  margin-bottom: 0.28rem;
}
.sct-row {
  display: flex;
  justify-content: space-between;
  align-items: baseline;
  gap: 0.75rem;
  font-family: var(--mono);
  font-size: 0.75rem;
}
.sct-lbl { display: inline-flex; align-items: center; gap: 0.36rem; font-family: var(--sans); }
.sct-sub { font-size: 0.7rem; opacity: 0.76; margin-top: 0.2rem; }

/* 5-Tab 22-Graph Pro Comparison Observatory (Warm Editorial Light Theme) */
.obs-shell {
  display: flex;
  flex-direction: column;
  gap: 0.75rem;
  min-width: 0;
  max-width: 100%;
}
.obs-tabs {
  display: flex;
  flex-wrap: wrap;
  gap: 0.35rem;
  background: #FFFFFF;
  border: 1px solid var(--border);
  border-radius: 9px;
  padding: 0.35rem;
}
.obs-tab {
  border: 1px solid transparent;
  background: transparent;
  color: var(--ink-2);
  font-family: var(--sans);
  font-size: 0.84rem;
  font-weight: 500;
  padding: 0.42rem 0.78rem;
  border-radius: 6px;
  cursor: pointer;
  white-space: nowrap;
  transition: background 0.14s ease, color 0.14s ease, border-color 0.14s ease;
}
.obs-tab:hover { background: var(--surface); color: var(--ink); }
.obs-tab.is-active {
  background: rgba(196, 99, 62, 0.12);
  color: #A84A27;
  border-color: rgba(196, 99, 62, 0.36);
  font-weight: 600;
}
.obs-toolbar {
  display: flex;
  flex-wrap: wrap;
  justify-content: space-between;
  align-items: center;
  gap: 0.45rem 0.85rem;
}
.obs-pills {
  display: flex;
  flex-wrap: wrap;
  gap: 0.32rem;
}
.obs-pill {
  border: 1px solid var(--border);
  background: #FFFFFF;
  color: var(--ink-2);
  border-radius: 999px;
  padding: 0.22rem 0.68rem;
  font-family: var(--sans);
  font-size: 0.78rem;
  cursor: pointer;
  white-space: nowrap;
}
.obs-pill:hover { border-color: var(--accent); color: var(--ink); }
.obs-pill.is-active {
  background: var(--ink);
  color: #FAF9F5;
  border-color: var(--ink);
  font-weight: 600;
}
.obs-legend {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 0.45rem 1.05rem;
  padding: 0.5rem 0.75rem;
  background: #FFFFFF;
  border: 1px solid var(--border);
  border-radius: 8px;
  font-size: 0.81rem;
  color: var(--ink-2);
}
.obs-legend > span {
  display: inline-flex;
  align-items: center;
  gap: 0.4rem;
  white-space: nowrap;
}
.obs-line {
  display: inline-block;
  width: 18px;
  height: 2.6px;
  border-radius: 2px;
}
.obs-line.obs-dash {
  height: 0;
  background: transparent !important;
  border-top: 2.2px dashed;
}
.obs-leg-note {
  margin-left: auto;
  color: var(--muted);
  font-size: 0.76rem;
  white-space: normal !important;
}
.obs-kpi-strip {
  display: grid;
  grid-template-columns: repeat(5, minmax(0, 1fr));
  gap: 0.6rem;
  margin-bottom: 0.8rem;
}
.obs-kpi {
  background: #FFFFFF;
  border: 1px solid var(--border);
  border-radius: 8px;
  padding: 0.62rem 0.78rem;
  display: flex;
  flex-direction: column;
  gap: 0.1rem;
  min-width: 0;
}
.obs-kpi-primary {
  border-color: rgba(196, 99, 62, 0.42);
  background: linear-gradient(180deg, rgba(196, 99, 62, 0.06), #FFFFFF);
}
.obs-kpi-lbl {
  font-size: 0.63rem;
  text-transform: uppercase;
  letter-spacing: 0.03em;
  color: var(--muted);
  white-space: nowrap;
  overflow: hidden;
  text-overflow: ellipsis;
}
.obs-kpi strong {
  font-family: var(--mono);
  font-size: 1.08rem;
  font-weight: 700;
  color: var(--ink);
}
.obs-kpi-sub {
  font-size: 0.73rem;
  color: var(--muted);
  white-space: nowrap;
  overflow: hidden;
  text-overflow: ellipsis;
}
.obs-grid {
  display: grid;
  grid-template-columns: repeat(2, minmax(0, 1fr));
  gap: 0.9rem;
}
.obs-card {
  background: #FFFFFF;
  border: 1px solid var(--border);
  border-radius: 9px;
  padding: 0.82rem 0.95rem 0.72rem;
  display: flex;
  flex-direction: column;
  gap: 0.35rem;
  min-width: 0;
  overflow: hidden;
}
.obs-card.obs-span-2 { grid-column: 1 / -1; }
.obs-card-head {
  display: flex;
  align-items: flex-start;
  justify-content: space-between;
  flex-wrap: wrap;
  gap: 0.4rem 0.75rem;
}
.obs-card-title {
  font-size: 0.92rem;
  font-weight: 600;
  color: var(--ink);
}
.obs-card-sub {
  font-size: 0.79rem;
  color: var(--muted);
  margin-top: 0.12rem;
  line-height: 1.38;
}
.obs-badge {
  font-family: var(--mono);
  font-size: 0.73rem;
  padding: 0.12rem 0.48rem;
  border-radius: 4px;
  background: var(--surface);
  color: var(--ink-2);
  white-space: nowrap;
}
.obs-meds {
  display: flex;
  flex-wrap: wrap;
  gap: 0.35rem 0.85rem;
  font-family: var(--mono);
  font-size: 0.77rem;
  color: var(--ink-2);
}
.obs-meds > span {
  display: inline-flex;
  align-items: center;
  gap: 0.32rem;
  white-space: nowrap;
}
.obs-dot {
  width: 7px;
  height: 7px;
  border-radius: 50%;
  display: inline-block;
  flex-shrink: 0;
}
.obs-svg {
  width: 100%;
  height: auto;
  display: block;
  overflow: visible;
  user-select: none;
  touch-action: pan-y;
}
.obs-split-2 {
  display: grid;
  grid-template-columns: repeat(2, minmax(0, 1fr));
  gap: 0.9rem;
}
.obs-mini-title {
  font-size: 0.82rem;
  font-weight: 600;
  color: var(--ink-2);
  margin-bottom: 0.25rem;
}
.obs-empty {
  padding: 1.2rem 0.75rem;
  text-align: center;
  color: var(--muted);
  font-size: 0.84rem;
}
.obs-missing-box {
  margin-top: 0.55rem;
  padding: 0.6rem 0.75rem;
  border-radius: 7px;
  background: rgba(180, 60, 46, 0.06);
  border: 1px solid rgba(180, 60, 46, 0.22);
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 0.35rem;
  font-size: 0.79rem;
}
.obs-missing-lbl {
  font-weight: 600;
  color: #B43C2E;
  margin-right: 0.2rem;
}
.obs-missing-pill {
  display: inline-block;
  padding: 0.12rem 0.5rem;
  border-radius: 999px;
  background: #FFFFFF;
  border: 1px solid var(--border);
  color: var(--ink);
  font-family: var(--mono);
  font-size: 0.73rem;
}
.obs-creep-strip {
  margin-top: 0.45rem;
  padding: 0.62rem 0.8rem;
  border-radius: 7px;
  background: var(--surface);
  border-left: 3px solid #B43C2E;
  font-size: 0.83rem;
  color: var(--ink);
}
.obs-tip-head {
  font-weight: 600;
  font-family: var(--mono);
  font-size: 0.77rem;
  border-bottom: 1px solid rgba(255, 255, 255, 0.16);
  padding-bottom: 0.22rem;
  margin-bottom: 0.28rem;
}
.obs-tip-row {
  display: flex;
  justify-content: space-between;
  align-items: baseline;
  gap: 0.75rem;
  font-family: var(--mono);
  font-size: 0.75rem;
}
.obs-tip-row > span:first-child {
  display: inline-flex;
  align-items: center;
  gap: 0.36rem;
  font-family: var(--sans);
}
.obs-tip-sub {
  font-size: 0.7rem;
  opacity: 0.76;
  margin-top: 0.2rem;
}

/* Editorial Visual Explainers, Annotated Stills, Release Highlights & Base Control Strip */
.release-highlights {
  background: #FAF6F1;
  border: 1px solid #E8D9CF;
  border-left: 3.5px solid var(--accent);
  border-radius: 9px;
  padding: 0.9rem 1.15rem;
  margin: 0.55rem 0 0.85rem;
}
.rh-kicker {
  font-size: 0.74rem;
  font-weight: 700;
  text-transform: uppercase;
  letter-spacing: 0.06em;
  color: var(--accent);
  margin-bottom: 0.45rem;
}
.rh-list {
  margin: 0;
  padding-left: 1.15rem;
  font-size: 0.91rem;
  line-height: 1.56;
  color: var(--ink);
}
.rh-list li { margin: 0.34rem 0; }

.visual-explainer-card {
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: 11px;
  padding: 1.1rem 1.2rem;
  margin-bottom: 1.2rem;
}
.ve-header {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: space-between;
  gap: 0.5rem 0.9rem;
  margin-bottom: 0.8rem;
}
.ve-header h4 {
  margin: 0;
  font-size: 1.02rem;
  font-weight: 650;
  color: var(--ink);
}
.ve-grid {
  display: grid;
  grid-template-columns: repeat(2, minmax(0, 1fr));
  gap: 1rem;
  align-items: start;
}
.ve-col { min-width: 0; }
.ve-svg-wrap {
  background: #FFFFFF;
  border: 1px solid var(--border);
  border-radius: 9px;
  padding: 0.45rem;
}
.ve-cap {
  margin: 0.5rem 0 0;
  font-size: 0.84rem;
  line-height: 1.48;
  color: var(--ink-2);
}

.still-tabs {
  display: inline-flex;
  gap: 0.35rem;
  flex-wrap: wrap;
}
.still-tab {
  appearance: none;
  border: 1px solid var(--border);
  background: #FFFFFF;
  color: var(--ink-2);
  font-family: var(--sans);
  font-size: 0.78rem;
  font-weight: 500;
  padding: 0.28rem 0.68rem;
  border-radius: 999px;
  cursor: pointer;
  transition: background 0.14s, color 0.14s, border-color 0.14s;
}
.still-tab:hover { border-color: var(--accent); color: var(--accent); }
.still-tab.is-active {
  background: var(--accent);
  border-color: var(--accent);
  color: #FFFFFF;
  font-weight: 600;
}
.still-annotated {
  position: relative;
  border-radius: 9px;
  overflow: hidden;
  border: 1px solid var(--border);
  background: #141413;
}
.still-annotated .clip-img {
  display: block;
  width: 100%;
  height: auto;
  border: none;
  border-radius: 0;
}
.still-compact { margin-top: 0.55rem; }
.still-callout {
  position: absolute;
  pointer-events: none;
  background: rgba(20, 20, 19, 0.84);
  color: #FAF9F5;
  border: 1px solid rgba(250, 249, 245, 0.28);
  border-left: 3px solid #E58158;
  border-radius: 6px;
  padding: 0.2rem 0.52rem;
  font-size: 0.72rem;
  font-weight: 600;
  line-height: 1.25;
  max-width: 58%;
  box-shadow: 0 2px 8px rgba(0, 0, 0, 0.35);
}
.still-callout-muted {
  border-left-color: #8BA4B8;
  color: #E7E5DE;
}
.still-callout-good {
  border-left-color: #54B882;
}

.tech-drawer {
  margin-top: 0.85rem;
  border-top: 1px solid var(--border);
  padding-top: 0.65rem;
}
.tech-drawer summary {
  cursor: pointer;
  font-size: 0.84rem;
  font-weight: 600;
  color: var(--ink-2);
  list-style-position: outside;
}
.tech-drawer summary:hover { color: var(--accent); }

.base-control-grid {
  display: grid;
  grid-template-columns: minmax(0, 0.95fr) minmax(0, 1.05fr);
  gap: 0.9rem;
  margin-top: 0.85rem;
  align-items: stretch;
}
.base-control-stack {
  display: flex;
  flex-direction: column;
  gap: 0.9rem;
}
.base-control-stack .base-control-card {
  flex: 1;
  justify-content: center;
}
.base-control-card {
  background: #FFFFFF;
  border: 1px solid var(--border);
  border-radius: 9px;
  padding: 0.9rem 1rem;
  display: flex;
  flex-direction: column;
}
.base-control-card p {
  margin: 0.35rem 0 0;
  font-size: 0.86rem;
  line-height: 1.5;
  color: var(--ink-2);
}
.bc-kicker {
  font-size: 0.82rem;
  font-weight: 700;
  color: var(--ink);
}

.wall-bp-sub {
  font-size: 0.82rem;
  color: var(--ink-2);
}
.wall-blueprint-grid {
  display: grid;
  grid-template-columns: repeat(3, minmax(0, 1fr));
  gap: 0.95rem;
  align-items: start;
}
.wall-bp-card { min-width: 0; }
.wall-clips-group { margin: 1.25rem 0 1.35rem; }
.wall-row-title {
  margin: 0 0 0.25rem;
  font-size: 1.02rem;
  font-weight: 650;
  color: var(--ink);
}
.wall-row-desc {
  margin: 0 0 0.75rem;
  font-size: 0.88rem;
  line-height: 1.48;
  color: var(--ink-2);
}
.wall-clips-grid {
  display: grid;
  grid-template-columns: repeat(3, minmax(0, 1fr));
  gap: 0.95rem;
  align-items: stretch;
}
.wall-clips-grid .clip-card {
  border: 1px solid var(--border);
  min-width: 0;
}
.wall-clips-grid .clip-card h5 {
  margin: 0.25rem 0 0.35rem;
  font-size: 0.96rem;
  font-weight: 650;
  line-height: 1.3;
  color: var(--ink);
}

.arena-more-wrap {
  display: flex;
  justify-content: center;
  margin-top: 1rem;
}
.arena-more-wrap .cat-pill {
  font-weight: 600;
  padding: 0.45rem 1.15rem;
}

/* Matchup Build Orders & Version C Cheese Fleet */
.fleet-grid {
  display: grid;
  grid-template-columns: repeat(3, minmax(0, 1fr));
  gap: 0.9rem;
  margin: 0.25rem 0 0.65rem;
  align-items: stretch;
}
.fleet-card {
  background: #FFFFFF;
  border: 1px solid var(--border);
  border-radius: 9px;
  padding: 0.85rem 0.95rem;
  display: flex;
  flex-direction: column;
  gap: 0.45rem;
  min-width: 0;
}
.fleet-card-accent {
  border-left: 3px solid var(--accent);
  background: #FFFDFB;
}
.fleet-head {
  display: flex;
  flex-direction: column;
  gap: 0.18rem;
}
.fleet-title {
  font-size: 0.92rem;
  font-weight: 700;
  color: var(--ink);
}
.fleet-stat {
  font-size: 0.78rem;
  font-weight: 600;
  color: var(--accent);
}
.fleet-card p {
  margin: 0;
  font-size: 0.84rem;
  line-height: 1.48;
  color: var(--ink-2);
}
.fleet-card a {
  color: var(--accent);
  font-weight: 600;
  text-decoration: none;
  white-space: nowrap;
}
.fleet-card a:hover { text-decoration: underline; }

.pb-explorer { padding: 1.05rem 1.1rem; }
.pb-toolbar {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: space-between;
  gap: 0.65rem 1rem;
  margin-bottom: 0.95rem;
}
.pb-tab-sub {
  font-size: 0.76rem;
  font-weight: 500;
  opacity: 0.82;
  margin-left: 0.15rem;
}
.pb-legend {
  font-size: 0.79rem;
  color: var(--ink-2);
}
.pb-race-panel {
  display: flex;
  flex-direction: column;
  gap: 0.9rem;
}
.pb-matchup-card {
  background: #FFFFFF;
  border: 1px solid var(--border);
  border-radius: 9px;
  overflow: hidden;
  min-width: 0;
}
.pb-card-head {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: space-between;
  gap: 0.4rem 0.75rem;
  padding: 0.65rem 0.95rem;
  background: #F6F4EC;
  border-bottom: 1px solid var(--border);
}
.pb-card-title-row {
  display: flex;
  align-items: center;
  gap: 0.55rem;
  min-width: 0;
}
.pb-mu-pill {
  display: inline-block;
  font-size: 0.76rem;
  font-weight: 700;
  letter-spacing: 0.03em;
  color: #FAF9F5;
  background: #2C2B28;
  padding: 0.16rem 0.52rem;
  border-radius: 999px;
}
.pb-card-head h3 {
  margin: 0;
  font-size: 0.98rem;
  font-weight: 650;
  color: var(--ink);
}
.pb-card-count {
  font-size: 0.76rem;
  font-weight: 600;
  color: var(--ink-2);
}
.pb-card-grid {
  display: grid;
  grid-template-columns: minmax(0, 0.88fr) minmax(0, 1.12fr);
  align-items: stretch;
}
.pb-macro-pane {
  padding: 0.9rem 1rem;
  border-right: 1px solid var(--border);
  display: flex;
  flex-direction: column;
  gap: 0.45rem;
  min-width: 0;
}
.pb-cheese-pane {
  padding: 0.9rem 1rem;
  background: #FDFCFA;
  display: flex;
  flex-direction: column;
  gap: 0.55rem;
  min-width: 0;
}
.pb-pane-kicker {
  font-size: 0.72rem;
  font-weight: 700;
  text-transform: uppercase;
  letter-spacing: 0.05em;
  color: var(--ink-2);
}
.pb-build-title {
  margin: 0;
  font-size: 0.95rem;
  font-weight: 700;
  color: var(--ink);
  line-height: 1.3;
}
.pb-opener-line {
  font-size: 0.83rem;
  line-height: 1.48;
  color: var(--ink);
  background: #F6F4EC;
  border: 1px solid var(--border);
  border-radius: 6px;
  padding: 0.45rem 0.62rem;
}
.pb-body-line {
  margin: 0;
  font-size: 0.83rem;
  line-height: 1.48;
  color: var(--ink-2);
}
.pb-label {
  font-weight: 650;
  color: var(--ink);
}
.pb-cheese-stack {
  display: flex;
  flex-direction: column;
  gap: 0.6rem;
}
.pb-cheese-item {
  background: #FFFFFF;
  border: 1px solid var(--border);
  border-radius: 7px;
  padding: 0.62rem 0.75rem;
  display: flex;
  flex-direction: column;
  gap: 0.32rem;
  min-width: 0;
}
.pb-cheese-top {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 0.35rem 0.45rem;
}
.pb-cheese-title {
  font-size: 0.88rem;
  font-weight: 650;
  color: var(--ink);
  line-height: 1.3;
}
.pb-badge {
  display: inline-block;
  font-size: 0.69rem;
  font-weight: 700;
  letter-spacing: 0.02em;
  padding: 0.1rem 0.44rem;
  border-radius: 999px;
  white-space: nowrap;
}
.pb-badge-pri {
  background: rgba(196, 99, 62, 0.14);
  color: #9A4120;
  border: 1px solid rgba(196, 99, 62, 0.32);
}
.pb-badge-sec {
  background: rgba(74, 107, 130, 0.12);
  color: #365267;
  border: 1px solid rgba(74, 107, 130, 0.28);
}
.pb-badge-rand {
  background: rgba(44, 122, 82, 0.12);
  color: #205E3E;
  border: 1px solid rgba(44, 122, 82, 0.28);
}
.pb-meta-row {
  display: flex;
  flex-wrap: wrap;
  gap: 0.28rem 0.35rem;
}
.pb-meta-chip {
  font-size: 0.74rem;
  font-weight: 600;
  color: var(--ink-2);
  background: #F6F4EC;
  border: 1px solid var(--border);
  border-radius: 5px;
  padding: 0.1rem 0.42rem;
  white-space: nowrap;
}
.pb-cheese-steps {
  font-size: 0.8rem;
  line-height: 1.44;
  color: var(--ink);
  word-break: break-word;
}
.pb-cheese-fu {
  margin: 0;
  font-size: 0.78rem;
  line-height: 1.44;
  color: var(--ink-2);
}

.rand-mod-wrap { margin-top: 1.35rem; }
.rand-mod-grid {
  display: grid;
  grid-template-columns: repeat(2, minmax(0, 1fr));
  gap: 0.9rem;
  margin-top: 0.75rem;
  align-items: stretch;
}
.rand-mod-card {
  background: #FFFFFF;
  border: 1px solid var(--border);
  border-radius: 9px;
  padding: 0.9rem 1rem;
  display: flex;
  flex-direction: column;
  gap: 0.42rem;
  min-width: 0;
}
.rand-mod-card-accent {
  border-left: 3px solid var(--accent);
  background: #FFFDFB;
}
.rand-mod-card h4 {
  margin: 0;
  font-size: 0.94rem;
  font-weight: 700;
  color: var(--ink);
  line-height: 1.3;
}
.rand-mod-list {
  margin: 0.15rem 0 0;
  padding-left: 1.05rem;
  display: flex;
  flex-direction: column;
  gap: 0.4rem;
  font-size: 0.83rem;
  line-height: 1.48;
  color: var(--ink-2);
}
.rand-mod-list li strong { color: var(--ink); }
.rand-mod-foot {
  margin: 0.25rem 0 0;
  font-size: 0.8rem;
  line-height: 1.44;
  color: var(--ink-2);
}

@media (max-width: 1060px) {
  .wall-blueprint-grid, .wall-clips-grid { grid-template-columns: repeat(2, minmax(0, 1fr)); }
}
@media (max-width: 900px) {
  .subsys-grid, .charts-pair, .case-grid, .case-split, .mu-two-col, .explain-grid, .hist-pair, .site-curves-grid, .obs-grid, .obs-split-2, .ve-grid, .base-control-grid, .wall-blueprint-grid, .wall-clips-grid, .fleet-grid, .pb-card-grid, .rand-mod-grid { grid-template-columns: minmax(0, 1fr); }
  .pb-macro-pane { border-right: none; border-bottom: 1px solid var(--border); }
  .site-curve-card.site-curve-span-2, .obs-card.obs-span-2 { grid-column: auto; }
  .obs-kpi-strip { grid-template-columns: repeat(2, minmax(0, 1fr)); }
}
@media (max-width: 699px) {
  .pb-explorer { padding: 0.8rem 0.65rem; }
  .pb-macro-pane, .pb-cheese-pane { padding: 0.75rem 0.72rem; }
  .pb-tab-sub { display: none; }
  .still-callout { font-size: 0.66rem; padding: 0.16rem 0.42rem; max-width: 66%; }
  .visual-explainer-card { padding: 0.85rem; }
  .interactive-panel { padding: 0.9rem 0.75rem; }
  .detail-drawer { padding: 0.85rem; }
  .diagram-stage { padding: 0.5rem 0.35rem; }
  .metric-strip { grid-template-columns: repeat(2, minmax(0, 1fr)); }
  .cohort-strip { grid-template-columns: repeat(2, minmax(0, 1fr)); }
  .obs-tab { font-size: 0.78rem; padding: 0.36rem 0.58rem; }
  .obs-leg-note { margin-left: 0; }
}
"""


INTERACTIVE_SECTIONS_JS = """
<script>
(function() {
  function esc(s) {
    return String(s || '').replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;').replace(/"/g,'&quot;');
  }
  function fmtMmss(sec) {
    if (!sec || sec <= 0) return '—';
    const r = Math.round(sec);
    const m = Math.floor(r / 60);
    const s = r % 60;
    return m + ':' + (s < 10 ? '0' : '') + s;
  }

  // 1. Self-Improvement Dual-Loop SVG nodes
  const loopStages = window.__LOOP_STAGES__ || [];
  const loopNodes = document.querySelectorAll('[data-loop-idx]');
  function selectLoopNode(idx) {
    const st = loopStages[idx];
    if (!st) return;
    loopNodes.forEach(function(n) {
      n.classList.toggle('is-active', parseInt(n.getAttribute('data-loop-idx'), 10) === idx);
    });
    document.getElementById('loop-detail-title').textContent = st.title || '';
    document.getElementById('loop-detail-badge').textContent = st.badge || '';
    document.getElementById('loop-detail-what').textContent = st.what || '';
    document.getElementById('loop-detail-why').textContent = st.why || '';
    document.getElementById('loop-detail-metric').textContent = st.metric || '';
  }
  loopNodes.forEach(function(node) {
    node.addEventListener('click', function() { selectLoopNode(parseInt(node.getAttribute('data-loop-idx'), 10)); });
    node.addEventListener('keydown', function(e) {
      if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); selectLoopNode(parseInt(node.getAttribute('data-loop-idx'), 10)); }
    });
  });

  // 2. Architecture SVG pieces + Live Walkthroughs
  const archPieces = window.__ARCH_PIECES__ || {};
  const archWalks = window.__ARCH_WALKS__ || {};
  const archNodes = document.querySelectorAll('.arch-svg-node');
  const walkBtns = document.querySelectorAll('[data-walk-id]');
  const pieceView = document.getElementById('arch-piece-view');
  const walkStepsEl = document.getElementById('arch-walk-steps');

  function selectArchPiece(id) {
    const p = archPieces[id];
    if (!p) return;
    walkBtns.forEach(function(b) { b.classList.toggle('is-active', b.getAttribute('data-walk-id') === 'explore'); });
    archNodes.forEach(function(n) {
      const match = n.getAttribute('data-arch-id') === id;
      n.classList.toggle('is-active', match);
      n.classList.remove('is-dim');
    });
    document.getElementById('arch-detail-title').textContent = p.title || '';
    document.getElementById('arch-detail-badge').textContent = p.badge || '';
    document.getElementById('arch-detail-what').textContent = p.what || '';
    document.getElementById('arch-detail-connects').textContent = p.connects || '';
    document.getElementById('arch-detail-perf').textContent = p.perf || '';
    if (pieceView) pieceView.style.display = '';
    if (walkStepsEl) walkStepsEl.style.display = 'none';
  }

  function selectArchWalk(wid) {
    const w = archWalks[wid];
    if (!w) return;
    walkBtns.forEach(function(b) { b.classList.toggle('is-active', b.getAttribute('data-walk-id') === wid); });
    if (wid === 'explore') {
      selectArchPiece('l2');
      return;
    }
    const activeSet = new Set(w.active || []);
    archNodes.forEach(function(n) {
      const nid = n.getAttribute('data-arch-id');
      const isOn = activeSet.has(nid);
      n.classList.toggle('is-active', isOn);
      n.classList.toggle('is-dim', !isOn);
    });
    document.getElementById('arch-detail-title').textContent = w.title || '';
    document.getElementById('arch-detail-badge').textContent = 'Live Decision Trace';
    if (pieceView) pieceView.style.display = 'none';
    if (walkStepsEl) {
      walkStepsEl.innerHTML = (w.steps || []).map(function(st) { return '<li>' + esc(st) + '</li>'; }).join('');
      walkStepsEl.style.display = '';
    }
  }

  archNodes.forEach(function(node) {
    const nid = node.getAttribute('data-arch-id');
    node.addEventListener('click', function() { selectArchPiece(nid); });
    node.addEventListener('keydown', function(e) {
      if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); selectArchPiece(nid); }
    });
  });
  walkBtns.forEach(function(btn) {
    btn.addEventListener('click', function() { selectArchWalk(btn.getAttribute('data-walk-id')); });
  });

  // 3. Isolated Micro & Spell Drills (Category/Race/Outcome/Search Filters + 6-card Cap + preload="none")
  const ARENA_PAGE_CAP = 6;
  const arenaCats = window.__ARENA_CATS__ || [];
  const catBtns = document.querySelectorAll('[data-cat-idx]');
  const arenaRaceBtns = document.querySelectorAll('[data-arena-race]');
  const arenaOutcomeBtns = document.querySelectorAll('[data-arena-outcome]');
  const arenaSearchEl = document.getElementById('arena-search-input');
  const arenaMoreWrap = document.getElementById('arena-more-wrap');

  let activeCatKey = typeof window.__ARENA_DEFAULT_IDX__ === 'number' ? String(window.__ARENA_DEFAULT_IDX__) : '0';
  let activeArenaRace = 'all';
  let activeArenaOutcome = 'all';
  let activeArenaQuery = '';
  let arenaExpanded = false;

  function renderArenaClipCard(cl) {
    const resCls = cl.outcome === 'win' ? 't-win' : (cl.outcome === 'loss' ? 't-loss' : 't-muted');
    const dlUrl = cl.download_url || cl.src;
    const pAttr = cl.poster ? ' poster="' + esc(cl.poster) + '"' : '';
    let ncHtml = '';
    if (typeof cl.non_combat_score === 'number' && !isNaN(cl.non_combat_score)) {
      const ncCls = cl.outcome === 'win' ? 'spell-ok' : 'spell-miss';
      ncHtml = '<span class="spell-badge ' + ncCls + '">Score ' + Math.round(cl.non_combat_score) + '/100</span>';
    }
    let svHtml = '';
    if (cl.spell_verified === true) {
      svHtml = '<span class="spell-badge spell-ok">Spell verified</span>';
    } else if (cl.spell_verified === false) {
      svHtml = '<span class="spell-badge spell-miss">Spell uncast</span>';
    }
    const vHtml =
      '<div class="clip-video-wrap">' +
        '<video class="clip-video" controls playsinline webkit-playsinline preload="none"' + pAttr + '>' +
          '<source src="' + esc(cl.src) + '" type="video/mp4" />' +
        '</video>' +
      '</div>' +
      '<div class="video-bar">' +
        '<button type="button" class="text-btn video-theater-btn" data-video-src="' + esc(cl.src) + '" data-video-poster="' + esc(cl.poster || '') + '" data-video-title="' + esc(cl.title) + '">Expand</button>' +
        '<a class="text-btn" href="' + esc(dlUrl) + '" target="_blank" rel="noopener noreferrer">Download MP4</a>' +
      '</div>';
    return (
      '<article class="clip-card">' +
        '<div class="gallery-meta-row">' +
          '<span>' + esc(cl.meta || '') + '</span>' +
          '<span class="meta-badges">' + ncHtml + svHtml + '<span class="' + resCls + '">' + esc(cl.result_label || '') + '</span></span>' +
        '</div>' +
        '<h4>' + esc(cl.title) + '</h4>' +
        '<figure class="clip-figure">' + vHtml + '<figcaption>' + esc(cl.caption || '') + '</figcaption></figure>' +
      '</article>'
    );
  }

  function renderArenaView() {
    if (!arenaCats.length) return;
    const titleEl = document.getElementById('cat-detail-title');
    const descEl = document.getElementById('cat-detail-desc');
    const metricsEl = document.getElementById('cat-detail-metrics');
    const clipsEl = document.getElementById('cat-detail-clips');
    if (!clipsEl) return;

    let rawClips = [];
    let catLabel = 'All Drills';
    if (activeCatKey === 'all') {
      let dw = 0, dl = 0, dd = 0, sw = 0, sl = 0, sd = 0, svOk = 0, svN = 0;
      arenaCats.forEach(function(c) {
        dw += (c.d_w || 0); dl += (c.d_l || 0); dd += (c.d_d || 0);
        sw += (c.sp_w || 0); sl += (c.sp_l || 0); sd += (c.sp_d || 0);
        svOk += (c.sv_ok || 0); svN += (c.sv_n || 0);
        (c.clips || []).forEach(function(cl) { rawClips.push(cl); });
      });
      if (titleEl) titleEl.textContent = 'All Recorded Drills';
      if (descEl) descEl.textContent = 'Every combat and spell drill captured as real 3D StarCraft II video across all categories. Use the race, outcome, or search controls above to narrow the list.';
      if (metricsEl) {
        let mHtml =
          '<div class="m-chip"><span class="m-lbl">vs. Scripted AI</span><strong>' + dw + '–' + dl + (dd ? '–' + dd : '') + '</strong></div>' +
          '<div class="m-chip"><span class="m-lbl">vs. Mothman Copy</span><strong>' + sw + '–' + sl + (sd ? '–' + sd : '') + '</strong></div>';
        if (svN > 0) {
          mHtml += '<div class="m-chip"><span class="m-lbl">Spell Cast Verified</span><strong>' + svOk + '/' + svN + '</strong></div>';
          metricsEl.className = 'metric-strip';
        } else {
          metricsEl.className = 'metric-strip metric-strip-2';
        }
        metricsEl.innerHTML = mHtml;
      }
    } else {
      const c = arenaCats[parseInt(activeCatKey, 10)];
      if (!c) return;
      rawClips = c.clips || [];
      catLabel = c.label || 'Category';
      if (titleEl) titleEl.textContent = c.label;
      if (descEl) descEl.textContent = c.desc;
      if (metricsEl) {
        if (c.is_non_combat) {
          const ncTot = (c.d_w || 0) + (c.d_l || 0) + (c.d_d || 0);
          const ncRec = ncTot > 0 ? (c.d_w + '–' + c.d_l + (c.d_d ? '–' + c.d_d : '')) : 'Pending run';
          const ncAvg = (typeof c.nc_avg === 'number' && !isNaN(c.nc_avg)) ? (Number(c.nc_avg).toFixed(1) + '/100') : 'Pending';
          metricsEl.className = 'metric-strip metric-strip-2';
          metricsEl.innerHTML =
            '<div class="m-chip"><span class="m-lbl">Pass / Fail</span><strong>' + esc(ncRec) + '</strong></div>' +
            '<div class="m-chip"><span class="m-lbl">Avg Objective Score</span><strong>' + esc(ncAvg) + '</strong></div>';
        } else {
          const dRec = c.d_w + '–' + c.d_l + (c.d_d ? '–' + c.d_d : '') + ' (' + Number(c.d_tr).toFixed(2) + '×)';
          const spTot = (c.sp_w || 0) + (c.sp_l || 0) + (c.sp_d || 0);
          const sRec = spTot > 0 ? (c.sp_w + '–' + c.sp_l + (c.sp_d ? '–' + c.sp_d : '') + ' (' + Number(c.sp_tr).toFixed(2) + '×)') : 'Scripted AI only';
          let mHtml =
            '<div class="m-chip"><span class="m-lbl">vs. Scripted AI</span><strong>' + esc(dRec) + '</strong></div>' +
            '<div class="m-chip"><span class="m-lbl">vs. Mothman Copy</span><strong>' + esc(sRec) + '</strong></div>';
          if (c.sv_n > 0) {
            mHtml += '<div class="m-chip"><span class="m-lbl">Spell Cast Verified</span><strong>' + c.sv_ok + '/' + c.sv_n + '</strong></div>';
            metricsEl.className = 'metric-strip';
          } else {
            metricsEl.className = 'metric-strip metric-strip-2';
          }
          metricsEl.innerHTML = mHtml;
        }
      }
    }

    const q = activeArenaQuery.trim().toLowerCase();
    const filtered = rawClips.filter(function(cl) {
      if (activeArenaRace !== 'all' && (cl.race || '') !== activeArenaRace) return false;
      if (activeArenaOutcome === 'win' && cl.outcome !== 'win') return false;
      if (activeArenaOutcome === 'loss' && cl.outcome !== 'loss') return false;
      if (activeArenaOutcome === 'spell_ok' && cl.spell_verified !== true) return false;
      if (q) {
        const hay = ((cl.id || '') + ' ' + (cl.title || '') + ' ' + (cl.caption || '') + ' ' + (cl.meta || '') + ' ' + (cl.race || '')).toLowerCase();
        if (hay.indexOf(q) === -1) return false;
      }
      return true;
    });
    const hasNarrowFilter = Boolean(q || activeArenaRace !== 'all' || activeArenaOutcome !== 'all');
    const showAllNow = arenaExpanded || hasNarrowFilter || filtered.length <= ARENA_PAGE_CAP;
    const shown = showAllNow ? filtered : filtered.slice(0, ARENA_PAGE_CAP);
    clipsEl.innerHTML = shown.length
      ? shown.map(renderArenaClipCard).join('')
      : '<p class="t-muted">No recorded drills match the current filter.</p>';

    if (arenaMoreWrap) {
      if (filtered.length > ARENA_PAGE_CAP && !hasNarrowFilter) {
        arenaMoreWrap.style.display = '';
        const btnLabel = arenaExpanded
          ? 'Show fewer drills'
          : ('Show all ' + filtered.length + ' drills in ' + catLabel);
        arenaMoreWrap.innerHTML = '<button type="button" class="cat-pill" id="arena-show-all-btn">' + esc(btnLabel) + '</button>';
      } else {
        arenaMoreWrap.style.display = 'none';
        arenaMoreWrap.innerHTML = '';
      }
    }
  }

  if (arenaMoreWrap) {
    arenaMoreWrap.addEventListener('click', function(e) {
      if (e.target && e.target.id === 'arena-show-all-btn') {
        arenaExpanded = !arenaExpanded;
        renderArenaView();
      }
    });
  }

  catBtns.forEach(function(btn) {
    btn.addEventListener('click', function() {
      activeCatKey = btn.getAttribute('data-cat-idx') || '0';
      arenaExpanded = false;
      catBtns.forEach(function(b) { b.classList.toggle('is-active', b === btn); });
      renderArenaView();
    });
  });
  arenaRaceBtns.forEach(function(btn) {
    btn.addEventListener('click', function() {
      activeArenaRace = btn.getAttribute('data-arena-race') || 'all';
      arenaRaceBtns.forEach(function(b) { b.classList.toggle('is-active', b === btn); });
      renderArenaView();
    });
  });
  arenaOutcomeBtns.forEach(function(btn) {
    btn.addEventListener('click', function() {
      activeArenaOutcome = btn.getAttribute('data-arena-outcome') || 'all';
      arenaOutcomeBtns.forEach(function(b) { b.classList.toggle('is-active', b === btn); });
      renderArenaView();
    });
  });
  if (arenaSearchEl) {
    arenaSearchEl.addEventListener('input', function() {
      activeArenaQuery = arenaSearchEl.value || '';
      if (activeArenaQuery.trim() && activeCatKey !== 'all') {
        activeCatKey = 'all';
        catBtns.forEach(function(b) { b.classList.toggle('is-active', b.getAttribute('data-cat-idx') === 'all'); });
      }
      renderArenaView();
    });
  }

  // 3b. Annotated Still Switcher (How Armies Form Up, Flank, and Rotate)
  const stillTabBtns = document.querySelectorAll('[data-still-group][data-still-key]');
  stillTabBtns.forEach(function(btn) {
    btn.addEventListener('click', function() {
      const grp = btn.getAttribute('data-still-group');
      const key = btn.getAttribute('data-still-key');
      document.querySelectorAll('[data-still-group="' + grp + '"]').forEach(function(b) {
        b.classList.toggle('is-active', b === btn);
      });
      document.querySelectorAll('[data-still-panel^="' + grp + ':"]').forEach(function(p) {
        p.style.display = p.getAttribute('data-still-panel') === (grp + ':' + key) ? '' : 'none';
      });
    });
  });

  // 4. Matchup Selector + Opening Build Order + Histograms + Base Layout Photo Sync
  const muData = window.__MATCHUP_DATA__ || [];
  const muBtns = document.querySelectorAll('[data-mu-idx]');
  const baseBtns = document.querySelectorAll('[data-base-idx]');

  function buildHistSvgJs(bins, color, aria) {
    const w = 340, h = 146, pl = 14, pr = 14, pt = 20, pb = 30;
    const cw = w - pl - pr, ch = h - pt - pb;
    const n = Math.max(1, (bins || []).length);
    let maxC = 1;
    (bins || []).forEach(function(b) { if ((b.count || 0) > maxC) maxC = b.count; });
    const gap = 8, bw = Math.max(14, (cw - gap * (n - 1)) / n);
    let out = '<svg viewBox="0 0 ' + w + ' ' + h + '" class="chart-svg" role="img" aria-label="' + esc(aria) + '">';
    out += '<line x1="' + pl + '" y1="' + (h - pb) + '" x2="' + (w - pr) + '" y2="' + (h - pb) + '" stroke="#D8D4C8" stroke-width="1" />';
    (bins || []).forEach(function(b, idx) {
      const cnt = b.count || 0;
      const bh = cnt > 0 ? (cnt / maxC) * ch : 0;
      const xx = pl + idx * (bw + gap);
      const yy = h - pb - bh;
      if (bh > 0) {
        out += '<rect x="' + xx.toFixed(1) + '" y="' + yy.toFixed(1) + '" width="' + bw.toFixed(1) + '" height="' + Math.max(2, bh).toFixed(1) + '" rx="3" fill="' + color + '"><title>' + esc(b.label) + ': ' + cnt + ' games</title></rect>';
        out += '<text x="' + (xx + bw / 2).toFixed(1) + '" y="' + Math.max(12, yy - 4).toFixed(1) + '" text-anchor="middle" fill="#141413" font-size="10.5" font-weight="600">' + cnt + '</text>';
      } else {
        out += '<text x="' + (xx + bw / 2).toFixed(1) + '" y="' + (h - pb - 4).toFixed(1) + '" text-anchor="middle" fill="#A09C91" font-size="9.5">0</text>';
      }
      out += '<text x="' + (xx + bw / 2).toFixed(1) + '" y="' + (h - pb + 16).toFixed(1) + '" text-anchor="middle" fill="#5E5D59" font-size="9.5">' + esc(b.label) + '</text>';
    });
    return out + '</svg>';
  }

  function updateBasePhoto(idx) {
    const m = muData[idx];
    if (!m) return;
    baseBtns.forEach(function(b) { b.classList.toggle('is-active', parseInt(b.getAttribute('data-base-idx'), 10) === idx); });
    const imgEl = document.getElementById('base-layout-img');
    const capEl = document.getElementById('base-layout-cap');
    if (imgEl && m.base_img) {
      imgEl.src = m.base_img;
      imgEl.alt = m.matchup + ' main base and natural wall';
      imgEl.setAttribute('data-lightbox-src', m.base_img);
      imgEl.setAttribute('data-lightbox-alt', m.base_cap || m.matchup);
    }
    if (capEl) capEl.textContent = m.base_cap || '';
  }

  muBtns.forEach(function(btn) {
    btn.addEventListener('click', function() {
      const idx = parseInt(btn.getAttribute('data-mu-idx'), 10);
      const m = muData[idx];
      if (!m) return;
      muBtns.forEach(function(b) { b.classList.toggle('is-active', b === btn); });
      const loc = m.cur_local || m.local || {};
      const cor = m.cur_core || m.core || {};
      const prd = m.prod || {};
      const blbl = m.build_label || 'Current Build';
      const prdS = prd.n ? (Number(prd.wr || 0).toFixed(1) + '% · ' + prd.w + '–' + prd.l + (prd.t ? '–' + prd.t : '') + ' (' + Number(prd.tr).toFixed(2) + '×)') : '—';
      const corS = cor.n ? (Number(cor.wr || 0).toFixed(1) + '% · ' + cor.w + '–' + cor.l + (cor.t ? '–' + cor.t : '') + ' (' + Number(cor.tr).toFixed(2) + '×)') : '—';
      const locS = loc.n ? (Number(loc.wr || 0).toFixed(1) + '% · ' + loc.w + '–' + loc.l + (loc.t ? '–' + loc.t : '') + ' (' + Number(loc.tr).toFixed(2) + '×)') : '—';
      document.getElementById('mu-detail-title').textContent = m.matchup + ' (' + m.race + ')';
      document.getElementById('mu-detail-meta').textContent = 'Avg duration ' + Number(loc.dur_m || 0).toFixed(1) + 'm · ' + Number(loc.bases || 0).toFixed(1) + ' peak bases';
      document.getElementById('mu-detail-metrics').innerHTML =
        '<div class="m-chip"><span class="m-lbl">' + esc(blbl) + ' · All 26</span><strong>' + esc(locS) + '</strong></div>' +
        '<div class="m-chip"><span class="m-lbl">' + esc(blbl) + ' · 14 Core</span><strong>' + esc(corS) + '</strong></div>' +
        '<div class="m-chip"><span class="m-lbl">Recent Live Ladder (v1)</span><strong>' + esc(prdS) + '</strong></div>' +
        '<div class="m-chip"><span class="m-lbl">Time Supply-Blocked</span><strong>' + Number(loc.sb || 0).toFixed(1) + '%</strong></div>' +
        '<div class="m-chip"><span class="m-lbl">Workers (4m / 6m / Peak)</span><strong>' + Math.round(loc.w4m || 0) + ' / ' + Math.round(loc.w6m || 0) + ' / ' + Math.round(loc.pkw || 0) + '</strong></div>' +
        '<div class="m-chip"><span class="m-lbl">Peak Army Value (Us / Opp)</span><strong>' + Number(loc.pka || 0).toLocaleString() + ' / ' + Number(loc.opka || 0).toLocaleString() + '</strong></div>';
      const stEl = document.getElementById('mu-open-styles');
      if (stEl) {
        stEl.innerHTML = (m.opening_styles || []).map(function(s) { return '<span class="style-chip">' + esc(s) + '</span>'; }).join('');
      }
      const boEl = document.getElementById('mu-open-steps');
      if (boEl) {
        boEl.innerHTML = (m.opening_steps || []).map(function(s) {
          return '<div class="bo-step"><span class="bo-time">' + esc(s.time) + ' · ' + s.sup + ' sup</span><strong>' + esc(s.name) + '</strong><span class="bo-pct">' + s.pct + '% of games</span></div>';
        }).join('');
      }
      const shEl = document.getElementById('mu-sup-hist');
      if (shEl) shEl.innerHTML = buildHistSvgJs(m.supply_hist || [], '#C4633E', m.matchup + ' minute 4 supply histogram');
      const sc = m.supply_curve || {};
      const scEl = document.getElementById('mu-sup-curve');
      if (scEl) scEl.textContent = '2m: ' + Math.round(sc['2'] || 0) + ' · 3m: ' + Math.round(sc['3'] || 0) + ' · 4m: ' + Math.round(sc['4'] || 0) + ' · 5m: ' + Math.round(sc['5'] || 0) + ' median supply';
      const nhEl = document.getElementById('mu-nat-hist');
      if (nhEl) nhEl.innerHTML = buildHistSvgJs(m.nat_hist || [], '#4A6B82', m.matchup + ' natural expansion timing histogram');
      const nfEl = document.getElementById('mu-nat-foot');
      if (nfEl) nfEl.textContent = 'Median: ' + fmtMmss(m.nat_sec) + ' · Pro median: ' + fmtMmss(m.pro_nat_sec);
      document.getElementById('mu-detail-working').textContent = m.working || '';
      document.getElementById('mu-detail-gaps').textContent = m.gaps || '';
      updateBasePhoto(idx);
    });
  });
  baseBtns.forEach(function(btn) {
    btn.addEventListener('click', function() { updateBasePhoto(parseInt(btn.getAttribute('data-base-idx'), 10)); });
  });

  // 5. Worker / Army Curve Race Toggle + Pro Blueprint Race Toggle
  const rcBtns = document.querySelectorAll('[data-race-curve]');
  const slots = document.querySelectorAll('.race-svg-slot');
  rcBtns.forEach(function(btn) {
    btn.addEventListener('click', function() {
      const r = btn.getAttribute('data-race-curve');
      rcBtns.forEach(function(b) { b.classList.toggle('is-active', b === btn); });
      slots.forEach(function(s) {
        s.style.display = s.getAttribute('data-race') === r ? '' : 'none';
      });
    });
  });

  const bpBtns = document.querySelectorAll('[data-pro-bp-race]');
  const bpPanels = document.querySelectorAll('[data-pro-bp-panel]');
  bpBtns.forEach(function(btn) {
    btn.addEventListener('click', function() {
      const r = btn.getAttribute('data-pro-bp-race');
      bpBtns.forEach(function(b) { b.classList.toggle('is-active', b === btn); });
      bpPanels.forEach(function(p) {
        p.style.display = p.getAttribute('data-pro-bp-panel') === r ? '' : 'none';
      });
    });
  });

  // 5b. Matchup Build Orders & Version C Cheese Fleet Race Tabs
  const pbBtns = document.querySelectorAll('[data-pb-race]');
  const pbPanels = document.querySelectorAll('[data-pb-panel]');
  pbBtns.forEach(function(btn) {
    btn.addEventListener('click', function() {
      const r = btn.getAttribute('data-pb-race');
      pbBtns.forEach(function(b) {
        const on = b === btn;
        b.classList.toggle('is-active', on);
        b.setAttribute('aria-selected', on ? 'true' : 'false');
      });
      pbPanels.forEach(function(p) {
        p.style.display = p.getAttribute('data-pb-panel') === r ? '' : 'none';
      });
    });
  });

  // 6. Pro Comparison Observatory (5 Tabs, 22 Interactive Graphs)
  const proCurves = window.__PRO_CURVES__;
  const obsMount = document.getElementById('site-observatory-mount');
  const scTip = document.getElementById('site-curve-tooltip');
  if (proCurves && proCurves.curves && obsMount && window.MothmanObservatory) {
    window.MothmanObservatory.mount(obsMount, proCurves, {
      theme: 'light',
      tooltipEl: scTip
    });
  }
})();
</script>
"""

def _load_observatory_inline_script() -> str:
    obs_path = Path(__file__).with_name("observatory_charts.js")
    if obs_path.is_file():
        code = obs_path.read_text(encoding="utf-8").replace("</script>", "<\\/script>")
        return "<script>\n" + code + "\n</script>\n"
    return ""

INTERACTIVE_SECTIONS_JS = _load_observatory_inline_script() + INTERACTIVE_SECTIONS_JS
