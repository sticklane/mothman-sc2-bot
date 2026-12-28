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
Reviewed Dec 27, 2026. The list covers recent Rust gameplay and release
decisions. Historical Racket experiments are outside the active queue.

## Queue in decision order

**Dec 27. When should an escort leave a local fight?** Check the
Terran mirror and Protoss versus Zerg sites where one seed lost ground.
Compare the local shots and survival of the unit being covered before
changing the release condition. Keep the Zerg mirror as a control.

## Earlier decisions

**Dec 27. Release the raid and escort changes.** All eight Rust profiles
now use source `b541a5443783`. [Deployment](https://github.com/sticklane/mothman-sc2-bot/actions/runs/52205261990)
and [readback](https://github.com/sticklane/mothman-sc2-bot/actions/runs/52205408371)
verified the eight new uploads and eight unchanged Racket controls.
All 24 opening pairs kept the same orders. Wins in ten entry pairs
went from four to six, but the two builds issued identical requests
when replayed on all 20 captures. The evidence for promotion comes from
the separate raid and escort comparisons below. In packaged match 003
the last completed Depot died between a Barracks order and construction.
SC2 reported a delayed prerequisite error. Check
`escort-verification-1946/gate` and `cap/smoke/runs/verified`.

**Dec 27. Make Adept retreat order repeatable.** Several parents can
move on the same loop. Sort by actor tag before allocating actions.
Two runs of the follow-up binary matched byte for byte across 9,936
requests on 24 recordings. Against the original recordings, 26
requests reordered independent Move commands for distinct units.
The commands and destinations were otherwise identical. See
`integration-1934/gate/ordered-check.json`.

**Dec 27. Keep defensive Blink available during assault practice.**
The assault option used to suppress rescue even when no dive was
possible. On the two deep-screen recordings the fix matched all 885
requests from standard defense. The live repeat recovered nine defensive
casts but still lost every Stalker. Keep offensive Blink opt-in. A
defensive Blink cannot grant preference for Siege Tanks. See
`port-economy-1931/blink-v3/trial.json` and `blink-fallback-run`.

**Dec 27. Reject the apparent Hydralisk targeting gain.** Both policies
issued identical requests on the original two recordings and four
fresh games. In the two Immortal leads the orders changed but the
first firing cues came later. No new targeting override. See
`hydra-1942-CvMZNc`.

**Dec 27. Keep idle escorts near an ally fighting a different target.**
An idle unit on a distant route can cover an ally that is fighting a
target the escort cannot hit. The escort needs a nearby enemy it can
attack that also threatens its ally. This order cannot launch a wave.
See the [live comparison](combat-practice/README.md#check-local-support-in-simultaneous-fights).

On seeds 6029 and 8193 the integrated controller changed the first
request at release in four of nine matchups on each seed. In those
eight game pairs, 46 starting units received a distant attack order
in the first 128 loops with the control and 15 with the change.
Third observed cooldown rises went from 100 to 102 units. Across the
24 sites in these games the record went from 12 wins, 9 losses and
3 unresolved to 15 wins, 7 losses and 2 unresolved. Zerg mirror wins
went from three to six. Across all 54 site comparisons, including the
ten game pairs with unchanged requests on the control recordings, the
record went from 20/23/11 to 22/20/12. Both seeds use the same 27
training sites. Live outcomes also moved in unchanged controls.
See `integration-1934/clean6029.csv`, `clean8193.csv` and `order-comparison/`.

**Dec 27. Use Adept shades for screened worker raids.** The cast needs
visible workers beyond an armed screen and a reachable landing outside
weapon coverage. The parent can keep a confirmed retreat waypoint.
Recheck the projected arrival and cancel a dangerous transfer when ready.
In six pairs against four live opponents, worker kills rose from 24 to
37, surviving Adepts from five to nine, and passes from three to four.
All six pairs matched the seed, bot identities, map, spawn, Adept birth
positions and starting rosters. Release times differed by up to 12 loops.
The Terran raid gained five kills with all three Adepts alive. Against
one Zerg controller the raid killed four fewer Drones and saved one more
Adept. Both two-Adept starts still failed. See
`integration-1934/gate/adept-check.json` and `adepts/`.

**Dec 27. Leave the two-base learner off by default.** A previous Probe
saving did not repeat against a live Zerg opponent. Against Zerglings and
Roaches, three fresh pairs went from 32 to 44 Probe deaths, including
one to twelve at the natural. Only the control passed once. Both versions
passed the two Queen and Roach comparisons. See `pvz-learner-followup-1938`.

**Dec 27. Keep earlier Baneling targeting for Marines.** On all three
recorded Terran openings the first changed order came at loop 380.
The same build reproduced the original requests on three Stalker
and three Hydralisk recordings. In six paired defenses against two
active Zerg controllers, SCV losses fell from 163 to 98, mining rose
from 2,050 to 2,625 minerals, and passes rose from zero to two. Three
placements reuse one replay origin. The first opponent used archived
controls and the second used fresh controls. Check new formations
before extending this priority to other defenders. See
`marine-storage-1905` and the [combat report](COMBAT-RESULTS.md).

**Dec 27. Correct the apparent loss of solo wins.** Matching location
and verdicts reduced the comparison from eight solo wins versus two
site wins to three versus two for both controllers. First cooldown
resets matched within four loops on 31 of 32 recordings. Three routing
changes reduced distant orders but failed to improve the five bundle
outcomes. Keep the current controller. See the
[comparison](COMBAT-RESULTS.md#does-fighting-on-several-fronts-delay-combat)
and `sites-1843/`. The pro learner and released controller use different
policies. The new pro head alone changed no requests versus its predecessor.

**Dec 27. Keep trained combat changes local.** The [combat report](COMBAT-RESULTS.md)
covers the full comparison, control variants, training and test splits.
Only the opt-in controller uses the new local hazard check.

**Dec 27. Preserve threatened builders on started expansions.**
[The contact drills](RUST-ENTRY.md#did-the-intruder-actually-hit-a-worker-and-move-away)
confirmed four builders saved and both Terran resumptions. Passing scouts
produced no command differences. See `foundation-1801/review/done.md`.


**Dec 27. Keep the current line defense.** Scoring the worker's stop
position at the edge of a patch changed seven of 23 fresh pairs on at
least one stream. Both policies passed 19, both saved every hall, and the
trial lost five more workers. In the strongest apparent gain, casualties
had diverged before the trial's first changed order. On Torches a lone
attacking Drone killed five Probes with no defense, one with a single
responder and zero with two. Passing scouts drew no worker attacks.

**Dec 27. Keep the trained updates experimental.** A frozen pro-trained
opponent supplied 12 new training pairs. Six supplied seven preferences.
The additional direct-target correction moved the intended initial
attack in two held-out scenarios. Six matched runs lost 75 Probes versus
48 with neural predictions alone. See `slide-1734/report.md` and the
[training procedure](PRO-MICRO.md#learn-from-the-fight-where-an-order-changed).

**Dec 27. Reject the earlier whole-line transfer.** The guards had fired
before miners came under attack. In nine held-out pairs where replaying
each recording with the other build changed orders, Probe deaths fell
from 91 to 57. Nexus losses rose from one to six and Zergling kills
fell from 142 to 115. Team score fell by 1,245. In three TvZ wipes all
commands reproduced with both builds. The natural lost its guards and
seven surviving Zerglings continued to the main. See `line-1705/report.md`
and the [worker training procedure](PRO-MICRO.md#learn-when-to-move-workers-between-bases).

**Dec 27. Keep the current target controller.** In the first
[training runs](PRO-MICRO.md#learning-which-enemy-to-shoot), the
experimental ranker withdrew its own choice during windup for ten of
twelve credited challenger recipients. Discard those labels. Repeating
eight training cases with the handoff fixed produced ten local
comparisons where both policies fired. The Roach switch lost its
initial advantage. That earlier Adept trial split the shade and
body orders but improved neither worker kills nor survival. The later
worker raid comparison above tested a different controller. See
`choice-1629/report.md` and `choice-1629/fired/report.json`.

**Dec 27. Keep the current controller.** The third update reused 38 older
preferences and added five verified local preferences. Its commands
matched the second update throughout nine standard training, nine rush
training and nine held-out recordings. A separate trial limited point attacks to orders whose odds
increased after training. It only changed two of nine held-out ladder
traces. In those two defenses, repeat testing tied at four passes out of
six per arm. Broadening priority for contact explosives helped some
Marine defenses and hurt a Stalker defense. Neither experiment ships.

**Dec 27. First two training rounds.**
[Pro micro practice](PRO-MICRO.md) trained three race heads and used 38 drill
preferences. Keep the current ladder controller. The second learner passed
37/40 versus 38/40 in control, with 141 versus 149 worker losses. Zerg
passed all 12 but lost ten extra workers. All 27 scripted cases passed on
every version. See `unlock-1514/report.md` and `compare/decisions.csv`.

**Dec 27. Separate access to abilities from tactical execution.**
The 556-game sample largely predates the current ability paths. In the
quiet native Protoss mirror Blink completed at loop 13,300 of 13,440.
Terran could finish Stim in five of six private gas-reservation trials
while keeping early Tank production. The explicit Stim path now protects
gas for the next Tank. A free Factory or an unknown release time reserves
the full gas cost. A busy Factory credits mining until the first release.
In three spawn-matched pairs against active opponents, the sole Factory
was training a Tank when Stim research started. Stim completed against
all three races. Accepted casts through each shared cutoff numbered
11 against Protoss, 19 against Terran and seven against Zerg. Each
trial already led in material before the first cast. Keep research
opt-in for [local duels](SITUATION-TRAINING.md#does-an-upgrade-pay-for-the-production-it-delays).
See `stim-live-1946/host-parser/matched-summary.jsonl`.
Separate checks of the integrated duel launcher enabled the option
only on the host. Research finished at loop 13,536 in the Terran
mirror. The Protoss and Zerg checks ended without a purchase. The
option makes research eligible when funds and defenses allow it.
See `integration-1934/gate/cli-*.json`.
Use `upgrade_practice.py` to separate spending, completion and use.
See [battle comparisons](BATTLE-HISTOGRAMS.md) and `unlock-1514/compare/bridge.json`.

**Dec 27. Preserve a path to mining through a worker rush.** Shipped
7de1b61b3378 on all eight Rust accounts. In paired side attacks clears rose
from 7/12 to 12/12, worker deaths fell from 116 to 86 and minerals mined
rose from 9,445 to 10,790. Both builds cleared 18/18 direct attacks.
Three extreme cases ended with just one miner. In ten auxiliary tactics
cases wins held at four and losses rose from three to five. The cause is
unresolved. See `restart-1414/report.md` and `restart-1414/paired.md`.

**Dec 27. Reinforce workers already fighting.** All eight Rust profiles
received 260517d563e6. On Torches in the reconstruction of 5238463,
four workers had committed when 8161cd5413c3 held reinforcements on the
far side of the hall. The follow-up changed that order at loop 1648 in
all six repeats. Clears rose from 5/6 to 6/6. Minerals collected by 3:00
rose from 7,775 to 8,920. Worker losses fell from 54 to 36, still above
23 on f93bbef02841. All 21 scripted Gather orders in the walking cases
showed movement and a return to attack. All six timing and target variants
cleared too. In the 18 direct attacks the previous policy issued identical
orders on the same observations. Treat the observed 17 to 18 clears there
as run variation. See `relief-1403/report.md`. The screen of 1,162 pro games
found no group of eight workers near the opposing main before 3:00. The
current tactical model has no worker role or mining action.

**Dec 27. Pursue a lifted building over a cliff.** Both releases won
all three race cases. All three fighters earned kills on 8161cd5413c3.
The final Terran repeat recorded an owner-credited death after damage
to the Orbital. A first sighting at full supply can still leave no room
to produce a fighter. See `transition-1319/air.md` and
`relief-1403/gate/outcomes.log`.

**Dec 27, how many units reach the next fight together?** Start with
[Protoss rush 5240524](https://aiarena.net/matches/5240524/) and
[Zerg rush 5240038](https://aiarena.net/matches/5240038/) on 919a3ec3e8f7.
In PvP a scout occupied two Zealots after six were ready. The first
attack toward the rival main selected one. By loop 7200 we had lost
11 Zealots and three Stalkers. The opponent lost only three Probes
in the entire game. In ZvZ the 12 Lings killed three Drones. The second
Hatchery finished 143 seconds behind the opponent and six early samples
showed zero Larva. We sent Roaches in small groups and lost 24 for one
Roach and 19 Lings between loops 6000 and 9999. Both sides had 35 active
workers at loop 9600 but our army was worth 525 against 1775. See
`return-1238/fresh/pr.md` and `return-1238/fresh/zr.md`.

Compare the units that can fire together at arrival, support lost en route
and damage to enemy mining. Preserve the successful 12-Ling launch.
In two earlier losses the bot returned units to an old objective as soon
as their retreat completed. The command history ruled out overwriting an
active retreat at those moments. Across 64 pro games just 12 of 676
sampled ranged returns selected a single unit. Selection alone cannot
measure nearby support. Two regroup rules reduced isolated orders but
hurt some team trades. Leave both out. See `return-1238/trace/report.md`,
`return-1238/model/report.md` and `return-1238/pro/report.md`.

**Late game stress case.** In [Random vs SicToss](https://aiarena.net/matches/5239539/)
our Zerg killed all 154 Probes. From the first persistent zero-worker
sample at 25:14 to the 45-minute draw, we lost 1,182 Lings and 130
Roaches. They lost three Stalkers, one Colossus and five buildings.
Tracker army losses increased by 42,725 against 1,025. Our gas bank
never exceeded 79 in samples after 25 minutes. Only Ling speed completed.
Test saving resources for tech and changing the army before committing
another wave. Use only observed enemy forces and our own repeated losses
to drive the bot. Keep opponent income as a replay label. See
`return-1238/fresh/draw.txt` and `return-1238/draw.py`.

**Defensive Blink and spending at full supply.** Keep the change in
f93bbef02841 for ladder evaluation. The first 24 paired openings had
identical orders. In [the Blink drills](SITUATION-TRAINING.md#check-defensive-blink)
all 133 accepted casts followed damage. The candidate won two, drew one
and lost five against eight losses for control. The player who lost
5240524 never built a Council. Do not attribute its loss to Blink.
On Magannatha standard Protoss spent another 132 loops supply-blocked
before 200. Rush could finally start a Council at 200 because a worker
that could not fit stopped blocking research and construction. The
upgrade finished only 40 loops before the limit. See
`return-1238/tech/cap/report.md`.

1. **Build orders across all profiles.** The [Rust execution audit](RUST-PARITY.md)
   distinguishes the ladder policy from the locally exercised named
   openings. Keep the latter local while they trail on defense.

   **Dec 27, overnight deployment.** All eight Rust accounts are on
   `1059417a0d10`. The five remaining profiles joined T, TR and Z at
   08:20 CST. The [readback](https://github.com/sticklane/mothman-sc2-bot/actions/runs/52121949671)
   verified all eight Racket controls unchanged. Count matches from each
   upload in `roster-0818/window.md`. See `roster-0818/report.md`.
   In [5238597](https://aiarena.net/matches/5238597/)
   T lost 14 Marines between two waves of worker deaths. Reapers killed
   62 SCVs. In [12 follow-up drills](RUST-ENTRY.md#defend-against-a-second-reaper-raid)
   the attacked Command Center fell every time. Three deaths had no
   enemy kill credit. The release comparison still shows 14 completed
   bases lost before and 12 after. In [5239431](https://aiarena.net/matches/5239431/)
   Tempests killed 45 of 50 lost Drones. Both Lairs fell before the first
   Corruptor arrived. See `relief-0344/zerg/evidence.md`.

   **Dec 27, Terran base recovery.** Keep the overnight builds fixed.
   Against source 6d2bbddf, the follow-up lost two completed bases
   instead of ten in 12 paired raids. Five of the six targets in the
   returning Reaper cases were still airborne at cutoff. Four separate
   [recovery trials](RUST-ENTRY.md#check-whether-a-lifted-base-recovers)
   confirmed SCV births at all four rescued bases with scripted help.
   Total minerals fell in both sets. See `relief-0344/report.md`.
   In eight [opposite-base trials](RUST-ENTRY.md#test-whether-defenders-can-leave-the-other-base)
   the follow-up grounded six targets against zero. Five produced an
   SCV by cutoff. All four uncontested departures succeeded. Only two
   of four simultaneous raids did. Workers lost fell from 48 to 43,
   Marine losses rose from 115 to 120 and collection fell 60 minerals.
   In 12 other raids worker deaths rose from 81 to 91, with 44 deaths
   in a flank attack where the shadow reported no different commands.
   See `reclaim-0411/report.md`.

   **Dec 27, moving between threatened lines.** Keep the overnight
   packages fixed. Across six repeat raids against 031e7a5a the new
   [arrival check](RUST-ENTRY.md#test-whether-defenders-can-leave-the-other-base)
   counted 59 defender switches before arrival against 79. Mean replay
   APM fell from 459 to 386. Three halls had assigned workers at cutoff
   in each arm. Only the south recovery case changed commands on the
   same observations. Across six air raids the first five seconds of
   transfers between the attacked lines fell from 109 to 44 worker
   orders. These are per-worker counts. The smaller reserve still
   lost more miners. Across 27 raids including 12 shifted starts, SCV
   deaths fell from 553 to 497 but hall losses rose from seven to ten.
   In the 15 where the old policy chose different commands on candidate
   observations, SCV deaths went from 278 to 279. The other 12 account
   for the entire apparent gain. Require repeated survival and income
   gains before promotion. See `heading-0436/report.md`.

   [5239785](https://aiarena.net/matches/5239785/) lost 183 SCVs and
   12 halls without a lift. Player-view sampling at loop 17540 found
   13 Marines near one Roach attack and no army near the other.
   At 26596 the line about to lose 12 SCVs to Banelings had only
   seven loops before the first death. A second site lost 14 SCVs
   credited to Infestors. Test reserve positioning before contact and
   worker dispersion against a drop and a simultaneous ground attack.
   Treat the short warning separately from the longer caster warning.

   **Dec 27, guarding miners.** Keep the local intercept and reload
   movement in source. Leave the overnight ladder builds fixed. In 18
   [ground raids](RUST-ENTRY.md#can-guards-protect-miners-while-the-other-base-is-fighting)
   SCV deaths fell from 45 to 17 and Marine deaths from 138 to 109.
   The four reversed starts already saved every worker and lost four
   more Marines. Charged actions rose from 122 to 148 per minute.
   See `posts-0459/report.md`. Transfers from depleted lines still
   need a safe route and evidence of an open mining job.

   **Dec 27, incoming drops.** Keep the local intercept in source.
   In 30 paired [loaded drops](RUST-ENTRY.md#can-local-guards-stop-an-incoming-drop)
   across three approaches, SCV losses fell from 95 to 25, Marine
   losses rose from 15 to 33 and 60 of 60 sites stayed working.
   All worker gains came from Baneling drops. At the second site
   guards killed 15 Roaches versus three and lost 16 Marines versus
   two. Both empty inbound flights also drew guards. Neither tangential
   flight changed an order against the control on the same observations.
   See `lift-0532/report.md`. Preserve the current ladder trial.

   **Dec 27, early Reapers.** In [5239402](https://aiarena.net/matches/5239402/)
   two Marines were idle at first contact. Both were still out of
   range at the builder's death. Keep the builder escort, response to
   exposed miners and Depot crossing change in source. Leave the
   overnight accounts fixed. In 18 paired [opening raids](RUST-ENTRY.md#protect-the-builder-and-keep-the-main-accessible),
   completed naturals rose from 9 to 17. SCV losses fell from 27 to
   21, including one failed path in the control. Inside the main they
   rose from four to 12. In eight longer pairs the bot kept seven
   completed expansions versus zero, ending with 273 observed SCVs
   versus 195. SCV deaths rose from 21 to 39. Only one of six existing
   second-raid controls changed commands on the same observations.
   See `reaper-0603/report.md`.

   **Dec 27, workers inside the main.** Five SCVs died before either
   initial attacker took observed damage across three inside runs.
   Six losses involved the gas cycle. Check visible fire on the way
   into gas. Use the near edge of a mineral patch when judging a
   local escape for a miner under ranged fire. Preserve an evacuation
   to another base even if its route is temporarily blocked.
   In nine inside pairs, SCV deaths fell from 36 to 22 and Marines
   lost rose from six to eight. The six fresh pairs alone went from
   24 to 17 SCVs lost. The other main approach went from 14 to 15
   across nine pairs. In eight longer raids the candidate made no
   command changes against the control on the same observations.
   Keep the live trial fixed. See `miners-0627/report.md`.

   **Dec 27, repeated Refinery failures.** In one `reaper-away` run
   three SCVs died building on the same geyser under two Hellions.
   The game returned 15 invalid location errors. Resolve stationary
   geyser targets at dispatch, reuse the placement retry history
   and check visible weapons before assigning builders. In six paired
   [covered-gas drills](RUST-ENTRY.md#defend-against-a-second-reaper-raid),
   errors fell from 47 to zero and SCV losses from 30 to 18.
   Foundations started in six runs versus three. Eight more ordinary
   repeats per build all started a Refinery with one order each.
   See `miners-0627/ladder/gas.md` and `miners-0627/gate/gas-check.log`.

   **Dec 27, evacuation and lift.** In 5238696 thirteen of 16 SCVs
   reached a nearly mined out main. Compare jobs and simultaneous
   arrivals after checking route exposure. Ground weapons cannot
   defend a hall against aircraft. Send miners toward safety as the
   hall lifts, while their original base is still visible as a drop-off.
   In 47 paired Terran drills including repeats, SCV losses fell from
   242 to 174 and completed hall losses from 25 to zero. After scripted
   relief all nine original halls landed and produced three SCVs each.
   See [the drills](RUST-ENTRY.md#where-do-the-miners-go-when-a-command-center-lifts)
   and `exits-0654/report.md`. Keep in source for the next comparison.

   **Dec 27, mixed ground pursuit.** A miner can lose its return
   route before the attackers reach its patch. Check mobile ground
   fire at the hall against each escape direction. Filter the exits
   before comparing mining jobs. In two runs of ten approaches,
   SCV deaths fell from 524 to 318. Of the original miners, 235 died
   after reaching another hall versus 111 with the change. In six
   longer pairs total deaths fell from 120 to 42. See
   [the approach drills](RUST-ENTRY.md#can-miners-escape-a-moving-ground-force)
   and `turns-0721/report.md`. These results compare source builds.

   **Dec 27, worker replacements.** A new SCV fled through the main
   with Zerglings in pursuit. Defer worker purchases at an overrun
   line if a safer base exists. Keep other production available.
   In two short `turn-58` pairs SCV deaths fell from 59 to 34.
   Across 40 standard pairs deaths fell from 548 to 483. Mineral
   income stayed flat and six fewer original miners survived.
   All nine rush pairs had unchanged orders on the same observations.
   Keep in source. See [the drill](RUST-ENTRY.md#when-is-it-safe-to-replace-workers),
   `pocket-0742/report.md` and `pocket-0742/pro/worker-births.md`.

   **Dec 27, first army engagement.** In the [paired drills](RUST-ENTRY.md#can-the-group-finish-the-fight-it-started),
   adding five SCVs in front of nine Marines changed a one-Zealot loss
   to a wipe of three Zealots and a Stalker. Forcing a different target
   saved none of them. Against overlapping Cannons, repeated retreats
   reduced combat deaths from 64 to 50 across four longer games but
   charged actions rose from 257 to 491. Both cleared all 15 sites.
   Neither prototype shipped. Separate the decision to send reinforcements
   from local fire control. In 5239785 and 5239784 the Terran army
   deficit persisted for a minute with no tracked army losses. Trace
   earlier purchases there. See `commit-0805/roster-pilot/report.md`.

   **Dec 27, airborne cleanup and idle retries.** In 5239143 two
   Marines fired on a lifted Orbital. The last forward order followed
   it toward a cliff. When the planner could no longer find an approach
   to that objective, it skipped all other targets. The final sampled
   frame had 50 idle fighters. Filter inaccessible objectives before
   ranking and keep the sighting for later. Slow repeated accepted
   point attacks from stationary units without changing the APM limits
   or authorizing a Depot opening. The [cleanup drill](SITUATION-TRAINING.md#does-the-army-keep-clearing-a-map-after-a-building-lifts)
   separates clearing the ground from actually killing the Orbital.
   The latter remains open.

   **Dec 27, late hiring in 5239143.** Keep all live jobs for expansion
   decisions. Budget new hires against four mineral lines and up to
   eight productive gas sites. Keep room for whole combat orders. On the
   original player observations the old ledger admitted all 38 actual
   SCV orders between loops 9880 and 14900. The revised hiring rule
   declined 36, starting at 9952 with 76 SCVs committed. This holds
   the observed state fixed. It cannot predict how the game would end.

   Keep this change. Six seeded Terran pairs on two maps gained 650 to
   1150 in completed field value at ten minutes. First 200 was 19 to 25
   seconds later. Two Protoss games gained 100 each, with 80 and 92 extra
   loops capped at the end. Two more Protoss controls and one Zerg control
   had unchanged commands. A flat 88 budget missed most of the gains.
   Extra production tied to estimated flow and two earlier supply variants
   did not consistently improve the trade. See `jobs-1146/report.md` and
   [the paired check](SITUATION-TRAINING.md#how-much-supply-goes-to-workers).

   **Dec 27, repeated entry.** In 5239762 and 5238104, units got
   new attacks toward the same base while mobile defenders pursued
   the group. In the 5239750 win, two returning Zealots killed six
   Probes and a Zealot. Keeping a ranged lead forward reduced returns
   without an observed shot from 558 to 135 in eight trials per build
   but lost 11 more Roaches and cleared one game by the limit versus
   three. Left that rule out. Score [the local exchange](SITUATION-TRAINING.md#does-a-returning-group-get-a-shot)
   and check for live support before inferring waste from the orders.
   See `assemble-1102/report.md` for the replay and drill evidence.

   **Dec 27, reinforcements against air.** In 5239439 the first raid
   put ZR ahead in workers. Banshees then killed replacement Roaches
   crossing the map. Keep the [route change](RUST-ENTRY.md#when-air-units-block-a-ground-attack)
   for a slower ground unit with no shot, cover or air weapon. Its own
   accepted march must still be active. At loop 3316, a Roach took a
   clear side path and resumed the attack at 3384. In 15 pairs across
   five variations, 54 of 75 injected Roaches survived before and 62
   after. Arrivals rose from 24 to 31 and enemy building losses from
   38 to 43. Two more Zerglings died. Charges rose from 594 to 701.
   Three additional controls had unchanged requests. Repeats share a
   single map and the Banshees cannot cloak. See `reach-0946/report.md`.

   Reject the separate rule to avoid chasing a defender based on
   maximum speed. Marine target recipients fell from 46 to 11 across
   seven Tempest cases. Neither build killed a Tempest. Six of seven
   recipients at the first changed orders saw the flyer approaching.
   The win gained and the win lost came on different trials, including
   one with unchanged orders. Do not infer movement direction from
   a named target or a broad movement prediction.

   **Dec 27, overlapping anti-air fire.** In 5238095 XR saw the
   Stargate at 2:30. The Spore covered eight patches and never fired.
   Queens fought roughly 12 map units away. The closest professional
   example on Torches had a Queen and Spore covering the same Oracle.
   Only one professional training contact paired a Queen with a Void
   Ray. The order model cannot tell where to put the Spore.

   Cover reachable firing positions on visible approaches, keep mining
   lanes clear and prepare a second Queen on an air warning. In eight
   six-minute Torches raids, Drone losses fell from 116 to 28 and flyer
   kills rose from 9 to 15. In three five-minute raids with a scouted
   Stargate, both Queens survived and killed all six Void Rays. On Pylon,
   choosing the nearest SCV to the proposed pad lost a base. Keep that
   shortcut only for the Drone that morphs into the defense.

   The second line still collapsed under Mutalisks after the Spawning
   Pool died, even when a Spore started in time. Test whether mobile
   defenders can stay in supporting range while miners escape. Keep
   outranging enemies and attacks from behind the patches separate.
   See `arc-1021/report.md` and the `air_cover.py` drills in RUST-ENTRY.

   **Dec 27, defending against a worker rush.** In 5238463 two scouts
   preceded 13 Drones. Twelve picked the same Probe, then some used
   gather orders in combat. Fourteen Probes died without a return kill.
   In [two reconstructed attacks](RUST-ENTRY.md#can-workers-defend-the-line-against-a-concentrated-attack)
   12 Drones were ordered onto one Probe in a single observation. The
   live build lost three Probes against a group aiming near the Nexus
   and 15 when each Drone chose the closest worker. Keep both controls.
   The guest cannot yet replicate the alternating gather orders.

   Letting nearby mineral carriers defend immediately reduced Probe
   deaths from 83 to 58 over ten two-minute pairs. In five longer pairs,
   assigned workers at three minutes rose from 12 to 28. Across nine
   mass attacks on Magannatha, worker losses fell from 78 to 57 with
   Protoss flat. Against the two scouts alone on Torches, the change
   cost one Probe twice. Two additional shared-target control runs hit
   delayed Gateway errors with units on the site. Exclude those pairs.
   Check mineral income, return to work, and construction under pressure
   alongside kills. See `focus-0906/report.md`.

   **Dec 27, assembling the first wave.** In 5238528 three of nine
   Marines waited at a separate Barracks until after the first death.
   Changing aim alone saved none in a reconstruction. Gathering waiting
   ranged units beside the mineral line raised complete clears from
   3 to 10 in 14 [mixed attack pairs](RUST-ENTRY.md#can-the-first-wave-fight-together-at-home).
   Marine deaths fell from 184 to 149 and SCV deaths from 104 to 91.
   Both arms cleared a separate rerun of the one pair with delayed
   baseline errors. In nine single-type controls clears rose from 8
   to 9. The 24 opening pairs had identical first construction sites.
   One win in each direction became a six-minute timeout. Both versions
   won all three longer Terran rush tests. Check the cost of moving
   forward after staging, particularly against Zerg. See
   `focus-0906/report.md` for individual losses and model comparisons.

   **Early base defense.** In 5238454 and 5238515 the first enemy Drones
   appeared after the natural started. Eight defending Zerglings died
   before the first defending Drone in each loss. In 5238462 and 5238523
   earlier friendly Zerglings met the same opponents at home. They left
   without killing a Drone. The new defense keeps outmatched groups
   together after the natural disappears and lets returning miners join
   nearby melee support. In 12 paired three-minute drills, Drone deaths
   fell from 127 to 67 and complete clears rose from five to twelve.
   Both builds cancelled all 12 naturals. Check real rushes for resuming
   mining and rebuilding. The worker model had no eligible miners at
   first sight of the pull at the natural. Evaluate incoming groups
   before interpreting low individual risk as safety.

   **Blocked routes and income.** In 5239784 neither surviving
   base had a clear straight escape route for the remaining miners.
   The `side` and `turn-54` attacks still vary widely. Track the pursuers
   at the receiving line and test a short move to safety when all
   mineral routes are blocked. See `turns-0721/ladder/torches-local-exits.md`.
   The nine earlier relief pairs collected 36,290 minerals against 37,275
   despite saving the bases. Trace the first exposed turn, orders
   after the original hall disappears and time to the first deposit.
   Check a safe intermediate route against a second attacker before
   relaxing any clearance rule. See `exits-0654/vision/ladder-evacuation.md`.

   **Dec 27, defended entry.** Keep the group withdrawal in source.
   On three Tanuki repeats and one shifted start the new bot kept five
   Zealots against four for live PR. The full and light garrison controls
   and the open fight produced unchanged outcomes. All 24 opening pairs
   matched the preceding source. The XR late finish on Ley Lines remains
   a separate regression. See `entry-0322/report.md`.

   **Dec 27, mobile defense.** Test the full package against the live
   roster. Against the preceding source on Pylon, dispatching available
   defenders saved 22 SCVs and four completed bases across four starts.
   Estimated trade fell by 1200 and the surprise raid cost one extra
   base. In eight [mobile drills](RUST-ENTRY.md#compare-simultaneous-air-attacks)
   the change saved 12 SCVs and one base but cost 22 more Marines.
   All 12 saved workers came from simultaneous attacks. Check the first
   squad lost before the next attack and whether both sites retain
   cover. See `guard-0242/report.md`. These controls predate the package
   comparison and cannot establish a ladder gain.

   **Dec 27, Terran worker defense.** Keep the overnight T and TR
   packages in place. In [12 long raids](RUST-ENTRY.md#test-mineral-line-defense)
   the new defense lost 238 SCVs against 288 for the control, but lost 14
   Command Centers against 12 and collected 935 fewer minerals. In the
   simultaneous attack the candidate lost 46 SCVs, then nine in a repeat.
   Both times it lost two bases. The three Pylon air attacks cost 36 SCVs
   to Banshees against 50, yet both builds lost six completed bases.
   See `line-0216/report.md`. Before spending more on static defense, test
   whether the nearest mobile defenders can reach the threatened hall
   before lethal damage. Require repeatable gains in bases and mining.

   **Dec 27, Zerg air defense.** Keep Queen coverage and nearby response
   in source. Leave the live roster unchanged. Across [11 paired trials](RUST-ENTRY.md#test-zerg-air-defense)
   Drone losses fell from 101 to seven, with 92 of the difference in
   two severe raids. Queen losses rose from 16 to 28. Both arms lost
   three Hatcheries. Three wins took 39 to 60 seconds longer. See
   `vision-0113/report.md`.

   **Dec 27, scouted air and mobile response.** Keep the local Spore
   and funded Spire response in source. Keep Zerg off this release.
   Against the Queen version above, 23 [paired drills](RUST-ENTRY.md#test-zerg-air-defense)
   cut Drone losses from 168 to 86, Queens from 109 to 81 and completed
   bases from 13 to nine. Both ground controls kept the same orders.
   The two early warnings saved four bases. Four six-Tempest cases lost
   two extra bases, despite killing 18 Tempests instead of 11.
   In crossfire the first base fell at loop 9175 and the first Corruptor
   finished at 11932. In forward the first Corruptor finished at 9136
   before a base fell at 11154. Distinguish late production from failure
   to cover each base before testing any further investment. Require
   transfer beyond the Pylon start before release. See `air-0146/report.md`.

   **Dec 26, early reinforcements.** See `cover-2024/report.md` and
   [the paired pressure drill](WALL-DRILLS.md#exercise-a-wall-during-construction).
   Keep the current live and source policies. Restricting idle support
   to opponents already in weapon reach saved defenders in two ten-start
   runs. The rebuild lost 27 combat units against 29 and 23 in controls.
   Across seven groups with the same spawn, Pool receipt, Ling births
   and launch the candidate averaged 3.00 combat deaths against 2.64
   and took Probe losses. An inside rally alone also failed. Close both
   changes. Reuse all saved starts, including the opposite spawn.

   **Dec 26, false recall at the natural.** See `patrol-2050/report.md`.
   One scout at an unfinished Hatchery turned the entire scripted attack
   around. Two reinforcements were already nearby. Keep the construction
   warning and let the local interception run before recalling everyone.
   On Pylon the original wave turned back before arrival in 5/5 source
   controls and 0/7 final trials. Mean first arrival moved from 187 to
   132 seconds. Only one group matched every launch detail. There was
   no consistent gain in worker kills. Close the scout and emergency
   spending experiments. Both changed the fight or the economic cost
   of the defense. Neither demonstrated a better overall opening.

   Run `wall_pressure.py --rush-goal --vary-attacker` to check the live
   Zerg rush policy. Its twelve Lings did reach the defender against
   the scout. On Pylon the deployed wave lost 36 Lings across three
   starts, killed 20 Lings and no Drones. Short melee assists still lost
   all 36 and hurt worker kills on Ley Lines.

   **Dec 26, defended foundations.** See `entry-2126/report.md`.
   A forced move to the mineral line often stranded the wave among
   defenders. A separate attack command kept fighting the focus orders.
   Close both approaches. Keep melee units on their existing attack
   when melee defenders approach an unarmed town hall under construction
   and a direct volley cannot finish it. Keep focus against ranged units.
   The change is shared across races. Pylon went from 62 to 80 defending
   Lings killed and zero to two completed Hatcheries destroyed in ten
   starts per arm. All 120 attackers died in both arms. No consistent
   improvement on Ley Lines. Record the first direct target, actual
   damage and original wave deaths separately.

   **Dec 26, Zerg rush follow-up.** See `breach-2152/report.md` and
   [the reinforcement comparison](SITUATION-TRAINING.md#did-reinforcements-reach-the-enemy-main).
   On Persephone a wounded Ling left a building during reload at loop
   3540. Delay the discretionary chase until ready. Removing all such
   chases cost a win against Zerg. On Magannatha a Drone at 6660 delayed
   a Roach by 960 loops. Protect the next army slot as well as its cost
   once the economy can staff the first line and basic troops are missing.
   Protecting just minerals or one egg failed. The combined change won
   five of six ten-minute checks against three for the preceding source
   and five for deployed. In both recovered wins the two source versions
   killed the same number of workers with the first wave. Grade the
   second wave too. The expansion response on the other Terran start
   still cost army value against deployed.

   **Dec 26, passage through allied units.** See `passage-2217/report.md`
   and the [formation drill](WALL-DRILLS.md#check-which-ally-is-blocking-an-attack).
   Keep the short step by the reloading shooter directly ahead of a
   stalled attacker when firing on an unarmed building. In the Ley Lines
   Random rush PvT pair the three Stalkers had 77 upward cooldown changes
   against 53 in the control over the next 36 seconds. The win came
   185 seconds sooner than the parent and 50 seconds later than deployed.
   A second PvT start improved trade but reached the time limit. Only
   one of the 24 six-minute pairs changed. All placement, timing and
   door grades held. Leave the live rush profiles unchanged. Close
   the broader melee retargeting alternatives that cost the expansion
   control its win. The pro tracker samples cannot establish a stall
   this short. Use the tagged SC2 observations for motion.

   **Dec 26, expansion choices.** See `passage-2217/context.md`, the
   [opening choices view](WALL-DRILLS.md#review-replays) and
   `passage-2217/ledger.md`. All 142 recent external Zerg sides opened
   Pool first. None had a strict sequence and placement match. Of 65
   standard sides, 50 started Pool, Extractor, Hatchery. Compare each
   choice before requiring the whole sequence to agree.

   Keep Pool first. On the same six maps the deployed Zerg build won
   six by ten minutes. Hatchery first followed by Pool or by Extractor
   and Pool each won five. Both missed the Acropolis win despite more
   workers. The control killed 45 Probes by seven minutes and each
   alternative killed one. Early expansion improved defense in one
   matched 12 Pool group and hurt it in another. Close both versions.
   Allowing expansion during Pool construction with a reserve for one
   army order spent a larva on the replacement Drone. Adding the Queen
   cost restored eight early Lings but lost worker damage in ZvT.

   **Dec 26, blocked production sites.** See `priority-2250/report.md`.
   No Core was fourth in 31 standard PvT starts after Pylon, Gateway,
   Assimilator. Pros chose it in 172 of 257. Close the earlier gas and
   Core policy. It moved the first Stalker up but left fewer workers.
   Keep the shared spending fix. An unavailable site for a funded
   building lets the ledger consider training. In five forced PvT
   starts the Zealot order moved up 376 to 396 loops. This also delayed
   the Nexus in those experiments. All 24 ordinary paired starts
   preserved the observed orders and outcomes.

   The six-minute layout view compares coexisting sites even without
   contact. Keep door activity separate. A Depot first lowered beside
   a building in zero of 46 matched archived Terran sides versus a
   69.6% pro average. Only 12 were TvT. The local control and candidate
   lowered beside a building on all eight Terran starts, with no
   sampled enemy contact at those Depots. Use pressure drills to test
   closure and allied movement. In ZvT our 17 touching layouts in 21
   sides joined a Pool and Warren. All matched pro contacts involved
   an Extractor. Check the units using a route before moving a building.

   **Dec 26, Terran doors and repair.** Keep the placement and repair
   changes. In SC2 the Magannatha wall leaked with both Depots raised.
   The new plan held and let the tagged Ling through after release.
   Six staged Terran and Protoss plans passed both checks. The bounded
   search can still fall back to a level layout without proving a seal.
   An idle builder on a lowered Depot can return to work via a nearby
   mineral line. Waiting for enemy contact before moving it was worse.

   Early repair had the largest effect. Against one frozen Zerg rush
   on four maps and two seeds, 32 attempts per arm lost 38 versus
   three completed wall buildings, 54 versus 27 SCVs and four versus
   zero completed town halls. The same placement and worker changes
   were present in both arms. Across 13 matched starting states and
   launches, mean wall losses fell from 1.42 to 0.19 and minerals
   collected averaged 3495 versus 3504. See `priority-2250/report.md`.
   The final retry check was tested separately. Keep the distinction
   between accepted orders, observed raises and actual passage.

   **Keep clear Barracks exits unchanged.** In Torches
   `retest-mend/pressure/Torches/attempt-04` a Marine stood on the
   lowered Depot. Fifteen accepted raises had no effect. Redirecting
   every wall Barracks cost one rush win. Changing only blocked exits
   preserved all 24 opening results. Includes planned Depot sites.
   In 16 rush attempts per arm, first observations of Marines on
   planned sites fell from 21 of 48 to zero. Completed wall losses
   fell from three to zero and SCV losses from 33 to 15. One Torches
   collapse accounted for 24 control deaths. Compare the six matched
   groups before extrapolating. Magannatha lost one completed natural
   on an unmatched start. Against ranged units that can fire across
   the building, retain normal SCV approach clearance. Three scripted
   attacks cost five versus two workers. See `relief-2345/report.md`.

   **Expansion salvage.** In Magannatha a Command Center completed
   at 115 HP and died 26 loops later. Two recent health drops alone
   missed two of four losses. Use the same site estimate as the
   attacking side when completion would close the refund window.
   Count visible attackers already in range and give local defenders
   immediate fire. In ten Magannatha starts per version, completed
   losses fell from two to zero but every game still had one base at
   cutoff. Only two cancellations beat the existing damage trigger.
   Track repeat rebuilds, worker deaths and natural uptime together.

   **Dec 27, Tank coordination.** SC2 reports the new Tank type
   before the transition order clears. Wait for the order to clear
   before counting the gun as cover or giving it a new role. Keep a
   nearby gun deployed during a group move unless it is in danger.
   Keep the three forced Marine escort variants out. Pros also get
   kills without a nearby infantry screen.

   In six matched starts through common cutoffs up to ten minutes,
   overlapping pairs of pack orders fell from 98 to nine and sampled
   deployed cooldown rises increased from 302 to 325. Overlap ends at
   the tracker type change. A cooldown rise does not establish a hit.
   At ten minutes the control had four wins and the candidate three.
   By twelve and a half minutes both had five. Both won the remaining
   Ley Lines game at 17:05 and 12:34 respectively. See the order traces,
   ten column drills and longer games in `commitment-0024/report.md`.
   The first changed orders in both slower TvP wins led to the same
   initial deployment. On Acropolis the next advance put the Tank
   nearly four tiles farther forward. On Magannatha the infantry
   losses diverged first. In the two starts, 29 of 51 deployments
   reversed within ten seconds versus 218 of 1,055 in pro TvP over
   similar game clocks. Keep the extra deployment filters out. They
   cost too much against other responses. Check support at the next
   firing site, including the Ley Lines Tank lost just after loop 9264.

   **Dec 27, finishing attacks.** When no known building objective
   remains, approach a building SC2 currently reports to the player
   even when its center tile is dark. In 29 matched local comparisons
   across all eight profiles, this kept ten wins and finished one more
   before cutoff. A Terran rush win took seven seconds longer. A 30th
   pair on Ley Lines had different automatic targeting despite identical
   commands. See `advance-0042/report.md` for the exclusion, 14 advance
   drills and the missed Extractor. Check for the same stall in external
   replays before estimating its ladder impact.

   Use the [placement and wall tables](WALL-DRILLS.md#review-replays)
   by played race, matchup and profile. Only 20 of the 399 recent
   external sides fall inside the upload windows through the roster check.
   None of the 80 Terran rush sides does. The 640 completed early Depots
   show no lowers. In 16 local pairs, accepted Depot orders and tracker
   transitions agreed for both builds. The older binary never lowered.
   The newer one lowered 107 times and raised five times through shared
   cutoffs up to six minutes. See `breach-2152/peers/doors.md` for the
   matchup and version split. Check actual crossings under pressure
   before using toggle counts as evidence of successful defense.

   **Dec 26, first contact at the natural.** See `natural-1946/report.md`
   and the [12 Pool drill](WALL-DRILLS.md#exercise-a-wall-during-construction).
   Use the checked expansion site for standard PvZ. Keep main-ramp
   fallback when the approach has a bypass. The earlier 86% TvZ
   placement figure included nine multiple-Barracks sides and just
   two standard expansions. Keep standard Terran at the main.

   In ten matched-spawn pressure starts, Probe deaths fell from 18 to
   zero. The cost was 29 combat deaths versus 11. Three pairs matched
   every initial Ling birth and launch. The local build reached eight
   wins in eight longer PvZ starts, with two needing more than ten
   minutes. Keep the existing ladder package pending stronger evidence.

   The reinforcement study above followed the other melee defenders
   through the door and around the ends. Keep pressure and quiet
   comparisons separate. A broader
   rule that preserved unqueued local swings lost four Probes and a
   Nexus and did little to reduce total guard orders.

   **Dec 26, forward production and safe passage.** See
   `convert-1921/report.md` and the [wall cases](WALL-DRILLS.md).
   A guard releasing toward the nearest Nexus could face a building
   across the ramp and never leave. Following the planned passage
   recovered two wins over source in six standard Protoss starts.
   The four wins tie the live control, with worse estimated trades.
   Keep this fix in source. Leave the live standard package in place.
   Earlier second production, earlier tech and holding the last train
   slot all lost ground on at least one control. Do not combine them.

   **Dec 26, counterattacks and staffing.** See `wave-1844/report.md`
   and the [reinforcement drill](SITUATION-TRAINING.md#replay-a-rush-with-a-moving-defender).
   A ranged unit shooting an unarmed building can now step into range to
   cover an exposed neighbor. Healthy melee units keep their target.
   Losing the last basic fighter also stopped replacement workers even
   with a finished advanced army. Count either line and retain the
   emergency and opening reservations. The experiment giving credit for
   unfinished replacements lost ground on both sets of maps.

   At matched cutoffs in 48 starts, the new build won seven early games,
   up from four deployed. The remaining 41 ended at the limit. All four
   rush accounts improved their estimated trades. Standard Zerg gained
   17 workers across six starts and lost 3,175 in estimated trades.
   Check the later fights and the cost of defending an additional base.
   Keep the first production timing cohort separate from site comparisons
   when wall geometry or build order differs.

   **Dec 26, wall builders.** See `tempo-1822/report.md` and the
   [timing comparison](WALL-DRILLS.md#compare-quiet-openings). Releasing
   the SCV on confirmed completion advanced the Barracks foundation by
   46 to 88 loops at the same wall sites in all five matched Terran starts.
   The first ground defender was earlier in four and tied in one. Keep
   this correction in source. Discard choosing by wall distance alone
   and sending rush builders ahead of payment. No start avoided all caps.

   That earlier candidate stayed local. In 24 short pressure pairs it won
   five early games against four, but total estimated trades fell from
   21,725 to 17,850. The reinforcement experiment above reproduces
   the first Stalker exchange in Random Terran rush against Protoss
   on Magannatha. The original surviving Stalker now dies in the
   unmodified and late-arrival scenarios. The unmodified scenario still
   loses two more Marines over six minutes than the previous source.
   See `tempo-1822/access/rush-follow-through.md`.

   **Dec 26, placement and passage.** See [wall drills](WALL-DRILLS.md)
   and `foundation-1732/report.md`. Keep the Rust candidate local. Against
   the same pro targets on both maps and both profiles, army composition
   matches by seven minutes fell from 22 to 21 of 58. No quiet start
   avoided every supply block. All 36 quiet starts have placement grades.
   Moving a Pylon restored north door access. Making room while reloading
   took exits from two to four and net target damage from 378 to 705 in
   that layout. The original Pylon still blocks the approach. The next
   question is whether the build plan can preserve access without delaying
   production. Start with the first missed cycle in standard Terran.

   **Dec 26, army composition after the opening.** See
   `forecast-1645/report.md` and the [training instructions](SITUATION-TRAINING.md#teach-a-named-opening-what-to-produce-next).
   Retain the learned follow-up in the named drills only. Across both maps,
   22 of 58 unique five-minute pro positions matched by seven minutes in
   both profiles, up from seven. All 15 additional positions were Protoss.
   Just one target per map matched by the pro time. Supply stalls grew
   on Ley Lines. Check expansion staffing and production commitments
   together, using the first delayed receipt and the full budget through
   the next supply delivery. Terran still needs compatible production
   buildings and add-ons before the handoff. Avoid optimizing late coverage
   by extending the drill. Extra Orbitals in the generic policy reduced
   trade value in all four standard nine-minute starts and were discarded.

   **Dec 26, player vision and production.** The [opponent forecast](OPPONENT-FORECAST.md)
   uses one player's view for all five horizons. Keep predictions in
   replay review. Check unseen opponents before using a point estimate
   for spending. See `swarm-1535/estimator/selected-review` and `swarm-1535/late`.
   In 217 validation samples with five or more enemy workers at our bases,
   adding worker locations cut mineral rate error from 891 to 292 per minute
   but raised worker error from 7.4 to 13.5. Keep the count model for workers.
   In the 54 Rust fights with a full minute of follow-up, none added a
   new advanced type. Compare first replacement orders with available
   tech and capacity before changing the retreat or re-engagement policy.

   **Dec 26, named openings.** See `swarm-1535/report.md`. Require a
   completed producer before releasing its holds. An independent Orbital
   can use the Command Center while the Reaper waits for gas. Keep PvT's
   Adept after the alternative missed the Reaper defense. The two retained
   Protoss recipes and the shared scheduler reached 20 of 116 five-minute
   cores eventually, only two by the pro time. All 18 maxed, none avoided
   every cap, and no complete roster arrived on time. Keep these local.

   **Dec 26, 15:29 CST.** The eight Rust profiles now run 3de029169388.
   Upload 52011129883 and readback 52011292348 verified all 16 archive
   hashes. See `funds-1446/report.md`. The two standard TvZ starts placed
   an SCV order at loop 1684 while protecting the natural, gas and first
   Marine. The first Marine order was unchanged. The Orbital started about
   24 seconds earlier. Idle Barracks slot-seconds fell from 55.7 to 28.4
   and time with a funded idle slot fell from 15.1 to 7.3. All four
   affected active starts gained supply, but both TvP trades worsened.

   **Next reproducer.** Replay `funds-1446/capacity/release/X-T-v-Z.json`
   against its fixed start. At loop 5100 the bot spent 150 of 220 on
   another Barracks at 44/46 with one Depot on the way. The next Depot
   was late. The 54/54 stall occupied loops 5580 to 5880. Compare projected
   arrival including travel against the first paid worker and army starts
   that need the room. Preserve the expansion, first defense and Orbital.
   A blanket earlier second Depot delayed the Orbital and raised later
   waits. Standard Protoss also needs a check on its first Immortal and
   worker starts. Its lower cap time came with slower maxout.

   Across the 54 starts that tested the published binary, raw cap time
   fell from 1,058.6 to 1,014.5 seconds and funded waits from 472.1 to
   381.1. Only six runs had zero raw cap, down from seven. One Zerg rush
   run spent four loops at 162/162. Keep both measures. Waiting to hire
   the second Drone erased the first cap but delayed it by about 14
   seconds. All 641 decoded pro Zerg sides also sampled 14/14.

   Named Terran openings now protect the authored add-on and use both
   Reactor lanes. Named ZvP and ZvZ reinforce while the Warren builds.
   At five minutes 2/116 comparisons reached the simultaneous army,
   workers, production and bases by the pro clock. Both reference one
   ZvP side. Neither had its Spore Crawler. No full roster passed.
   The offline expansion review separates unsupported scores. The Zerg
   rush in 5236766 had eleven opposing economic losses and zero comparable
   training games at 2:30. See `funds-1446/context/report.md`.

   The subsequent local change forecasts parallel orders when no scripted
   provider remains. The 18 named runs reached 200. Their total funded
   wait fell from 235.4 to 121.3 seconds versus the original control.
   All still capped. Named Terran reached 200 about 30 seconds later,
   even with four Hellions and a Starport in both TvZ starts. Compare
   its air and infantry delivery alongside the add-on receipts. See
   `funds-1446/bookroom/pace/report.md`.

   The first Terran rush loss after upload, 5237603, was a Drone attack.
   Use `funds-1446/fresh/5237603.SC2Replay`. The second Barracks foundation
   appeared at 985, the first SCV died at 1095, and all fifteen were dead
   at 1547. Verify worker response and first contact before attributing
   that loss to the economic scheduler.

   **Dec 26 expansion staffing.** The pro-trained forecast flagged worker
   delivery gaps in both wins and losses. At loop 1612 in quiet PvZ the
   main Nexus had 380 minerals, four free supply and no current job.
   The first safe hiring opportunity came later, after the natural was
   under construction and the first defender was out. Forecast jobs at
   worker completion, protect a defender due in that interval and retain
   the staffed Command Center for an Orbital. Rank competing paid Chrono
   targets by remaining training work. Keep the named books local.

   In six new paired pressure starts the first changed receipts were
   Probes at loops 2688 to 2816 and SCVs at 3440 to 3464. At six minutes
   Protoss gained 8 to 10 workers and Terran 0 to 8. Two Protoss trades
   worsened. All twelve games reached the time limit. Check first-wave
   losses alongside worker gaps and ready queues. See
   `slots-1343/final/novel` and `slots-1343/pressure2.md`.

   **Pressure transfer.** The worker trial improved the economy but
   traded worse in seven of seven PvT pairs against early Barracks
   production. Before vision, a faster ranged unit ran ahead of the
   melee units sharing its attack route. Reacting at first sight failed.
   On a clear approach let the leader meet its screen once its lead
   exceeds weapon reach including both radii. In eight further PvT
   starts across eight maps, workers rose in all eight. Estimated trades
   improved in both fast expansion starts and three of six early bio
   starts. Keep the latter separate. The original TvT Reaper death in
   transit still reproduced with the same first route and birth time.
   See `slots-1343/pressure-p-variants.md`, `slots-1343/pressure-t.md`
   and `slots-1343/hull/held`. Check a defended push against the new
   economy before treating a timing improvement as a ladder gain.

   **Queen recovery.** In 5236813 an Overlord chase ended at loop
   3772. The Queen had 39 energy and an empty queue at distance 12.084
   from her only Hatchery. Her footprint overlapped the resource line,
   although her center lay outside it. Account for the footprint when
   reassigning a free Queen to the nearest quiet hall. At seven sampled
   points the new Inject proposal recovered the same missed opportunity.
   The two versions agreed on all twelve samples from 5236930. These
   are proposal checks on captured vision. See `slots-1343/queen.md`
   and `slots-1343/queen/results.txt`.

   **Dec 26 ladder check.** At loop 3200, 14 of 15 archived Rust TvZ
   starts and all four Random Terran rolls against Zerg were at 23/23.
   All six ordinary local Terran controls now show 23/31. Match the
   package before changing supply again. The Random rush crash
   preceded play against Terran. Its 13 losses against Zerg ended
   under game rules. See `flow-1121/ladder/report.md`.

   **First pressure.** The [defended rush drill](SITUATION-TRAINING.md#can-melee-reach-the-defenders)
   reproduced early Zerg losses on a defended approach. Reject
   unconditional melee withdrawal. Requiring a losing exchange and
   insufficient time to close kept all four Protoss wins. Across four
   Zerg trials, deaths in 30 seconds fell from 47 to six. By 5:20 the
   same runs lost 56 Lings versus 60, and one Roach versus ten.
   The first return order sent Lings without Roaches in all four.
   Requiring Roach support changed all four returns, but lost 57
   Lings and two Roaches and killed one fewer Spine and Queen. Reject
   that follow-up. For the release build, all 24 paired openings
   matched. Check the [second attack](SITUATION-TRAINING.md#can-melee-reach-the-defenders)
   and `return-1223/report.md` before attributing changes in a short
   combat drill to the bot. Both packages issued the same orders on
   the losing Spine recording.

   In eight six-minute games on Acropolis, every Rust entry had fewer
   workers at two minutes than its paired Racket entry. Standard Rust got
   its first army unit earlier in all four games. Gas started later, with
   order gaps of 44 to 48 seconds before contact. Six controlled starts
   found 222 to 255 observations with a funded gas reservation available
   while the first production site was pending. See
   [opening checks](SITUATION-TRAINING.md#diagnose-an-opening) and
   `spend-1331/quiet/racket.md`.

   Separate a goal's prerequisites from its resource conflicts. Mark
   milestones ordered, under construction, ready or failed. When the next
   goal must wait, protect its producer, cost and earliest feasible start.
   Let a disjoint worker or building use only the surplus. Show the reason
   for each wait, including a deliberate save. Preserve the first defender
   and account for shared Larva, consumed Drones and Orbital morphs.

   [Unchallenged max-out drills](SITUATION-TRAINING.md#test-unchallenged-macro-to-200-supply)
   reached 200/200 in all 72 baseline cases on two maps, including 36 rush
   launches and each pinned Random race. All 24 standard Terran and Protoss
   starts sat at their worker goal with a free slot and 400 minerals for
   20 to 22 seconds. Preparing workers during the first production build
   keeps gas on its original schedule. Moving gas earlier instead replaced
   the third Marine in all four affected Terran openings and delayed that
   defender by 316 loops. Reject the earlier gas timing.

   **Dec 25 supply results.** Starting supply ahead of parallel purchases,
   protecting scarce Larva and avoiding occupied retry sites reduced time
   at cap in 68 of 72 matched drills. Mean capped time fell from 3:29 to
   2:48, but mean time to 200 improved by only 8.8 seconds. A provider
   was pending for all but eight game loops of the remaining capped time.
   Early Terran rush blocks persisted during the rush. The gains came
   after handoff. On the same 34 early replay samples, standard Protoss
   reached about 10% capped versus 5.1% in the contested pro reference.

   **Dec 25 supply follow-up.** At 120 to 179 supply, pro Zerg had at
   least three Overlords underway at 35 of 68 capped observations, or
   20 under strict command matching. The previous standard Rust build
   had zero of 134. A burst of four Roaches consumed the entire next
   delivery in the traced opening. Count shared slots once, including
   workers, and score time with spare supply but no Larva separately.
   Keep the shared producer forecast. All 36 Acropolis cases reached
   200. Average capped time fell by 7.7 seconds but first 200 came
   4.2 seconds later. Only 12 pairs shared a starting position, including
   none of the six standard Zerg cases. Repeating those six gave four
   same-position pairs within the repeat. They averaged 7.6 seconds
   less capped and 17.2 seconds earlier to 200. In six additional active
   Zerg pairs only two changed. Both delivered the third Overlord sooner
   and traded better. See `delivery-2027/report.md`.

   **Zero supply blocks through 200.** The default drill now fails on
   any observed time at cap below 200, including the first provider.
   Rust bc193452470f protects expansion funds and keeps rush orders
   intact when the provider can finish between waves. On Acropolis all
   36 maxed. Compared with 34727e8fbfa8, 32 spent less time at cap and
   24 maxed sooner. Mean capped time fell from 154.7 to 104.2 seconds.
   All 18 rush phases stayed clear. **No full game passed.** In the 22
   same-start pairs the means fell by 51.9 seconds at cap and 8.8 to max.
   Zerg rush took 5.6 seconds longer to max across its six cases.

   An earlier Terran rush timed out on one base. In a separate 9-minute
   probe the first builder had no route to 15 legal expansion centers
   in 37 funded decisions. The planner now tries an alternate worker
   and can lower nearby Depots without ground pressure. Inspect
   `expansion_action` and `expansion_search` on the decision tick.
   All six full repeats maxed. None required the fallback, so in-game
   recovery remains unverified.

   A provider was underway throughout every remaining block. Check the
   order before dispatch and the first payable order before completion.
   Start at 60 to 79 supply, the largest remaining range. Separate travel
   from construction and the next Larva. Preserve worker and expansion
   timing. The 50.8-second version lost 73 workers across 16 active pairs.
   The 58.6-second version violated the opening gas reservation. Reject
   both. See `zeros-2109/report.md` and `zeros-2109/profiles.md`.

   **Demand during supply construction.** Rust df0d4f64c28b includes
   extra worker starts when wanted, a funded support queue, and gas
   substitutions on shared Larva after staffing. The expansion reserve
   stays intact. In 36 Acropolis cases against bc193452470f, all reached
   200, none passed zero, and mean capped seconds fell from 104.2 to
   86.8. Time with a gross funded worker or basic army slot fell from
   72.6 to 56.7 seconds. Time to 200 barely changed. All 18 rush phases
   stayed clear. Terran rush after the wave remains uncertain. In six
   repeats it spent 19.9 more seconds capped but maxed 10.2 seconds
   earlier. Only three repeats matched the starting base.

   **Spending at 40 to 59 supply.** In 12 standard T and P drills,
   builder travel alone could not explain the 46 and 54 blocks. Holding
   other purchases and mining fixed, deferring one Zealot or two Marines
   freed enough money for both providers. The live tests invalidated the
   assumption that those other purchases stay fixed. Keep the common Rust
   escrow calculation. Reject the nine purchase reorderings. See
   `priority-2217/report.md` and `orders-2156/window/budget.md`.

   Saving for expansion by the first support site's completion cut cap
   time by 12.1 seconds but delayed 40 workers by 13.7 seconds and 200
   by 8.9 seconds. Replacing a round of discretionary units cut cap time
   by 23.6 seconds but worsened estimated net trade in seven of eight
   active pairs. Starts varied in the unchallenged drills. Use
   `maxout_compare.py` to check the same starting positions separately.
   Track actual worker counts and accepted expansion and army orders.

   **Opening supply and builder travel.** Keep the first provider on
   the build order. Give the production forecast control after capacity
   rises. In 12 [paired openings](SITUATION-TRAINING.md#reproduce-the-first-changed-opening-order),
   sending a builder ahead gave 48 loops back without moving the first
   three worker orders or the supply purchase. The fourth Probe started
   on time. Terran still waited 40 loops with a funded SCV slot.
   The 36 full runs all maxed, none passed zero. Mean capped time was
   88.2 seconds versus 93.8 for the escrow build and 86.8 and 90.5 in
   two repeats of its predecessor. Keep the strict gate. See
   `paired-2253/pace.md` and `paired-2253/report.md`.

   **Release decision for 59d1edfb9825.** Promote the staffed Orbital,
   MULE and parallel production changes. Keep the first provider in
   the opening and leave later spending on the shared ledger. All 36
   matched professional Terran sides started an Orbital at 19 SCVs,
   before their natural. Ours uses a later idle window while the
   natural finishes. In the four original active starts the morph
   was the first changed order against 7c00e39c45c6. The first seven
   SCV births, natural and first Marine held in the income trial.

   Against df0d4f64c28b, the 24 six-minute pairs gained nine supply
   and lost one visible worker in total. One PvP enemy changed its
   construction order. Across seven eight-minute Terran comparisons
   the new build gained 44 supply and 48 SCVs including gas workers.
   Estimated trades improved in six. The longer checks share starts
   with the shorter ones. See `cadence-2347/report.md`.

   All 36 unchallenged cases reached 200 and none passed zero. Mean
   capped time was 6.24 seconds at the starting cap and 77.22 later.
   Total time per game rose 0.4 seconds on the 21 matching starts.
   Protoss trained the fourth Probe on time despite reaching 15/15.
   Keep counting those loops. All 18 standard openers ordered supply
   on the first observation with 100 minerals after the planned workers.
   Reject saving a full worker cycle for an earlier Depot. That moved
   the block from 46 to 54 and delayed 200 by 13.9 seconds. Trace the
   last discretionary purchase before the supply deadline and check
   producer availability at that deadline, including Larva. See
   `cadence-2347/early.md` and `cadence-2347/peer.md`.

   **Earlier decision for 7c00e39c45c6.** Held that build off the ladder.
   In the rebuilt matrix, 36/36 reached 200 and 0/36 passed zero.
   Mean capped time was 6.22 seconds before the first capacity increase
   and 84.68 seconds later. A free producer with gross funds was present
   for 1.80 and 57.38 seconds respectively. The matrix and comparison
   now report both periods. Their totals match across 180 archived games.

   In 24 six-minute pairs, eight changed and the candidate finished
   down 17 supply and nine visible workers in aggregate. Two Terran
   starts explain eight of the missing visible workers. Neither lost
   a worker. Check the third Command Center alongside SCV starts and
   later Depot deliveries. Saving one Marine at 395 minerals failed to
   advance the third. An earlier hold improved expansion timing in one
   case but hurt fighting in others. Reject both holds. See
   `paired-2253/fights/TT-XP-workers.md` and `paired-2253/report.md`.

   Reject the provider-first purchase at 13 for standard T and P.
   It held the second worker. Forecasting the third base from queued
   workers also improved some capped times but changed reinforcements
   and fights. Reserving against every pending provider held units
   even where no earlier supply had been bought. Limiting the reserve
   to an accepted advance eliminated six unintended changes in eight
   pairs. Both remaining pairs lost more value. Removing the hold
   delayed the third base beyond contact in all three seeded T checks.
   See `paired-2253/workers/report.md` and `paired-2253/fights/T2-X2.md`.

   Reject borrowing against future income. It helped quiet drills but
   cost 49 supply and 38 workers in total over twelve nine-minute pairs.
   In two Terran replays a third outstanding Depot advanced its delivery
   by only 37 or 89 loops. Immediate combat receipts held or improved.
   The fights went worse without showing a direct cause. See
   `delivery-2027/trials.md` and `delivery-2027/depots.md`.

   **Zerg bursts in e7f30280218d.** Keep the first Overlord in the
   build order. Give the forecast one slot per expected Larva, including
   the cost of morphing the Overlord. Count a visible Inject only when
   its timer fits. Preserve the first defenders while the natural is
   building. A completed second army option can exhaust that one base.

   The earlier ZR-v-T Roach at 8572 hatched at 9005. Swapping it for
   the later Overlord could have prevented the 84/84 block at a cost
   of 348 loops to that Roach. The first trial mostly traded supply
   blocks for empty Hatcheries. Recovering stranded Queens, protecting
   expansion funding and keeping a provider ahead improved throughput.
   In a seeded Torches test the handoff changed a Roach to an Overlord
   at 4836 and saved 316 capped loops through 8600. Both sides ordered
   27 Drones. The new build had two less supply at that cutoff.

   On Acropolis, 36/36 reached 200 and 5/36 passed zero. Across the
   12 Zerg cases later blocks fell from 70.74 to 0.33 seconds on average.
   The six same-start pairs had zero later blocks and maxed 17.8 seconds
   sooner on average. In 12 additional cases on Torches, all six rush
   games passed zero. Standard still hit 14/14 on both maps. Keep that
   visible. See `supply-0019/report.md` and the
   [drill instructions](SITUATION-TRAINING.md#test-unchallenged-macro-to-200-supply).

   **Zerg staffing decision.** In ten pairs still playing at eight minutes
   the bot gained 101 supply and lost 69 workers. An early Overlord took the
   only Larva from the first Roach in Z1 and Z2. Speed then waited for live
   ranged cover. Giving that Roach priority lost two wins at the nine minute
   cutoff. Staging Drones before a later Hatchery finished gained 13 workers
   across nine eight minute pairs but cost 5575 in estimated trades across
   twelve games. Reject both changes. The 113 pro snapshots show players
   spending similar Larva budgets on different reinforcements. See
   `staff-0100/spend/report.md`, `defense.md` and `pro/report.md`.

   **Parallel production in d87115dde35d.** Keep the exact first provider.
   On a growing economy, compare the next production round plus one Depot
   or Pylon with available and incoming room. Only advance the order with
   the next workers and defender funded. Protect the expansion when the
   queued workforce reaches its staffing gate. See `staff-0100/report.md`.
   All 36 unchallenged drills maxed, six passed strict zero. In the 24
   Terran and Protoss cases, mean later blocking fell from 81.86 to
   65.36 seconds. In 12 active pairs the eight minute totals rose by
   12 supply and two workers. Six separate active prefixes had flat or
   worse capped time. A shorter unchallenged wait alone cannot establish
   better ladder play.

   **Post-wave supply.** Keep the scripted opening. On one base after
   launch, prepay supply when independent queues can start twice before
   delivery. Waiting for a worker and provider together let Marine orders
   consume every mineral return. Applying the change to slower queues
   cost a Protoss win. In six Terran pairs the first post-launch Depot
   finished 481 to 650 loops sooner. We kept all 16 SCV starts through
   1,300 loops after launch and started 55 Marines instead of 61.
   Reinforcements fired later in all six pairs. Estimated trades improved
   in five. Review the exception and the first four losses in
   `wave-0127/reinforce/new.md`. See `wave-0127/pro/first.md` for pro
   opening supply, including time at cap during uninterrupted production.
   All 36 final drills reached 200, six passed strict zero. The first
   Terran rush block moved from 39 to 79 or 87. Average rush blocking
   fell from 81.37 to 63.27 seconds, time to 200 from 791 to 775 seconds.
   Across all profiles later blocking averaged 44.13 seconds, up from
   43.57. Standard Terran never qualified and two contested standard
   checks kept the same orders through loop 11000. See
   `wave-0127/verify/quiet.md` and `wave-0127/eligible.txt`.

   **Decision.** Keep the first supply books. All 18 rush starts were
   uncapped through first delivery. Moving the standard Depot or Pylon
   purchase earlier delayed worker two. In `queue-0147/audit/all` all 36
   reached 200, six passed strict zero. The Rust ledger priced 156 later
   provider deadlines. 90 had cash at dispatch, 40 covered all subsequent
   purchases and holds, and delaying one optional site covered 32 more.
   The windows overlap. See `queue-0147/report.md` for the evidence.

   Keep the current live spending policy. In the five changed Terran
   comparisons the paired provider and site rule started two more SCVs
   and three more Marines in the next 30 seconds. All three games on
   LeyLines reached 180 sooner and 200 later. A broader rule delayed an
   Immortal by 1560 loops. The pro construction model cannot resolve
   simultaneous orders inside its 30-second interval.

   **Dec 26 spending.** Keep the scripted first provider. Before a later
   base is staffed, reserve workers and the defender now, then the part
   of the base a worker cycle of mining cannot cover. Use spare cash
   only after worker slots fill and while no new base is building.
   In 18 paired computer drills to 200, five Terran pairs changed at
   35/46. Mean capped time across all 18 fell from 94.12 to 82.67 seconds.
   The five kept the next worker and Marine on time but delayed the
   next base by 5.61 seconds on average. Two reached 200 later. The six
   fresh Torches pairs averaged 0.86 seconds slower to 200. All 12
   fixed-clock pressure runs kept the same commands. See
   `lead-0219/report.md`. Do not extend this credit into construction
   or while halls are idle. Broad savings displaced defenders under
   pressure. Counting extra worker cycles alone also delayed the base.

   **Dec 26 overlapping supply.** Keep the first supply book. Use the
   existing worker and defender escrow to overlap a delivery on a busy
   mineral line with more than one worker round still needed. Before
   the first support facility completes, a routine army purchase can
   yield its budget to a full provider if workers are already training.
   A funded expansion keeps priority. Broad facility holds delayed the
   third base or displaced troops under pressure. A blanket post-rush
   worker forecast also increased Terran blocking. See
   `tempo-0300/report.md` and `maxout_causes.py`.

   In 18 paired drills against the computer, five Terran and three
   Protoss games changed before contact. Every changed pair spent less
   time capped. Across all 18, mean later capped time fell from 70.59 to
   62.06 seconds. Four reached 200 earlier, four later. All 12 pressure
   pairs kept their previous commands. At six minutes the five Terrans
   averaged 2.6 fewer committed workers and 2.8 more army units. The
   three Protoss averaged two fewer army units. At Robo completion a
   second Pylon delayed Immortals by 188 to 216 loops. Of 16 nearby
   pro examples, nine produced an Observer first and seven a Warp Prism.
   The construction model cannot choose between those units. Compare
   the next fight and economy before assuming a faster Immortal is best.

   **Dec 26 Terran spending follow-up.** Keep the deployed policy.
   Eight variants ran on the same five seeded starts. The queue forecast
   changed four pairs before any observed state difference or contact.
   Mean later capped time fell by 33.84 seconds, but the third base order
   slipped by 43.75 seconds. At six minutes the bot had 4.25 fewer
   committed workers. All four reached 200 later, by 15.49 seconds on
   average. Reserving a full Marine round ahead of the second Depot
   shifted much of the block from 46 to 54. Pausing routine purchases
   near the expansion price left one run at 198 when the drill ended.
   See `fund-0333/report.md` and the full-game `outcomes` from
   `maxout_prefix.py --through-contact`. Check when the next worker,
   defender and expansion can all be paid before advancing a delivery.
   Keep the first supply book and the zero-block target. Use idle games
   for coverage. All 36 multiplayer pairs in the last comparison had
   different recorded lobby seeds, even when their starts matched.

   **Dec 26 income check.** The first provider still follows the build
   order. In six standard Zerg openings, the Overlord started at the
   first observed 100 minerals. The second Drone filled 14/14 before
   delivery. In the pro sample 74 of 76 Zerg sides touched the cap in
   the first 40 seconds. Keep counting this interval and check Drone,
   natural and first defender timing alongside it.

   In 36 unchallenged runs with the live policy, 75 of 150 priced
   deadlines had cash for earlier supply. Only 41 could pay every
   intervening order and hold. A flat income forecast approved two more
   that ran short. Check the orders an earlier delivery enables. In
   the LeyLines TvP replay, both sides mined 1,675 minerals between
   loops 4576 and 6100. Four additional Marine orders spent 200 of
   those minerals before the third Command Center could start.
   See `income-0351/report.md` and the income windows in
   [the max-out drill](SITUATION-TRAINING.md#test-unchallenged-macro-to-200-supply).

   Once the next expansion has enough workers, allow a buffer if the
   worker and army lines are busy and projected mining covers the full
   base within one worker cycle. Keep the existing worker and defender
   holds and the priority of an approved base. In 18 seeded contested
   comparisons, seven changed orders before any observed state change.
   Six reached 200 earlier. Across those seven, later capped time fell
   12.35 seconds on average and first 200 came 2.60 seconds earlier.
   The other eleven kept the same orders. In twelve pressure pairs
   the candidate gained 15 supply in total at six minutes and 16 at
   eight. Estimated army trades fell by 675 in total. Watch the
   reinforcement timing in the two losing Terran exchanges.

   **Dec 26 rush supply and the third base.** Leave the first provider
   in the opening. After the wave, a staffed main can fund supply while
   the natural builds if the natural would deliver too late. On several
   bases with busy worker queues, protect the next base when it is within
   one worker cycle of income. Otherwise fast army queues can save for
   supply. A safe, staffed economy now saves for expansion across races.
   The ledger still requires observed cash. Threats release the reserve.

   In `bills-0433/cycle` prepaying alone delayed the 40th worker by
   10.1 seconds across 18 seeded rush pairs. Replay births and deaths
   showed no worker losses before 40. Saving for the next base as well
   cut the mean delay to 0.7 seconds. Across the full 24 contested pairs
   in `bills-0433/staffed`, 19 changed commands, 13 reached 200 sooner,
   six later and five tied. Later capped time fell from 56.0 to 34.6
   seconds and capped time with a funded idle producer from 35.2 to
   20.3. First 200 came 9.9 seconds earlier, including 6.8 seconds less
   at 199. The average gain at 180 was only 0.3 seconds. These are
   post-contact outcomes. The matching check covers the first decision.

   All nine rush Protoss pairs cleared 63, with a cost of 8.6 seconds
   to 60. In PR-v-T-2309 an enemy appeared at loop 10576 and the
   expansion reserve released. The third Nexus finished 26 seconds late.
   Check that threat against player vision before changing the safety
   rule. All nine rush Terran pairs spent less time capped, though five
   still touched 110. Standard T-v-T-789 added 23.6 capped seconds.
   Its first changed expansion decision preceded the first changed
   command by 52 loops. Use `first_policy_difference` to distinguish the
   planner output from the observed counters in `maxout_prefix.py`.

   **Dec 26 post-wave supply.** All 36 starts in `bills-0433/grow`
   bought the first provider at the intended supply. Keep that script.
   In every rush Protoss run the Pylon for 94 was missing at its
   estimated dispatch deadline. Both Probe queues were busy in five of
   six. A routine army purchase can fund a provider when worker lines
   are busy for more than one round, no support line needs the budget
   and expansion is waiting. Use the same safe foundation for both
   staffing and supply. After a wave, only pretrain workers that take
   less supply than a reinforcement, at most one round. Doing this for
   equal-sized units added 5.1 seconds capped in nine Terran pairs.

   In `halls-0506/room`, nine paired rush Protoss starts changed first
   at 87 or 89 supply. Mean later capped time fell from 36.8 to 28.9 seconds.
   Time capped with a funded idle producer fell from 20.6 to 14.2.
   Five spent less time capped, four more. Supply 100 came 6.8 seconds
   later but 180 came 8.8 seconds earlier and 200 came 3.2 seconds
   earlier. Six reached 200 sooner, three later. The other 15 paired
   starts kept their orders. Check `halls-0506/report.md` before
   extending this to support production. A broader change cost a
   defender under pressure. The pro construction model cannot resolve
   order timing within a 30-second bin. Use accepted orders and replay
   foundations. In standard Protoss at 54 another Pylon was already
   on its way in all six cases. Check when it delivers and when each
   worker and army queue can spend again.

   **Dec 26 busy worker lines.** Keep the scripted first provider.
   In the six quiet standard Terran openings at 46, the bank could
   pay the Depot at dispatch. Paying it early left the third base
   85 to 100 minerals short. Each proposed delay to that base would
   also move a recorded SCV start. Use `maxout_expansion.py` to check
   both bills and the orders that require the finished base. Match
   the expansion number separately from its site.

   Later, a busy hall can start two workers during construction.
   **Wait for an expansion order or foundation before adding this
   second round to the supply buffer.** Keep the existing escrow for
   workers, a defender and the base. Count the second start only
   when the paid order releases in time, there is a staffing gap,
   basic production can also repeat, a worker cycle of income covers
   the base and no open support line has its gas.

   The earlier trial in `joint-0546/ready` also advanced supply before
   expansion. Across 33 matched Terran starts, 20 advanced a Depot. At that
   delivery, all 14 blocks shrank and seven disappeared. Mean time
   capped there fell from 2.74 to 0.87 seconds across the 20. Worker
   starts in the next 480 loops were identical in every pair.

   **Watch later limits.** Of those 20, seven reached 200 sooner and
   twelve later. One tied. Mean time to 200 changed by only 0.1 seconds.
   In the six changed starts from nine further runs, total later cap
   time increased 2.74 seconds on average. At eight minutes those six
   gained 2.17 supply on average. Check the next delivery and worker
   losses under contact before advancing another purchase. See
   `joint-0546/ready/effects.txt` and the `next_provider` field of the
   paired [expansion review](SITUATION-TRAINING.md#test-unchallenged-macro-to-200-supply).

   In the 24 six-minute checks for that trial, three standard Terran
   trades fell by a combined 675 estimated resources. Two runs lost
   a Refinery order. Projecting a second worker round against the
   same mining income failed to keep every order. Even requiring
   enough cash to cover both the base and the Depot moved a purchase
   just ahead of the Refinery in the Protoss matchup. Waiting for the
   observed expansion restored all four affected command streams,
   including Random as Terran. See `joint-0546/paid/six.log`.

   In `joint-0546/paid`, only two of 33 seeded Terran comparisons
   changed. At Torches against Terran the wait at 117 fell from 76 to
   40 loops. At Pylon against Zerg the Depot started 416 loops sooner
   with the next three Marines, two SCVs and Tank still on time.
   Those runs reached 200 four and 248 loops earlier respectively.
   At eight minutes the replays showed one and two fewer completed
   SCVs, with no worker deaths. Compare births as well as orders.
   The additional nine starts had no command changes.

   **Dec 26 overlapping deliveries.** Use the book through the first
   provider. In `pylon-0640/full` the later forecast kept the next
   worker funded while overlapping supply during sustained staffing.
   Keep the first support purchase protected even while its building
   is finishing. In the rejected `timed` Torches drill the Robo
   completed at 5278 and the paid Pylon at 5345. Advancing another
   Pylon to 5204 moved the first Immortal from 5348 to 6628.
   The final policy kept all three hard defense command streams.
   When existing production can fill the remaining supply to 200,
   the planner can fund the last providers without setting aside
   a whole extra base. An active expansion decision still wins.

   On 27 matched Protoss computer starts, 19 spent less time capped
   after the opening and 21 reached 200 sooner. All 13 blocks at the
   first changed delivery shrank. Nine further Terran pairs kept
   their orders. On the nine held-out Protoss starts, six reached 200
   sooner, three later. Supply averaged 0.9 lower at six minutes and
   2.9 higher at eight. The paired runs allow contact. Keep them
   separate from the unchallenged matrix.

   **Dec 26 supply before new production.** Keep the first purchase
   scripted. A round of busy production can consume a whole delivery.
   Before adding a site, reserve the next worker and defender and keep
   ready support orders ahead of the extra provider. In `exit-0706/winner`
   the 27 matched Protoss computer starts spent 7.93 seconds less at cap
   after the opening and 8.71 seconds less with a funded idle line.
   All 27 kept the first Immortal timing. The earlier `due` trial moved
   the first Immortal from loop 5348 to 6640 under pressure. Reject it.

   **Check the last unit.** Mean time to 199 or higher improved 0.47
   seconds, but time to 200 increased 2.87 seconds. Of the extra 3.34
   seconds at 199, 3.33 had a funded worker slot and no staffing need.
   In the [fixed window drill](SITUATION-TRAINING.md#reproduce-the-first-changed-opening-order)
   the fifth Nexus in `winner/P-v-P-9719` completed at 14141. Four
   existing Probes delivered minerals locally in the next 30 seconds.
   The Probe ordered at 14140 cannot explain the first return.
   Advancing transfers added five probable drop-offs there but lost
   ten minerals overall by 12 minutes. Across 15 Protoss pairs the
   transfer averaged 53 more minerals. Both changed Zerg starts lost
   minerals. Choosing the closest eligible miner first did not recover
   those losses. Reject both transfer rules. Keep staffing tied to jobs.

   **Dec 26 opening handoff.** In `staff-0743/audit/all`, all 36
   quiet starts ordered at the book threshold, entered the forecast
   on the first capacity increase and reached 200. Six passed zero.
   Thirty ordered on the first funded slot. All six Zerg rush starts
   paid for the Pool and replacement Drone first. Match income to
   commitments before releasing any hold. Removing the worker reserve
   on a full line authorized a second Depot ahead of the next Command
   Center. Allowing only one early Depot cleared both affected 62
   blocks but delayed 200 in both. Reserving a defender against the
   next producer release alone cost 8.85 seconds to max across nine
   Protoss pairs. Reject all three variants. See `staff-0743/report.md`.

   **Dec 26 supply and raid response.** Of 103 later deadlines in
   those 36 runs, 56 had the provider price on hand. Only 24 could
   still pay each recorded bill and hold through the original order.
   Over the first worker cycle, observed income covered 25 and flat
   projected income covered 23. Reject earlier spending based on that
   projection alone. At Torches T-v-P 3917, two newly enabled Marines
   helped push the fourth Command Center past first contact. The same
   Stalker then destroyed the third in both runs. Five or more idle
   Marines were nearby. Respond to ground weapons in range of a damaged
   hall before assigning guards, including when the workers evacuated.
   Use the same local strength check as posted guards. Without it, a
   mixed assault killed all 18 initial responders in the stronger
   Protoss control. See `stream-0807/report.md`.

   **Dec 26 supply after a loss.** Keep the first capacity increase
   as match history. A cancelled foundation can still need a retry.
   Losing a completed provider must not restart the opening script.
   The Rust tests cover both paths. The Lean model checks that the
   first handoff time survives every subsequent capacity observation.

   In the 36 unchallenged starts from `stream-0807`, 116 of 120 later
   blocks had a unique priced provider. Holding recorded purchases
   fixed, 31 could take the same walk after an earlier order, 30
   needed less travel as well and 55 were late even at zero travel.
   Choosing a faster builder moved all 12 first foundations earlier
   but added 4.93 seconds to mean time to 200. Keep the existing
   builder choice and escrow. See `bills-0836/report.md`.

   Use `expansion_window` to check the first changed order against
   the next base. In the Magannatha Protoss mirror at seed 3481,
   a Pylon took the 100 minerals needed for the fifth Nexus. Extra
   unit orders then delayed that base 464 loops. This run reached
   199 sooner and 200 later. Test protecting a feasible expansion
   across successive observations, including the new purchases it
   competes with. Compare first returns and army strength as well
   as cap time.

   **Dec 26 repeated builder routes.** In `bills-0836/winner/all/X-T-v-Z`,
   six delayed Depot errors were CouldntReachTarget at the same point.
   The capacity of 195 lasted 1,960 loops until a Command Center finished.
   Distinguish reachability from placement rejection. On Acropolis seeds
   9941 and 9949, changing sites after a single failure delayed 200 in
   both games. Only lower a site's rank when another builder fails a
   timely retry for the same ability at the same point. Keep the site
   legal and leave the expansion filter alone. Check both dispatch
   histories before inferring a point from a delayed error. See
   `bills-0836/path/report.md` and the Rust placement regression.

   **Dec 26 worker deadline.** Keep the first provider scripted.
   After gas, a single busy hall gives the next worker a deadline.
   Only credit mining through that release against the worker hold.
   Keep the full provider cost in cash. A blanket expansion hold
   across supply delivery cost 14.65 seconds to 200 on average in
   16 changed Protoss starts. Requiring zero free supply before the
   hold still cost 21.01 seconds in 14 changed starts. Reject both.

   In `hold-0922/winner`, 16 of 18 seeded Protoss rush comparisons
   changed. Mean time capped in those 16 fell from 28.65 to 17.58
   seconds. The next Probe started 6.45 seconds earlier. At the earlier
   sighting six had one fewer army unit. Ten seconds later counts were
   equal in all 18 pairs. Two of six difficulty-7 pairs changed.
   Both remained wins. First 199 came 3.49 seconds sooner in the 16,
   first 200 came 0.29 seconds later. Check the final one-supply gap
   and the first real fight. Use the [paired drill](SITUATION-TRAINING.md#reproduce-the-first-changed-opening-order)
   for both. No matched professional example of this rush in 901
   Protoss sides. The construction model gives no unit queue timings.

   **Protect reinforcements during contact.** The six-minute release
   run caught two lost rush wins against Terran and Protoss. Both
   became unfinished games at the cutoff. All four changed pairs
   faced visible opposition at the decision and ordered a Pylon in
   place of a Zealot. Total estimated trades fell 3,600 resources.
   Keep the full worker hold while enemies are visible. This protects
   reinforcement priority during a forward attack even when the
   mineral line is safe. The extra income allowance applies only
   outside contact. Urgent supply keeps its priority.

   **Production exits.** A paid train order can stay at 100% inside
   a surrounded producer. The [paired exit drill](SITUATION-TRAINING.md#check-for-a-unit-stuck-inside-its-producer)
   isolates the last open Pylon site. In `winner/T-v-P-3481` lowering
   adjacent Depots at 11128 allowed the stuck Tank to appear at 11148.
   Eight Tanks were born versus six. Check onward movement separately.
   The first recovered Tank was still near the Factory at 12020 in
   the earlier `door` trial.

   **Earlier evidence.** At 93 supply in `queue-0147/audit/all/T-v-T.json`,
   an SCV needed 129 loops to reach the site. The last estimated dispatch
   was 7092, before the previous Depot completed. Saving the entire
   trip would still leave a 280-loop shortfall. Use the new receipts
   before trying to reproduce that timing. Track whether the SCV can
   reach the site and whether the next base, worker and support orders
   move. Compare 180 to 200 separately. In `maxout_compare.py`, check the
   purchase command first row. Opposite spawns and earlier state changes
   can move the full matrix means even with the same spending logic.
   `maxout_prefix.py --reuse-baseline` now normalizes the verified
   coordinates before comparing a saved control to a live run.
   See `lead-0219/transit/summary.md` and `lead-0219/pro/report.md`.
   Also check T-v-T at loop 8684 in
   `staff-0100/protect/T-v-T-789`. The earlier Depot preserved the next
   SCV and Marine receipts but the pair added 120 capped loops by 11000.
   At 156 supply the next Depot was ordered 64 loops later and took
   another 54 loops to reach the site. Check when a second builder can
   leave, how far it travels and which producers are about to finish.
   See `staff-0100/protect/deadlines.txt`.

   In four standard Protoss starts the second Pylon already supplied
   power. The Core spent the last 150 minerals. Check the second fighter
   against the tech delay under direct pressure before changing supply
   again for that symptom. See `overlap-1922/release/zealots.md` and
   [cohort checks](SITUATION-TRAINING.md#check-which-defenders-an-opening-actually-produces).

   **Dec 25 decision.** Reject early gas plus three future jobs even
   when limited to a direct gas consumer and a progressing foundation.
   The trial made the first Reaper earlier but often replaced an earlier
   Marine. In three matched early raids, Terran finished at 30, 39 and 33
   supply versus 43, 42 and 38. All 18 initial recovery tests passed on
   that build. Funding alone missed the deadline for defense. Preserve
   the intended unit, producer and ready time at the first commitment.
   Start with 5229465. Both arms ordered the expansion at 89.6 seconds.
   The trial lost its builder at 165.7. The last Reaper died at 224.9
   and a replacement SCV received its order at 225.0. The base finished
   67.1 seconds late. See `open-1404/report.md` and the
   [recovery checks](SITUATION-TRAINING.md#test-build-order-recovery).

   **Defense decision.** Reject the damage response at unfinished bases.
   Against two Reapers at loop 2608 the trial finished five expansions
   by 3:45 versus three across eight Terran starts. At 5:40 it had more
   workers on all four extended pairs. Estimated net trades improved in
   both Magannatha games and fell by 1675 and 650 on Incorporeal.
   In the delayed Incorporeal raid the trial sent two groups of four.
   The control sent nine together. Check actual arrivals at the enemy approach
   and home defense assignments with the
   [four paired drills](SITUATION-TRAINING.md#check-recovery-through-the-next-attack).
   Use the current release as control. See `cover-1435/report.md`.

   **Follow-through decision.** The first Reapers reached the enemy
   without the Marines and died in all six controls. Grouping and pacing
   changed the arrival order but failed to protect the stronger follow-up.
   Reject the rally, timing and blind pullback variants. In one case
   the movement predictor agreed more often as the trade deteriorated.
   See `waves-1504/trace/live-launch.md` and `waves-1504/pro/motion-report.md`.

   **Chaos decision.** All eight profiles restored production in 42 of 42
   single losses and 18 of 18 repeated losses, including every Random
   draw. With a rush launch required, 14 of 18 repeated cases passed.
   Three Terran draws had eight or nine of ten Marines before timeout.
   The Protoss rush on Torches had all six Zealots at loop 4520. A
   Zergling was nearby. Check defense and unit availability before
   treating that timeout as a production error.
   At 4:40 the second hit left 16 behind on supply versus one loss.
   Across nine rush starts, enemy worker kills fell from 78 to two.
   The second hit removed 23 sites in those nine starts. This measures
   a production shutdown, with a different cost for each opening.
   See [repeated losses](SITUATION-TRAINING.md#repeat-a-disruption-and-check-the-next-attack)
   and `waves-1504/report.md`.

   On Ley Lines the third replacement Drone hatched 28 loops after the
   funded expansion decision. The bot spent on gas, a Queen and Lings.
   Gas raised staffing demand. Counting the pending Drone moved the
   natural from loop 3748 to 1808. By 6:40 supply rose from 65 to 90 but
   enemy worker kills fell from 29 to zero. Reusing the looser gate for
   saving also deferred Zealots in a Random rush. Reject that change and
   the tested purchase during a supply wait. Preserve live staffing.

   **Rush decision.** Reject switching back to economic play solely
   because the production deadline looks unreachable. After two late
   Protoss shutdowns this gained 16 and 20 supply by 6:40 but reduced
   enemy worker kills from 27 to nine and 23 to zero. In the earlier
   Torches timeout one of the six Zealots was handling a Ling at home.
   Count available attackers separately from completions. In 606 pro
   replays no qualifying side lost an opening production site to the
   enemy by 1:30. The repeated shutdown tests recovery under stress.
   See `window-1534/report.md`.

   **Resolved for patrols.** In game 5232955 the first loss was near a
   defended entrance. In the [drills](RUST-ENTRY.md) the retreat worked,
   then an attack between two mineral lines took the survivors back
   through the same fight. Rust 13d27d2c48de checks the connecting route.
   In four defended pairs, 16 of 24 Zealots survived versus five on the
   previous build. Worker kills fell from 16 to 13 in total. In the last
   pair the first changed order preceded the first casualty. Both builds
   cleared the open control with all six Zealots alive. The first fix
   prevented useful Zerg patrols on two maps. The final version preserved
   every order in 24 matched openings. See `reentry-1622/report.md`.

   **Decided for isolated defenses.** In 5234140 a Queen, Lings and
   a relocated Spine killed all 12 attackers. In eight scripted trials
   the raw Spine display flag preceded confirmation of its center tile.
   Rust 6000b1e3516a checks a lone ground weapon after a melee casualty
   and preserves queued inputs. Two small Pylon trials saved seven of
   twelve versus four on the control. All four Spines survived. The
   Magannatha counterexample ruled out leaving every close fight.
   In the original 12-Ling Pylon drill five were ordered out at loop
   428. Four survived versus zero. Both sides left the Spine alive.
   On Torches the first changed opening order redirected five Lings
   instead of four. The additional unit had a return Move behind an
   acquired target, despite the last accepted attack being unqueued.
   See the [entry evidence](RUST-ENTRY.md#test-whether-to-finish-a-defense)
   and `contact-1658/pro/exact.md`. This rule covers a loss while hitting
   a building. It does not choose the approach before the first casualty.

2. **Repeated movement at blocked exits.** Reserved production now runs
   independently of the APM limits. Denied purchase frames fell from 676
   to zero in four repeated wave drills. Worker survival and army trades
   varied. A trapped tank accounted for 154 repeats in a minute. Reject
   the tested retry delays and blanket depot changes after mixed transfer.
   On Incorporeal 5229465 against the early natural raid, a Marine
   stalled near (117, 27) between two Barracks, a Factory and raised
   Depots. Delaying retries alone cut repeats from 165 to 15, retained
   the stall and lost five supply. No departure delay was recorded in
   the delayed raid on that same start. Compare producer placement and exit clearance.
   Check whether the route is passable and the
   unit makes progress, then compare an alternate path with keeping the
   order. Check worker losses, unit trades and time to first shot together.
   See `spend-1331/report.md` and [drills](SITUATION-TRAINING.md#compare-orders-under-the-release-limits).
3. **Worker response to a lone scout.** Closed on the second map.
   Retain the damage-triggered pair. See `commitments-1027/report.md`
   and `slide-1734/report.md`. Expansion builders are a separate case.
4. **Threats covered by other units.** Resolve whether enough weapons can
   reach the dangerous target before the screen kills the attackers.
   The isolated gun improved, the two-gun trial lost up to 50 Marines vs
   40, and early Baneling interception failed with additional attackers.
   Keep the isolated, overlapping, ordinary and retreating controls. Require
   target removal and improved team survival across starts before replacing
   the live target rule. See `approach-0933`, `intercept-0719` and
   `retarget-0633`. Close the old Blink and interception variants as
   unsuitable for general deployment.
5. **Production after expansion.** Determine whether the old missing
   second gas pattern still occurs with current code and actual gas demand.
   Replay 5229465 and 5228800 against the current opening with a quiet
   control and early pressure. Check the first unfulfilled purchase,
   available producer, builder route, placement response and spending.
   Close if the original failure is gone. The broad supply overlap trial
   is rejected. Site rejection memory and recovery from Contaminate
   already shipped. See `sequence-2001`, `flow-1755`, `ratio-2010`
   and `receipts-0531`.

   In `maxout-1903/baseline`, every sampled cap below 200 already had a
   pending provider. At the same tracker times from 2:01 to 5:57, standard
   Terran was capped in 29.4% of samples versus 6.9% for pro Terran. Both
   completed a median of six Depots by the end. The pro games were contested.
   Reject the trial adding one purchase of headroom to projected demand.
   Two of six reruns finished faster, three slower and one tied. Orders
   diverged before treatment. Check the builder's travel and the first
   changed order at a shared state before increasing the margin again.
   See `maxout-1903/model/pro-supply.md` and `maxout-1903/margin`.

## Decisions already made

* Keep a full expansion guard until a ranged ground unit without air
  coverage passes its post. At a quiet post, let idle anti-air defenders
  join the same outbound route while retaining a defense group. Keep
  the stricter target visibility check for explicit fire. In Acropolis
  seed 6795 the lead Tank fired at 8276 and lived through 8392. The
  previous version died at 8249 without a sampled cooldown increase.
  In the [column drills](SITUATION-TRAINING.md#can-support-arrive-before-the-first-casualty)
  estimated trades improved in seven pairs, tied in one and fell in two
  Banshee timings. Sending guards from the start of the march put them
  ahead of the Tanks. Releasing the entire surplus also regressed against
  air support. Keep both variants out. See `gunnery-1830/report.md`.

* When a lone lead would move closer to a defender and support is late,
  try to meet an available ally first. In `rally-1805` third-base seed
  7233542 the group fired together. Roach losses from 6916 through
  8499 fell from 11 to five. The other three openings kept their
  orders. Three [short drills](SITUATION-TRAINING.md#can-support-arrive-before-the-first-casualty)
  improved the trade but lost the whole group. Against Lings alone
  the pause cost one Drone kill. A clear exit for the lead worked.
  Requiring a straight line all the way to the ally lost the benefit.
  This leaves the earlier TvT launch decision unchanged.
* Use the Rust town hall refusal rule from `2050f8872306`. The first
  changed order in each persistent block selected a different site.
  The other ten pairs kept their orders. All four third-base wins took
  longer. One extended natural block went from a defeat to the time
  limit. Worker path errors alone leave the site available. See
  `hatch-1735` and the [drill commands](SITUATION-TRAINING.md#blocked-third-base).
* Keep human-like release limits. Cameras and reserved production are free. Current upload
  windows showed 260 orders in a minute in seven of 37 Rust player-games.
  Low APM alone does not establish a blocked command. See `line-1303/apm/sc2.md`.
* Leave the Rust formation comparator disabled. Both revisions lost
  net damage at 48 loops across the paired starts. The separate learned
  pullback improved 7 of 10 new Roach layouts at 120 loops, but across
  all 12 cases it killed six fewer Zerglings and saved no Roaches.
  Reject a general pullback. See `line-1303/report.md`.
* Use the tempo blend as the next offline benchmark. It gained 126 correct
  labels on reused development data but lost 39 correct target switches.
  A switch preference recovered recall at a cost in false positives.
  Keep both out of the live dispatcher. Train on a new outcome objective
  only after a matched play test can score the competing actions.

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

## Development changes checked Dec 25

| Area | Working today | Remaining test |
|---|---|---|
| Openings | Accepted order, producer and observed birth of the first defender in 68 disrupted starts | Compare readiness at the threatened site with enemy arrival. |
| Continuous drills | Three scheduled Rust openings per profile, eight entry drills across three races and an offline command limit test | Check whether delayed orders change the outcome of simultaneous raids. |
| Resilience | Recovery, production gaps, income, unit types, health, cost and combat on matched starts | Check which changes in composition matter in the next fight. |
| Proofs | AnTT checked conditional first combat progress and all 16 cases each of withdrawal, placement and army recall | Link model transitions to the Rust traces and test completion under renewed disruption. |
| Learning | Pro prediction, offline outcomes and player-observed defense history by destination | Compare candidate routes on unseen formations, including a choice to wait. |
| Promotion | Archive checks in both seats and a required matched opening report covering each Rust profile | Review the first changed order and its consequences. Coverage alone cannot decide promotion. |

## How to judge an iteration

* Identify both executables and their profiles before counting practice.
  The [Rust scheduler](SITUATION-TRAINING.md#compare-rust-releases) tested
  24 paired openings with identical commands for the two Dec 25 releases.
  Replay APM averaged 142 in both. Charged events per minute fell from
  38.0 to 26.8. These starts show an accounting change. They do not
  establish a gameplay improvement. Keep the earlier Racket activity
  and Rust practice counts separate. A missing Rust plan now stops new
  launches. Leave the retired Racket release timer disabled.
* Reproduce one problem and test a plausible counterexample before broad
  evaluation. Keep the original failing clip, observations and receipt.
  Vary the situation on a fresh start. Retire a change if it improves a
  proxy while consistently hurting defense, economy or the team.
* Use AnTT for order, spending and acknowledgement invariants. A funding
  proof assumes the income arrives. Replay evidence must establish that
  the builder, placement and completion actually meet the goal.
* Keep learning offline until an action changes the right units and
  improves later team outcomes on fresh formations. Use matched pro
  play and the trained predictor to choose experiments. Keep movement,
  abilities, splash and camera control under the same outcome checks.
* A package smoke test establishes that a bot runs. Pair fixed opponents
  and starts before promoting behavior. Count completed external matches
  per uploaded version and profile. The old Racket challenger decision
  cannot qualify the Rust roster. Keep the 1700 goal per account.

## Operational checks

* All 16 accounts were active after release f7390d302880. Use
  `arena_queue.py` to separate unstarted games from failures. By 21:00 UTC on Dec 25, standard
  Zerg had three starts since upload and two unstarted matches.
  Standard Terran and Random still had no new pairings. Random rush game 5232220 ended
  at loop four under the previous release. Four local starts passed but
  did not reproduce the same Random draw. Capture the next failure log.
* Keep the eight Racket entries frozen for comparison. Compare exact
  releases and opponent strength. Reset rating windows on verified uploads,
  retain exposure counts per matchup, and distinguish self-play, forfeits,
  external games and incomplete draws. The target is 1700 in every Rust
  profile. No measured release-wide gain yet.

## Separate access issue

The hosted film room still needs confirmation of the Google sign-in origin
and permission to let unauthenticated requests reach the sign-in page.
Keep IAM private until approval. The local gallery, feedback subscriber,
and local review worker can run independently. See [Film room](FILM-ROOM.md).
