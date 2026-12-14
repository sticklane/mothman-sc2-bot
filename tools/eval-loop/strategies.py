"""Build a source and replay evidence inventory without launching StarCraft II."""

import argparse
import json
import re
from collections import Counter, defaultdict
from hashlib import sha256
from importlib.util import module_from_spec, spec_from_file_location
from pathlib import Path

DEFAULT_REPO = Path.home() / "repos/mothman-sc2-bot"
DEFAULT_REFERENCE = Path(__file__).resolve().parent / "inputs/reference.jsonl"
DEFAULT_LABELS = Path(__file__).resolve().parent / "inputs/labels.json"
REGISTRY = "builds/registry.rkt"
CLASSIFIER = "tools/sc2_scenario_buckets.py"
HANDOFF_CONSUMER = "lib/macro/counter-comp-solver.rkt"
FAMILIES = {
    "protoss": "standard",
    "terran": "standard",
    "zerg": "standard",
    "cheese": "cheese",
    "reactive": "reactive",
}
SELECTORS = {
    "DEFAULT-MACRO-BY-MATCHUP": "default-opening",
    "CHEESE-BY-MATCHUP": "auto-cheese",
    "RANDOM-CHEESE-BY-MATCHUP": "random-start-cheese",
    "RANDOM-VS-UNKNOWN-CHEESE-BY-RACE": "unknown-opponent-cheese",
}


def _definition(text, name):
    match = re.search(
        rf"^\(define {name}\s+(.*?)(?=\n\n|\Z)", text, re.MULTILINE | re.DOTALL
    )
    if match is None:
        raise ValueError(f"Missing registry definition {name}")
    return match.group(1)


def _keyword(text, name, default=None):
    match = re.search(rf'#:{name}\s+("[^"\n]*"|[^\s()\[\]]+)', text)
    if match is None:
        return default
    return match.group(1).strip('"')


def _symbols(text, name):
    match = re.search(rf"#:{name}\s+\(([^()]*)\)", text)
    return match.group(1).split() if match else []


def _playbooks(repo):
    registry = (repo / REGISTRY).read_text()
    registered = set()
    for group in ("MACRO-PLAYBOOKS", "REACTIVE-PLAYBOOKS", "CHEESE-PLAYBOOKS"):
        registered.update(re.findall(r"[\w-]+", _definition(registry, group))[1:])
    records = {}
    outgoing = {}
    for directory, family in FAMILIES.items():
        for file in sorted((repo / "builds" / directory).glob("*.rkt")):
            text = re.sub(r"^\s*;[^\n]*", "", file.read_text(), flags=re.MULTILINE)
            symbol = re.search(r"\(define-build\s+(\S+)", text)
            if not symbol:
                raise ValueError(f"Missing define-build in {file}")
            binding = symbol.group(1)
            identity = _keyword(text, "id", binding)
            if binding in records or any(
                row["id"] == identity for row in records.values()
            ):
                raise ValueError(f"Duplicate playbook {identity}")
            source = file.relative_to(repo).as_posix()
            matchup = _keyword(text, "matchup")
            handoff = None
            if "#:handoff" in text:
                content = text.split("#:handoff", 1)[1].split("#:cheese", 1)[0]
                composition = re.search(r"#:comp\s+\(([^()]*)\)", content)
                activation = re.search(r"#:at\s+(.*?)\s+#:", content, flags=re.DOTALL)
                worker_cap = _keyword(content, "worker-cap")
                max_bases = _keyword(content, "max-bases")
                handoff = {
                    "name": f"{_keyword(text, 'name', identity)} midgame handoff",
                    "composition_weights": {
                        unit: float(weight)
                        for unit, weight in re.findall(
                            r"\[([^\s\]]+)\s+([^\s\]]+)\]", composition[1]
                        )
                    }
                    if composition
                    else {},
                    "tech_chain": _symbols(content, "tech-chain"),
                    "upgrades": _symbols(content, "upgrades"),
                    "activation": " ".join(activation[1].split())
                    if activation
                    else None,
                    "worker_cap": int(worker_cap) if worker_cap else None,
                    "max_bases": int(max_bases) if max_bases else None,
                    "release_at": _keyword(content, "release-at"),
                    "consumer_source": HANDOFF_CONSUMER,
                }

            records[binding] = {
                "id": identity,
                "name": _keyword(text, "name", identity),
                "summary": _keyword(text, "summary", ""),
                "family": family,
                "declared": {
                    "matchup": matchup,
                    "archetype": _keyword(text, "archetype", "macro-3base"),
                    "source": source,
                },
                "registered": binding in registered,
                "wired": [],
                "observed": None,
                "midgame_handoff": handoff,
            }
            outgoing[binding] = [
                (target, "reactive-branch")
                for target in sorted(set(re.findall(r"->\s+([\w-]+)\s*\]", text)))
            ]
            followup = _keyword(text, "followup")
            if followup is not None:
                outgoing[binding].append((followup, "cheese-followup"))
    if registered - records.keys():
        raise ValueError(
            f"Registry bindings without declarations: {sorted(registered - records.keys())}"
        )

    for table, mode in SELECTORS.items():
        block = _definition(registry, table)
        entries = re.findall(r"'([\w-]+)\s+(\(list\s+[^)]+\)|[\w-]+)", block)
        for key, expression in entries:
            symbols = (
                expression[6:-1].split()
                if expression.startswith("(list ")
                else [expression]
            )
            for slot, symbol in enumerate(symbols, start=1):
                records[symbol]["wired"].append(
                    {
                        "mode": mode,
                        "source": REGISTRY,
                        "table": table,
                        "slot": slot,
                        **(
                            {"race": key}
                            if mode == "unknown-opponent-cheese"
                            else {"matchup": key}
                        ),
                    }
                )
    for binding, record in records.items():
        if record["registered"] and record["family"] == "cheese":
            record["wired"].append(
                {"mode": "explicit-cheese-profile", "source": REGISTRY}
            )
        for target, mode in outgoing[binding]:
            records[target]["wired"].append(
                {
                    "mode": mode,
                    "source": record["declared"]["source"],
                    "from_playbook": record["id"],
                    "from_declared_matchup": record["declared"]["matchup"],
                }
            )
    return sorted(records.values(), key=lambda record: record["id"].lower())


def _classification(repo):
    spec = spec_from_file_location("arena_strategy_scenarios", repo / CLASSIFIER)
    module = module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _pro_observations(reference, labels, classifier):
    with labels.open(encoding="utf-8") as stream:
        label_rows = json.load(stream)
    labels_by_side = defaultdict(set)
    for row in label_rows:
        if (
            row.get("cohort") == "pro_corpus"
            and row.get("scenario_bucket") in classifier.SCENARIO_IDS
        ):
            labels_by_side[row["replay"], row["pid"], row["matchup"]].add(
                row["scenario_bucket"]
            )

    labels_by_identity = defaultdict(set)
    matchups_by_identity = {}
    replay_ids = {}
    path_fallback = set()
    input_rows = 0
    with reference.open(encoding="utf-8") as stream:
        for line in stream:
            if not line.strip():
                continue
            input_rows += 1
            side = json.loads(line)
            path = Path(side["replay_path"])
            if path not in replay_ids:
                if path.is_file():
                    replay_ids[path] = sha256(path.read_bytes()).hexdigest()
                else:
                    replay_ids[path] = str(path.resolve())
                    path_fallback.add(path)
            pid, matchup = side["pid"], side["matchup"]
            identity = (replay_ids[path], pid)
            previous = matchups_by_identity.setdefault(identity, matchup)
            if previous != matchup:
                raise ValueError(
                    f"Conflicting matchups for replay side {path.name} P{pid}"
                )
            labels_by_identity[identity].update(labels_by_side[path.name, pid, matchup])

    counts = Counter(
        (
            matchups_by_identity[identity],
            next(iter(names)) if len(names) == 1 else "unclassified",
        )
        for identity, names in labels_by_identity.items()
    )
    scenarios = {}
    for matchup in sorted({*classifier.MATCHUPS, *(matchup for matchup, _ in counts)}):
        metadata = classifier.MATCHUP_SCENARIO_META.get(matchup, {})
        buckets = []
        for scenario in classifier.SCENARIO_IDS:
            name, description = metadata.get(scenario, (scenario, ""))
            buckets.append(
                {
                    "id": scenario,
                    "name": name,
                    "description": description,
                    "observed_sides": counts[matchup, scenario],
                }
            )
        buckets.append(
            {
                "id": "unclassified",
                "name": "Unclassified",
                "observed_sides": counts[matchup, "unclassified"],
            }
        )
        scenarios[matchup] = buckets

    summary = {
        "pro_input_rows": input_rows,
        "pro_replays": len(set(replay_ids.values())),
        "pro_sides": len(labels_by_identity),
        "pro_unclassified_sides": sum(
            n for (_, scenario), n in counts.items() if scenario == "unclassified"
        ),
        "pro_classified_sides": sum(
            n for (_, scenario), n in counts.items() if scenario != "unclassified"
        ),
        "pro_scenario_buckets_observed": len(
            {
                scenario
                for (_, scenario), n in counts.items()
                if n and scenario != "unclassified"
            }
        ),
        "pro_matchup_scenario_cells_observed": sum(
            n > 0 for (_, scenario), n in counts.items() if scenario != "unclassified"
        ),
        "pro_paths_without_replay_bytes": len(path_fallback),
    }
    return scenarios, summary


def inventory(repo=DEFAULT_REPO, reference=DEFAULT_REFERENCE, labels=DEFAULT_LABELS):
    repo, reference, labels = map(Path, (repo, reference, labels))
    playbooks = _playbooks(repo)
    scenarios, pro_counts = _pro_observations(reference, labels, _classification(repo))
    handoffs = [
        record["midgame_handoff"] for record in playbooks if record["midgame_handoff"]
    ]
    fingerprints = {
        json.dumps(
            {key: value for key, value in handoff.items() if key != "name"},
            sort_keys=True,
        )
        for handoff in handoffs
    }
    return {
        "schema_version": 1,
        "sources": {
            "repository": str(repo.resolve()),
            "registry": REGISTRY,
            "runtime_cheese_selector": "lib/bot-runtime.rkt",
            "runtime_opening_executor": "lib/macro/bo-executor.rkt",
            "pro_reference": str(reference.resolve()),
            "pro_scenario_labels": str(labels.resolve()),
            "pro_scenario_definitions": CLASSIFIER,
        },
        "summary": {
            "declared_playbooks": len(playbooks),
            "declared_by_family": dict(
                Counter(record["family"] for record in playbooks)
            ),
            "registered_playbooks": sum(record["registered"] for record in playbooks),
            "wired_playbooks": sum(bool(record["wired"]) for record in playbooks),
            "auto_cheese_playbooks": sum(
                any(route["mode"] == "auto-cheese" for route in record["wired"])
                for record in playbooks
            ),
            "midgame_handoffs": len(handoffs),
            "distinct_handoff_configurations": len(fingerprints),
            **pro_counts,
        },
        "playbooks": playbooks,
        "pro_scenarios": scenarios,
        "limitations": [
            "Wiring records capture source-level selector tables and named branches, whose predicates and race checks still apply.",
            "Midgame handoffs are composition, technology and upgrade targets attached to opening playbooks. The runtime solver can adapt them.",
            "Observed professional labels are broad replay-based scenarios. They do not identify the bot playbook or independently count a midgame execution.",
            "Null playbook observation means exact build execution was not verified. Unclassified professional sides have missing or conflicting scenario labels in the supplied audit.",
            "Professional sides are deduplicated with the replay SHA-256 and tracker player ID. Missing replay bytes use the resolved path. Both sides of a mirror can contribute.",
        ],
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", type=Path, default=DEFAULT_REPO)
    parser.add_argument("--reference", type=Path, default=DEFAULT_REFERENCE)
    parser.add_argument("--labels", type=Path, default=DEFAULT_LABELS)
    parser.add_argument(
        "--output", type=Path, default=Path(__file__).with_name("strategies.json")
    )
    args = parser.parse_args()
    report = inventory(args.repo, args.reference, args.labels)
    args.output.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
