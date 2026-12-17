#lang racket/base

;; =============================================================================
;; `tests/l91-protoss-energy-wall-prism-test.rkt`
;; Loop 91 Protoss / 3-Race Macro Energy / PvZ Door Lease / Prism & Spellcaster
;; Verification Suite (including Mandatory Main-Army Negative Guard checks).
;; =============================================================================

(require racket/list
         racket/math
         racket/set
         "../lib/sc2-game-constants.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/plan/macro-ability-policy.rkt"
         "../lib/plan/wall-and-block.rkt"
         "../lib/tactics/transport-drop-micro.rkt"
         "../lib/tactics/pro-spellcaster-micro.rkt")

(define total-checks 0)
(define passed-checks 0)
(define failed-checks 0)

(define (check-true label cond-val [detail ""])
  (set! total-checks (add1 total-checks))
  (if cond-val
      (set! passed-checks (add1 passed-checks))
      (begin
        (set! failed-checks (add1 failed-checks))
        (printf "  [FAIL] ~a ~a\n" label detail))))

(define (check-eq label actual expected)
  (check-true label (equal? actual expected)
              (format "(expected ~s, got ~s)" expected actual)))

(define (dist2d a-x a-y b-x b-y)
  (define dx (- (exact->inexact a-x) (exact->inexact b-x)))
  (define dy (- (exact->inexact a-y) (exact->inexact b-y)))
  (sqrt (+ (* dx dx) (* dy dy))))

;; -----------------------------------------------------------------------------
;; 1. Zerg Queen Declarative Macro Energy Policy + Perception Transfuse Hold
;; -----------------------------------------------------------------------------
(let ()
  (define h1 (hasheq 'id 101 'type 'hatchery 'x 32.0 'y 32.0 'build-progress 1.0 'buffs '()))
  (define h2 (hasheq 'id 102 'type 'hatchery 'x 62.0 'y 32.0 'build-progress 1.0 'buffs '(inject-larva)))
  (define q1 (hasheq 'id 201 'type 'queen 'x 34.0 'y 32.0 'energy 30.0 'hp 175.0 'max-hp 175.0))
  (define q2 (hasheq 'id 202 'type 'queen 'x 63.0 'y 32.0 'energy 30.0 'hp 175.0 'max-hp 175.0))
  (define q3 (hasheq 'id 203 'type 'queen 'x 70.0 'y 40.0 'energy 35.0 'hp 175.0 'max-hp 175.0))

  (define dec-basic
    (plan-zerg-queen-macro-abilities
     #:queens (list q1 q2 q3)
     #:hatcheries (list h1 h2)
     #:loop (SC2-SECONDS->FRAMES 180.0)
     #:active-tumor-count 2))
  (check-eq "zerg-queen-pins-one-per-hatch"
            (set-count (zerg-queen-ability-decision-pinned-queen-tags dec-basic))
            2)
  (check-eq "zerg-queen-injects-uninjected-hatch-first"
            (zerg-queen-ability-decision->inject-sexps dec-basic)
            '((cast-spell 201 inject-larva 101)))
  (check-true "zerg-queen-third-mobile-queen-creeps-at-25e"
              (not (not (memv 203 (zerg-queen-ability-decision-creep-queen-tags dec-basic)))))

  ;; Acute local injury via Layer 1 `frame-perception` holds 50e Queen for Transfuse
  (define injured-roach
    (hasheq 'id 301 'type 'roach 'x 36.0 'y 33.0 'hp 65.0 'max-hp 145.0))
  (define q1-55e (hash-set q1 'energy 55.0))
  (define fp-inj
    (build-frame-perception
     6000 (list q1-55e injured-roach) (list h1) '() '() #:race 'Zerg))
  (define dec-transfuse
    (plan-zerg-queen-macro-abilities
     #:queens (list q1-55e)
     #:hatcheries (list h1)
     #:loop 6000
     #:perception fp-inj))
  (check-true "zerg-queen-holds-50e-for-acute-transfuse-via-fp"
              (and (set-member? (zerg-queen-ability-decision-transfuse-hold-queen-tags dec-transfuse) 201)
                   (null? (zerg-queen-ability-decision-inject-pairs dec-transfuse))))

  ;; The live engine passes enemies through the frame snapshot only.
  (define (nearby type)
    (for/list ([i (in-range 14)])
      (hasheq 'id (+ 501 i) 'type type 'x 39.0 'y (+ 32.0 (* 0.1 i)))))
  (define (queen-orders foes [first q1-55e] [home h1])
    (define far (hash-set h2 'buffs '()))
    (plan-zerg-queen-macro-abilities
     #:queens (list first q2) #:hatcheries (list home far)
     #:loop 6000 #:active-tumor-count 2
     #:perception (build-frame-perception 6000 (list q1-55e q2) (list home far) foes '() #:race 'Zerg)))
  (define breach (queen-orders (nearby 'zergling)))
  (check-eq "queen-in-combat-leaves-other-base-injecting"
            (zerg-queen-ability-decision-inject-pairs breach) '((202 . 102)))
  (check-eq "defender-is-not-reassigned-to-guard"
            (zerg-queen-ability-decision-guard-pairs (queen-orders (nearby 'zergling) q1)) '())
  (check-eq "combat-also-blocks-stacking-with-normalized-queen"
            (zerg-queen-ability-decision-inject-pairs
             (queen-orders (nearby 'zergling) (macro-queen-info 201 34.0 32.0 55.0 #f #f)
                           (hash-set h1 'buffs '(inject-larva))))
            '((202 . 102)))
  (for ([foes (in-list (list '() (nearby 'overlord)))])
    (check-eq "both-queens-inject-after-threat-clears-or-only-scouts-remain"
              (sort (zerg-queen-ability-decision-inject-pairs (queen-orders foes)) < #:key car)
              '((201 . 101) (202 . 102))))

  ;; Negative Guard: Minor scratch (< 35 missing HP) does NOT hold Queen off Inject Larva!
  (define scratched-roach
    (hasheq 'id 302 'type 'roach 'x 36.0 'y 33.0 'hp 125.0 'max-hp 145.0))
  (define dec-no-hold
    (plan-zerg-queen-macro-abilities
     #:queens (list q1-55e)
     #:hatcheries (list h1)
     #:loop 6000
     #:ally-units (list scratched-roach)))
  (check-eq "zerg-queen-negative-guard-minor-scratch-still-injects"
            (zerg-queen-ability-decision-inject-pairs dec-no-hold)
            '((201 . 101))))

;; -----------------------------------------------------------------------------
;; 2. Protoss Nexus 50e Recall Reserve & 5.0.14 Spawn Overcharge (`4126`)
;; -----------------------------------------------------------------------------
(let ()
  (define nx-home (macro-nexus-info 401 32.0 32.0 65.0 #f #f))
  (define nx-nat  (macro-nexus-info 402 62.0 32.0 65.0 #f #f))
  (define nx-full (macro-nexus-info 403 32.0 68.0 110.0 #f #f))

  ;; Committed 28-supply army 75t from home -> reserves ONLY single safest home Nexus (401)!
  (define rtag
    (select-recall-reserve-nexus-tag
     (list nx-home nx-nat)
     #:army-supply 28.0
     #:army-dist-from-nexus 75.0
     #:recall-off-cooldown? #t
     #:enemy-x 160.0
     #:enemy-y 160.0))
  (check-eq "recall-reserve-picks-single-safest-home-nexus" rtag 401)
  (check-true "recall-reserve-blocks-chrono-below-100e-on-reserved-nx"
              (< (score-protoss-chrono-target-policy
                  'forge #:loop 7000 #:worker-count 50 #:nexus-energy 65.0
                  #:tactical-energy-reserve? (nexus-tactical-energy-reserve? nx-home #:recall-reserve-nexus-tag rtag))
                 0.0))
  (check-true "recall-reserve-allows-chrono-on-other-nexuses-at-65e"
              (> (score-protoss-chrono-target-policy
                  'forge #:loop 7000 #:worker-count 50 #:nexus-energy 65.0
                  #:tactical-energy-reserve? (nexus-tactical-energy-reserve? nx-nat #:recall-reserve-nexus-tag rtag))
                 900.0))
  (check-true "recall-reserve-allows-chrono-on-reserved-nx-above-100e"
              (> (score-protoss-chrono-target-policy
                  'forge #:loop 7000 #:worker-count 50 #:nexus-energy 110.0
                  #:tactical-energy-reserve? (nexus-tactical-energy-reserve? nx-full #:recall-reserve-nexus-tag 403))
                 900.0))

  ;; Negative Guard: Small squad (< 24 supply) or close army (<= 45t) does NOT lock Nexus energy
  (check-eq "recall-reserve-negative-guard-small-squad"
            (select-recall-reserve-nexus-tag (list nx-home nx-nat)
                                             #:army-supply 14.0 #:army-dist-from-nexus 80.0)
            #f)
  (check-eq "recall-reserve-negative-guard-home-army"
            (select-recall-reserve-nexus-tag (list nx-home nx-nat)
                                             #:army-supply 36.0 #:army-dist-from-nexus 25.0)
            #f)

  ;; SC2 5.0.14 (`4126`) Spawn Overcharge priority (`885.0`) on pre-3:30 Sentry (< 50e) & first Oracle (< 50e)
  (define dec-spawn-sentry
    (evaluate-protoss-nexus-recharge-policy
     #:ready-nexuses (list (macro-nexus-info 401 32.0 32.0 60.0 #f #f))
     #:ally-casters (list (macro-caster-info 510 'sentry 36.0 32.0 42.0 #f)
                          (macro-caster-info 511 'mothership 36.0 34.0 80.0 #f))
     #:enemy-units-present? #f
     #:recharge-available? #t
     #:recharge-off-cooldown? #t
     #:loop (SC2-SECONDS->FRAMES 135.0)))
  (check-eq "spawn-overcharge-boosts-pre-330-dry-sentry-at-885"
            (protoss-nexus-recharge-decision-cast-target-tag dec-spawn-sentry)
            510))

;; -----------------------------------------------------------------------------
;; 3. OWM Entropy-Gated Tech Scan + Proactive Bio Creep/Splash Advance Scan
;; -----------------------------------------------------------------------------
(let ()
  (define oc-80  (macro-oc-info 601 32.0 32.0 80.0))
  (define oc-130 (macro-oc-info 602 62.0 32.0 130.0))
  (define bio-22
    (append
     (for/list ([i (in-range 14)])
       (macro-self-unit-info 'marine 48 (+ 90.0 (* 0.3 i)) 90.0 8.0 #f #f #t))
     (for/list ([i (in-range 4)])
       (macro-self-unit-info 'marauder 51 (+ 90.0 (* 0.4 i)) 92.0 8.0 #f #f #t))))

  ;; 3a. High OWM entropy (1.15 >= 0.85) at 4:00 -> fires tech scan at enemy main
  (define scan-entropy
    (evaluate-terran-proactive-scan-policy
     #:loop (SC2-SECONDS->FRAMES 240.0)
     #:ready-ocs (list oc-80)
     #:owm-tech-entropy 1.15
     #:enemy-tech-x 152.0
     #:enemy-tech-y 154.0
     #:cloak-seen? #f))
  (check-eq "terran-owm-entropy-tech-scan-fires"
            (list (terran-scanner-sweep-decision-oc-tag scan-entropy)
                  (terran-scanner-sweep-decision-reason scan-entropy))
            '(601 owm-entropy-tech-scan))

  ;; 3b. Negative Guard: Low OWM entropy (0.30 < 0.85) or Cloak-Reserved < 100e OC does NOT scan
  (define scan-low-ent
    (evaluate-terran-proactive-scan-policy
     #:loop (SC2-SECONDS->FRAMES 240.0)
     #:ready-ocs (list oc-80)
     #:owm-tech-entropy 0.30
     #:enemy-tech-x 152.0
     #:enemy-tech-y 154.0))
  (check-eq "terran-owm-low-entropy-negative-guard"
            (terran-scanner-sweep-decision-oc-tag scan-low-ent)
            #f)
  (define scan-cloak-guard
    (evaluate-terran-proactive-scan-policy
     #:loop (SC2-SECONDS->FRAMES 240.0)
     #:ready-ocs (list oc-80)
     #:owm-tech-entropy 1.25
     #:enemy-tech-x 152.0
     #:enemy-tech-y 154.0
     #:cloak-seen? #t))
  (check-eq "terran-owm-cloak-reserve-negative-guard"
            (terran-scanner-sweep-decision-oc-tag scan-cloak-guard)
            #f)

  ;; 3c. Proactive Army-Advance Scan: >= 125e OC + >= 20-supply Bio stepping onto creep / Lurker threat
  (define lurker-fog (macro-enemy-info 'lurker-burrowed 503 99.0 94.0 8.0 1 #t #f))
  (define scan-adv
    (evaluate-terran-proactive-scan-policy
     #:loop (SC2-SECONDS->FRAMES 420.0)
     #:ready-ocs (list oc-80 oc-130)
     #:self-units bio-22
     #:enemy-units (list lurker-fog)))
  (check-eq "terran-proactive-bio-advance-scan-fires-on-125e-oc"
            (list (terran-scanner-sweep-decision-oc-tag scan-adv)
                  (terran-scanner-sweep-decision-reason scan-adv))
            '(602 proactive-army-advance-scan))

  ;; 3d. Negative Guard: Small 6-Marine poke (< 20 supply) does NOT burn 125e Advance Scan
  (define scan-small-bio
    (evaluate-terran-proactive-scan-policy
     #:loop (SC2-SECONDS->FRAMES 420.0)
     #:ready-ocs (list oc-130)
     #:self-units (take bio-22 6)
     #:enemy-units (list lurker-fog)))
  (check-eq "terran-advance-scan-negative-guard-small-poke"
            (terran-scanner-sweep-decision-oc-tag scan-small-bio)
            #f))

;; -----------------------------------------------------------------------------
;; 4. Persistent Priority-90 `'door-guard` PvZ Wall Lease & Friendly-Transit Step-Aside
;; -----------------------------------------------------------------------------
(let ()
  (reset-pvz-door-step-aside-state!)
  (define leases (make-hasheqv))
  (define pvz-bldgs
    (list (hasheq 'id 701 'type 'nexus 'x 32.0 'y 32.0)
          (hasheq 'id 702 'type 'nexus 'x 60.0 'y 32.0)
          (hasheq 'id 703 'type 'gateway 'x 55.5 'y 36.5)
          (hasheq 'id 704 'type 'cybernetics-core 'x 59.5 'y 36.5)))
  (define zealot-door (hasheq 'id 710 'type 'zealot 'x 57.5 'y 36.5))

  ;; 4a. Holds doorway in PvZ with 0 visible enemies (`runby-threat? = #f`) and acquires priority-90 `'door-guard`!
  (define cmds-hold
    (plan-own-wall-integrity-defense
     (hasheq 'frame 2800 'our-race 'Protoss 'enemy-race 'Zerg
             'base-x 32.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0
             'door-pos '(57.5 . 36.5) 'leases leases
             'ally-buildings pvz-bldgs 'ally-units (list zealot-door) 'enemy-units '())))
  (define dg-lease (hash-ref leases 710 #f))
  (check-eq "pvz-door-guard-holds-without-visible-runby-threat"
            cmds-hold '((hold-position 710)))
  (check-true "pvz-door-guard-acquires-priority-90-lease"
              (and (unit-role-lease? dg-lease)
                   (eq? (unit-role-lease-role dg-lease) 'door-guard)
                   (= (unit-role-lease-priority dg-lease) 90)
                   (unit-leased-above? leases 710 'staging-group 2800)
                   (unit-leased-above? leases 710 'army 2800)))

  ;; 4b. Unleased Immortal (`radius = 0.75 >= 0.625`) transits doorway with 0 enemies <= 14t -> steps 1.75t inward for 24f!
  (define imm-transit (hasheq 'id 711 'type 'immortal 'x 57.0 'y 35.8))
  (define cmds-step
    (plan-own-wall-integrity-defense
     (hasheq 'frame 2810 'our-race 'Protoss 'enemy-race 'Zerg
             'base-x 32.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0
             'door-pos '(57.5 . 36.5) 'leases leases
             'ally-buildings pvz-bldgs 'ally-units (list zealot-door imm-transit) 'enemy-units '())))
  (check-true "pvz-door-guard-steps-1.75t-inward-for-immortal-transit"
              (and (pair? cmds-step)
                   (eq? (caar cmds-step) 'move)
                   (eqv? (cadar cmds-step) 710)
                   (< (abs (- (dist2d 57.5 36.5 (caddar cmds-step) (fourth (car cmds-step))) 1.75)) 0.15)))

  ;; After 24f (`2810 + 25 = 2835`) with Immortal gone -> resumes `hold-position`!
  (define cmds-resume
    (plan-own-wall-integrity-defense
     (hasheq 'frame 2836 'our-race 'Protoss 'enemy-race 'Zerg
             'base-x 32.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0
             'door-pos '(57.5 . 36.5) 'leases leases
             'ally-buildings pvz-bldgs 'ally-units (list zealot-door) 'enemy-units '())))
  (check-eq "pvz-door-guard-resumes-hold-after-24f-transit" cmds-resume '((hold-position 710)))

  ;; 4c. Main-Army Negative Guard: Across-map Zealot (> 24t from door) is NOT yanked home in peacetime!
  (define far-zealot (hasheq 'id 799 'type 'zealot 'x 125.0 'y 125.0))
  (define cmds-far-neg
    (plan-own-wall-integrity-defense
     (hasheq 'frame 3000 'our-race 'Protoss 'enemy-race 'Zerg
             'base-x 32.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0
             'door-pos '(57.5 . 36.5)
             'ally-buildings pvz-bldgs 'ally-units (list far-zealot) 'enemy-units '())))
  (check-eq "pvz-door-guard-negative-guard-does-not-yank-across-map-army" cmds-far-neg '()))

;; -----------------------------------------------------------------------------
;; 5. Zero-DPS-Loss Weapon-Backswing Prism Juggle & Anti-Ghost HT Storm-Bus
;; -----------------------------------------------------------------------------
(let ()
  (define tr (make-transport-tracker))
  (define prism (hasheq 'id 801 'type 'warp-prism 'x 70.0 'y 70.0 'hp 80.0 'max-hp 80.0
                        'shield 100.0 'max-shield 100.0 'cargo-space-taken 0 'passengers '()))
  (define roach-e (hasheq 'id 901 'type 'roach 'x 74.0 'y 70.0 'hp 145.0 'max-hp 145.0))

  ;; 5a. Negative Guard: Immortal at 65% EHP with `weapon-cooldown = 0` (ready to shoot!) is NOT scooped!
  (define imm-ready
    (hasheq 'id 802 'type 'immortal 'x 72.0 'y 70.0 'hp 195.0 'max-hp 200.0
            'shield 0.0 'max-shield 100.0 'weapon-cooldown 0))
  (define dir-no-steal
    (evaluate-save-pickup prism (list prism imm-ready) (list roach-e) #:tracker tr #:current-frame 100))
  (check-eq "prism-backswing-negative-guard-never-clips-ready-shot" dir-no-steal #f)

  ;; 5b. Immortal fires (`weapon-cooldown = 14 >= 10`, 65% EHP <= 75% under fire) -> scooped (`3668`),
  ;;     held during backswing, and re-dropped (`913`) on cooldown reset (`f = 113`)!
  (define imm-backswing (hash-set imm-ready 'weapon-cooldown 14))
  (define dir-pickup
    (evaluate-save-pickup prism (list prism imm-backswing) (list roach-e) #:tracker tr #:current-frame 100))
  (check-true "prism-backswing-scoops-on-cooldown-3668"
              (and dir-pickup
                   (= (transport-directive-ability-id dir-pickup) LOAD-TRANSPORT-ABILITY-ID)
                   (eq? (transport-directive-reason dir-pickup) 'warp-prism-weapon-backswing-pickup)))

  (define prism-loaded
    (hasheq 'id 801 'type 'warp-prism 'x 70.0 'y 70.0 'hp 80.0 'max-hp 80.0
            'shield 100.0 'max-shield 100.0 'cargo-space-taken 4 'passengers '(802)))
  (define dir-dwell-106
    (evaluate-transport-micro prism-loaded (list prism-loaded) (list roach-e) #:tracker tr #:current-frame 106))
  (check-true "prism-backswing-holds-during-8-to-14f-backswing"
              (and dir-dwell-106
                   (eq? (transport-directive-reason dir-dwell-106) 'warp-prism-backswing-dwell-hold)))
  (define dir-redrop-113
    (evaluate-transport-micro prism-loaded (list prism-loaded) (list roach-e) #:tracker tr #:current-frame 113))
  (check-true "prism-backswing-redrops-913-on-cooldown-reset"
              (and dir-redrop-113
                   (= (transport-directive-ability-id dir-redrop-113) WARP-PRISM-UNLOAD-ALL-AT-ABILITY-ID)
                   (eq? (transport-directive-reason dir-redrop-113) 'warp-prism-backswing-cooldown-redrop)))

  ;; 5c. Protected Speed-Prism HT Storm-Bus vs >= 2 Ghosts + Main-Army Negative Guards
  (define tr-bus (make-transport-tracker))
  (define main-stalkers
    (for/list ([i (in-range 5)])
      (hasheq 'id (+ 820 i) 'type 'stalker 'x 80.0 'y (+ 78.0 (* 1.0 i))
              'hp 80.0 'max-hp 80.0 'shield 80.0 'max-shield 80.0)))
  (define ghosts-2
    (list (hasheq 'id 910 'type 'ghost 'x 96.0 'y 79.0 'hp 100.0 'max-hp 100.0)
          (hasheq 'id 911 'type 'ghost 'x 96.0 'y 81.0 'hp 100.0 'max-hp 100.0)))
  (define prism-bus
    (hasheq 'id 830 'type 'warp-prism 'x 76.0 'y 80.0 'hp 80.0 'max-hp 80.0
            'shield 100.0 'max-shield 100.0 'cargo-space-taken 0 'passengers '()))
  (define dry-ht
    (hasheq 'id 831 'type 'high-templar 'x 75.0 'y 80.0 'hp 40.0 'max-hp 40.0
            'shield 40.0 'max-shield 40.0 'energy 30.0))
  (define full-ht
    (hasheq 'id 832 'type 'high-templar 'x 75.0 'y 81.0 'hp 40.0 'max-hp 40.0
            'shield 40.0 'max-shield 40.0 'energy 90.0))

  ;; Negative Guard 1: Dry HT (`30e < 75e`) is NEVER kidnapped by Storm-Bus!
  (define bus-neg-dry
    (plan-warp-prism-ht-storm-bus
     (cons prism-bus (cons dry-ht main-stalkers)) ghosts-2
     #:tracker tr-bus #:current-frame 500 #:home-x 32.0 #:home-y 80.0))
  (check-eq "storm-bus-negative-guard-never-kidnaps-dry-ht" bus-neg-dry #f)

  ;; Negative Guard 2: Without main army (`< 3` non-HT ground allies), Storm-Bus does NOT stage!
  (define bus-neg-no-army
    (plan-warp-prism-ht-storm-bus
     (list prism-bus full-ht) ghosts-2
     #:tracker tr-bus #:current-frame 500 #:home-x 32.0 #:home-y 80.0))
  (check-eq "storm-bus-negative-guard-requires-main-army" bus-neg-no-army #f)

  ;; Positive Storm-Bus cycle: Preload 90e HT -> Stage > 11.5t outside Ghost EMP -> Drop in range -> 14f Re-pickup!
  (define locked-bus (hash-set prism-bus 'buffs '(lock-on)))
  (define backup-bus (hash-set* prism-bus 'id 899 'x 74.0))
  (define (preload-with carriers)
    (plan-warp-prism-ht-storm-bus
     (append carriers (cons full-ht main-stalkers)) ghosts-2
     #:tracker (make-transport-tracker) #:current-frame 500 #:home-x 32.0 #:home-y 80.0))
  (check-eq "a locked prism cannot claim the templar" (preload-with (list locked-bus)) #f)
  (define rescue-bus (preload-with (list locked-bus backup-bus)))
  (check-true "the next eligible prism takes the templar"
              (and rescue-bus (= (transport-directive-transport-tag rescue-bus) 899)
                   (= (transport-directive-ability-id rescue-bus) LOAD-TRANSPORT-ABILITY-ID)))
  (define bus-preload
    (plan-warp-prism-ht-storm-bus
     (cons prism-bus (cons full-ht main-stalkers)) ghosts-2
     #:tracker tr-bus #:current-frame 500 #:home-x 32.0 #:home-y 80.0))
  (check-true "storm-bus-preloads-75e-ht-against-ghosts"
              (and bus-preload
                   (= (transport-directive-ability-id bus-preload) LOAD-TRANSPORT-ABILITY-ID)
                   (eqv? (transport-directive-target-tag bus-preload) 832)
                   (eq? (transport-directive-reason bus-preload) 'storm-bus-preload-ht)))

  (define prism-bus-loaded
    (hasheq 'id 830 'type 'warp-prism 'x 74.0 'y 80.0 'hp 80.0 'max-hp 80.0
            'shield 100.0 'max-shield 100.0 'cargo-space-taken 2
            'passengers (list (hasheq 'id 832 'type 'high-templar 'energy 90.0))))
  ;; Standoff (Ghosts at 96.0 > 13.5t from 80.0 front) -> stages 6.0t behind concave (> 11.5t from Ghosts!)
  (define bus-stage
    (plan-warp-prism-ht-storm-bus
     (cons prism-bus-loaded main-stalkers) ghosts-2
     #:tracker tr-bus #:current-frame 505 #:home-x 32.0 #:home-y 80.0))
  (check-true "storm-bus-stages-6t-behind-concave-outside-11.5t-emp"
              (and bus-stage
                   (eq? (transport-directive-reason bus-stage) 'storm-bus-stage-behind-concave)
                   (> (dist2d (transport-directive-tx bus-stage) (transport-directive-ty bus-stage) 96.0 80.0) 11.5)))

  ;; Enemy bio steps into 89.0 (`<= 13.5t` of front `80.0`), Prism at safe drop `(80.4, 80.0)` (> 11.5t from Ghosts at 96.0) -> drops (`913`)!
  (define bio-clump
    (append ghosts-2
            (list (hasheq 'id 912 'type 'marine 'x 88.5 'y 79.5 'hp 45.0 'max-hp 45.0)
                  (hasheq 'id 913 'type 'marauder 'x 88.5 'y 80.5 'hp 125.0 'max-hp 125.0))))
  (define prism-at-drop (hash-set* prism-bus-loaded 'x 80.2 'y 80.0))
  (define bus-drop
    (plan-warp-prism-ht-storm-bus
     (cons prism-at-drop main-stalkers) bio-clump
     #:tracker tr-bus #:current-frame 520 #:home-x 32.0 #:home-y 80.0))
  (check-true "storm-bus-drops-ht-outside-emp-for-instant-storm"
              (and bus-drop
                   (= (transport-directive-ability-id bus-drop) WARP-PRISM-UNLOAD-ALL-AT-ABILITY-ID)
                   (eq? (transport-directive-reason bus-drop) 'storm-bus-drop-for-psi-storm)))

  ;; 14f later (`f = 534`), HT (`15e` post-Storm) is immediately re-scooped (`3668`)!
  (define ht-post-storm (hash-set* full-ht 'x 80.2 'y 80.0 'energy 15.0))
  (define prism-post-drop (hash-set* prism-bus 'x 80.2 'y 80.0))
  (define bus-repickup
    (plan-warp-prism-ht-storm-bus
     (cons prism-post-drop (cons ht-post-storm main-stalkers)) bio-clump
     #:tracker tr-bus #:current-frame 534 #:home-x 32.0 #:home-y 80.0))
  (check-true "storm-bus-repickups-ht-after-14f-post-storm"
              (and bus-repickup
                   (= (transport-directive-ability-id bus-repickup) LOAD-TRANSPORT-ABILITY-ID)
                   (eq? (transport-directive-reason bus-repickup) 'storm-bus-post-storm-repickup))))

;; -----------------------------------------------------------------------------
;; 6. Oracle Proactive Stasis Routing, Revelation `(a2)` + 12t Retreat & Entropy Phoenix
;; -----------------------------------------------------------------------------
(let ()
  ;; 6a. A proactive Ward costs 50 energy and leaves 50 for Revelation or Pulsar Beam.
  (define nexuses-3
    (list (hasheq 'id 1001 'type 'nexus 'x 32.0 'y 32.0 'build-progress 1.0)
          (hasheq 'id 1002 'type 'nexus 'x 60.0 'y 32.0 'build-progress 1.0)
          (hasheq 'id 1003 'type 'nexus 'x 34.0 'y 68.0 'build-progress 1.0)))
  (define ora-main
    (hasheq 'id 1010 'type 'oracle 'x 35.0 'y 35.0 'hp 100.0 'max-hp 100.0
            'shield 60.0 'max-shield 60.0 'energy 100.0 'flying? #t))
  (define (route-oracle energy)
    (plan-protoss-spellcaster-micro
     (list (hash-set ora-main 'energy energy)) '() #:claims (make-spell-claims) #:current-frame 5000
     #:ally-buildings nexuses-3 #:home-x 32.0 #:home-y 32.0 #:natural-x 60.0 #:natural-y 32.0
     #:enemy-base-x 160.0 #:enemy-base-y 160.0))
  (for ([energy '(65.0 99.0)])
    (check-true "oracle-reserves-energy-before-proactive-ward"
                (not (for/or ([d (in-list (route-oracle energy))])
                       (eq? (spell-directive-pattern-name d) 'oracle-route-proactive-stasis-ward)))))
  (define dirs-route (route-oracle 100.0))
  (check-true "oracle-home-routes-to-unwarded-3rd-base-stasis-site"
              (and (pair? dirs-route)
                   (eq? (spell-directive-pattern-name (car dirs-route)) 'oracle-route-proactive-stasis-ward)
                   (> (spell-directive-target-y (car dirs-route)) 60.0)))

  ;; Negative Guard: When home Nexus is under attack, Oracle does NOT route away to plant outer Stasis Ward!
  (define dirs-under-atk
    (plan-protoss-spellcaster-micro
     (list ora-main)
     (list (hasheq 'id 1099 'type 'roach 'x 55.0 'y 32.0 'hp 145.0 'max-hp 145.0))
     #:claims (make-spell-claims) #:current-frame 5000
     #:ally-buildings nexuses-3 #:home-x 32.0 #:home-y 32.0 #:natural-x 60.0 #:natural-y 32.0))
  (check-true "oracle-proactive-stasis-negative-guard-under-home-attack"
              (not (ormap (lambda (d) (eq? (spell-directive-pattern-name d) 'oracle-route-proactive-stasis-ward))
                          dirs-under-atk)))

  ;; 6b. Branch (a2) reveals unrevealed Viper/Corruptor ahead of Tempests on frame F, then vectors 12t back on F+1!
  (define cl-rev (make-spell-claims))
  (define ora-rev
    (hasheq 'id 1020 'type 'oracle 'x 90.0 'y 90.0 'hp 100.0 'max-hp 100.0
            'shield 60.0 'max-shield 60.0 'energy 60.0 'flying? #t))
  (define tempests-3
    (for/list ([i (in-range 3)])
      (hasheq 'id (+ 1021 i) 'type 'tempest 'x 84.0 'y (+ 89.0 (* 1.0 i))
              'hp 200.0 'max-hp 200.0 'shield 100.0 'max-shield 100.0 'flying? #t)))
  (define viper-unrev
    (hasheq 'id 1050 'type 'viper 'x 97.5 'y 90.0 'hp 150.0 'max-hp 150.0 'energy 100.0 'flying? #t))
  (define dirs-rev-f0
    (plan-protoss-spellcaster-micro
     (cons ora-rev tempests-3) (list viper-unrev)
     #:claims cl-rev #:current-frame 8000 #:home-x 32.0 #:home-y 32.0))
  (check-true "oracle-branch-a2-reveals-viper-ahead-of-tempests"
              (and (pair? dirs-rev-f0)
                   (eq? (spell-directive-ability (car dirs-rev-f0)) 'oracle-revelation)))
  (define viper-revealed (hash-set viper-unrev 'buffs '(oracle-revelation)))
  (define dirs-rev-f1
    (plan-protoss-spellcaster-micro
     (cons ora-rev tempests-3) (list viper-revealed)
     #:claims cl-rev #:current-frame 8004 #:home-x 32.0 #:home-y 32.0))
  (check-true "oracle-post-revelation-retreats-12t-next-tick"
              (and (pair? dirs-rev-f1)
                   (eq? (spell-directive-pattern-name (car dirs-rev-f1)) 'oracle-post-revelation-retreat-12t)
                   (> (dist2d (spell-directive-target-x (car dirs-rev-f1))
                              (spell-directive-target-y (car dirs-rev-f1))
                              97.5 90.0)
                      12.0)))

  ;; 6c. With a fresh sighting, isolate the effect of uncertainty on a lone Sentry.
  (define sentry-late
    (hasheq 'id 1060 'type 'sentry 'x 60.0 'y 60.0 'hp 40.0 'max-hp 40.0
            'shield 40.0 'max-shield 40.0 'energy 100.0))
  (define (scout energy entropy)
    (plan-protoss-spellcaster-micro
     (list (hash-set sentry-late 'energy energy)) '() #:claims (make-spell-claims)
     #:current-frame 11000 #:owm-enemy-staleness-sec 0.0 #:owm-tech-entropy entropy))
  (for ([energy '(85.0 99.0)])
    (check-eq "solo-sentry-preserves-reserve-at-high-entropy" (scout energy 1.10) '()))
  (check-eq "sentry-late-low-entropy-does-not-hallucinate" (scout 100.0 0.20) '())

  (define dirs-high-ent (scout 100.0 1.10))
  (check-true "sentry-high-owm-entropy-triggers-hallucination-scout"
              (and (pair? dirs-high-ent)
                   (not (not (memq (spell-directive-ability (car dirs-high-ent))
                                   '(hallucination-oracle hallucination-phoenix))))
                   (eq? (spell-directive-pattern-name (car dirs-high-ent)) 'sentry-owm-entropy-hallucination-scout)))

  ;; Main-Army Negative Guard: High entropy NEVER burns Sentry energy on recon hallucination when enemies are <= 18t!
  (define dirs-combat-neg
    (plan-protoss-spellcaster-micro
     (list sentry-late)
     (list (hasheq 'id 1070 'type 'hydralisk 'x 72.0 'y 60.0 'hp 90.0 'max-hp 90.0))
     #:claims (make-spell-claims) #:current-frame 11000 #:owm-tech-entropy 1.40))
  (check-true "sentry-entropy-scout-negative-guard-in-combat"
              (not (ormap (lambda (d) (memq (spell-directive-ability d)
                                            '(hallucination-oracle hallucination-phoenix)))
                          dirs-combat-neg))))

(printf "l91-protoss-energy-wall-prism-test: ~a/~a passed (~a failed)\n"
        passed-checks total-checks failed-checks)
(when (> failed-checks 0)
  (exit 1))
