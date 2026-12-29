#!/usr/bin/env python3
"""Mothman standardized decision and wave log (mothman-log/v1).

Three-layer local-first memory system:
  1. Append-only repo-tracked JSONL truth:
       memory/decisions.jsonl
       memory/waves.jsonl
  2. Deterministic materialized current state:
       memory/state.json   (< 12 KB sanitized JSON)
       memory/STATE.md     (<= 120 lines compact briefing)
  3. Rebuildable gitignored SQLite + FTS5 BM25 query index:
       .cache/memory.sqlite

Zero external dependencies (Python stdlib + sqlite3 FTS5 only). Strict ASCII.
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import re
import sqlite3
import sys
import tempfile
from collections.abc import Iterable, Sequence
from pathlib import Path
from typing import Any

SCHEMA_LOG = "mothman-log/v1"
SCHEMA_STATE = "mothman-state/v1"

REPO_ROOT_DEFAULT = Path(__file__).resolve().parents[2]
MEMORY_DIR_NAME = "memory"
DECISIONS_REL = "memory/decisions.jsonl"
WAVES_REL = "memory/waves.jsonl"
STATE_JSON_REL = "memory/state.json"
STATE_MD_REL = "memory/STATE.md"
SQLITE_REL = ".cache/memory.sqlite"

STATE_JSON_MAX_BYTES = 12 * 1024
STATE_MD_MAX_LINES = 120
SUMMARY_MAX_LEN = 200

DECISION_KINDS = frozenset({"decision", "dead_end", "question", "directive"})
WAVE_KINDS = frozenset(
    {"wave.opened", "wave.gate", "wave.film", "wave.deployed", "wave.closed"}
)
ALL_KINDS = DECISION_KINDS | WAVE_KINDS

EVIDENCE_LEVELS = frozenset(
    {
        "verified_run",
        "reproduced_test",
        "visual_film",
        "code_read",
        "user_directive",
        "hypothesis",
    }
)

STATUS_BY_KIND: dict[str, frozenset[str]] = {
    "decision": frozenset({"proposed", "accepted", "rejected", "superseded"}),
    "dead_end": frozenset({"rejected", "reopened", "superseded"}),
    "question": frozenset({"open", "resolved", "dropped", "superseded"}),
    "directive": frozenset({"active", "superseded"}),
    "wave.opened": frozenset({"active", "in_progress", "closed", "superseded"}),
    "wave.gate": frozenset({"passed", "failed", "hold", "pending", "superseded"}),
    "wave.film": frozenset({"pass", "passed", "hold", "fail", "failed", "superseded"}),
    "wave.deployed": frozenset({"live", "superseded", "rolled_back"}),
    "wave.closed": frozenset({"shipped", "superseded", "abandoned", "closed"}),
}

SPLIT_PROVENANCES = frozenset(
    {
        "train",
        "validation",
        "test",
        "ladder",
        "opening",
        "parity",
        "smoke",
        "noncombat",
        "film_repro",
        "legacy_rescue",
    }
)

SHA_FIELDS = ("source_sha", "package_sha", "model_sha", "binary_sha", "suite_sha")
DEFAULT_SEALED_POOLS: dict[str, int] = {"hsc28_virgin_2026": 124}

ID_RE = re.compile(
    r"^(dec|wav|gate|film|dep|obs|q|dir)-[0-9]{8}-[0-9]{4}-[a-z0-9][a-z0-9_-]*$"
)
SHA_RE = re.compile(r"^[0-9a-f]{7,64}$")
MD5_RE = re.compile(r"^[0-9a-f]{32}$")
TAG_RE = re.compile(r"^[a-z0-9][a-z0-9._-]*$")
FORBIDDEN_PATH_RE = re.compile(
    r"(/home/[A-Za-z0-9_.-]+|/Users/[A-Za-z0-9_.-]+|[A-Za-z]:\\Users\\)"
)
SECRET_RE = re.compile(
    r"(AIza[0-9A-Za-z_-]{35}|ghp_[0-9A-Za-z]{36}|sk-[0-9A-Za-z]{20,}|-----BEGIN [A-Z ]+PRIVATE KEY-----)"
)

PREFIX_BY_KIND = {
    "decision": "dec",
    "dead_end": "dec",
    "question": "q",
    "directive": "dir",
    "wave.opened": "wav",
    "wave.gate": "gate",
    "wave.film": "film",
    "wave.deployed": "dep",
    "wave.closed": "wav",
}


def parse_ts(value: str) -> dt.datetime:
    """Parse an RFC 3339 UTC timestamp string into an aware UTC datetime."""
    if not isinstance(value, str) or not value:
        raise ValueError("timestamp must be a non-empty string")
    raw = value[:-1] + "+00:00" if value.endswith("Z") else value
    parsed = dt.datetime.fromisoformat(raw)
    if parsed.tzinfo is None:
        raise ValueError(f"timestamp missing timezone: {value}")
    return parsed.astimezone(dt.UTC)


def fmt_ts(value: dt.datetime) -> str:
    """Format a datetime as canonical RFC 3339 UTC seconds."""
    return value.astimezone(dt.UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def check_ascii_and_hygiene(text: str, label: str) -> list[str]:
    """Verify strict ASCII (zero em/en dashes or non-ASCII), no local home paths, no secrets."""
    errors: list[str] = []
    if "\u2014" in text:
        errors.append(f"{label}: contains em-dash (U+2014)")
    if "\u2013" in text:
        errors.append(f"{label}: contains en-dash (U+2013)")
    bad = [ch for ch in text if ord(ch) >= 128]
    if bad:
        sample = ", ".join(f"U+{ord(c):04X}" for c in sorted(set(bad))[:5])
        errors.append(f"{label}: contains non-ASCII characters ({sample})")
    m_path = FORBIDDEN_PATH_RE.search(text)
    if m_path:
        errors.append(f"{label}: contains forbidden local path ({m_path.group(1)})")
    m_sec = SECRET_RE.search(text)
    if m_sec:
        errors.append(f"{label}: contains forbidden secret pattern")
    return errors


def _validate_record_shape(
    rec: Any, *, source_name: str, lineno: int, expected_kinds: frozenset[str]
) -> list[str]:
    prefix = f"{source_name}:{lineno}"
    if not isinstance(rec, dict):
        return [f"{prefix}: record must be a JSON object"]
    errs: list[str] = check_ascii_and_hygiene(
        json.dumps(rec, ensure_ascii=False, separators=(",", ":")), prefix
    )

    if rec.get("schema") != SCHEMA_LOG:
        errs.append(f"{prefix}: schema must be {SCHEMA_LOG!r}")

    rid = rec.get("id")
    if not isinstance(rid, str) or not ID_RE.fullmatch(rid):
        errs.append(f"{prefix}: invalid id {rid!r}")

    kind = rec.get("kind")
    if not isinstance(kind, str) or kind not in ALL_KINDS:
        errs.append(f"{prefix}: unknown kind {kind!r}")
    elif kind not in expected_kinds:
        errs.append(f"{prefix}: kind {kind!r} does not belong in {source_name}")

    rec_dt = None
    vf_dt = None
    vu_dt = None
    for field in ("recorded_at", "valid_from"):
        try:
            parsed = parse_ts(rec.get(field))
            if field == "recorded_at":
                rec_dt = parsed
            else:
                vf_dt = parsed
        except ValueError as exc:
            errs.append(f"{prefix}: {field} invalid ({exc})")

    vu = rec.get("valid_until")
    if vu is not None:
        try:
            vu_dt = parse_ts(vu)
        except ValueError as exc:
            errs.append(f"{prefix}: valid_until invalid ({exc})")
    if vf_dt is not None and vu_dt is not None and vu_dt < vf_dt:
        errs.append(f"{prefix}: valid_until precedes valid_from")
    _ = rec_dt

    wave_id = rec.get("wave_id")
    if wave_id is not None and (not isinstance(wave_id, str) or not wave_id.strip()):
        errs.append(f"{prefix}: wave_id must be a non-empty string or null")

    actor = rec.get("actor")
    if not isinstance(actor, str) or not actor.strip():
        errs.append(f"{prefix}: actor must be a non-empty string")

    ev = rec.get("evidence_level")
    if not isinstance(ev, str) or ev not in EVIDENCE_LEVELS:
        errs.append(f"{prefix}: invalid evidence_level {ev!r}")

    status = rec.get("status")
    if (
        isinstance(kind, str)
        and kind in STATUS_BY_KIND
        and (not isinstance(status, str) or status not in STATUS_BY_KIND[kind])
    ):
        errs.append(f"{prefix}: invalid status {status!r} for kind {kind!r}")

    for edge_field in ("supersedes", "closes"):
        val = rec.get(edge_field)
        if edge_field == "closes" and val is None:
            continue
        if not isinstance(val, list) or not all(
            isinstance(x, str) and x for x in val
        ):
            errs.append(f"{prefix}: {edge_field} must be a list of record IDs")

    refs = rec.get("refs")
    if not isinstance(refs, dict):
        errs.append(f"{prefix}: refs must be an object")
    else:
        for sf in SHA_FIELDS:
            sv = refs.get(sf)
            if sv is not None and (not isinstance(sv, str) or not SHA_RE.fullmatch(sv)):
                errs.append(f"{prefix}: refs.{sf} must be 7-64 lowercase hex ({sv!r})")
        arts = refs.get("artifacts")
        if arts is not None and (
            not isinstance(arts, list)
            or not all(isinstance(a, str) and a and not a.startswith("/") for a in arts)
        ):
            errs.append(f"{prefix}: refs.artifacts must be a list of relative paths")
        bseqs = refs.get("board_seqs")
        if bseqs is not None and (
            not isinstance(bseqs, list) or not all(type(x) is int for x in bseqs)
        ):
            errs.append(f"{prefix}: refs.board_seqs must be a list of ints")

    entities = rec.get("entities")
    if not isinstance(entities, list) or not all(
        isinstance(e, str) and e.strip() for e in entities
    ):
        errs.append(f"{prefix}: entities must be a list of non-empty strings")

    tags = rec.get("tags")
    if not isinstance(tags, list) or not all(
        isinstance(t, str) and TAG_RE.fullmatch(t) for t in tags
    ):
        errs.append(f"{prefix}: tags must be lowercase kebab-case strings")

    summary = rec.get("summary")
    if not isinstance(summary, str) or not summary.strip():
        errs.append(f"{prefix}: summary must be a non-empty string")
    elif len(summary) > SUMMARY_MAX_LEN:
        errs.append(
            f"{prefix}: summary length {len(summary)} exceeds {SUMMARY_MAX_LEN}"
        )

    payload = rec.get("payload")
    if not isinstance(payload, dict):
        errs.append(f"{prefix}: payload must be an object")
        return errs

    if kind == "dead_end":
        ri = payload.get("reopen_if")
        if not isinstance(ri, str) or not ri.strip():
            errs.append(f"{prefix}: dead_end payload requires non-empty reopen_if")

    if kind in WAVE_KINDS and not wave_id:
        errs.append(f"{prefix}: {kind} requires non-empty wave_id")

    if kind == "wave.gate":
        for req in ("gate_name", "suite_id", "scorecard_version", "comparable_group"):
            val = payload.get(req)
            if not isinstance(val, str) or not val.strip():
                errs.append(f"{prefix}: wave.gate payload requires {req}")
        sp = payload.get("split_provenance")
        if not isinstance(sp, str) or sp not in SPLIT_PROVENANCES:
            errs.append(f"{prefix}: wave.gate invalid split_provenance {sp!r}")
        spd = payload.get("sealed_pool_delta")
        if spd is not None:
            if not isinstance(spd, dict):
                errs.append(f"{prefix}: sealed_pool_delta must be an object")
            else:
                pool = spd.get("pool")
                spent = spd.get("origins_spent")
                if not isinstance(pool, str) or not pool.strip():
                    errs.append(f"{prefix}: sealed_pool_delta.pool required")
                if type(spent) is not int or spent < 0:
                    errs.append(
                        f"{prefix}: sealed_pool_delta.origins_spent must be int >= 0"
                    )
                if sp == "train":
                    errs.append(
                        f"{prefix}: train gate must never reference sealed pool {pool!r}"
                    )
        if sp == "train":
            sid = str(payload.get("suite_id", "")).lower()
            if any(tok in sid for tok in ("blind", "hsc28_virgin", "reserved")):
                errs.append(
                    f"{prefix}: train gate suite_id {sid!r} leaks sealed pool"
                )

    if kind == "wave.deployed":
        if isinstance(refs, dict):
            for req_sha in ("source_sha", "model_sha"):
                if not refs.get(req_sha):
                    errs.append(f"{prefix}: wave.deployed requires refs.{req_sha}")
        for req_id in ("deploy_run_id", "readback_run_id"):
            if type(payload.get(req_id)) is not int or payload[req_id] <= 0:
                errs.append(f"{prefix}: wave.deployed requires positive int {req_id}")
        if type(payload.get("controls_untouched")) is not bool:
            errs.append(
                f"{prefix}: wave.deployed requires boolean controls_untouched"
            )
        md5s = payload.get("rust_accounts_md5")
        if not isinstance(md5s, dict) or not md5s:
            errs.append(f"{prefix}: wave.deployed requires non-empty rust_accounts_md5")
        else:
            for acct, digest in md5s.items():
                if not isinstance(acct, str) or not isinstance(digest, str) or not MD5_RE.fullmatch(digest):
                    errs.append(
                        f"{prefix}: invalid rust_accounts_md5 entry {acct!r}={digest!r}"
                    )

    return errs


def load_jsonl(path: Path) -> tuple[list[dict[str, Any]], list[str]]:
    """Read a JSONL file, verifying strict ASCII and valid JSON lines."""
    if not path.is_file():
        return [], []
    raw = path.read_text(encoding="utf-8")
    errors = check_ascii_and_hygiene(raw, path.name)
    records: list[dict[str, Any]] = []
    for lineno, line in enumerate(raw.splitlines(), 1):
        stripped = line.strip()
        if not stripped:
            continue
        try:
            obj = json.loads(stripped)
        except json.JSONDecodeError as exc:
            errors.append(f"{path.name}:{lineno}: invalid JSON ({exc.msg})")
            continue
        records.append(obj)
    return records, errors


def load_all_records(
    repo_root: Path,
) -> tuple[list[dict[str, Any]], list[dict[str, Any]], list[str]]:
    """Load decisions.jsonl and waves.jsonl with shape and cross-record checks."""
    dec_path = repo_root / DECISIONS_REL
    wav_path = repo_root / WAVES_REL
    decisions, dec_errs = load_jsonl(dec_path)
    waves, wav_errs = load_jsonl(wav_path)
    errors = dec_errs + wav_errs

    for idx, rec in enumerate(decisions, 1):
        errors.extend(
            _validate_record_shape(
                rec,
                source_name="decisions.jsonl",
                lineno=idx,
                expected_kinds=DECISION_KINDS,
            )
        )
    for idx, rec in enumerate(waves, 1):
        errors.extend(
            _validate_record_shape(
                rec,
                source_name="waves.jsonl",
                lineno=idx,
                expected_kinds=WAVE_KINDS,
            )
        )

    all_recs = decisions + waves
    by_id: dict[str, dict[str, Any]] = {}
    for rec in all_recs:
        rid = rec.get("id")
        if not isinstance(rid, str):
            continue
        if rid in by_id:
            errors.append(f"duplicate record id {rid!r}")
        else:
            by_id[rid] = rec

    # Check supersession / closure target existence and acyclicity
    graph: dict[str, list[str]] = {}
    for rec in all_recs:
        rid = rec.get("id")
        if not isinstance(rid, str):
            continue
        targets: list[str] = []
        for field in ("supersedes", "closes"):
            vals = rec.get(field)
            if isinstance(vals, list):
                for tgt in vals:
                    if tgt == rid:
                        errors.append(f"{rid}: cannot reference itself in {field}")
                    elif tgt not in by_id:
                        errors.append(
                            f"{rid}: {field} target {tgt!r} does not exist"
                        )
                    else:
                        targets.append(tgt)
        graph[rid] = targets

    # Cycle detection (DFS 3-color)
    color: dict[str, int] = {}

    def dfs(node: str) -> None:
        color[node] = 1
        for nxt in graph.get(node, ()):
            c = color.get(nxt, 0)
            if c == 1:
                errors.append(f"supersession cycle detected involving {node!r} -> {nxt!r}")
            elif c == 0:
                dfs(nxt)
        color[node] = 2

    for nid in list(graph):
        if color.get(nid, 0) == 0:
            dfs(nid)

    # Check monotonic sealed pool budgets across chronological waves
    budget_errors = _check_sealed_budgets(decisions, waves)
    errors.extend(budget_errors)

    return decisions, waves, errors


def _initial_sealed_pools(
    decisions: Sequence[dict[str, Any]], waves: Sequence[dict[str, Any]]
) -> dict[str, int]:
    pools = dict(DEFAULT_SEALED_POOLS)
    for rec in (*decisions, *waves):
        payload = rec.get("payload")
        if not isinstance(payload, dict):
            continue
        declared = payload.get("sealed_pools")
        if isinstance(declared, dict):
            for name, initial in declared.items():
                if isinstance(name, str) and type(initial) is int and initial >= 0:
                    pools[name] = initial
    return pools


def _check_sealed_budgets(
    decisions: Sequence[dict[str, Any]], waves: Sequence[dict[str, Any]]
) -> list[str]:
    errors: list[str] = []
    pools = _initial_sealed_pools(decisions, waves)
    spent: dict[str, int] = {k: 0 for k in pools}
    ordered_waves = sorted(
        waves,
        key=lambda r: (
            parse_ts(r["valid_from"])
            if _safe_ts(r.get("valid_from"))
            else dt.datetime.min.replace(tzinfo=dt.UTC),
            str(r.get("id", "")),
        ),
    )
    for rec in ordered_waves:
        if rec.get("kind") != "wave.gate":
            continue
        payload = rec.get("payload")
        if not isinstance(payload, dict):
            continue
        spd = payload.get("sealed_pool_delta")
        if not isinstance(spd, dict):
            continue
        pool = spd.get("pool")
        delta = spd.get("origins_spent")
        if not isinstance(pool, str) or type(delta) is not int:
            continue
        if pool not in pools:
            errors.append(
                f"{rec.get('id')}: unknown sealed pool {pool!r} (declare in directive payload.sealed_pools)"
            )
            continue
        spent[pool] = spent.get(pool, 0) + delta
        rem = pools[pool] - spent[pool]
        if rem < 0:
            errors.append(
                f"{rec.get('id')}: sealed pool {pool!r} overdrawn (initial={pools[pool]}, spent={spent[pool]}, remaining={rem})"
            )
    return errors


def _safe_ts(val: Any) -> dt.datetime | None:
    try:
        return parse_ts(val)
    except ValueError:
        return None


def _sort_records(records: Sequence[dict[str, Any]]) -> list[dict[str, Any]]:
    return sorted(
        records,
        key=lambda r: (
            parse_ts(r["valid_from"]),
            parse_ts(r["recorded_at"]),
            r["id"],
        ),
    )


def compute_effective_lifecycle(
    records: Sequence[dict[str, Any]],
    *,
    as_of: dt.datetime | None = None,
    recorded_as_of: dt.datetime | None = None,
) -> dict[str, dict[str, Any]]:
    """Compute effective status and valid_until per record via supersession/closure edges."""
    scoped: list[dict[str, Any]] = []
    for rec in _sort_records(records):
        vf = parse_ts(rec["valid_from"])
        ra = parse_ts(rec["recorded_at"])
        if as_of is not None and vf > as_of:
            continue
        if recorded_as_of is not None and ra > recorded_as_of:
            continue
        scoped.append(rec)

    eff_until: dict[str, dt.datetime | None] = {}
    superseded_by: dict[str, str] = {}
    closed_by: dict[str, str] = {}

    for rec in scoped:
        vu = parse_ts(rec["valid_until"]) if rec.get("valid_until") else None
        eff_until[rec["id"]] = vu

    for rec in scoped:
        vf = parse_ts(rec["valid_from"])
        for tgt in rec.get("supersedes") or ():
            if tgt in eff_until:
                prev = eff_until[tgt]
                eff_until[tgt] = vf if prev is None or vf < prev else prev
                superseded_by[tgt] = rec["id"]
        for tgt in rec.get("closes") or ():
            if tgt in eff_until:
                prev = eff_until[tgt]
                eff_until[tgt] = vf if prev is None or vf < prev else prev
                closed_by[tgt] = rec["id"]

    result: dict[str, dict[str, Any]] = {}
    for rec in scoped:
        rid = rec["id"]
        vu = eff_until[rid]
        active = True
        if vu is not None:
            if as_of is None:
                active = False
            else:
                active = vu > as_of
        eff_status = rec["status"]
        if rid in superseded_by and not active:
            eff_status = "superseded"
        elif rid in closed_by and not active:
            eff_status = "resolved" if rec["kind"] == "question" else "closed"
        result[rid] = {
            "record": rec,
            "effective_valid_until": fmt_ts(vu) if vu is not None else None,
            "effective_status": eff_status,
            "superseded_by": superseded_by.get(rid),
            "closed_by": closed_by.get(rid),
            "is_currently_valid": active,
        }
    return result


def _compact_gate_frontier(rec: dict[str, Any]) -> dict[str, Any]:
    payload = rec["payload"]
    metrics = payload.get("metrics") if isinstance(payload.get("metrics"), dict) else {}
    keep_keys = (
        "wins",
        "losses",
        "draws",
        "trade_net",
        "trade_per_game",
        "h2h_vs_prev_trade",
        "active_engaged_pct",
        "per_ctx_jsd_bits",
        "action_mix_jsd_bits",
        "thrash",
        "red_casters",
        "ability_rejects",
        "score",
        "nc25_01_score",
        "nc25_02_score",
    )
    entry: dict[str, Any] = {
        "wave_id": rec["wave_id"],
        "gate_id": rec["id"],
        "status": rec["status"],
        "scorecard_version": payload["scorecard_version"],
        "suite_id": payload["suite_id"],
        "split_provenance": payload["split_provenance"],
    }
    for k in keep_keys:
        if k in metrics and metrics[k] is not None:
            entry[k] = metrics[k]
    return entry


def project_state(
    decisions: Sequence[dict[str, Any]],
    waves: Sequence[dict[str, Any]],
    *,
    as_of: dt.datetime | None = None,
    recorded_as_of: dt.datetime | None = None,
) -> dict[str, Any]:
    """Deterministically fold decisions + waves into mothman-state/v1."""
    all_recs = list(decisions) + list(waves)
    lifecycle = compute_effective_lifecycle(
        all_recs, as_of=as_of, recorded_as_of=recorded_as_of
    )

    scoped_decisions = [
        lifecycle[r["id"]]["record"]
        for r in _sort_records(decisions)
        if r["id"] in lifecycle
    ]
    scoped_waves = [
        lifecycle[r["id"]]["record"]
        for r in _sort_records(waves)
        if r["id"] in lifecycle
    ]

    max_rec_ts: dt.datetime | None = None
    for rec in (*scoped_decisions, *scoped_waves):
        ts = parse_ts(rec["recorded_at"])
        if max_rec_ts is None or ts > max_rec_ts:
            max_rec_ts = ts
    rebuilt_at = (
        fmt_ts(as_of)
        if as_of is not None
        else (fmt_ts(max_rec_ts) if max_rec_ts is not None else "1970-01-01T00:00:00Z")
    )

    head_dec = scoped_decisions[-1]["id"] if scoped_decisions else None
    head_wav = scoped_waves[-1]["id"] if scoped_waves else None

    # Live production: latest currently-valid wave.deployed with status == live
    live_production: dict[str, Any] | None = None
    for rec in scoped_waves:
        if rec["kind"] != "wave.deployed":
            continue
        info = lifecycle[rec["id"]]
        if not info["is_currently_valid"] or info["effective_status"] != "live":
            continue
        refs = rec["refs"]
        payload = rec["payload"]
        live_production = {
            "wave_id": rec["wave_id"],
            "deploy_id": rec["id"],
            "source_sha": refs.get("source_sha"),
            "package_sha": refs.get("package_sha"),
            "model_sha": refs.get("model_sha"),
            "binary_sha": refs.get("binary_sha"),
            "competition_id": payload.get("competition_id"),
            "deploy_run_id": payload.get("deploy_run_id"),
            "readback_run_id": payload.get("readback_run_id"),
            "controls_untouched": payload.get("controls_untouched"),
            "deployed_at": rec["valid_from"],
            "rust_accounts_md5": dict(sorted(payload.get("rust_accounts_md5", {}).items())),
        }

    # Wave states & active wave
    wave_meta: dict[str, dict[str, Any]] = {}
    for rec in scoped_waves:
        wid = rec["wave_id"]
        wm = wave_meta.setdefault(
            wid,
            {
                "wave_id": wid,
                "parent_wave_id": None,
                "runtime_root": None,
                "status": "in_progress",
                "scorecard_version": None,
                "opened_at": None,
                "closed_at": None,
                "owners": {},
                "gates": {},
                "source_sha": None,
                "model_sha": None,
                "summary": "",
            },
        )
        refs = rec.get("refs") or {}
        if refs.get("source_sha"):
            wm["source_sha"] = refs["source_sha"]
        if refs.get("model_sha"):
            wm["model_sha"] = refs["model_sha"]
        payload = rec["payload"]
        if rec["kind"] == "wave.opened":
            wm["opened_at"] = rec["valid_from"]
            wm["parent_wave_id"] = payload.get("parent_wave_id")
            wm["runtime_root"] = payload.get("runtime_root")
            wm["scorecard_version"] = payload.get("scorecard_version")
            wm["status"] = rec["status"]
            wm["summary"] = rec["summary"]
            if isinstance(payload.get("owners"), dict):
                wm["owners"] = dict(sorted(payload["owners"].items()))
            if isinstance(payload.get("required_gates"), list):
                for gname in payload["required_gates"]:
                    wm["gates"].setdefault(str(gname), "pending")
            elif isinstance(payload.get("gates"), dict):
                for gname, gstat in payload["gates"].items():
                    wm["gates"][str(gname)] = str(gstat)
        elif rec["kind"] == "wave.gate":
            gname = payload["gate_name"]
            wm["gates"][gname] = rec["status"]
            if not wm["scorecard_version"]:
                wm["scorecard_version"] = payload.get("scorecard_version")
        elif rec["kind"] == "wave.film":
            wm["gates"]["film"] = rec["status"]
        elif rec["kind"] == "wave.deployed":
            wm["gates"]["deploy"] = rec["status"]
        elif rec["kind"] == "wave.closed":
            wm["status"] = rec["status"]
            wm["closed_at"] = rec["valid_from"]
            wm["summary"] = rec["summary"]

    active_wave: dict[str, Any] | None = None
    open_waves = [
        wm
        for wm in wave_meta.values()
        if wm["closed_at"] is None and wm["status"] in ("active", "in_progress")
    ]
    if open_waves:
        aw = open_waves[-1]
        active_wave = {
            "wave_id": aw["wave_id"],
            "parent_wave_id": aw["parent_wave_id"],
            "runtime_root": aw["runtime_root"],
            "status": aw["status"],
            "scorecard_version": aw["scorecard_version"],
            "opened_at": aw["opened_at"],
            "owners": aw["owners"],
            "gates": aw["gates"],
            "summary": aw["summary"],
        }

    # Sealed budgets
    pools_init = _initial_sealed_pools(scoped_decisions, scoped_waves)
    sealed_budgets: dict[str, dict[str, Any]] = {
        name: {"initial": init, "spent": 0, "remaining": init}
        for name, init in sorted(pools_init.items())
    }
    for rec in scoped_waves:
        if rec["kind"] != "wave.gate":
            continue
        spd = rec["payload"].get("sealed_pool_delta")
        if isinstance(spd, dict):
            pool = spd.get("pool")
            delta = spd.get("origins_spent", 0)
            if isinstance(pool, str) and pool in sealed_budgets and type(delta) is int:
                sealed_budgets[pool]["spent"] += delta
                sealed_budgets[pool]["remaining"] = (
                    sealed_budgets[pool]["initial"] - sealed_budgets[pool]["spent"]
                )

    # Metric frontier per comparable_group (latest passed or valid gate)
    metric_frontier: dict[str, dict[str, Any]] = {}
    for rec in scoped_waves:
        if rec["kind"] != "wave.gate":
            continue
        info = lifecycle[rec["id"]]
        if not info["is_currently_valid"]:
            continue
        cg = rec["payload"]["comparable_group"]
        if rec["status"] in ("passed", "hold"):
            metric_frontier[cg] = _compact_gate_frontier(rec)

    open_questions: list[str] = []
    active_decision_ids: list[str] = []
    active_directive_ids: list[str] = []
    recent_dead_end_ids: list[str] = []

    for rec in scoped_decisions:
        info = lifecycle[rec["id"]]
        if not info["is_currently_valid"]:
            continue
        k = rec["kind"]
        st = info["effective_status"]
        if k == "question" and st == "open":
            open_questions.append(rec["id"])
        elif k == "decision" and st == "accepted":
            active_decision_ids.append(rec["id"])
        elif k == "directive" and st == "active":
            active_directive_ids.append(rec["id"])
        elif k == "dead_end" and st == "rejected":
            recent_dead_end_ids.append(rec["id"])

    return {
        "schema": SCHEMA_STATE,
        "rebuilt_at": rebuilt_at,
        "record_counts": {
            "decisions": len(scoped_decisions),
            "waves": len(scoped_waves),
        },
        "head_record_ids": {
            "decisions": head_dec,
            "waves": head_wav,
        },
        "live_production": live_production,
        "active_wave": active_wave,
        "sealed_budgets": sealed_budgets,
        "metric_frontier": metric_frontier,
        "open_questions": open_questions,
        "active_decision_ids": active_decision_ids,
        "active_directive_ids": active_directive_ids,
        "recent_dead_end_ids": recent_dead_end_ids,
    }


def _short_sha(sha: str | None) -> str:
    return sha[:12] if isinstance(sha, str) and sha else "-"


def render_state_md(
    state: dict[str, Any],
    decisions: Sequence[dict[str, Any]],
    waves: Sequence[dict[str, Any]],
) -> str:
    """Render deterministic compact memory/STATE.md (<= 120 lines, strict ASCII)."""
    dec_by_id = {r["id"]: r for r in decisions}
    lines: list[str] = [
        "# Mothman Current State (`memory/STATE.md`)",
        "",
        f"Auto-generated by `tools/eval-loop/mem.py rebuild` at `{state['rebuilt_at']}`. Do not hand-edit.",
        "",
        "## Live Production",
    ]
    lp = state.get("live_production")
    if lp:
        lines.extend(
            [
                f"- Wave: `{lp['wave_id']}` (deployed `{lp['deployed_at']}`, Competition #{lp.get('competition_id', '-')})",
                f"- SHAs: source `{_short_sha(lp.get('source_sha'))}` | package `{_short_sha(lp.get('package_sha'))}` | model `{_short_sha(lp.get('model_sha'))}` | binary `{_short_sha(lp.get('binary_sha'))}`",
                f"- AI Arena runs: deploy `{lp['deploy_run_id']}` | readback `{lp['readback_run_id']}` | Racket controls untouched: `{lp['controls_untouched']}`",
            ]
        )
    else:
        lines.append("- None recorded yet.")

    lines.extend(["", "## Active Wave"])
    aw = state.get("active_wave")
    if aw:
        gates_str = ", ".join(f"{k}={v}" for k, v in aw.get("gates", {}).items()) or "none"
        lines.extend(
            [
                f"- Wave: `{aw['wave_id']}` (`{aw['status']}`, parent `{aw.get('parent_wave_id') or '-'}`)",
                f"- Runtime: `{aw.get('runtime_root') or '-'}` | Scorecard: `{aw.get('scorecard_version') or '-'}`",
                f"- Gates: {gates_str}",
                f"- Goal: {aw.get('summary') or '-'}",
            ]
        )
    else:
        lines.append("- No active wave.")

    lines.extend(["", "## Sealed Budgets"])
    for pool, info in sorted(state.get("sealed_budgets", {}).items()):
        lines.append(
            f"- `{pool}`: **{info['remaining']} remaining** ({info['spent']}/{info['initial']} spent)"
        )

    lines.extend(
        [
            "",
            "## Comparable Metric Frontier",
            "",
            "| Comparable Group | Wave | Record | Trade Net | Per-Ctx JSD | ActionMix JSD | Red Casters | Rejects |",
            "| :--- | :--- | :--- | ---: | ---: | ---: | ---: | ---: |",
        ]
    )
    for cg, m in sorted(state.get("metric_frontier", {}).items()):
        if "wins" in m:
            rec_str = f"{m['wins']}W-{m.get('losses', 0)}L-{m.get('draws', 0)}D"
        else:
            rec_str = m.get("status", "-")
        tnet = f"{m['trade_net']:+,.1f}" if isinstance(m.get("trade_net"), (int, float)) else (
            f"h2h {m['h2h_vs_prev_trade']:+,.1f}" if isinstance(m.get("h2h_vs_prev_trade"), (int, float)) else "-"
        )
        pjsd = f"{m['per_ctx_jsd_bits']:.4f}" if isinstance(m.get("per_ctx_jsd_bits"), (int, float)) else "-"
        ajsd = f"{m['action_mix_jsd_bits']:.4f}" if isinstance(m.get("action_mix_jsd_bits"), (int, float)) else "-"
        rc = str(m["red_casters"]) if m.get("red_casters") is not None else "-"
        rej = str(m["ability_rejects"]) if m.get("ability_rejects") is not None else "-"
        lines.append(
            f"| `{cg}` | `{m['wave_id']}` | {rec_str} | {tnet} | {pjsd} | {ajsd} | {rc} | {rej} |"
        )

    lines.extend(["", "## Open Questions"])
    oqs = state.get("open_questions", [])
    if oqs:
        for qid in oqs[:10]:
            rec = dec_by_id.get(qid)
            if rec:
                prio = rec["payload"].get("priority", "-")
                lines.append(f"- `{qid}` [{prio}] ({rec.get('wave_id') or '-'}): {rec['summary']}")
    else:
        lines.append("- None.")

    lines.extend(["", "## Active Decisions & Directives"])
    for did in (*state.get("active_directive_ids", []), *state.get("active_decision_ids", []))[:12]:
        rec = dec_by_id.get(did)
        if rec:
            lines.append(f"- `{did}` [{rec['kind']}] ({rec.get('wave_id') or '-'}): {rec['summary']}")

    lines.extend(["", "## Recent Rejected Dead Ends (Do Not Repeat Without Trigger)"])
    rdes = state.get("recent_dead_end_ids", [])
    if rdes:
        for did in rdes[-6:]:
            rec = dec_by_id.get(did)
            if rec:
                ri = rec["payload"].get("reopen_if", "")
                lines.append(f"- `{did}` ({rec.get('wave_id') or '-'}): {rec['summary']}")
                if ri:
                    lines.append(f"  - Reopen only if: {ri}")
    else:
        lines.append("- None.")

    # Enforce <= 120 lines cleanly
    if len(lines) > STATE_MD_MAX_LINES:
        lines = lines[: STATE_MD_MAX_LINES - 1] + [
            "... (truncated; query `tools/eval-loop/mem.py status` or `search`)"
        ]
    return "\n".join(lines) + "\n"


def format_status_cli(
    state: dict[str, Any], decisions: Sequence[dict[str, Any]]
) -> str:
    """Compact < 40-line CLI readout for agents and humans."""
    dec_by_id = {r["id"]: r for r in decisions}
    lines: list[str] = [
        f"MOTHMAN MEMORY STATUS (rebuilt={state['rebuilt_at']}, decisions={state['record_counts']['decisions']}, waves={state['record_counts']['waves']})"
    ]
    lp = state.get("live_production")
    if lp:
        lines.append(
            f"LIVE: {lp['wave_id']} | src={_short_sha(lp.get('source_sha'))} pkg={_short_sha(lp.get('package_sha'))} "
            f"model={_short_sha(lp.get('model_sha'))} bin={_short_sha(lp.get('binary_sha'))}"
        )
        lines.append(
            f"      deploy={lp['deploy_run_id']} readback={lp['readback_run_id']} "
            f"controls_untouched={lp['controls_untouched']} at={lp['deployed_at']}"
        )
    else:
        lines.append("LIVE: none")

    aw = state.get("active_wave")
    if aw:
        gates = " ".join(f"{k}:{v}" for k, v in aw.get("gates", {}).items()) or "none"
        lines.append(
            f"ACTIVE WAVE: {aw['wave_id']} ({aw['status']}) runtime={aw.get('runtime_root') or '-'}"
        )
        lines.append(f"             gates=[{gates}]")
    else:
        lines.append("ACTIVE WAVE: none")

    budgets = " | ".join(
        f"{p}={b['remaining']}/{b['initial']} rem ({b['spent']} spent)"
        for p, b in sorted(state.get("sealed_budgets", {}).items())
    )
    lines.append(f"SEALED BUDGETS: {budgets or 'none'}")

    lines.append("FRONTIER (current era):")
    frontier_items = sorted(state.get("metric_frontier", {}).items())
    active_era = (state.get("active_wave") or {}).get("scorecard_version") or "v3-d3-d6"
    current_items = [
        (cg, m) for cg, m in frontier_items if m.get("scorecard_version") == active_era
    ]
    archived_items = [
        (cg, m) for cg, m in frontier_items if m.get("scorecard_version") != active_era
    ]
    shown_items = current_items if current_items else frontier_items
    for cg, m in shown_items[:10]:
        parts = [f"{cg} [{m['wave_id']}]"]
        if "wins" in m:
            parts.append(f"{m['wins']}W-{m.get('losses', 0)}L-{m.get('draws', 0)}D")
        if isinstance(m.get("trade_net"), (int, float)):
            parts.append(f"trade={m['trade_net']:+,.1f}")
        elif isinstance(m.get("h2h_vs_prev_trade"), (int, float)):
            parts.append(f"h2h={m['h2h_vs_prev_trade']:+,.1f}")
        if isinstance(m.get("per_ctx_jsd_bits"), (int, float)):
            parts.append(f"pJSD={m['per_ctx_jsd_bits']:.4f}")
        elif isinstance(m.get("action_mix_jsd_bits"), (int, float)):
            parts.append(f"aJSD={m['action_mix_jsd_bits']:.4f}")
        if m.get("red_casters") is not None:
            parts.append(f"red={m['red_casters']}")
        if m.get("ability_rejects") is not None:
            parts.append(f"rej={m['ability_rejects']}")
        lines.append("  - " + " | ".join(parts))
    if current_items and archived_items:
        lines.append(
            f"  (+ {len(archived_items)} archived pre-audit era groups; inspect with `mem.py history --group <name>`)"
        )

    oqs = state.get("open_questions", [])
    lines.append(f"OPEN QUESTIONS ({len(oqs)}):")
    for qid in oqs[:6]:
        rec = dec_by_id.get(qid)
        if rec:
            prio = rec["payload"].get("priority", "-")
            lines.append(f"  - {qid} [{prio}] {rec['summary'][:100]}")

    rdes = state.get("recent_dead_end_ids", [])
    lines.append(
        f"DECISIONS: {len(state.get('active_directive_ids', []))} directives, "
        f"{len(state.get('active_decision_ids', []))} active decisions, {len(rdes)} dead ends"
    )
    for did in rdes[-3:]:
        rec = dec_by_id.get(did)
        if rec:
            lines.append(f"  - [DEAD_END] {did} ({rec.get('wave_id') or '-'}): {rec['summary'][:95]}")

    return "\n".join(lines[:39])


def _atomic_write_text(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(dir=str(path.parent), prefix=f".{path.name}.", suffix=".tmp")
    tmp_path = Path(tmp_name)
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(text)
            fh.flush()
            os.fsync(fh.fileno())
        tmp_path.replace(path)
    except Exception:
        tmp_path.unlink(missing_ok=True)
        raise


def build_sqlite_index(
    repo_root: Path,
    decisions: Sequence[dict[str, Any]],
    waves: Sequence[dict[str, Any]],
) -> Path:
    """Atomically rebuild .cache/memory.sqlite with normalized tables + FTS5 BM25."""
    db_path = repo_root / SQLITE_REL
    db_path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(dir=str(db_path.parent), prefix=".memory.", suffix=".sqlite.tmp")
    os.close(fd)
    tmp_path = Path(tmp_name)

    all_recs = [(r, "decisions.jsonl", i) for i, r in enumerate(decisions, 1)] + [
        (r, "waves.jsonl", i) for i, r in enumerate(waves, 1)
    ]
    lifecycle = compute_effective_lifecycle([r for r, _, _ in all_recs])

    try:
        conn = sqlite3.connect(str(tmp_path))
        try:
            conn.executescript(
                """
                PRAGMA journal_mode=OFF;
                PRAGMA synchronous=OFF;

                CREATE TABLE records (
                    id TEXT PRIMARY KEY,
                    source_file TEXT NOT NULL,
                    seq INTEGER NOT NULL,
                    kind TEXT NOT NULL,
                    recorded_at TEXT NOT NULL,
                    valid_from TEXT NOT NULL,
                    valid_until TEXT,
                    effective_valid_until TEXT,
                    wave_id TEXT,
                    actor TEXT NOT NULL,
                    evidence_level TEXT NOT NULL,
                    status TEXT NOT NULL,
                    effective_status TEXT NOT NULL,
                    is_currently_valid INTEGER NOT NULL,
                    summary TEXT NOT NULL,
                    raw_json TEXT NOT NULL
                );

                CREATE TABLE waves (
                    wave_id TEXT PRIMARY KEY,
                    parent_wave_id TEXT,
                    status TEXT NOT NULL,
                    opened_at TEXT,
                    closed_at TEXT,
                    runtime_root TEXT,
                    scorecard_version TEXT,
                    source_sha TEXT,
                    package_sha TEXT,
                    model_sha TEXT,
                    binary_sha TEXT,
                    deploy_run_id INTEGER,
                    readback_run_id INTEGER,
                    hypothesis TEXT,
                    summary TEXT NOT NULL
                );

                CREATE TABLE gate_metrics (
                    gate_id TEXT PRIMARY KEY,
                    wave_id TEXT NOT NULL,
                    gate_name TEXT NOT NULL,
                    suite_id TEXT NOT NULL,
                    suite_version TEXT,
                    scorecard_version TEXT NOT NULL,
                    comparable_group TEXT NOT NULL,
                    split_provenance TEXT NOT NULL,
                    policy_p1 TEXT,
                    policy_p2 TEXT,
                    status TEXT NOT NULL,
                    recorded_at TEXT NOT NULL,
                    valid_from TEXT NOT NULL,
                    games INTEGER,
                    swapped_sides INTEGER,
                    wins INTEGER,
                    losses INTEGER,
                    draws INTEGER,
                    trade_net REAL,
                    trade_per_game REAL,
                    h2h_vs_prev_trade REAL,
                    active_engaged_pct REAL,
                    per_ctx_jsd_bits REAL,
                    action_mix_jsd_bits REAL,
                    thrash REAL,
                    red_casters INTEGER,
                    ability_rejects INTEGER,
                    sealed_pool TEXT,
                    origins_spent INTEGER,
                    metrics_json TEXT NOT NULL,
                    cohorts_json TEXT NOT NULL
                );

                CREATE TABLE decisions (
                    id TEXT PRIMARY KEY,
                    kind TEXT NOT NULL,
                    wave_id TEXT,
                    actor TEXT NOT NULL,
                    evidence_level TEXT NOT NULL,
                    status TEXT NOT NULL,
                    effective_status TEXT NOT NULL,
                    is_currently_valid INTEGER NOT NULL,
                    recorded_at TEXT NOT NULL,
                    valid_from TEXT NOT NULL,
                    effective_valid_until TEXT,
                    priority TEXT,
                    owner TEXT,
                    reopen_if TEXT,
                    fixed_by TEXT,
                    summary TEXT NOT NULL,
                    payload_json TEXT NOT NULL
                );

                CREATE TABLE edges (
                    src_id TEXT NOT NULL,
                    dst_id TEXT NOT NULL,
                    rel TEXT NOT NULL
                );

                CREATE TABLE artifacts (
                    record_id TEXT NOT NULL,
                    wave_id TEXT,
                    ref_type TEXT NOT NULL,
                    ref_value TEXT NOT NULL
                );

                CREATE VIRTUAL TABLE records_fts USING fts5(
                    record_id UNINDEXED,
                    kind,
                    wave_id,
                    status,
                    summary,
                    entities,
                    tags,
                    body,
                    tokenize='porter unicode61'
                );

                CREATE INDEX idx_records_kind ON records(kind);
                CREATE INDEX idx_records_wave ON records(wave_id);
                CREATE INDEX idx_gates_group ON gate_metrics(comparable_group, valid_from);
                CREATE INDEX idx_gates_suite ON gate_metrics(suite_id, scorecard_version);
                CREATE INDEX idx_edges_src ON edges(src_id, rel);
                CREATE INDEX idx_edges_dst ON edges(dst_id, rel);
                CREATE INDEX idx_artifacts_val ON artifacts(ref_value);
                """
            )

            wave_rows: dict[str, dict[str, Any]] = {}

            for rec, src_file, seq in all_recs:
                rid = rec["id"]
                lc = lifecycle[rid]
                raw_json = json.dumps(rec, separators=(",", ":"), sort_keys=True)
                conn.execute(
                    """
                    INSERT INTO records VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                    """,
                    (
                        rid,
                        src_file,
                        seq,
                        rec["kind"],
                        rec["recorded_at"],
                        rec["valid_from"],
                        rec.get("valid_until"),
                        lc["effective_valid_until"],
                        rec.get("wave_id"),
                        rec["actor"],
                        rec["evidence_level"],
                        rec["status"],
                        lc["effective_status"],
                        1 if lc["is_currently_valid"] else 0,
                        rec["summary"],
                        raw_json,
                    ),
                )

                # Edges & Artifacts
                for tgt in rec.get("supersedes") or ():
                    conn.execute("INSERT INTO edges VALUES (?,?,?)", (rid, tgt, "supersedes"))
                for tgt in rec.get("closes") or ():
                    conn.execute("INSERT INTO edges VALUES (?,?,?)", (rid, tgt, "closes"))
                if rec.get("wave_id"):
                    conn.execute("INSERT INTO edges VALUES (?,?,?)", (rid, rec["wave_id"], "wave_member"))
                for ent in rec.get("entities") or ():
                    conn.execute("INSERT INTO edges VALUES (?,?,?)", (rid, ent, "entity_ref"))
                for tag in rec.get("tags") or ():
                    conn.execute("INSERT INTO edges VALUES (?,?,?)", (rid, tag, "tag_ref"))

                refs = rec.get("refs") or {}
                for sf in SHA_FIELDS:
                    if refs.get(sf):
                        conn.execute(
                            "INSERT INTO artifacts VALUES (?,?,?,?)",
                            (rid, rec.get("wave_id"), sf, refs[sf]),
                        )
                for art in refs.get("artifacts") or ():
                    conn.execute(
                        "INSERT INTO artifacts VALUES (?,?,?,?)",
                        (rid, rec.get("wave_id"), "artifact_path", art),
                    )
                for bseq in refs.get("board_seqs") or ():
                    conn.execute(
                        "INSERT INTO artifacts VALUES (?,?,?,?)",
                        (rid, rec.get("wave_id"), "board_seq", str(bseq)),
                    )

                payload = rec.get("payload") or {}
                if rec["kind"] in DECISION_KINDS:
                    if payload.get("fixed_by"):
                        conn.execute(
                            "INSERT INTO edges VALUES (?,?,?)",
                            (rid, str(payload["fixed_by"]), "fixed_by"),
                        )
                    conn.execute(
                        """
                        INSERT INTO decisions VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                        """,
                        (
                            rid,
                            rec["kind"],
                            rec.get("wave_id"),
                            rec["actor"],
                            rec["evidence_level"],
                            rec["status"],
                            lc["effective_status"],
                            1 if lc["is_currently_valid"] else 0,
                            rec["recorded_at"],
                            rec["valid_from"],
                            lc["effective_valid_until"],
                            payload.get("priority"),
                            payload.get("owner"),
                            payload.get("reopen_if"),
                            payload.get("fixed_by"),
                            rec["summary"],
                            json.dumps(payload, separators=(",", ":"), sort_keys=True),
                        ),
                    )

                if rec["kind"] in WAVE_KINDS:
                    wid = rec["wave_id"]
                    wm = wave_rows.setdefault(
                        wid,
                        {
                            "wave_id": wid,
                            "parent_wave_id": None,
                            "status": "in_progress",
                            "opened_at": None,
                            "closed_at": None,
                            "runtime_root": None,
                            "scorecard_version": None,
                            "source_sha": None,
                            "package_sha": None,
                            "model_sha": None,
                            "binary_sha": None,
                            "deploy_run_id": None,
                            "readback_run_id": None,
                            "hypothesis": None,
                            "summary": rec["summary"],
                        },
                    )
                    for sf in ("source_sha", "package_sha", "model_sha", "binary_sha"):
                        if refs.get(sf):
                            wm[sf] = refs[sf]
                    if rec["kind"] == "wave.opened":
                        wm["opened_at"] = rec["valid_from"]
                        wm["parent_wave_id"] = payload.get("parent_wave_id")
                        wm["runtime_root"] = payload.get("runtime_root")
                        wm["scorecard_version"] = payload.get("scorecard_version")
                        wm["hypothesis"] = payload.get("hypothesis")
                        wm["status"] = rec["status"]
                        wm["summary"] = rec["summary"]
                        if payload.get("parent_wave_id"):
                            conn.execute(
                                "INSERT INTO edges VALUES (?,?,?)",
                                (wid, payload["parent_wave_id"], "parent_wave"),
                            )
                    elif rec["kind"] == "wave.deployed":
                        wm["deploy_run_id"] = payload.get("deploy_run_id")
                        wm["readback_run_id"] = payload.get("readback_run_id")
                        for acct, md5 in (payload.get("rust_accounts_md5") or {}).items():
                            conn.execute(
                                "INSERT INTO artifacts VALUES (?,?,?,?)",
                                (rid, wid, f"md5:{acct}", md5),
                            )
                        for rk in ("deploy_run_id", "readback_run_id"):
                            if payload.get(rk) is not None:
                                conn.execute(
                                    "INSERT INTO artifacts VALUES (?,?,?,?)",
                                    (rid, wid, rk, str(payload[rk])),
                                )
                    elif rec["kind"] == "wave.closed":
                        wm["status"] = rec["status"]
                        wm["closed_at"] = rec["valid_from"]
                        wm["summary"] = rec["summary"]
                    elif rec["kind"] == "wave.gate":
                        metrics = payload.get("metrics") or {}
                        cohorts = payload.get("cohorts") or {}
                        spd = payload.get("sealed_pool_delta") or {}
                        if not wm["scorecard_version"]:
                            wm["scorecard_version"] = payload.get("scorecard_version")
                        conn.execute(
                            """
                            INSERT INTO gate_metrics VALUES (
                                ?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?
                            )
                            """,
                            (
                                rid,
                                wid,
                                payload["gate_name"],
                                payload["suite_id"],
                                payload.get("suite_version"),
                                payload["scorecard_version"],
                                payload["comparable_group"],
                                payload["split_provenance"],
                                payload.get("policy_p1"),
                                payload.get("policy_p2"),
                                rec["status"],
                                rec["recorded_at"],
                                rec["valid_from"],
                                payload.get("games"),
                                1 if payload.get("swapped_sides") else 0 if payload.get("swapped_sides") is False else None,
                                metrics.get("wins"),
                                metrics.get("losses"),
                                metrics.get("draws"),
                                metrics.get("trade_net"),
                                metrics.get("trade_per_game"),
                                metrics.get("h2h_vs_prev_trade"),
                                metrics.get("active_engaged_pct"),
                                metrics.get("per_ctx_jsd_bits"),
                                metrics.get("action_mix_jsd_bits"),
                                metrics.get("thrash"),
                                metrics.get("red_casters"),
                                metrics.get("ability_rejects"),
                                spd.get("pool") if isinstance(spd, dict) else None,
                                spd.get("origins_spent") if isinstance(spd, dict) else None,
                                json.dumps(metrics, separators=(",", ":"), sort_keys=True),
                                json.dumps(cohorts, separators=(",", ":"), sort_keys=True),
                            ),
                        )

                # FTS5 searchable body text
                body_parts: list[str] = []
                _flatten_strings(payload, body_parts)
                _flatten_strings(refs, body_parts)
                conn.execute(
                    "INSERT INTO records_fts VALUES (?,?,?,?,?,?,?,?)",
                    (
                        rid,
                        rec["kind"],
                        rec.get("wave_id") or "",
                        lc["effective_status"],
                        rec["summary"],
                        " ".join(rec.get("entities") or ()),
                        " ".join(rec.get("tags") or ()),
                        " ".join(body_parts),
                    ),
                )

            for wm in wave_rows.values():
                conn.execute(
                    "INSERT INTO waves VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                    (
                        wm["wave_id"],
                        wm["parent_wave_id"],
                        wm["status"],
                        wm["opened_at"],
                        wm["closed_at"],
                        wm["runtime_root"],
                        wm["scorecard_version"],
                        wm["source_sha"],
                        wm["package_sha"],
                        wm["model_sha"],
                        wm["binary_sha"],
                        wm["deploy_run_id"],
                        wm["readback_run_id"],
                        wm["hypothesis"],
                        wm["summary"],
                    ),
                )

            conn.commit()
        finally:
            conn.close()
        tmp_path.replace(db_path)
    except Exception:
        tmp_path.unlink(missing_ok=True)
        raise
    return db_path


def _flatten_strings(obj: Any, out: list[str]) -> None:
    if isinstance(obj, str):
        out.append(obj)
    elif isinstance(obj, dict):
        for k, v in obj.items():
            out.append(str(k))
            _flatten_strings(v, out)
    elif isinstance(obj, list):
        for item in obj:
            _flatten_strings(item, out)


def ensure_sqlite_fresh(repo_root: Path) -> Path:
    """Rebuild .cache/memory.sqlite if missing or older than Layer 1 JSONL files."""
    db_path = repo_root / SQLITE_REL
    dec_path = repo_root / DECISIONS_REL
    wav_path = repo_root / WAVES_REL
    need_rebuild = not db_path.is_file()
    if not need_rebuild:
        db_mtime = db_path.stat().st_mtime
        for src in (dec_path, wav_path):
            if src.is_file() and src.stat().st_mtime > db_mtime:
                need_rebuild = True
                break
    if need_rebuild:
        decisions, waves, errors = load_all_records(repo_root)
        if errors:
            raise ValueError("Cannot build SQLite index due to log errors: " + "; ".join(errors[:5]))
        build_sqlite_index(repo_root, decisions, waves)
    return db_path


def rebuild_repo(repo_root: Path, *, build_sqlite: bool = True) -> dict[str, Any]:
    """Validate Layer 1 JSONL, fold state.json + STATE.md, and rebuild SQLite cache."""
    decisions, waves, errors = load_all_records(repo_root)
    if errors:
        raise ValueError("Validation failed:\n  - " + "\n  - ".join(errors))

    state = project_state(decisions, waves)
    state_json_text = json.dumps(state, indent=2, ensure_ascii=True) + "\n"
    if len(state_json_text.encode("utf-8")) > STATE_JSON_MAX_BYTES:
        raise ValueError(
            f"memory/state.json exceeds {STATE_JSON_MAX_BYTES} bytes ({len(state_json_text.encode('utf-8'))} B)"
        )
    hygiene_errs = check_ascii_and_hygiene(state_json_text, STATE_JSON_REL)
    if hygiene_errs:
        raise ValueError("state.json hygiene failed: " + "; ".join(hygiene_errs))

    state_md_text = render_state_md(state, decisions, waves)
    md_hygiene = check_ascii_and_hygiene(state_md_text, STATE_MD_REL)
    if md_hygiene:
        raise ValueError("STATE.md hygiene failed: " + "; ".join(md_hygiene))

    _atomic_write_text(repo_root / STATE_JSON_REL, state_json_text)
    _atomic_write_text(repo_root / STATE_MD_REL, state_md_text)
    if build_sqlite:
        build_sqlite_index(repo_root, decisions, waves)
    return state


def validate_repo(repo_root: Path) -> tuple[bool, list[str], dict[str, Any]]:
    """Validate Layer 1 JSONL, invariants, and materialized state.json / STATE.md freshness."""
    decisions, waves, errors = load_all_records(repo_root)
    summary: dict[str, Any] = {
        "decisions": len(decisions),
        "waves": len(waves),
    }

    if not errors:
        expected_state = project_state(decisions, waves)
        expected_json = json.dumps(expected_state, indent=2, ensure_ascii=True) + "\n"
        expected_md = render_state_md(expected_state, decisions, waves)

        if len(expected_json.encode("utf-8")) > STATE_JSON_MAX_BYTES:
            errors.append(
                f"{STATE_JSON_REL}: folded size {len(expected_json.encode('utf-8'))} B exceeds {STATE_JSON_MAX_BYTES} B"
            )
        errors.extend(check_ascii_and_hygiene(expected_json, STATE_JSON_REL))
        errors.extend(check_ascii_and_hygiene(expected_md, STATE_MD_REL))

        sj_path = repo_root / STATE_JSON_REL
        if not sj_path.is_file():
            errors.append(f"{STATE_JSON_REL}: missing (run mem.py rebuild)")
        else:
            actual_json = sj_path.read_text(encoding="utf-8")
            errors.extend(check_ascii_and_hygiene(actual_json, STATE_JSON_REL))
            if actual_json != expected_json:
                errors.append(f"{STATE_JSON_REL}: stale vs JSONL logs (run mem.py rebuild)")

        sm_path = repo_root / STATE_MD_REL
        if not sm_path.is_file():
            errors.append(f"{STATE_MD_REL}: missing (run mem.py rebuild)")
        else:
            actual_md = sm_path.read_text(encoding="utf-8")
            errors.extend(check_ascii_and_hygiene(actual_md, STATE_MD_REL))
            line_count = len(actual_md.splitlines())
            if line_count > STATE_MD_MAX_LINES:
                errors.append(
                    f"{STATE_MD_REL}: {line_count} lines exceeds limit {STATE_MD_MAX_LINES}"
                )
            if actual_md != expected_md:
                errors.append(f"{STATE_MD_REL}: stale vs JSONL logs (run mem.py rebuild)")

        summary["sealed_budgets"] = expected_state.get("sealed_budgets", {})
        summary["live_wave"] = (expected_state.get("live_production") or {}).get("wave_id")
        summary["active_wave"] = (expected_state.get("active_wave") or {}).get("wave_id")

    return len(errors) == 0, errors, summary


def sanitize_web_state(raw: Any) -> dict[str, Any]:
    """Allowlist and hygiene-check a web-safe state.json snapshot for /atlas."""
    if not isinstance(raw, dict) or raw.get("schema") != SCHEMA_STATE:
        return {}
    encoded = json.dumps(raw, ensure_ascii=True, separators=(",", ":"))
    if check_ascii_and_hygiene(encoded, "web_state"):
        return {}
    allowed_top = (
        "schema",
        "rebuilt_at",
        "record_counts",
        "head_record_ids",
        "live_production",
        "active_wave",
        "sealed_budgets",
        "metric_frontier",
        "open_questions",
        "active_decision_ids",
        "active_directive_ids",
        "recent_dead_end_ids",
        "digest",
    )
    return {k: raw[k] for k in allowed_top if k in raw}


def web_state_snapshot(repo_root: Path) -> dict[str, Any]:
    """Build sanitized state.json + recent wave/decision digest for Film Room /atlas."""
    dec_path = repo_root / DECISIONS_REL
    wav_path = repo_root / WAVES_REL
    if not dec_path.is_file() and not wav_path.is_file():
        sj = repo_root / STATE_JSON_REL
        if sj.is_file():
            try:
                return sanitize_web_state(json.loads(sj.read_text(encoding="utf-8")))
            except (OSError, ValueError):
                return {}
        return {}

    decisions, waves, errors = load_all_records(repo_root)
    if errors:
        return {}
    state = project_state(decisions, waves)
    dec_by_id = {r["id"]: r for r in decisions}

    def _dec_card(rid: str) -> dict[str, Any] | None:
        rec = dec_by_id.get(rid)
        if not rec:
            return None
        p = rec["payload"]
        out: dict[str, Any] = {
            "id": rec["id"],
            "kind": rec["kind"],
            "wave_id": rec.get("wave_id"),
            "status": rec["status"],
            "actor": rec["actor"],
            "evidence_level": rec["evidence_level"],
            "valid_from": rec["valid_from"],
            "tags": rec.get("tags") or [],
            "entities": rec.get("entities") or [],
            "summary": rec["summary"],
        }
        for opt in ("priority", "owner", "reopen_if", "fixed_by"):
            if p.get(opt):
                out[opt] = p[opt]
        if isinstance(p.get("why_failed"), list) and p["why_failed"]:
            out["why_failed"] = p["why_failed"][:4]
        return out

    # Sealed spend ledger
    sealed_ledger: list[dict[str, Any]] = []
    comparable_history: dict[str, list[dict[str, Any]]] = {}
    wave_order: list[str] = []
    wave_brief: dict[str, dict[str, Any]] = {}

    for rec in _sort_records(waves):
        wid = rec["wave_id"]
        if wid not in wave_brief:
            wave_order.append(wid)
            wave_brief[wid] = {
                "wave_id": wid,
                "status": "in_progress",
                "scorecard_version": None,
                "source_sha": None,
                "model_sha": None,
                "opened_at": None,
                "closed_at": None,
                "summary": rec["summary"],
            }
        wb = wave_brief[wid]
        refs = rec.get("refs") or {}
        if refs.get("source_sha"):
            wb["source_sha"] = refs["source_sha"][:12]
        if refs.get("model_sha"):
            wb["model_sha"] = refs["model_sha"][:12]
        p = rec["payload"]
        if rec["kind"] == "wave.opened":
            wb["opened_at"] = rec["valid_from"]
            wb["scorecard_version"] = p.get("scorecard_version")
            wb["status"] = rec["status"]
            wb["summary"] = rec["summary"]
        elif rec["kind"] == "wave.closed":
            wb["closed_at"] = rec["valid_from"]
            wb["status"] = rec["status"]
            wb["summary"] = rec["summary"]
        elif rec["kind"] == "wave.gate":
            if not wb["scorecard_version"]:
                wb["scorecard_version"] = p.get("scorecard_version")
            spd = p.get("sealed_pool_delta")
            if isinstance(spd, dict) and spd.get("pool"):
                sealed_ledger.append(
                    {
                        "wave_id": wid,
                        "suite_id": p["suite_id"],
                        "pool": spd["pool"],
                        "origins_spent": spd.get("origins_spent", 0),
                        "valid_from": rec["valid_from"],
                    }
                )
            cg = p["comparable_group"]
            row = _compact_gate_frontier(rec)
            row["valid_from"] = rec["valid_from"]
            row["source_sha"] = _short_sha(refs.get("source_sha"))
            row["model_sha"] = _short_sha(refs.get("model_sha"))
            comparable_history.setdefault(cg, []).append(row)

    digest = {
        "waves": [wave_brief[w] for w in wave_order],
        "sealed_ledger": sealed_ledger,
        "comparable_history": comparable_history,
        "active_directives": [
            c for rid in state["active_directive_ids"] if (c := _dec_card(rid))
        ],
        "active_decisions": [
            c for rid in state["active_decision_ids"] if (c := _dec_card(rid))
        ],
        "open_questions": [
            c for rid in state["open_questions"] if (c := _dec_card(rid))
        ],
        "recent_dead_ends": [
            c for rid in state["recent_dead_end_ids"] if (c := _dec_card(rid))
        ],
    }
    return sanitize_web_state({**state, "digest": digest})


# ---------- Query Helpers ----------


def _build_fts_query(query: str) -> str:
    tokens = re.findall(r"[A-Za-z0-9_./-]+", query.strip())
    if not tokens:
        return ""
    quoted = []
    for tok in tokens:
        clean = tok.replace('"', "")
        if any(ch in clean for ch in "-./"):
            quoted.append(f'"{clean}"')
        else:
            quoted.append(clean)
    return " ".join(quoted)


def search_records(
    repo_root: Path,
    query: str,
    *,
    kinds: Sequence[str] | None = None,
    tags: Sequence[str] | None = None,
    wave: str | None = None,
    statuses: Sequence[str] | None = None,
    include_rejected: bool = False,
    limit: int = 20,
) -> list[dict[str, Any]]:
    """BM25-ranked SQLite FTS5 search across decisions and waves."""
    db_path = ensure_sqlite_fresh(repo_root)
    fts_q = _build_fts_query(query)
    if not fts_q:
        return []

    sql = """
        SELECT r.raw_json, r.effective_status, r.is_currently_valid,
               bm25(records_fts) AS rank
        FROM records_fts
        JOIN records r ON r.id = records_fts.record_id
        WHERE records_fts MATCH ?
    """
    params: list[Any] = [fts_q]

    if kinds:
        placeholders = ",".join("?" for _ in kinds)
        sql += f" AND r.kind IN ({placeholders})"
        params.extend(kinds)
    if wave:
        sql += " AND r.wave_id = ?"
        params.append(wave)
    if statuses:
        placeholders = ",".join("?" for _ in statuses)
        sql += f" AND r.effective_status IN ({placeholders})"
        params.extend(statuses)
    elif not include_rejected:
        # Keep active records and active dead_ends (negative knowledge); hide superseded/dropped/rejected decisions.
        sql += (
            " AND r.is_currently_valid = 1"
            " AND NOT (r.kind != 'dead_end' AND r.effective_status IN ('rejected', 'superseded', 'dropped', 'abandoned'))"
        )

    sql += " ORDER BY rank ASC, r.valid_from DESC LIMIT ?"
    params.append(max(1, limit * 4))

    conn = sqlite3.connect(str(db_path))
    try:
        try:
            rows = conn.execute(sql, params).fetchall()
        except sqlite3.OperationalError:
            # Safe literal phrase fallback if user passed unusual punctuation
            safe_phrase = '"' + query.replace('"', " ").strip() + '"'
            params[0] = safe_phrase
            rows = conn.execute(sql, params).fetchall()
    finally:
        conn.close()

    tag_set = set(tags or ())
    results: list[dict[str, Any]] = []
    for raw_json, eff_status, is_valid, rank in rows:
        rec = json.loads(raw_json)
        if tag_set and not tag_set.issubset(set(rec.get("tags") or ())):
            continue
        results.append(
            {
                "record": rec,
                "effective_status": eff_status,
                "is_currently_valid": bool(is_valid),
                "bm25": round(float(rank), 4),
            }
        )
        if len(results) >= limit:
            break
    return results


def query_why(
    repo_root: Path,
    *,
    entity: str | None = None,
    tag: str | None = None,
    include_superseded: bool = False,
) -> dict[str, list[dict[str, Any]]]:
    """Return active directives/decisions, rejected dead ends, and open questions for an entity or tag."""
    decisions, _, errors = load_all_records(repo_root)
    if errors:
        raise ValueError("Log errors: " + "; ".join(errors[:5]))
    lifecycle = compute_effective_lifecycle(decisions)
    ent_q = entity.lower() if entity else None
    tag_q = tag.lower() if tag else None

    buckets: dict[str, list[dict[str, Any]]] = {
        "directives": [],
        "decisions": [],
        "dead_ends": [],
        "questions": [],
        "superseded": [],
    }
    for rec in _sort_records(decisions):
        if ent_q:
            ents = [e.lower() for e in rec.get("entities") or ()]
            if not any(
                e == ent_q or e.endswith("/" + ent_q) or ent_q in e for e in ents
            ):
                continue
        if tag_q:
            tags = [t.lower() for t in rec.get("tags") or ()]
            if tag_q not in tags:
                continue
        lc = lifecycle[rec["id"]]
        item = {
            "record": rec,
            "effective_status": lc["effective_status"],
            "effective_valid_until": lc["effective_valid_until"],
            "superseded_by": lc["superseded_by"],
        }
        if not lc["is_currently_valid"]:
            if include_superseded:
                buckets["superseded"].append(item)
            continue
        k = rec["kind"]
        if k == "directive":
            buckets["directives"].append(item)
        elif k == "decision":
            buckets["decisions"].append(item)
        elif k == "dead_end":
            buckets["dead_ends"].append(item)
        elif k == "question":
            buckets["questions"].append(item)
    return buckets


def query_history(
    repo_root: Path,
    *,
    group: str,
    since_wave: str | None = None,
) -> dict[str, Any]:
    """Return strictly comparable wave metric history plus era boundary warnings."""
    db_path = ensure_sqlite_fresh(repo_root)
    conn = sqlite3.connect(str(db_path))
    conn.row_factory = sqlite3.Row
    try:
        rows = conn.execute(
            """
            SELECT g.*, r.raw_json
            FROM gate_metrics g
            JOIN records r ON r.id = g.gate_id
            WHERE g.comparable_group = ?
            ORDER BY g.valid_from ASC, g.gate_id ASC
            """,
            (group,),
        ).fetchall()
        all_groups = [
            r[0]
            for r in conn.execute(
                "SELECT DISTINCT comparable_group FROM gate_metrics ORDER BY comparable_group"
            ).fetchall()
        ]
        # Detect sibling groups sharing the same gate family across different scorecard_versions
        warnings: list[str] = []
        if rows:
            gate_stems = {r["gate_name"].split("-", 1)[0].lower() for r in rows}
            sc_versions = sorted({r["scorecard_version"] for r in rows})
            if len(sc_versions) > 1:
                warnings.append(
                    f"Multiple scorecard_versions inside group {group!r}: {sc_versions}"
                )
            all_sibs = conn.execute(
                """
                SELECT DISTINCT comparable_group, gate_name, scorecard_version
                FROM gate_metrics
                WHERE comparable_group != ?
                ORDER BY comparable_group
                """,
                (group,),
            ).fetchall()
            seen_sib_groups: set[str] = set()
            for sib in all_sibs:
                sib_cg = sib["comparable_group"]
                if sib_cg in seen_sib_groups:
                    continue
                sib_stem = sib["gate_name"].split("-", 1)[0].lower()
                if sib_stem in gate_stems and sib["scorecard_version"] != sc_versions[0]:
                    seen_sib_groups.add(sib_cg)
                    warnings.append(
                        f"Scorecard era boundary: excluded {sib_cg!r} "
                        f"(scorecard_version={sib['scorecard_version']!r}) from {group!r} "
                        f"(scorecard_version={sc_versions[0]!r}); do not conflate pre/post-audit scores."
                    )
    finally:
        conn.close()

    entries: list[dict[str, Any]] = []
    started = since_wave is None
    for r in rows:
        if not started:
            if r["wave_id"] == since_wave:
                started = True
            else:
                continue
        rec = json.loads(r["raw_json"])
        refs = rec.get("refs") or {}
        entries.append(
            {
                "wave_id": r["wave_id"],
                "gate_id": r["gate_id"],
                "status": r["status"],
                "valid_from": r["valid_from"],
                "scorecard_version": r["scorecard_version"],
                "suite_id": r["suite_id"],
                "source_sha": _short_sha(refs.get("source_sha")),
                "model_sha": _short_sha(refs.get("model_sha")),
                "wins": r["wins"],
                "losses": r["losses"],
                "draws": r["draws"],
                "trade_net": r["trade_net"],
                "h2h_vs_prev_trade": r["h2h_vs_prev_trade"],
                "active_engaged_pct": r["active_engaged_pct"],
                "per_ctx_jsd_bits": r["per_ctx_jsd_bits"],
                "action_mix_jsd_bits": r["action_mix_jsd_bits"],
                "thrash": r["thrash"],
                "red_casters": r["red_casters"],
                "ability_rejects": r["ability_rejects"],
                "summary": rec["summary"],
            }
        )
    return {
        "comparable_group": group,
        "entries": entries,
        "warnings": warnings,
        "available_groups": all_groups,
    }


def query_lineage(repo_root: Path, sha_prefix: str) -> dict[str, Any]:
    """Trace source/model/binary/MD5 SHA prefix across the wave/decision DAG."""
    prefix = sha_prefix.strip().lower()
    if len(prefix) < 4:
        raise ValueError("SHA prefix must be at least 4 characters")
    db_path = ensure_sqlite_fresh(repo_root)
    conn = sqlite3.connect(str(db_path))
    conn.row_factory = sqlite3.Row
    try:
        art_hits = conn.execute(
            """
            SELECT DISTINCT record_id, wave_id, ref_type, ref_value
            FROM artifacts
            WHERE lower(ref_value) LIKE ?
            ORDER BY record_id
            """,
            (prefix + "%",),
        ).fetchall()
        matched_waves = sorted({r["wave_id"] for r in art_hits if r["wave_id"]})
        matched_records = sorted({r["record_id"] for r in art_hits})

        # Gather full wave chain (parent -> matched waves -> child waves)
        wave_chain: list[dict[str, Any]] = []
        seen_waves: set[str] = set()
        queue = list(matched_waves)
        while queue:
            wid = queue.pop(0)
            if wid in seen_waves:
                continue
            seen_waves.add(wid)
            wrow = conn.execute("SELECT * FROM waves WHERE wave_id = ?", (wid,)).fetchone()
            if wrow:
                wave_chain.append(dict(wrow))
                if wrow["parent_wave_id"] and wrow["parent_wave_id"] not in seen_waves:
                    queue.append(wrow["parent_wave_id"])
                children = conn.execute(
                    "SELECT wave_id FROM waves WHERE parent_wave_id = ?", (wid,)
                ).fetchall()
                for ch in children:
                    if ch["wave_id"] not in seen_waves:
                        queue.append(ch["wave_id"])

        # Collect all records attached to directly matched waves or matched_records
        if matched_waves:
            ph = ",".join("?" for _ in matched_waves)
            rec_rows = conn.execute(
                f"""
                SELECT raw_json, effective_status
                FROM records
                WHERE wave_id IN ({ph})
                ORDER BY valid_from ASC, id ASC
                """,
                matched_waves,
            ).fetchall()
        elif matched_records:
            ph = ",".join("?" for _ in matched_records)
            rec_rows = conn.execute(
                f"""
                SELECT raw_json, effective_status
                FROM records
                WHERE id IN ({ph})
                ORDER BY valid_from ASC, id ASC
                """,
                matched_records,
            ).fetchall()
        else:
            rec_rows = []
    finally:
        conn.close()

    return {
        "sha_prefix": prefix,
        "artifact_matches": [dict(r) for r in art_hits],
        "matched_waves": matched_waves,
        "wave_dag": sorted(wave_chain, key=lambda w: w.get("opened_at") or ""),
        "records": [
            {"record": json.loads(r["raw_json"]), "effective_status": r["effective_status"]}
            for r in rec_rows
        ],
    }


def append_record(repo_root: Path, target: str, record: dict[str, Any]) -> dict[str, Any]:
    """Validate, atomically append a record to decisions.jsonl or waves.jsonl, and rebuild."""
    if target not in ("decision", "wave"):
        raise ValueError(f"target must be 'decision' or 'wave', got {target!r}")
    expected_kinds = DECISION_KINDS if target == "decision" else WAVE_KINDS
    rel = DECISIONS_REL if target == "decision" else WAVES_REL
    path = repo_root / rel

    # Check raw unescaped string values so JSON \u2014 escapes cannot bypass strict ASCII.
    raw_unescaped = json.dumps(record, ensure_ascii=False, separators=(",", ":"))
    hyg = check_ascii_and_hygiene(raw_unescaped, rel)
    if hyg:
        raise ValueError("Record failed ASCII/hygiene checks: " + "; ".join(hyg))
    line = json.dumps(record, ensure_ascii=True, separators=(",", ":"))

    shape_errs = _validate_record_shape(
        record, source_name=path.name, lineno=0, expected_kinds=expected_kinds
    )
    if shape_errs:
        raise ValueError("Record schema error: " + "; ".join(shape_errs))

    # Pre-validate against full existing log before modifying disk
    decisions, waves, cur_errs = load_all_records(repo_root)
    if cur_errs:
        raise ValueError("Existing log has errors: " + "; ".join(cur_errs[:5]))

    existing_ids = {r["id"] for r in (*decisions, *waves)}
    if record["id"] in existing_ids:
        raise ValueError(f"Duplicate record id {record['id']!r}")

    for field in ("supersedes", "closes"):
        for tgt in record.get(field) or ():
            if tgt not in existing_ids:
                raise ValueError(f"{field} target {tgt!r} does not exist")

    new_dec = list(decisions) + ([record] if target == "decision" else [])
    new_wav = list(waves) + ([record] if target == "wave" else [])
    budget_errs = _check_sealed_budgets(new_dec, new_wav)
    if budget_errs:
        raise ValueError("Sealed budget error: " + "; ".join(budget_errs))

    existing_text = path.read_text(encoding="utf-8") if path.is_file() else ""
    if existing_text and not existing_text.endswith("\n"):
        existing_text += "\n"
    _atomic_write_text(path, existing_text + line + "\n")
    rebuild_repo(repo_root, build_sqlite=True)
    return record


def _next_auto_id(kind: str, recorded_at: str, existing_ids: Iterable[str]) -> str:
    prefix = PREFIX_BY_KIND.get(kind, "dec")
    ts = parse_ts(recorded_at)
    base = f"{prefix}-{ts.strftime('%Y%m%d-%H%M')}"
    used = set(existing_ids)
    for idx in range(1, 1000):
        cand = f"{base}-{idx:02d}"
        if cand not in used:
            return cand
    raise ValueError(f"Exhausted auto IDs for {base}")


# ---------- CLI Entry Point ----------


def _cmd_status(args: argparse.Namespace) -> int:
    decisions, waves, errors = load_all_records(args.repo_root)
    if errors:
        print("VALIDATION ERRORS:", file=sys.stderr)
        for e in errors:
            print(f"  - {e}", file=sys.stderr)
        return 1
    state = project_state(decisions, waves)
    if args.json:
        print(json.dumps(state, indent=2))
    else:
        print(format_status_cli(state, decisions))
    return 0


def _cmd_search(args: argparse.Namespace) -> int:
    kinds = [k.strip() for k in args.kind.split(",") if k.strip()] if args.kind else None
    tags = [t.strip() for t in args.tag.split(",") if t.strip()] if args.tag else None
    statuses = [s.strip() for s in args.status.split(",") if s.strip()] if args.status else None
    hits = search_records(
        args.repo_root,
        args.query,
        kinds=kinds,
        tags=tags,
        wave=args.wave,
        statuses=statuses,
        include_rejected=args.include_rejected,
        limit=args.limit,
    )
    if args.json:
        print(json.dumps(hits, indent=2))
        return 0
    if not hits:
        print(f"No matches for {args.query!r}.")
        return 0
    print(f"Matches for {args.query!r} ({len(hits)}):")
    for h in hits:
        rec = h["record"]
        tag = f"{rec['kind']}:{h['effective_status']}"
        wid = rec.get("wave_id") or "-"
        print(f"- {rec['id']} [{tag}] ({wid}, {rec['evidence_level']}, bm25={h['bm25']}): {rec['summary']}")
        ri = rec.get("payload", {}).get("reopen_if")
        if ri:
            print(f"    reopen_if: {ri}")
    return 0


def _cmd_why(args: argparse.Namespace) -> int:
    if not args.entity and not args.tag:
        print("Provide --entity or --tag", file=sys.stderr)
        return 2
    res = query_why(
        args.repo_root,
        entity=args.entity,
        tag=args.tag,
        include_superseded=args.include_superseded,
    )
    if args.json:
        print(json.dumps(res, indent=2))
        return 0
    target = args.entity or f"tag:{args.tag}"
    print(f"WHY ({target}):")
    sections = (
        ("Active Directives", "directives"),
        ("Active Decisions", "decisions"),
        ("Rejected Dead Ends", "dead_ends"),
        ("Open Questions", "questions"),
        ("Superseded", "superseded"),
    )
    total = 0
    for title, key in sections:
        items = res[key]
        if not items:
            continue
        total += len(items)
        print(f"\n{title} ({len(items)}):")
        for it in items:
            rec = it["record"]
            print(f"  - {rec['id']} [{it['effective_status']}] ({rec.get('wave_id') or '-'}): {rec['summary']}")
            p = rec.get("payload") or {}
            if p.get("reopen_if"):
                print(f"      reopen_if: {p['reopen_if']}")
            if p.get("why_failed"):
                print(f"      why_failed: {'; '.join(str(x) for x in p['why_failed'][:3])}")
    if total == 0:
        print("  (no matching records)")
    return 0


def _cmd_history(args: argparse.Namespace) -> int:
    res = query_history(args.repo_root, group=args.group, since_wave=args.since)
    if args.json:
        print(json.dumps(res, indent=2))
        return 0
    for w in res["warnings"]:
        print(f"WARNING: {w}")
    entries = res["entries"]
    if not entries:
        print(f"No gates found for comparable group {args.group!r}.")
        print("Available groups:", ", ".join(res["available_groups"]))
        return 0
    print(f"Comparable History: {args.group} (scorecard_version={entries[0]['scorecard_version']})")
    print(
        f"{'Wave':<12} {'Status':<7} {'Record':<11} {'TradeNet':>10} {'H2HPrev':>10} "
        f"{'PerCtxJSD':>9} {'ActMixJSD':>9} {'Red':>4} {'Rej':>4} {'ModelSHA':<12}"
    )
    print("-" * 98)
    for e in entries:
        rec_str = f"{e['wins']}W-{e['losses']}L-{e['draws']}D" if e["wins"] is not None else "-"
        tnet = f"{e['trade_net']:+,.1f}" if e["trade_net"] is not None else "-"
        h2h = f"{e['h2h_vs_prev_trade']:+,.1f}" if e["h2h_vs_prev_trade"] is not None else "-"
        pjsd = f"{e['per_ctx_jsd_bits']:.4f}" if e["per_ctx_jsd_bits"] is not None else "-"
        ajsd = f"{e['action_mix_jsd_bits']:.4f}" if e["action_mix_jsd_bits"] is not None else "-"
        rc = str(e["red_casters"]) if e["red_casters"] is not None else "-"
        rej = str(e["ability_rejects"]) if e["ability_rejects"] is not None else "-"
        print(
            f"{e['wave_id']:<12} {e['status']:<7} {rec_str:<11} {tnet:>10} {h2h:>10} "
            f"{pjsd:>9} {ajsd:>9} {rc:>4} {rej:>4} {e['model_sha']:<12}"
        )
    return 0


def _cmd_lineage(args: argparse.Namespace) -> int:
    res = query_lineage(args.repo_root, args.sha)
    if args.json:
        print(json.dumps(res, indent=2))
        return 0
    if not res["artifact_matches"]:
        print(f"No artifacts or SHAs match prefix {args.sha!r}.")
        return 0
    print(f"Lineage for SHA prefix {res['sha_prefix']!r}:")
    print("Matched Artifacts:")
    for m in res["artifact_matches"]:
        print(f"  - {m['ref_type']}={m['ref_value']} ({m['record_id']}, wave={m['wave_id'] or '-'})")
    if res["wave_dag"]:
        print("\nWave DAG:")
        for w in res["wave_dag"]:
            parent = w.get("parent_wave_id") or "root"
            print(
                f"  - {w['wave_id']} <- {parent} [{w['status']}] "
                f"src={_short_sha(w.get('source_sha'))} model={_short_sha(w.get('model_sha'))} "
                f"bin={_short_sha(w.get('binary_sha'))}"
            )
    if res["records"]:
        print(f"\nLinked Records ({len(res['records'])}):")
        for item in res["records"]:
            r = item["record"]
            print(f"  - {r['valid_from']} {r['id']} [{r['kind']}:{item['effective_status']}]: {r['summary']}")
    return 0


def _cmd_as_of(args: argparse.Namespace) -> int:
    as_of_dt = parse_ts(args.timestamp)
    rec_dt = parse_ts(args.recorded_as_of) if args.recorded_as_of else None
    decisions, waves, errors = load_all_records(args.repo_root)
    if errors:
        print("VALIDATION ERRORS:", file=sys.stderr)
        for e in errors:
            print(f"  - {e}", file=sys.stderr)
        return 1
    state = project_state(decisions, waves, as_of=as_of_dt, recorded_as_of=rec_dt)
    if args.json:
        print(json.dumps(state, indent=2))
    else:
        print(f"=== STATE AS OF {fmt_ts(as_of_dt)} ===")
        print(format_status_cli(state, decisions))
    return 0


def _cmd_append(args: argparse.Namespace) -> int:
    if args.json_input:
        rec = json.loads(args.json_input)
    elif args.file:
        rec = json.loads(Path(args.file).read_text(encoding="utf-8"))
    else:
        now = fmt_ts(dt.datetime.now(dt.UTC))
        recorded_at = args.recorded_at or now
        valid_from = args.valid_from or recorded_at
        decisions, waves, _ = load_all_records(args.repo_root)
        rid = args.id or _next_auto_id(
            args.kind, recorded_at, [r["id"] for r in (*decisions, *waves)]
        )
        rec = {
            "schema": SCHEMA_LOG,
            "id": rid,
            "kind": args.kind,
            "recorded_at": recorded_at,
            "valid_from": valid_from,
            "valid_until": args.valid_until,
            "wave_id": args.wave,
            "actor": args.actor,
            "evidence_level": args.evidence,
            "status": args.status,
            "supersedes": [x.strip() for x in args.supersedes.split(",") if x.strip()]
            if args.supersedes
            else [],
            "refs": json.loads(args.refs) if args.refs else {},
            "entities": [x.strip() for x in args.entities.split(",") if x.strip()]
            if args.entities
            else [],
            "tags": [x.strip() for x in args.tags.split(",") if x.strip()]
            if args.tags
            else [],
            "summary": args.summary,
            "payload": json.loads(args.payload) if args.payload else {},
        }
    written = append_record(args.repo_root, args.target, rec)
    print(f"Appended {written['id']} ({written['kind']}) and rebuilt state + SQLite.")
    return 0


def _cmd_rebuild(args: argparse.Namespace) -> int:
    state = rebuild_repo(args.repo_root, build_sqlite=not args.no_sqlite)
    print(
        f"Rebuilt {STATE_JSON_REL}, {STATE_MD_REL}"
        + (f", {SQLITE_REL}" if not args.no_sqlite else "")
        + f" (decisions={state['record_counts']['decisions']}, waves={state['record_counts']['waves']})."
    )
    return 0


def _cmd_validate(args: argparse.Namespace) -> int:
    ok, errors, summary = validate_repo(args.repo_root)
    if args.json:
        print(json.dumps({"passed": ok, "errors": errors, "summary": summary}, indent=2))
    elif ok:
        budgets = ", ".join(
            f"{p}={b['remaining']}/{b['initial']}"
            for p, b in sorted(summary.get("sealed_budgets", {}).items())
        )
        print(
            f"MEMORY VALIDATE PASS: decisions={summary['decisions']} waves={summary['waves']} "
            f"live={summary.get('live_wave') or '-'} active={summary.get('active_wave') or '-'} "
            f"sealed=[{budgets}]"
        )
    else:
        print(f"MEMORY VALIDATE FAIL ({len(errors)} errors):", file=sys.stderr)
        for e in errors:
            print(f"  - {e}", file=sys.stderr)
    return 0 if ok else 1


def build_parser() -> argparse.ArgumentParser:
    ap = argparse.ArgumentParser(description="Mothman standardized decision and wave log (mothman-log/v1).")
    ap.add_argument(
        "--repo-root",
        type=Path,
        default=REPO_ROOT_DEFAULT,
        help="Path to repository root containing memory/.",
    )
    sub = ap.add_subparsers(dest="cmd", required=True)

    p_stat = sub.add_parser("status", help="Compact < 40-line current state readout.")
    p_stat.add_argument("--json", action="store_true")
    p_stat.set_defaults(func=_cmd_status)

    p_srch = sub.add_parser("search", help="BM25 SQLite FTS5 search across decisions and waves.")
    p_srch.add_argument("query")
    p_srch.add_argument("--kind", default=None, help="Comma-separated kinds.")
    p_srch.add_argument("--tag", default=None, help="Comma-separated required tags.")
    p_srch.add_argument("--wave", default=None)
    p_srch.add_argument("--status", default=None, help="Comma-separated statuses.")
    p_srch.add_argument("--include-rejected", action="store_true")
    p_srch.add_argument("--limit", type=int, default=20)
    p_srch.add_argument("--json", action="store_true")
    p_srch.set_defaults(func=_cmd_search)

    p_why = sub.add_parser("why", help="Show active decisions, dead ends, and questions for an entity or tag.")
    p_why.add_argument("--entity", default=None)
    p_why.add_argument("--tag", default=None)
    p_why.add_argument("--include-superseded", action="store_true")
    p_why.add_argument("--json", action="store_true")
    p_why.set_defaults(func=_cmd_why)

    p_hist = sub.add_parser("history", help="Strictly comparable wave metric progression table.")
    p_hist.add_argument("--group", required=True)
    p_hist.add_argument("--since", default=None)
    p_hist.add_argument("--json", action="store_true")
    p_hist.set_defaults(func=_cmd_history)

    p_lin = sub.add_parser("lineage", help="Trace source/model/binary/MD5 SHA prefix across the wave DAG.")
    p_lin.add_argument("--sha", required=True)
    p_lin.add_argument("--json", action="store_true")
    p_lin.set_defaults(func=_cmd_lineage)

    p_asof = sub.add_parser("as-of", help="Bitemporal state projection at an RFC 3339 UTC timestamp.")
    p_asof.add_argument("timestamp")
    p_asof.add_argument("--recorded-as-of", default=None)
    p_asof.add_argument("--json", action="store_true")
    p_asof.set_defaults(func=_cmd_as_of)

    p_app = sub.add_parser("append", help="Validate and atomically append a decision or wave record.")
    p_app.add_argument("target", choices=("decision", "wave"))
    p_app.add_argument("--json-input", default=None, help="Full mothman-log/v1 JSON object string.")
    p_app.add_argument("--file", default=None, help="Path to JSON file containing one record.")
    p_app.add_argument("--id", default=None)
    p_app.add_argument("--kind", default="decision")
    p_app.add_argument("--recorded-at", default=None)
    p_app.add_argument("--valid-from", default=None)
    p_app.add_argument("--valid-until", default=None)
    p_app.add_argument("--wave", default=None)
    p_app.add_argument("--actor", default="coordinator")
    p_app.add_argument("--evidence", default="verified_run")
    p_app.add_argument("--status", default="accepted")
    p_app.add_argument("--supersedes", default="")
    p_app.add_argument("--refs", default=None)
    p_app.add_argument("--entities", default="")
    p_app.add_argument("--tags", default="")
    p_app.add_argument("--summary", default="")
    p_app.add_argument("--payload", default=None)
    p_app.set_defaults(func=_cmd_append)

    p_reb = sub.add_parser("rebuild", help="Fold JSONL logs into state.json, STATE.md, and .cache/memory.sqlite.")
    p_reb.add_argument("--no-sqlite", action="store_true")
    p_reb.set_defaults(func=_cmd_rebuild)

    p_val = sub.add_parser("validate", help="Validate schema, strict ASCII, DAG, sealed budgets, and state freshness.")
    p_val.add_argument("--json", action="store_true")
    p_val.set_defaults(func=_cmd_validate)

    return ap


def main(argv: Sequence[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    args.repo_root = args.repo_root.resolve()
    try:
        return args.func(args)
    except ValueError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
