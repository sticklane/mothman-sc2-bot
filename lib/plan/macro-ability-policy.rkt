#lang racket/base

;; =============================================================================
;; `lib/plan/macro-ability-policy.rkt`
;; Pure Single-Source Leaf Policy Module for Macro Energy Abilities:
;;   1. Terran Orbital Command MULE (`171`) vs Scanner Sweep (`399`) energy floors,
;;      stealth hard-block, uphill-scan reserve, and safe mineral patch selection.
;;   2. Protoss Nexus Energy Recharge (`4126`) vs Chrono Boost (`3755`) arbitration
;;      and early 0:00-5:00 Probe-training Chrono Boost selection.
;;
;; Architectural Boundary (Phase 2):
;;   - Pure leaf policy module depending ONLY on Racket stdlib + `sc2-game-constants.rkt`.
;;   - ZERO imports of `sc2-protobuf-ws.rkt`, `bot-runtime.rkt`, or `priority-macro-brain.rkt`.
;;   - Both `sc2-protobuf-ws.rkt` (wire transport) and `bot-runtime.rkt` (Layer 2)
;;     construct lightweight transport-agnostic descriptor structs and delegate here.
;; =============================================================================

(require racket/list
         racket/math
         racket/set
         "../sc2-game-constants.rkt"
         "../perception/frame-perception.rkt"
         (only-in "../opponent-world-model.rkt"
                  opponent-world-model-last-summary
                  opponent-world-summary-confirmed-bases
                  opponent-world-summary-urgent-scout-pad
                  owm-next-stale-ring-pad
                  owm-stale-ring-pad-count
                  owm-scouted-enemy-main?
                  owm-tech-posterior-entropy
                  owm-or-fp-enemy-count
                  owm-calibrated-upgrades))

(provide score-warp-reinforcement
         warp-in-air-coverage
         warp-in-exposed?
         fast-home-warp?
         cannon-covered-warp?
         (struct-out macro-oc-info)
         (struct-out macro-depot-info)
         (struct-out macro-nexus-info)
         (struct-out macro-chrono-candidate-info)
         (struct-out macro-caster-info)
         (struct-out macro-queen-info)
         (struct-out macro-hatchery-info)
         (struct-out macro-th-info)
         (struct-out macro-mineral-info)
         (struct-out macro-enemy-info)
         (struct-out macro-self-unit-info)
         (struct-out macro-policy-latch)
         (struct-out terran-mule-policy-result)
         (struct-out terran-supply-drop-decision)
         (struct-out terran-scanner-sweep-decision)
         (struct-out terran-orbital-step-plan)
         (struct-out protoss-nexus-recharge-decision)
         (struct-out zerg-queen-ability-decision)
         make-macro-policy-latch
         reset-macro-policy-latch!
         reset-macro-policy-latch-for-new-match!
         evaluate-terran-mule-policy
         terran-oc-mule-allowed?
         evaluate-terran-supply-drop-policy
         evaluate-terran-proactive-scan-policy
         MACRO-BLIND-SCOUT-SCAN-ENERGY-THRESHOLD
         select-terran-blind-scout-scan-oc
         evaluate-terran-orbital-step-plan
         SC2-MULE-HARMLESS-ENEMY-SYMS
         select-safe-mule-mineral-patch-tag
         select-recall-reserve-nexus-tag
         nexus-tactical-energy-reserve?
         score-protoss-caster-recharge-priority
         evaluate-protoss-nexus-recharge-policy
         select-early-probe-chrono-pairs
         select-playbook-chrono-target
         score-protoss-chrono-target-policy
         select-protoss-chrono-target-policy
         SC2-LOTV-MAX-LARVA-PER-HATCHERY
         SC2-ZERG-RESERVOIR-MIN-SUPPLY
         SC2-ZERG-RESERVOIR-LARVA-PER-HATCH
         plan-zerg-queen-macro-abilities
         zerg-queen-ability-decision->inject-sexps)

;; -----------------------------------------------------------------------------
;; 1. Lightweight Transport-Agnostic Descriptor Structs & Per-Match Latch
;; -----------------------------------------------------------------------------

(struct macro-oc-info
  (tag x y energy) #:transparent)

(struct macro-depot-info
  (tag sym x y completed? already-upgraded?) #:transparent)

(struct macro-nexus-info
  (tag x y energy training-probe? chrono-buffed?) #:transparent)

(struct macro-chrono-candidate-info
  (tag sym) #:transparent)

(struct macro-caster-info
  (tag sym x y energy hallucination?) #:transparent)

(struct macro-queen-info
  (tag x y energy protected-order? close-combat?) #:transparent)

(struct macro-hatchery-info
  (tag x y completed? needs-inject?) #:transparent)

(struct macro-th-info
  (tag sym x y completed? flying?) #:transparent)

(struct macro-mineral-info
  (tag x y contents visible?) #:transparent)

(struct macro-enemy-info
  (sym type-id x y z cloak burrowed? flying?) #:transparent)

(struct macro-self-unit-info
  (sym type-id x y z structure? worker? completed?) #:transparent)

(struct macro-policy-latch
  ([observed-enemy-race      #:mutable]   ;; #f | 'Zerg | 'Terran | 'Protoss
   [seen-terran-cloak-tech?  #:mutable]   ;; Boolean
   [seen-protoss-dt-prism?   #:mutable]   ;; Boolean
   [seen-enemy-cloak?        #:mutable]   ;; Boolean
   [last-blind-uphill-loop   #:mutable])  ;; Integer (default -9999)
  #:transparent)

(define *latch-dedicated-cloak-tech-table* (make-weak-hasheq))
;; W70-P0-1: Weak per-latch side-table holding 90.0s (2016f) remembered stealth & Widow Mine counts
;; `(vector stealth-loop stealth-cnt wm-loop wm-cnt)` so OCs preserve Scan buffers across fog exits.
(define *latch-stealth-counts-table* (make-weak-hasheq))

(define (make-macro-policy-latch)
  (macro-policy-latch #f #f #f #f -9999))

(define (reset-macro-policy-latch! latch)
  (when (macro-policy-latch? latch)
    (hash-remove! *latch-dedicated-cloak-tech-table* latch)
    (hash-remove! *latch-stealth-counts-table* latch)
    (set-macro-policy-latch-observed-enemy-race! latch #f)
    (set-macro-policy-latch-seen-terran-cloak-tech?! latch #f)
    (set-macro-policy-latch-seen-protoss-dt-prism?! latch #f)
    (set-macro-policy-latch-seen-enemy-cloak?! latch #f)
    (set-macro-policy-latch-last-blind-uphill-loop! latch -9999))
  (void))

(define (reset-macro-policy-latch-for-new-match! latch)
  (reset-macro-policy-latch! latch))

(struct terran-mule-policy-result
  (hard-blocked?              ;; Boolean: #t when active uncovered cloak/burrow <= 32t of self
   uphill-scan-reserve?       ;; Boolean: #t when 150e floor applies (Arena, recent 83 err, explicit scan, unspotted uphill tank)
   proactive-scan-oc-tags     ;; (Listof Integer): top-K OC tags reserving Scan energy
   proactive-scan-floor       ;; Flonum: 100.0 (normal) or 101.0 (DT/Prism 2-OC or isolated Arena reserve)
   oc-energy-floor-ht)        ;; (HashTable Integer Flonum): oc-tag -> required min energy to drop MULE
  #:transparent)

(struct terran-supply-drop-decision
  (oc-tag                     ;; #f | Integer (OC tag casting Calldown: Extra Supplies / 255)
    depot-tag)                 ;; #f | Integer (completed non-upgraded Supply Depot tag)
  #:transparent)

(struct terran-scanner-sweep-decision
  (oc-tag                     ;; #f | Integer (OC tag casting Scanner Sweep / 399)
   target-x                   ;; #f | Flonum
   target-y                   ;; #f | Flonum
   reason)                    ;; #f | Symbol ('proactive-army-advance-scan | 'owm-entropy-tech-scan)
  #:transparent)

(struct protoss-nexus-recharge-decision
  (cast-nexus-tag             ;; #f | Integer (Nexus tag casting 4126 this tick)
   cast-target-tag            ;; #f | Integer (dry caster tag receiving 4126)
   hold-nexus-tags)           ;; (Seteqv Integer): Nexus tags holding 50..99e for caster or Recall reserve
  #:transparent)

(struct zerg-queen-ability-decision
  (inject-pairs               ;; (Listof (Pairof Integer Integer)): (queen-tag . hatch-tag)
   guard-pairs                ;; (Listof (Pairof Integer Integer)): (queen-tag . hatch-tag) <50e base guard
   creep-queen-tags           ;; (Listof Integer): mobile/surplus Queens eligible to plant Creep Tumor
   pinned-queen-tags          ;; (Seteqv Integer): 1 pinned Inject Queen per completed Hatchery
   transfuse-hold-queen-tags) ;; (Seteqv Integer): >=50e Queens holding energy for acute local Transfuse
  #:transparent)

;; -----------------------------------------------------------------------------
;; 2. Internal Geometry & Classification Helpers
;; -----------------------------------------------------------------------------

(define (dist2d x1 y1 x2 y2)
  (define dx (- (exact->inexact x1) (exact->inexact x2)))
  (define dy (- (exact->inexact y1) (exact->inexact y2)))
  (sqrt (+ (* dx dx) (* dy dy))))

(define TERRAN-ENEMY-IDS
  (seteqv 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32 33 34 35 36 37 38 39 40 41 42 43 44
          45 46 47 48 49 50 51 52 53 54 55 56 57 130 132 134 268 484 498 500 689 691 692 734))

(define PROTOSS-ENEMY-IDS
  (seteqv 4 10 59 60 61 62 63 64 65 66 67 68 69 70 71 72 73 74 75 76 77 78 79 80 81 82 83 84 85
          133 136 141 311 488 495 496 694 733 1910 1911))

(define ZERG-ENEMY-IDS
  (seteqv 9 12 13 14 15 16 17 86 87 88 89 90 91 92 93 94 95 96 97 98 99 100 101 102 103 104 105
          106 107 108 109 110 111 112 113 114 115 116 117 118 119 120 121 122 123 124 125 126
          127 128 129 137 138 139 140 142 151 493 494 499 502 503 504 687 688 690 732 892 893 894 1912))

(define TERRAN-ENEMY-SYMS
  (seteq 'command-center 'command-center-flying 'orbital-command 'orbital-command-flying
         'planetary-fortress 'supply-depot 'supply-depot-lowered 'refinery 'barracks 'barracks-flying
         'barracks-techlab 'barracks-reactor 'engineering-bay 'missile-turret 'bunker 'sensor-tower
         'ghost-academy 'factory 'factory-flying 'factory-techlab 'factory-reactor 'starport
         'starport-flying 'starport-techlab 'starport-reactor 'armory 'fusion-core 'scv 'mule
         'marine 'marauder 'reaper 'ghost 'hellion 'hellbat 'hellion-tank 'widow-mine
         'widow-mine-burrowed 'cyclone 'siege-tank 'siege-tank-sieged 'thor 'thor-ap 'medivac
         'viking 'viking-fighter 'viking-assault 'liberator 'liberator-ag 'banshee 'raven
         'battlecruiser 'auto-turret))

(define PROTOSS-ENEMY-SYMS
  (seteq 'nexus 'pylon 'assimilator 'gateway 'warp-gate 'forge 'cybernetics-core 'photon-cannon
         'shield-battery 'robotics-facility 'robotics-bay 'stargate 'fleet-beacon 'twilight-council
         'templar-archive 'dark-shrine 'probe 'zealot 'stalker 'sentry 'adept 'high-templar
         'dark-templar 'archon 'observer 'observer-siege-mode 'warp-prism 'warp-prism-phasing
         'immortal 'colossus 'disruptor 'phoenix 'oracle 'void-ray 'carrier 'tempest 'mothership))

(define ZERG-ENEMY-SYMS
  (seteq 'hatchery 'lair 'hive 'extractor 'spawning-pool 'evolution-chamber 'roach-warren
         'baneling-nest 'spine-crawler 'spore-crawler 'hydralisk-den 'lurker-den 'lurker-den-mp
         'infestation-pit 'spire 'greater-spire 'ultralisk-cavern 'nydus-network 'nydus-canal
         'creep-tumor 'creep-tumor-burrowed 'creep-tumor-queen 'drone 'overlord 'overseer
         'overseer-siege-mode 'overlord-transport 'queen 'zergling 'baneling 'roach 'ravager
         'hydralisk 'lurker 'lurker-mp 'lurker-burrowed 'lurker-mp-burrowed 'infestor 'swarm-host
         'mutalisk 'corruptor 'viper 'ultralisk 'brood-lord 'changeling 'changeling-zealot
         'changeling-marine 'changeling-marine-shield 'changeling-zergling 'changeling-zergling-wings))

(define (infer-enemy-race-from-infos enemy-units)
  (for/first ([e (in-list enemy-units)]
              #:when (macro-enemy-info? e)
              #:do [(define tid (macro-enemy-info-type-id e))
                    (define sym (macro-enemy-info-sym e))
                    (define r
                      (cond
                        [(or (and (exact-integer? tid) (set-member? PROTOSS-ENEMY-IDS tid))
                             (and (symbol? sym) (set-member? PROTOSS-ENEMY-SYMS sym)))
                         'Protoss]
                        [(or (and (exact-integer? tid) (set-member? TERRAN-ENEMY-IDS tid))
                             (and (symbol? sym) (set-member? TERRAN-ENEMY-SYMS sym)))
                         'Terran]
                        [(or (and (exact-integer? tid) (set-member? ZERG-ENEMY-IDS tid))
                             (and (symbol? sym) (set-member? ZERG-ENEMY-SYMS sym)))
                         'Zerg]
                        [else #f]))]
              #:when r)
    r))

(define NON-COMBAT-SELF-IDS
  (seteqv 12 13 14 15 16 17 82 103 106 129 151 268 1911 1912))

(define NON-COMBAT-SELF-SYMS
  (seteq 'changeling 'changeling-zealot 'changeling-marine-shield 'changeling-marine
         'changeling-zergling-wings 'changeling-zergling 'observer 'observer-siege-mode
         'egg 'overlord 'overseer 'overseer-siege-mode 'larva 'mule))

(define MACRO-INFRA-SELF-IDS
  (seteqv 19 20 21 27 28 47))

(define MACRO-INFRA-SELF-SYMS
  (seteq 'supply-depot 'supply-depot-lowered 'refinery 'barracks 'barracks-flying
         'factory 'factory-flying 'starport 'starport-flying))

(define TERRAN-CLOAK-TECH-ENEMY-IDS
  (seteqv 41 26 50 55))

(define TERRAN-CLOAK-TECH-ENEMY-SYMS
  (seteq 'starport-techlab 'starport-tech-lab 'ghost-academy 'ghost 'banshee))

(define PROTOSS-DT-PRISM-ENEMY-IDS
  (seteqv 69 76 81 136))

(define PROTOSS-DT-PRISM-ENEMY-SYMS
  (seteq 'dark-shrine 'dark-templar 'warp-prism 'warp-prism-phasing))

(define CLOAK-THREAT-EXCLUDED-ENEMY-IDS
  (seteqv 87 137 138))

(define CLOAK-THREAT-EXCLUDED-ENEMY-SYMS
  (seteq 'creep-tumor 'creep-tumor-burrowed 'creep-tumor-queen))

(define CLOAK-THREAT-UNIT-ENEMY-IDS
  (seteqv 50 55 69 76 498 500 502 503 504))

(define CLOAK-THREAT-UNIT-ENEMY-SYMS
  (seteq 'ghost 'banshee 'dark-shrine 'dark-templar 'widow-mine 'widow-mine-burrowed
         'lurker 'lurker-mp 'lurker-burrowed 'lurker-mp-burrowed 'lurker-den 'lurker-den-mp))

(define DEDICATED-CLOAK-TECH-ENEMY-IDS
  (seteqv 26 69 504))

(define DEDICATED-CLOAK-TECH-ENEMY-SYMS
  (seteq 'ghost-academy 'dark-shrine 'lurker-den 'lurker-den-mp))

(define DEDICATED-CLOAK-ENEMY-UPG-SYMS
  (seteq 'personal-cloaking 'personal-cloak 'banshee-cloak 'banshee-cloaking-field 'cloaking-field))

(define UNCOVERED-CLOAK-EXCLUDED-IDS
  (seteqv 137 138 732))

(define UNCOVERED-CLOAK-EXCLUDED-SYMS
  (seteq 'creep-tumor-burrowed 'creep-tumor-queen 'lurker-egg 'lurker-mp-egg))

(define AIR-SPOTTER-SELF-IDS
  (seteqv 35 54 55 56 57 689 692))

(define AIR-SPOTTER-SELF-SYMS
  (seteq 'viking 'viking-fighter 'medivac 'banshee 'raven 'battlecruiser 'liberator 'liberator-ag))

(define ENEMY-TH-IDS
  (seteqv 18 36 59 86 100 101 130 132 134))

(define ENEMY-TH-SYMS
  (seteq 'command-center 'command-center-flying 'orbital-command 'orbital-command-flying
         'planetary-fortress 'nexus 'hatchery 'lair 'hive))

(define MULE-MAXOUT-SURPLUS-MINERALS
  (* 15.0 400.0)) ; physics: >= 6000M surplus mineral bank (= 15 TownHalls) at >= 194/200 preserves Scan energy

(define ENEMY-STRUCTURE-IDS
  (seteqv 18 19 20 21 22 23 24 25 26 27 28 29 30 36 37 38 39 40 41 42 43 44 46 47
          59 60 61 62 63 64 65 66 67 68 69 70 71 72 130 132 133 134 504 894 1910
          86 88 89 90 91 92 93 94 95 96 97 98 99 100 101 102 142 1943 1955 1995))

(define ENEMY-STRUCTURE-SYMS
  (seteq 'command-center 'orbital-command 'planetary-fortress 'supply-depot 'supply-depot-lowered
         'refinery 'refinery-rich 'barracks 'engineering-bay 'missile-turret 'bunker 'sensor-tower
         'ghost-academy 'factory 'starport 'armory 'fusion-core 'auto-turret
         'barracks-techlab 'barracks-reactor 'factory-techlab 'factory-reactor
         'starport-techlab 'starport-reactor
         'nexus 'pylon 'assimilator 'assimilator-rich 'gateway 'warp-gate 'forge 'cybernetics-core
         'photon-cannon 'shield-battery 'robotics-facility 'stargate 'twilight-council
         'robotics-bay 'fleet-beacon 'templar-archive 'dark-shrine
         'hatchery 'lair 'hive 'extractor 'extractor-rich 'spawning-pool 'evolution-chamber
         'roach-warren 'baneling-nest 'spine-crawler 'spore-crawler 'hydralisk-den
         'lurker-den 'lurker-den-mp 'infestation-pit 'spire 'greater-spire 'ultralisk-cavern
         'nydus-network 'nydus-canal))

(define (enemy-info-structure? e)
  (and (macro-enemy-info? e)
       (or (and (exact-integer? (macro-enemy-info-type-id e))
                (set-member? ENEMY-STRUCTURE-IDS (macro-enemy-info-type-id e)))
           (and (symbol? (macro-enemy-info-sym e))
                (set-member? ENEMY-STRUCTURE-SYMS (macro-enemy-info-sym e))))))

(define (enemy-expansion-th-observed? enemy-units fp [ref-x #f] [ref-y #f])
  (define unit-th-pts
    (for/list ([e (in-list enemy-units)]
               #:when (and (macro-enemy-info? e)
                           (or (and (exact-integer? (macro-enemy-info-type-id e))
                                    (set-member? ENEMY-TH-IDS (macro-enemy-info-type-id e)))
                               (and (symbol? (macro-enemy-info-sym e))
                                    (set-member? ENEMY-TH-SYMS (macro-enemy-info-sym e))))))
      (cons (exact->inexact (macro-enemy-info-x e))
            (exact->inexact (macro-enemy-info-y e)))))
  (define fp-th-pts
    (if (frame-perception? fp)
        (for/list ([th (in-list (frame-perception-enemy-ths fp))]
                   #:when (and (hash? th) (real? (hash-ref th 'x #f)) (real? (hash-ref th 'y #f))))
          (cons (exact->inexact (hash-ref th 'x))
                (exact->inexact (hash-ref th 'y))))
        '()))
  (define th-pts (append unit-th-pts fp-th-pts))
  (or (and (real? ref-x) (real? ref-y)
           (ormap (lambda (pt)
                    (> (dist2d (car pt) (cdr pt) ref-x ref-y) 14.0)) ; physics: > 14.0t from enemy main excludes in-main macro hatch
                  th-pts))
      (for*/or ([p1 (in-list th-pts)]
                [p2 (in-list th-pts)])
        (> (dist2d (car p1) (cdr p1) (car p2) (cdr p2)) 14.0)))) ; physics: >= 2 distinct base sites > 14.0t apart

(define (find-blind-sieged-tank-uphill-or-fog-target-xy self-units enemy-units fp)
  (define air-spotters
    (filter (lambda (u)
              (and (macro-self-unit-info? u)
                   (or (and (exact-integer? (macro-self-unit-info-type-id u))
                            (set-member? AIR-SPOTTER-SELF-IDS (macro-self-unit-info-type-id u)))
                       (and (symbol? (macro-self-unit-info-sym u))
                            (set-member? AIR-SPOTTER-SELF-SYMS (macro-self-unit-info-sym u))))))
            self-units))
  (define sieged-tanks
    (filter (lambda (u)
              (and (macro-self-unit-info? u)
                   (or (equal? (macro-self-unit-info-type-id u) 32)
                       (eq? (macro-self-unit-info-sym u) 'siege-tank-sieged))))
            self-units))
  (for/or ([tk (in-list sieged-tanks)])
    (define tx (exact->inexact (macro-self-unit-info-x tk)))
    (define ty (exact->inexact (macro-self-unit-info-y tk)))
    (define tz (exact->inexact (macro-self-unit-info-z tk)))
    (and (not (ormap (lambda (sp)
                       (<= (dist2d tx ty (macro-self-unit-info-x sp) (macro-self-unit-info-y sp))
                           16.0)) ; physics: 16.0t air spotter radius covers uphill cliff vision
                     air-spotters))
         (or (for/or ([e (in-list enemy-units)])
               (and (macro-enemy-info? e)
                    (not (macro-enemy-info-flying? e))
                    (>= (- (exact->inexact (macro-enemy-info-z e)) tz) 1.5)
                    (<= (dist2d tx ty (macro-enemy-info-x e) (macro-enemy-info-y e)) 15.0)
                    (cons (exact->inexact (macro-enemy-info-x e))
                          (exact->inexact (macro-enemy-info-y e)))))
             (let ([vis-in-sight?
                    (if (frame-perception? fp)
                        (fp-grid-ormap-within
                         (frame-perception-enemy-all-grid fp) tx ty 13.0 ; physics: 13.0t Sieged Tank weapon range
                         (lambda (ge _d2)
                           (and (not (fp-entry-air? ge))
                                (let ([uh (fp-entry-unit ge)])
                                  (and (hash? uh) (= (hash-ref uh 'display-type 1) 1)))))
                         #:include-bldgs? #t)
                        (ormap (lambda (e)
                                 (and (macro-enemy-info? e)
                                      (not (macro-enemy-info-flying? e))
                                      (< (- (exact->inexact (macro-enemy-info-z e)) tz) 0.75)
                                      (<= (dist2d tx ty (macro-enemy-info-x e) (macro-enemy-info-y e)) 11.0))) ; physics: 11.0t same-level Tank sight
                               enemy-units))])
               (and (not vis-in-sight?)
                    (or (and (frame-perception? fp)
                             (let ([hit-xy #f])
                               (fp-grid-for-each-within
                                (frame-perception-enemy-all-grid fp) tx ty 13.5 ; physics: 13.5t Tank scan envelope
                                (lambda (ge _d2)
                                  (when (and (not hit-xy) (fp-entry-bldg? ge) (not (fp-entry-air? ge)))
                                    (define uh (fp-entry-unit ge))
                                    (when (or (not (hash? uh))
                                              (= (hash-ref uh 'display-type 1) 2)
                                              (>= (- (exact->inexact (hash-ref uh 'z tz)) tz) 0.75))
                                      (set! hit-xy (cons (fp-entry-x ge) (fp-entry-y ge))))))
                                #:include-bldgs? #t)
                               hit-xy))
                        (for/or ([e (in-list enemy-units)])
                          (and (enemy-info-structure? e)
                               (not (macro-enemy-info-flying? e))
                               (<= (dist2d tx ty (macro-enemy-info-x e) (macro-enemy-info-y e)) 13.5)
                               (or (>= (- (exact->inexact (macro-enemy-info-z e)) tz) 0.75)
                                   (> (dist2d tx ty (macro-enemy-info-x e) (macro-enemy-info-y e)) 11.0))
                               (cons (exact->inexact (macro-enemy-info-x e))
                                     (exact->inexact (macro-enemy-info-y e))))))))))))

;; -----------------------------------------------------------------------------
;; 3. Terran Orbital Command MULE vs Scanner Sweep Policy
;; -----------------------------------------------------------------------------

(define (evaluate-terran-mule-policy
         #:latch latch
         #:loop cur-loop
         #:ready-ocs ready-ocs
         #:self-units self-units
         #:enemy-units enemy-units
         #:townhalls townhalls
         #:worker-count worker-count
         #:known-enemy-race [known-enemy-race #f]
         #:step-has-scan-request? [step-has-scan-request? #f]
         #:blind-uphill-err-now? [blind-uphill-err-now? #f]
         #:under-pressure? [under-pressure? #f]
         #:cloak-threat-known? [cloak-threat-known? #f]
         #:active-bases [active-bases #f]
         #:mineral-override-pressure? [mineral-override-pressure? #f]
         #:gas-override-pressure? [gas-override-pressure? #f]
         #:owm-tech-entropy [owm-tech-entropy 0.0]
         #:entropy-threshold [entropy-threshold 0.85]
         #:enemy-upgrades [enemy-upgrades '()]
         #:nuke-alert-active? [nuke-alert-active? #f]
         #:nuke-points [nuke-points '()]
         #:supply-used [supply-used #f]
         #:minerals [minerals #f]
         #:perception [fp #f]
         #:owm [owm #f])
  (void gas-override-pressure?)
  (define owm-ghost-cnt   (owm-or-fp-enemy-count owm fp 'ghost))
  (define owm-banshee-cnt (owm-or-fp-enemy-count owm fp 'banshee))
  (define owm-dt-cnt      (owm-or-fp-enemy-count owm fp 'dark-templar))
  (define owm-wm-cnt      (owm-or-fp-enemy-count owm fp 'widow-mine))
  (define owm-lurker-cnt  (owm-or-fp-enemy-count owm fp 'lurker))
  (define owm-ga-cnt      (owm-or-fp-enemy-count owm fp 'ghost-academy))
  (define owm-ds-cnt      (owm-or-fp-enemy-count owm fp 'dark-shrine))
  (define owm-ld-cnt      (owm-or-fp-enemy-count owm fp 'lurker-den))
  (define owm-stl-cnt     (owm-or-fp-enemy-count owm fp 'starport-techlab))
  (define owm-wp-cnt      (owm-or-fp-enemy-count owm fp 'warp-prism))
  (define seen-enemy-race-now
    (or (infer-enemy-race-from-infos enemy-units)
        (cond
          [(> (+ owm-dt-cnt owm-ds-cnt owm-wp-cnt) 0) 'Protoss]
          [(> (+ owm-ghost-cnt owm-banshee-cnt owm-wm-cnt owm-ga-cnt owm-stl-cnt) 0) 'Terran]
          [(> (+ owm-lurker-cnt owm-ld-cnt) 0) 'Zerg]
          [else #f])))
  (when (and (macro-policy-latch? latch) seen-enemy-race-now)
    (set-macro-policy-latch-observed-enemy-race! latch seen-enemy-race-now))
  (define seen-terran-cloak-tech-now?
    (or (ormap (lambda (e)
                 (and (macro-enemy-info? e)
                      (or (and (exact-integer? (macro-enemy-info-type-id e))
                               (set-member? TERRAN-CLOAK-TECH-ENEMY-IDS (macro-enemy-info-type-id e)))
                          (and (symbol? (macro-enemy-info-sym e))
                               (set-member? TERRAN-CLOAK-TECH-ENEMY-SYMS (macro-enemy-info-sym e))))))
               enemy-units)
        (> (+ owm-stl-cnt owm-ga-cnt owm-ghost-cnt owm-banshee-cnt) 0)))
  (when (and (macro-policy-latch? latch) seen-terran-cloak-tech-now?)
    (set-macro-policy-latch-seen-terran-cloak-tech?! latch #t))
  (define seen-protoss-dt-prism-now?
    (or (ormap (lambda (e)
                 (and (macro-enemy-info? e)
                      (or (and (exact-integer? (macro-enemy-info-type-id e))
                               (set-member? PROTOSS-DT-PRISM-ENEMY-IDS (macro-enemy-info-type-id e)))
                          (and (symbol? (macro-enemy-info-sym e))
                               (set-member? PROTOSS-DT-PRISM-ENEMY-SYMS (macro-enemy-info-sym e))))))
               enemy-units)
        (> (+ owm-ds-cnt owm-dt-cnt owm-wp-cnt) 0)))
  (when (and (macro-policy-latch? latch) seen-protoss-dt-prism-now?)
    (set-macro-policy-latch-seen-protoss-dt-prism?! latch #t))
  (define eff-enemy-race
    (or seen-enemy-race-now
        (and (memq known-enemy-race '(Zerg Terran Protoss)) known-enemy-race)
        (and (macro-policy-latch? latch) (macro-policy-latch-observed-enemy-race latch))
        known-enemy-race))
  (define enemy-cloak-threat-now?
    (or (ormap (lambda (e)
                 (and (macro-enemy-info? e)
                      (let ([tid (macro-enemy-info-type-id e)]
                            [sym (macro-enemy-info-sym e)])
                        (and (not (or (and (exact-integer? tid)
                                           (set-member? CLOAK-THREAT-EXCLUDED-ENEMY-IDS tid))
                                      (and (symbol? sym)
                                           (set-member? CLOAK-THREAT-EXCLUDED-ENEMY-SYMS sym))))
                             (or (memv (macro-enemy-info-cloak e) '(1 2))
                                 (macro-enemy-info-burrowed? e)
                                 (and (exact-integer? tid)
                                      (set-member? CLOAK-THREAT-UNIT-ENEMY-IDS tid))
                                 (and (symbol? sym)
                                      (set-member? CLOAK-THREAT-UNIT-ENEMY-SYMS sym)))))))
               enemy-units)
        (> (+ owm-ghost-cnt owm-banshee-cnt owm-ds-cnt owm-dt-cnt
              owm-wm-cnt owm-lurker-cnt owm-ld-cnt)
           0)))
  (when (and (macro-policy-latch? latch) enemy-cloak-threat-now?)
    (set-macro-policy-latch-seen-enemy-cloak?! latch #t))
  (define seen-dt-prism-latched?
    (or seen-protoss-dt-prism-now?
        (and (macro-policy-latch? latch) (macro-policy-latch-seen-protoss-dt-prism? latch))))
  (define seen-terran-cloak-latched?
    (or seen-terran-cloak-tech-now?
        (and (macro-policy-latch? latch) (macro-policy-latch-seen-terran-cloak-tech? latch))))
  (define seen-enemy-cloak-latched?
    (or enemy-cloak-threat-now?
        (and (macro-policy-latch? latch) (macro-policy-latch-seen-enemy-cloak? latch))))
  (define has-raven-now?
    (ormap (lambda (u)
             (and (macro-self-unit-info? u)
                  (or (equal? (macro-self-unit-info-type-id u) 56)
                      (eq? (macro-self-unit-info-sym u) 'raven))))
           self-units))
  (define ready-turret-cnt
    (count (lambda (u)
             (and (macro-self-unit-info? u)
                  (macro-self-unit-info-completed? u)
                  (or (equal? (macro-self-unit-info-type-id u) 23)
                      (eq? (macro-self-unit-info-sym u) 'missile-turret))))
           self-units))
  (define friendly-combat-cnt
    (count (lambda (u)
             (and (macro-self-unit-info? u)
                  (not (macro-self-unit-info-structure? u))
                  (not (macro-self-unit-info-worker? u))
                  (not (and (exact-integer? (macro-self-unit-info-type-id u))
                            (set-member? NON-COMBAT-SELF-IDS (macro-self-unit-info-type-id u))))
                  (not (and (symbol? (macro-self-unit-info-sym u))
                            (set-member? NON-COMBAT-SELF-SYMS (macro-self-unit-info-sym u))))))
           self-units))
  (define isolated-arena-skirmish?
    (and (<= worker-count 8)
         (not (ormap (lambda (u)
                       (and (macro-self-unit-info? u)
                            (or (and (exact-integer? (macro-self-unit-info-type-id u))
                                     (set-member? MACRO-INFRA-SELF-IDS (macro-self-unit-info-type-id u)))
                                (and (symbol? (macro-self-unit-info-sym u))
                                     (set-member? MACRO-INFRA-SELF-SYMS (macro-self-unit-info-sym u))))))
                     self-units))))
  (define obs-widow-mine-cnt
    (max (count (lambda (e)
                  (and (macro-enemy-info? e)
                       (or (memv (macro-enemy-info-type-id e) '(498 500))
                           (memq (macro-enemy-info-sym e) '(widow-mine widow-mine-burrowed)))))
                enemy-units)
         owm-wm-cnt))
  (define obs-stealth-combat-cnt
    (max (count (lambda (e)
                  (and (macro-enemy-info? e)
                       (or (memv (macro-enemy-info-type-id e) '(50 55 76 498 500 502 503))
                           (memq (macro-enemy-info-sym e)
                                 '(ghost banshee dark-templar widow-mine widow-mine-burrowed
                                   lurker lurker-mp lurker-burrowed lurker-mp-burrowed)))))
                enemy-units)
         (+ owm-ghost-cnt owm-banshee-cnt owm-dt-cnt owm-wm-cnt owm-lurker-cnt)))
  (define-values (enemy-stealth-combat-cnt enemy-widow-mine-cnt)
    (if (not (macro-policy-latch? latch))
        (values obs-stealth-combat-cnt obs-widow-mine-cnt)
        (let* ([ttl-f (SC2-SECONDS->FRAMES 90.0)] ; physics: 90.0s fog persistence TTL matching OWM unit belief decay
               [prev-v (hash-ref *latch-stealth-counts-table* latch #f)]
               [valid-prev? (and (vector? prev-v)
                                 (= (vector-length prev-v) 5)
                                 (>= cur-loop (vector-ref prev-v 0)))]
               [prev-st-f   (if valid-prev? (vector-ref prev-v 1) -99999)]
               [prev-st-cnt (if (and valid-prev? (<= (- cur-loop prev-st-f) ttl-f))
                                (vector-ref prev-v 2)
                                0)]
               [prev-wm-f   (if valid-prev? (vector-ref prev-v 3) -99999)]
               [prev-wm-cnt (if (and valid-prev? (<= (- cur-loop prev-wm-f) ttl-f))
                                (vector-ref prev-v 4)
                                0)]
               [next-st-f   (if (> obs-stealth-combat-cnt 0) cur-loop prev-st-f)]
               [next-st-cnt (if (> obs-stealth-combat-cnt 0)
                                (if (<= (- cur-loop prev-st-f) ttl-f)
                                    (max obs-stealth-combat-cnt prev-st-cnt)
                                    obs-stealth-combat-cnt)
                                prev-st-cnt)]
               [next-wm-f   (if (> obs-widow-mine-cnt 0) cur-loop prev-wm-f)]
               [next-wm-cnt (if (> obs-widow-mine-cnt 0)
                                (if (<= (- cur-loop prev-wm-f) ttl-f)
                                    (max obs-widow-mine-cnt prev-wm-cnt)
                                    obs-widow-mine-cnt)
                                prev-wm-cnt)])
          (hash-set! *latch-stealth-counts-table* latch
                     (vector cur-loop next-st-f next-st-cnt next-wm-f next-wm-cnt))
          (values next-st-cnt next-wm-cnt))))
  (define eff-active-bases
    (if (exact-nonnegative-integer? active-bases)
        active-bases
        (count (lambda (th)
                 (and (macro-th-info? th)
                      (macro-th-info-completed? th)
                      (not (macro-th-info-flying? th))
                      (not (memq (macro-th-info-sym th)
                                 '(command-center-flying orbital-command-flying)))))
               townhalls)))
  (define cloak-seen?
    (or seen-enemy-cloak-latched?
        (and cloak-threat-known? #t)))
  (define cloak-proactive-oc-limit
    (cond
      [has-raven-now? 0]
      [(and (>= ready-turret-cnt 2) (not cloak-seen?))
       ;; Loop 64 A4 / Loop 92: Drop non-cloak Scan reserve on >=2 Turrets unless >=2 enemy Widow Mines need 1 field Scan.
       (if (>= enemy-widow-mine-cnt 2) 1 0)]
      [(and (>= ready-turret-cnt 1)
            (>= enemy-widow-mine-cnt 2)
            (eq? eff-enemy-race 'Terran)
            (not seen-terran-cloak-latched?))
       ;; Loop 64 A4: Home Turret covers base vs Widow Mines while 1 OC keeps field Scan reserve (OC #2 can MULE).
       1]
      [(and (memq eff-enemy-race '(Protoss Random))
            seen-dt-prism-latched?)
       (if (>= (length ready-ocs) 2) 2 1)]
      [cloak-seen?
       ;; Loop 64 A5 (`#1755`): `cloak_seen` (DT/DarkShrine/Banshee/Ghost/Lurker/WidowMine)
       ;; holds 100.0e (>= 1 Scan) on top-2 OCs (lifting `cloak_seen` Scan share toward Pro 50.7%).
       (if (>= (length ready-ocs) 2) 2 1)]
      [(and (memq eff-enemy-race '(Protoss Random))
            (>= cur-loop 5152)) ; pro-data: 3:50 TvP/TvR proactive anti-DT Scan reserve (even on 1 OC)
       (if (>= (length ready-ocs) 3) 2 1)]
      [(and isolated-arena-skirmish?
            (>= friendly-combat-cnt 6))
       1]
      [(and (eq? eff-enemy-race 'Terran)
            seen-terran-cloak-latched?)
       1]
      [else 0]))
  (define eff-enemy-upgrades
    (let ([owm-upgs (if owm (owm-calibrated-upgrades owm) '())])
      (cond
        [(and (list? enemy-upgrades) (pair? owm-upgs))
         (append enemy-upgrades owm-upgs)]
        [(list? enemy-upgrades) enemy-upgrades]
        [else owm-upgs])))
  (define dedicated-cloak-tech-now?
    (or (ormap (lambda (e)
                 (and (macro-enemy-info? e)
                      (or (and (exact-integer? (macro-enemy-info-type-id e))
                               (set-member? DEDICATED-CLOAK-TECH-ENEMY-IDS (macro-enemy-info-type-id e)))
                          (and (symbol? (macro-enemy-info-sym e))
                               (set-member? DEDICATED-CLOAK-TECH-ENEMY-SYMS (macro-enemy-info-sym e)))
                          (and (or (memv (macro-enemy-info-type-id e) '(50 55))
                                   (memq (macro-enemy-info-sym e) '(ghost banshee)))
                               (memv (macro-enemy-info-cloak e) '(1 2))))))
               enemy-units)
        (> (+ owm-ga-cnt owm-ds-cnt owm-ld-cnt) 0)
        (and (list? eff-enemy-upgrades)
             (ormap (lambda (u) (and (symbol? u) (set-member? DEDICATED-CLOAK-ENEMY-UPG-SYMS u)))
                    eff-enemy-upgrades))))
  (when (and (macro-policy-latch? latch) dedicated-cloak-tech-now?)
    (hash-set! *latch-dedicated-cloak-tech-table* latch #t))
  (define dedicated-cloak-tech-latched?
    (or dedicated-cloak-tech-now?
        (and (macro-policy-latch? latch) (hash-ref *latch-dedicated-cloak-tech-table* latch #f))))
  (define nuke-active-now?
    (or (and nuke-alert-active? #t)
        (and (list? nuke-points) (pair? nuke-points))))
  (define dedicated-cloak-or-nuke-oc-floor
    (if (or dedicated-cloak-tech-latched? nuke-active-now?)
        (if (and (>= (length ready-ocs) 4)
                 (or nuke-active-now? (>= enemy-stealth-combat-cnt 3))) ; pro-data: >= 4 OCs + mass stealth/nukes reserves 2 OCs
            2
            1)
        0))
  (define mineral-override-relax-phase-oc?
    ;; Loop 67 / Phase D (`#2020` Contract 2.2): Under sustained mineral override pressure in a
    ;; peaceful non-cloak >=2-OC game, relax the non-cloak phase proactive reserve (1 -> 0) ONLY
    ;; when an OC already sits at >= 100.0e (preserving instant 50e Scan & never weakening cloak/
    ;; uphill/<100e safety reserves!).
    (and mineral-override-pressure?
         (= dedicated-cloak-or-nuke-oc-floor 0)
         (not cloak-seen?)
         (not seen-dt-prism-latched?)
         (not seen-terran-cloak-latched?)
         (not step-has-scan-request?)
         (not blind-uphill-err-now?)
         (not under-pressure?)
         (>= (length ready-ocs) 2)
         (= cloak-proactive-oc-limit 0)
         (ormap (lambda (oc)
                  (and (macro-oc-info? oc)
                       (>= (exact->inexact (macro-oc-info-energy oc)) 100.0)))
                ready-ocs)))
  (define entropy-tech-scan-reserve?
    (and (not isolated-arena-skirmish?)
         (not (enemy-expansion-th-observed? enemy-units fp))
         (<= (SC2-SECONDS->FRAMES 200.0) cur-loop (SC2-SECONDS->FRAMES 270.0))
         (>= (exact->inexact owm-tech-entropy) (exact->inexact entropy-threshold))))
  (define phase-proactive-oc-limit
    ;; Loop 64 A5 (`#1755`) + Loop 91: At >= 8:00 (480s), under pressure on >= 2 bases, OR during
    ;; high OWM hidden-tech entropy in the 3:20-4:30 window, top-1 OC holds 100.0e for proactive Scans.
    (if (and (not isolated-arena-skirmish?)
             (not mineral-override-relax-phase-oc?)
             (or (>= cur-loop (SC2-SECONDS->FRAMES 480.0))
                 entropy-tech-scan-reserve?
                 (and under-pressure? (>= eff-active-bases 2))))
        1
        0))
  (define eff-supply-used-mp
    (cond
      [(real? supply-used) (exact->inexact supply-used)]
      [(frame-perception? fp) (exact->inexact (frame-perception-supply-used fp))]
      [else 0.0]))
  (define eff-minerals-mp
    (cond
      [(real? minerals) (exact->inexact minerals)]
      [(frame-perception? fp) (exact->inexact (frame-perception-minerals fp))]
      [else 0.0]))
  (define maxout-bank-scan-preserve?
    (and (>= eff-supply-used-mp (- (exact->inexact SC2-MAX-SUPPLY) 6.0)) ; sc2-constant: >= 194/200 supply within 1 capital unit of maxout
         (>= eff-minerals-mp MULE-MAXOUT-SURPLUS-MINERALS))) ; physics: >= 6000M surplus bank prioritizes OC Scan energy over MULEs
  (define sorted-ready-ocs
    (sort (filter macro-oc-info? ready-ocs)
          (lambda (a b)
            (let ([ea (exact->inexact (macro-oc-info-energy a))]
                  [eb (exact->inexact (macro-oc-info-energy b))])
              (if (= ea eb)
                  (< (macro-oc-info-tag a) (macro-oc-info-tag b))
                  (> ea eb))))))
  (define ready-ocs-at-100-cnt
    (count (lambda (oc) (>= (exact->inexact (macro-oc-info-energy oc)) 100.0)) ; sc2-constant: >= 100e = 2x 50e Scanner Sweep buffer
           sorted-ready-ocs))
  (define top2-maxout-oc-tags
    (if maxout-bank-scan-preserve?
        (map macro-oc-info-tag (take sorted-ready-ocs (min 2 (length sorted-ready-ocs))))
        '()))
  (define proactive-scan-oc-limit
    (max (if maxout-bank-scan-preserve? 2 0)
         dedicated-cloak-or-nuke-oc-floor
         cloak-proactive-oc-limit
         phase-proactive-oc-limit))
  (define proactive-scan-oc-tags
    (if (and (> proactive-scan-oc-limit 0)
             (pair? sorted-ready-ocs))
        (map macro-oc-info-tag (take sorted-ready-ocs (min proactive-scan-oc-limit (length sorted-ready-ocs))))
        '()))
  (define proactive-scan-floor
    (if (or (and isolated-arena-skirmish? (>= friendly-combat-cnt 6))
            (and (memq eff-enemy-race '(Protoss Random)) seen-dt-prism-latched?))
        101.0
        100.0))
  ;; Active uncovered cloaked (cloak=1) or burrowed combat enemy within 32.0t of any friendly unit
  (define hard-blocked?
    (and (ormap (lambda (e)
                  (and (macro-enemy-info? e)
                       (or (equal? (macro-enemy-info-cloak e) 1)
                           (macro-enemy-info-burrowed? e))
                       (not (or (and (exact-integer? (macro-enemy-info-type-id e))
                                     (set-member? UNCOVERED-CLOAK-EXCLUDED-IDS (macro-enemy-info-type-id e)))
                                (and (symbol? (macro-enemy-info-sym e))
                                     (set-member? UNCOVERED-CLOAK-EXCLUDED-SYMS (macro-enemy-info-sym e)))))
                       (let ([ex (macro-enemy-info-x e)]
                             [ey (macro-enemy-info-y e)])
                         (ormap (lambda (u)
                                  (and (macro-self-unit-info? u)
                                       (<= (dist2d ex ey (macro-self-unit-info-x u) (macro-self-unit-info-y u))
                                           32.0)))
                                self-units))))
                enemy-units)
         #t))
  ;; Uphill-Scan 150.0e reserve
  (when (and (macro-policy-latch? latch) blind-uphill-err-now?)
    (set-macro-policy-latch-last-blind-uphill-loop! latch cur-loop))
  (define recent-blind-uphill-err?
    (or blind-uphill-err-now?
        (and (macro-policy-latch? latch)
             (>= (macro-policy-latch-last-blind-uphill-loop latch) 0)
             (<= (- cur-loop (macro-policy-latch-last-blind-uphill-loop latch)) 44))))
  (define air-spotters
    (filter (lambda (u)
              (and (macro-self-unit-info? u)
                   (or (and (exact-integer? (macro-self-unit-info-type-id u))
                            (set-member? AIR-SPOTTER-SELF-IDS (macro-self-unit-info-type-id u)))
                       (and (symbol? (macro-self-unit-info-sym u))
                            (set-member? AIR-SPOTTER-SELF-SYMS (macro-self-unit-info-sym u))))))
            self-units))
  (define sieged-tanks
    (filter (lambda (u)
              (and (macro-self-unit-info? u)
                   (or (equal? (macro-self-unit-info-type-id u) 32)
                       (eq? (macro-self-unit-info-sym u) 'siege-tank-sieged))))
            self-units))
  (define sieged-tank-uphill-needs-scan?
    (and (find-blind-sieged-tank-uphill-or-fog-target-xy self-units enemy-units fp) #t))
  (define isolated-arena-scan-clash?
    (or (null? townhalls)
        (and (= (length townhalls) 1)
             (<= worker-count 0)
             (not (ormap macro-self-unit-info-worker? self-units))
             (pair? sieged-tanks)
             (null? air-spotters))))
  (define uphill-scan-reserve?
    (and (or step-has-scan-request?
             recent-blind-uphill-err?
             sieged-tank-uphill-needs-scan?
             isolated-arena-scan-clash?)
         #t))
  (define uphill-reserve-oc-tag
    (and uphill-scan-reserve?
         (pair? sorted-ready-ocs)
         (macro-oc-info-tag (car sorted-ready-ocs))))
  (define uphill-reserve-floor
    ;; W50-P0-2: Scope uphill-scan-reserve? to at most ONE Orbital Command (`100.0e` when >= 2 OCs
    ;; so every other >= 50e OC immediately drops MULEs; lone 1-OC retains 150.0e 2-scan clash buffer).
    (if (<= (length sorted-ready-ocs) 1) 150.0 100.0)) ; sc2-constant: 100e top-1 OC reserve vs 150e lone-OC clash buffer
  (define oc-energy-floor-ht
    (for/hasheqv ([oc (in-list ready-ocs)]
                  #:when (macro-oc-info? oc))
      (define tag (macro-oc-info-tag oc))
      (define floor-val
        (cond
          [(and maxout-bank-scan-preserve? (< ready-ocs-at-100-cnt 2))
           250.0] ; sc2-constant: > 200e OC max energy blocks MULEs until >= 2 ready OCs hold >= 100e
          [(and maxout-bank-scan-preserve? (memv tag top2-maxout-oc-tags))
           150.0] ; sc2-constant: 150e floor ensures >= 100e remains after 50e MULE calldown
          [(and uphill-reserve-oc-tag (= tag uphill-reserve-oc-tag))
           (max uphill-reserve-floor
                (if (and (pair? proactive-scan-oc-tags) (memv tag proactive-scan-oc-tags))
                    proactive-scan-floor
                    0.0))] ; sc2-constant: top-1 OC uphill reserve never blocks other OCs
          [(and (pair? proactive-scan-oc-tags)
                (memv tag proactive-scan-oc-tags))
           proactive-scan-floor]
          [else 50.0]))
      (values tag floor-val)))
  (terran-mule-policy-result
   hard-blocked?
   uphill-scan-reserve?
   proactive-scan-oc-tags
   proactive-scan-floor
   oc-energy-floor-ht))

(define (terran-oc-mule-allowed? policy oc-tag oc-energy)
  (and (terran-mule-policy-result? policy)
       (not (terran-mule-policy-result-hard-blocked? policy))
       (>= (exact->inexact oc-energy)
           (hash-ref (terran-mule-policy-result-oc-energy-floor-ht policy)
                     oc-tag
                     (if (terran-mule-policy-result-uphill-scan-reserve? policy)
                         150.0
                         50.0)))))

;; Loop 64 A5 (`#1755`, Graph 20): Terran OC Calldown: Extra Supplies (`255`) Policy.
;; Fires on a completed non-upgraded Supply Depot during 4:00-12:00 combat supply blocks (< 192 cap),
;; preserving Scan energy (`>= 100.0e`) whenever `cloak-seen?` or uphill scan reserve is active.
(define (evaluate-terran-supply-drop-policy
         #:loop cur-loop
         #:supply-used supply-used
         #:supply-cap supply-cap
         #:ready-ocs ready-ocs
         #:depots depots
         #:under-pressure? [under-pressure? #f]
         #:cloak-seen? [cloak-seen? #f]
         #:depot-nearly-done? [depot-nearly-done? #f]
         #:mule-policy [mule-policy #f])
  (define supply-left (- supply-cap supply-used))
  (define hard-blocked?
    (and (terran-mule-policy-result? mule-policy)
         (terran-mule-policy-result-hard-blocked? mule-policy)))
  (define uphill-reserve?
    (and (terran-mule-policy-result? mule-policy)
         (terran-mule-policy-result-uphill-scan-reserve? mule-policy)))
  (define proactive-scan-tags
    (if (terran-mule-policy-result? mule-policy)
        (terran-mule-policy-result-proactive-scan-oc-tags mule-policy)
        '()))
  ;; Loop 65 + Loop 74 A2: Broaden Supply Drop window to 3:00-15:00 (4032..20160f) on real
  ;; supply blocks (`supply-left <= 0`, `< 192` cap), allowing >= 2-OC non-cloak severe-block
  ;; (`supply-left <= -2`) rescue even when a Depot is nearly done while keeping `100e` cloak reserve!
  (cond
    [(or (< cur-loop 4032)
         (> cur-loop 20160)
         (> supply-left 0)
         (>= supply-cap 192)
         (and depot-nearly-done?
              (not under-pressure?)
              (not (and (>= (length ready-ocs) 2)
                        (not cloak-seen?)
                        (<= supply-left -2))))
         hard-blocked?
         (null? ready-ocs)
         (null? depots))
     (terran-supply-drop-decision #f #f)]
    [else
     (define eligible-depots
       (filter (lambda (d)
                 (and (macro-depot-info? d)
                      (exact-integer? (macro-depot-info-tag d))
                      (> (macro-depot-info-tag d) 0)
                      (macro-depot-info-completed? d)
                      (not (macro-depot-info-already-upgraded? d))
                      (memq (macro-depot-info-sym d) '(supply-depot supply-depot-lowered))))
               depots))
     (define min-oc-energy (if (or cloak-seen? uphill-reserve?) 100.0 50.0))
     (define eligible-ocs
       (filter (lambda (oc)
                 (and (macro-oc-info? oc)
                      (exact-integer? (macro-oc-info-tag oc))
                      (> (macro-oc-info-tag oc) 0)
                      (>= (exact->inexact (macro-oc-info-energy oc)) min-oc-energy)))
               ready-ocs))
     (cond
       [(or (null? eligible-depots) (null? eligible-ocs))
        (terran-supply-drop-decision #f #f)]
       [else
        ;; Prefer an OC that leaves proactive-scan-tags with >= 50e (either unreserved OC or >= 100e),
        ;; falling back to highest-energy eligible OC when emergency 1-OC supply block occurs!
        (define (oc-preserves-scan-reserve? oc)
          (or (not (memv (macro-oc-info-tag oc) proactive-scan-tags))
              (>= (exact->inexact (macro-oc-info-energy oc)) 100.0)))
        (define sorted-ocs
          (sort eligible-ocs
                (lambda (a b)
                  (let ([pa (oc-preserves-scan-reserve? a)]
                        [pb (oc-preserves-scan-reserve? b)])
                    (cond
                      [(and pa (not pb)) #t]
                      [(and pb (not pa)) #f]
                      [else
                       (let ([ea (exact->inexact (macro-oc-info-energy a))]
                             [eb (exact->inexact (macro-oc-info-energy b))])
                         (if (= ea eb)
                             (< (macro-oc-info-tag a) (macro-oc-info-tag b))
                             (> ea eb)))])))))
        (define chosen-oc (first sorted-ocs))
        (define ocx (exact->inexact (macro-oc-info-x chosen-oc)))
        (define ocy (exact->inexact (macro-oc-info-y chosen-oc)))
        (define chosen-depot
          (first (sort eligible-depots
                       (lambda (a b)
                         (let ([da (dist2d ocx ocy (macro-depot-info-x a) (macro-depot-info-y a))]
                               [db (dist2d ocx ocy (macro-depot-info-x b) (macro-depot-info-y b))])
                           (if (= da db)
                               (< (macro-depot-info-tag a) (macro-depot-info-tag b))
                               (< da db)))))))
        (terran-supply-drop-decision (macro-oc-info-tag chosen-oc)
                                     (macro-depot-info-tag chosen-depot))])]))

;; OWM Entropy-Gated Tech Scan (3:35-4:30) + Proactive Mech/Bio Pre-Push & Splash Advance Scan.
(define BIO-ADVANCE-SELF-SYMS
  (seteq 'marine 'marauder 'ghost 'medivac))

(define COMBAT-ADVANCE-SELF-SYMS
  (seteq 'marine 'marauder 'ghost 'medivac 'reaper
         'hellion 'hellbat 'hellion-tank 'widow-mine 'widow-mine-burrowed
         'siege-tank 'siege-tank-sieged 'cyclone 'thor 'thor-ap
         'viking 'viking-fighter 'viking-assault 'banshee 'raven
         'liberator 'liberator-ag 'battlecruiser))

(define FOG-SPLASH-THREAT-ENEMY-SYMS
  (seteq 'siege-tank 'siege-tank-sieged 'colossus 'disruptor
         'lurker 'lurker-mp 'lurker-burrowed 'lurker-mp-burrowed
         'high-templar 'baneling 'baneling-burrowed 'widow-mine-burrowed))

(define (self-unit-supply-weight sym)
  (case sym
    [(marine reaper) 1.0]
    [(marauder medivac hellion hellbat hellion-tank widow-mine widow-mine-burrowed
      viking viking-fighter viking-assault raven) 2.0]
    [(ghost siege-tank siege-tank-sieged cyclone banshee liberator liberator-ag) 3.0] ; sc2-constant: LotV 3-supply combat units
    [(thor thor-ap battlecruiser) 6.0] ; sc2-constant: LotV 6-supply capital/heavy combat units
    [else 0.0]))

(define (project-pre-push-scan-xy cx cy tx ty)
  (if (and (real? cx) (real? cy))
      (let ([d (dist2d cx cy tx ty)])
        (if (> d 14.0) ; physics: > 14.0t projects scan 13.5t (13..14t) ahead of advancing army
            (cons (+ cx (* 13.5 (/ (- tx cx) d))) ; physics: 13.5t pre-push scan lead outranges 13.0t Siege Tank
                  (+ cy (* 13.5 (/ (- ty cy) d))))
            (cons (exact->inexact tx) (exact->inexact ty))))
      (cons (exact->inexact tx) (exact->inexact ty))))

(define (evaluate-terran-proactive-scan-policy
         #:loop cur-loop
         #:ready-ocs ready-ocs
         #:self-units [self-units '()]
         #:enemy-units [enemy-units '()]
         #:owm-tech-entropy [owm-tech-entropy 0.0]
         #:entropy-threshold [entropy-threshold 0.85]
         #:enemy-tech-x [enemy-tech-x #f]
         #:enemy-tech-y [enemy-tech-y #f]
         #:cloak-seen? [cloak-seen? #f]
         #:mule-policy [mule-policy #f]
         #:bio-on-creep-xy [bio-on-creep-xy #f]
         #:fog-splash-threat-xy [fog-splash-threat-xy #f]
         #:bio-squad-supply [bio-squad-supply 'auto]
         #:last-proactive-scan-loop [last-proactive-scan-loop -9999]
         #:enemy-expansion-observed? [enemy-expansion-observed? #f]
         #:enemy-base-count [enemy-base-count #f]
         #:nuke-alert-xy [nuke-alert-xy #f]
         #:creep-edge-xy [creep-edge-xy #f]
         #:stale-ring-pad-xy [stale-ring-pad-xy #f]
         #:confirmed-enemy-bases [confirmed-enemy-bases 1]
         #:minerals [minerals #f]
         #:last-nuke-alert-scan-loop [last-nuke-alert-scan-loop -9999]
         #:last-creep-scan-loop [last-creep-scan-loop -9999]
         #:perception [fp #f])
  (define valid-ocs
    (sort
     (filter (lambda (oc)
               (and (macro-oc-info? oc)
                    (exact-integer? (macro-oc-info-tag oc))
                    (> (macro-oc-info-tag oc) 0)))
             ready-ocs)
     (lambda (a b)
       (define ea (exact->inexact (macro-oc-info-energy a)))
       (define eb (exact->inexact (macro-oc-info-energy b)))
       (if (= ea eb)
           (< (macro-oc-info-tag a) (macro-oc-info-tag b))
           (> ea eb)))))
  (cond
    [(null? valid-ocs)
     (terran-scanner-sweep-decision #f #f #f #f)]
    [else
     (define uphill-reserve?
       (and (terran-mule-policy-result? mule-policy)
            (terran-mule-policy-result-uphill-scan-reserve? mule-policy)))
     (define has-raven?
       (or (and (frame-perception? fp) (> (fp-ally-count fp 'raven) 0))
           (ormap (lambda (u)
                    (and (macro-self-unit-info? u)
                         (or (equal? (macro-self-unit-info-type-id u) 56)
                             (eq? (macro-self-unit-info-sym u) 'raven))))
                  self-units)))
     (define-values (calc-combat-sup army-sx army-sy army-cnt)
       (for/fold ([sup 0.0] [sx 0.0] [sy 0.0] [cnt 0])
                 ([u (in-list self-units)]
                  #:when (and (macro-self-unit-info? u)
                              (set-member? COMBAT-ADVANCE-SELF-SYMS (macro-self-unit-info-sym u))))
         (values (+ sup (self-unit-supply-weight (macro-self-unit-info-sym u)))
                 (+ sx (exact->inexact (macro-self-unit-info-x u)))
                 (+ sy (exact->inexact (macro-self-unit-info-y u)))
                 (add1 cnt))))
     (define eff-combat-sup
       (cond
         [(real? bio-squad-supply) (exact->inexact bio-squad-supply)]
         [(> calc-combat-sup 0.0)
          (if (frame-perception? fp)
              (max calc-combat-sup (exact->inexact (fp-ally-army-supply fp)))
              calc-combat-sup)]
         [(frame-perception? fp) (exact->inexact (fp-ally-army-supply fp))]
         [else 0.0]))
     (define-values (army-cx army-cy)
       (cond
         [(> army-cnt 0)
          (values (/ army-sx (exact->inexact army-cnt))
                  (/ army-sy (exact->inexact army-cnt)))]
         [(and (frame-perception? fp) (pair? (frame-perception-ally-combat-units fp)))
          (define-values (fsx fsy fn)
            (for/fold ([ax 0.0] [ay 0.0] [n 0]) ([cu (in-list (frame-perception-ally-combat-units fp))])
              (if (and (hash? cu) (real? (hash-ref cu 'x #f)) (real? (hash-ref cu 'y #f)))
                  (values (+ ax (exact->inexact (hash-ref cu 'x)))
                          (+ ay (exact->inexact (hash-ref cu 'y)))
                          (add1 n))
                  (values ax ay n))))
          (if (> fn 0)
              (values (/ fsx (exact->inexact fn)) (/ fsy (exact->inexact fn)))
              (values #f #f))]
         [else (values #f #f)]))
     ;; Pre-push splash/SiegeTank scan fires EVEN when `has-raven?` is `#t` (`11.0t` Raven sight < `13.0t` Tank range)
     (define (vanguard-xy-near ftx fty)
       (define-values (vsx vsy vn)
         (for/fold ([sx 0.0] [sy 0.0] [n 0])
                   ([u (in-list self-units)]
                    #:when (and (macro-self-unit-info? u)
                                (set-member? COMBAT-ADVANCE-SELF-SYMS (macro-self-unit-info-sym u))))
           (define ux0 (exact->inexact (macro-self-unit-info-x u)))
           (define uy0 (exact->inexact (macro-self-unit-info-y u)))
           (if (<= (dist2d ux0 uy0 ftx fty) 28.0) ; physics: <= 28.0t forward vanguard excludes home rally skew
               (values (+ sx ux0) (+ sy uy0) (add1 n))
               (values sx sy n))))
       (if (>= vn 6) ; pro-data: >= 6 forward units form advancing vanguard centroid
           (values (/ vsx (exact->inexact vn)) (/ vsy (exact->inexact vn)))
           (values army-cx army-cy)))
     (define detected-splash-xy
       (cond
         [(and (pair? fog-splash-threat-xy)
               (real? (car fog-splash-threat-xy))
               (real? (cdr fog-splash-threat-xy)))
          (define ftx (exact->inexact (car fog-splash-threat-xy)))
          (define fty (exact->inexact (cdr fog-splash-threat-xy)))
          (define-values (vcx vcy) (vanguard-xy-near ftx fty))
          (if (and vcx vcy)
              (and (<= (dist2d vcx vcy ftx fty) 26.0) ; physics: <= 26.0t pre-push scan engagement horizon
                   (project-pre-push-scan-xy vcx vcy ftx fty))
              (cons ftx fty))]
         [(and army-cx army-cy)
          (for/or ([e (in-list enemy-units)])
            (and (macro-enemy-info? e)
                 (set-member? FOG-SPLASH-THREAT-ENEMY-SYMS (macro-enemy-info-sym e))
                 (let-values ([(vcx vcy) (vanguard-xy-near (macro-enemy-info-x e) (macro-enemy-info-y e))])
                   (and vcx vcy
                        (<= (dist2d vcx vcy (macro-enemy-info-x e) (macro-enemy-info-y e)) 15.0) ; physics: <= 15.0t Tank/Lurker/Storm horizon
                        (project-pre-push-scan-xy vcx vcy (macro-enemy-info-x e) (macro-enemy-info-y e))))))]
         [else #f]))
     (define detected-creep-xy
       (cond
         [(and (pair? bio-on-creep-xy)
               (real? (car bio-on-creep-xy))
               (real? (cdr bio-on-creep-xy)))
          (cons (exact->inexact (car bio-on-creep-xy))
                (exact->inexact (cdr bio-on-creep-xy)))]
         [(and army-cx army-cy (not has-raven?))
          (for/or ([e (in-list enemy-units)])
            (and (macro-enemy-info? e)
                 (set-member? CLOAK-THREAT-EXCLUDED-ENEMY-SYMS (macro-enemy-info-sym e))
                 (<= (dist2d army-cx army-cy (macro-enemy-info-x e) (macro-enemy-info-y e)) 11.0) ; physics: 11.0t active creep tumor radius
                 (cons (exact->inexact (macro-enemy-info-x e))
                       (exact->inexact (macro-enemy-info-y e)))))]
         [else #f]))
     (define advance-target-xy (or detected-splash-xy detected-creep-xy))
     (define blind-tank-fog-xy
       (find-blind-sieged-tank-uphill-or-fog-target-xy self-units enemy-units fp))
     (define oc-100
       (findf (lambda (oc) (>= (exact->inexact (macro-oc-info-energy oc)) 100.0)) ; sc2-constant: >= 100e leaves >= 50e emergency scan buffer
              valid-ocs))
     (define tech-scan-min-energy
       (cond
         [uphill-reserve? 150.0] ; sc2-constant: 100e uphill reserve + 50e Scan
         [cloak-seen? 100.0]     ; sc2-constant: 50e cloak reserve + 50e Scan
         [else 50.0]))           ; sc2-constant: 50e Scanner Sweep cost
     (define oc-tech
       (findf (lambda (oc) (>= (exact->inexact (macro-oc-info-energy oc)) tech-scan-min-energy))
              valid-ocs))
     (define enemy-nat-or-3rd-observed?
       (or (and enemy-expansion-observed? #t)
           (and (exact-integer? enemy-base-count) (>= enemy-base-count 2))
           (and (exact-integer? confirmed-enemy-bases) (>= confirmed-enemy-bases 2))
           (enemy-expansion-th-observed? enemy-units fp enemy-tech-x enemy-tech-y)))
     (define oc-50
       (findf (lambda (oc) (>= (exact->inexact (macro-oc-info-energy oc)) 50.0)) ; sc2-constant: 50.0e Scanner Sweep cost
              valid-ocs))
     (define max-oc-energy
       (exact->inexact (macro-oc-info-energy (first valid-ocs))))
     (define overflow-or-3oc-ring-ok?
       (or (>= (length valid-ocs) 3) ; physics: >= 3 active Orbitals
           (and (real? minerals) (>= (exact->inexact minerals) 1500.0)) ; physics: >= 1500M surplus bank
           (>= max-oc-energy 150.0))) ; physics: >= 150e Orbital overflow
     (cond
       ;; 0a. Active Nuke alert front fog-edge scan (>= 50e, >= 112f cooldown)
       [(and oc-50
             (pair? nuke-alert-xy)
             (real? (car nuke-alert-xy))
             (real? (cdr nuke-alert-xy))
             (>= (- cur-loop last-nuke-alert-scan-loop) (SC2-SECONDS->FRAMES 5.0)))
        (terran-scanner-sweep-decision (macro-oc-info-tag oc-50)
                                       (exact->inexact (car nuke-alert-xy))
                                       (exact->inexact (cdr nuke-alert-xy))
                                       'nuke-alert-front-scan)]
       ;; 0b. Overflow / >= 3-OC stale ring-pad scan when confirmed-enemy-bases <= 1
       [(and oc-100
             (pair? stale-ring-pad-xy)
             (real? (car stale-ring-pad-xy))
             (real? (cdr stale-ring-pad-xy))
             (<= (or confirmed-enemy-bases 1) 1) ; physics: <= 1 confirmed enemy base
             overflow-or-3oc-ring-ok?
             (>= (- cur-loop last-proactive-scan-loop) (SC2-SECONDS->FRAMES 45.0)))
        (terran-scanner-sweep-decision (macro-oc-info-tag oc-100)
                                       (exact->inexact (car stale-ring-pad-xy))
                                       (exact->inexact (cdr stale-ring-pad-xy))
                                       'owm-stale-ring-scan)]
       ;; 0c. TvZ active creep-frontier tumor-clearing scan (>= 100e reserve, >= 560f/25s cooldown)
       [(and oc-100
             (pair? creep-edge-xy)
             (real? (car creep-edge-xy))
             (real? (cdr creep-edge-xy))
             (>= (- cur-loop last-creep-scan-loop) (SC2-SECONDS->FRAMES 25.0))
             (>= (- cur-loop last-proactive-scan-loop) (SC2-SECONDS->FRAMES 12.0)))
        (terran-scanner-sweep-decision (macro-oc-info-tag oc-100)
                                       (exact->inexact (car creep-edge-xy))
                                       (exact->inexact (cdr creep-edge-xy))
                                       'tvz-creep-edge-scan)]
       ;; 1. Proactive Pre-Push / Army-Advance Scan: >= 100e OC + >= 16-supply Mech/Bio advancing into fog Tank/splash/creep
       [(and oc-100
             advance-target-xy
             (>= eff-combat-sup 16.0) ; pro-data: >= 16-supply Mech or Bio advancing main army
             (>= (- cur-loop last-proactive-scan-loop) (SC2-SECONDS->FRAMES 12.0)))
        (terran-scanner-sweep-decision (macro-oc-info-tag oc-100)
                                       (car advance-target-xy)
                                       (cdr advance-target-xy)
                                       'proactive-army-advance-scan)]
       ;; 1b. Blind Sieged Tank Uphill / Fog-Snapshot Structure Scan: >= 100e OC reveals uphill/fog target in 13.5t
       [(and oc-100
             blind-tank-fog-xy
             (>= (- cur-loop last-proactive-scan-loop) (SC2-SECONDS->FRAMES 12.0)))
        (terran-scanner-sweep-decision (macro-oc-info-tag oc-100)
                                       (car blind-tank-fog-xy)
                                       (cdr blind-tank-fog-xy)
                                       'uphill-sieged-tank-fog-scan)]
       ;; 2. OWM Entropy-Gated Midgame Tech Scan (3:35-4:30) - suppressed once enemy natural/3rd is observed
       [(and oc-tech
             (not enemy-nat-or-3rd-observed?)
             (real? enemy-tech-x)
             (real? enemy-tech-y)
             (<= (SC2-SECONDS->FRAMES 215.0) cur-loop (SC2-SECONDS->FRAMES 270.0))
             (>= (exact->inexact owm-tech-entropy) (exact->inexact entropy-threshold))
             (>= (- cur-loop last-proactive-scan-loop) (SC2-SECONDS->FRAMES 45.0)))
        (terran-scanner-sweep-decision (macro-oc-info-tag oc-tech)
                                       (exact->inexact enemy-tech-x)
                                       (exact->inexact enemy-tech-y)
                                       'owm-entropy-tech-scan)]
       [else
        (terran-scanner-sweep-decision #f #f #f #f)])]))

;; Single-authority autonomous >= 125e blind enemy-base scout scan policy (extracted from Layer 1 wire codec)
(define MACRO-BLIND-SCOUT-SCAN-ENERGY-THRESHOLD 125.0) ; sc2-constant: >= 125.0e surplus OC energy blind scout scan floor

(define (select-terran-blind-scout-scan-oc
         orbital-descriptors
         has-visible-enemies?
         target-x
         target-y
         #:excluded-oc-tags [excluded (seteqv)])
  (if has-visible-enemies?
      (terran-scanner-sweep-decision #f #f #f #f)
      (let ([chosen
             (findf (lambda (oc)
                      (and (macro-oc-info? oc)
                           (exact-integer? (macro-oc-info-tag oc))
                           (> (macro-oc-info-tag oc) 0) ; physics: positive Orbital tag
                           (>= (exact->inexact (macro-oc-info-energy oc))
                               MACRO-BLIND-SCOUT-SCAN-ENERGY-THRESHOLD)
                           (not (set-member? excluded (macro-oc-info-tag oc)))))
                    orbital-descriptors)])
        (if chosen
            (terran-scanner-sweep-decision (macro-oc-info-tag chosen)
                                           (exact->inexact target-x)
                                           (exact->inexact target-y)
                                           'blind-scout-base-scan)
            (terran-scanner-sweep-decision #f #f #f #f)))))

;; Consolidated single-source Terran Orbital step plan (MULE + Scanner Sweep + Supply Drop)
;; eliminating the duplicate shadow controller from `lib/bot-runtime.rkt`.
(struct terran-orbital-step-plan
  (uphill-reserve-oc-tag
   active-scan-oc-tag
   scan-decision
   active-supply-drop-oc-tag
   active-supply-drop-depot-tag
   mule-oc-patch-pairs)
  #:transparent)

(define (evaluate-terran-orbital-step-plan
         #:loop cur-loop
         #:avail-minerals avail-min
         #:supply-used sup-used
         #:supply-cap sup-cap
         #:enemy-race enemy-race
         #:base-x base-x
         #:base-y base-y
         #:enemy-x enemy-x
         #:enemy-y enemy-y
         #:ally-bldgs ally-bldgs
         #:non-tumor-ally-bldgs non-tumor-ally-bldgs
         #:enemy-units enemy-units
         #:enemy-bldgs enemy-bldgs
         #:mineral-patches step-mps
         #:own-ready-th-pts own-ready-th-pts
         #:known-enemy-th-pts known-enemy-th-pts
         #:expansion-pads expansion-pads
         #:owm b-owm
         #:perception step-fp
         #:ab-decs ab-decs
         #:nuke-alert-active? [nuke-alert-active? #f]
         #:active-nuke-pts [active-nuke-pts '()]
         #:dropped-depots-set [dropped-depots-set (seteqv)]
         #:enemy-confirmed-bases-obs [obs-confirmed-eb 0]
         #:last-proactive-scan-frame [eff-prev-scan-f -9999]
         #:last-advance-scan-frame [eff-prev-adv-scan-f -9999]
         #:last-nuke-alert-scan-frame [eff-prev-na-scan-f -9999]
         #:last-creep-scan-frame [eff-prev-creep-scan-f -9999]
         #:last-noncloak-tactical-scan-frame [eff-prev-nc-tac-scan-f -9999]
         #:last-ring-scan-xy [last-rxy #f]
         #:bldg-ready? [bldg-ready-fn? (lambda (b) (>= (exact->inexact (hash-ref b 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS))]
         #:bldg-admissible? [bldg-adm-fn? (lambda (_b) #t)]
         #:depot-on-cam? [depot-on-cam-fn? (lambda (_dx _dy) #t)]
         #:creep-at? [creep-at-fn? #f])
  (define (b-type-sym b)
    (define raw (hash-ref b 'type (hash-ref b 'unit-type 'unknown)))
    (cond [(symbol? raw) raw]
          [(string? raw) (string->symbol (string-downcase raw))]
          [else 'unknown]))
  (define bldg-by-tag
    (for/hasheqv ([b (in-list ally-bldgs)]
                  #:when (and (hash? b) (exact-positive-integer? (hash-ref b 'id #f))))
      (values (hash-ref b 'id) b)))
  (define ready-ocs-sorted-en
    (sort
     (filter (lambda (b)
               (and (hash? b)
                    (bldg-ready-fn? b)
                    (eq? (sc2-canonical-structure-sym (b-type-sym b)) 'orbital-command)))
             ally-bldgs)
     > #:key (lambda (b) (exact->inexact (hash-ref b 'energy 0.0)))))
  (define uphill-reserve-oc-tag-rt
    (and (pair? ready-ocs-sorted-en)
         (hash-ref (car ready-ocs-sorted-en) 'id #f)))
  (define best-oc-100
    (findf (lambda (b) (>= (exact->inexact (hash-ref b 'energy 0.0)) 100.0)) ; sc2-constant: 50e scan + 50e reserve
           ready-ocs-sorted-en))
  (define max-oc-en
    (if (pair? ready-ocs-sorted-en)
        (exact->inexact (hash-ref (car ready-ocs-sorted-en) 'energy 0.0))
        0.0))
  (define ready-oc-cnt (length ready-ocs-sorted-en))
  (define spec-scan-budget-ok?
    (and (>= ready-oc-cnt 3) ; physics: >= 3 active Orbitals before speculative scans
         (or (>= avail-min 1500) ; physics: >= 1500M surplus bank unlocks speculative scans
             (>= max-oc-en 150.0)))) ; physics: >= 150.0e OC overflow unlocks scan while keeping >= 100e
  (define owm-sum-scan (and b-owm (opponent-world-model-last-summary b-owm)))
  (define confirmed-e-bases-scan
    (max (length known-enemy-th-pts)
         (if owm-sum-scan (opponent-world-summary-confirmed-bases owm-sum-scan) 0)
         obs-confirmed-eb))
  (define stale-ring-scan-xy
    (and spec-scan-budget-ok?
         (<= confirmed-e-bases-scan 1) ; physics: OWM at <= 1 confirmed enemy base
         (>= cur-loop 7392) ; pro-data: >= 5:30 (7392f) enemy expansion ring discovery horizon
         best-oc-100
         (>= (- cur-loop eff-prev-scan-f) 1008) ; pro-data: 45.0s periodic expansion-ring scan cadence
         (let* ([cand0 (and b-owm
                            (owm-next-stale-ring-pad b-owm cur-loop
                                                     #:own-base-pts own-ready-th-pts
                                                     #:min-stale-frames 1344))] ; pro-data: 60.0s pad staleness threshold
                [cand1 (and owm-sum-scan
                            (opponent-world-summary-urgent-scout-pad owm-sum-scan))]
                [non-main-pad?
                 (lambda (pt)
                   (and (pair? pt) (real? (car pt)) (real? (cdr pt))
                        (> (dist2d (car pt) (cdr pt) enemy-x enemy-y) 6.0) ; physics: > 6.0t excludes enemy main pad
                        (not (ormap (lambda (ob)
                                      (<= (dist2d (car pt) (cdr pt) (car ob) (cdr ob)) 10.0)) ; physics: <= 10.0t own base pad
                                    own-ready-th-pts))))]
                [fallback-pad
                 (let* ([cands (filter non-main-pad?
                                       (for/list ([ep (in-list expansion-pads)]
                                                  #:when (and (pair? ep) (real? (car ep)) (real? (cdr ep))))
                                         ep))]
                        [fresh-cands
                         (if (and (pair? last-rxy) (> (length cands) 1))
                             (filter (lambda (pt) (> (dist2d (car pt) (cdr pt) (car last-rxy) (cdr last-rxy)) 4.0)) cands)
                             cands)])
                   (and (pair? fresh-cands)
                        (argmin (lambda (pt) (dist2d (car pt) (cdr pt) enemy-x enemy-y)) fresh-cands)))])
           (cond
             [(non-main-pad? cand0) cand0]
             [(non-main-pad? cand1) cand1]
             [else fallback-pad]))))
  (define tvz-creep-edge-xy
    (and (eq? enemy-race 'Zerg)
         spec-scan-budget-ok?
         best-oc-100
         (>= (- cur-loop eff-prev-creep-scan-f) 560) ; pro-data: >= 25.0s (560f) TvZ creep-clear scan cadence
         (>= (- cur-loop eff-prev-scan-f) 268) ; pro-data: >= 12.0s min scan spacing
         (frame-perception? step-fp)
         (let ([c-us (frame-perception-ally-combat-units step-fp)])
           (and (>= (length c-us) 4) ; pro-data: >= 4 allied combat units ready to clear revealed creep tumors
                (let* ([lead-u (argmin (lambda (u)
                                         (dist2d enemy-x enemy-y
                                                 (exact->inexact (hash-ref u 'x base-x))
                                                 (exact->inexact (hash-ref u 'y base-y))))
                                       c-us)]
                       [fx (exact->inexact (hash-ref lead-u 'x base-x))]
                       [fy (exact->inexact (hash-ref lead-u 'y base-y))]
                       [det-near?
                        (lambda (px py)
                          (for/or ([d (in-list (frame-perception-ally-detectors step-fp))] #:when (hash? d))
                            (<= (dist2d px py
                                        (exact->inexact (hash-ref d 'x -9999.0))
                                        (exact->inexact (hash-ref d 'y -9999.0)))
                                9.0)))] ; physics: 9.0t detector already revealing creep
                       [etumor
                        (findf (lambda (eb)
                                 (and (hash? eb)
                                      (memq (b-type-sym eb) '(creep-tumor creep-tumor-burrowed creep-tumor-queen))
                                      (let ([ex (exact->inexact (hash-ref eb 'x -9999.0))]
                                            [ey (exact->inexact (hash-ref eb 'y -9999.0))])
                                        (and (<= (dist2d fx fy ex ey) 14.0) ; physics: <= 14.0t allied combat near tumor
                                             (not (det-near? ex ey))))))
                               (append enemy-bldgs enemy-units))])
                  (cond
                    [etumor
                     (cons (exact->inexact (hash-ref etumor 'x fx))
                           (exact->inexact (hash-ref etumor 'y fy)))]
                    [creep-at-fn?
                     (let ([ang0 (atan (- enemy-y fy) (- enemy-x fx))])
                       (for*/or ([d (in-list '(4.0 6.5 9.0 11.5 13.5))] ; physics: <= 14.0t creep edge search
                                 [da (in-list '(0.0 0.45 -0.45))])
                         (define px (+ fx (* d (cos (+ ang0 da)))))
                         (define py (+ fy (* d (sin (+ ang0 da)))))
                         (and (creep-at-fn? px py)
                              (not (det-near? px py))
                              (cons (max 4.0 (+ fx (* (min 14.0 (+ d 2.5)) (cos (+ ang0 da)))))
                                    (max 4.0 (+ fy (* (min 14.0 (+ d 2.5)) (sin (+ ang0 da)))))))))]
                    [else #f]))))))
  (define nuke-alert-front-xy
    (and nuke-alert-active?
         (null? active-nuke-pts)
         (pair? non-tumor-ally-bldgs)
         (>= (- cur-loop eff-prev-na-scan-f) 320) ; physics: 320f (14.3s) 1 fog-edge scan per Nuke alert
         (let ([fwd-b (argmin (lambda (b)
                                (dist2d enemy-x enemy-y
                                        (exact->inexact (hash-ref b 'x base-x))
                                        (exact->inexact (hash-ref b 'y base-y))))
                              non-tumor-ally-bldgs)])
           (and fwd-b
                (let* ([fx (exact->inexact (hash-ref fwd-b 'x base-x))]
                       [fy (exact->inexact (hash-ref fwd-b 'y base-y))]
                       [ang (atan (- enemy-y fy) (- enemy-x fx))])
                  (cons (max 4.0 (+ fx (* 7.5 (cos ang)))) ; physics: 7.5t fog-edge Ghost channel offset
                        (max 4.0 (+ fy (* 7.5 (sin ang)))))))))) ; physics: 7.5t fog-edge Ghost channel offset
  (define raw-scan-dec (and (hash? ab-decs) (hash-ref ab-decs 'proactive-scan #f)))
  (define raw-scan-reason
    (and (terran-scanner-sweep-decision? raw-scan-dec)
         (terran-scanner-sweep-decision-reason raw-scan-dec)))
  (define raw-scan-allowed?
    (and (terran-scanner-sweep-decision? raw-scan-dec)
         (let* ([rot (terran-scanner-sweep-decision-oc-tag raw-scan-dec)]
                [orec (and rot (hash-ref bldg-by-tag rot #f))]
                [oen (exact->inexact (if (hash? orec) (hash-ref orec 'energy 0.0) 0.0))])
           (and rot
                (or (and (eq? raw-scan-reason 'uphill-sieged-tank-fog-scan)
                         (frame-perception? step-fp)
                         (>= (length (frame-perception-ally-combat-units step-fp)) 6) ; physics: >= 6-unit advancing force
                         (or spec-scan-budget-ok?
                             (and uphill-reserve-oc-tag-rt
                                  (= rot uphill-reserve-oc-tag-rt)
                                  (>= oen 100.0)))) ; sc2-constant: >= 100.0e designated reserve OC
                    (and (eq? raw-scan-reason 'proactive-army-advance-scan)
                         (>= ready-oc-cnt 2) ; physics: >= 2 ready Orbitals with overflowing >= 150e unlocks pre-push siege scan
                         (>= oen 150.0)) ; sc2-constant: >= 150.0e overflow keeps >= 100.0e after scan
                    (and (eq? raw-scan-reason 'owm-entropy-tech-scan)
                         (< eff-prev-scan-f 4816)) ; pro-data: 1x unseen 1-base check in 3:35..4:30 window
                    spec-scan-budget-ok?)))))
  (define oc-infos-sorted
    (for/list ([b (in-list ready-ocs-sorted-en)]
               #:when (> (hash-ref b 'id 0) 0)) ; physics: positive Orbital tag
      (macro-oc-info (hash-ref b 'id 0)
                     (exact->inexact (hash-ref b 'x base-x))
                     (exact->inexact (hash-ref b 'y base-y))
                     (exact->inexact (hash-ref b 'energy 0.0)))))
  (define extra-scan-dec
    (evaluate-terran-proactive-scan-policy
     #:loop cur-loop
     #:ready-ocs oc-infos-sorted
     #:nuke-alert-xy nuke-alert-front-xy
     #:stale-ring-pad-xy stale-ring-scan-xy
     #:creep-edge-xy tvz-creep-edge-xy
     #:confirmed-enemy-bases confirmed-e-bases-scan
     #:minerals avail-min
     #:last-proactive-scan-loop eff-prev-scan-f
     #:last-nuke-alert-scan-loop eff-prev-na-scan-f
     #:last-creep-scan-loop eff-prev-creep-scan-f
     #:perception step-fp))
  (define scan-dec
    (cond
      [raw-scan-allowed? raw-scan-dec]
      [(and (terran-scanner-sweep-decision? extra-scan-dec)
            (terran-scanner-sweep-decision-oc-tag extra-scan-dec))
       extra-scan-dec]
      [(and spec-scan-budget-ok?
            best-oc-100
            (>= cur-loop 4816) ; pro-data: >= 3:35 (4816f) midgame enemy tech scan window
            (>= (- cur-loop eff-prev-scan-f)
                (if (and (< cur-loop 9408) (< max-oc-en 125.0)) 1680 1008)) ; pro-data: 75s vs 45s stale-tech scan cadence
            (or (not b-owm)
                (not (owm-scouted-enemy-main? b-owm))
                (>= (owm-tech-posterior-entropy b-owm) 0.50) ; pro-data: >= 0.50 unresolved enemy tech entropy
                (>= (owm-stale-ring-pad-count b-owm cur-loop #:own-base-pts own-ready-th-pts #:min-stale-frames 1456) 2))) ; pro-data: >= 2 stale pads
       (terran-scanner-sweep-decision (hash-ref best-oc-100 'id 0) enemy-x enemy-y 'owm-stale-tech-scan)]
      [else #f]))
  (define scan-rsn (and (terran-scanner-sweep-decision? scan-dec)
                        (terran-scanner-sweep-decision-reason scan-dec)))
  (define is-pre-push-dec?
    (and (memq scan-rsn '(proactive-army-advance-scan uphill-sieged-tank-fog-scan)) #t))
  (define is-creep-edge-scan? (eq? scan-rsn 'tvz-creep-edge-scan))
  (define is-stale-tech-scan?
    (and (memq scan-rsn '(owm-stale-tech-scan owm-entropy-tech-scan owm-stale-ring-scan)) #t))
  (define is-nuke-alert-scan? (eq? scan-rsn 'nuke-alert-front-scan))
  (define active-scan-oc
    (and (terran-scanner-sweep-decision? scan-dec)
         (let* ([raw-ot (terran-scanner-sweep-decision-oc-tag scan-dec)]
                [orec (and raw-ot (hash-ref bldg-by-tag raw-ot #f))]
                [oc-en (exact->inexact (if (hash? orec) (hash-ref orec 'energy 0.0) max-oc-en))])
           (and (cond
                  [is-nuke-alert-scan? (>= (- cur-loop eff-prev-na-scan-f) 320)] ; physics: 320f per-alert fog-edge scan guard
                  [is-stale-tech-scan?
                   (>= (- cur-loop eff-prev-scan-f)
                       (if (and (< cur-loop 9408) (< oc-en 100.0)) 1680 1008))] ; pro-data: 75s (<7:00 & <100e) vs 45s cadence
                  [is-pre-push-dec?
                   (and (>= (- cur-loop eff-prev-adv-scan-f) (if (>= oc-en 150.0) 448 672)) ; pro-data: >= 30.0s (20.0s on >= 150e) pre-push cooldown
                        (>= (- cur-loop eff-prev-nc-tac-scan-f) 672) ; pro-data: share >= 30.0s cooldown with non-cloak tactical scans
                        (>= (- cur-loop eff-prev-scan-f) 48))] ; pro-data: >= 48f anti-double-cast spacing
                  [else (>= (- cur-loop eff-prev-scan-f) 560)]) ; pro-data: >= 25.0s minimum non-cloak scan spacing
                (if (or (not (or is-pre-push-dec? is-creep-edge-scan?))
                        (and (hash? orec) (bldg-adm-fn? orec)))
                    raw-ot
                    (let ([adm-oc
                           (for/fold ([best #f]) ([b (in-list ready-ocs-sorted-en)]
                                                  #:when (and (bldg-adm-fn? b)
                                                              (>= (exact->inexact (hash-ref b 'energy 0.0)) 100.0))) ; sc2-constant: >= 100e reserve
                             (if (or (not best) (> (exact->inexact (hash-ref b 'energy 0.0))
                                                   (exact->inexact (hash-ref best 'energy 0.0))))
                                 b best))])
                      (if adm-oc (hash-ref adm-oc 'id raw-ot) raw-ot)))))))

  ;; Supply Drop reconciliation & emergency supply-block fallback
  (define (depot-already-supply-dropped? drec)
    (define did (hash-ref drec 'id 0)) ; physics: 0 null tag
    (define bfs (hash-ref drec 'buff-ids (hash-ref drec 'buffs '())))
    (or (set-member? dropped-depots-set did)
        (eq? (hash-ref drec 'already-upgraded? #f) #t)
        (eq? (hash-ref drec 'has-supply-drop? #f) #t)
        (> (let ([ms (hash-ref drec 'max-supply 8)]) (if (exact-integer? ms) ms 8)) 8) ; sc2-constant: > 8 max-supply upgraded Depot
        (and (list? bfs)
             (or (memv 19 bfs) ; sc2-constant: BuffId.SUPPLYDROP = 19
                 (memq 'supply-drop bfs)
                 (memq 'supplydrop bfs)
                 (memq 'extra-supplies bfs)))))
  (define sd-ready-oc-recs
    (sort
     (filter (lambda (b)
               (and (> (hash-ref b 'id 0) 0) ; physics: positive Orbital tag
                    (>= (exact->inexact (hash-ref b 'energy 0.0)) 50.0))) ; sc2-constant: 50.0e Extra Supplies cost
             ready-ocs-sorted-en)
     < #:key (lambda (b)
               (- (if (bldg-adm-fn? b) 0.0 1000.0) ; governor-param: prefer admissible Orbital
                  (exact->inexact (hash-ref b 'energy 0.0))))))
  (define sd-unbuffed-depot-recs
    (sort
     (filter (lambda (b)
               (and (hash? b)
                    (> (hash-ref b 'id 0) 0) ; physics: positive Depot tag
                    (bldg-ready-fn? b)
                    (memq (b-type-sym b) '(supply-depot supply-depot-lowered))
                    (not (depot-already-supply-dropped? b))))
             ally-bldgs)
     < #:key (lambda (d)
               (define dx (exact->inexact (hash-ref d 'x base-x)))
               (define dy (exact->inexact (hash-ref d 'y base-y)))
               (+ (if (depot-on-cam-fn? dx dy) 0.0 100.0) ; governor-param: prefer on-screen Depot
                  (for/fold ([md 50.0]) ([oc (in-list sd-ready-oc-recs)])
                    (min md (dist2d dx dy
                                    (exact->inexact (hash-ref oc 'x base-x))
                                    (exact->inexact (hash-ref oc 'y base-y)))))))))
  (define raw-sd-dec (and (hash? ab-decs) (hash-ref ab-decs 'supply-drop #f)))
  (define mule-pol-rt (and (hash? ab-decs) (hash-ref ab-decs 'mule-policy #f)))
  (define sd-dec
    (cond
      [(and (terran-supply-drop-decision? raw-sd-dec)
            (exact-positive-integer? (terran-supply-drop-decision-oc-tag raw-sd-dec))
            (exact-positive-integer? (terran-supply-drop-decision-depot-tag raw-sd-dec))
            (let ([d0 (hash-ref bldg-by-tag (terran-supply-drop-decision-depot-tag raw-sd-dec) #f)])
              (and (hash? d0) (bldg-ready-fn? d0) (not (depot-already-supply-dropped? d0)))))
       (define pref-dtag
         (if (pair? sd-unbuffed-depot-recs)
             (hash-ref (car sd-unbuffed-depot-recs) 'id (terran-supply-drop-decision-depot-tag raw-sd-dec))
             (terran-supply-drop-decision-depot-tag raw-sd-dec)))
       (define pref-otag
         (if (pair? sd-ready-oc-recs)
             (hash-ref (car sd-ready-oc-recs) 'id (terran-supply-drop-decision-oc-tag raw-sd-dec))
             (terran-supply-drop-decision-oc-tag raw-sd-dec)))
       (terran-supply-drop-decision pref-otag pref-dtag)]
      [(and (>= sup-used sup-cap)
            (> sup-cap 0) ; physics: > 0 active supply cap
            (< sup-cap 192) ; pro-data: < 192 cap Supply Drop ceiling
            (pair? sd-ready-oc-recs)
            (pair? sd-unbuffed-depot-recs))
       (define sd-oc-infos
         (for/list ([oc (in-list sd-ready-oc-recs)])
           (macro-oc-info (hash-ref oc 'id 0)
                          (exact->inexact (hash-ref oc 'x base-x))
                          (exact->inexact (hash-ref oc 'y base-y))
                          (exact->inexact (hash-ref oc 'energy 0.0)))))
       (define sd-dep-infos
         (for/list ([d (in-list sd-unbuffed-depot-recs)])
           (macro-depot-info (hash-ref d 'id 0)
                             (if (eq? (b-type-sym d) 'supply-depot-lowered)
                                 'supply-depot-lowered
                                 'supply-depot)
                             (exact->inexact (hash-ref d 'x base-x))
                             (exact->inexact (hash-ref d 'y base-y))
                             #t #f)))
       (define sd-cloak-now?
         (for/or ([eu (in-list enemy-units)] #:when (hash? eu))
           (or (equal? (hash-ref eu 'cloak 0) 1) ; sc2-constant: 1 = Cloaked
               (eq? (hash-ref eu 'burrowed? #f) #t))))
       (evaluate-terran-supply-drop-policy
        #:loop (min 20160 (max 4032 cur-loop)) ; governor-param: clamp frame so <3:00 and >15:00 blocks evaluate
        #:supply-used sup-used
        #:supply-cap sup-cap
        #:ready-ocs sd-oc-infos
        #:depots sd-dep-infos
        #:under-pressure? (and (frame-perception? step-fp) (fp-enemy-near-th-26? step-fp))
        #:cloak-seen? sd-cloak-now?
        #:mule-policy mule-pol-rt)]
      [else #f]))
  (define active-sd-oc
    (and (terran-supply-drop-decision? sd-dec)
         (exact-positive-integer? (terran-supply-drop-decision-oc-tag sd-dec))
         (exact-positive-integer? (terran-supply-drop-decision-depot-tag sd-dec))
         (terran-supply-drop-decision-oc-tag sd-dec)))
  (define active-sd-depot
    (and active-sd-oc (terran-supply-drop-decision-depot-tag sd-dec)))

  ;; MULE OC energy-reserve reconciliation (preserving fog-safe 50e Scan buffer!) + mineral patch selection
  (define nuke-reserve-oc-tag
    (and nuke-alert-active?
         (pair? sd-ready-oc-recs)
         (hash-ref (car sd-ready-oc-recs) 'id #f)))
  (define mule-hard-blocked?
    (and (terran-mule-policy-result? mule-pol-rt)
         (terran-mule-policy-result-hard-blocked? mule-pol-rt)))
  (define policy-reserved-scan-tags
    (if (terran-mule-policy-result? mule-pol-rt)
        (terran-mule-policy-result-proactive-scan-oc-tags mule-pol-rt)
        '()))
  (define multi-oc-stealth-reserve?
    (or (and (terran-mule-policy-result? mule-pol-rt)
             (> (exact->inexact (terran-mule-policy-result-proactive-scan-floor mule-pol-rt)) 100.0)) ; sc2-constant: > 100.0e DT/Prism dual-OC floor
        (ormap (lambda (s) (> (owm-or-fp-enemy-count b-owm step-fp s) 0)) ; physics: > 0 confirmed/remembered enemy stealth unit or tech
               '(ghost banshee dark-templar widow-mine widow-mine-burrowed
                 lurker lurker-mp lurker-burrowed lurker-mp-burrowed
                 ghost-academy dark-shrine lurker-den))
        (for/or ([eu (in-list (append enemy-units enemy-bldgs))] #:when (hash? eu))
          (or (equal? (hash-ref eu 'cloak 0) 1) ; sc2-constant: 1 = Cloaked
              (eq? (hash-ref eu 'burrowed? #f) #t)
              (memq (b-type-sym eu)
                    '(ghost banshee dark-templar widow-mine widow-mine-burrowed
                      lurker lurker-mp lurker-burrowed lurker-mp-burrowed
                      ghost-academy dark-shrine lurker-den))))))
  (define base-mule-tags (if (hash? ab-decs) (hash-ref ab-decs 'allowed-mule-oc-tags '()) '()))
  (define mule-first-oc-tags
    (if (and (or (< cur-loop 16128) ; pro-data: < 12:00 (16128f) MULE-first OC energy budget
                 (< avail-min 3000)) ; physics: extend MULE-first past 12:00 while mineral bank < 3000M
             (< avail-min 6000) ; physics: below 6000M maxout scan-preserve bank
             (not mule-hard-blocked?)
             (not nuke-alert-active?)
             (>= (length sd-ready-oc-recs) 2)) ; physics: >= 2 ready OCs keep <= 1 non-stealth reserve OC (or multi-OC stealth reserve)
        (let* ([sorted-ocs-en
                (sort sd-ready-oc-recs >
                      #:key (lambda (b) (exact->inexact (hash-ref b 'energy 0.0))))]
               [top1-b (car sorted-ocs-en)]
               [top1-tag (hash-ref top1-b 'id 0)]
               [top1-en (exact->inexact (hash-ref top1-b 'energy 0.0))]
               [other-unreserved-tags
                (for/list ([b (in-list (cdr sorted-ocs-en))]
                           #:when (or (not multi-oc-stealth-reserve?)
                                      (not (memv (hash-ref b 'id 0) policy-reserved-scan-tags))
                                      (>= (exact->inexact (hash-ref b 'energy 0.0)) 100.0))) ; sc2-constant: preserve fog-safe 50e Scan buffer on stealth-reserved OCs
                  (hash-ref b 'id 0))]
               [top1-ok? (or (memv top1-tag base-mule-tags)
                             (>= top1-en 100.0))]) ; sc2-constant: >= 100e keeps 50e Scan buffer after 50e MULE
          (remove-duplicates
           (append (if top1-ok? (list top1-tag) '())
                   other-unreserved-tags
                   base-mule-tags)))
        base-mule-tags))
  (define mule-ocs
    (filter (lambda (ot)
              (define scan-hold-e
                (cond
                  [(equal? ot active-scan-oc)
                   (if (and (or is-pre-push-dec? is-creep-edge-scan?) (< avail-min 1500))
                       150.0 ; sc2-constant: keep >=150.0e overflow threshold on pending pre-push scan OC until scan emits
                       50.0)] ; sc2-constant: +50.0e Scan reserve
                  [(equal? ot nuke-reserve-oc-tag) 50.0] ; sc2-constant: +50.0e Nuke Scan reserve
                  [else 0.0]))
              (define need-e
                (+ 50.0 ; sc2-constant: 50.0e MULE calldown cost
                   scan-hold-e
                   (if (equal? ot active-sd-oc) 50.0 0.0))) ; sc2-constant: +50.0e Supply Drop reserve
              (or (<= need-e 50.0)
                  (let ([or-rec (hash-ref bldg-by-tag ot #f)])
                    (and (hash? or-rec)
                         (>= (exact->inexact (hash-ref or-rec 'energy 0.0)) need-e)))))
            mule-first-oc-tags))
  (define mule-oc-patch-pairs
    (if (or (null? mule-ocs) (null? step-mps))
        '()
        (let* ([th-infos
                (if (frame-perception? step-fp)
                    (for/list ([th (in-list (frame-perception-ally-ths step-fp))])
                      (macro-th-info (hash-ref th 'id 0)
                                     (b-type-sym th)
                                     (exact->inexact (hash-ref th 'x base-x))
                                     (exact->inexact (hash-ref th 'y base-y))
                                     (bldg-ready-fn? th)
                                     #f))
                    '())]
               [e-infos
                (for/list ([e (in-list enemy-units)] #:when (hash? e))
                  (macro-enemy-info (b-type-sym e) 0
                                    (exact->inexact (hash-ref e 'x 999.0))
                                    (exact->inexact (hash-ref e 'y 999.0))
                                    8.0 0 #f #f))])
          (filter-map
           (lambda (oc-tag)
             (define oc-rec (hash-ref bldg-by-tag oc-tag #f))
             (define ox (exact->inexact (if oc-rec (hash-ref oc-rec 'x base-x) base-x)))
             (define oy (exact->inexact (if oc-rec (hash-ref oc-rec 'y base-y) base-y)))
             (define m-infos
               (for/list ([mp (in-list step-mps)]
                          #:when (and (> (hash-ref mp 'id 0) 0) ; physics: positive mineral tag
                                      (let ([mpx (exact->inexact (hash-ref mp 'x ox))]
                                            [mpy (exact->inexact (hash-ref mp 'y oy))])
                                        (not (ormap (lambda (np) (<= (dist2d mpx mpy (car np) (cdr np)) 13.0)) ; physics: 13.0t Nuke keep-out
                                                    active-nuke-pts)))))
                 (macro-mineral-info (hash-ref mp 'id 0)
                                     (exact->inexact (hash-ref mp 'x ox))
                                     (exact->inexact (hash-ref mp 'y oy))
                                     (let ([mc (or (hash-ref mp 'mineral-contents #f)
                                                   (hash-ref mp 'minerals 1500))])
                                       (if (and (exact-integer? mc) (>= mc 0)) mc 1500))
                                     #t)))
             (define mp-tag (select-safe-mule-mineral-patch-tag ox oy th-infos m-infos e-infos))
             (and (exact-positive-integer? mp-tag)
                  (cons oc-tag mp-tag)))
           mule-ocs))))
  (terran-orbital-step-plan
   uphill-reserve-oc-tag-rt
   active-scan-oc
   scan-dec
   active-sd-oc
   active-sd-depot
   mule-oc-patch-pairs))

;; -----------------------------------------------------------------------------
;; 4. Safe MULE Mineral Patch Selector
;; -----------------------------------------------------------------------------

(define SC2-MULE-HARMLESS-ENEMY-SYMS
  (seteq 'drone 'scv 'probe 'overlord 'overlord-cocoon
         'overseer 'overseer-siege-mode 'observer 'observer-siege-mode
         'changeling 'changeling-zealot 'changeling-marine-shield
         'changeling-marine 'changeling-zergling-wings 'changeling-zergling))

(define SC2-MULE-HARMLESS-ENEMY-IDS
  (seteqv 12 13 14 15 16 17 45 82 84 104 106 107 129 1911 1912))

(define (select-safe-mule-mineral-patch-tag ref-x ref-y townhalls mineral-fields enemy-units)
  (define completed-grounded-ths
    (filter (lambda (th)
              (and (macro-th-info? th)
                   (macro-th-info-completed? th)
                   (not (macro-th-info-flying? th))
                   (not (memq (macro-th-info-sym th)
                              '(command-center-flying orbital-command-flying)))))
            townhalls))
  (cond
    [(or (null? completed-grounded-ths) (null? mineral-fields)) 0]
    [else
     (define danger-xys
       (for/list ([e (in-list enemy-units)]
                  #:when (and (macro-enemy-info? e)
                              (let ([sym (macro-enemy-info-sym e)]
                                    [tid (macro-enemy-info-type-id e)])
                                (not (or (and (symbol? sym)
                                              (set-member? SC2-MULE-HARMLESS-ENEMY-SYMS sym))
                                         (and (not (symbol? sym))
                                              (exact-integer? tid)
                                              (set-member? SC2-MULE-HARMLESS-ENEMY-IDS tid)))))))
         (cons (exact->inexact (macro-enemy-info-x e))
               (exact->inexact (macro-enemy-info-y e)))))
     (define safe-ths
       (filter (lambda (th)
                 (define tx (exact->inexact (macro-th-info-x th)))
                 (define ty (exact->inexact (macro-th-info-y th)))
                 (for/and ([exy (in-list danger-xys)])
                   (define dx (- tx (car exy)))
                   (define dy (- ty (cdr exy)))
                   (or (> (abs dx) 12.5)
                       (> (abs dy) 12.5)
                       (> (+ (* dx dx) (* dy dy)) 156.25))))
               completed-grounded-ths))
     (cond
       [(null? safe-ths) 0]
       [else
        (define safe-th-xys
          (for/list ([th (in-list safe-ths)])
            (cons (exact->inexact (macro-th-info-x th))
                  (exact->inexact (macro-th-info-y th)))))
        (define fallback-th
          (or (findf (lambda (th) (eq? (macro-th-info-sym th) 'orbital-command)) safe-ths)
              (first safe-ths)))
        (define rx (exact->inexact (if (real? ref-x) ref-x (macro-th-info-x fallback-th))))
        (define ry (exact->inexact (if (real? ref-y) ref-y (macro-th-info-y fallback-th))))
        (define best-tag 0)
        (define best-score +inf.0)
        (for ([m (in-list mineral-fields)]
              #:when (and (macro-mineral-info? m)
                          (macro-mineral-info-visible? m)
                          (let ([mc (macro-mineral-info-contents m)])
                            (or (= mc 0) (>= mc 150)))))
          (define mx (exact->inexact (macro-mineral-info-x m)))
          (define my (exact->inexact (macro-mineral-info-y m)))
          (when (and (for/or ([txy (in-list safe-th-xys)])
                       (define dx (- mx (car txy)))
                       (define dy (- my (cdr txy)))
                       (and (<= (abs dx) 12.0)
                            (<= (abs dy) 12.0)
                            (<= (+ (* dx dx) (* dy dy)) 144.0)))
                     (for/and ([exy (in-list danger-xys)])
                       (define dx (- mx (car exy)))
                       (define dy (- my (cdr exy)))
                       (or (> (abs dx) 11.0)
                           (> (abs dy) 11.0)
                           (> (+ (* dx dx) (* dy dy)) 121.0))))
            (define mc (macro-mineral-info-contents m))
            (define sc (- (* 0.35 (dist2d rx ry mx my))
                          (* 0.002 (if (= mc 0) 1500 mc))))
            (when (< sc best-score)
              (set! best-score sc)
              (set! best-tag (macro-mineral-info-tag m)))))
        best-tag])]))

;; -----------------------------------------------------------------------------
;; 5. Protoss Nexus Energy Recharge (`4126`) vs Chrono Boost (`3755`) Policy
;; -----------------------------------------------------------------------------

(define (caster-dry-for-recharge? c)
  (and (macro-caster-info? c)
       (not (macro-caster-info-hallucination? c))
       (let ([sym (macro-caster-info-sym c)]
             [en (exact->inexact (macro-caster-info-energy c))])
         ;; L63B (`#1752` Bug #2A): Any Protoss spellcaster (`high-templar`/`oracle`/`sentry`/`mothership`)
         ;; below `100.0e` (< 50% max energy) is eligible for Nexus Energy Recharge (`4126`).
         (and (memq sym '(high-templar oracle sentry mothership))
              (< en 100.0)))))

(define (score-protoss-caster-recharge-priority
         sym
         #:loop [cur-loop 0]
         #:caster-energy [caster-energy 40.0]
         #:oracle-count [oracle-count 0]
         #:recharge-available? [recharge-available? (sc2-ability-live-available? 4126)])
  (score-caster-recharge-internal sym cur-loop caster-energy oracle-count #f #f #f recharge-available?))

(define (score-caster-recharge-internal
         sym cur-loop caster-energy oracle-count
         enemy-units-present? under-pressure? front-defensive-sentry? recharge-available?)
  (define en (exact->inexact caster-energy))
  (cond
    [(and (eq? sym 'sentry)
          (< en 75.0) ; sc2-constant: < 75e lacks Guardian Shield (75e) or Force Field + Shield combo
          (or under-pressure? front-defensive-sentry?))
     935.0] ; governor-param: front/1-2b defensive <75e Sentry beats rear HighTemplar (910) & Oracle (885.5)
    [(eq? sym 'high-templar)
     (if (and (>= en 75.0) (or enemy-units-present? under-pressure?)) ; sc2-constant: >= 75e already holds 1 Psi Storm
         875.0 ; governor-param: top-off HT with 1 Storm yields to <75e defensive Sentry (895.0)
         910.0)]
    [(and (eq? sym 'sentry)
          (< en 75.0) ; sc2-constant: < 75e defensive Sentry energy floor
          (or enemy-units-present? under-pressure?))
     895.0] ; governor-param: <75e combat Sentry beats rear/spawn Oracle (885.5 / 800.0)
    ;; SC2 5.0.14 (`4126`) Spawn Overcharge (`885.0`): proactively boost a newly spawned
    ;; first `oracle` (`< 50e`) or pre-3:30 (`<= 210s`) `sentry` (`< 50e`).
    [(and recharge-available?
          (< en 50.0) ; sc2-constant: < 50e freshly spawned caster below Stasis/Hallucination threshold
          (or (and (eq? sym 'oracle) (= oracle-count 1))
              (and (eq? sym 'sentry)
                   (> cur-loop 0)
                   (<= cur-loop (SC2-SECONDS->FRAMES 210.0)))))
     (if (eq? sym 'oracle) 885.5 885.0)]
    [(memq sym '(oracle mothership)) 800.0]
    [else 740.0]))

;; Selects the single safest home Nexus tag holding a 50e Strategic Recall (`3757`) reserve
;; when our main combat army (`>= 24` supply) is `> 45.0t` from our nearest Nexus and
;; `(recall-cooldown == 0)` on at least one Nexus.
(define (select-recall-reserve-nexus-tag
         ready-nexuses
         #:army-supply [army-supply 0.0]
         #:army-dist-from-nexus [army-dist-from-nexus 0.0]
         #:recall-off-cooldown? [recall-off-cooldown? #t]
         #:enemy-x [enemy-x #f]
         #:enemy-y [enemy-y #f]
         #:perception [fp #f])
  (define valid-nxs
    (filter (lambda (nx)
              (and (macro-nexus-info? nx)
                   (exact-integer? (macro-nexus-info-tag nx))
                   (> (macro-nexus-info-tag nx) 0)))
            ready-nexuses))
  (cond
    [(or (null? valid-nxs) (not recall-off-cooldown?)) #f]
    [else
     (define eff-army-sup
       (cond
         [(and (real? army-supply) (> army-supply 0.0)) (exact->inexact army-supply)]
         [(frame-perception? fp) (exact->inexact (fp-ally-army-supply fp))]
         [else 0.0]))
     (define eff-army-dist
       (cond
         [(and (real? army-dist-from-nexus) (> army-dist-from-nexus 0.0))
          (exact->inexact army-dist-from-nexus)]
         [(and (frame-perception? fp) (pair? (frame-perception-ally-combat-units fp)))
          (define c-units (frame-perception-ally-combat-units fp))
          (define-values (sx sy cnt)
            (for/fold ([ax 0.0] [ay 0.0] [n 0]) ([u (in-list c-units)])
              (if (and (hash? u) (real? (hash-ref u 'x #f)) (real? (hash-ref u 'y #f)))
                  (values (+ ax (exact->inexact (hash-ref u 'x 0.0)))
                          (+ ay (exact->inexact (hash-ref u 'y 0.0)))
                          (add1 n))
                  (values ax ay n))))
          (if (> cnt 0)
              (let ([cx (/ sx (exact->inexact cnt))]
                    [cy (/ sy (exact->inexact cnt))])
                (apply min
                       (for/list ([nx (in-list valid-nxs)])
                         (dist2d cx cy (macro-nexus-info-x nx) (macro-nexus-info-y nx)))))
              0.0)]
         [else 0.0]))
     (cond
       [(or (< eff-army-sup 24.0) ; pro-data: >= 24-supply committed push army
            (<= eff-army-dist 45.0)) ; physics: > 45.0t deep territory beyond walk-back rescue
        #f]
       [else
        (define (nexus-safety-score nx)
          (define en (exact->inexact (macro-nexus-info-energy nx)))
          (define ready-bonus (if (>= en 50.0) 1000.0 0.0)) ; sc2-constant: >= 50e Recall ready
          (define enemy-dist
            (if (and (real? enemy-x) (real? enemy-y))
                (dist2d (macro-nexus-info-x nx) (macro-nexus-info-y nx) enemy-x enemy-y)
                0.0))
          (+ ready-bonus enemy-dist))
        (define safest-nx
          (first (sort valid-nxs
                       (lambda (a b)
                         (define sa (nexus-safety-score a))
                         (define sb (nexus-safety-score b))
                         (if (= sa sb)
                             (< (macro-nexus-info-tag a) (macro-nexus-info-tag b))
                             (> sa sb))))))
        (macro-nexus-info-tag safest-nx)])]))

;; Generalized Nexus tactical energy reserve predicate: returns `#t` when a Nexus has `< 100.0e`
;; and must hold `50e` unspent by Chrono either for an approaching dry caster (`4126`) OR as the
;; single safest home Strategic Recall (`3757`) reserve Nexus.
(define (nexus-tactical-energy-reserve?
         nx-or-tag
         #:nexus-energy [nexus-energy #f]
         #:recall-reserve-nexus-tag [recall-reserve-nexus-tag #f]
         #:dry-caster-near? [dry-caster-near? #f])
  (define nx-tag
    (cond
      [(macro-nexus-info? nx-or-tag) (macro-nexus-info-tag nx-or-tag)]
      [(exact-integer? nx-or-tag) nx-or-tag]
      [else #f]))
  (define nx-en
    (cond
      [(real? nexus-energy) (exact->inexact nexus-energy)]
      [(macro-nexus-info? nx-or-tag) (exact->inexact (macro-nexus-info-energy nx-or-tag))]
      [else 50.0]))
  (and (< nx-en 100.0) ; sc2-constant: < 100e cannot spend 50e Chrono and retain 50e tactical reserve
       (or dry-caster-near?
           (and (exact-integer? recall-reserve-nexus-tag)
                (exact-integer? nx-tag)
                (= nx-tag recall-reserve-nexus-tag)))))

(define (evaluate-protoss-nexus-recharge-policy
         #:ready-nexuses ready-nexuses
         #:ally-casters ally-casters
         #:enemy-units-present? enemy-units-present?
         #:recharge-available? recharge-available?
         #:recharge-off-cooldown? recharge-off-cooldown?
         #:loop [cur-loop 0]
         #:army-supply [army-supply 0.0]
         #:army-dist-from-nexus [army-dist-from-nexus 0.0]
         #:recall-off-cooldown? [recall-off-cooldown? #t]
         #:enemy-x [enemy-x #f]
         #:enemy-y [enemy-y #f]
         #:perception [fp #f]
         #:cast-range [cast-range (sc2-spell-cast-range 'nexus-energy-recharge 14.5)]
         #:approach-hold-range [approach-hold-range (+ (exact->inexact cast-range) 4.0)])
  (define eff-under-pressure?
    (and (<= (length ready-nexuses) 2) ; pro-data: <= 2-base defensive Force Field / Guardian Shield window
         (or (and (frame-perception? fp) (fp-enemy-near-th-38? fp))
             (and (real? enemy-x) (real? enemy-y)
                  (for/or ([nx (in-list ready-nexuses)])
                    (and (macro-nexus-info? nx)
                         (<= (dist2d (macro-nexus-info-x nx) (macro-nexus-info-y nx) enemy-x enemy-y)
                             38.0))))))) ; physics: <= 38.0t enemy pressure near 1-2 base Nexus
  (define eff-cast-range (exact->inexact cast-range))
  (define eff-hold-range (max eff-cast-range (exact->inexact approach-hold-range)))
  (define recall-reserve-tag
    (select-recall-reserve-nexus-tag
     ready-nexuses
     #:army-supply army-supply
     #:army-dist-from-nexus army-dist-from-nexus
     #:recall-off-cooldown? recall-off-cooldown?
     #:enemy-x enemy-x
     #:enemy-y enemy-y
     #:perception fp))
  (define recall-hold-set
    (if recall-reserve-tag
        (let ([rnx (findf (lambda (nx)
                            (and (macro-nexus-info? nx)
                                 (= (macro-nexus-info-tag nx) recall-reserve-tag)
                                 (< (exact->inexact (macro-nexus-info-energy nx)) 100.0))) ; sc2-constant: 100e = 50e Chrono + 50e Recall
                          ready-nexuses)])
          (if rnx (seteqv recall-reserve-tag) (seteqv)))
        (seteqv)))
  (cond
    [(or (not recharge-available?)
         (not recharge-off-cooldown?)
         (null? ready-nexuses)
         (null? ally-casters))
     (protoss-nexus-recharge-decision #f #f recall-hold-set)]
    [else
     (define total-oracles
       (count (lambda (c)
                (and (macro-caster-info? c)
                     (not (macro-caster-info-hallucination? c))
                     (eq? (macro-caster-info-sym c) 'oracle)))
              ally-casters))
     (define dry-casters (filter caster-dry-for-recharge? ally-casters))
     (cond
       [(null? dry-casters)
        (protoss-nexus-recharge-decision #f #f recall-hold-set)]
       [else
        (define cast-nx-tag #f)
        (define cast-tgt-tag #f)
        (define hold-tags (mutable-seteqv))
        (for ([rt (in-set recall-hold-set)]) (set-add! hold-tags rt))
        (for ([nx (in-list ready-nexuses)]
              #:when (and (macro-nexus-info? nx)
                          (exact-integer? (macro-nexus-info-tag nx))
                          (> (macro-nexus-info-tag nx) 0)
                          (>= (exact->inexact (macro-nexus-info-energy nx)) 50.0))) ; sc2-constant: 50e Recharge cost
          (define nx-tag (macro-nexus-info-tag nx))
          (define nx-en (exact->inexact (macro-nexus-info-energy nx)))
          (define nxx (macro-nexus-info-x nx))
          (define nxy (macro-nexus-info-y nx))
          (define in-range-dry-hts
            (filter (lambda (hc)
                      (and (eq? (macro-caster-info-sym hc) 'high-templar)
                           (< (exact->inexact (macro-caster-info-energy hc)) 75.0) ; sc2-constant: < 75e lacks Psi Storm
                           (<= (dist2d nxx nxy (macro-caster-info-x hc) (macro-caster-info-y hc))
                               eff-cast-range)))
                    dry-casters))
          (define-values (best-cast-c _cast-prio _cast-d any-hold?)
            (for/fold ([bc #f] [bp -1.0] [bd +inf.0] [hold? #f]) ([c (in-list dry-casters)])
              (define d (dist2d nxx nxy (macro-caster-info-x c) (macro-caster-info-y c)))
              (cond
                [(<= d eff-cast-range)
                 (define front-sentry?
                   (and enemy-units-present?
                        (eq? (macro-caster-info-sym c) 'sentry)
                        (< (exact->inexact (macro-caster-info-energy c)) 75.0) ; sc2-constant: < 75e Sentry
                        (pair? in-range-dry-hts)
                        (for/and ([ht (in-list in-range-dry-hts)])
                          (define d-ht-nx (dist2d nxx nxy (macro-caster-info-x ht) (macro-caster-info-y ht)))
                          (or (<= (+ d-ht-nx 0.5) d) ; physics: rear HT sits >= 0.5t closer to home Nexus than front Sentry
                              (and (real? enemy-x) (real? enemy-y)
                                   (<= (+ (dist2d (macro-caster-info-x c) (macro-caster-info-y c) enemy-x enemy-y) 0.5)
                                       (dist2d (macro-caster-info-x ht) (macro-caster-info-y ht) enemy-x enemy-y))))))) ; physics: Sentry >= 0.5t closer to enemy
                 (let ([p (score-caster-recharge-internal
                           (macro-caster-info-sym c)
                           cur-loop
                           (macro-caster-info-energy c)
                           total-oracles
                           enemy-units-present?
                           eff-under-pressure?
                           front-sentry?
                           recharge-available?)])
                   (if (or (> p bp) (and (= p bp) (< d bd)))
                       (values c p d #t)
                       (values bc bp bd #t)))]
                [(<= d eff-hold-range)
                 (values bc bp bd #t)]
                [else
                 (values bc bp bd hold?)])))
          (cond
            [(and (not cast-nx-tag)
                  best-cast-c
                  (exact-integer? (macro-caster-info-tag best-cast-c))
                  (> (macro-caster-info-tag best-cast-c) 0))
             (set! cast-nx-tag nx-tag)
             (set! cast-tgt-tag (macro-caster-info-tag best-cast-c))]
            [(and (not cast-nx-tag) any-hold? (< nx-en 100.0)) ; sc2-constant: < 100e hold for Recharge
             (set-add! hold-tags nx-tag)]))
        (when (and cast-nx-tag (not (set-member? recall-hold-set cast-nx-tag)))
          (set-remove! hold-tags cast-nx-tag))
        (protoss-nexus-recharge-decision
         cast-nx-tag
         cast-tgt-tag
         (for/seteqv ([t (in-set hold-tags)]) t))])]))

(define EARLY-CHRONO-RECHARGE-YIELD-CASTER-SYMS
  (seteq 'high-templar 'sentry 'oracle 'mothership))

(define (select-early-probe-chrono-pairs
         #:loop cur-loop
         #:worker-count worker-count
         #:ready-nexuses ready-nexuses
         #:ally-casters ally-casters
         #:enemy-units-present? enemy-units-present?
         #:recharge-available? recharge-available?
         #:recharge-off-cooldown? [recharge-off-cooldown? #t]
         #:caster-ready? caster-ready?
         #:target-ready? target-ready?)
  (cond
    [(or (>= cur-loop 6720)
         (>= worker-count 34)
         (and (>= cur-loop 5376) (>= worker-count 28))
         (null? ready-nexuses))
     '()]
    [else
     ;; L63B (`#1752` Bug #2A): Widen `Sec 6b` Probe Chrono yield radius to `20.0t` and gate
     ;; yield on `recharge-off-cooldown?` so Probe Chrono yields `50..99e` ONLY when Recharge is
     ;; actually off cooldown and a dry caster (`< 100.0e`) is within `20.0t`!
     (define eff-yield-range
       (max 20.0 (exact->inexact (sc2-spell-cast-range 'nexus-energy-recharge 14.5))))
     (define (low-energy-caster-near-nexus? nx)
       (and recharge-available?
            recharge-off-cooldown?
            (< (exact->inexact (macro-nexus-info-energy nx)) 100.0)
            (ormap (lambda (c)
                     (and (caster-dry-for-recharge? c)
                          (<= (dist2d (macro-nexus-info-x nx) (macro-nexus-info-y nx)
                                      (macro-caster-info-x c) (macro-caster-info-y c))
                              eff-yield-range)))
                   ally-casters)))
     (define probe-training-unboosted
       (filter (lambda (nx)
                 (and (macro-nexus-info? nx)
                      (macro-nexus-info-training-probe? nx)
                      (not (macro-nexus-info-chrono-buffed? nx))
                      (target-ready? (macro-nexus-info-tag nx))))
               ready-nexuses))
     (cond
       [(null? probe-training-unboosted) '()]
       [else
        (define claimed-tgts (mutable-seteqv))
        (define pairs '())
        (for ([caster-nx (in-list ready-nexuses)]
              #:when (and (macro-nexus-info? caster-nx)
                          (>= (exact->inexact (macro-nexus-info-energy caster-nx))
                              (exact->inexact SC2-NEXUS-CHRONO-BOOST-ENERGY))
                          (not (low-energy-caster-near-nexus? caster-nx))
                          (caster-ready? (macro-nexus-info-tag caster-nx))))
          (define ctag (macro-nexus-info-tag caster-nx))
          (define tgt-nx
            (or (findf (lambda (nx)
                         (and (= (macro-nexus-info-tag nx) ctag)
                              (not (set-member? claimed-tgts ctag))))
                       probe-training-unboosted)
                (findf (lambda (nx)
                         (not (set-member? claimed-tgts (macro-nexus-info-tag nx))))
                       probe-training-unboosted)))
          (when tgt-nx
            (define ttag (macro-nexus-info-tag tgt-nx))
            (set-add! claimed-tgts ttag)
            (set! pairs (cons (cons ctag ttag) pairs))))
        (reverse pairs)])]))

;; A unit in transit cannot dodge or fight back. Compute aircraft reach
;; once per batch from visible combatants. A Liberator covers its observed
;; target circle, not the area underneath the aircraft.
(define (warp-in-air-coverage fp clearance)
  (for/list ([u (in-list (frame-perception-enemy-air-combat fp))]
             #:when (eqv? (hash-ref u 'display-type 1) 1)
             #:do [(define sym (hash-ref u 'type #f))]
             #:when (and (not (memq sym '(liberator liberator-ag)))
                         (hash-has-key? SC2-UNIT-COMBAT-STATS-TABLE sym)
                         (sc2-unit-can-attack-ground? sym)
                         (real? (hash-ref u 'x #f)) (real? (hash-ref u 'y #f)))
             #:do [(define stats (sc2-unit-combat-stats sym))]
             #:when (positive? (hash-ref stats 'ground-range)))
    (vector (hash-ref u 'x) (hash-ref u 'y)
            (+ (hash-ref stats 'ground-range) (hash-ref stats 'radius) clearance))))

(define (warp-in-exposed? circles x y)
  (for/or ([zone (in-list circles)])
    (<= (+ (sqr (- x (vector-ref zone 0))) (sqr (- y (vector-ref zone 1))))
        (sqr (vector-ref zone 2)))))

(define (pylon-warp-delay-distance fp x y ready?)
  ;; Score the extra warp time in travel tiles. Replay tracker Init to
  ;; Done spans 81 or 256 loops. Use base Zealot speed for the shared
  ;; field ranking, since one batch may contain several unit types.
  (define fast?
    (fp-grid-ormap-within
     (frame-perception-ally-all-grid fp) x y SC2-NEXUS-FAST-WARP-RADIUS
     (lambda (e d2)
       (define u (fp-entry-unit e))
       (and (not (hash-ref u 'in-transit? #f))
            (case (fp-entry-sym e)
              [(nexus) (positive? (hash-ref u 'build-progress 1.0))]
              [(warp-gate)
               (and (<= d2 (* 6.5 6.5)) ; physics: Pylon power radius
                    (ready? u) (hash-ref u 'powered? #t))]
              [else #f])))))
  (if fast? 0.0
      (* (hash-ref (sc2-unit-combat-stats 'zealot) 'speed)
         (/ (- 256.0 81.0) SC2-FASTER-FPS)))) ; physics: measured slow and fast warp durations

;; Between the Cannon and the mineral line a fast warp can finish while
;; the Cannon fires. Do not extend this exception to a slow field.
(define (fast-home-warp? fp x y dist-home ready?)
  (and (<= dist-home 22.0) ; physics: main reinforcement radius
       (positive? (fp-ally-count fp 'photon-cannon))
       (positive? (fp-enemy-count fp 'zergling))
       (zero? (pylon-warp-delay-distance fp x y ready?))))

(define (cannon-covered-warp? fp x y ready?)
  (and (fp-grid-ormap-within
        (frame-perception-ally-all-grid fp) x y 7.0 ; physics: Cannon ground range
        (lambda (e _)
          (and (eq? (fp-entry-sym e) 'photon-cannon)
               (ready? (fp-entry-unit e))
               (hash-ref (fp-entry-unit e) 'powered? #t))))
       (not (fp-grid-ormap-within
             (frame-perception-enemy-all-grid fp) x y 14.0 ; physics: local siege and escort range
             (lambda (e _)
               (and (fp-entry-combat? e) (not (eq? (fp-entry-sym e) 'zergling))))
             #:include-bldgs? #f))))

(define (score-warp-reinforcement fp x y ready? dist-home dist-nat dist-front
                                  #:breach? acute-main-breach? #:forward? want-forward-warp?
                                  #:safe? ps-safe? #:on-camera? on-cam? #:prism? is-prism?
                                  #:outer? fwd-outer-pylon? #:proxy-penalty unescorted-proxy-pen)
  ;; Lower scores arrive sooner within the same safety and camera tier.
  (define prism-safe? (and is-prism? ps-safe?))
  (define delay (if is-prism? 0.0 (pylon-warp-delay-distance fp x y ready?)))
  (define travel (+ dist-front delay))
  (cond
    [acute-main-breach?
     ;; A slow remote warp leaves the main undefended through both the
     ;; warp and the walk back. Prefer a clear tile at a contested home
     ;; Pylon. The caller still checks the individual tile for threats.
     (define stranded? (and (> dist-home 22.0) (positive? delay))) ; physics: beyond main defense radius
     (define penalty 25000.0) ; governor-param: existing contested field penalty
     (+ (if stranded? penalty 0.0)
        (if ps-safe? 0.0 penalty)
        (cond
          [(and (not is-prism?) (<= dist-home 22.0)) ; physics: <=22.0t Main base Pylon
           (+ -10000.0 (if on-cam? 0.0 500.0))] ; governor-param: reinforce Main breach immediately
          [(and (not is-prism?) (<= dist-nat 18.0)) ; physics: <=18.0t Natural Pylon secondary defense
           (+ -5000.0 (if on-cam? 0.0 500.0))]
          [else 5000.0]) ; governor-param: distant forward Pylons/Prisms deprioritized during acute Main breach
        (+ dist-home delay))]
    [want-forward-warp?
     (cond
       [(not ps-safe?)
        (+ 25000.0 travel)] ; governor-param: +25000.0 contested/lethal-AA penalty
       [prism-safe?
        (+ -10000.0 travel (if on-cam? -2.0 0.0))] ; governor-param: Tier 1 live safe Phasing Warp Prism (0 off-screen penalty)
       ;; A fast field behind the front can deliver reinforcements before
       ;; a slow warp at the fight. Compare arrival on the same scale.
       [(and (zero? unescorted-proxy-pen) (or fwd-outer-pylon? (zero? delay)))
        (+ -5000.0 (* 2.0 travel) (if on-cam? -3.0 0.0))] ; governor-param: existing forward field and camera weights
       [else
        (+ (if on-cam? 0.0 500.0) unescorted-proxy-pen travel)])] ; governor-param: slow rear fallback
    [else
     (+ (if (not ps-safe?) 25000.0 0.0) ; governor-param: +25000.0 contested Pylon/Prism penalty
        (if on-cam? -1000.0 0.0) ; governor-param: routine single-gate warp prefers co-screen power field
        (if prism-safe? -500.0 0.0)
        unescorted-proxy-pen
        travel)]))

(define (gateway-in-pylon-field? fp b ready?)
  ;; Predict power at completion only. Live power still decides cast legality.
  (define x (hash-ref b 'x #f))
  (define y (hash-ref b 'y #f))
  (and (frame-perception? fp) (real? x) (real? y)
       (fp-grid-nearest
        (frame-perception-ally-all-grid fp)
        (exact->inexact x) (exact->inexact y) 6.5 ; physics: Pylon field radius in tiles
        #:pred (lambda (e)
                 (and (eq? (fp-entry-sym e) 'pylon)
                      (ready? (fp-entry-unit e))
                      (not (hash-ref (fp-entry-unit e) 'in-transit? #f)))))))

;; Build orders name products (Stalker, Blink), while Chrono targets the
;; structure producing them. Only the front order benefits immediately.
(define (select-playbook-chrono-target buildings hints fp frame enemy-race energy
                                       ready? order-count structure-symbol order-symbol
                                       #:opening [opening 'normal] #:observe [observe #f])
  (define first-product (and (pair? hints) (car hints)))
  ;; Both sampled fast-pool Zealot openings used the second cast on the
  ;; first Gateway. Before scout contact, keep one cast only while it builds.
  (define pool? (eq? opening 'early-pool))
  (define save-for-gate? #f)
  (define gate-state 'none)
  (define opening-gate? (memq opening '(unscouted early-pool)))
  (define trace? (and observe (eq? enemy-race 'Zerg) (frame-perception? fp)
                      (zero? (fp-ally-army-supply fp)) (= (fp-ally-count fp 'nexus) 1))) ; physics: one base before the first defender
  (define reserve-producer
    (case first-product
      [(void-ray) 'stargate]
      [(immortal) (and (eq? enemy-race 'Protoss) 'robotics-facility)]
      [else #f]))
  (define-values (best best-rank ranged-boosted? waiting-producer?)
    (for/fold ([best #f] [rank +inf.0] [boosted? #f] [waiting? #f])
              ([b (in-list buildings)])
      (define powered? (hash-ref b 'powered? #t))
      (define producer? (and reserve-producer (eq? (structure-symbol b) reserve-producer)))
      (define buffs (hash-ref b 'buffs '()))
      (define active? (and (list? buffs) (or (memv 281 buffs) (memq 'chrono-boost buffs))))
      (define ready-now? (ready? b))
      (when (and (or opening-gate? trace?)
                 (eq? (structure-symbol b) 'gateway)
                 (not (hash-ref b 'in-transit? #f))
                 (positive? (hash-ref b 'build-progress 0.0)))
        (define state
          (cond [ready-now? (if powered? 'ready 'offline)]
                [powered? 'warping]
                [(gateway-in-pylon-field? fp b ready?) 'warping-covered]
                [else 'warping-unpowered]))
        (unless save-for-gate? (set! gate-state state))
        (when (and opening-gate? (memq state '(warping warping-covered)))
          (set! save-for-gate? #t)))
      (cond
        [(not powered?) (values best rank boosted? waiting?)]
        [(not ready-now?)
         ;; A Gateway can spend the last cast just before the Robo finishes.
         ;; A planned foundation has no production to wait for yet.
         (values best rank boosted?
                 (or waiting? (and producer? (eq? first-product 'immortal)
                                   (positive? (hash-ref b 'build-progress 0.0))
                                   (not (hash-ref b 'in-transit? #f)))))]
        [(zero? (order-count b))
         (when (and pool? (not active?) (eq? (structure-symbol b) 'gateway))
           (set! save-for-gate? #t))
         (values best rank boosted? (or waiting? (and producer? (not active?))))]
        [active?
         (values best rank (or boosted? (memq (order-symbol b) '(adept stalker))
                               (and pool? (memq (order-symbol b) '(zealot sentry)))) waiting?)]
        [else
         (define product (order-symbol b))
         (define priority
           (or (and pool? (eq? (structure-symbol b) 'gateway)
                    (memq product '(zealot adept stalker sentry)) -1)
               (and product (index-of hints product eq?))
               (index-of hints (structure-symbol b) eq?)
               +inf.0))
         (if (or (not best) (< priority rank))
             (values b priority boosted? waiting?)
             (values best rank boosted? waiting?))])))
  ;; Keep one cast for the first ranged defender while the Core finishes.
  ;; Stop waiting after one boost duration beyond the last observed opener.
  (define hold-probe?
    (and best (eq? (order-symbol best) 'probe)
         (eq? enemy-race 'Terran) (memq 'adept hints) (memq 'stalker hints)
         (not ranged-boosted?)
         (< energy (* 2 SC2-NEXUS-CHRONO-BOOST-ENERGY))
         (<= (SC2-SECONDS->FRAMES 100.0) frame ; pro-data: first Gateway cast in 143 PvT openers, 100.0 to 132.2s
             (SC2-SECONDS->FRAMES (+ 132.2 20.0))) ; physics: 20s boost duration
         (positive? (fp-ally-count fp 'gateway))
         (positive? (fp-ally-total-count fp 'cybernetics-core))
         (zero? (+ (fp-ally-count fp 'stalker) (fp-ally-count fp 'adept)))))
  ;; Save only the last cast for the opening unit. Release it for home
  ;; defense, on first spawn, or at the end of the attack window.
  (define hold-for-production?
    (and waiting-producer? best (positive? best-rank)
         (< energy (* 2 SC2-NEXUS-CHRONO-BOOST-ENERGY))
         (< frame (SC2-SECONDS->FRAMES
                   (if (eq? first-product 'immortal) 265.0 230.0))) ; pro-data: hit minimum plus 40s
         (frame-perception? fp) (not (fp-enemy-near-th-14? fp))
         (zero? (fp-ally-count fp first-product))))
  (define hold-for-gate?
    (and save-for-gate? (not ranged-boosted?) best (eq? (order-symbol best) 'probe)
         (< energy (* 2 SC2-NEXUS-CHRONO-BOOST-ENERGY))))
  (define target (and (not hold-for-gate?) (not hold-probe?) (not hold-for-production?) best))
  (when trace?
    (observe (list opening gate-state (and best (order-symbol best))
                   (cond [hold-for-gate? 'reserve-gateway]
                         [target (structure-symbol target)]
                         [else 'wait]))))
  target)

;; -----------------------------------------------------------------------------
;; 6. Loop 64 A5 (`#1755`, Graph 20): Dynamic Phase & Situation Protoss Chrono Boost Policy
;; -----------------------------------------------------------------------------
;; Pro GM calibration (`n=402`):
;;   - 0-4m (`< 5376f` & `< 34w`): Nexus 900 > CyberCore/WarpGate 850 > Robo/Stargate 820 > Gateway 700.
;;   - Sharp 4:00 Pivot (`>= 5376f` OR `>= 34w`): TechUpgrades (950) > Robo (900) > Stargate (860) >
;;     Nexus (600 ONLY when `< 56w` AND no Tech/Robo/SG busy AND (`nx-en >= 100e` or no dry caster near)).
;;   - NEVER Chrono `gateway`/`warp-gate` at `>= 4:00` (even `under-pressure? = #t`!) unless
;;     `nx-en >= 150e` (cap bleed) OR (`0` Tech/Robo/SG busy AND `main-base-breach?` AND `army-supply < 6.0`).

(define PROTOSS-CHRONO-TECH-UPGRADE-SYMS
  (seteq 'forge 'twilight-council 'cybernetics-core 'robotics-bay
         'templar-archive 'fleet-beacon 'dark-shrine))

(define PROTOSS-CHRONO-TECH-OR-ROBO-SYMS
  (seteq 'forge 'twilight-council 'cybernetics-core 'robotics-bay
         'templar-archive 'fleet-beacon 'dark-shrine
         'robotics-facility 'stargate))

(define PROTOSS-CHRONO-GATE-SYMS
  (seteq 'gateway 'warp-gate))

(define (score-protoss-chrono-target-policy
         target-sym
         #:loop [cur-loop 0]
         #:worker-count [worker-count 0]
         #:nexus-energy [nexus-energy 50.0]
         #:has-busy-tech-or-robo? [has-busy-tech-or-robo? #f]
         #:dry-caster-near? [dry-caster-near? #f]
         #:tactical-energy-reserve? [tactical-energy-reserve? #f]
         #:has-ally-caster? [has-ally-caster? #f]
         #:early-ling-or-worker-rush? [early-ling-or-worker-rush? #f]
         #:early-gate-defenders [early-gate-defenders 0]
         #:under-pressure? [under-pressure? #f]
         #:main-base-breach? [main-base-breach? #f]
         #:army-supply [army-supply 0.0]
         #:facility-override-pressure? [facility-override-pressure? #f]
         #:mineral-override-pressure? [mineral-override-pressure? #f])
  (void has-ally-caster?)
  (define sym (if (symbol? target-sym) target-sym 'unknown))
  (define nx-en (exact->inexact nexus-energy))
  (define army-sup (exact->inexact army-supply))
  (define reserve-hold-active?
    (and tactical-energy-reserve?
         (< nx-en 100.0) ; sc2-constant: 50e Chrono + 50e Recall reserve = 100e
         (not main-base-breach?)))
  (define post-4m-pivot?
    (or (>= cur-loop 5376)
        (>= worker-count 34)))
  (cond
    [reserve-hold-active? -1.0]
    [(not post-4m-pivot?)
     ;; Phase 0-4m (`< 5376f` & `< 34w`)
     (cond
       [(and early-ling-or-worker-rush?
             (eq? sym 'nexus)
             (< early-gate-defenders 2))
        -1.0]
       [(and early-ling-or-worker-rush?
             (or (set-member? PROTOSS-CHRONO-GATE-SYMS sym)
                 (memq sym '(robotics-facility stargate))))
        960.0]
       [(eq? sym 'nexus)
        (if (or (>= nx-en 100.0) (not dry-caster-near?)) 900.0 -1.0)]
       [(eq? sym 'cybernetics-core) 850.0]
       [(set-member? PROTOSS-CHRONO-TECH-UPGRADE-SYMS sym) 840.0]
       [(eq? sym 'robotics-facility) 820.0]
       [(eq? sym 'stargate) 815.0]
       [(set-member? PROTOSS-CHRONO-GATE-SYMS sym) 700.0]
       [else -1.0])]
    [else
     ;; Sharp 4:00 Pivot (`>= 5376f` OR `>= 34w`): TechUpgrades > Robo > Stargate > Nexus; suppress Gateway!
     ;; Loop 65 (`#1831`): On active main-base breach under pressure, promote busy Robo (`958.0`) ahead of
     ;; Forge upgrades so emergency Immortals/Colossi pop faster, while preserving peaceful Tech > Robo!
     (cond
       [(and under-pressure? main-base-breach? (eq? sym 'robotics-facility)) 958.0]
       [(memq sym '(forge twilight-council templar-archive robotics-bay)) 955.0]
       [(eq? sym 'cybernetics-core) 952.0]
       [(set-member? PROTOSS-CHRONO-TECH-UPGRADE-SYMS sym) 950.0]
       [(eq? sym 'robotics-facility) (if facility-override-pressure? 925.0 900.0)]
       [(eq? sym 'stargate) (if facility-override-pressure? 885.0 860.0)]
       [(eq? sym 'nexus)
        (cond
          ;; L64B (`#1814` Bug #4) + L67 Phase D (`#2020` Contract 2.2): Lift post-4m Nexus worker cap
          ;; `< 56 -> < 66` when no unbuffed Tech/Robo needs Chrono, add bounded `+25.0` bias under
          ;; `mineral-override-pressure?` when `< 60w` & `(not dry-caster-near?)`, plus cap-bleed at `>= 125.0e`.
          [(and (< worker-count 66)
                (not has-busy-tech-or-robo?)
                (or (>= nx-en 100.0) (not dry-caster-near?)))
           (if (and mineral-override-pressure?
                    (< worker-count 60)
                    (not dry-caster-near?))
               625.0
               600.0)]
          [(and (>= nx-en 125.0) (< worker-count 72))
           580.0]
          [else -1.0])]
       [(set-member? PROTOSS-CHRONO-GATE-SYMS sym)
        (cond
          [(and (not has-busy-tech-or-robo?)
                main-base-breach?
                (< army-sup 6.0))
           750.0]
          ;; L64B (`#1814` Bug #4): Lower post-4m Gateway/WarpGate cap-bleed `150.0e -> 100.0e`
          ;; (requiring `>= 125.0e` when `dry-caster-near?` to preserve the 50e Recharge reserve!).
          [(>= nx-en (if dry-caster-near? 125.0 100.0))
           520.0]
          [else -1.0])]
       [else -1.0])]))

(define (select-protoss-chrono-target-policy
         #:candidates candidates
         #:loop [cur-loop 0]
         #:worker-count [worker-count 0]
         #:nexus-energy [nexus-energy 50.0]
         #:has-busy-tech-or-robo? [has-busy-tech-or-robo? 'auto]
         #:dry-caster-near? [dry-caster-near? #f]
         #:tactical-energy-reserve? [tactical-energy-reserve? #f]
         #:has-ally-caster? [has-ally-caster? #f]
         #:early-ling-or-worker-rush? [early-ling-or-worker-rush? #f]
         #:early-gate-defenders [early-gate-defenders 0]
         #:under-pressure? [under-pressure? #f]
         #:main-base-breach? [main-base-breach? #f]
         #:army-supply [army-supply 0.0]
         #:facility-override-pressure? [facility-override-pressure? #f]
         #:mineral-override-pressure? [mineral-override-pressure? #f])
  (define valid-cands
    (filter macro-chrono-candidate-info? candidates))
  (cond
    [(null? valid-cands) #f]
    [else
     (define eff-busy-tech-or-robo?
       (if (eq? has-busy-tech-or-robo? 'auto)
           (ormap (lambda (c)
                    (set-member? PROTOSS-CHRONO-TECH-OR-ROBO-SYMS
                                 (macro-chrono-candidate-info-sym c)))
                  valid-cands)
           (and has-busy-tech-or-robo? #t)))
     (define-values (best-cand best-sc)
       (for/fold ([bc #f] [bs 0.0]) ([c (in-list valid-cands)])
         (define sc
           (score-protoss-chrono-target-policy
            (macro-chrono-candidate-info-sym c)
            #:loop cur-loop
            #:worker-count worker-count
            #:nexus-energy nexus-energy
            #:has-busy-tech-or-robo? eff-busy-tech-or-robo?
            #:dry-caster-near? dry-caster-near?
            #:tactical-energy-reserve? tactical-energy-reserve?
            #:has-ally-caster? has-ally-caster?
            #:early-ling-or-worker-rush? early-ling-or-worker-rush?
            #:early-gate-defenders early-gate-defenders
            #:under-pressure? under-pressure?
            #:main-base-breach? main-base-breach?
            #:army-supply army-supply
            #:facility-override-pressure? facility-override-pressure?
            #:mineral-override-pressure? mineral-override-pressure?))
         (if (and (> sc 0.0)
                  (or (not bc)
                      (> sc bs)
                      (and (= sc bs)
                           (< (macro-chrono-candidate-info-tag c)
                              (macro-chrono-candidate-info-tag bc)))))
             (values c sc)
             (values bc bs))))
     best-cand]))

;; -----------------------------------------------------------------------------
;; 7. Zerg Queen Macro Energy Policy (Inject Larva 251 vs Creep 1694 vs Transfuse Hold)
;; -----------------------------------------------------------------------------
;; Completes the 3-Race Layer-2 Macro Energy Triad:
;;   - Partitions 1 pinned Inject Queen per completed Hatchery (`25e` Inject priority,
;;     holding `50e` only on acute local injury threat for Transfuse) + mobile Creep/Defense Queens.
;;   - Accepts either transport-agnostic `macro-queen-info` / `macro-hatchery-info` descriptors
;;     or raw unit/building hashes, plus optional Layer 1 `#:perception fp`.

(define (queen-hash-protected-order? q)
  (define q-ab-id (hash-ref q 'order-ability-id 0))
  (define q-ab-sym (hash-ref q 'order-ability-sym #f))
  (or (memv q-ab-id '(251 1694 3691))
      (memq q-ab-sym '(inject-larva spawn-creep-tumor spread-creep-tumor))))

(define (hatch-hash-needs-inject? h)
  (define timer0 (hash-ref h 'queen-spawn-larva-timer 0))
  (define timer (if (real? timer0) timer0 0))
  (define bs (hash-ref h 'buffs (hash-ref h 'buff-ids '())))
  (and (<= timer 0)
       (not (and (list? bs)
                 (or (memq 'inject-larva bs)
                     (memq 'queen-spawn-larva bs)
                     (memq 'queen-spawn-larva-timer bs)
                     (memv 11 bs))))))

(define (normalize-queen-info q enemy-units live-game?)
  (cond
    [(macro-queen-info? q) q]
    [(hash? q)
     (define qid (or (hash-ref q 'id #f) (hash-ref q 'tag 0)))
     (define qx (exact->inexact (hash-ref q 'x 0.0)))
     (define qy (exact->inexact (hash-ref q 'y 0.0)))
     (define qen (exact->inexact (hash-ref q 'energy (if live-game? 0.0 SC2-QUEEN-INJECT-ENERGY))))
     (define prot? (queen-hash-protected-order? q))
     (define close-combat?
       (or (eq? (hash-ref q 'close-combat? #f) #t)
           (ormap (lambda (e)
                    (cond
                      [(macro-enemy-info? e)
                       (and (not (set-member? SC2-MULE-HARMLESS-ENEMY-SYMS (macro-enemy-info-sym e)))
                            (<= (dist2d qx qy (macro-enemy-info-x e) (macro-enemy-info-y e)) 10.0))] ; physics: <= 10.0t sole-defender combat lock guard
                      [(hash? e)
                       (define esym (or (hash-ref e 'type #f) (hash-ref e 'unit-type #f) 'unknown))
                       (and (not (and (symbol? esym) (set-member? SC2-MULE-HARMLESS-ENEMY-SYMS esym)))
                            (real? (hash-ref e 'x #f))
                            (real? (hash-ref e 'y #f))
                            (<= (dist2d qx qy (hash-ref e 'x 9999.0) (hash-ref e 'y 9999.0)) 10.0))]
                      [else #f]))
                  enemy-units)))
     (and (exact-integer? qid) (> qid 0)
          (macro-queen-info qid qx qy qen prot? close-combat?))]
    [else #f]))

(define (normalize-hatchery-info h)
  (cond
    [(macro-hatchery-info? h) h]
    [(hash? h)
     (define hid (or (hash-ref h 'id #f) (hash-ref h 'tag 0)))
     (define hx (exact->inexact (hash-ref h 'x 0.0)))
     (define hy (exact->inexact (hash-ref h 'y 0.0)))
     (define comp? (>= (exact->inexact (hash-ref h 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS))
     (define needs? (hatch-hash-needs-inject? h))
     (and (exact-integer? hid) (> hid 0)
          (macro-hatchery-info hid hx hy comp? needs?))]
    [else #f]))

(define (collect-queen-transfuse-targets fp ally-units ally-buildings)
  (define unit-candidates
    (cond
      [(frame-perception? fp) (frame-perception-ally-injured-transfuse fp)]
      [else ally-units]))
  (define u-pts
    (filter-map
     (lambda (a)
       (and (hash? a)
            (let* ([aid (or (hash-ref a 'id #f) (hash-ref a 'tag -1))]
                   [hp (hash-ref a 'hp #f)]
                   [mhp (or (hash-ref a 'max-hp #f) (hash-ref a 'hp-max #f))]
                   [ax (hash-ref a 'x #f)]
                   [ay (hash-ref a 'y #f)])
              (and (real? hp) (real? mhp) (>= mhp 85.0) ; sc2-constant: >= 85 max-HP includes 90-HP Hydralisks
                   (or (< hp (* 0.70 mhp)) (>= (- mhp hp) 60.0))
                   (>= (- mhp hp) 35.0)
                   (real? ax) (real? ay)
                   (vector aid (exact->inexact ax) (exact->inexact ay))))))
     unit-candidates))
  (define b-sources
    (cond
      [(and (pair? ally-buildings)) ally-buildings]
      [(frame-perception? fp)
       (append (frame-perception-ally-ths fp)
               (frame-perception-ally-static-def fp))]
      [else '()]))
  (define b-pts
    (filter-map
     (lambda (b)
       (and (hash? b)
            (let* ([bid (or (hash-ref b 'id #f) (hash-ref b 'tag -1))]
                   [bsym (or (hash-ref b 'type #f) (hash-ref b 'unit-type #f) 'unknown)]
                   [hp (hash-ref b 'hp #f)]
                   [mhp (or (hash-ref b 'max-hp #f) (hash-ref b 'hp-max #f))]
                   [bx (hash-ref b 'x #f)]
                   [by (hash-ref b 'y #f)])
              (and (memq bsym '(hatchery lair hive spine-crawler spore-crawler))
                   (real? hp) (real? mhp) (> mhp 0.0)
                   (< hp (* 0.70 mhp))
                   (>= (- mhp hp) 60.0)
                   (real? bx) (real? by)
                   (vector bid (exact->inexact bx) (exact->inexact by))))))
     b-sources))
  (append u-pts b-pts))

(define SC2-LOTV-MAX-LARVA-PER-HATCHERY    19)    ; sc2-constant: LotV max 19 Larva cap per Hatchery/Lair/Hive
(define SC2-ZERG-RESERVOIR-MIN-SUPPLY      175.0) ; pro-data: >= 175 supply Zerg maxout Larva reservoir window
(define SC2-ZERG-RESERVOIR-LARVA-PER-HATCH 12)    ; pro-data: 12 Larva/Hatchery target -> 48-60 Larva across 4-5 Hatches
(define SC2-ZERG-HATCH-LARVA-RADIUS        10.0)  ; physics: <= 10.0t Hatchery larva spawn/leash radius

(define (larva-entity-xy u)
  (cond
    [(fp-entry? u)
     (and (eq? (fp-entry-sym u) 'larva)
          (cons (fp-entry-x u) (fp-entry-y u)))]
    [(hash? u)
     (define sym (or (hash-ref u 'type #f) (hash-ref u 'unit-type #f)))
     (define tid (or (hash-ref u 'type-id #f) (hash-ref u 'unit_type #f)))
     (define ux (hash-ref u 'x #f))
     (define uy (hash-ref u 'y #f))
     (and (or (eq? sym 'larva) (equal? tid 151))
          (real? ux) (real? uy)
          (cons (exact->inexact ux) (exact->inexact uy)))]
    [else #f]))

(define (compute-hatchery-larva-counts raw-hatcheries h-infos larva-units ally-units fp kw-total-larva)
  (define explicit-ht (make-hasheqv))
  (for ([rh (in-list raw-hatcheries)] #:when (hash? rh))
    (define hid (or (hash-ref rh 'id #f) (hash-ref rh 'tag 0)))
    (define lv (or (hash-ref rh 'larva-count #f)
                   (hash-ref rh 'nearby-larva #f)
                   (hash-ref rh 'assigned-larva #f)))
    (when (and (exact-integer? hid) (> hid 0) (real? lv) (>= lv 0))
      (hash-set! explicit-ht hid (inexact->exact (floor (exact->inexact lv))))))
  (define spatial-ht (make-hasheqv))
  (define larva-pts
    (append (filter-map larva-entity-xy larva-units)
            (if (null? larva-units)
                (filter-map larva-entity-xy ally-units)
                '())))
  (when (and (pair? larva-pts) (pair? h-infos))
    (for ([lpt (in-list larva-pts)])
      (define lx (car lpt))
      (define ly (cdr lpt))
      (define-values (best-hid best-d)
        (for/fold ([bhid #f] [bd +inf.0]) ([h (in-list h-infos)])
          (define d (dist2d lx ly (macro-hatchery-info-x h) (macro-hatchery-info-y h)))
          (if (and (<= d SC2-ZERG-HATCH-LARVA-RADIUS) (< d bd))
              (values (macro-hatchery-info-tag h) d)
              (values bhid bd))))
      (when best-hid
        (hash-set! spatial-ht best-hid (add1 (hash-ref spatial-ht best-hid 0))))))
  (define per-hatch-ht (make-hasheqv))
  (define sum-hatch-larva 0)
  (for ([h (in-list h-infos)])
    (define hid (macro-hatchery-info-tag h))
    (define cnt
      (if (hash-has-key? explicit-ht hid)
          (hash-ref explicit-ht hid 0)
          (hash-ref spatial-ht hid 0)))
    (hash-set! per-hatch-ht hid cnt)
    (set! sum-hatch-larva (+ sum-hatch-larva cnt)))
  (define fp-larva (if (frame-perception? fp) (fp-ally-count fp 'larva) 0))
  (define tot-larva
    (if (real? kw-total-larva)
        (max 0 (inexact->exact (floor (exact->inexact kw-total-larva))))
        (max sum-hatch-larva (length larva-pts) fp-larva)))
  (values per-hatch-ht tot-larva))

;; Keep an observed intercept until the aircraft leaves the base or the
;; Queen changes orders. Other Queens remain free to inject.
(define (queen-intercepting-raider? fp q)
  (and q (memv (hash-ref q 'order-ability-id 0) '(23 3674))
       (fp-enemy-near-th-26? fp)
       (pair? (frame-perception-enemy-air-combat fp))
       (let* ([tag (hash-ref q 'order-target-id 0)]
              [direct? (and (exact-positive-integer? tag) #t)]
              [target (and direct? (fp-enemy-unit-by-tag fp tag))]
              [x (if direct? (and target (hash-ref target 'x #f)) (hash-ref q 'order-target-x #f))]
              [y (if direct? (and target (hash-ref target 'y #f)) (hash-ref q 'order-target-y #f))])
         (and (real? x) (real? y)
              (fp-grid-ormap-within
               (frame-perception-enemy-all-grid fp) x y
               4.0 ; physics: attack point rounding and aircraft movement
               (lambda (e _d2)
                 (and (or (not direct?) (equal? tag (fp-entry-tag e)))
                      (fp-entry-air? e)
                      (not (fp-entry-hallucination? e))
                      (eqv? (hash-ref (fp-entry-unit e) 'display-type 1) 1)
                      (sc2-unit-can-attack-ground? (fp-entry-sym e))
                      (fp-grid-ormap-within
                       (frame-perception-ally-all-grid fp) (fp-entry-x e) (fp-entry-y e)
                       18.0 ; physics: mineral line and approach
                       (lambda (base _d2)
                         (and (memq (fp-entry-sym base) '(hatchery lair hive))
                              (fp-entry-ready-ally? base))))))
               #:include-bldgs? #f)))))

(define (plan-zerg-queen-macro-abilities
         #:queens queens
         #:hatcheries hatcheries
         #:loop [cur-loop 0]
         #:perception [fp #f]
         #:ally-units [ally-units '()]
         #:ally-buildings [ally-buildings '()]
         #:enemy-units [enemy-units '()]
         #:active-tumor-count [active-tumor-count 0]
         #:creep-self-sustaining? [creep-self-sustaining? #f]
         #:larva-override-pressure? [larva-override-pressure? #f]
         #:under-pressure? [under-pressure? #f]
         #:supply-used [supply-used #f]
         #:larva-units [larva-units '()]
         #:total-larva-count [total-larva-count #f]
         #:hatch-inject-stacks [hatch-inject-stacks #f]
         #:live-game? [live-game? #t])
  ;; The live engine supplies its frame snapshot without a separate enemy list.
  ;; Apply the same local combat lock to both Queen representations.
  (define q-infos
    (for/list ([q (in-list queens)]
               #:do [(define info (normalize-queen-info q (if (frame-perception? fp) '() enemy-units) live-game?))]
               #:when info)
      (if (and (frame-perception? fp)
               (not (macro-queen-info-close-combat? info))
               (or (fp-active-enemy-combat-within? fp (macro-queen-info-x info) (macro-queen-info-y info)
                                                   10.0) ; physics: same combat radius as the list input
                   (queen-intercepting-raider? fp (fp-ally-unit-by-tag fp (macro-queen-info-tag info)))))
          (struct-copy macro-queen-info info [close-combat? #t])
          info)))
  (define h-infos
    (filter-map normalize-hatchery-info hatcheries))
  (cond
    [(null? q-infos)
     (zerg-queen-ability-decision '() '() '() (seteqv) (seteqv))]
    [else
     (define ready-hs (filter macro-hatchery-info-completed? h-infos))
     (define inject-target-hs (if (pair? ready-hs) ready-hs h-infos))
     (define-values (hatch-larva-ht eff-total-larva)
       (compute-hatchery-larva-counts hatcheries inject-target-hs larva-units ally-units fp total-larva-count))
     (define eff-supply-used
       (cond
         [(real? supply-used) (exact->inexact supply-used)]
         [(frame-perception? fp) (exact->inexact (frame-perception-supply-used fp))]
         [else 0.0]))
     ;; Maxout Larva Reservoir: inject-larva NEVER pauses at 190-200/200 across all Hatcheries
     ;; (including Macro Hatcheries), skips >= 19 capped Hatcheries, sorts by lowest nearby larva,
     ;; and preempts 25e Creep Tumor spend whenever supply-used >= 175 and larva < 12 * hatcheries.
     (define raw-uninjected-hs (filter macro-hatchery-info-needs-inject? inject-target-hs))
     (define eligible-uninjected-hs
       (filter (lambda (h)
                 (< (hash-ref hatch-larva-ht (macro-hatchery-info-tag h) 0)
                    SC2-LOTV-MAX-LARVA-PER-HATCHERY))
               raw-uninjected-hs))
     (define uninjected-hs
       (sort eligible-uninjected-hs
             <
             #:key (lambda (h) (hash-ref hatch-larva-ht (macro-hatchery-info-tag h) 0))))
     (define ready-hatch-cnt (length ready-hs))
     (define reservoir-hatch-cnt (max 1 (length inject-target-hs)))
     (define reservoir-active?
       (and (>= eff-supply-used SC2-ZERG-RESERVOIR-MIN-SUPPLY)
            (< eff-total-larva (* SC2-ZERG-RESERVOIR-LARVA-PER-HATCH reservoir-hatch-cnt))))
     (define eff-larva-priority?
       (or larva-override-pressure? reservoir-active?))
     (define all-ready-injected? (null? uninjected-hs))
     (define eff-under-pressure?
       (or under-pressure?
           (and (frame-perception? fp) (fp-enemy-near-th-26? fp))))
     (define transfuse-r
       (if (or (>= cur-loop (SC2-SECONDS->FRAMES 240.0)) eff-under-pressure?)
           14.0  ; physics: 14.0t combat transfuse hold radius
           10.0)) ; physics: 10.0t early base transfuse hold radius
     (define transfuse-targets
       (collect-queen-transfuse-targets fp ally-units ally-buildings))
     (define transfuse-hold-set (mutable-seteqv))
     (for ([q (in-list q-infos)]
           #:when (and (pair? transfuse-targets)
                       (>= (macro-queen-info-energy q) 50.0))) ; sc2-constant: 50e Transfuse energy cost
       (define qid (macro-queen-info-tag q))
       (define qx (macro-queen-info-x q))
       (define qy (macro-queen-info-y q))
       (when (ormap (lambda (tv)
                      (and (not (= (vector-ref tv 0) qid))
                           (<= (dist2d qx qy (vector-ref tv 1) (vector-ref tv 2)) transfuse-r)))
                    transfuse-targets)
         (set-add! transfuse-hold-set qid)))

     ;; Step 1: Partition 1 pinned Inject Queen per completed Hatchery (lowest-larva uninjected hatches claim first)
     (define pinned-qids (mutable-seteqv))
     (define claimed-pin-hids (mutable-seteqv))
     (define (pin-nearest-queen-for-hatch! h)
       (when (< (set-count pinned-qids) ready-hatch-cnt)
         (define hid (macro-hatchery-info-tag h))
         (unless (set-member? claimed-pin-hids hid)
           (define hx (macro-hatchery-info-x h))
           (define hy (macro-hatchery-info-y h))
           (define-values (best-q _bd)
             (for/fold ([bq #f] [bd +inf.0]) ([q (in-list q-infos)])
               (define qid (macro-queen-info-tag q))
               (if (set-member? pinned-qids qid)
                   (values bq bd)
                   (let ([d (dist2d hx hy (macro-queen-info-x q) (macro-queen-info-y q))])
                     (if (< d bd) (values q d) (values bq bd))))))
           (when best-q
             (set-add! claimed-pin-hids hid)
             (set-add! pinned-qids (macro-queen-info-tag best-q))))))
     (when (> ready-hatch-cnt 0)
       (for ([h (in-list uninjected-hs)]) (pin-nearest-queen-for-hatch! h))
       (for ([h (in-list ready-hs)]) (pin-nearest-queen-for-hatch! h)))

     (define dedicated-creep-qids (mutable-seteqv))
     (for ([q (in-list q-infos)])
       (define qid (macro-queen-info-tag q))
       (unless (set-member? pinned-qids qid)
         (set-add! dedicated-creep-qids qid)))
     (define suppress-non-ded-creep-25?
       (and eff-larva-priority? (pair? uninjected-hs)))
     (define bootstrap-creep-qid
       (cond
         [(and (= (set-count dedicated-creep-qids) 0)
               (not creep-self-sustaining?)
               (or all-ready-injected?
                   (and (not suppress-non-ded-creep-25?)
                        (= active-tumor-count 0)
                        (>= cur-loop (SC2-SECONDS->FRAMES 107.0))
                        (>= (length q-infos) 2))))
          (define promo-q
            (or (findf (lambda (q)
                         (and (not (macro-queen-info-protected-order? q))
                              (not (macro-queen-info-close-combat? q))
                              (not (set-member? transfuse-hold-set (macro-queen-info-tag q)))
                              (>= (macro-queen-info-energy q) (exact->inexact SC2-QUEEN-INJECT-ENERGY))))
                       q-infos)
                (first q-infos)))
          (define pqid (macro-queen-info-tag promo-q))
          (set-add! dedicated-creep-qids pqid)
          pqid]
         [(and suppress-non-ded-creep-25?
               (not creep-self-sustaining?)
               (= active-tumor-count 0)
               (>= (length q-infos) 2))
          (define surp-q
            (findf (lambda (q)
                     (and (not (macro-queen-info-protected-order? q))
                          (not (macro-queen-info-close-combat? q))
                          (not (set-member? transfuse-hold-set (macro-queen-info-tag q)))
                          (>= (macro-queen-info-energy q)
                              (exact->inexact SC2-QUEEN-TUMOR-SURPLUS-ENERGY))))
                   q-infos))
          (and surp-q (macro-queen-info-tag surp-q))]
         [else #f]))

     ;; Step 2: Assign Inject Larva (`251`, >= 25e) to uninjected <19-larva Hatcheries ordered by lowest larva
     (define used-qids (mutable-seteqv))
     (for ([q (in-list q-infos)] #:when (macro-queen-info-protected-order? q))
       (set-add! used-qids (macro-queen-info-tag q)))
     (define claimed-inject-hids (mutable-seteqv))
     (define claimed-uninjected-hids (mutable-seteqv))
     (define inject-pairs-rev '())
     (define max-inj-reach
       (if reservoir-active?
           28.0  ; physics: <= 28.0t maxout reservoir macro-hatchery assist reach
           24.0)) ; physics: <= 24.0t cross-base idle-assist Queen inject reach

     ;; Pinned Inject Queens cast `inject-larva` before any surplus creep; dedicated creepers also
     ;; assist on uninjected hatches within reach (and unconditionally during >=175-supply reservoir build).
     (let loop-inj ()
       (define-values (best-q best-h _best-sc)
         (for*/fold ([bq #f] [bh #f] [bsc +inf.0])
                    ([q (in-list q-infos)]
                     #:when (let ([qid (macro-queen-info-tag q)])
                              (and (not (set-member? used-qids qid))
                                   (not (equal? qid bootstrap-creep-qid))
                                   (not (macro-queen-info-close-combat? q))
                                   (not (set-member? transfuse-hold-set qid))
                                   (>= (macro-queen-info-energy q)
                                       (exact->inexact SC2-QUEEN-INJECT-ENERGY))
                                   (or (set-member? pinned-qids qid)
                                       (> active-tumor-count 0)
                                       eff-larva-priority?)))
                     [h (in-list uninjected-hs)]
                     #:when (not (set-member? claimed-inject-hids (macro-hatchery-info-tag h))))
           (define hid (macro-hatchery-info-tag h))
           (define h-larva (hash-ref hatch-larva-ht hid 0))
           (define d (dist2d (macro-queen-info-x q) (macro-queen-info-y q)
                             (macro-hatchery-info-x h) (macro-hatchery-info-y h)))
           (define prio-d (- d (if (set-member? pinned-qids (macro-queen-info-tag q)) 4.0 0.0)))
           (define cand-sc (+ (* 100.0 h-larva) prio-d)) ; physics: lowest nearby larva Hatchery first, then nearest Queen
           (if (and (or (not live-game?) (<= d max-inj-reach))
                    (< cand-sc bsc))
               (values q h cand-sc)
               (values bq bh bsc))))
       (when (and best-q best-h)
         (set-add! used-qids (macro-queen-info-tag best-q))
         (set-add! claimed-inject-hids (macro-hatchery-info-tag best-h))
         (set-add! claimed-uninjected-hids (macro-hatchery-info-tag best-h))
         (set! inject-pairs-rev
               (cons (cons (macro-queen-info-tag best-q)
                           (macro-hatchery-info-tag best-h))
                     inject-pairs-rev))
         (loop-inj)))

     ;; Step 2b (W50-P0-3): Allow stacked injects (`<= 2` queued) on already-injected <19-larva
     ;; Hatcheries when a nearby pinned Inject Queen has >= 50.0e (standard LotV inject stacking).
     (define stacked-inject-cap 2) ; sc2-constant: LotV max <= 2 queued injects per Hatchery
     (define (hatch-stack-count h)
       (define hid (macro-hatchery-info-tag h))
       (define raw-h (findf (lambda (rh)
                              (and (hash? rh)
                                   (equal? (or (hash-ref rh 'id #f) (hash-ref rh 'tag 0)) hid)))
                            hatcheries))
       (define base-cnt (if (macro-hatchery-info-needs-inject? h) 0 1)) ; physics: active buff = 1 queued inject
       (define explicit-cnt
         (cond
           [(and (hash? hatch-inject-stacks)
                 (exact-nonnegative-integer? (hash-ref hatch-inject-stacks hid #f)))
            (hash-ref hatch-inject-stacks hid 0)]
           [(and (hash? raw-h)
                 (exact-nonnegative-integer? (hash-ref raw-h 'inject-stack-count #f)))
            (hash-ref raw-h 'inject-stack-count 0)]
           [else base-cnt]))
       (max base-cnt explicit-cnt))
     (define stack-eligible-hs
       (sort (filter (lambda (h)
                       (define hid (macro-hatchery-info-tag h))
                       (and (not (macro-hatchery-info-needs-inject? h))
                            (not (set-member? claimed-inject-hids hid))
                            (< (hash-ref hatch-larva-ht hid 0) SC2-LOTV-MAX-LARVA-PER-HATCHERY)
                            (< (hatch-stack-count h) stacked-inject-cap)))
                     inject-target-hs)
             < #:key (lambda (h) (hash-ref hatch-larva-ht (macro-hatchery-info-tag h) 0))))
     (let loop-stack ()
       (define-values (best-q best-h _best-sc)
         (for*/fold ([bq #f] [bh #f] [bsc +inf.0])
                    ([q (in-list q-infos)]
                     #:when (let ([qid (macro-queen-info-tag q)])
                              (and (not (set-member? used-qids qid))
                                   (not (and (= active-tumor-count 0) (equal? qid bootstrap-creep-qid)))
                                   (not (macro-queen-info-close-combat? q))
                                   (not (set-member? transfuse-hold-set qid))
                                   (set-member? pinned-qids qid)
                                   (>= (macro-queen-info-energy q)
                                       (exact->inexact SC2-QUEEN-TUMOR-SURPLUS-ENERGY)))) ; sc2-constant: >= 50.0e for stacked inject
                     [h (in-list stack-eligible-hs)]
                     #:when (not (set-member? claimed-inject-hids (macro-hatchery-info-tag h))))
           (define hid (macro-hatchery-info-tag h))
           (define h-larva (hash-ref hatch-larva-ht hid 0))
           (define d (dist2d (macro-queen-info-x q) (macro-queen-info-y q)
                             (macro-hatchery-info-x h) (macro-hatchery-info-y h)))
           (define cand-sc (+ (* 100.0 h-larva) d)) ; physics: lowest-larva Hatchery first, then nearest pinned Queen
           (if (and (or (not live-game?) (<= d 14.0)) ; physics: <= 14.0t local base Queen stacks own Hatchery
                    (< cand-sc bsc))
               (values q h cand-sc)
               (values bq bh bsc))))
       (when (and best-q best-h)
         (set-add! used-qids (macro-queen-info-tag best-q))
         (set-add! claimed-inject-hids (macro-hatchery-info-tag best-h))
         (set! inject-pairs-rev
               (cons (cons (macro-queen-info-tag best-q)
                           (macro-hatchery-info-tag best-h))
                     inject-pairs-rev))
         (loop-stack)))

     ;; Step 3: Guard uninjected Hatcheries with nearest < 50e pinned Queen within 14.0t
     (define guard-pairs-rev '())
     (for ([h (in-list uninjected-hs)]
           #:when (not (set-member? claimed-inject-hids (macro-hatchery-info-tag h))))
       (define hx (macro-hatchery-info-x h))
       (define hy (macro-hatchery-info-y h))
       (define-values (guard-q _gd)
         (for/fold ([gq #f] [gd +inf.0]) ([q (in-list q-infos)])
           (define qid (macro-queen-info-tag q))
           (if (and (not (set-member? used-qids qid))
                    (not (equal? qid bootstrap-creep-qid))
                    (not (set-member? transfuse-hold-set qid))
                    (not (macro-queen-info-close-combat? q))
                    (or (set-member? pinned-qids qid)
                        (<= (length q-infos) ready-hatch-cnt))
                    (< (macro-queen-info-energy q)
                       (exact->inexact SC2-QUEEN-TUMOR-SURPLUS-ENERGY)))
               (let ([d (dist2d hx hy (macro-queen-info-x q) (macro-queen-info-y q))])
                 (if (and (<= d 14.0) (< d gd)) ; physics: <= 14.0t base guard radius
                     (values q d)
                     (values gq gd)))
               (values gq gd))))
       (when guard-q
         (set-add! used-qids (macro-queen-info-tag guard-q))
         (set-add! claimed-inject-hids (macro-hatchery-info-tag h))
         (set! guard-pairs-rev
               (cons (cons (macro-queen-info-tag guard-q)
                           (macro-hatchery-info-tag h))
                     guard-pairs-rev))))

     ;; Step 4: Mobile Creep Queens (>= 25e) and Surplus Base Queens (>= 50e, or >= 25e when all hatches injected)
     ;; When `reservoir-active?` holds and uninjected <19-larva Hatcheries still lack an inject cast,
     ;; hold 25..49e Queens off Creep Tumors so `inject-larva` strictly leads creep-tumor spend.
     (define all-hatches-injected-now?
       (for/and ([h (in-list uninjected-hs)])
         (set-member? claimed-uninjected-hids (macro-hatchery-info-tag h))))
     (define all-hatches-covered?
       (for/and ([h (in-list uninjected-hs)])
         (set-member? claimed-inject-hids (macro-hatchery-info-tag h))))
     (define reservoir-blocks-25e-creep?
       (and reservoir-active? (not all-hatches-injected-now?)))
     (define zero-tumor-catchup?
       (and (not creep-self-sustaining?)
            (= active-tumor-count 0)
            (>= cur-loop (SC2-SECONDS->FRAMES 98.0))
            (or all-hatches-covered? (>= (length q-infos) (length inject-target-hs)))))
     (define creep-tags-rev '())
     (for ([q (in-list q-infos)])
       (define qid (macro-queen-info-tag q))
       (when (and (not (set-member? used-qids qid))
                  (not (macro-queen-info-close-combat? q))
                  (not (set-member? transfuse-hold-set qid)))
         (define dedicated? (set-member? dedicated-creep-qids qid))
         (define allow-25?
           (and (not reservoir-blocks-25e-creep?)
                (or dedicated?
                    (and (not suppress-non-ded-creep-25?)
                         (or (and (not creep-self-sustaining?) all-hatches-covered?)
                             zero-tumor-catchup?)))))
         (define req-en
           (exact->inexact
            (if allow-25?
                SC2-QUEEN-INJECT-ENERGY
                SC2-QUEEN-TUMOR-SURPLUS-ENERGY)))
         (when (>= (macro-queen-info-energy q) req-en)
           (set! creep-tags-rev (cons qid creep-tags-rev)))))

     (zerg-queen-ability-decision
      (reverse inject-pairs-rev)
      (reverse guard-pairs-rev)
      (reverse creep-tags-rev)
      (for/seteqv ([t (in-set pinned-qids)]) t)
      (for/seteqv ([t (in-set transfuse-hold-set)]) t))]))

(define (zerg-queen-ability-decision->inject-sexps dec)
  (if (zerg-queen-ability-decision? dec)
      (for/list ([p (in-list (zerg-queen-ability-decision-inject-pairs dec))])
        (list 'cast-spell (car p) 'inject-larva (cdr p)))
      '()))
