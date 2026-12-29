"""Unit tests for tools/eval-loop/mem.py (mothman-log/v1) and audit hook."""

from __future__ import annotations

import importlib.util
import json
import sys
import tempfile
import unittest
from pathlib import Path

EVAL_LOOP_DIR = Path(__file__).resolve().parent
REPO_ROOT = EVAL_LOOP_DIR.parents[1]
if str(EVAL_LOOP_DIR) not in sys.path:
    sys.path.insert(0, str(EVAL_LOOP_DIR))

import mem


def _make_decision(
    rid: str,
    *,
    kind: str = "decision",
    status: str = "accepted",
    wave_id: str | None = "W01-test",
    recorded_at: str = "2026-12-28T10:00:00Z",
    valid_from: str = "2026-12-28T10:00:00Z",
    supersedes: list[str] | None = None,
    closes: list[str] | None = None,
    entities: list[str] | None = None,
    tags: list[str] | None = None,
    summary: str = "Test decision summary.",
    refs: dict | None = None,
    payload: dict | None = None,
) -> dict:
    rec = {
        "schema": mem.SCHEMA_LOG,
        "id": rid,
        "kind": kind,
        "recorded_at": recorded_at,
        "valid_from": valid_from,
        "valid_until": None,
        "wave_id": wave_id,
        "actor": "coordinator",
        "evidence_level": "verified_run",
        "status": status,
        "supersedes": list(supersedes or ()),
        "refs": dict(refs or {}),
        "entities": list(entities or ["crates/mothman/src/defense/pro_policy.rs"]),
        "tags": list(tags or ["test-tag"]),
        "summary": summary,
        "payload": dict(payload or {}),
    }
    if closes is not None:
        rec["closes"] = list(closes)
    return rec


def _make_wave_gate(
    rid: str,
    *,
    wave_id: str = "W01-test",
    gate_name: str = "dev27-v2.5b",
    suite_id: str = "dev27-v2.5b",
    scorecard_version: str = "v3-d3-d6",
    comparable_group: str = "dev27-v2.5b/sc-v3",
    split_provenance: str = "validation",
    valid_from: str = "2026-12-28T12:00:00Z",
    trade_net: float = 1000.0,
    sealed_pool_delta: dict | None = None,
    model_sha: str = "aaaaaaa1111111",
    source_sha: str = "bbbbbbb2222222",
) -> dict:
    payload: dict = {
        "gate_name": gate_name,
        "suite_id": suite_id,
        "suite_version": "clean",
        "scorecard_version": scorecard_version,
        "comparable_group": comparable_group,
        "split_provenance": split_provenance,
        "policy_p1": "pro-hybrid",
        "policy_p2": "default",
        "games": 10,
        "swapped_sides": True,
        "metrics": {
            "wins": 6,
            "losses": 4,
            "draws": 0,
            "trade_net": trade_net,
            "per_ctx_jsd_bits": 0.15,
            "red_casters": 0,
            "ability_rejects": 0,
        },
    }
    if sealed_pool_delta is not None:
        payload["sealed_pool_delta"] = sealed_pool_delta
    return {
        "schema": mem.SCHEMA_LOG,
        "id": rid,
        "kind": "wave.gate",
        "recorded_at": valid_from,
        "valid_from": valid_from,
        "valid_until": None,
        "wave_id": wave_id,
        "actor": "verifier",
        "evidence_level": "verified_run",
        "status": "passed",
        "supersedes": [],
        "refs": {"source_sha": source_sha, "model_sha": model_sha},
        "entities": [suite_id],
        "tags": ["validation"],
        "summary": f"{wave_id} {gate_name} passed with trade {trade_net}.",
        "payload": payload,
    }


def _seed_temp_repo(root: Path) -> None:
    (root / "memory").mkdir(parents=True, exist_ok=True)
    decisions = [
        _make_decision(
            "dir-20261227-1000-01",
            kind="directive",
            status="active",
            wave_id=None,
            recorded_at="2026-12-27T10:00:00Z",
            valid_from="2026-12-27T10:00:00Z",
            summary="Sealed pool budget is 20 origins.",
            payload={"sealed_pools": {"demo_pool": 20}},
        ),
        _make_decision(
            "dec-20261228-1000-01",
            wave_id="W01-alpha",
            recorded_at="2026-12-28T10:00:00Z",
            valid_from="2026-12-28T10:00:00Z",
            tags=["ravager", "alpha"],
            summary="Initial uncapped Ravager policy.",
        ),
        _make_decision(
            "dec-20261228-1400-01",
            kind="dead_end",
            status="rejected",
            wave_id="W02-beta",
            recorded_at="2026-12-28T14:00:00Z",
            valid_from="2026-12-28T14:00:00Z",
            tags=["ravager", "hydra", "over-retreat"],
            summary="Rejected uncapped Ravagers starving Hydralisks.",
            payload={
                "what_tried": ["Uncapped Ravager morphs"],
                "why_failed": ["0 Hydras produced"],
                "reopen_if": "Only if gas income exceeds 2x Lair benchmark.",
            },
        ),
        _make_decision(
            "dec-20261228-1600-01",
            wave_id="W02-beta",
            recorded_at="2026-12-28T16:00:00Z",
            valid_from="2026-12-28T16:00:00Z",
            supersedes=["dec-20261228-1000-01"],
            tags=["ravager", "hydra"],
            summary="Cap Ravagers at 4 alive after Hydralisk Den.",
        ),
        _make_decision(
            "q-20261228-1630-01",
            kind="question",
            status="open",
            wave_id="W02-beta",
            recorded_at="2026-12-28T16:30:00Z",
            valid_from="2026-12-28T16:30:00Z",
            tags=["iql"],
            summary="Measure IQL Q-reranking beta sweep.",
            payload={"priority": "P0", "owner": "verifier"},
        ),
    ]
    waves = [
        {
            "schema": mem.SCHEMA_LOG,
            "id": "wav-20261228-0900-01",
            "kind": "wave.opened",
            "recorded_at": "2026-12-28T09:00:00Z",
            "valid_from": "2026-12-28T09:00:00Z",
            "valid_until": None,
            "wave_id": "W01-alpha",
            "actor": "coordinator",
            "evidence_level": "verified_run",
            "status": "active",
            "supersedes": [],
            "refs": {},
            "entities": ["W01-alpha"],
            "tags": ["alpha"],
            "summary": "Open W01-alpha.",
            "payload": {
                "parent_wave_id": None,
                "runtime_root": "eval-loop/runtime/checks/alpha",
                "scorecard_version": "pre-d1d2-v2",
            },
        },
        _make_wave_gate(
            "gate-20261228-1100-dev27",
            wave_id="W01-alpha",
            gate_name="dev27",
            suite_id="dev27",
            scorecard_version="pre-d1d2-v2",
            comparable_group="dev27/pre-d1d2-v2",
            valid_from="2026-12-28T11:00:00Z",
            trade_net=500.0,
            model_sha="1111111aaaaaaa",
            source_sha="2222222bbbbbbb",
        ),
        _make_wave_gate(
            "gate-20261228-1130-blind1",
            wave_id="W01-alpha",
            gate_name="blind-v1",
            suite_id="blind-v1",
            scorecard_version="pre-d1d2-v2",
            comparable_group="blind-v1/pre-d1d2-v2",
            split_provenance="test",
            valid_from="2026-12-28T11:30:00Z",
            trade_net=100.0,
            sealed_pool_delta={"pool": "demo_pool", "origins_spent": 7},
            model_sha="1111111aaaaaaa",
            source_sha="2222222bbbbbbb",
        ),
        {
            "schema": mem.SCHEMA_LOG,
            "id": "dep-20261228-1200-01",
            "kind": "wave.deployed",
            "recorded_at": "2026-12-28T12:00:00Z",
            "valid_from": "2026-12-28T12:00:00Z",
            "valid_until": None,
            "wave_id": "W01-alpha",
            "actor": "verifier",
            "evidence_level": "verified_run",
            "status": "live",
            "supersedes": [],
            "refs": {
                "source_sha": "2222222bbbbbbb",
                "model_sha": "1111111aaaaaaa",
                "binary_sha": "3333333ccccccc",
            },
            "entities": ["Mothman-Z"],
            "tags": ["release"],
            "summary": "Deploy W01-alpha.",
            "payload": {
                "competition_id": 38,
                "deploy_run_id": 1001,
                "readback_run_id": 1002,
                "controls_untouched": True,
                "rust_accounts_md5": {"Mothman-Z": "a" * 32},
            },
        },
        {
            "schema": mem.SCHEMA_LOG,
            "id": "wav-20261228-1210-01",
            "kind": "wave.closed",
            "recorded_at": "2026-12-28T12:10:00Z",
            "valid_from": "2026-12-28T12:10:00Z",
            "valid_until": None,
            "wave_id": "W01-alpha",
            "actor": "coordinator",
            "evidence_level": "verified_run",
            "status": "shipped",
            "supersedes": [],
            "refs": {"source_sha": "2222222bbbbbbb", "model_sha": "1111111aaaaaaa"},
            "entities": ["W01-alpha"],
            "tags": ["shipped"],
            "summary": "Close W01-alpha.",
            "payload": {"next_wave_id": "W02-beta"},
        },
        {
            "schema": mem.SCHEMA_LOG,
            "id": "wav-20261228-1300-01",
            "kind": "wave.opened",
            "recorded_at": "2026-12-28T13:00:00Z",
            "valid_from": "2026-12-28T13:00:00Z",
            "valid_until": None,
            "wave_id": "W02-beta",
            "actor": "coordinator",
            "evidence_level": "verified_run",
            "status": "in_progress",
            "supersedes": [],
            "refs": {},
            "entities": ["W02-beta"],
            "tags": ["beta"],
            "summary": "Open W02-beta.",
            "payload": {
                "parent_wave_id": "W01-alpha",
                "runtime_root": "eval-loop/runtime/checks/beta",
                "scorecard_version": "v3-d3-d6",
                "required_gates": ["dev27-v2.5b", "film"],
            },
        },
        _make_wave_gate(
            "gate-20261228-1500-dev27",
            wave_id="W02-beta",
            gate_name="dev27-v2.5b",
            suite_id="dev27-v2.5b",
            scorecard_version="v3-d3-d6",
            comparable_group="dev27-v2.5b/sc-v3",
            valid_from="2026-12-28T15:00:00Z",
            trade_net=4200.0,
            model_sha="4444444ddddddd",
            source_sha="5555555eeeeeee",
        ),
        _make_wave_gate(
            "gate-20261228-1530-blind2",
            wave_id="W02-beta",
            gate_name="blind-v2",
            suite_id="blind-v2",
            scorecard_version="v3-d3-d6",
            comparable_group="blind-v2/sc-v3",
            split_provenance="test",
            valid_from="2026-12-28T15:30:00Z",
            trade_net=900.0,
            sealed_pool_delta={"pool": "demo_pool", "origins_spent": 5},
            model_sha="4444444ddddddd",
            source_sha="5555555eeeeeee",
        ),
    ]
    (root / mem.DECISIONS_REL).write_text(
        "\n".join(json.dumps(r, separators=(",", ":")) for r in decisions) + "\n",
        encoding="utf-8",
    )
    (root / mem.WAVES_REL).write_text(
        "\n".join(json.dumps(r, separators=(",", ":")) for r in waves) + "\n",
        encoding="utf-8",
    )
    mem.rebuild_repo(root)


class MemTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        _seed_temp_repo(self.root)

    def test_deterministic_rebuild_validate_and_staleness_detection(self):
        ok, errs, summary = mem.validate_repo(self.root)
        self.assertTrue(ok, errs)
        self.assertEqual(summary["sealed_budgets"]["demo_pool"]["remaining"], 8)
        self.assertEqual(summary["live_wave"], "W01-alpha")
        self.assertEqual(summary["active_wave"], "W02-beta")

        sj_before = (self.root / mem.STATE_JSON_REL).read_text(encoding="utf-8")
        sm_before = (self.root / mem.STATE_MD_REL).read_text(encoding="utf-8")
        mem.rebuild_repo(self.root)
        self.assertEqual(sj_before, (self.root / mem.STATE_JSON_REL).read_text(encoding="utf-8"))
        self.assertEqual(sm_before, (self.root / mem.STATE_MD_REL).read_text(encoding="utf-8"))
        self.assertLessEqual(len(sm_before.splitlines()), mem.STATE_MD_MAX_LINES)

        # Mutate state.json -> validate must fail on staleness
        (self.root / mem.STATE_JSON_REL).write_text("{}\n", encoding="utf-8")
        ok2, errs2, _ = mem.validate_repo(self.root)
        self.assertFalse(ok2)
        self.assertTrue(any("stale" in e for e in errs2))

    def test_supersession_and_bitemporal_as_of(self):
        state_now = json.loads((self.root / mem.STATE_JSON_REL).read_text(encoding="utf-8"))
        self.assertEqual(state_now["active_decision_ids"], ["dec-20261228-1600-01"])
        self.assertNotIn("dec-20261228-1000-01", state_now["active_decision_ids"])

        # As of 13:30Z: dec-1000-01 is still active, W02-beta blind2 has not run yet (13 remaining)
        decisions, waves, _ = mem.load_all_records(self.root)
        past = mem.project_state(
            decisions, waves, as_of=mem.parse_ts("2026-12-28T13:30:00Z")
        )
        self.assertEqual(past["active_decision_ids"], ["dec-20261228-1000-01"])
        self.assertEqual(past["sealed_budgets"]["demo_pool"]["remaining"], 13)
        self.assertEqual(past["live_production"]["wave_id"], "W01-alpha")
        self.assertEqual(past["open_questions"], [])

    def test_fts5_search_why_history_and_lineage(self):
        hits = mem.search_records(self.root, "ravager")
        ids = [h["record"]["id"] for h in hits]
        # Active decision and active dead_end both appear; superseded dec-1000-01 hidden by default
        self.assertIn("dec-20261228-1600-01", ids)
        self.assertIn("dec-20261228-1400-01", ids)
        self.assertNotIn("dec-20261228-1000-01", ids)

        hits_all = mem.search_records(self.root, "ravager", include_rejected=True)
        self.assertIn("dec-20261228-1000-01", [h["record"]["id"] for h in hits_all])

        # Hyphenated query must not trigger FTS5 syntax error
        hits_hyphen = mem.search_records(self.root, "over-retreat")
        self.assertEqual([h["record"]["id"] for h in hits_hyphen], ["dec-20261228-1400-01"])

        why_res = mem.query_why(self.root, entity="pro_policy.rs")
        self.assertEqual(len(why_res["decisions"]), 1)
        self.assertEqual(len(why_res["dead_ends"]), 1)
        self.assertEqual(len(why_res["questions"]), 1)

        hist = mem.query_history(self.root, group="dev27-v2.5b/sc-v3")
        self.assertEqual(len(hist["entries"]), 1)
        self.assertEqual(hist["entries"][0]["wave_id"], "W02-beta")
        self.assertTrue(
            any("Scorecard era boundary" in w and "dev27/pre-d1d2-v2" in w for w in hist["warnings"])
        )

        lin = mem.query_lineage(self.root, "4444444")
        self.assertEqual(lin["matched_waves"], ["W02-beta"])
        self.assertEqual([w["wave_id"] for w in lin["wave_dag"]], ["W01-alpha", "W02-beta"])

    def test_append_and_validation_guardrails(self):
        # Reject em-dash without modifying decisions.jsonl on disk
        before_dec = (self.root / mem.DECISIONS_REL).read_text(encoding="utf-8")
        bad_ascii = _make_decision(
            "dec-20261228-1700-01",
            recorded_at="2026-12-28T17:00:00Z",
            valid_from="2026-12-28T17:00:00Z",
            summary="Bad em-dash \u2014 rejected.",
        )
        with self.assertRaises(ValueError):
            mem.append_record(self.root, "decision", bad_ascii)
        self.assertEqual((self.root / mem.DECISIONS_REL).read_text(encoding="utf-8"), before_dec)

        # Reject /home/ path
        bad_path = _make_decision(
            "dec-20261228-1700-02",
            recorded_at="2026-12-28T17:00:00Z",
            valid_from="2026-12-28T17:00:00Z",
            summary="Path /home/alice/secret leaked.",
        )
        with self.assertRaises(ValueError):
            mem.append_record(self.root, "decision", bad_path)

        # Reject train leakage on sealed pool
        bad_train = _make_wave_gate(
            "gate-20261228-1700-leak",
            wave_id="W02-beta",
            split_provenance="train",
            valid_from="2026-12-28T17:00:00Z",
            sealed_pool_delta={"pool": "demo_pool", "origins_spent": 1},
        )
        with self.assertRaises(ValueError):
            mem.append_record(self.root, "wave", bad_train)

        # Reject sealed pool overdraw (8 remaining, trying to spend 9)
        bad_budget = _make_wave_gate(
            "gate-20261228-1705-overdraw",
            wave_id="W02-beta",
            gate_name="blind-v3",
            suite_id="blind-v3",
            comparable_group="blind-v3/sc-v3",
            split_provenance="test",
            valid_from="2026-12-28T17:05:00Z",
            sealed_pool_delta={"pool": "demo_pool", "origins_spent": 9},
        )
        with self.assertRaises(ValueError):
            mem.append_record(self.root, "wave", bad_budget)

        # Reject dead_end without reopen_if
        bad_dead = _make_decision(
            "dec-20261228-1710-01",
            kind="dead_end",
            status="rejected",
            recorded_at="2026-12-28T17:10:00Z",
            valid_from="2026-12-28T17:10:00Z",
            summary="Dead end missing reopen_if.",
            payload={},
        )
        with self.assertRaises(ValueError):
            mem.append_record(self.root, "decision", bad_dead)

        # Reject nonexistent supersession target
        bad_sup = _make_decision(
            "dec-20261228-1712-01",
            recorded_at="2026-12-28T17:12:00Z",
            valid_from="2026-12-28T17:12:00Z",
            supersedes=["dec-19990101-0000-missing"],
            summary="Missing supersession target.",
        )
        with self.assertRaises(ValueError):
            mem.append_record(self.root, "decision", bad_sup)

        # Valid append succeeds and updates state + SQLite
        good = _make_decision(
            "dec-20261228-1720-01",
            recorded_at="2026-12-28T17:20:00Z",
            valid_from="2026-12-28T17:20:00Z",
            closes=["q-20261228-1630-01"],
            tags=["iql"],
            summary="Completed IQL beta sweep.",
        )
        mem.append_record(self.root, "decision", good)
        ok, errs, _ = mem.validate_repo(self.root)
        self.assertTrue(ok, errs)
        state = json.loads((self.root / mem.STATE_JSON_REL).read_text(encoding="utf-8"))
        self.assertEqual(state["open_questions"], [])

        # Duplicate ID rejected
        with self.assertRaises(ValueError):
            mem.append_record(self.root, "decision", good)

    def test_web_state_snapshot_and_audit_hook(self):
        web = mem.web_state_snapshot(self.root)
        self.assertEqual(web["schema"], mem.SCHEMA_STATE)
        self.assertEqual(web["sealed_budgets"]["demo_pool"]["remaining"], 8)
        self.assertIn("digest", web)
        self.assertEqual(len(web["digest"]["recent_dead_ends"]), 1)
        self.assertNotIn("/home/", json.dumps(web))

        # Audit hook passes on valid temp repo and fails on corrupted memory/
        spec = importlib.util.spec_from_file_location(
            "audit_test_mod", REPO_ROOT / "tools" / "audit-generality-layering.py"
        )
        audit_mod = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = audit_mod
        spec.loader.exec_module(audit_mod)

        res_ok = audit_mod.audit_memory_log(self.root)
        self.assertTrue(res_ok["present"])
        self.assertTrue(res_ok["passed"], res_ok["errors"])

        (self.root / mem.STATE_MD_REL).write_text("stale\n", encoding="utf-8")
        res_bad = audit_mod.audit_memory_log(self.root)
        self.assertTrue(res_bad["present"])
        self.assertFalse(res_bad["passed"])

    def test_live_repo_backfill_invariants(self):
        ok, errs, summary = mem.validate_repo(REPO_ROOT)
        self.assertTrue(ok, errs)
        self.assertTrue(summary["live_wave"])
        self.assertEqual(summary["sealed_budgets"]["hsc28_virgin_2026"]["initial"], 124)
        self.assertGreaterEqual(summary["sealed_budgets"]["hsc28_virgin_2026"]["remaining"], 0)
        self.assertLessEqual(summary["sealed_budgets"]["hsc28_virgin_2026"]["remaining"], 9)

        # Verify historical bitemporal projections remain stable across future waves
        decisions, waves, _ = mem.load_all_records(REPO_ROOT)
        hist_v24 = mem.project_state(
            decisions, waves, as_of=mem.parse_ts("2026-12-28T18:00:00Z")
        )
        self.assertEqual(hist_v24["live_production"]["wave_id"], "W04-v2.4")
        self.assertEqual(hist_v24["sealed_budgets"]["hsc28_virgin_2026"]["remaining"], 15)

        hist_v27c = mem.project_state(
            decisions, waves, as_of=mem.parse_ts("2026-12-29T06:00:00Z")
        )
        self.assertEqual(hist_v27c["live_production"]["wave_id"], "W07-v2.7c")
        self.assertEqual(hist_v27c["sealed_budgets"]["hsc28_virgin_2026"]["remaining"], 9)


if __name__ == "__main__":
    unittest.main()
