#lang racket/base

;; =============================================================================
;; Stage 2 Controller: Declarative Build-Order Executor (`lib/macro/bo-executor.rkt`)
;;
;; Consumes Layer 1 `builds/{schema,registry,evaluator}.rkt`:
;;   1. Tracks monotonic cumulative `produced-units` so `'produced-or-retire`
;;      scouts (Reapers, Adepts, Oracles) never block tech if lost.
;;   2. Synthesizes pure `bo-eval-world` and `bo-scout-signals` from Layer 1
;;      `frame-perception` and Layer 1.5 `opponent-world-model`.
;;   3. Evaluates `evaluate-bo-step-front`, self-heals destroyed prerequisites
;;      via `resolve-prereq-chain`, commits or reserves frontier steps in
;;      `resource-ledger`, and hands off cleanly once `handoff-active?` latches.
;; =============================================================================

(require racket/list
         racket/math
         "../../builds/schema.rkt"
         "../../builds/registry.rkt"
         "../../builds/evaluator.rkt"
         "../sc2-game-constants.rkt"
         "../perception/frame-perception.rkt"
         "../opponent-world-model.rkt"
         "macro-types.rkt"
         "tech-dag.rkt"
         "resource-ledger.rkt")

(provide (struct-out bo-exec-outcome)
         update-monotonic-produced-units!
         build-bo-eval-world-and-scouts
         playbook-owns-pre16-supply?
         run-bo-executor!)

(define BO-PROXY-FLOOR-THRESH      0.55) ; pro-data: >= 0.55 OWM proxy posterior triggers anti-proxy branch
(define BO-EARLY-POOL-MAX-FRAME    3800) ; pro-data: <= 2:50 early Zergling sighting marks early pool
(define BO-CANNON-RUSH-MAX-FRAME   4500) ; pro-data: <= 3:20 enemy Pylon/Cannon/Bunker near home marks rush
(define BO-ALLIN-DETECT-MIN-FRAME  3136) ; pro-data: >= 2:20 1-base non-expanding aggression window
(define BO-LATE-SCOUT-RETIRE-FRAME 3360) ; pro-data: >= 2:30 retire unproduced opening Reaper under attack
(define BO-BREACH-CONTESTED-RATIO  0.85) ; governor-param: >= 0.85x defender value inside 26t = contested breach
(define BO-BREACH-MIN-DEFENDER-VAL 100.0) ; physics: 100.0 (2 Marines / 1 Zealot) minimum defender floor

(define BO-BREACH-COMBAT-UNIT-SYMS
  '(marine marauder hellion cyclone siege-tank widow-mine viking-fighter viking
    zealot stalker adept sentry immortal
    zergling baneling roach ravager hydralisk queen))

(define BO-BREACH-DEFENSE-STRUCT-SYMS
  '(bunker shield-battery photon-cannon spine-crawler spore-crawler missile-turret))

(define BO-BREACH-SUPPLY-SYMS
  '(supply-depot pylon overlord))

(define BO-BREACH-CORE-PREREQ-SYMS
  '(spawning-pool roach-warren baneling-nest
    cybernetics-core gateway
    barracks factory barracks-reactor barracks-techlab factory-techlab))

(define (breach-essential-sym? sym)
  (not (not (or (memq sym BO-BREACH-COMBAT-UNIT-SYMS)
                (memq sym BO-BREACH-DEFENSE-STRUCT-SYMS)
                (memq sym BO-BREACH-SUPPLY-SYMS)
                (memq sym BO-BREACH-CORE-PREREQ-SYMS)))))

(struct bo-exec-outcome
  (front-result          ;; bo-front-result
   directives-by-sym     ;; Immutable-HashTable: Symbol -> bo-directives
   swap-orders           ;; (Listof macro-order)
   repaired-prereqs)     ;; (Listof Symbol)
  #:transparent)

(define (ht-int ht k [d 0])
  (if (hash? ht)
      (let ([v (hash-ref ht k d)])
        (if (real? v) (max 0 (inexact->exact (floor v))) d))
      d))

;; Monotonically updates `macro-engine-state-produced-units` from unit count deltas
;; and optional explicit `produced-unit-counts`.
(define (update-monotonic-produced-units! st input)
  (define prod-ht (macro-engine-state-produced-units st))
  (define prev-ht (macro-engine-state-prev-unit-counts st))
  (define cur-ht (if (hash? (macro-step-input-unit-counts input))
                     (macro-step-input-unit-counts input)
                     (hasheq)))
  (define explicit-prod (macro-step-input-produced-unit-counts input))

  (when (hash? explicit-prod)
    (for ([(k v) (in-hash explicit-prod)])
      (when (and (symbol? k) (real? v))
        (define iv (max 0 (inexact->exact (floor v))))
        (when (> iv (hash-ref prod-ht k 0))
          (hash-set! prod-ht k iv)))))

  (for ([(k raw-cur) (in-hash cur-ht)])
    (when (and (symbol? k) (real? raw-cur))
      (define cur (max 0 (inexact->exact (floor raw-cur))))
      (define prev (ht-int prev-ht k 0))
      (define delta (max 0 (- cur prev)))
      (define next-prod (max cur (+ (hash-ref prod-ht k 0) delta)))
      (hash-set! prod-ht k next-prod)))

  (set-macro-engine-state-prev-unit-counts!
   st
   (for/hasheq ([(k v) (in-hash cur-ht)]
                #:when (and (symbol? k) (real? v)))
     (values k (max 0 (inexact->exact (floor v))))))
  (for/hasheq ([(k v) (in-hash prod-ht)])
    (values k v)))

(define (resolve-owm-summary owm)
  (cond
    [(opponent-world-summary? owm) owm]
    [(opponent-world-model? owm) (opponent-world-model-last-summary owm)]
    [else #f]))

(define (build-bo-eval-world-and-scouts st input)
  (define race (macro-step-input-race input))
  (define enemy-race (macro-step-input-enemy-race input))
  (define frame (macro-step-input-frame input))
  (define rdy (macro-step-input-ready-bldg-counts input))
  (define tot (macro-step-input-total-bldg-counts input))
  (define units (macro-step-input-unit-counts input))
  (define prod-snap (update-monotonic-produced-units! st input))
  (define fp (macro-step-input-perception input))
  (define owm (macro-step-input-owm input))
  (define sum (resolve-owm-summary owm))
  (define sig (owm-build-control-signals owm))
  (define ts (and (frame-perception? fp) (frame-perception-threat-summary fp)))

  (define r-bases
    (case race
      [(Zerg)    (count-equivalent-structures rdy 'hatchery)]
      [(Protoss) (count-equivalent-structures rdy 'nexus)]
      [else      (count-equivalent-structures rdy 'command-center)]))
  (define t-bases
    (case race
      [(Zerg)    (count-equivalent-structures tot 'hatchery)]
      [(Protoss) (count-equivalent-structures tot 'nexus)]
      [else      (count-equivalent-structures tot 'command-center)]))

  ;; Equivalence-augmented building maps so `lair` satisfies `hatchery`, `orbital-command`
  ;; satisfies `command-center`, and `warp-gate` satisfies `gateway` inside `builds/evaluator.rkt`
  (define rdy-aug
    (let* ([h0 (if (hash? rdy) rdy (hasheq))]
           [h1 (hash-set h0 'hatchery (count-equivalent-structures h0 'hatchery))]
           [h2 (hash-set h1 'lair (count-equivalent-structures h1 'lair))]
           [h3 (hash-set h2 'spire (count-equivalent-structures h2 'spire))]
           [h4 (hash-set h3 'command-center (count-equivalent-structures h3 'command-center))]
           [h5 (hash-set h4 'gateway (count-equivalent-structures h4 'gateway))])
      h5))
  (define tot-aug
    (let* ([h0 (if (hash? tot) tot (hasheq))]
           [h1 (hash-set h0 'hatchery (count-equivalent-structures h0 'hatchery))]
           [h2 (hash-set h1 'lair (count-equivalent-structures h1 'lair))]
           [h3 (hash-set h2 'spire (count-equivalent-structures h2 'spire))]
           [h4 (hash-set h3 'command-center (count-equivalent-structures h3 'command-center))]
           [h5 (hash-set h4 'gateway (count-equivalent-structures h4 'gateway))])
      h5))

  (define near-home-26?
    (and (frame-perception? fp) (fp-enemy-near-th-26? fp)))
  (define near-home-38?
    (and (frame-perception? fp) (fp-enemy-near-th-38? fp)))
  (define anchors (macro-step-input-anchors-xy input))
  (define nat-xy (and (hash? anchors) (hash-ref anchors 'natural #f)))
  (define nat-blocked?
    (cond
      [(and (frame-perception? fp) (pair? nat-xy)
            (real? (car nat-xy)) (real? (cdr nat-xy)))
       (fp-pad-contested? fp (exact->inexact (car nat-xy)) (exact->inexact (cdr nat-xy)))]
      [(refusal-active? (macro-step-input-physical-refusals input)
                        (race-expand-sym race)
                        frame)
       #t]
      [else #f]))
  (define nat-safe? (and (not nat-blocked?) (not near-home-26?)))

  (define workers
    (+ (macro-step-input-mineral-harvesters input)
       (macro-step-input-gas-harvesters input)))

  (define world
    (bo-eval-world
     race
     enemy-race
     frame
     (macro-step-input-minerals input)
     (macro-step-input-gas input)
     (macro-step-input-supply-used input)
     (macro-step-input-supply-cap input)
     workers
     r-bases
     t-bases
     rdy-aug
     tot-aug
     (if (hash? units) units (hasheq))
     prod-snap
     (macro-step-input-researched-upgrades input)
     (macro-step-input-pending-upgrades input)
     nat-safe?))

  (define worker-rush?
    (or (and ts (threat-summary-worker-rush? ts))
        (and sum (opponent-world-summary-early-worker-rush-active? sum))))
  (define early-pool?
    (or (owm-early-pool-latched? owm)
        (owm-control-signals-early-pool-latched? sig)
        (and (<= frame BO-EARLY-POOL-MAX-FRAME) ; pro-data: <= 2:50 early pool window
             (or (and (frame-perception? fp) (> (fp-enemy-count fp 'zergling) 0))
                 (and sum (> (ht-int (opponent-world-summary-known-unit-counts sum) 'zergling) 0))))))
  (define proxy-or-missing-prod?
    (or (and ts (threat-summary-proxy? ts))
        (>= (owm-inferred-proxy-rush-floor owm) BO-PROXY-FLOOR-THRESH)
        (>= (owm-control-signals-inferred-proxy-rush-floor sig) BO-PROXY-FLOOR-THRESH)
        (and (not (eq? enemy-race 'Zerg)) ; physics: Zerg trains from Hatcheries, so 0 Rax/Gate in main is normal
             (owm-scouted-enemy-main? owm)
             (= (owm-home-prod-count owm) 0)
             (>= frame 1568)))) ; pro-data: >= 1:10 scouted empty P/T main = proxy
  (define cannon-rush?
    (and (<= frame BO-CANNON-RUSH-MAX-FRAME) ; pro-data: <= 3:20 cannon/bunker rush window
         near-home-38?
         (or (and (frame-perception? fp)
                  (or (> (fp-enemy-count fp 'photon-cannon) 0)
                      (> (fp-enemy-count fp 'bunker) 0)
                      (and (eq? enemy-race 'Protoss) (> (fp-enemy-count fp 'pylon) 0))))
             (and sum
                  (or (> (ht-int (opponent-world-summary-known-bldg-counts sum) 'photon-cannon) 0)
                      (> (ht-int (opponent-world-summary-known-bldg-counts sum) 'bunker) 0))))))
  (define one-base-allin?
    (or (eq? (owm-scenario-anomaly owm race) 'allin-base-deficit)
        (and (>= frame BO-ALLIN-DETECT-MIN-FRAME) ; pro-data: >= 2:20 1-base pressure check
             (or (owm-control-signals-stopped-expanding? sig)
                 (and sum (opponent-world-summary-stopped-expanding? sum)))
             (<= (owm-estimated-enemy-bases owm) 1))))
  (define one-base-2gas?
    (or (owm-enemy-1base-double-gas? owm)
        (owm-control-signals-enemy-1base-double-gas? sig)
        (and (<= (owm-estimated-enemy-bases owm) 1)
             (>= (owm-estimated-enemy-gases owm) 2))))

  (define scouts
    (bo-scout-signals
     worker-rush?
     early-pool?
     proxy-or-missing-prod?
     cannon-rush?
     one-base-allin?
     one-base-2gas?
     nat-blocked?))

  (values world scouts))

;; True when the active playbook is still pre-handoff and contains an unsatisfied pre-16 step
;; (so `supply-governor` yields exact 14-Depot / 14-Pylon / 14-Overlord timings to `bo-executor`).
(define (playbook-owns-pre16-supply? pb world handoff-active?)
  (and (bo-playbook? pb)
       (not handoff-active?)
       (pair? (bo-playbook-steps pb))
       (for/or ([s (in-list (bo-playbook-steps pb))])
         (and (not (bo-step-satisfied? s world))
              (eq? (bo-trigger-kind (bo-step-trigger s)) 'supply)
              (<= (bo-trigger-threshold (bo-step-trigger s)) 15))))) ; pro-data: <= 15 supply opening trigger

(define (step-current-have step world)
  (define sym (bo-step-target-sym step))
  (case (bo-step-kind step)
    [(expand) (bo-eval-world-total-bases world)]
    [(build addon morph)
     (if (memq sym '(orbital-command planetary-fortress lair hive greater-spire))
         (ht-int (bo-eval-world-total-buildings world) sym 0)
         (max (count-equivalent-structures (bo-eval-world-total-buildings world) sym)
              (count-equivalent-units (bo-eval-world-live-units world) sym)))]
    [(research)
     (if (tech-satisfied? sym
                          (bo-eval-world-ready-buildings world)
                          (bo-eval-world-total-buildings world)
                          (bo-eval-world-live-units world)
                          (bo-eval-world-researched-upgrades world)
                          (bo-eval-world-pending-upgrades world)
                          1)
         1
         0)]
    [(train)
     (if (eq? (bo-step-count-basis step) 'produced-or-retire)
         (ht-int (bo-eval-world-produced-units world) sym 0)
         (count-equivalent-units (bo-eval-world-live-units world) sym))]
    [else 0]))

;; Trigger check that also allows reserving a step whose ONLY unmet trigger is a
;; mineral/gas threshold (`'min-at-least` / `'gas-at-least`) once tech prereqs are ready.
(define (step-ready-for-commit-or-reserve? step world)
  (or (bo-step-trigger-ready? step world)
      (and (memq (bo-trigger-kind (bo-step-trigger step)) '(min-at-least gas-at-least))
           (bo-step-prereqs-ready? step world))))

(define (run-bo-executor! st ledger input world scouts)
  (define race (macro-step-input-race input))
  (define enemy-race (macro-step-input-enemy-race input))
  (define frame (macro-step-input-frame input))
  (define fp (macro-step-input-perception input))

  ;; 1. Initialize per-match playbook (override > active > registry default)
  (define was-uninitialized?
    (not (bo-playbook? (macro-engine-state-active-playbook st))))
  (define init-pb
    (cond
      [(bo-playbook? (macro-step-input-override-playbook input))
       (macro-step-input-override-playbook input)]
      [(bo-playbook? (macro-engine-state-active-playbook st))
       (macro-engine-state-active-playbook st)]
      [else
       (lookup-default-playbook race enemy-race)]))

  ;; 2. Evaluate declarative frontier & reactive branch transitions
  (define raw-front (evaluate-bo-step-front init-pb world scouts))
  (define next-pb (bo-front-result-active-playbook raw-front))
  (define switched-pb? (not (eq? (bo-playbook-id next-pb) (bo-playbook-id init-pb))))
  (when switched-pb?
    (set-macro-engine-state-bo-handoff-active?! st #f))
  (set-macro-engine-state-active-playbook! st next-pb)
  (when (bo-front-result-branched-reason raw-front)
    (set-macro-engine-state-bo-branched-reason! st (bo-front-result-branched-reason raw-front)))

  ;; Latch handoff once reached on the active playbook (or when cold-starting fresh on a
  ;; midgame snapshot >= 3:20 with >= 2 ready bases or >= 44 supply and no override playbook)
  (define cold-midgame-snapshot?
    (and was-uninitialized?
         (not (macro-step-input-override-playbook input))
         (>= frame 4480) ; pro-data: >= 3:20 cold-start midgame snapshot threshold
         (or (>= (bo-eval-world-ready-bases world) 2)
             (>= (bo-eval-world-supply-used world) 44)))) ; pro-data: >= 44 supply post-opening threshold
  (define eff-handoff?
    (or (bo-front-result-handoff-active? raw-front)
        cold-midgame-snapshot?
        (and (not switched-pb?) (macro-engine-state-bo-handoff-active? st))))
  (set-macro-engine-state-bo-handoff-active?! st eff-handoff?)

  ;; Acute home rush override if playbook lacks explicit reactive branch
  (define under-home-pressure?
    (and (frame-perception? fp)
         (or (fp-enemy-near-th-26? fp)
             (and (fp-enemy-near-th-38? fp)
                  (> (fp-enemy-visible-army-val fp)
                     (max 150.0 (* 1.10 (fp-ally-army-val fp)))))))) ; physics: enemy value exceeds defender value near home
  (define eff-forced-posture
    (or (bo-front-result-forced-posture raw-front)
        (cond
          [(bo-scout-signals-enemy-worker-rush? scouts) 'defend-worker-rush]
          [(or (bo-scout-signals-enemy-cannon-rush? scouts)
               (and (bo-scout-signals-enemy-early-pool? scouts) (< frame 4500)) ; pro-data: <= 3:20 early pool defense
               under-home-pressure?)
           'defend-rush]
          [else #f])))

  (define front
    (bo-front-result
     next-pb
     (or (bo-front-result-branched-reason raw-front)
         (macro-engine-state-bo-branched-reason st))
     eff-handoff?
     eff-forced-posture
     (if eff-handoff? '() (bo-front-result-frontier-steps raw-front))
     (if eff-handoff? 0 (bo-front-result-active-gas-pull-count raw-front))
     (bo-front-result-energy-hints raw-front)
     (bo-front-result-handoff raw-front)))

  (define directives-ht (make-hasheq))
  (define swap-orders-rev '())
  (define repaired-rev '())

  ;; 3. Execute / reserve frontier steps when opening is still active
  (unless eff-handoff?
    (define rdy (bo-eval-world-ready-buildings world))
    (define tot (bo-eval-world-total-buildings world))
    (define units (bo-eval-world-live-units world))
    (define r-upgs (bo-eval-world-researched-upgrades world))
    (define p-upgs (bo-eval-world-pending-upgrades world))
    (define anchors (macro-step-input-anchors-xy input))
    (define fp-assigned-gas-harvesters
      (if (frame-perception? fp)
          (for/sum ([gb (in-list (frame-perception-ally-gas-bldgs fp))]
                    #:when (and (hash? gb)
                                (>= (exact->inexact (hash-ref gb 'build-progress 1.0))
                                    SC2-BUILD-COMPLETE-PROGRESS)))
            (ht-int gb 'assigned-harvesters 0))
          0))
    (define no-active-gas-harvesters?
      (and (<= (macro-step-input-gas-harvesters input) 0)
           (<= fp-assigned-gas-harvesters 0)
           (<= (resource-ledger-g-rate-sec ledger) 1e-6))) ; physics: 0 gas miners & 0 G/s cannot fund missing vespene

    (let loop-steps ([steps (bo-front-result-frontier-steps front)]
                     [blocked-slots (make-hasheq)])
      (unless (null? steps)
        (define step (car steps))
        (define raw-sym (bo-step-target-sym step))
        (define dirs (bo-step-directives step))
        (define par? (bo-step-directives-parallel? dirs))

        ;; `w18-tac-3` guard: never escrow gas/barracks for an unproduced opening Reaper
        ;; past 2:30 while under enemy attack or 1-base pressure!
        (define retire-late-reaper?
          (and (eq? raw-sym 'reaper)
               (>= frame BO-LATE-SCOUT-RETIRE-FRAME) ; pro-data: >= 2:30 opening Reaper window expired
               (or under-home-pressure?
                   (bo-scout-signals-enemy-1base-allin? scouts)
                   (eq? eff-forced-posture 'defend-rush))))

        ;; Under active home rush defense, yield greedy econ steps (`expand`, `orbital-command`,
        ;; `refinery`), and when contested/outnumbered inside 26t of our base (`contested-base-breach?`),
        ;; skip non-essential tech/air steps (such as `starport` / `raven`) even on reactive playbooks!
        (define active-base-breach?
          (and (frame-perception? fp) (fp-enemy-near-th-26? fp)))
        (define contested-base-breach?
          (and active-base-breach?
               (>= (fp-enemy-visible-army-val fp)
                   (* BO-BREACH-CONTESTED-RATIO
                      (max BO-BREACH-MIN-DEFENDER-VAL (fp-ally-army-val fp))))))
        (define reactive-defense-pb?
          (or (bo-front-result-branched-reason front)
              (memq (bo-playbook-archetype next-pb) '(reactive-defense anti-rush defend-rush defensive-anti-allin))))
        (define skip-greedy-under-rush?
          (or (and contested-base-breach?
                   (not (breach-essential-sym? raw-sym)))
              (and (memq eff-forced-posture '(defend-worker-rush defend-rush))
                   (or (not reactive-defense-pb?)
                       (and active-base-breach?
                            (memq raw-sym '(refinery assimilator extractor orbital-command command-center nexus hatchery lair))))
                   (not (and (eq? (bo-step-kind step) 'train)
                             (memq raw-sym '(marine marauder zealot stalker zergling roach queen))))
                   (not (memq raw-sym '(bunker shield-battery photon-cannon spine-crawler spawning-pool gateway barracks supply-depot pylon overlord))))))

        (cond
          [retire-late-reaper?
           ;; Mark retired in monotonic produced table; if last frontier step, hand off immediately
           (hash-set! (macro-engine-state-produced-units st) 'reaper
                      (max 1 (hash-ref (macro-engine-state-produced-units st) 'reaper 0)))
           (if (null? (cdr steps))
               (set-macro-engine-state-bo-handoff-active?! st #t)
               (loop-steps (cdr steps) blocked-slots))]

          [skip-greedy-under-rush?
           (when (pair? (cdr steps))
             (loop-steps (cdr steps) blocked-slots))]

          [(not (step-ready-for-commit-or-reserve? step world))
           (when par?
             (loop-steps (cdr steps) blocked-slots))]

          [else
           (define-values (act-sym missing-chain)
             (resolve-prereq-chain raw-sym rdy tot units r-upgs p-upgs))
           (when (and act-sym (not (eq? act-sym raw-sym)))
             (set! repaired-rev (cons act-sym repaired-rev)))

           ;; Handle explicit Terran addon swap directive when target requires addon swap
           (define swap-dir (bo-step-directives-swap-addon dirs))
           (define pslot-sym (bo-step-producer-slot step))
           (define desired-addon-sym
             (and swap-dir (memq pslot-sym '(barracks factory starport))
                  (string->symbol (format "~a-~a" pslot-sym swap-dir))))
           (define donor-addon-ready?
             (and desired-addon-sym
                  (for/or ([df (in-list '(barracks factory starport))]
                           #:when (not (eq? df pslot-sym)))
                    (> (count-equivalent-structures rdy (string->symbol (format "~a-~a" df swap-dir))) 0))))
           (when (and desired-addon-sym
                      (= (count-equivalent-structures rdy desired-addon-sym) 0)
                      donor-addon-ready?)
             (set! swap-orders-rev
                   (cons (macro-order 'swap-addon
                                      desired-addon-sym
                                      1
                                      pslot-sym
                                      (bo-step-directives-placement dirs)
                                      #f
                                      #f
                                      'T1-core
                                      'bo-swap-addon)
                         swap-orders-rev)))

           (define eff-sym
             (if (and desired-addon-sym (eq? act-sym desired-addon-sym) donor-addon-ready?)
                 raw-sym
                 (or act-sym raw-sym)))
           (define node (lookup-sc2-tech-node eff-sym))
           (cond
             ;; Skip repaired non-essential prereqs (e.g. `refinery`/`starport`) during contested base breach
             [(and contested-base-breach? (not (breach-essential-sym? eff-sym)))
              (when (pair? (cdr steps))
                (loop-steps (cdr steps) blocked-slots))]
             ;; If a prerequisite is currently under construction (`act-sym == #f`), wait cleanly
             [(or (not node) (and (not act-sym) (pair? missing-chain)))
              (when par?
                (loop-steps (cdr steps) blocked-slots))]
             [else
              (hash-set! directives-ht eff-sym dirs)
              (define have (if (eq? eff-sym raw-sym) (step-current-have step world) 0))
              (define need-cnt (max 1 (- (bo-step-target-count step) have)))
              (define kind (tech-node-action-kind node))
              (define batch-cnt
                (if (memq kind '(train morph-unit))
                    (if (eq? eff-sym 'zergling)
                        (max 1 (inexact->exact (ceiling (/ (exact->inexact need-cnt) 2.0))))
                        need-cnt)
                    (if par? need-cnt 1)))
              (define slot (resolve-producer-slot-for-node ledger eff-sym))
              (define placement (bo-step-directives-placement dirs))
              (define hint-xy
                (and (hash? anchors)
                     (case placement
                       [(main in-main-safe) (hash-ref anchors 'main #f)]
                       [(natural)           (hash-ref anchors 'natural #f)]
                       [(natural-wall)      (or (hash-ref anchors 'wall #f)
                                                (hash-ref anchors 'natural #f))]
                       [(third)             (hash-ref anchors 'third #f)]
                       [else #f])))
              (define tier
                (if (memq eff-forced-posture '(defend-worker-rush defend-rush))
                    'T0-survival
                    'T1-core))
              (define req
                (ledger-request eff-sym
                                'bo
                                tier
                                kind
                                (* batch-cnt (sc2-tech-node-min-cost node))
                                (* batch-cnt (sc2-tech-node-gas-cost node))
                                (* batch-cnt (sc2-tech-node-supply-cost node))
                                slot
                                (tech-node-slot-duration-sec node)
                                batch-cnt
                                hint-xy
                                (if (eq? eff-sym raw-sym) 'bo-step 'bo-prereq-repair)))

              (define slot-already-blocked? (hash-ref blocked-slots slot #f))
              (define committed
                (and (not slot-already-blocked?)
                     (bo-step-trigger-ready? step world)
                     (ledger-try-commit! ledger req)))
              ;; G*=0 gas-deadlock guard: never reserve mineral/gas escrow for a step needing
              ;; more vespene than `avail-gas` when 0 gas harvesters are active!
              (define gas-deadlocked-step?
                (and (> (sc2-tech-node-gas-cost node) (resource-ledger-avail-gas ledger))
                     no-active-gas-harvesters?))

              (cond
                [committed
                 (when (pair? (cdr steps))
                   (loop-steps (cdr steps) blocked-slots))]
                [gas-deadlocked-step?
                 (when (pair? (cdr steps))
                   (loop-steps (cdr steps) blocked-slots))]
                [else
                 (ledger-reserve! ledger req)
                 (unless (eq? slot 'worker)
                   (hash-set! blocked-slots slot #t))
                 ;; Advance to subsequent step if `parallel?` OR if next step uses a disjoint slot
                 (when (pair? (cdr steps))
                   (define next-step (cadr steps))
                   (define next-slot (resolve-producer-slot-for-node ledger (bo-step-target-sym next-step)))
                   (when (or par? (not (eq? next-slot slot)))
                     (loop-steps (cdr steps) blocked-slots)))])])]))))

  (define final-handoff? (macro-engine-state-bo-handoff-active? st))
  (define final-front
    (if (and final-handoff? (not eff-handoff?))
        (bo-front-result next-pb
                         (bo-front-result-branched-reason front)
                         #t
                         eff-forced-posture
                         '()
                         0
                         (bo-front-result-energy-hints front)
                         (bo-front-result-handoff front))
        front))

  (bo-exec-outcome
   final-front
   (for/hasheq ([(k v) (in-hash directives-ht)]) (values k v))
   (reverse swap-orders-rev)
   (remove-duplicates (reverse repaired-rev))))
