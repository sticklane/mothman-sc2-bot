#lang racket/base

;; =============================================================================
;; tools/fullstack-pro-histogram-sim.rkt
;;
;; Fast Full-Stack Closed-Loop 7-Axis Pro-Histogram Simulator CLI Tool.
;;
;; Runs `tools/closed-loop-canary-sim.rkt` (`canary-world` + `step-canary-world!`
;; on 3-tier main/natural/plain cliff+ramp terrain through full
;; `L1 -> L2 OWM -> L3 goal-cortex + Twin-IQL -> L4 Macro/Ledger ->
;; L5 squad-registry + squad-micro + pro-spellcaster-micro -> Fairplay`) across
;; a 20-episode multi-matchup and tactical stress matrix:
;;   - All 9 standard matchups (ZvT, ZvP, ZvZ, TvZ, TvP, TvT, PvT, PvZ, PvP)
;;   - 11 targeted stress trajectories (5-base hyper-macro worker scaling, deep
;;     outgunned Recall, 14-Tank siege standoff, 0-HT TvP Colossus + multi-prong,
;;     late ZvP caster duel, PvT multi-prong raids + spells, Zerg gas-pinched
;;     escrow mineral lock, 5-base TvZ late multi-prong, PvT Prism backswing juggle
;;     + spotter waterfall Blink, ZvT Dropperlord/Nydus cliff elevator + Magic-Box + Burrow).
;;
;; Tracks and reports all 7 coupled Pro-Histogram axes:
;;   - Axis A: Engage / Standoff / Retreat / Recall decisions
;;   - Axis B: Staging, Wave Muster & Reinforcement Link-Up
;;   - Axis C: Multi-Prong Rotation (cg2/cg3 duty, raid latency, <10m worker kills, hijack %)
;;   - Axis D: Spellcasting & Died-With->=75e Starvation (casts/10m, died>=75e %, dead spells)
;;   - Axis E: Macro / Goal-Cortex / Escrow Starvation (worker ceiling, >=600M stall, RR gas %, diversity)
;;   - Axis F: Human Fair-Play Coupling (FP1..FP8 pass rate, APM, SPM, camera dwell, batch size >=4.0)
;;   - Axis G: Pro Movement & Micro Patterns (transport juggle, cliff elevator, waterfall Blink,
;;             pre-split vs splash, melee surround wrap arc, Muta Magic-Box, Burrow/Nydus,
;;             1-tile wall-door hold plug uptime, unit mode toggles)
;;
;; CLI Usage:
;;   racket -y tools/fullstack-pro-histogram-sim.rkt \
;;     [--episodes all|ep1,ep2,...] [--workers N] [--json out.json] [--summary]
;; =============================================================================

(require json
         racket/cmdline
         racket/file
         racket/flonum
         racket/format
         racket/future
         racket/list
         racket/match
         racket/math
         racket/path
         racket/port
         racket/runtime-path
         racket/set
         racket/string
         racket/system
         "closed-loop-canary-sim.rkt"
         "../lib/sc2-game-constants.rkt"
         "../lib/sc2-tech-graph.rkt"
         (only-in "../lib/bot-runtime.rkt"
                  rt-macro-engine-state
                  rt-tactics-engine-state
                  live-bot-runtime-posture)
         "../lib/macro/macro-types.rkt"
         (only-in "../lib/neural/goal-cortex.rkt"
                  goal-directive?
                  goal-directive-flow-simplex
                  goal-directive-iql-value
                  goal-directive-iql-q-min
                  goal-directive-iql-tactical-advantages)
         (only-in "../lib/tactics/tactics-engine.rkt"
                  tactics-engine-state?
                  tactics-engine-state-registry)
         (only-in "../lib/tactics/squad-registry.rkt"
                  squad-registry-squads
                  squad-registry-tags-for
                  squad-registry-tether-map
                  squad-registry-dispatch-counts
                  squad-record-state
                  squad-record-anchor-x
                  squad-record-anchor-y
                  squad-record-objective-x
                  squad-record-objective-y)
         "../lib/fairplay/fairplay-types.rkt"
         "audit-human-fairplay.rkt")

(define-runtime-path SELF-MODULE-PATH "fullstack-pro-histogram-sim.rkt")

(define (r1 x) (/ (round (* 10.0 (exact->inexact x))) 10.0))
(define (r2 x) (/ (round (* 100.0 (exact->inexact x))) 100.0))

(define (dist2 x1 y1 x2 y2)
  (define dx (- (exact->inexact x1) (exact->inexact x2)))
  (define dy (- (exact->inexact y1) (exact->inexact y2)))
  (sqrt (+ (* dx dx) (* dy dy))))

(define (pct-sorted sv p)
  (define n (vector-length sv))
  (cond
    [(= n 0) 0.0]
    [(= n 1) (exact->inexact (vector-ref sv 0))]
    [else
     (define idx (* (/ p 100.0) (sub1 n)))
     (define lo (inexact->exact (floor idx)))
     (define hi (inexact->exact (ceiling idx)))
     (if (= lo hi)
         (exact->inexact (vector-ref sv lo))
         (+ (* (- 1.0 (- idx lo)) (vector-ref sv lo))
            (* (- idx lo) (vector-ref sv hi))))]))

(define (hist-summary nums [digits 2])
  (define rnd (if (= digits 1) r1 r2))
  (if (null? nums)
      (hasheq 'n 0 'min 0 'p10 0 'p25 0 'p50 0 'p75 0 'p90 0 'max 0 'mean 0)
      (let* ([sv (list->vector (sort (map exact->inexact nums) <))]
             [n (vector-length sv)])
        (hasheq 'n n
                'min (rnd (vector-ref sv 0))
                'p10 (rnd (pct-sorted sv 10))
                'p25 (rnd (pct-sorted sv 25))
                'p50 (rnd (pct-sorted sv 50))
                'p75 (rnd (pct-sorted sv 75))
                'p90 (rnd (pct-sorted sv 90))
                'max (rnd (vector-ref sv (sub1 n)))
                'mean (rnd (/ (apply + nums) (exact->inexact n)))))))

;; -----------------------------------------------------------------------------
;; Canonical Unit Values, Caster Classes & Wire Spell Ability Table
;; -----------------------------------------------------------------------------

(define NON-COMBAT-UNIT-SYMS
  (list->seteq '(scv probe drone larva egg overlord overseer overseer-cocoon
                 overlord-transport observer observer-siege-mode mule
                 baneling-cocoon ravager-cocoon lurker-egg brood-lord-cocoon
                 disruptor-phased adept-phase-shift interceptor)))

(define (sim-combat-unit? sym)
  (and (not (set-member? NON-COMBAT-UNIT-SYMS sym))
       (> (sc2-unit-total-value sym 0) 0)))

(define (sim-unit-val sym)
  (if (set-member? NON-COMBAT-UNIT-SYMS sym)
      0.0
      (exact->inexact (max 25 (sc2-unit-total-value sym 0)))))

(define (sim-unit-sup sym)
  (case sym
    [(zergling baneling) 0.5]
    [(ravager lurker lurker-burrowed siege-tank siege-tank-sieged oracle liberator liberator-ag viper disruptor) 3.0]
    [(archon brood-lord immortal void-ray) 4.0]
    [(tempest) 5.0]
    [(colossus thor thor-ap ultralisk carrier battlecruiser) 6.0]
    [(mothership) 8.0]
    [else
     (define nd (lookup-sc2-tech-node sym))
     (if nd (exact->inexact (sc2-tech-node-supply-cost nd)) 2.0)]))

(define (sim-caster-class sym)
  (case sym
    [(high-templar) 'HighTemplar]
    [(sentry) 'Sentry]
    [(oracle) 'Oracle]
    [(nexus) 'Nexus]
    [(disruptor) 'Disruptor]
    [(ghost) 'Ghost]
    [(raven) 'Raven]
    [(queen) 'Queen]
    [(ravager) 'Ravager]
    [(viper) 'Viper]
    [(infestor infestor-burrowed) 'Infestor]
    [else #f]))

(define ALL-CASTER-SYMS
  '(HighTemplar Sentry Oracle Nexus Disruptor Ghost Raven Queen Ravager Viper Infestor))

(define CASTER->RACE
  (hasheq
   'HighTemplar 'Protoss 'Sentry 'Protoss 'Oracle 'Protoss 'Nexus 'Protoss 'Disruptor 'Protoss
   'Ghost 'Terran 'Raven 'Terran
   'Queen 'Zerg 'Ravager 'Zerg 'Viper 'Zerg 'Infestor 'Zerg))

;; Map SC2 wire ability-id -> canonical spell symbol across all 11 casters
(define (wire-ab-id->spell-sym ab-id)
  (cond
    [(= ab-id 1036) 'ht-storm]
    [(= ab-id 140)  'ht-feedback]
    [(= ab-id 1766) 'ht-archon]
    [(= ab-id 1526) 'sentry-ff]
    [(= ab-id 76)   'sentry-gs]
    [(memv ab-id '(146 148 150 152 154 156 158 160 162 164 2114 2389 2391)) 'sentry-halluc]
    [(= ab-id 2146) 'oracle-revelation]
    [(= ab-id 2505) 'oracle-stasis]
    [(= ab-id 2375) 'oracle-beam-on]
    [(memv ab-id '(3757 3686)) 'nexus-recall]
    [(= ab-id 4126) 'nexus-energy-recharge]
    [(memv ab-id '(3755 261)) 'nexus-chrono]
    [(memv ab-id '(142 2368)) 'mothership-recall]
    [(= ab-id 2346) 'disruptor-nova]
    [(= ab-id 1628) 'ghost-emp]
    [(= ab-id 2714) 'ghost-snipe]
    [(memv ab-id '(382 3676)) 'ghost-cloak]
    [(= ab-id 3747) 'raven-matrix]
    [(= ab-id 3753) 'raven-aam]
    [(memv ab-id '(1764 349)) 'raven-turret]
    [(= ab-id 181)  'overseer-changeling]
    [(memv ab-id '(251 253)) 'queen-inject]
    [(memv ab-id '(1694 1732 1733 3691 3692)) 'queen-creep]
    [(memv ab-id '(1664 125)) 'queen-transfuse]
    [(= ab-id 2338) 'ravager-bile]
    [(= ab-id 2067) 'viper-abduct]
    [(= ab-id 2063) 'viper-cloud]
    [(= ab-id 2542) 'viper-pbomb]
    [(memv ab-id '(2069 2073)) 'viper-consume]
    [(= ab-id 74)   'infestor-fungal]
    [(= ab-id 249)  'infestor-neural]
    [(memv ab-id '(4111 2545 3807)) 'infestor-shroud]
    [else #f]))

(define ALL-TRACKED-SPELLS
  '(ht-storm ht-feedback ht-archon
    sentry-ff sentry-gs sentry-halluc
    oracle-revelation oracle-stasis oracle-beam-on
    nexus-recall nexus-energy-recharge nexus-chrono mothership-recall
    disruptor-nova
    ghost-emp ghost-snipe ghost-cloak
    raven-matrix raven-aam raven-turret
    queen-inject queen-creep queen-transfuse
    ravager-bile
    viper-abduct viper-cloud viper-pbomb viper-consume
    infestor-fungal infestor-neural infestor-shroud))

(define SPELL->CASTER
  (hasheq
   'ht-storm 'HighTemplar 'ht-feedback 'HighTemplar 'ht-archon 'HighTemplar
   'sentry-ff 'Sentry 'sentry-gs 'Sentry 'sentry-halluc 'Sentry
   'oracle-revelation 'Oracle 'oracle-stasis 'Oracle 'oracle-beam-on 'Oracle
   'nexus-recall 'Nexus 'nexus-energy-recharge 'Nexus 'nexus-chrono 'Nexus
   'mothership-recall 'Nexus
   'disruptor-nova 'Disruptor
   'ghost-emp 'Ghost 'ghost-snipe 'Ghost 'ghost-cloak 'Ghost
   'raven-matrix 'Raven 'raven-aam 'Raven 'raven-turret 'Raven
   'queen-inject 'Queen 'queen-creep 'Queen 'queen-transfuse 'Queen
   'ravager-bile 'Ravager
   'viper-abduct 'Viper 'viper-cloud 'Viper 'viper-pbomb 'Viper 'viper-consume 'Viper
   'infestor-fungal 'Infestor 'infestor-neural 'Infestor 'infestor-shroud 'Infestor))

;; Mineral-spending wire ability IDs (builds, trains, warps, morphs, research)
(define (wire-cmd-spends-minerals? ab-id)
  (or (<= 318 ab-id 333)
      (<= 524 ab-id 626)
      (<= 880 ab-id 1006)
      (<= 1152 ab-id 1167)
      (<= 1342 ab-id 1356)
      (<= 1413 ab-id 1419)
      (memv ab-id '(1632 1216 1218 1516 1450 421 422 454 455 487 488 3682 3683))))

;; -----------------------------------------------------------------------------
;; 18-Episode Matrix Definition & Pro-Paced Opponent World Director
;; -----------------------------------------------------------------------------

(struct sim-episode-spec
  (id category race enemy-race horizon-sec dt-frames description)
  #:transparent)

(define EPISODE-MATRIX
  (list
   ;; 1..9: All 9 Standard Pro-Paced Matchups (840..900s = 14.0..15.0m)
   (sim-episode-spec 'mu_zvt 'matchup 'Zerg    'Terran  900.0 10 "Standard ZvT vs Bio-Tank-Medivac + drops")
   (sim-episode-spec 'mu_zvp 'matchup 'Zerg    'Protoss 900.0 10 "Standard ZvP vs Chargelot-Immortal-Archon-HT")
   (sim-episode-spec 'mu_zvz 'matchup 'Zerg    'Zerg    840.0 10 "Standard ZvZ vs Roach-Ravager-Hydra-Lurker")
   (sim-episode-spec 'mu_tvz 'matchup 'Terran  'Zerg    900.0 10 "Standard TvZ vs Ling-Bane-Hydra-Lurker-Ultra")
   (sim-episode-spec 'mu_tvp 'matchup 'Terran  'Protoss 900.0 10 "Standard TvP vs Stalker-Colossus-HT-Chargelot")
   (sim-episode-spec 'mu_tvt 'matchup 'Terran  'Terran  900.0 10 "Standard TvT vs Marine-Tank-Viking-Medivac")
   (sim-episode-spec 'mu_pvt 'matchup 'Protoss 'Terran  900.0 10 "Standard PvT vs Bio-Tank-Mine-Medivac + drops")
   (sim-episode-spec 'mu_pvz 'matchup 'Protoss 'Zerg    900.0 10 "Standard PvZ vs Roach-Ravager-Hydra-Lurker")
   (sim-episode-spec 'mu_pvp 'matchup 'Protoss 'Protoss 840.0 10 "Standard PvP vs Blink-Immortal-Disruptor-Archon")
   ;; 10..18: Targeted Multi-Axis Stress Trajectories
   (sim-episode-spec 'stress_zvp_5base_hyper_macro 'stress 'Zerg 'Protoss 960.0 12
                     "5-base passive Skytoss turtle verifying dynamic >72 Drone scaling toward Pro P90=87")
   (sim-episode-spec 'stress_pvz_5base_hyper_macro 'stress 'Protoss 'Zerg 960.0 12
                     "5-base Zerg macro verifying dynamic >72 Probe scaling toward Pro P90=85.6 + forward Prism warp-in")
   (sim-episode-spec 'stress_pvt_outgunned_deep_recall 'stress 'Protoss 'Terran 720.0 8
                     "Deep Protoss push ambushed at 0.48x..0.40x parity >55t out testing Recall 3757 & retreat retention")
   (sim-episode-spec 'stress_zvt_14tank_siege_line 'stress 'Zerg 'Terran 840.0 8
                     "Entrenched 14-Siege-Tank + Bio wall testing 13t standoff, link-up cohesion, Viper/Ravager & gas share")
   (sim-episode-spec 'stress_tvp_0ht_colossus_multiprong 'stress 'Terran 'Protoss 840.0 10
                     "TvP vs 0-HT Colossus/Tempest/Chargelot + 2-front runbys testing Ghost gate & 8-10m Rax scale")
   (sim-episode-spec 'stress_zvp_caster_duel 'stress 'Zerg 'Protoss 900.0 8
                     "Late ZvP Viper/Infestor/Lurker/Corruptor vs Tempest/HT/Archon testing caster energy & dead spells")
   (sim-episode-spec 'stress_pvt_multiprong_raids_spells 'stress 'Protoss 'Terran 840.0 8
                     "Simultaneous Main drop + 4th-base Mine/Bio raid + 3rd push testing cg2/cg3 rotation, hijack & FP8")
   (sim-episode-spec 'stress_zerg_gas_pinch_escrow 'stress 'Zerg 'Terran 840.0 10
                     "Mineral-rich / gas-pinched Lair-Hive transition testing cross-resource >=600M gas-locking stalls")
   (sim-episode-spec 'stress_tvz_late_ultra_multiprong 'stress 'Terran 'Zerg 960.0 10
                     "5-base TvZ vs Ling-Bane-Ultra multi-prong testing Ghost Snipe, Liberator AG & SCV scaling")
   (sim-episode-spec 'stress_pvt_prism_juggle_waterfall_blink 'stress 'Protoss 'Terran 780.0 10
                     "3-tier cliff PvT: Warp Prism + Immortals + Blink Stalkers + Observer spotter vs Terran Bio-Tank cliff defense")
   (sim-episode-spec 'stress_zvt_elevator_magicbox_burrow 'stress 'Zerg 'Terran 780.0 10
                     "3-tier cliff ZvT: Dropperlords + Nydus + Mutalisk pack + Tunneling-Claws Roaches vs Terran Thor-Tank-Bio")))

(define ENEMY-BASES-VEC
  #((167.5 . 167.5)
    (143.5 . 165.5)
    (161.5 . 133.5)
    (117.5 . 161.5)
    (155.5 . 103.5)))

(define (once! sst k sec trig)
  (and (>= sec trig)
       (not (hash-ref sst k #f))
       (begin (hash-set! sst k #t) #t)))

(define (spawn-enemy-base-with-workers! w bidx erace n-workers)
  (define pt (vector-ref ENEMY-BASES-VEC bidx))
  (define bx (car pt))
  (define by (cdr pt))
  (define th-sym
    (case erace
      [(Zerg) 'hatchery]
      [(Terran) (if (>= bidx 3) 'planetary-fortress 'orbital-command)]
      [else 'nexus]))
  (define w-sym (case erace [(Zerg) 'drone] [(Terran) 'scv] [else 'probe]))
  (when (> bidx 0)
    (spawn-bldg! w 2 th-sym bx by #:ready? #t))
  (for ([i (in-range n-workers)])
    (define ang (* 2.0 pi (/ i (max 1.0 (exact->inexact n-workers)))))
    (spawn-unit! w 2 w-sym
                 (+ bx (* 5.5 (cos ang)))
                 (+ by (* 5.5 (sin ang))))))

(define (spawn-enemy-tech-buildings! w erace stage)
  (case erace
    [(Terran)
     (case stage
       [(1)
        (spawn-bldg! w 2 'barracks 160.0 160.0 #:ready? #t)
        (spawn-bldg! w 2 'barracks 156.0 160.0 #:ready? #t)
        (spawn-bldg! w 2 'factory 160.0 155.0 #:ready? #t)]
       [(2)
        (spawn-bldg! w 2 'starport 155.0 155.0 #:ready? #t)
        (spawn-bldg! w 2 'engineering-bay 164.0 155.0 #:ready? #t)
        (spawn-bldg! w 2 'barracks 152.0 160.0 #:ready? #t)]
       [(3)
        (spawn-bldg! w 2 'armory 150.0 155.0 #:ready? #t)
        (spawn-bldg! w 2 'ghost-academy 146.0 155.0 #:ready? #t)])]
    [(Protoss)
     (case stage
       [(1)
        (spawn-bldg! w 2 'pylon 158.0 158.0 #:ready? #t)
        (spawn-bldg! w 2 'gateway 161.0 159.0 #:ready? #t)
        (spawn-bldg! w 2 'cybernetics-core 156.0 159.0 #:ready? #t)]
       [(2)
        (spawn-bldg! w 2 'robotics-facility 158.0 154.0 #:ready? #t)
        (spawn-bldg! w 2 'twilight-council 154.0 154.0 #:ready? #t)
        (spawn-bldg! w 2 'forge 162.0 154.0 #:ready? #t)]
       [(3)
        (spawn-bldg! w 2 'robotics-bay 150.0 154.0 #:ready? #t)
        (unless (eq? (canary-world-subrun-id w) 'stress_tvp_0ht_colossus_multiprong)
          (spawn-bldg! w 2 'templar-archive 146.0 154.0 #:ready? #t))
        (spawn-bldg! w 2 'stargate 150.0 159.0 #:ready? #t)])]
    [(Zerg)
     (case stage
       [(1)
        (spawn-bldg! w 2 'spawning-pool 161.0 160.0 #:ready? #t)
        (spawn-bldg! w 2 'roach-warren 157.0 160.0 #:ready? #t)
        (spawn-bldg! w 2 'baneling-nest 153.0 160.0 #:ready? #t)]
       [(2)
        (spawn-bldg! w 2 'lair 167.5 164.0 #:ready? #t)
        (spawn-bldg! w 2 'hydralisk-den 158.0 155.0 #:ready? #t)
        (spawn-bldg! w 2 'evolution-chamber 162.0 155.0 #:ready? #t)]
       [(3)
        (spawn-bldg! w 2 'lurker-den 154.0 155.0 #:ready? #t)
        (spawn-bldg! w 2 'infestation-pit 150.0 155.0 #:ready? #t)
        (spawn-bldg! w 2 'hive 167.5 161.0 #:ready? #t)
        (spawn-bldg! w 2 'ultralisk-cavern 146.0 155.0 #:ready? #t)])]))

(define (spawn-enemy-pack! w specs sx sy tx ty [upg 0])
  (for ([sp (in-list specs)])
    (define sym (car sp))
    (define cnt (cdr sp))
    (for ([i (in-range cnt)])
      (define ox (* 1.1 (- (modulo i 5) 2)))
      (define oy (* 1.1 (- (quotient i 5) 1)))
      (spawn-unit! w 2 sym (+ sx ox) (+ sy oy)
                   #:atk-upg upg #:arm-upg upg
                   #:order-ab (if (memq sym '(siege-tank-sieged lurker-burrowed liberator-ag)) 0 23)
                   #:order-tx tx #:order-ty ty))))

(define (step-pro-opponent-director! w spec raid-tracker-box)
  (define sec (/ (exact->inexact (canary-world-frame w)) SC2-FASTER-FPS))
  (define sst (canary-world-script-state w))
  (define eid (sim-episode-spec-id spec))
  (define erace (sim-episode-spec-enemy-race spec))
  (define upg (cond [(>= sec 720.0) 3] [(>= sec 510.0) 2] [(>= sec 330.0) 1] [else 0]))

  ;; Universal Pro-paced Enemy Base & Worker Scaling (gives OWM & cg2 raiders real mineral lines)
  (when (once! sst 'eb0-workers sec 1.0)
    (spawn-enemy-base-with-workers! w 0 erace 14))
  (when (once! sst 'eb1-nat sec 105.0)
    (spawn-enemy-base-with-workers! w 1 erace 14)
    (spawn-enemy-tech-buildings! w erace 1))
  (when (once! sst 'eb2-3rd sec 255.0)
    (spawn-enemy-base-with-workers! w 2 erace 14)
    (spawn-enemy-tech-buildings! w erace 2))
  (when (and (not (eq? eid 'stress_zvt_elevator_magicbox_burrow))
             (once! sst 'eb3-4th sec 450.0))
    (spawn-enemy-base-with-workers! w 3 erace 12)
    (spawn-enemy-tech-buildings! w erace 3))
  (when (and (eq? eid 'stress_zvt_elevator_magicbox_burrow)
             (once! sst 'eb3-4th-delayed sec 585.0))
    (spawn-enemy-base-with-workers! w 3 erace 12)
    (spawn-enemy-tech-buildings! w erace 3))
  (when (and (memq eid '(stress_zvp_5base_hyper_macro stress_pvz_5base_hyper_macro stress_tvz_late_ultra_multiprong))
             (once! sst 'eb4-5th sec 540.0))
    (spawn-enemy-base-with-workers! w 4 erace 14))

  ;; Helper to register an outer/drop raid for Axis C rotation & hijack tracking
  (define (launch-raid! rkey rsec specs sx sy tx ty small-poke?)
    (when (once! sst rkey sec rsec)
      (spawn-enemy-pack! w specs sx sy tx ty upg)
      (set-box! raid-tracker-box
                (cons (hasheq 'id rkey 'spawn_sec sec 'tx tx 'ty ty 'small_poke small-poke?
                              'responded_sec #f 'main_hijacked #f)
                      (unbox raid-tracker-box)))))

  (case eid
    ;; 10 & 11: Passive 5-base hyper-macro turtle (defends own half so ally expands freely to 5-6 bases)
    [(stress_zvp_5base_hyper_macro stress_pvz_5base_hyper_macro)
     (when (once! sst 'hm-def1 sec 300.0)
       (if (eq? erace 'Protoss)
           (begin
             (spawn-bldg! w 2 'stargate 154.0 158.0 #:ready? #t)
             (spawn-bldg! w 2 'fleet-beacon 150.0 158.0 #:ready? #t)
             (spawn-enemy-pack! w '((stalker . 6) (void-ray . 3) (photon-cannon . 0)) 142.0 142.0 135.0 135.0 1))
           (spawn-enemy-pack! w '((roach . 10) (hydralisk . 6)) 142.0 142.0 135.0 135.0 1)))
     (when (once! sst 'hm-def2 sec 540.0)
       (if (eq? erace 'Protoss)
           (spawn-enemy-pack! w '((carrier . 4) (tempest . 3) (high-templar . 2)) 136.0 136.0 128.0 128.0 2)
           (spawn-enemy-pack! w '((roach . 10) (hydralisk . 10) (lurker-burrowed . 4)) 136.0 136.0 128.0 128.0 2)))
     (when (once! sst 'hm-def3 sec 760.0)
       (if (eq? erace 'Protoss)
           (spawn-enemy-pack! w '((carrier . 5) (tempest . 4) (archon . 3)) 132.0 132.0 118.0 118.0 3)
           (spawn-enemy-pack! w '((ultralisk . 4) (hydralisk . 12) (lurker-burrowed . 4)) 132.0 132.0 118.0 118.0 3)))]

    ;; 12: Deep Protoss push ambushed by 2.4x Bio-Tank force >55t from home (Recall & retreat test)
    [(stress_pvt_outgunned_deep_recall)
     (when (once! sst 'bait-1 sec 300.0)
       (spawn-enemy-pack! w '((marine . 6) (marauder . 2)) 115.0 115.0 88.0 88.0 1))
     (define hall-ht-rec (hash-ref sst 'hallucinated-unit-expire-ht #f))
     (define ally-fwd
       (filter (lambda (u)
                 (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                      (not (and (hash? hall-ht-rec) (hash-has-key? hall-ht-rec (canary-unit-tag u))))
                      (sim-combat-unit? (canary-unit-type u))
                      (> (dist2 (canary-unit-x u) (canary-unit-y u) 32.5 32.5) 46.0)))
               (canary-world-units w)))
     (define ally-fwd-sup
       (for/sum ([u (in-list ally-fwd)]) (sim-unit-sup (canary-unit-type u))))
     (when (and (>= sec 440.0)
                (or (and (>= (length ally-fwd) 8) (>= ally-fwd-sup 16.0))
                    (>= sec 575.0))
                (once! sst 'ambush-trap sec sec))
       (define ax (if (pair? ally-fwd)
                      (/ (for/sum ([u (in-list ally-fwd)]) (canary-unit-x u)) (length ally-fwd))
                      105.0))
       (define ay (if (pair? ally-fwd)
                      (/ (for/sum ([u (in-list ally-fwd)]) (canary-unit-y u)) (length ally-fwd))
                      105.0))
       (spawn-enemy-pack! w '((marine . 28) (marauder . 12) (siege-tank-sieged . 5) (medivac . 4))
                          (+ ax 9.5) (+ ay 9.5) ax ay 2))]

    ;; 13: Entrenched 14-Siege-Tank + Bio wall outside Natural/3rd (76, 56)
    [(stress_zvt_14tank_siege_line)
     (when (once! sst 'tk-poke sec 260.0)
       (spawn-enemy-pack! w '((hellion . 4) (marine . 6)) 120.0 120.0 60.0 42.0 1))
     (when (once! sst 'tk-wall1 sec 430.0)
       (spawn-enemy-pack! w '((siege-tank-sieged . 7) (marine . 20) (marauder . 4) (medivac . 2))
                          82.0 62.0 62.0 48.0 1))
     (when (once! sst 'tk-wall2 sec 590.0)
       (spawn-enemy-pack! w '((siege-tank-sieged . 7) (marine . 26) (thor . 1) (medivac . 3))
                          78.0 58.0 56.5 36.5 2))]

    ;; 14: TvP vs 0-HT Colossus/Tempest/Chargelot + simultaneous 2-front Chargelot outer runbys
    [(stress_tvp_0ht_colossus_multiprong)
     (when (once! sst 'p0ht-1 sec 310.0)
       (spawn-enemy-pack! w '((stalker . 6) (zealot . 4)) 125.0 125.0 58.0 38.0 1))
     (when (once! sst 'p0ht-2 sec 470.0)
       (set-canary-world-enemy-upgrades! w '(charge extended-thermal-lance blink))
       (spawn-enemy-pack! w '((colossus . 3) (stalker . 10) (zealot . 10)) 110.0 110.0 58.0 40.0 2))
     (launch-raid! 'p0ht-raid-3rd 520.0 '((zealot . 4)) 42.0 82.0 38.5 66.5 #t)
     (launch-raid! 'p0ht-raid-4th 620.0 '((zealot . 4)) 96.0 42.0 82.5 38.5 #t)
     (when (once! sst 'p0ht-3 sec 650.0)
       (spawn-enemy-pack! w '((tempest . 4) (colossus . 2) (stalker . 12) (zealot . 10)) 104.0 104.0 58.0 42.0 2))]

    ;; 15: Late ZvP Caster Duel (Tempest + HT + Archon + Immortal + Oracle vs Zerg Viper/Infestor/Lurker/Corruptor)
    [(stress_zvp_caster_duel)
     (when (once! sst 'cd-1 sec 300.0)
       (spawn-enemy-pack! w '((adept . 6) (oracle . 1)) 122.0 122.0 58.0 38.0 1))
     (when (once! sst 'cd-2 sec 500.0)
       (spawn-enemy-pack! w '((immortal . 3) (archon . 2) (high-templar . 3) (zealot . 10)) 108.0 108.0 60.0 46.0 2))
     (when (once! sst 'cd-3 sec 690.0)
       (spawn-enemy-pack! w '((tempest . 5) (archon . 3) (high-templar . 4) (stalker . 10) (observer . 1))
                          98.0 98.0 62.0 50.0 3))]

    ;; 16: PvT Multi-Prong Bio Drops + Widow Mine Raids + 3rd Push
    [(stress_pvt_multiprong_raids_spells)
     (when (once! sst 'mp-1 sec 270.0)
       (spawn-enemy-pack! w '((marine . 8) (marauder . 2)) 124.0 124.0 56.5 36.5 1))
     (launch-raid! 'mp-drop-main1 390.0 '((marine . 6) (medivac . 1)) 24.0 24.0 32.5 32.5 #t)
     (when (once! sst 'mp-push2 sec 490.0)
       (spawn-enemy-pack! w '((marine . 18) (marauder . 8) (siege-tank-sieged . 2) (medivac . 2))
                          96.0 96.0 42.0 64.0 2))
     (launch-raid! 'mp-raid-4th 505.0 '((marine . 6) (widow-mine-burrowed . 2)) 90.0 36.0 82.5 38.5 #t)
     (launch-raid! 'mp-drop-main2 640.0 '((marine . 8) (medivac . 1)) 25.0 26.0 32.5 32.5 #t)
     (when (once! sst 'mp-push3 sec 650.0)
       (spawn-enemy-pack! w '((marine . 22) (marauder . 10) (ghost . 2) (medivac . 3))
                          92.0 92.0 56.5 36.5 2))]

    ;; 17: Zerg Gas-Pinched Escrow Mineral Lock Stress
    [(stress_zerg_gas_pinch_escrow)
     (when (once! sst 'gp-pinch sec 300.0)
       (for ([r (in-list (canary-world-resources w))]
             #:when (and (eq? (canary-resource-kind r) 'geyser)
                         (>= (canary-resource-base-idx r) 2)
                         (< (canary-resource-base-idx r) 20)))
         (set-canary-resource-contents! r 180.0)))
     (when (once! sst 'gp-w1 sec 320.0)
       (spawn-enemy-pack! w '((marine . 12) (siege-tank . 2)) 122.0 122.0 58.0 40.0 1))
     (when (once! sst 'gp-w2 sec 520.0)
       (spawn-enemy-pack! w '((marine . 20) (marauder . 6) (siege-tank-sieged . 4) (medivac . 2))
                          100.0 100.0 58.0 42.0 2))
     (when (once! sst 'gp-w3 sec 700.0)
       (spawn-enemy-pack! w '((marine . 24) (siege-tank-sieged . 5) (thor . 2) (medivac . 2))
                          96.0 96.0 58.0 42.0 2))]

    ;; 19: 3-Tier Cliff PvT Stress (Warp Prism backswing juggle + cliff elevator + Observer spotter waterfall Blink + 1-tile door vs Bio-Tank cliff defense)
    [(stress_pvt_prism_juggle_waterfall_blink)
     (when (once! sst 'pvt73-nat-door sec 195.0)
       ;; Ensure 1-tile natural ramp wall doorway @(62.5, 40.5) is present on z=10.0 natural rim
       (spawn-bldg! w 1 'pylon 59.5 40.5 #:ready? #t)
       (spawn-bldg! w 1 'gateway 62.5 38.5 #:ready? #t)
       (spawn-bldg! w 1 'cybernetics-core 62.5 42.5 #:ready? #t))
     (when (once! sst 'pvt73-w1 sec 250.0)
       (set-canary-world-enemy-upgrades! w '(stimpack combat-shield concussive-shells))
       (spawn-enemy-pack! w '((marauder . 5) (marine . 8) (siege-tank . 1)) 124.0 124.0 64.0 40.5 1))
     (launch-raid! 'pvt73-nat-poke 340.0 '((marine . 6) (hellion . 2)) 84.0 42.0 63.5 40.5 #t)
     (when (once! sst 'pvt73-ally-tech sec 415.0)
       ;; Ensure stress composition (Warp Prism + 2 Immortals + Blink Stalkers + Observer spotter, order-ab=0) is active before 430s cliff garrison
       (set-canary-world-researched-upgrades!
        w (remove-duplicates (append '(warp-gate-research blink gravitic-drive)
                                     (canary-world-researched-upgrades w))))
       (unless (for/or ([u (in-list (canary-world-units w))]
                        #:when (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)))
                 (memq (canary-unit-type u) '(warp-prism warp-prism-phasing)))
         (spawn-unit! w 1 'warp-prism 58.0 42.0 #:order-ab 0))
       (unless (for/or ([u (in-list (canary-world-units w))]
                        #:when (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)))
                 (eq? (canary-unit-type u) 'observer))
         (spawn-unit! w 1 'observer 60.0 44.0 #:order-ab 0))
       (for ([i (in-range 2)])
         (spawn-unit! w 1 'immortal (+ 57.5 (* 0.8 i)) 41.5 #:order-ab 0))
       (for ([i (in-range 6)])
         (spawn-unit! w 1 'stalker (+ 56.5 (* 0.7 (modulo i 3))) (+ 42.5 (* 0.8 (quotient i 3))) #:order-ab 0)))
     (when (once! sst 'pvt73-cliff-def sec 430.0)
       ;; Entrench Bio-Tank cliff garrison on z=12.0 mid-map cliff pod [123..135]x[97..109] & Enemy Main south cliff rim
       (spawn-enemy-pack! w '((siege-tank-sieged . 3) (marauder . 5) (marine . 10))
                          128.0 103.0 128.0 103.0 1)
       (spawn-bldg! w 2 'supply-depot 161.5 158.5 #:ready? #t)
       (spawn-bldg! w 2 'supply-depot 163.5 158.5 #:ready? #t)
       (spawn-enemy-pack! w '((marauder . 8) (marine . 16) (siege-tank-sieged . 2) (medivac . 2))
                          112.0 112.0 62.0 42.0 2))
     (launch-raid! 'pvt73-drop-3rd 545.0 '((marine . 6) (marauder . 1) (medivac . 1)) 46.0 82.0 38.5 66.5 #t)
     (when (once! sst 'pvt73-w3 sec 625.0)
       (spawn-enemy-pack! w '((marauder . 10) (marine . 20) (siege-tank-sieged . 4) (medivac . 3) (viking-fighter . 2))
                          106.0 106.0 60.0 44.0 2))]

    ;; 20: 3-Tier Cliff ZvT Stress (3-base walled Terran Tank-Thor-Bio inviting Dropperlords + Nydus + Muta Magic-Box + Tunneling-Claws Roach Burrow)
    [(stress_zvt_elevator_magicbox_burrow)
     (when (once! sst 'zvt73-wall-tanks sec 285.0)
       (set-canary-world-enemy-upgrades! w '(stimpack combat-shield))
       ;; 5 immobile Siege Tanks holding Terran Natural/cliff pod invites Lair Dropperlords & Nydus Network without rushing Zerg home
       (spawn-bldg! w 2 'bunker 137.0 158.5 #:ready? #t)
       (spawn-enemy-pack! w '((siege-tank-sieged . 5) (marine . 10)) 138.0 160.0 138.0 160.0 1)
       (spawn-enemy-pack! w '((hellion . 4) (marine . 8)) 124.0 124.0 62.0 42.0 1))
     (launch-raid! 'zvt73-hellbat-poke 395.0 '((hellbat . 3) (marine . 6)) 48.0 82.0 38.5 66.5 #t)
     (when (once! sst 'zvt73-ally-nydus sec 435.0)
       ;; Field Nydus Network at Zerg Main/Natural + 6 Roaches + Overlord-Transport spotter over Enemy Main rear corner
       (set-canary-world-researched-upgrades!
        w (remove-duplicates (append '(burrow tunneling-claws glial-reconstitution pneumatized-carapace)
                                     (canary-world-researched-upgrades w))))
       (set-canary-world-minerals! w (max 280 (canary-world-minerals w)))
       (set-canary-world-gas! w (max 220 (canary-world-gas w)))
       (for ([_ (in-range 6)])
         (spawn-unit! w 1 'overlord 26.0 26.0 #:order-ab 0))
       (unless (for/or ([b (in-list (canary-world-buildings w))]
                        #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)))
                 (eq? (canary-bldg-type b) 'spire))
         (spawn-bldg! w 1 'spire 36.0 29.0 #:ready? #t))
       (unless (for/or ([b (in-list (canary-world-buildings w))]
                        #:when (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)))
                 (eq? (canary-bldg-type b) 'nydus-network))
         (spawn-bldg! w 1 'nydus-network 35.5 34.0 #:ready? #t))
       (spawn-unit! w 1 'overlord-transport 58.0 42.0 #:order-ab 0)
       ;; Forward Overlord-Transport spotter over undefended rear corner of Enemy z=12.0 Main plateau (visible to frame-perception-ally-transports!)
       (spawn-unit! w 1 'overlord-transport 176.0 176.0 #:order-ab 0)
       (for ([i (in-range 6)])
         (spawn-unit! w 1 'roach (+ 35.0 (* 0.55 (modulo i 3))) (+ 35.0 (* 0.55 (quotient i 3))) #:order-ab 0)))
     (when (once! sst 'zvt73-muta-vs-thor sec 470.0)
       ;; 10-Mutalisk pack (order-ab=0) intercepts isolated Explosive-Payload Thor on air flank -> Pass 0c-2 Magic-Box dispersion!
       (for ([i (in-range 10)])
         (spawn-unit! w 1 'mutalisk (+ 44.0 (* 0.12 (modulo i 5))) (+ 112.0 (* 0.12 (quotient i 5))) #:order-ab 0))
       (spawn-enemy-pack! w '((thor . 1)) 48.5 116.5 44.0 112.0 2))
     (when (once! sst 'zvt73-thor-bio-w2 sec 515.0)
       ;; Detectorless Bio-Tank-Thor push (0 Ravens / 0 Scans) exercises Roach burrow saves & regen
       (spawn-enemy-pack! w '((thor . 2) (siege-tank-sieged . 3) (marauder . 6) (marine . 16) (medivac . 2))
                          112.0 112.0 60.0 44.0 2))
     (launch-raid! 'zvt73-poke-4th 610.0 '((marine . 8) (medivac . 1)) 92.0 42.0 82.5 38.5 #t)
     (when (once! sst 'zvt73-thor-tank-w3 sec 660.0)
       (spawn-enemy-pack! w '((thor . 2) (siege-tank-sieged . 4) (marauder . 8) (marine . 20) (medivac . 2))
                          104.0 104.0 58.0 42.0 3))]

    ;; All 9 Standard Matchups + stress_tvz_late_ultra_multiprong
    [else
     (define-values (w1 w2 w3 poke)
       (case erace
         [(Terran)
          (values '((marine . 10) (marauder . 2))
                  '((marine . 18) (marauder . 6) (siege-tank . 3) (medivac . 2))
                  '((marine . 24) (marauder . 8) (siege-tank-sieged . 4) (medivac . 3) (viking-fighter . 2))
                  '((marine . 6) (medivac . 1)))]
         [(Protoss)
          (values '((stalker . 5) (zealot . 3))
                  '((zealot . 8) (stalker . 6) (immortal . 2) (archon . 1))
                  '((zealot . 10) (stalker . 8) (colossus . 2) (high-templar . 2) (archon . 2))
                  '((zealot . 4)))]
         [else
          (values '((zergling . 14) (roach . 4))
                  '((roach . 10) (ravager . 3) (hydralisk . 6) (baneling . 6))
                  (if (eq? eid 'stress_tvz_late_ultra_multiprong)
                      '((ultralisk . 4) (zergling . 28) (baneling . 14) (corruptor . 4))
                      '((roach . 8) (hydralisk . 10) (lurker-burrowed . 3) (zergling . 16)))
                  '((zergling . 10)))]))
     (when (once! sst 'std-w1 sec 285.0)
       (set-canary-world-enemy-upgrades!
        w (case erace
            [(Terran) '(stimpack combat-shield)]
            [(Protoss) '(warp-gate-research blink charge)]
            [else '(metabolic-boost glial-reconstitution)]))
       (spawn-enemy-pack! w w1 130.0 130.0 58.0 38.0 1))
     (launch-raid! 'std-poke1 395.0 poke 46.0 82.0 38.5 66.5 #t)
     (when (once! sst 'std-w2 sec 495.0)
       (spawn-enemy-pack! w w2 118.0 118.0 58.0 42.0 2))
     (launch-raid! 'std-poke2 630.0 poke 92.0 42.0 82.5 38.5 #t)
     (when (once! sst 'std-w3 sec 705.0)
       (spawn-enemy-pack! w w3 112.0 112.0 58.0 42.0 3))
     (when (and (eq? eid 'stress_tvz_late_ultra_multiprong)
                (once! sst 'tvz-late-w4 sec 840.0))
       (launch-raid! 'tvz-poke3 835.0 '((zergling . 14) (baneling . 4)) 48.0 104.0 44.5 96.5 #t)
       (spawn-enemy-pack! w '((ultralisk . 5) (zergling . 24) (baneling . 12) (viper . 2))
                          105.0 105.0 58.0 42.0 3))]))

;; -----------------------------------------------------------------------------
;; Single Episode Full-Stack Runner & 6-Axis Per-Tick Instrumentation
;; -----------------------------------------------------------------------------

(define (run-single-episode spec)
  (define eid (sim-episode-spec-id spec))
  (define race (sim-episode-spec-race spec))
  (define erace (sim-episode-spec-enemy-race spec))
  (define horizon-sec (sim-episode-spec-horizon-sec spec))
  (define base-dt (sim-episode-spec-dt-frames spec))
  (define horizon-frames (SC2-SECONDS->FRAMES horizon-sec))

  (collect-garbage)
  (define wall-t0 (current-inexact-monotonic-milliseconds))
  (define w (make-canary-world 'w73_fullstack_pro_sim eid race erace #:terrain-profile 'three-tier))

  ;; Axis A: Engage / Stage / Retreat / Recall trackers
  (define dwell-commit-sec 0.0)
  (define dwell-standoff-sec 0.0)
  (define dwell-retreat-sec 0.0)
  (define prev-main-state #f)
  (define posture-flips 0)
  (define neg-slope-onset-sec #f)
  (define breakoff-latencies '())
  (define recall-casts 0)
  (define units-recalled 0)
  ;; Rolling death events for engagement clustering & 4.0s slope: (vector sec owner sym val x y)
  (define all-combat-deaths-rev '())
  (define enemy-workers-killed-pre10m 0)
  (define enemy-workers-killed-total 0)
  (define own-workers-lost-total 0)

  ;; Axis B: Staging & Reinforcement Link-Up trackers
  (define prev-in-contact? #f)
  (define first-contact-cohesions '())
  (define first-contact-p80-spreads '())
  (define vanguard-reinf-gaps '())
  (define siege-standoff-clearances '())

  ;; Axis C: Multi-Prong Rotation trackers
  (define post4m-sec 0.0)
  (define cg23-active-sec 0.0)
  (define raid-tracker-box (box '()))

  ;; Axis D: Spellcasting & Energy Starvation trackers
  (define spell-wire-counts (make-hasheq))
  ;; Track every ally caster tag seen -> (vector caster-cls last-energy max-energy-seen casts-by-tag)
  (define caster-tag-state (make-hasheqv))
  (define caster-deaths-rev '()) ; list of (vector cls energy-at-death casts-by-tag lived-sec)
  (define caster-spawn-sec (make-hasheqv))

  ;; Axis E: Macro / Goal-Cortex / Escrow Starvation trackers
  (define worker-checkpoints (make-hasheq))
  (define target-worker-checkpoints (make-hasheq))
  (define peak-workers 0)
  (define peak-target-workers 0)
  (define post11m-4b-ticks 0)
  (define post11m-cap72-clamped-ticks 0)
  (define gas-lock-600m-stall-sec 0.0)
  (define gas-lock-culprits (make-hasheq))
  (define rax-or-gate-at-8m30 0)
  (define rax-or-gate-at-10m00 0)
  (define ghost-peak-vs-0ht 0)
  (define iql-mode-counts (make-hasheq))
  (define last-cam-jump-sec 0.0)
  (define cam-dwells-ms '())

  ;; Axis G: Pro Movement & Micro Pattern trackers
  (define pre-split-nn-samples '())
  (define melee-wrap-arc-samples '())
  (define muta-magic-box-events 0)
  (define last-muta-magic-box-sec -999.0)
  (define muta-magic-box-nn-samples '())
  (define wall-door-eligible-sec 0.0)
  (define wall-door-plugged-sec 0.0)
  (define prev-cliff-blink-log-len 0)
  ;; Active 3.0s waterfall cliff-blink windows: list of (vector lead-sec dest-z cohort-tags crossed-set)
  (define active-waterfall-windows '())
  (define completed-waterfall-pcts '())

  ;; Pre-step live entity snapshot table: tag -> (vector owner type x y energy is-bldg?)
  (define prev-entities (make-hasheqv))
  (define (snapshot-entities!)
    (hash-clear! prev-entities)
    (define hall-ht (hash-ref (canary-world-script-state w) 'hallucinated-unit-expire-ht #f))
    (for ([u (in-list (canary-world-units w))]
          #:when (and (> (canary-unit-hp u) 0.0)
                      (not (and (hash? hall-ht) (hash-has-key? hall-ht (canary-unit-tag u))))))
      (define tag (canary-unit-tag u))
      (define sym (canary-unit-type u))
      (define own (canary-unit-owner u))
      (define en (canary-unit-energy u))
      (hash-set! prev-entities tag (vector own sym (canary-unit-x u) (canary-unit-y u) en #f))
      (when (= own 1)
        (define ccls (sim-caster-class sym))
        (when ccls
          (unless (hash-has-key? caster-spawn-sec tag)
            (hash-set! caster-spawn-sec tag (/ (canary-world-frame w) SC2-FASTER-FPS)))
          (define prev-cv (hash-ref caster-tag-state tag #f))
          (if prev-cv
              (begin
                (vector-set! prev-cv 1 en)
                (vector-set! prev-cv 2 (max (vector-ref prev-cv 2) en)))
              (hash-set! caster-tag-state tag (vector ccls en en 0))))))
    (for ([b (in-list (canary-world-buildings w))]
          #:when (and (> (canary-bldg-hp b) 0.0) (>= (canary-bldg-build-progress b) 1.0)))
      (define tag (canary-bldg-tag b))
      (define sym (canary-bldg-type b))
      (define own (canary-bldg-owner b))
      (define en (canary-bldg-energy b))
      (hash-set! prev-entities tag (vector own sym (canary-bldg-x b) (canary-bldg-y b) en #t))
      (when (and (= own 1) (eq? sym 'nexus))
        (unless (hash-has-key? caster-spawn-sec tag)
          (hash-set! caster-spawn-sec tag (/ (canary-world-frame w) SC2-FASTER-FPS)))
        (define prev-cv (hash-ref caster-tag-state tag #f))
        (if prev-cv
            (begin
              (vector-set! prev-cv 1 en)
              (vector-set! prev-cv 2 (max (vector-ref prev-cv 2) en)))
            (hash-set! caster-tag-state tag (vector 'Nexus en en 0))))))

  ;; Main Closed-Loop Simulation Loop
  (let loop ()
    (when (< (canary-world-frame w) horizon-frames)
      (step-pro-opponent-director! w spec raid-tracker-box)
      (snapshot-entities!)
      (define f-before (canary-world-frame w))
      (define min-before (canary-world-minerals w))
      (define gas-before (canary-world-gas w))

      ;; Execute full L1 -> L2 -> L3 -> L4 -> L5 -> Fairplay -> World Physics tick
      (define step-res (step-canary-world! w base-dt #:adaptive? #t))

      (define f-after (canary-world-frame w))
      (define dt-sec (/ (exact->inexact (max 1 (- f-after f-before))) SC2-FASTER-FPS))
      (define sec-now (/ (exact->inexact f-after) SC2-FASTER-FPS))
      (define tel (hash-ref step-res 'telemetry (hasheq)))
      (define fp-res (hash-ref step-res 'fairplay-step-result #f))
      (define wire-cmds (if fp-res (fairplay-step-result-wire-unit-commands fp-res) '()))

      ;; 1. Detect Deaths & Caster Energy-At-Death
      (define alive-now (make-hasheqv))
      (for ([u (in-list (canary-world-units w))] #:when (> (canary-unit-hp u) 0.0))
        (hash-set! alive-now (canary-unit-tag u) (canary-unit-type u)))
      (for ([b (in-list (canary-world-buildings w))] #:when (> (canary-bldg-hp b) 0.0))
        (hash-set! alive-now (canary-bldg-tag b) (canary-bldg-type b)))

      (define archon-merge-tags
        (for*/seteqv ([cmd (in-list wire-cmds)]
                      #:when (= (fairplay-unit-cmd-ability-id cmd) 1766)
                      [t (in-list (fairplay-unit-cmd-unit-tags cmd))])
          t))

      (for ([(tag ev) (in-hash prev-entities)]
            #:when (not (hash-has-key? alive-now tag)))
        (define own (vector-ref ev 0))
        (define sym (vector-ref ev 1))
        (define dx (vector-ref ev 2))
        (define dy (vector-ref ev 3))
        (define en (vector-ref ev 4))
        (define is-bldg? (vector-ref ev 5))
        (cond
          [(and (= own 2) (memq sym '(scv probe drone)))
           (set! enemy-workers-killed-total (add1 enemy-workers-killed-total))
           (when (<= sec-now 600.0)
             (set! enemy-workers-killed-pre10m (add1 enemy-workers-killed-pre10m)))]
          [(and (= own 1) (memq sym '(scv probe drone)))
           (define morphed-bldg?
             (and (eq? sym 'drone)
                  (for/or ([b (in-list (canary-world-buildings w))]
                           #:when (and (= (canary-bldg-owner b) 1) (< (canary-bldg-build-progress b) 0.25)))
                    (<= (dist2 dx dy (canary-bldg-x b) (canary-bldg-y b)) 3.0))))
           (unless morphed-bldg?
             (set! own-workers-lost-total (add1 own-workers-lost-total)))]
          [(and (not is-bldg?) (sim-combat-unit? sym)
                (not (and (= own 1) (eq? sym 'high-templar) (set-member? archon-merge-tags tag))))
           (define uval (sim-unit-val sym))
           (set! all-combat-deaths-rev
                 (cons (vector sec-now own sym uval dx dy) all-combat-deaths-rev))])

        (when (and (= own 1)
                   (hash-has-key? caster-tag-state tag)
                   (not (and (eq? sym 'high-templar) (set-member? archon-merge-tags tag))))
          (define cv (hash-ref caster-tag-state tag))
          (define ccls (vector-ref cv 0))
          (define casts-n (vector-ref cv 3))
          (define lived (- sec-now (hash-ref caster-spawn-sec tag sec-now)))
          (set! caster-deaths-rev
                (cons (vector ccls en casts-n lived) caster-deaths-rev))))

      ;; 2. Inspect Wire Commands for Spellcasts, Recall & Mineral Spend
      (define spent-minerals-on-wire? #f)
      (for ([cmd (in-list wire-cmds)])
        (define ab-id (fairplay-unit-cmd-ability-id cmd))
        (define tags (fairplay-unit-cmd-unit-tags cmd))
        (when (wire-cmd-spends-minerals? ab-id)
          (set! spent-minerals-on-wire? #t))
        (define sp (wire-ab-id->spell-sym ab-id))
        (when sp
          (hash-update! spell-wire-counts sp add1 0)
          (when (memq sp '(nexus-recall mothership-recall))
            (set! recall-casts (add1 recall-casts)))
          (define req-cls (hash-ref SPELL->CASTER sp #f))
          (when req-cls
            (define hit-tag
              (findf (lambda (t)
                       (define cv (hash-ref caster-tag-state t #f))
                       (and cv (eq? (vector-ref cv 0) req-cls)))
                     tags))
            (when hit-tag
              (define cv (hash-ref caster-tag-state hit-tag))
              (vector-set! cv 3 (add1 (vector-ref cv 3)))))))

      ;; 3. Inspect Squad Registry (Axes A, B, C)
      (define teng (rt-tactics-engine-state (canary-world-runtime w)))
      (define sreg (and (tactics-engine-state? teng) (tactics-engine-state-registry teng)))
      (define ally-combat-units
        (filter (lambda (u)
                  (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                       (sim-combat-unit? (canary-unit-type u))))
                (canary-world-units w)))
      (define enemy-combat-units
        (filter (lambda (u)
                  (and (= (canary-unit-owner u) 2) (> (canary-unit-hp u) 0.0)
                       (sim-combat-unit? (canary-unit-type u))))
                (canary-world-units w)))

      (when sreg
        (define sqs (squad-registry-squads sreg))
        (define tm0 (hash-ref (squad-registry-tether-map sreg) 0 (hasheq)))
        (define arb-mode (hash-ref tm0 'iql-cvar-arbiter-mode #f))
        (when arb-mode
          (hash-update! iql-mode-counts arb-mode add1 0))
        (define ma (hash-ref sqs 'main-army #f))
        (define ma-tags (list->seteqv (squad-registry-tags-for sreg 'main-army)))
        (define reinf-tags (list->seteqv (squad-registry-tags-for sreg 'reinforce-staging)))
        (define hp-a-tags (squad-registry-tags-for sreg 'harass-prong-a))
        (define hp-b-tags (squad-registry-tags-for sreg 'harass-prong-b))

        (when (and ma (pair? ally-combat-units))
          (define st (squad-record-state ma))
          (case st
            [(commit) (set! dwell-commit-sec (+ dwell-commit-sec dt-sec))]
            [(retreat) (set! dwell-retreat-sec (+ dwell-retreat-sec dt-sec))]
            [else (set! dwell-standoff-sec (+ dwell-standoff-sec dt-sec))])
          (when (and prev-main-state (not (eq? st prev-main-state)))
            (set! posture-flips (add1 posture-flips)))
          (set! prev-main-state st)

          ;; Rolling 4.0s negative-slope breakoff latency check
          (define recent-4s
            (let take-4s ([rem all-combat-deaths-rev] [acc '()])
              (if (or (null? rem) (< (vector-ref (car rem) 0) (- sec-now 4.0)))
                  acc
                  (take-4s (cdr rem) (cons (car rem) acc)))))
          (define lost-4s (for/sum ([d (in-list recent-4s)] #:when (= (vector-ref d 1) 1)) (vector-ref d 3)))
          (define kill-4s (for/sum ([d (in-list recent-4s)] #:when (= (vector-ref d 1) 2)) (vector-ref d 3)))
          (cond
            [(and (eq? st 'commit)
                  (>= lost-4s 300.0)
                  (< (/ kill-4s (max 1.0 lost-4s)) 0.55)
                  (not neg-slope-onset-sec))
             (set! neg-slope-onset-sec sec-now)]
            [(and neg-slope-onset-sec (not (eq? st 'commit)))
             (set! breakoff-latencies (cons (- sec-now neg-slope-onset-sec) breakoff-latencies))
             (set! neg-slope-onset-sec #f)]
            [(and neg-slope-onset-sec (< lost-4s 100.0))
             (set! neg-slope-onset-sec #f)])

          ;; Axis B: Cohesion at first contact, vanguard-to-reinforcement gap & siege standoff clearance
          (define ma-units
            (filter (lambda (u) (set-member? ma-tags (canary-unit-tag u))) ally-combat-units))
          (when (>= (length ma-units) 3)
            (define tot-s (for/sum ([u (in-list ma-units)]) (sim-unit-sup (canary-unit-type u))))
            (define mcx (/ (for/sum ([u (in-list ma-units)]) (* (sim-unit-sup (canary-unit-type u)) (canary-unit-x u)))
                           (max 1.0 tot-s)))
            (define mcy (/ (for/sum ([u (in-list ma-units)]) (* (sim-unit-sup (canary-unit-type u)) (canary-unit-y u)))
                           (max 1.0 tot-s)))
            (define min-ed
              (if (null? enemy-combat-units)
                  999.0
                  (for*/fold ([bd 999.0]) ([au (in-list ma-units)] [eu (in-list enemy-combat-units)])
                    (min bd (dist2 (canary-unit-x au) (canary-unit-y au)
                                   (canary-unit-x eu) (canary-unit-y eu))))))
            (define in-contact-now? (<= min-ed 15.0))
            (when (and in-contact-now? (not prev-in-contact?))
              (define in-10t-s
                (for/sum ([u (in-list ma-units)]
                          #:when (<= (dist2 (canary-unit-x u) (canary-unit-y u) mcx mcy) 10.0))
                  (sim-unit-sup (canary-unit-type u))))
              (set! first-contact-cohesions (cons (* 100.0 (/ in-10t-s (max 1.0 tot-s))) first-contact-cohesions))
              (define ds-vec
                (list->vector (sort (map (lambda (u) (dist2 (canary-unit-x u) (canary-unit-y u) mcx mcy)) ma-units) <)))
              (set! first-contact-p80-spreads (cons (pct-sorted ds-vec 80) first-contact-p80-spreads)))
            (set! prev-in-contact? in-contact-now?)

            (define reinf-units
              (filter (lambda (u) (set-member? reinf-tags (canary-unit-tag u))) ally-combat-units))
            (when (and (pair? reinf-units) (> (dist2 mcx mcy 32.5 32.5) 36.0))
              (define rcx (/ (for/sum ([u (in-list reinf-units)]) (canary-unit-x u)) (length reinf-units)))
              (define rcy (/ (for/sum ([u (in-list reinf-units)]) (canary-unit-y u)) (length reinf-units)))
              (set! vanguard-reinf-gaps (cons (dist2 mcx mcy rcx rcy) vanguard-reinf-gaps)))

            (when (not (memq st '(commit retreat)))
              (define enemy-siege
                (filter (lambda (eu) (memq (canary-unit-type eu)
                                           '(siege-tank-sieged lurker-burrowed liberator-ag tempest)))
                        enemy-combat-units))
              (when (pair? enemy-siege)
                (define min-sd
                  (for/fold ([bd 999.0]) ([es (in-list enemy-siege)])
                    (min bd (dist2 mcx mcy (canary-unit-x es) (canary-unit-y es)))))
                (when (< min-sd 32.0)
                  (set! siege-standoff-clearances (cons min-sd siege-standoff-clearances)))))))

        ;; Axis C: cg2/cg3 duty cycle + raid response latency + main-army hijack check
        (when (>= sec-now 240.0)
          (set! post4m-sec (+ post4m-sec dt-sec))
          (define wire-cg23
            (append (vector-ref (canary-world-wire-cgs w) 2)
                    (vector-ref (canary-world-wire-cgs w) 3)
                    hp-a-tags hp-b-tags))
          (define cg23-fwd-active?
            (for/or ([t (in-list wire-cg23)])
              (define u (findf (lambda (au) (and (= (canary-unit-tag au) t) (> (canary-unit-hp au) 0.0)))
                               (canary-world-units w)))
              (and u (> (dist2 (canary-unit-x u) (canary-unit-y u) 32.5 32.5) 28.0))))
          (when cg23-fwd-active?
            (set! cg23-active-sec (+ cg23-active-sec dt-sec))))

        (set-box!
         raid-tracker-box
         (for/list ([rr (in-list (unbox raid-tracker-box))])
           (define rtx (hash-ref rr 'tx))
           (define rty (hash-ref rr 'ty))
           (define r-spawn (hash-ref rr 'spawn_sec))
           (define elapsed (- sec-now r-spawn))
           (cond
             [(> elapsed 45.0) rr]
             [else
              (define resp-now?
                (or (hash-ref rr 'responded_sec)
                    (and (for/or ([au (in-list ally-combat-units)])
                           (<= (dist2 (canary-unit-x au) (canary-unit-y au) rtx rty) 15.0))
                         sec-now)))
              (define hijacked-now?
                (or (hash-ref rr 'main_hijacked)
                    (and (hash-ref rr 'small_poke)
                         ma
                         (> (dist2 (squad-record-anchor-x ma) (squad-record-anchor-y ma) rtx rty) 26.0)
                         (<= (dist2 (squad-record-objective-x ma) (squad-record-objective-y ma) rtx rty) 18.0))))
              (hash-set (hash-set rr 'responded_sec resp-now?) 'main_hijacked hijacked-now?)]))))

      ;; 4. Axis E: Macro / Worker Scaling / Cross-Resource >=600M Stall / Tech Diversity
      (define live-workers
        (count (lambda (u)
                 (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                      (memq (canary-unit-type u) '(scv probe drone))))
               (canary-world-units w)))
      (define w-tgt (hash-ref tel 'target-workers 0))
      (define ready-ally-bases
        (count (lambda (b)
                 (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                      (>= (canary-bldg-build-progress b) 1.0)
                      (memq (canary-bldg-type b)
                            '(hatchery lair hive command-center orbital-command planetary-fortress nexus))))
               (canary-world-buildings w)))
      (set! peak-workers (max peak-workers live-workers))
      (set! peak-target-workers (max peak-target-workers w-tgt))

      (for ([m (in-list '(4 6 8 10 12 14 16))])
        (define mk (string->symbol (format "m~a" m)))
        (when (and (>= sec-now (* m 60.0)) (not (hash-has-key? worker-checkpoints mk)))
          (hash-set! worker-checkpoints mk live-workers)
          (hash-set! target-worker-checkpoints mk w-tgt)))

      (when (and (>= sec-now 510.0) (= rax-or-gate-at-8m30 0))
        (set! rax-or-gate-at-8m30
              (count (lambda (b)
                       (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                            (memq (canary-bldg-type b) '(barracks barracks-flying gateway warp-gate))))
                     (canary-world-buildings w))))
      (when (and (>= sec-now 600.0) (= rax-or-gate-at-10m00 0))
        (set! rax-or-gate-at-10m00
              (count (lambda (b)
                       (and (= (canary-bldg-owner b) 1) (> (canary-bldg-hp b) 0.0)
                            (memq (canary-bldg-type b) '(barracks barracks-flying gateway warp-gate))))
                     (canary-world-buildings w))))

      (when (eq? eid 'stress_tvp_0ht_colossus_multiprong)
        (define gh-cnt
          (count (lambda (u) (and (= (canary-unit-owner u) 1) (> (canary-unit-hp u) 0.0)
                                  (eq? (canary-unit-type u) 'ghost)))
                 (canary-world-units w)))
        (set! ghost-peak-vs-0ht (max ghost-peak-vs-0ht gh-cnt)))

      ;; Legacy 72-worker clamp diagnostic on >= 4 ready bases past 11:00 with < 175 supply
      (define ally-sup-approx
        (+ live-workers
           (for/sum ([u (in-list ally-combat-units)]) (sim-unit-sup (canary-unit-type u)))))
      (when (and (>= sec-now 660.0) (>= ready-ally-bases 4) (< ally-sup-approx 175.0))
        (set! post11m-4b-ticks (add1 post11m-4b-ticks))
        (when (<= w-tgt 72)
          (set! post11m-cap72-clamped-ticks (add1 post11m-cap72-clamped-ticks))))

      ;; Track camera dwell intervals (ms) between camera jumps
      (when (and fp-res (fairplay-camera-move? (fairplay-step-result-wire-camera-action fp-res)))
        (define dwell-ms (* 1000.0 (- sec-now last-cam-jump-sec)))
        (when (>= dwell-ms 50.0)
          (set! cam-dwells-ms (cons dwell-ms cam-dwells-ms)))
        (set! last-cam-jump-sec sec-now))

      ;; Cross-resource gas-locking-minerals >= 600M stall seconds
      (when (and (>= min-before 600)
                 (< gas-before 120)
                 (< ally-sup-approx 188.0)
                 (not spent-minerals-on-wire?))
        (set! gas-lock-600m-stall-sec (+ gas-lock-600m-stall-sec dt-sec))
        (define pline (hash-ref tel 'priority-log-line ""))
        (define m-sav (and (string? pline) (regexp-match #rx"sav=([a-z0-9-]+)" pline)))
        (define culprit (if m-sav (string->symbol (cadr m-sav)) 'unlogged-idle-or-slot-full))
        (hash-update! gas-lock-culprits culprit (lambda (v) (+ v dt-sec)) 0.0))

      ;; 5. Axis G: Pro Movement & Micro Patterns (Waterfall Blink 3.0s Completion, Pre-Split vs Splash,
      ;;    Melee Surround Wrap Arc, Mutalisk Magic-Box, 1-Tile Wall-Door Hold-Plug Uptime)
      (define sst-now (canary-world-script-state w))

      ;; (G3) Waterfall Cliff Blink 3.0s Squad Completion
      (define blink-log-now (hash-ref sst-now 'w73-cliff-blink-log '()))
      (define cur-blink-len (length blink-log-now))
      (when (> cur-blink-len prev-cliff-blink-log-len)
        (define new-entries (take blink-log-now (- cur-blink-len prev-cliff-blink-log-len)))
        (set! prev-cliff-blink-log-len cur-blink-len)
        (for ([bev (in-list (reverse new-entries))])
          ;; bev = (vector frame tag x0 y0 z0 bx by bz)
          (define btag (vector-ref bev 1))
          (define bx0 (vector-ref bev 2))
          (define by0 (vector-ref bev 3))
          (define bz0 (vector-ref bev 4))
          (define bdest-z (vector-ref bev 7))
          ;; Check if an active 3.0s waterfall window already covers this cliff direction
          (define matching-win
            (findf (lambda (wv)
                     (and (<= (- sec-now (vector-ref wv 0)) 3.0)
                          (< (abs (- (vector-ref wv 1) bdest-z)) 1.2)))
                   active-waterfall-windows))
          (cond
            [matching-win
             (unless (memv btag (vector-ref matching-win 2))
               (vector-set! matching-win 2 (cons btag (vector-ref matching-win 2))))
             (set-add! (vector-ref matching-win 3) btag)]
            [else
             ;; Snapshot nearby Blink Stalkers on starting tier within 11.5t (plus any Stalkers that just blinked this tick)
             (define near-stalker-tags
               (remove-duplicates
                (cons btag
                      (for/list ([au (in-list ally-combat-units)]
                                 #:when (and (eq? (canary-unit-type au) 'stalker)
                                             (<= (dist2 (canary-unit-x au) (canary-unit-y au) bx0 by0) 11.5)))
                        (canary-unit-tag au)))))
             (define cset (mutable-seteqv btag))
             (set! active-waterfall-windows
                   (cons (vector sec-now bdest-z near-stalker-tags cset)
                         active-waterfall-windows))])))
      (when (pair? active-waterfall-windows)
        (define still-active '())
        (for ([wv (in-list active-waterfall-windows)])
          (define w-sec (vector-ref wv 0))
          (define w-dz (vector-ref wv 1))
          (define w-cohort (vector-ref wv 2))
          (define w-cset (vector-ref wv 3))
          (for ([au (in-list ally-combat-units)]
                #:when (and (eq? (canary-unit-type au) 'stalker)
                            (memv (canary-unit-tag au) w-cohort)
                            (< (abs (- (canary-unit-z au) w-dz)) 1.2)))
            (set-add! w-cset (canary-unit-tag au)))
          (if (> (- sec-now w-sec) 3.0)
              (set! completed-waterfall-pcts
                    (cons (min 100.0 (* 100.0 (/ (set-count w-cset) (max 1.0 (exact->inexact (length w-cohort))))))
                          completed-waterfall-pcts))
              (set! still-active (cons wv still-active))))
        (set! active-waterfall-windows (reverse still-active)))

      ;; (G4) Pre-Split Nearest-Neighbor Spacing 8..14t Pre-Contact vs Enemy Splash
      (define enemy-splash-units
        (filter (lambda (eu)
                  (memq (canary-unit-type eu)
                        '(siege-tank-sieged high-templar archon colossus disruptor disruptor-phased
                          lurker-burrowed baneling widow-mine-burrowed thor liberator-ag ravager infestor viper)))
                enemy-combat-units))
      (when (and (pair? enemy-splash-units) (>= (length ally-combat-units) 4))
        (define ma-tags-g
          (if sreg (list->seteqv (squad-registry-tags-for sreg 'main-army)) (seteqv)))
        (define split-squad
          (let ([ms (filter (lambda (u) (set-member? ma-tags-g (canary-unit-tag u))) ally-combat-units)])
            (if (>= (length ms) 4) ms ally-combat-units)))
        (when (>= (length split-squad) 4)
          (define n-sq (exact->inexact (length split-squad)))
          (define scx (/ (for/sum ([u (in-list split-squad)]) (canary-unit-x u)) n-sq))
          (define scy (/ (for/sum ([u (in-list split-squad)]) (canary-unit-y u)) n-sq))
          (define min-sp-d
            (for/fold ([bd 999.0]) ([es (in-list enemy-splash-units)])
              (min bd (dist2 scx scy (canary-unit-x es) (canary-unit-y es)))))
          (when (<= 8.0 min-sp-d 14.5)
            (define mean-nn
              (/ (for/sum ([u (in-list split-squad)])
                   (for/fold ([bn 99.0]) ([v (in-list split-squad)]
                                          #:when (not (= (canary-unit-tag u) (canary-unit-tag v))))
                     (min bn (dist2 (canary-unit-x u) (canary-unit-y u)
                                    (canary-unit-x v) (canary-unit-y v)))))
                 n-sq))
            (set! pre-split-nn-samples (cons mean-nn pre-split-nn-samples)))))

      ;; (G5) Melee 2-Wing Surround Angular Wrap Arc (deg) around Enemy Ground Cluster
      (define ally-melee-units
        (filter (lambda (u)
                  (memq (canary-unit-type u)
                        '(zergling baneling zealot ultralisk dark-templar hellbat)))
                ally-combat-units))
      (define enemy-gnd-combat
        (filter (lambda (eu)
                  (not (memq (canary-unit-type eu)
                             '(medivac viking-fighter liberator banshee battlecruiser raven
                               warp-prism phoenix void-ray oracle carrier tempest mothership
                               mutalisk corruptor brood-lord viper))))
                enemy-combat-units))
      (when (and (>= (length ally-melee-units) 4) (pair? enemy-gnd-combat))
        (define engaged-melee
          (filter (lambda (mu)
                    (for/or ([eu (in-list enemy-gnd-combat)])
                      (<= (dist2 (canary-unit-x mu) (canary-unit-y mu)
                                 (canary-unit-x eu) (canary-unit-y eu))
                          4.8)))
                  ally-melee-units))
        (when (>= (length engaged-melee) 4)
          (define near-es
            (filter (lambda (eu)
                      (for/or ([mu (in-list engaged-melee)])
                        (<= (dist2 (canary-unit-x mu) (canary-unit-y mu)
                                   (canary-unit-x eu) (canary-unit-y eu))
                            5.2)))
                    enemy-gnd-combat))
          (when (pair? near-es)
            (define ne (exact->inexact (length near-es)))
            (define ecx (/ (for/sum ([e (in-list near-es)]) (canary-unit-x e)) ne))
            (define ecy (/ (for/sum ([e (in-list near-es)]) (canary-unit-y e)) ne))
            (define angs
              (sort (for/list ([mu (in-list engaged-melee)])
                      (atan (- (canary-unit-y mu) ecy) (- (canary-unit-x mu) ecx)))
                    <))
            (define two-pi (* 2.0 pi))
            (define max-gap
              (let gloop ([as angs]
                          [best (- (+ (car angs) two-pi) (last angs))])
                (if (null? (cdr as))
                    best
                    (gloop (cdr as) (max best (- (cadr as) (car as)))))))
            (define wrap-deg (max 0.0 (min 360.0 (* (/ 180.0 pi) (- two-pi max-gap)))))
            (set! melee-wrap-arc-samples (cons wrap-deg melee-wrap-arc-samples)))))

      ;; (G6) Mutalisk Magic-Box Spread Events vs Enemy AA Splash
      (define ally-mutas
        (filter (lambda (u) (eq? (canary-unit-type u) 'mutalisk)) ally-combat-units))
      (when (>= (length ally-mutas) 4)
        (define aa-splash-es
          (filter (lambda (eu)
                    (memq (canary-unit-type eu)
                          '(thor thor-ap archon liberator liberator-ag widow-mine-burrowed)))
                  enemy-combat-units))
        (for ([eu (in-list aa-splash-es)])
          (define local-mutas
            (filter (lambda (mu)
                      (<= (dist2 (canary-unit-x mu) (canary-unit-y mu)
                                 (canary-unit-x eu) (canary-unit-y eu))
                          12.5))
                    ally-mutas))
          (when (>= (length local-mutas) 4)
            (define nm (exact->inexact (length local-mutas)))
            (define muta-nn
              (/ (for/sum ([u (in-list local-mutas)])
                   (for/fold ([bn 99.0]) ([v (in-list local-mutas)]
                                          #:when (not (= (canary-unit-tag u) (canary-unit-tag v))))
                     (min bn (dist2 (canary-unit-x u) (canary-unit-y u)
                                    (canary-unit-x v) (canary-unit-y v)))))
                 nm))
            (set! muta-magic-box-nn-samples (cons muta-nn muta-magic-box-nn-samples))
            (when (and (>= muta-nn 1.15)
                       (>= (- sec-now last-muta-magic-box-sec) 6.0))
              (set! muta-magic-box-events (add1 muta-magic-box-events))
              (set! last-muta-magic-box-sec sec-now)))))

      ;; (G8) 1-Tile Natural Wall-Door Hold-Plug Uptime % (matching `resolve-natural-wall-door-xy` 0.45..2.65t gap geometry)
      (when (<= sec-now 540.0)
        (define (wall-bldg-rad bsym)
          (case bsym
            [(pylon supply-depot supply-depot-lowered photon-cannon shield-battery spine-crawler spore-crawler baneling-nest) 1.0]
            [(nexus command-center orbital-command planetary-fortress hatchery lair hive) 2.5]
            [else 1.5]))
        (define nat-wall-bs
          (filter (lambda (b)
                    (and (= (canary-bldg-owner b) 1)
                         (> (canary-bldg-hp b) 0.0)
                         (>= (canary-bldg-build-progress b) 1.0)
                         (not (canary-bldg-flying? b))
                         (memq (canary-bldg-type b)
                               '(pylon gateway warp-gate cybernetics-core forge twilight-council
                                       photon-cannon shield-battery barracks factory bunker
                                       engineering-bay supply-depot supply-depot-lowered
                                       evolution-chamber roach-warren spawning-pool baneling-nest spine-crawler))
                         (<= (dist2 (canary-bldg-x b) (canary-bldg-y b) 56.5 34.5) 16.0)))
                  (canary-world-buildings w)))
        (define door-xy
          (let outer ([rem nat-wall-bs] [best-xy #f] [best-sc 999.0])
            (cond
              [(or (null? rem) (null? (cdr rem))) best-xy]
              [else
               (define b1 (car rem))
               (define r1 (wall-bldg-rad (canary-bldg-type b1)))
               (define-values (nxy nsc)
                 (for/fold ([bxy best-xy] [bsc best-sc]) ([b2 (in-list (cdr rem))])
                   (define r2 (wall-bldg-rad (canary-bldg-type b2)))
                   (define d12 (dist2 (canary-bldg-x b1) (canary-bldg-y b1)
                                      (canary-bldg-x b2) (canary-bldg-y b2)))
                   (define gap (- d12 (+ r1 r2)))
                   (define mx (* 0.5 (+ (canary-bldg-x b1) (canary-bldg-x b2))))
                   (define my (* 0.5 (+ (canary-bldg-y b1) (canary-bldg-y b2))))
                   (if (and (<= 0.45 gap 2.65)
                            (not (for/or ([b3 (in-list nat-wall-bs)])
                                   (and (not (= (canary-bldg-tag b3) (canary-bldg-tag b1)))
                                        (not (= (canary-bldg-tag b3) (canary-bldg-tag b2)))
                                        (not (canary-bldg-lowered? b3))
                                        (<= (dist2 mx my (canary-bldg-x b3) (canary-bldg-y b3)) 1.45)))))
                       (let ([sc (+ (abs (- gap 1.15)) (* 0.08 (dist2 mx my 56.5 34.5)))])
                         (if (< sc bsc) (values (cons mx my) sc) (values bxy bsc)))
                       (values bxy bsc))))
               (outer (cdr rem) nxy nsc)])))
        (define threat-near-nat-ramp?
          (and door-xy
               (for/or ([eu (in-list enemy-gnd-combat)])
                 (<= (dist2 (canary-unit-x eu) (canary-unit-y eu) (car door-xy) (cdr door-xy)) 16.0))))
        (when (and door-xy
                   (or threat-near-nat-ramp?
                       (and (eq? race 'Protoss) (memq erace '(Zerg Protoss)) (<= sec-now 450.0))))
          (set! wall-door-eligible-sec (+ wall-door-eligible-sec dt-sec))
          (define dx0 (car door-xy))
          (define dy0 (cdr door-xy))
          (define plugged-now?
            (or (for/or ([au (in-list ally-combat-units)])
                  (and (<= (dist2 (canary-unit-x au) (canary-unit-y au) dx0 dy0) 2.25)
                       (or (memv (canary-unit-order-ab-id au) '(18 3793))
                           (<= (dist2 (canary-unit-x au) (canary-unit-y au) dx0 dy0) 1.35))))
                (for/or ([b (in-list nat-wall-bs)])
                  (and (eq? (canary-bldg-type b) 'supply-depot)
                       (not (canary-bldg-lowered? b))
                       (<= (dist2 (canary-bldg-x b) (canary-bldg-y b) dx0 dy0) 1.85)))))
          (when plugged-now?
            (set! wall-door-plugged-sec (+ wall-door-plugged-sec dt-sec)))))

      (loop)))

  ;; ---------------------------------------------------------------------------
  ;; End-of-Episode Post-Processing across Axes A..F
  ;; ---------------------------------------------------------------------------

  (define sim-secs (/ (exact->inexact (canary-world-frame w)) SC2-FASTER-FPS))
  (define sim-mins (max 0.1 (/ sim-secs 60.0)))
  (define sst-end (canary-world-script-state w))
  (set! units-recalled (hash-ref sst-end 'units-recalled-saved 0))

  ;; Finalize any still-open 3.0s waterfall cliff-blink windows at episode horizon
  (for ([wv (in-list active-waterfall-windows)])
    (define w-cohort (vector-ref wv 2))
    (define w-cset (vector-ref wv 3))
    (set! completed-waterfall-pcts
          (cons (min 100.0 (* 100.0 (/ (set-count w-cset) (max 1.0 (exact->inexact (length w-cohort))))))
                completed-waterfall-pcts)))
  (define waterfall-events-n (hash-ref sst-end 'w73-waterfall-cliff-blinks 0))
  (define waterfall-comp-pct
    (if (pair? completed-waterfall-pcts)
        (r1 (/ (apply + completed-waterfall-pcts) (exact->inexact (length completed-waterfall-pcts))))
        0.0))
  (define pre-split-mean-nn
    (if (pair? pre-split-nn-samples)
        (r2 (/ (apply + pre-split-nn-samples) (exact->inexact (length pre-split-nn-samples))))
        0.0))
  (define melee-wrap-mean-deg
    (if (pair? melee-wrap-arc-samples)
        (r1 (/ (apply + melee-wrap-arc-samples) (exact->inexact (length melee-wrap-arc-samples))))
        0.0))
  (define melee-wrap-peak-deg
    (if (pair? melee-wrap-arc-samples)
        (r1 (apply max melee-wrap-arc-samples))
        0.0))
  (define wall-door-uptime-pct
    (if (> wall-door-eligible-sec 0.0)
        (r1 (* 100.0 (/ wall-door-plugged-sec wall-door-eligible-sec)))
        0.0))
  (define mode-toggles-ep
    (hasheq 'viking_land_lift (hash-ref sst-end 'w73-mode-viking 0)
            'hellion_hellbat (hash-ref sst-end 'w73-mode-hellbat 0)
            'cyclone_lock_break (hash-ref sst-end 'w73-mode-cyclone 0)
            'liberator_leapfrog (hash-ref sst-end 'w73-mode-liberator 0)
            'tank_unsiege (hash-ref sst-end 'w73-mode-tank-unsiege 0)))

  ;; Cluster simulated combat deaths into engagements (10.0s gap, total value >= 600)
  (define ord-deaths (reverse all-combat-deaths-rev))
  (define sim-engs '())
  (let cloop ([rem ord-deaths] [cur '()] [last-t #f])
    (cond
      [(null? rem)
       (when (pair? cur) (set! sim-engs (cons (reverse cur) sim-engs)))]
      [else
       (define d (car rem))
       (define t (vector-ref d 0))
       (if (or (not last-t) (<= (- t last-t) 10.0))
           (cloop (cdr rem) (cons d cur) t)
           (begin
             (set! sim-engs (cons (reverse cur) sim-engs))
             (cloop (cdr rem) (list d) t)))]))

  (define major-sim-engs
    (filter (lambda (ds)
              (>= (for/sum ([d (in-list ds)]) (vector-ref d 3)) 600.0))
            (reverse sim-engs)))

  (define sim-trade-ratios '())
  (define sim-losing-retentions '())
  (for ([ds (in-list major-sim-engs)])
    (define my-lost (for/sum ([d (in-list ds)] #:when (= (vector-ref d 1) 1)) (vector-ref d 3)))
    (define op-lost (for/sum ([d (in-list ds)] #:when (= (vector-ref d 1) 2)) (vector-ref d 3)))
    (define tr (/ op-lost (max 50.0 my-lost)))
    (set! sim-trade-ratios (cons tr sim-trade-ratios))
    (when (and (>= my-lost 300.0) (< tr 0.75))
      (define est-pre (max my-lost (+ my-lost 600.0)))
      (set! sim-losing-retentions (cons (* 100.0 (/ (- est-pre my-lost) est-pre)) sim-losing-retentions))))

  ;; Axis F: Fairplay Audit
  (define trace-evs
    (controller-step-results->trace-events
     (reverse (canary-world-trace-step-results w))
     #:initial-cam-xy '(32.5 . 32.5)))
  (define fp-audit
    (audit-event-trace-fairplay
     trace-evs
     (canary-world-frame w)
     #:initial-cam-xy '(32.5 . 32.5)
     #:worker-tags (canary-world-worker-tags-seen w)
     #:non-combat-tags (canary-world-non-combat-tags-seen w)
     #:mineral-tags (canary-world-mineral-tags-set w)
     #:player-th-coords (canary-world-own-th-coords-seen w)
     #:enemy-th-coords (canary-world-enemy-th-coords-seen w)
     #:combat-army-count (canary-world-peak-combat-cnt w)
     #:combat-count-timeline (reverse (canary-world-combat-tl-rev w))
     #:min-fixation-dt 4
     #:strict-bot? #t))
  (define fp-m (hash-ref fp-audit 'metrics (hasheq)))

  ;; Axis D: Per-caster summary
  (define cdeaths (reverse caster-deaths-rev))
  (define caster-ep-summary
    (for/hasheq ([ccls (in-list ALL-CASTER-SYMS)])
      (define born-n
        (for/sum ([(_ cv) (in-hash caster-tag-state)] #:when (eq? (vector-ref cv 0) ccls)) 1))
      (define tot-casts
        (for/sum ([(_ cv) (in-hash caster-tag-state)] #:when (eq? (vector-ref cv 0) ccls)) (vector-ref cv 3)))
      (define ds (filter (lambda (v) (eq? (vector-ref v 0) ccls)) cdeaths))
      (define died-n (length ds))
      (define died-ge75e
        (if (memq ccls '(Disruptor Ravager))
            (count (lambda (v) (and (= (vector-ref v 2) 0)
                                    (>= (vector-ref v 3) (if (eq? ccls 'Disruptor) 21.4 7.0))))
                   ds)
            (count (lambda (v) (>= (vector-ref v 1) 75.0)) ds)))
      (values ccls
              (hasheq 'born born-n
                      'died died-n
                      'casts tot-casts
                      'casts_per_10m (r2 (* 10.0 (/ tot-casts sim-mins)))
                      'died_ge75e died-ge75e))))

  ;; Axis E: Roach+Ravager gas drain share
  (define prod (canary-world-produced-counts w))
  (define roach-gas (* 25 (hash-ref prod 'roach 0)))
  (define ravager-gas (* 75 (hash-ref prod 'ravager 0)))
  (define total-zerg-unit-gas
    (if (not (eq? race 'Zerg))
        0
        (+ roach-gas ravager-gas
           (* 25 (canary-world-banelings-morphed w))
           (* 50 (hash-ref prod 'hydralisk 0))
           (* 100 (hash-ref prod 'lurker 0))
           (* 100 (hash-ref prod 'mutalisk 0))
           (* 100 (hash-ref prod 'corruptor 0))
           (* 150 (hash-ref prod 'infestor 0))
           (* 200 (hash-ref prod 'viper 0))
           (* 200 (hash-ref prod 'ultralisk 0))
           (* 150 (hash-ref prod 'brood-lord 0)))))
  (define rr-gas-share-pct
    (if (> total-zerg-unit-gas 0)
        (r1 (* 100.0 (/ (+ roach-gas ravager-gas) (exact->inexact total-zerg-unit-gas))))
        0.0))

  ;; Raid rotation latency & main-army hijack summary
  (define raids (unbox raid-tracker-box))
  (define raid-lats
    (filter-map (lambda (rr)
                  (define rs (hash-ref rr 'responded_sec))
                  (and rs (r1 (- rs (hash-ref rr 'spawn_sec)))))
                raids))
  (define small-raids (filter (lambda (rr) (hash-ref rr 'small_poke)) raids))
  (define hijacked-raids (count (lambda (rr) (hash-ref rr 'main_hijacked)) small-raids))

  (define tot-dwell (max 1.0 (+ dwell-commit-sec dwell-standoff-sec dwell-retreat-sec)))
  (define drip-pct
    (if (> (canary-world-total-combat-deaths w) 0)
        (r1 (* 100.0 (/ (canary-world-drip-feed-deaths w)
                        (exact->inexact (canary-world-total-combat-deaths w)))))
        0.0))
  (define elapsed-ms (r1 (- (current-inexact-monotonic-milliseconds) wall-t0)))

  (hasheq
   'episode_id (symbol->string eid)
   'category (symbol->string (sim-episode-spec-category spec))
   'description (sim-episode-spec-description spec)
   'race (symbol->string race)
   'enemy_race (symbol->string erace)
   'matchup (format "~av~a" (substring (symbol->string race) 0 1) (substring (symbol->string erace) 0 1))
   'simulated_sec (r1 sim-secs)
   'wall_elapsed_ms elapsed-ms
   'axis_A_engage_retreat_recall
   (hasheq 'commit_dwell_pct (r1 (* 100.0 (/ dwell-commit-sec tot-dwell)))
           'standoff_dwell_pct (r1 (* 100.0 (/ dwell-standoff-sec tot-dwell)))
           'retreat_dwell_pct (r1 (* 100.0 (/ dwell-retreat-sec tot-dwell)))
           'chatter_flips_per_min (r2 (/ posture-flips (max 1.0 sim-mins)))
           'neg_slope_breakoff_latencies_sec (map r2 (reverse breakoff-latencies))
           'engagements_n (length major-sim-engs)
           'trade_lt_050_pct (r1 (* 100.0 (/ (count (lambda (x) (< x 0.50)) sim-trade-ratios)
                                             (max 1 (length sim-trade-ratios)))))
           'trade_ratios (map r2 sim-trade-ratios)
           'losing_retentions_pct (map r1 sim-losing-retentions)
           'recall_casts recall-casts
           'units_recalled units-recalled
           'iql_arbiter_modes (for/hasheq ([(k v) (in-hash iql-mode-counts)]) (values k v)))
   'axis_B_staging_cohesion
   (hasheq 'first_contact_cohesion_10t_pct (map r1 (reverse first-contact-cohesions))
           'first_contact_p80_spread_tiles (map r1 (reverse first-contact-p80-spreads))
           'vanguard_to_reinforce_gap_tiles (map r1 (reverse vanguard-reinf-gaps))
           'siege_standoff_clearance_tiles (map r1 (reverse siege-standoff-clearances))
           'drip_feed_death_pct drip-pct
           'total_combat_deaths (canary-world-total-combat-deaths w))
   'axis_C_multiprong_rotation
   (hasheq 'cg2_cg3_duty_cycle_pct (if (> post4m-sec 0.0) (r1 (* 100.0 (/ cg23-active-sec post4m-sec))) 0.0)
           'raid_rotation_latencies_sec raid-lats
           'small_raids_n (length small-raids)
           'main_army_hijacks_n hijacked-raids
           'main_army_hijack_pct (r1 (* 100.0 (/ hijacked-raids (max 1 (length small-raids)))))
           'enemy_workers_killed_pre10m enemy-workers-killed-pre10m
           'enemy_workers_killed_total enemy-workers-killed-total
           'own_workers_lost_total own-workers-lost-total)
   'axis_D_spellcasting_starvation
   (hasheq 'wire_spell_counts (for/hasheq ([(k v) (in-hash spell-wire-counts)]) (values k v))
           'wire_spell_casts_per_10m
           (for/hasheq ([(k v) (in-hash spell-wire-counts)])
             (values k (r2 (* 10.0 (/ v sim-mins)))))
           'casters caster-ep-summary)
   'axis_E_macro_escrow_starvation
   (hasheq 'peak_workers peak-workers
           'peak_target_workers peak-target-workers
           'workers_by_min worker-checkpoints
           'target_workers_by_min target-worker-checkpoints
           'post11m_4b_cap72_clamped_pct (if (> post11m-4b-ticks 0)
                                             (r1 (* 100.0 (/ post11m-cap72-clamped-ticks (exact->inexact post11m-4b-ticks))))
                                             0.0)
           'gas_locking_minerals_ge600m_stall_sec (r1 gas-lock-600m-stall-sec)
           'gas_lock_culprits_sec (for/hasheq ([(k v) (in-hash gas-lock-culprits)]) (values k (r1 v)))
           'roach_ravager_gas_drain_share_pct rr-gas-share-pct
           'rax_or_gate_8m30 rax-or-gate-at-8m30
           'rax_or_gate_10m00 rax-or-gate-at-10m00
           'ghost_peak_vs_0ht ghost-peak-vs-0ht
           'final_minerals (canary-world-minerals w)
           'final_gas (canary-world-gas w)
           'distinct_units_produced_n (hash-count prod)
           'distinct_upgrades_researched_n (length (remove-duplicates (canary-world-researched-upgrades w)))
           'produced_units (for/hasheq ([(k v) (in-hash prod)]) (values k v))
           'researched_upgrades (map symbol->string (reverse (canary-world-researched-upgrades w))))
   'axis_F_fairplay_coupling
   (hasheq 'fp_pass (and (hash-ref fp-audit 'pass #f)
                         (= (canary-world-fixation-4f-violations w) 0)
                         (= (canary-world-offscreen-28x22-violations w) 0))
           'mean_apm (r1 (hash-ref fp-m 'mean_apm 0.0))
           'peak_60s_apm (r1 (hash-ref fp-m 'peak_60s_apm 0.0))
           'mean_epm (r1 (hash-ref fp-m 'mean_epm 0.0))
           'mean_spm (r1 (hash-ref fp-m 'mean_spm 0.0))
           'peak_60s_spm (r1 (hash-ref fp-m 'peak_60s_spm 0.0))
           'mean_camera_dwell_ms (if (pair? cam-dwells-ms)
                                     (r1 (/ (apply + cam-dwells-ms) (exact->inexact (length cam-dwells-ms))))
                                     (r1 (/ 60000.0 (max 1.0 (hash-ref fp-m 'mean_spm 24.0)))))
           'short_dwell_violations (hash-ref fp-m 'short_dwell_violations 0)
           'fp8_combat_batch_size (r2 (hash-ref fp-m 'avg_combat_batch_tags 0.0))
           'fp8_combat_batch_ge_4_ok (>= (hash-ref fp-m 'avg_combat_batch_tags 0.0) 4.0)
           'fp8_single_unit_share_pct (r2 (hash-ref fp-m 'single_unit_combat_pct 0.0))
           'fixation_4f_violations (canary-world-fixation-4f-violations w)
           'offscreen_28x22_violations (canary-world-offscreen-28x22-violations w))
   'axis_G_pro_movement_micro
   (hasheq 'terrain_profile (symbol->string (canary-world-terrain-profile w))
           'transport_juggle_pickups (hash-ref sst-end 'w73-transport-juggle-pickups 0)
           'juggle_hp_saved (r1 (hash-ref sst-end 'w73-juggle-hp-saved 0.0))
           'cliff_elevator_units_ferried (hash-ref sst-end 'w73-cliff-elevator-ferried 0)
           'waterfall_cliff_blink_events waterfall-events-n
           'waterfall_uphill_blinks (hash-ref sst-end 'w73-uphill-waterfall-blinks 0)
           'waterfall_downhill_blinks (hash-ref sst-end 'w73-downhill-escape-blinks 0)
           'waterfall_squad_completion_pct waterfall-comp-pct
           'pre_split_splash_mean_nn_dist pre-split-mean-nn
           'pre_split_splash_samples_n (length pre-split-nn-samples)
           'melee_surround_wrap_arc_deg melee-wrap-mean-deg
           'melee_surround_peak_wrap_arc_deg melee-wrap-peak-deg
           'melee_surround_samples_n (length melee-wrap-arc-samples)
           'muta_magic_box_spread_events muta-magic-box-events
           'muta_magic_box_mean_nn_dist (if (pair? muta-magic-box-nn-samples)
                                            (r2 (/ (apply + muta-magic-box-nn-samples)
                                                   (exact->inexact (length muta-magic-box-nn-samples))))
                                            0.0)
           'burrow_saves_and_dodges (hash-ref sst-end 'w73-burrow-saves-and-dodges 0)
           'burrow_hp_regenerated (r1 (hash-ref sst-end 'w73-burrow-hp-regenerated 0.0))
           'nydus_units_unloaded (hash-ref sst-end 'w73-nydus-units-unloaded 0)
           'wall_door_hold_plug_uptime_pct wall-door-uptime-pct
           'wall_door_eligible_sec (r1 wall-door-eligible-sec)
           'unit_mode_toggles_by_kind mode-toggles-ep)))

;; -----------------------------------------------------------------------------
;; Episode Selection, Bounded Worker-Pool Execution & 6-Axis Summary Printer
;; -----------------------------------------------------------------------------

(define (parse-selected-episodes episodes-arg)
  (define trimmed (string-trim episodes-arg))
  (cond
    [(or (string=? trimmed "") (string-ci=? trimmed "all"))
     EPISODE-MATRIX]
    [else
     (define requested
       (for/list ([tok (in-list (string-split trimmed ","))]
                  #:when (not (string=? (string-trim tok) "")))
         (string->symbol (string-trim tok))))
     (when (null? requested)
       (error 'fullstack-pro-histogram-sim "No episode IDs provided in --episodes ~s" episodes-arg))
     (for/list ([eid (in-list requested)])
       (or (findf (lambda (sp) (eq? (sim-episode-spec-id sp) eid)) EPISODE-MATRIX)
           (error 'fullstack-pro-histogram-sim
                  "Unknown episode ID '~a'. Available IDs: ~a"
                  eid
                  (string-join (map (lambda (s) (symbol->string (sim-episode-spec-id s))) EPISODE-MATRIX) ", "))))]))

(define (run-episodes-with-worker-pool selected-specs max-workers)
  (define n-eps (length selected-specs))
  (define eff-workers (max 1 (min max-workers n-eps)))
  (cond
    [(or (= n-eps 1) (= eff-workers 1))
     (for/list ([sp (in-list selected-specs)])
       (run-single-episode sp))]
    [else
     (define racket-bin (or (find-executable-path "racket") (string->path "/usr/bin/racket")))
     (define self-str (path->string SELF-MODULE-PATH))
     (define tmp-base (string->path (or (getenv "TMPDIR") "/tmp")))
     (define tmp-dir (make-temporary-directory "mothman-pro-hist-sim-~a" #:base-dir tmp-base))
     (dynamic-wind
       void
       (lambda ()
         (define results-ht (make-hasheq))
         (define queue selected-specs)
         (define active '())
         (define (reap-one! item)
           (match-define (list sp out-j proc stdout stderr) item)
           (define _out-str (port->string stdout))
           (define err-str (port->string stderr))
           (close-input-port stdout)
           (close-input-port stderr)
           (subprocess-wait proc)
           (unless (zero? (subprocess-status proc))
             (error 'fullstack-pro-histogram-sim
                    "Child episode ~a failed (rc=~a):\n~a"
                    (sim-episode-spec-id sp) (subprocess-status proc) err-str))
           (hash-set! results-ht (sim-episode-spec-id sp)
                      (call-with-input-file out-j read-json)))
         (let pool-loop ()
           (when (and (< (length active) eff-workers) (pair? queue))
             (define sp (car queue))
             (set! queue (cdr queue))
             (define eid-str (symbol->string (sim-episode-spec-id sp)))
             (define out-j (path->string (build-path tmp-dir (format "~a.json" eid-str))))
             ;; Parent process already compiled up-to-date .zo files in PLTCOMPILEDROOTS; skip redundant 20-way -y cm lock contention
             (define-values (proc stdout stdin stderr)
               (subprocess #f #f #f racket-bin self-str "--worker" eid-str out-j))
             (close-output-port stdin)
             (set! active (append active (list (list sp out-j proc stdout stderr))))
             (pool-loop))
           (when (pair? active)
             ;; Wait until any active child finishes, or reap head if sync returns immediately
             (define finished
               (or (apply sync/timeout 0.05
                          (map (lambda (it) (wrap-evt (third it) (lambda (_) it))) active))
                   (let ([done-it (apply sync (map (lambda (it) (wrap-evt (third it) (lambda (_) it))) active))])
                     done-it)))
             (set! active (remq finished active))
             (reap-one! finished)
             (pool-loop)))
         (for/list ([sp (in-list selected-specs)])
           (hash-ref results-ht (sim-episode-spec-id sp))))
       (lambda ()
         (when (directory-exists? tmp-dir)
           (delete-directory/files tmp-dir #:must-exist? #f))))]))

(define (print-7axis-summary payload out-path)
  (define s (or (hash-ref payload 'fullstack_sim_7axis_summary #f)
                (hash-ref payload 'fullstack_sim_6axis_summary)))
  (define axA (hash-ref s 'axis_A_engage_retreat_recall))
  (define axB (hash-ref s 'axis_B_staging_cohesion))
  (define axC (hash-ref s 'axis_C_multiprong_rotation))
  (define axD (hash-ref s 'axis_D_spellcasting_starvation))
  (define axE (hash-ref s 'axis_E_macro_escrow_starvation))
  (define axF (hash-ref s 'axis_F_fairplay_coupling))
  (define axG (hash-ref s 'axis_G_pro_movement_micro (hasheq)))
  (printf "=== Full-Stack 7-Axis Pro-Histogram Summary (~a episodes, ~am sim, ~as wall) ===\n"
          (hash-ref payload 'episodes_count)
          (hash-ref payload 'total_simulated_minutes)
          (hash-ref payload 'wall_clock_elapsed_sec))
  (printf "[Axis A: Engage / Standoff / Retreat / Recall]\n")
  (printf "  trade<0.50x=~a%  trade_p50=~a  breakoff_lat_p50=~as  retention_p50=~a%  recalls=~a (saved=~a)  chatter_p50=~a/m\n"
          (hash-ref axA 'trade_lt_050_pct)
          (hash-ref (hash-ref axA 'trade_ratio) 'p50)
          (hash-ref (hash-ref axA 'neg_slope_breakoff_latency_sec) 'p50)
          (hash-ref (hash-ref axA 'losing_retention_pct) 'p50)
          (hash-ref axA 'total_recall_casts)
          (hash-ref axA 'total_units_recalled)
          (hash-ref (hash-ref axA 'chatter_flips_per_min) 'p50))
  (printf "[Axis B: Staging, Wave Muster & Reinforcement Link-Up]\n")
  (printf "  first_contact_10t_cohesion_p50=~a%  vanguard_reinf_gap_p50=~at  siege_standoff_p50=~at  drip_feed_p50=~a%\n"
          (hash-ref (hash-ref axB 'first_contact_cohesion_10t_pct) 'p50)
          (hash-ref (hash-ref axB 'vanguard_to_reinforce_gap_tiles) 'p50)
          (hash-ref (hash-ref axB 'siege_standoff_clearance_tiles) 'p50)
          (hash-ref (hash-ref axB 'drip_feed_death_pct) 'p50))
  (printf "[Axis C: Multi-Prong Rotation]\n")
  (printf "  cg2_cg3_duty_p50=~a%  raid_rot_lat_p50=~as  pre10m_worker_kills_p50=~a  main_army_hijack=~a% (~a/~a)\n"
          (hash-ref (hash-ref axC 'cg2_cg3_duty_cycle_pct) 'p50)
          (hash-ref (hash-ref axC 'raid_rotation_latency_sec) 'p50)
          (hash-ref (hash-ref axC 'enemy_workers_killed_pre10m) 'p50)
          (hash-ref axC 'main_army_hijack_rate_pct)
          (hash-ref axC 'main_army_hijacks_total)
          (hash-ref axC 'small_raids_total))
  (printf "[Axis D: Spellcasting & Died-With->=75e Starvation]\n")
  (printf "  active_race_dead_spells=~s\n" (hash-ref axD 'zero_cast_dead_abilities_active_races))
  (for ([ccls (in-list ALL-CASTER-SYMS)])
    (define ch (hash-ref (hash-ref axD 'casters) ccls (hasheq)))
    (when (> (hash-ref ch 'born_total 0) 0)
      (printf "  ~a: born=~a died=~a casts=~a (~a/10m) died>=75e=~a (~a%)\n"
              ccls
              (hash-ref ch 'born_total 0)
              (hash-ref ch 'died_total 0)
              (hash-ref ch 'casts_total 0)
              (hash-ref ch 'casts_per_10m 0)
              (hash-ref ch 'died_ge75e_n 0)
              (hash-ref ch 'died_ge75e_pct_of_deaths 0.0))))
  (printf "[Axis E: Macro / Goal-Cortex / Escrow Starvation]\n")
  (printf "  peak_workers_p50/max=~a/~a  target_workers_max=~a (>72 eps=~a)  stall>=600M_p50/max=~a/~as  zerg_RR_gas_p50=~a%  distinct_units=~a  distinct_upgs=~a\n"
          (hash-ref (hash-ref axE 'peak_workers) 'p50)
          (hash-ref (hash-ref axE 'peak_workers) 'max)
          (hash-ref axE 'max_target_worker_across_episodes)
          (hash-ref axE 'episodes_target_workers_gt72)
          (hash-ref (hash-ref axE 'gas_locking_minerals_ge600m_stall_sec) 'p50)
          (hash-ref (hash-ref axE 'gas_locking_minerals_ge600m_stall_sec) 'max)
          (hash-ref (hash-ref axE 'zerg_roach_ravager_gas_drain_share_pct) 'p50)
          (hash-ref axE 'distinct_produced_unit_types_total)
          (hash-ref axE 'distinct_researched_upgrades_total))
  (printf "[Axis F: Human Fair-Play Coupling]\n")
  (printf "  FP1..FP8_pass=~a/~a  mean_apm_p50=~a  mean_spm_p50=~a  cam_dwell_p50=~ams  combat_batch_p50=~a (min=~a)\n"
          (hash-ref axF 'fp_pass_episodes)
          (hash-ref axF 'fp_total_episodes)
          (hash-ref (hash-ref axF 'mean_apm) 'p50)
          (hash-ref (hash-ref axF 'mean_spm) 'p50)
          (hash-ref (hash-ref axF 'mean_camera_dwell_ms) 'p50)
          (hash-ref (hash-ref axF 'fp8_combat_batch_size) 'p50)
          (hash-ref (hash-ref axF 'fp8_combat_batch_size) 'min))
  (printf "[Axis G: Pro Movement & Micro Patterns (3-Tier Cliff/Ramp/Door)]\n")
  (define mtog (hash-ref axG 'unit_mode_toggles_by_kind (hasheq)))
  (printf "  juggle_pickups=~a (hp_saved=~a)  cliff_elevator_ferried=~a  waterfall_blinks=~a (comp_p50=~a%)\n"
          (hash-ref axG 'transport_juggle_pickups 0)
          (hash-ref axG 'juggle_hp_saved 0.0)
          (hash-ref axG 'cliff_elevator_units_ferried 0)
          (hash-ref axG 'waterfall_cliff_blink_events 0)
          (hash-ref (hash-ref axG 'waterfall_squad_completion_pct (hasheq 'p50 0.0)) 'p50 0.0))
  (printf "  pre_split_nn_p50=~at  melee_wrap_p50/max=~a/~adeg  muta_magic_box=~a  burrow_saves=~a  nydus_unloaded=~a  wall_door_uptime_p50=~a%\n"
          (hash-ref (hash-ref axG 'pre_split_splash_mean_nn_dist (hasheq 'p50 0.0)) 'p50 0.0)
          (hash-ref (hash-ref axG 'melee_surround_wrap_arc_deg (hasheq 'p50 0.0)) 'p50 0.0)
          (hash-ref (hash-ref axG 'melee_surround_wrap_arc_deg (hasheq 'max 0.0)) 'max 0.0)
          (hash-ref axG 'muta_magic_box_spread_events 0)
          (hash-ref axG 'burrow_saves_and_dodges 0)
          (hash-ref axG 'nydus_units_unloaded 0)
          (hash-ref (hash-ref axG 'wall_door_hold_plug_uptime_pct (hasheq 'p50 0.0)) 'p50 0.0))
  (printf "  mode_toggles: viking=~a hellbat=~a cyclone=~a liberator=~a tank_unsiege=~a\n"
          (hash-ref mtog 'viking_land_lift 0)
          (hash-ref mtog 'hellion_hellbat 0)
          (hash-ref mtog 'cyclone_lock_break 0)
          (hash-ref mtog 'liberator_leapfrog 0)
          (hash-ref mtog 'tank_unsiege 0))
  (printf "JSON written to: ~a\n" out-path)
  (flush-output))

(define (run-orchestrator! #:episodes-arg episodes-arg
                           #:workers-arg workers-arg
                           #:json-out json-out
                           #:summary? summary?)
  (define t0 (current-inexact-monotonic-milliseconds))
  (define selected-specs (parse-selected-episodes episodes-arg))
  (define max-workers
    (if (and workers-arg (> workers-arg 0))
        workers-arg
        (max 1 (min (processor-count) (length selected-specs)))))
  (define episodes (run-episodes-with-worker-pool selected-specs max-workers))
  (define wall-sec (r2 (/ (- (current-inexact-monotonic-milliseconds) t0) 1000.0)))
  (define total-sim-mins
    (max 0.1 (r1 (/ (for/sum ([e (in-list episodes)]) (hash-ref e 'simulated_sec)) 60.0))))

  (define (ep-axis ep k)
    (or (hash-ref ep k #f)
        (hash-ref ep (string->symbol (symbol->string k)) (hasheq))))
  (define (href h k [d 0])
    (hash-ref h k (lambda () (hash-ref h (string->symbol (symbol->string k)) d))))

  ;; Axis A aggregates
  (define commit-dwells (map (lambda (e) (href (ep-axis e 'axis_A_engage_retreat_recall) 'commit_dwell_pct)) episodes))
  (define standoff-dwells (map (lambda (e) (href (ep-axis e 'axis_A_engage_retreat_recall) 'standoff_dwell_pct)) episodes))
  (define retreat-dwells (map (lambda (e) (href (ep-axis e 'axis_A_engage_retreat_recall) 'retreat_dwell_pct)) episodes))
  (define chatter-rates (map (lambda (e) (href (ep-axis e 'axis_A_engage_retreat_recall) 'chatter_flips_per_min)) episodes))
  (define breakoff-lats (append-map (lambda (e) (href (ep-axis e 'axis_A_engage_retreat_recall) 'neg_slope_breakoff_latencies_sec '())) episodes))
  (define all-trades (append-map (lambda (e) (href (ep-axis e 'axis_A_engage_retreat_recall) 'trade_ratios '())) episodes))
  (define losing-rets (append-map (lambda (e) (href (ep-axis e 'axis_A_engage_retreat_recall) 'losing_retentions_pct '())) episodes))
  (define tot-recalls (for/sum ([e (in-list episodes)]) (href (ep-axis e 'axis_A_engage_retreat_recall) 'recall_casts 0)))
  (define tot-units-recalled (for/sum ([e (in-list episodes)]) (href (ep-axis e 'axis_A_engage_retreat_recall) 'units_recalled 0)))

  ;; Axis B aggregates
  (define fc-cohesions (append-map (lambda (e) (href (ep-axis e 'axis_B_staging_cohesion) 'first_contact_cohesion_10t_pct '())) episodes))
  (define fc-spreads (append-map (lambda (e) (href (ep-axis e 'axis_B_staging_cohesion) 'first_contact_p80_spread_tiles '())) episodes))
  (define vg-reinf-gaps (append-map (lambda (e) (href (ep-axis e 'axis_B_staging_cohesion) 'vanguard_to_reinforce_gap_tiles '())) episodes))
  (define siege-clearances (append-map (lambda (e) (href (ep-axis e 'axis_B_staging_cohesion) 'siege_standoff_clearance_tiles '())) episodes))
  (define drip-pcts (map (lambda (e) (href (ep-axis e 'axis_B_staging_cohesion) 'drip_feed_death_pct 0.0)) episodes))

  ;; Axis C aggregates
  (define cg23-duties (map (lambda (e) (href (ep-axis e 'axis_C_multiprong_rotation) 'cg2_cg3_duty_cycle_pct 0.0)) episodes))
  (define raid-rot-lats (append-map (lambda (e) (href (ep-axis e 'axis_C_multiprong_rotation) 'raid_rotation_latencies_sec '())) episodes))
  (define tot-small-raids (for/sum ([e (in-list episodes)]) (href (ep-axis e 'axis_C_multiprong_rotation) 'small_raids_n 0)))
  (define tot-hijacks (for/sum ([e (in-list episodes)]) (href (ep-axis e 'axis_C_multiprong_rotation) 'main_army_hijacks_n 0)))
  (define wk-pre10m (map (lambda (e) (href (ep-axis e 'axis_C_multiprong_rotation) 'enemy_workers_killed_pre10m 0)) episodes))

  ;; Axis D aggregates
  (define active-races
    (list->seteq (map (lambda (sp) (sim-episode-spec-race sp)) selected-specs)))
  (define sim-spell-totals (make-hasheq))
  (for ([sp (in-list ALL-TRACKED-SPELLS)]) (hash-set! sim-spell-totals sp 0))
  (for ([e (in-list episodes)])
    (for ([(sp cnt) (in-hash (href (ep-axis e 'axis_D_spellcasting_starvation) 'wire_spell_counts (hasheq)))])
      (define sp-sym (if (symbol? sp) sp (string->symbol (format "~a" sp))))
      (hash-update! sim-spell-totals sp-sym (lambda (v) (+ v cnt)) 0)))

  (define sim-spell-per-10m
    (for/hasheq ([(sp cnt) (in-hash sim-spell-totals)])
      (values sp (r2 (* 10.0 (/ cnt total-sim-mins))))))

  (define zero-cast-dead-abilities
    (map symbol->string
         (filter (lambda (sp) (= (hash-ref sim-spell-totals sp 0) 0))
                 ALL-TRACKED-SPELLS)))
  (define zero-cast-active-races
    (map symbol->string
         (filter (lambda (sp)
                   (define ccls (hash-ref SPELL->CASTER sp #f))
                   (define crace (and ccls (hash-ref CASTER->RACE ccls #f)))
                   (and crace
                        (set-member? active-races crace)
                        (= (hash-ref sim-spell-totals sp 0) 0)))
                 ALL-TRACKED-SPELLS)))

  (define sim-casters-agg
    (for/hasheq ([ccls (in-list ALL-CASTER-SYMS)])
      (define crace (hash-ref CASTER->RACE ccls 'Unknown))
      (define race-mins
        (max 0.1
             (/ (for/sum ([e (in-list episodes)]
                          #:when (string=? (href e 'race "") (symbol->string crace)))
                  (href e 'simulated_sec 0.0))
                60.0)))
      (define b-tot (for/sum ([e (in-list episodes)])
                      (href (href (href (ep-axis e 'axis_D_spellcasting_starvation) 'casters (hasheq)) ccls (hasheq)) 'born 0)))
      (define d-tot (for/sum ([e (in-list episodes)])
                      (href (href (href (ep-axis e 'axis_D_spellcasting_starvation) 'casters (hasheq)) ccls (hasheq)) 'died 0)))
      (define c-tot (for/sum ([e (in-list episodes)])
                      (href (href (href (ep-axis e 'axis_D_spellcasting_starvation) 'casters (hasheq)) ccls (hasheq)) 'casts 0)))
      (define e75-tot (for/sum ([e (in-list episodes)])
                        (href (href (href (ep-axis e 'axis_D_spellcasting_starvation) 'casters (hasheq)) ccls (hasheq)) 'died_ge75e 0)))
      (values ccls
              (hasheq 'born_total b-tot
                      'died_total d-tot
                      'casts_total c-tot
                      'casts_per_10m (r2 (* 10.0 (/ c-tot race-mins)))
                      'casts_per_born (r2 (/ c-tot (max 1.0 (exact->inexact b-tot))))
                      'died_ge75e_n e75-tot
                      'died_ge75e_pct_of_deaths (r1 (* 100.0 (/ e75-tot (max 1.0 (exact->inexact d-tot)))))))))

  ;; Axis E aggregates
  (define peak-ws (map (lambda (e) (href (ep-axis e 'axis_E_macro_escrow_starvation) 'peak_workers 0)) episodes))
  (define peak-tws (map (lambda (e) (href (ep-axis e 'axis_E_macro_escrow_starvation) 'peak_target_workers 0)) episodes))
  (define stall-600m-secs (map (lambda (e) (href (ep-axis e 'axis_E_macro_escrow_starvation) 'gas_locking_minerals_ge600m_stall_sec 0.0)) episodes))
  (define zerg-eps (filter (lambda (e) (string=? (href e 'race "") "Zerg")) episodes))
  (define rr-shares (map (lambda (e) (href (ep-axis e 'axis_E_macro_escrow_starvation) 'roach_ravager_gas_drain_share_pct 0.0)) zerg-eps))
  (define culprit-totals (make-hasheq))
  (define distinct-units-set (mutable-seteq))
  (define distinct-upgs-set (mutable-set))
  (for ([e (in-list episodes)])
    (define axE (ep-axis e 'axis_E_macro_escrow_starvation))
    (for ([(k v) (in-hash (href axE 'gas_lock_culprits_sec (hasheq)))])
      (hash-update! culprit-totals k (lambda (old) (r1 (+ old v))) 0.0))
    (for ([(u cnt) (in-hash (href axE 'produced_units (hasheq)))])
      (when (> cnt 0)
        (set-add! distinct-units-set (if (symbol? u) u (string->symbol (format "~a" u))))))
    (for ([upg (in-list (href axE 'researched_upgrades '()))])
      (set-add! distinct-upgs-set (format "~a" upg))))

  (define CANDIDATE-TECH-UNITS
    '(nydus-network nydus-worm overlord-transport swarm-host mutalisk
      mothership dark-templar phoenix carrier
      banshee cyclone battlecruiser))
  (define zero-produced-units
    (map symbol->string
         (filter (lambda (u) (not (set-member? distinct-units-set u)))
                 CANDIDATE-TECH-UNITS)))

  (define hyper-macro-eps
    (filter (lambda (e)
              (member (href e 'episode_id "")
                      '("stress_zvp_5base_hyper_macro" "stress_pvz_5base_hyper_macro")))
            episodes))
  (define zero-hard72-on-5base?
    (if (null? hyper-macro-eps)
        (> (apply max (cons 0 peak-tws)) 72)
        (for/and ([e (in-list hyper-macro-eps)])
          (> (href (ep-axis e 'axis_E_macro_escrow_starvation) 'peak_target_workers 0) 72))))

  ;; Axis F aggregates
  (define apms (map (lambda (e) (href (ep-axis e 'axis_F_fairplay_coupling) 'mean_apm 0.0)) episodes))
  (define spms (map (lambda (e) (href (ep-axis e 'axis_F_fairplay_coupling) 'mean_spm 0.0)) episodes))
  (define dwells (map (lambda (e) (href (ep-axis e 'axis_F_fairplay_coupling) 'mean_camera_dwell_ms 0.0)) episodes))
  (define batches (map (lambda (e) (href (ep-axis e 'axis_F_fairplay_coupling) 'fp8_combat_batch_size 0.0)) episodes))
  (define fp-pass-cnt (count (lambda (e) (href (ep-axis e 'axis_F_fairplay_coupling) 'fp_pass #f)) episodes))
  (define fp8-ge4-cnt (count (lambda (b) (>= b 4.0)) batches))

  ;; Axis G aggregates
  (define tot-juggle-pickups
    (for/sum ([e (in-list episodes)])
      (href (ep-axis e 'axis_G_pro_movement_micro) 'transport_juggle_pickups 0)))
  (define tot-juggle-hp-saved
    (r1 (for/sum ([e (in-list episodes)])
          (href (ep-axis e 'axis_G_pro_movement_micro) 'juggle_hp_saved 0.0))))
  (define tot-cliff-elevator-ferried
    (for/sum ([e (in-list episodes)])
      (href (ep-axis e 'axis_G_pro_movement_micro) 'cliff_elevator_units_ferried 0)))
  (define tot-waterfall-blinks
    (for/sum ([e (in-list episodes)])
      (href (ep-axis e 'axis_G_pro_movement_micro) 'waterfall_cliff_blink_events 0)))
  (define waterfall-comp-eps
    (filter-map (lambda (e)
                  (define axG (ep-axis e 'axis_G_pro_movement_micro))
                  (and (> (href axG 'waterfall_cliff_blink_events 0) 0)
                       (href axG 'waterfall_squad_completion_pct 0.0)))
                episodes))
  (define pre-split-nns
    (filter-map (lambda (e)
                  (define axG (ep-axis e 'axis_G_pro_movement_micro))
                  (and (> (href axG 'pre_split_splash_samples_n 0) 0)
                       (href axG 'pre_split_splash_mean_nn_dist 0.0)))
                episodes))
  (define melee-wraps
    (filter-map (lambda (e)
                  (define axG (ep-axis e 'axis_G_pro_movement_micro))
                  (and (> (href axG 'melee_surround_samples_n 0) 0)
                       (href axG 'melee_surround_wrap_arc_deg 0.0)))
                episodes))
  (define tot-muta-magic-box
    (for/sum ([e (in-list episodes)])
      (href (ep-axis e 'axis_G_pro_movement_micro) 'muta_magic_box_spread_events 0)))
  (define tot-burrow-saves
    (for/sum ([e (in-list episodes)])
      (href (ep-axis e 'axis_G_pro_movement_micro) 'burrow_saves_and_dodges 0)))
  (define tot-burrow-regen-hp
    (r1 (for/sum ([e (in-list episodes)])
          (href (ep-axis e 'axis_G_pro_movement_micro) 'burrow_hp_regenerated 0.0))))
  (define tot-nydus-unloaded
    (for/sum ([e (in-list episodes)])
      (href (ep-axis e 'axis_G_pro_movement_micro) 'nydus_units_unloaded 0)))
  (define wall-door-uptimes
    (filter-map (lambda (e)
                  (define axG (ep-axis e 'axis_G_pro_movement_micro))
                  (and (> (href axG 'wall_door_eligible_sec 0.0) 0.0)
                       (href axG 'wall_door_hold_plug_uptime_pct 0.0)))
                episodes))
  (define (sum-mode-kind mk)
    (for/sum ([e (in-list episodes)])
      (href (href (ep-axis e 'axis_G_pro_movement_micro) 'unit_mode_toggles_by_kind (hasheq)) mk 0)))
  (define mode-toggles-agg
    (hasheq 'viking_land_lift (sum-mode-kind 'viking_land_lift)
            'hellion_hellbat (sum-mode-kind 'hellion_hellbat)
            'cyclone_lock_break (sum-mode-kind 'cyclone_lock_break)
            'liberator_leapfrog (sum-mode-kind 'liberator_leapfrog)
            'tank_unsiege (sum-mode-kind 'tank_unsiege)))

  (define axes-summary-ht
    (hasheq
     'axis_A_engage_retreat_recall
     (hasheq 'commit_dwell_pct (hist-summary commit-dwells 1)
             'standoff_dwell_pct (hist-summary standoff-dwells 1)
             'retreat_dwell_pct (hist-summary retreat-dwells 1)
             'chatter_flips_per_min (hist-summary chatter-rates 2)
             'neg_slope_breakoff_latency_sec (hist-summary breakoff-lats 2)
             'losing_retention_pct (hist-summary losing-rets 1)
             'trade_ratio (hist-summary all-trades 2)
             'trade_lt_050_pct (r1 (* 100.0 (/ (count (lambda (x) (< x 0.50)) all-trades)
                                               (max 1 (length all-trades)))))
             'total_recall_casts tot-recalls
             'total_units_recalled tot-units-recalled)
     'axis_B_staging_cohesion
     (hasheq 'first_contact_cohesion_10t_pct (hist-summary fc-cohesions 1)
             'first_contact_p80_spread_tiles (hist-summary fc-spreads 1)
             'vanguard_to_reinforce_gap_tiles (hist-summary vg-reinf-gaps 1)
             'siege_standoff_clearance_tiles (hist-summary siege-clearances 1)
             'drip_feed_death_pct (hist-summary drip-pcts 1))
     'axis_C_multiprong_rotation
     (hasheq 'cg2_cg3_duty_cycle_pct (hist-summary cg23-duties 1)
             'raid_rotation_latency_sec (hist-summary raid-rot-lats 1)
             'small_raids_total tot-small-raids
             'main_army_hijacks_total tot-hijacks
             'main_army_hijack_rate_pct (r1 (* 100.0 (/ tot-hijacks (max 1 tot-small-raids))))
             'enemy_workers_killed_pre10m (hist-summary wk-pre10m 1))
     'axis_D_spellcasting_starvation
     (hasheq 'wire_spell_totals (for/hasheq ([(k v) (in-hash sim-spell-totals)]) (values k v))
             'wire_spell_casts_per_10m sim-spell-per-10m
             'zero_cast_dead_abilities zero-cast-dead-abilities
             'zero_cast_dead_abilities_active_races zero-cast-active-races
             'casters sim-casters-agg)
     'axis_E_macro_escrow_starvation
     (hasheq 'peak_workers (hist-summary peak-ws 1)
             'peak_target_workers (hist-summary peak-tws 1)
             'max_target_worker_across_episodes (apply max (cons 0 peak-tws))
             'episodes_target_workers_gt72 (count (lambda (tw) (> tw 72)) peak-tws)
             'zero_hard_72_clamp_on_5base zero-hard72-on-5base?
             'gas_locking_minerals_ge600m_stall_sec (hist-summary stall-600m-secs 1)
             'gas_lock_culprits_total_sec culprit-totals
             'zerg_roach_ravager_gas_drain_share_pct (hist-summary rr-shares 1)
             'distinct_produced_unit_types_total (set-count distinct-units-set)
             'distinct_researched_upgrades_total (set-count distinct-upgs-set)
             'zero_produced_tech_units zero-produced-units)
     'axis_F_fairplay_coupling
     (hasheq 'fp_pass_episodes fp-pass-cnt
             'fp_total_episodes (length episodes)
             'fp8_batch_ge_4_episodes fp8-ge4-cnt
             'mean_apm (hist-summary apms 1)
             'mean_spm (hist-summary spms 1)
             'mean_camera_dwell_ms (hist-summary dwells 1)
             'fp8_combat_batch_size (hist-summary batches 2))
     'axis_G_pro_movement_micro
     (hasheq 'terrain_profile "three-tier"
             'transport_juggle_pickups tot-juggle-pickups
             'juggle_hp_saved tot-juggle-hp-saved
             'cliff_elevator_units_ferried tot-cliff-elevator-ferried
             'waterfall_cliff_blink_events tot-waterfall-blinks
             'waterfall_squad_completion_pct (hist-summary waterfall-comp-eps 1)
             'pre_split_splash_mean_nn_dist (hist-summary pre-split-nns 2)
             'melee_surround_wrap_arc_deg (hist-summary melee-wraps 1)
             'muta_magic_box_spread_events tot-muta-magic-box
             'burrow_saves_and_dodges tot-burrow-saves
             'burrow_hp_regenerated tot-burrow-regen-hp
             'nydus_units_unloaded tot-nydus-unloaded
             'wall_door_hold_plug_uptime_pct (hist-summary wall-door-uptimes 1)
             'unit_mode_toggles_by_kind mode-toggles-agg)))

  (define full-payload
    (hasheq
     'schema_version "w73.fullstack_pro_histogram_sim.v3"
     'terrain_profile "three-tier"
     'wall_clock_elapsed_sec wall-sec
     'workers_used max-workers
     'episodes_count (length episodes)
     'total_simulated_minutes total-sim-mins
     'fullstack_sim_7axis_summary axes-summary-ht
     'fullstack_sim_6axis_summary axes-summary-ht
     'fullstack_sim_episodes episodes))

  (make-parent-directory* json-out)
  (call-with-output-file json-out #:exists 'replace
    (lambda (out) (write-json full-payload out)))

  (if summary?
      (print-7axis-summary full-payload json-out)
      (begin
        (printf "Completed ~a-episode Full-Stack Pro-Histogram Simulation in ~as (wrote ~a)\n"
                (length episodes) wall-sec json-out)
        (flush-output))))

;; -----------------------------------------------------------------------------
;; CLI Dispatch
;; -----------------------------------------------------------------------------

(module+ main
  (define worker-ep-id #f)
  (define worker-out-json #f)
  (define json-out-path "/tmp/fullstack_pro_histogram_results.json")
  (define episodes-csv "all")
  (define workers-count #f)
  (define show-summary? #f)

  (command-line
   #:program "fullstack-pro-histogram-sim"
   #:once-each
   [("--json") path "Output JSON path for 7-axis histogram payload"
    (set! json-out-path path)]
   [("--episodes") spec "Episodes to run: 'all' or comma-separated episode IDs"
    (set! episodes-csv spec)]
   [("--workers") n "Max parallel worker processes (default: min(CPU cores, episodes))"
    (let ([parsed (string->number n)])
      (unless (and parsed (exact-positive-integer? parsed))
        (error 'fullstack-pro-histogram-sim "--workers expects a positive integer, got ~s" n))
      (set! workers-count parsed))]
   [("--summary") "Print concise 7-axis Pro-Histogram summary report"
    (set! show-summary? #t)]
   [("--worker") ep-id out-json "Internal single-episode worker entrypoint"
    (set! worker-ep-id (string->symbol ep-id))
    (set! worker-out-json out-json)])

  (cond
    [worker-ep-id
     (define spec (findf (lambda (s) (eq? (sim-episode-spec-id s) worker-ep-id)) EPISODE-MATRIX))
     (unless spec
       (error 'fullstack-pro-histogram-sim "Unknown worker episode ID ~a" worker-ep-id))
     (define res (run-single-episode spec))
     (make-parent-directory* worker-out-json)
     (call-with-output-file worker-out-json #:exists 'replace
       (lambda (out) (write-json res out)))]
    [else
     (run-orchestrator! #:episodes-arg episodes-csv
                        #:workers-arg workers-count
                        #:json-out json-out-path
                        #:summary? show-summary?)]))
