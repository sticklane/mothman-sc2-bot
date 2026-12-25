# Mothman investigations

Use this page for decisions that remain open. The chronological handoff and
study reports preserve evidence, including ideas that later runs superseded.
A proposed next test in an older report does not make it active.

## How to finish a question

Keep one active gameplay question. A new user priority can replace it. Use
parallel work for the same decision, such as checking data, a control or
another explanation. Record the first changed order and the whole team's
result. End each run with a decision to ship, reject, or rerun for one
specific missing observation. A rejected variant leaves the queue. If a
new observation invalidates the decision, record that observation before
reopening it. A flag or archived binary alone is not an open investigation.

Evidence below lives under `~/sc2-local-arena/eval-loop/runtime/checks/`.
Reviewed Dec 25, 2026. The list covers recent Rust gameplay and release
decisions. Historical Racket experiments are outside the active queue.

## Queue in decision order

1. **Shared command budget under sustained pressure.** In four Terran
   production drills, the current release limits delayed purchases in
   612 decision frames. On Persephone the longest continuously blocked
   purchase that eventually succeeded waited 132 loops. A promotion for
   the oldest denied training order reduced blocked frames overall but
   cost seven workers on Persephone. Reject it and the blanket rule
   favoring ready shots. Trace the first avoidable command before
   saturation. Compare keeping the existing order with sending another
   order, using the same limits. Protect workers and army together.
   Repeat a gain on another race and a rush opening before deployment.
   See `line-1303/report.md` and [drills](SITUATION-TRAINING.md#compare-orders-under-the-release-limits).
2. **Worker response to a lone scout.** The damage-triggered pair prevented
   38 worker deaths in eight attacks, with no pulls for three benign scouts.
   All used one map and seed. Compare zero, one and two healthy responders
   in the same attacks on a second map. Keep the smallest response that
   preserves the workers and mining, returns to work and leaves passing
   scouts alone. Check the deployed source independently of the copy on
   main. See `commitments-1027/report.md`.
3. **Threats covered by other units.** Resolve whether enough weapons can
   reach the dangerous target before the screen kills the attackers.
   The isolated gun improved, the two-gun trial lost up to 50 Marines vs
   40, and early Baneling interception failed with additional attackers.
   Keep the isolated, overlapping, ordinary and retreating controls. Require
   target removal and improved team survival across starts before replacing
   the live target rule. See `approach-0933`, `intercept-0719` and
   `retarget-0633`. Close the old Blink and interception variants as
   unsuitable for general deployment.
4. **Production after expansion.** Determine whether the old missing
   second gas pattern still occurs with current code and actual gas demand.
   Replay 5229465 and 5228800 against the current opening with a quiet
   control and early pressure. Check the first unfulfilled purchase,
   available producer, builder route, placement response and spending.
   Close if the original failure is gone. The broad supply overlap trial
   is rejected. Site rejection memory and recovery from Contaminate
   already shipped. See `sequence-2001`, `flow-1755`, `ratio-2010`
   and `receipts-0531`.

## Decisions already made

* Keep human-like release limits and free camera moves. Current upload
  windows showed 260 orders in a minute in seven of 37 Rust player-games.
  Low APM alone does not establish a blocked command. See `line-1303/apm/sc2.md`.
* Leave the Rust formation comparator disabled. Both revisions lost
  net damage at 48 loops across the paired starts. The separate learned
  pullback improved 7 of 10 new Roach layouts at 120 loops, but across
  all 12 cases it killed six fewer Zerglings and saved no Roaches.
  Reject a general pullback. See `line-1303/report.md`.
* Retain the time-aware blend as an offline forecast benchmark. It improved
  log loss on reused development games. Accuracy and the effect on play
  remain uncertain. Do not replace the live model on that evidence.

* Selection reconstruction was fixed and the order predictor retrained.
  Professional agreement is diagnostic. It does not justify changing an
  order. See `portraits-1154`.
* Reject unconditional pulls, duplicate suppression, fixed retreat timing,
  the blanket position exchange and route recovery. Saving a selected unit
  or matching a click can still lose the fight. See `support-0902`,
  `recipients-1014`, `weave-1233`, `pickup-0800` and `rejoin-0513`.
* The first learned action policy and bandit failed on unseen formations.
  Stop the two-step effort at the development result. It had no independent
  transfer test and the follow-up hurt more groups than it helped. No
  deployment or further training on that objective. See `branches-1210`.
* The professional splash study produced sparse targeting evidence.
  Do not treat every explosive unit as the equivalent of a sieged Tank.
  Scoring should account for allied damage and viable alternative victims.
  See `approach-0933`.

## Separate access issue

The hosted film room still needs confirmation of the Google sign-in origin
and permission to let unauthenticated requests reach the sign-in page.
Keep IAM private until approval. The local gallery, feedback subscriber,
and local review worker can run independently. See [Film room](FILM-ROOM.md).
