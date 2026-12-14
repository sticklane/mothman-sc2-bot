"""Inventory declared tactics, planning APIs and arena scenarios without running SC2."""

import argparse
import hashlib
import json
import re
import subprocess
from collections import Counter, defaultdict
from pathlib import Path

RACE_CODE = {"Protoss": "P", "Terran": "T", "Zerg": "Z"}
SCENARIO_TOKEN = re.compile(r"\bsc2-[a-z0-9]+(?:-[a-z0-9]+)+\b")
# Read source forms without expanding, importing or compiling the modules.
READ_PROVIDES = r"""
(begin
  (require json)
  (write-json
   (for/list ([path (in-list (read-json))])
     (call-with-input-file path
       (lambda (in)
         (port-count-lines! in)
         (read-line in)
         (let loop ([forms '()])
           (define stx (read-syntax path in))
           (cond [(eof-object? stx) (reverse forms)]
                 [else
                  (define children (syntax->list stx))
                  (if (and (pair? children) (eq? (syntax-e (car children)) 'provide))
                      (loop (append
                             (reverse
                              (for/list ([spec (in-list (cdr children))])
                                (define datum (syntax->datum spec))
                                (cond
                                  [(symbol? datum)
                                   (hasheq 'kind "binding" 'name (symbol->string datum)
                                           'line (syntax-line spec))]
                                  [(and (pair? datum) (eq? (car datum) 'struct-out))
                                   (hasheq 'kind "struct-out" 'name (format "~a" (cadr datum))
                                           'line (syntax-line spec))]
                                  [else (hasheq 'kind "provide-form" 'name (format "~s" datum)
                                                'line (syntax-line spec))])))
                             forms))
                      (loop forms))])))))))
"""


def _sha(data):
    return hashlib.sha256(data).hexdigest()


def _test_imports(repo):
    locations = defaultdict(list)
    quoted_path = re.compile(r'"(?:\.\./)+((?:lib/)?(?:tactics|plan)/[^"]+\.rkt)"')
    for path in sorted((repo / "tests").rglob("*.rkt")):
        content = path.read_text(encoding="utf-8")
        for line_no, line in enumerate(content.splitlines(), 1):
            for match in quoted_path.finditer(line.split(";", 1)[0]):
                name = match[1]
                key = name if name.startswith("lib/") else f"lib/{name}"
                locations[key].append(
                    {"path": path.relative_to(repo).as_posix(), "line": line_no}
                )
    return locations


def _scenario_links(content, ids, prefixes):
    exact, possible = [], []
    seen = set()
    for line_no, line in enumerate(content.splitlines(), 1):
        for token in SCENARIO_TOKEN.findall(line):
            if (line_no, token) in seen:
                continue
            seen.add((line_no, token))
            if token in ids:
                exact.append({"id": token, "line": line_no})
            elif token in prefixes:
                possible.append(
                    {
                        "reference": token,
                        "candidate_ids": prefixes[token],
                        "line": line_no,
                    }
                )
    return exact, possible


def build(repo):
    """Build the source inventory for a checkout with the arena catalog."""
    repo = Path(repo).resolve()
    catalog_path = "tools/arena-scenarios.json"
    raw = (repo / catalog_path).read_bytes()
    catalog = json.loads(raw)
    scenarios = []
    ids = set()
    matchups = {
        f"{ours}v{theirs}": {"scenario_ids": [], "by_category": {}}
        for ours in RACE_CODE.values()
        for theirs in RACE_CODE.values()
    }
    prefixes = defaultdict(list)
    for record in sorted(catalog["scenarios"], key=lambda row: row["id"]):
        sid = record["id"]
        if sid in ids:
            raise ValueError(f"duplicate scenario: {sid}")
        ids.add(sid)
        parts = sid.split("-")
        for count in range(3, len(parts)):
            prefixes["-".join(parts[:count])].append(sid)
        ours, theirs = record["our_race"], record["enemy_race"]
        matchup = f"{RACE_CODE[ours]}v{RACE_CODE[theirs]}"
        row = {
            "id": sid,
            "our_race": ours,
            "enemy_race": theirs,
            "matchup": matchup,
            "category": record["category"],
            "tags": record.get("patterns") or [],
            "tier": record["tier"],
            "fast_core": record["fast_core"],
            "scoring_mode": record.get("scoring_mode", "combat"),
            "terrain": record.get("terrain", "open"),
            "source": record.get("source", "core"),
            "description": record["description"],
            "origin_match_id": record.get("origin_match_id"),
            "map": record.get("map"),
            "expected_abilities": record.get("expected_abilities") or [],
            "non_combat_objective": record.get("non_combat_objective"),
            "requires_5014": record.get("requires_5014", False),
            "source_links": [],
        }
        scenarios.append(row)
        matchups[matchup]["scenario_ids"].append(sid)
        matchups[matchup]["by_category"].setdefault(row["category"], []).append(sid)
    rows_by_id = {row["id"]: row for row in scenarios}
    modules = []
    test_imports = _test_imports(repo)
    paths = sorted(
        path
        for layer in ("plan", "tactics")
        for path in (repo / "lib" / layer).rglob("*.rkt")
    )
    if not paths:
        raise ValueError("no Racket source modules found in lib/plan or lib/tactics")
    exports = json.loads(
        subprocess.run(
            ["racket", "-e", READ_PROVIDES],
            input=json.dumps([str(path) for path in paths]),
            text=True,
            stdout=subprocess.PIPE,
            check=True,
        ).stdout
    )
    for path, bindings in zip(paths, exports, strict=True):
        data = path.read_bytes()
        rel = path.relative_to(repo).as_posix()
        exact, possible = _scenario_links(data.decode("utf-8"), ids, prefixes)
        for link in exact:
            rows_by_id[link["id"]]["source_links"].append(
                {"path": rel, "line": link["line"]}
            )
        modules.append(
            {
                "path": rel,
                "sha256": _sha(data),
                "exports": bindings,
                "explicit_scenario_links": exact,
                "possible_scenario_links": possible,
                "test_import_locations": test_imports[rel],
                "coverage_status": "explicit-reference"
                if exact
                else "unverified"
                if possible
                else "no-reference-found",
            }
        )
    return {
        "schema_version": 1,
        "catalog": {
            "path": catalog_path,
            "schema_version": catalog["schema_version"],
            "sha256": _sha(raw),
        },
        "counts": {
            "scenarios": len(scenarios),
            "modules": len(modules),
            "export_declarations": sum(len(module["exports"]) for module in modules),
            "scenarios_with_explicit_references": sum(
                bool(row["source_links"]) for row in scenarios
            ),
            "modules_by_reference_status": dict(
                Counter(module["coverage_status"] for module in modules)
            ),
        },
        "evidence": {
            "explicit": "A full catalog ID occurs in source text. A reference does not establish coverage.",
            "possible": "A source token is only a prefix of one or more catalog IDs.",
            "test_imports": "Test files with quoted module paths. Assertions and execution are unverified.",
            "exports": "Declared provide forms, with struct and re-export declarations kept intact.",
        },
        "scenarios": scenarios,
        "modules": modules,
        "matchups": matchups,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("repo", type=Path)
    parser.add_argument("-o", "--out", type=Path)
    args = parser.parse_args()
    result = json.dumps(build(args.repo), indent=2, sort_keys=True) + "\n"
    if args.out:
        args.out.write_text(result, encoding="utf-8")
    else:
        print(result, end="")


if __name__ == "__main__":
    main()
