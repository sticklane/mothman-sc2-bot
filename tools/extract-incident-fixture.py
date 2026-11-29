#!/usr/bin/env python3
"""Replay / Telemetry Window to Gate 1.5 Incident Fixture Extractor.

Converts a match telemetry `.jsonl` (or bot `.log` / replay summary `.json`) time
window `[--from-sec, --to-sec]` into a compact, deterministic Gate 1.5 incident
fixture (`.json` or Racket `.sexp` alist) loadable by:
  `racket tools/closed-loop-stability-audit.rkt --fixtures-dir <dir>`

Pure Python 3 stdlib only.
"""

from __future__ import annotations

import argparse
import json
import math
import os
import re
import stat
import sys
from pathlib import Path
from typing import Any


SC2_FRAMES_PER_SEC = 22.4

RACE_NORMALIZE = {
    "P": "P",
    "PROTOSS": "P",
    "T": "T",
    "TERRAN": "T",
    "Z": "Z",
    "ZERG": "Z",
}

DEFAULT_RACE_UNIT_TEMPLATES: dict[str, tuple[dict[str, Any], dict[str, Any]]] = {
    "P": (
        {"type": "stalker", "hp": 80.0, "max-hp": 80.0, "shields": 80.0},
        {"type": "roach", "hp": 145.0, "max-hp": 145.0, "shields": 0.0},
    ),
    "T": (
        {"type": "marine", "hp": 45.0, "max-hp": 45.0, "shields": 0.0},
        {"type": "stalker", "hp": 80.0, "max-hp": 80.0, "shields": 80.0},
    ),
    "Z": (
        {"type": "roach", "hp": 145.0, "max-hp": 145.0, "shields": 0.0},
        {"type": "marine", "hp": 45.0, "max-hp": 45.0, "shields": 0.0},
    ),
}

SCBOT_STEP_RE = re.compile(
    r"\[SCBOT_STEP\]\s+f=(\d+)\s+([PTZR])v([PTZR?])"
    r".*?pos=([^\s|]+)"
    r".*?res=(\d+)M/(\d+)G"
    r".*?tw=(\d+)\s+ta=([0-9.]+)"
    r".*?cpos=([^\s(]+)"
)
SCBOT_OWM_RE = re.compile(
    r"\[SCBOT_OWM\]\s+f=(\d+)\s+b=(\d+)/(\d+)\s+g=(\d+)/(\d+)\s+w=(\d+)/(\d+)"
)


def normalize_race_code(raw: str) -> str:
    key = (raw or "").strip().upper()
    if key not in RACE_NORMALIZE:
        raise ValueError(f"Unsupported race {raw!r}; expected P, T, or Z")
    return RACE_NORMALIZE[key]


def sec_to_frame(sec: float) -> int:
    return max(0, int(round(float(sec) * SC2_FRAMES_PER_SEC)))


def _safe_int(raw: Any, default: int = 0) -> int:
    if raw is None or isinstance(raw, bool):
        return default
    try:
        val = float(raw)
    except (TypeError, ValueError):
        return default
    if not math.isfinite(val):
        return default
    return int(round(val))


def _safe_float(raw: Any, default: float = 0.0, ndigits: int = 3) -> float:
    if raw is None or isinstance(raw, bool):
        return default
    try:
        val = float(raw)
    except (TypeError, ValueError):
        return default
    if not math.isfinite(val):
        return default
    return round(val, ndigits)


def _extract_frame(rec: dict[str, Any]) -> int | None:
    for k in ("frame", "loop", "game_loop", "gameloop", "game_loops"):
        if rec.get(k) is not None and not isinstance(rec.get(k), bool):
            return max(0, _safe_int(rec.get(k), 0))
    mind = rec.get("mind")
    if isinstance(mind, dict) and mind.get("frame") is not None:
        return max(0, _safe_int(mind.get("frame"), 0))
    for sk in ("sec", "time_sec", "game_sec", "t_sec"):
        if rec.get(sk) is not None and not isinstance(rec.get(sk), bool):
            return sec_to_frame(_safe_float(rec.get(sk), 0.0))
    return None


def _normalize_unit_entry(raw: dict[str, Any], idx: int, is_enemy: bool) -> dict[str, Any]:
    utype = str(
        raw.get("type")
        or raw.get("unit_type")
        or raw.get("unit-type")
        or raw.get("name")
        or ("enemy-unit" if is_enemy else "ally-unit")
    ).strip().lower()
    default_tag = (20000 + idx) if is_enemy else (10000 + idx)
    default_x = 96.0 + float(idx % 6) * 1.5 if is_enemy else 40.0 + float(idx % 6) * 1.5
    default_y = 96.0 + float(idx // 6) * 1.5 if is_enemy else 40.0 + float(idx // 6) * 1.5
    hp = _safe_float(raw.get("hp", raw.get("health", 100.0)), 100.0, 2)
    max_hp = _safe_float(raw.get("max-hp", raw.get("max_hp", max(1.0, hp))), max(1.0, hp), 2)
    shields = _safe_float(raw.get("shields", raw.get("shield", 0.0)), 0.0, 2)
    energy = _safe_float(raw.get("energy", 0.0), 0.0, 2)
    cooldown = _safe_float(raw.get("cooldown", raw.get("weapon_cooldown", raw.get("weapon-cooldown", 0.0))), 0.0, 2)
    return {
        "tag": _safe_int(raw.get("tag", raw.get("id", default_tag)), default_tag),
        "type": utype,
        "x": _safe_float(raw.get("x", default_x), default_x, 2),
        "y": _safe_float(raw.get("y", default_y), default_y, 2),
        "hp": hp,
        "max-hp": max_hp,
        "shields": shields,
        "energy": energy,
        "cooldown": cooldown,
        "sieged": bool(raw.get("sieged", raw.get("is_sieged", False))),
        "burrowed": bool(raw.get("burrowed", raw.get("is_burrowed", False))),
    }


def _normalize_units_collection(raw: Any, is_enemy: bool) -> list[dict[str, Any]]:
    units: list[dict[str, Any]] = []
    if isinstance(raw, list):
        for idx, item in enumerate(raw, start=1):
            if isinstance(item, dict):
                units.append(_normalize_unit_entry(item, idx, is_enemy=is_enemy))
    elif isinstance(raw, dict):
        idx = 1
        for utype, cnt_raw in sorted(raw.items(), key=lambda kv: str(kv[0])):
            cnt = max(0, min(40, _safe_int(cnt_raw, 0)))
            for _ in range(cnt):
                units.append(
                    _normalize_unit_entry({"type": str(utype)}, idx, is_enemy=is_enemy)
                )
                idx += 1
    units.sort(key=lambda u: (u["tag"], u["type"], u["x"], u["y"]))
    return units


def _normalize_snapshot_record(rec: dict[str, Any], frame: int, race_code: str) -> dict[str, Any]:
    mind = rec.get("mind") if isinstance(rec.get("mind"), dict) else {}
    goals = rec.get("goals") if isinstance(rec.get("goals"), dict) else {}
    tactics = rec.get("tactics") if isinstance(rec.get("tactics"), dict) else {}

    posture = str(
        rec.get("posture")
        or rec.get("combat-posture")
        or rec.get("combat_posture")
        or tactics.get("combat-posture")
        or tactics.get("combat_posture")
        or mind.get("posture")
        or "defend"
    ).strip()

    minerals = _safe_int(
        rec.get("minerals", goals.get("reserved-minerals", goals.get("reserved_minerals", 0))),
        0,
    )
    gas = _safe_int(
        rec.get("gas", rec.get("vespene", goals.get("reserved-gas", goals.get("reserved_gas", 0)))),
        0,
    )
    workers = _safe_int(
        rec.get("workers", goals.get("target-workers", goals.get("target_workers", 16))),
        16,
    )
    army_sup = _safe_int(
        rec.get("army_sup", rec.get("army-supply", goals.get("target-army-supply", 0))),
        0,
    )
    supply_used = _safe_int(
        rec.get("supply-used", rec.get("supply_used", workers + army_sup)),
        workers + army_sup,
    )
    supply_cap = _safe_int(
        rec.get("supply-cap", rec.get("supply_cap", max(15, supply_used + 8))),
        max(15, supply_used + 8),
    )
    bases = _safe_int(rec.get("bases", 1), 1)

    ally_raw = (
        rec.get("ally-units")
        if rec.get("ally-units") is not None
        else (
            rec.get("ally_units")
            if rec.get("ally_units") is not None
            else (rec.get("our_units") if rec.get("our_units") is not None else rec.get("units"))
        )
    )
    enemy_raw = (
        rec.get("enemy-units")
        if rec.get("enemy-units") is not None
        else (rec.get("enemy_units") if rec.get("enemy_units") is not None else rec.get("opp_units"))
    )

    ally_units = _normalize_units_collection(ally_raw, is_enemy=False)
    enemy_units = _normalize_units_collection(enemy_raw, is_enemy=True)

    return {
        "frame": int(frame),
        "sec": round(float(frame) / SC2_FRAMES_PER_SEC, 2),
        "race": race_code,
        "posture": posture,
        "minerals": minerals,
        "gas": gas,
        "supply-used": supply_used,
        "supply-cap": supply_cap,
        "workers": workers,
        "bases": bases,
        "ally-units": ally_units,
        "enemy-units": enemy_units,
    }


def _synthesize_snapshots_from_summary(
    summary_rec: dict[str, Any],
    race_code: str,
    frame_start: int,
    frame_end: int,
) -> list[dict[str, Any]]:
    ally_tmpl, enemy_tmpl = DEFAULT_RACE_UNIT_TEMPLATES[race_code]
    our_army_val = _safe_float(
        summary_rec.get("end_army_val", summary_rec.get("our_peak_army", 800.0)),
        800.0,
    )
    opp_army_val = _safe_float(
        summary_rec.get("opp_end_army_val", summary_rec.get("opp_peak_army", 800.0)),
        800.0,
    )
    ally_count = max(2, min(16, int(round(our_army_val / 150.0))))
    enemy_count = max(2, min(16, int(round(opp_army_val / 150.0))))
    posture = str(summary_rec.get("final_posture") or summary_rec.get("posture") or "attack").strip()
    workers = max(12, _safe_int(summary_rec.get("peak_workers", summary_rec.get("our_w6", 44)), 44))
    bases = max(1, _safe_int(summary_rec.get("peak_bases", summary_rec.get("our_bases", 2)), 2))

    span = max(0, frame_end - frame_start)
    step = max(4, int(math.ceil(span / 20.0)) if span > 80 else 4)
    frames = list(range(frame_start, frame_end + 1, step))
    if not frames:
        frames = [frame_start]
    elif frames[-1] != frame_end:
        frames.append(frame_end)

    snapshots: list[dict[str, Any]] = []
    for tick_i, f in enumerate(frames):
        dx = round(min(12.0, tick_i * 0.35), 2)
        ally_units = [
            _normalize_unit_entry(
                {
                    "tag": 10001 + i,
                    "type": ally_tmpl["type"],
                    "x": 44.0 + dx + (i % 4) * 1.25,
                    "y": 48.0 + (i // 4) * 1.25,
                    "hp": ally_tmpl["hp"],
                    "max-hp": ally_tmpl["max-hp"],
                    "shields": ally_tmpl["shields"],
                    "cooldown": 0.0,
                },
                i + 1,
                is_enemy=False,
            )
            for i in range(ally_count)
        ]
        enemy_units = [
            _normalize_unit_entry(
                {
                    "tag": 20001 + j,
                    "type": enemy_tmpl["type"],
                    "x": 64.0 + (j % 4) * 1.25,
                    "y": 60.0 + (j // 4) * 1.25,
                    "hp": enemy_tmpl["hp"],
                    "max-hp": enemy_tmpl["max-hp"],
                    "shields": enemy_tmpl["shields"],
                    "cooldown": 0.0,
                },
                j + 1,
                is_enemy=True,
            )
            for j in range(enemy_count)
        ]
        snapshots.append(
            {
                "frame": f,
                "sec": round(float(f) / SC2_FRAMES_PER_SEC, 2),
                "race": race_code,
                "posture": posture,
                "minerals": 300,
                "gas": 150,
                "supply-used": min(200, workers + ally_count * 2),
                "supply-cap": min(200, workers + ally_count * 2 + 16),
                "workers": workers,
                "bases": bases,
                "ally-units": ally_units,
                "enemy-units": enemy_units,
            }
        )
    return snapshots


def _parse_line_records(text: str) -> tuple[list[dict[str, Any]], dict[str, Any] | None]:
    rows: list[dict[str, Any]] = []
    trailing_summary: dict[str, Any] | None = None
    for raw_line in text.splitlines():
        s = raw_line.strip()
        if not s:
            continue
        if s.startswith("{") and s.endswith("}"):
            try:
                obj = json.loads(s)
            except Exception:
                obj = None
            if isinstance(obj, dict):
                if obj.get("status") == "MATCH_COMPLETED" and _extract_frame(obj) is None:
                    trailing_summary = obj
                else:
                    rows.append(obj)
                continue
        m_step = SCBOT_STEP_RE.search(s)
        if m_step:
            rows.append(
                {
                    "frame": int(m_step.group(1)),
                    "race": m_step.group(2),
                    "posture": m_step.group(9),
                    "minerals": int(m_step.group(5)),
                    "gas": int(m_step.group(6)),
                    "workers": int(m_step.group(7)),
                    "army_sup": float(m_step.group(8)),
                }
            )
            continue
        m_owm = SCBOT_OWM_RE.search(s)
        if m_owm:
            rows.append(
                {
                    "frame": int(m_owm.group(1)),
                    "bases": int(m_owm.group(2)),
                    "workers": int(m_owm.group(6)),
                }
            )
    return rows, trailing_summary


def extract_incident_fixture(
    input_path: Path | str,
    from_sec: float,
    to_sec: float,
    incident_id: str,
    race: str,
    expected_invariant: str,
    match_index: int = 0,
) -> dict[str, Any]:
    """Extract a deterministic Gate 1.5 fixture dict from telemetry `.jsonl` or summary `.json`."""
    p = Path(input_path)
    if not p.is_file():
        raise FileNotFoundError(f"Input file not found: {p}")
    if float(from_sec) < 0.0:
        raise ValueError(f"--from-sec must be >= 0.0 (got {from_sec})")
    if float(to_sec) < float(from_sec):
        raise ValueError(f"--to-sec ({to_sec}) must be >= --from-sec ({from_sec})")
    clean_id = str(incident_id or "").strip()
    if not clean_id:
        raise ValueError("--id must be non-empty")
    clean_inv = str(expected_invariant or "").strip()
    if not clean_inv:
        raise ValueError("--expect-invariant must be non-empty")
    race_code = normalize_race_code(race)

    frame_start = sec_to_frame(from_sec)
    frame_end = max(frame_start, sec_to_frame(to_sec))

    text = p.read_text(encoding="utf-8", errors="replace")
    stripped = text.strip()

    candidate_rows: list[dict[str, Any]] = []
    summary_fallback: dict[str, Any] | None = None
    parsed_whole_json = False

    if p.suffix.lower() != ".jsonl" and stripped.startswith(("{", "[")):
        try:
            whole = json.loads(stripped)
            parsed_whole_json = True
        except Exception:
            whole = None
        if parsed_whole_json:
            if isinstance(whole, list):
                candidate_rows = [r for r in whole if isinstance(r, dict)]
            elif isinstance(whole, dict):
                for list_key in ("snapshots", "frames", "timeline", "samples", "steps", "events"):
                    if isinstance(whole.get(list_key), list):
                        candidate_rows = [r for r in whole[list_key] if isinstance(r, dict)]
                        break
                if not candidate_rows and isinstance(whole.get("matches"), list) and whole["matches"]:
                    matches = [m for m in whole["matches"] if isinstance(m, dict)]
                    if matches:
                        chosen = matches[min(max(0, int(match_index)), len(matches) - 1)]
                        for list_key in ("snapshots", "frames", "timeline", "samples"):
                            if isinstance(chosen.get(list_key), list):
                                candidate_rows = [r for r in chosen[list_key] if isinstance(r, dict)]
                                break
                        summary_fallback = chosen
                elif not candidate_rows:
                    summary_fallback = whole

    if not parsed_whole_json:
        candidate_rows, summary_fallback = _parse_line_records(text)

    window_snapshots: list[tuple[int, int, dict[str, Any]]] = []
    for idx, rec in enumerate(candidate_rows):
        f = _extract_frame(rec)
        if f is None:
            continue
        if frame_start <= f <= frame_end:
            norm = _normalize_snapshot_record(rec, f, race_code)
            window_snapshots.append((f, idx, norm))

    window_snapshots.sort(key=lambda item: (item[0], item[1]))
    snapshots = [item[2] for item in window_snapshots]

    if not snapshots and summary_fallback is not None and not candidate_rows:
        snapshots = _synthesize_snapshots_from_summary(
            summary_fallback, race_code, frame_start, frame_end
        )

    return {
        "incident-id": clean_id,
        "race": race_code,
        "frame-start": frame_start,
        "frame-end": frame_end,
        "expected-invariant": clean_inv,
        "snapshots": snapshots,
    }


def _sexp_escape_str(val: str) -> str:
    escaped = (
        val.replace("\\", "\\\\")
        .replace('"', '\\"')
        .replace("\n", "\\n")
        .replace("\r", "\\r")
        .replace("\t", "\\t")
    )
    return f'"{escaped}"'


def _to_racket_sexp(value: Any, indent: int = 0) -> str:
    pad = " " * indent
    if isinstance(value, bool):
        return "#t" if value else "#f"
    if value is None:
        return "#f"
    if isinstance(value, int):
        return str(value)
    if isinstance(value, float):
        if not math.isfinite(value):
            return "0.0"
        return repr(round(value, 6))
    if isinstance(value, str):
        return _sexp_escape_str(value)
    if isinstance(value, list):
        if not value:
            return "()"
        if all(isinstance(x, (int, float, bool, str)) for x in value):
            return "(" + " ".join(_to_racket_sexp(x, 0) for x in value) + ")"
        inner = ("\n" + " " * (indent + 1)).join(_to_racket_sexp(x, indent + 1) for x in value)
        return "(" + inner + ")"
    if isinstance(value, dict):
        if not value:
            return "()"
        pairs: list[str] = []
        for k, v in value.items():
            sym = re.sub(r"[^A-Za-z0-9_.*+/<>=!?-]+", "-", str(k).strip()) or "key"
            if isinstance(v, list):
                if not v:
                    pairs.append(f"({sym})")
                else:
                    elems = ("\n" + " " * (indent + 2)).join(
                        _to_racket_sexp(item, indent + 2) for item in v
                    )
                    pairs.append(f"({sym}\n{' ' * (indent + 2)}{elems})")
            elif isinstance(v, dict):
                nested = _to_racket_sexp(v, indent + 2)
                pairs.append(f"({sym} . {nested})")
            else:
                pairs.append(f"({sym} . {_to_racket_sexp(v, 0)})")
        sep = "\n" + " " * (indent + 1)
        return "(" + sep.join(pairs) + ")"
    return _sexp_escape_str(str(value))


def serialize_fixture(fixture: dict[str, Any], fmt: str) -> str:
    mode = fmt.strip().lower()
    if mode == "json":
        return json.dumps(fixture, indent=2) + "\n"
    if mode == "sexp":
        return ";; Auto-generated Gate 1.5 incident fixture\n" + _to_racket_sexp(fixture, 0) + "\n"
    raise ValueError(f"Unsupported output format {fmt!r}; expected 'json' or 'sexp'")


def infer_output_format(output_path: Path, explicit_format: str = "auto") -> str:
    if explicit_format and explicit_format != "auto":
        return explicit_format.lower()
    suf = output_path.suffix.lower()
    if suf in (".sexp", ".rktd", ".scm"):
        return "sexp"
    return "json"


def build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Convert a telemetry .jsonl / replay summary JSON window into a Gate 1.5 fixture."
    )
    parser.add_argument("--input", required=True, type=Path, help="Input telemetry .jsonl, .log, or summary .json")
    parser.add_argument("--from-sec", required=True, type=float, help="Window start in SC2 game seconds")
    parser.add_argument("--to-sec", required=True, type=float, help="Window end in SC2 game seconds")
    parser.add_argument("--id", required=True, dest="incident_id", help="Unique incident fixture identifier")
    parser.add_argument("--race", required=True, help="Our bot race: P, T, or Z")
    parser.add_argument(
        "--expect-invariant",
        required=True,
        dest="expected_invariant",
        help="Expected Gate 1.5 dynamical invariant name",
    )
    parser.add_argument("--output", required=True, type=Path, help="Destination .sexp or .json fixture path")
    parser.add_argument(
        "--format",
        choices=["auto", "json", "sexp"],
        default="auto",
        help="Output serialization format (default: inferred from --output extension)",
    )
    parser.add_argument(
        "--match-index",
        type=int,
        default=0,
        help="Match index when --input is a multi-match summary/score JSON (default: 0)",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_arg_parser()
    args = parser.parse_args(argv)
    fixture = extract_incident_fixture(
        input_path=args.input,
        from_sec=args.from_sec,
        to_sec=args.to_sec,
        incident_id=args.incident_id,
        race=args.race,
        expected_invariant=args.expected_invariant,
        match_index=args.match_index,
    )
    out_fmt = infer_output_format(args.output, args.format)
    payload = serialize_fixture(fixture, out_fmt)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(payload, encoding="utf-8")
    print(
        f"[extract-incident-fixture] Wrote {out_fmt} fixture id={fixture['incident-id']} "
        f"race={fixture['race']} frames={fixture['frame-start']}..{fixture['frame-end']} "
        f"snapshots={len(fixture['snapshots'])} -> {args.output}"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
