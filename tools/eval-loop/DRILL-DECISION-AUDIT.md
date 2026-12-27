# Audit live drill decisions

Run this from the repository with the existing replay decoder dependencies, `mpyq` and `s2protocol`. Give it the batch root, saved pro contact index and output ledger.

```bash
python3 -B tools/eval-loop/drill_decision_audit.py \
  --root "$batch" --pro "$pro_index" --out "$audit/decisions.jsonl" --jobs 2
```

The auditor discovers `GROUP/ID/status.json` under the batch root. Each attempt keeps its group in the key, including repairs, rematches and future groups. Use `--run GROUP/ID`, `--group NAME`, or `--limit N` for a subset. The latest row for each `root` and `run` is current. Repeating the command skips unchanged attempts. Changed inputs append a new row. The next run repairs an interrupted final write.

## Training qualification

Filter on `training.eligible` for combat training. A run qualifies when its replay identity and arena window audit successfully, it has a valid combat result, both live controllers accepted actions, and both starting rosters issued a traceable tactical order at every combat front. The run is excluded if a front has an inactive window, incomplete starting roster attribution, or absent local tactical orders. No-damage stalemates are excluded. A worker move or hold can qualify in a worker raid or defense. Gather, construction, unknown commands, and orders directed to another front remain useful diagnostics and contribute zero qualifying orders.

`training.accepted_commands` gives the API acceptance counts for the two replay slots. `fronts[].training.sides` gives the local tactical replay counts and per-side reasons. `training.fronts_failing_gate` identifies fronts requiring review. Noncombat attempts have `training.status` set to `noncombat` and can be reviewed for their own objectives.

## Replay and pro evidence

`sides` shows full replay command counts for both players. Each front also has complete and opening-window scopes. The opening covers up to 90 loops after the decision snapshot. Command samples retain the replay loop, unit selection, and destination when available. Commands record intent. Arena outcomes and tracker consequences record observed results after those decisions.

`pro.status = matched_local_contacts` means the index contains a distinct recorded contact with matching race matchup, role and active front count, compatible technique-relevant upgrades, similar rosters and a starting gap within four tiles. Source games are excluded. Pro comparison is separate from training eligibility. Matches apply to individual contacts. Terrain, patch behavior and control of the entire engagement may differ.

Run the focused checks with `python3 -B tools/eval-loop/test_drill_decision_audit.py`.

## How practice uses the audit

The drill worker and league run the same auditor on recorded concurrent fights. Each report includes the replay digest, qualified front counts and the auditor identity. Both arms must qualify with the same auditor and rival build for a paired score. The league also withholds practice time for unqualified pairs. Dedicated two-base tests retain their own pressure check. The pro index is optional for this scoring step.

A frozen runner uses its bundled reader. An installed live runner uses the reader beside it. If a reader, recording or verification is missing, retain the raw game for diagnosis and exclude the comparison. The separate Rust entry job checks both owners at release, requires a matching rival package in both arms and excludes passive opposition.

For a subsequent rotation, use live_roles.py with the same catalog and a new output directory and increment --cycle. Each scenario selects a pair of distinct race-compatible bots. A supplied --plan can specify the participants, seed, map and trial identifier. Retain case.json next to the recording so the auditor can map commands back to their starting units.
