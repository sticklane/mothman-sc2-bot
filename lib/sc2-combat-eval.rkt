#lang typed/racket/base

;; =============================================================================
;; `lib/sc2-combat-eval.rkt`
;; StarCraft II LotV Strategic & Combat Evaluation Engine (Typed Racket):
;;   1. Lanchester Snowball Advantage & Compounding Economic/Military Ledger
;;   2. Bot Personalities
;;   3. Plausible Counter Trees, Switching Cost & Demand-Pull Resolution
;;   4. Double-Reaction Tactical Loop State (`mastermind-state`)
;;   5. Target Priority Multiplier, Posture Hysteresis & Kite Vector
;; =============================================================================

(require racket/list
         racket/math
         racket/set
         typed/racket/unsafe
         "sc2-types.rkt"
         "sc2-game-constants.rkt")

;; Local untyped hash accessor bridge so heterogeneous SC2 unit hashes cross
;; the Typed/Untyped boundary without hash/c chaperone failures.
(module dyn-hash-ops racket/base
  (provide dyn-hash-ref)
  (define (dyn-hash-ref h k default)
    (if (hash? h)
        (hash-ref h k (lambda () default))
        default)))

(unsafe-require/typed (submod "." dyn-hash-ops)
  [dyn-hash-ref (-> Any Any Any Any)])

(provide
 ;; 1. Lanchester Snowball & Compounding Ledger
 lanchester-snowball-advantage
 evaluate-compounding-ledger

 ;; 2. Bot Personalities
 (struct-out bot-personality)
 MARV-MACRO-OPEN-PERSONALITY
 SCARLETT-CREEP-SWARM-PERSONALITY
 CLEM-TEMPO-MULTITASK-PERSONALITY

 ;; 3. Plausible Counter Trees, Switching Cost & Demand-Pull
 (struct-out counter-branch)
 (struct-out plausible-counter-tree)
 ZERG-COUNTER-TREE
 PROTOSS-COUNTER-TREE
 TERRAN-COUNTER-TREE
 get-race-counter-tree
 classify-enemy-archetype
 compute-switching-cost
 resolve-demand-pull

 ;; 4. Double-Reaction Tactical Loop
 (struct-out mastermind-state)
 make-mastermind-state
 step-double-reaction!

 ;; 5. Target Priority, Hysteresis & Kite Vector
 sc2-target-priority-multiplier
 fap-posture-with-hysteresis
 compute-kite-vector)

;; =============================================================================
;; Internal Safe Numeric & Extraction Helpers
;; =============================================================================

(: real-expt-nonneg (-> Real Real Flonum))
(define (real-expt-nonneg base power)
  (define b (->float (max 0.0 (safe-finite-real base 0.0)))) ; physics: 0.0 non-negative base floor
  (define p (->float (safe-finite-real power 1.0))) ; physics: 1.0 linear exponent fallback
  (define r (expt b p))
  (if (and (real? r) (finite-real? r))
      (->float r)
      0.0)) ; physics: 0.0 finite fallback

(: symbol-or-default (-> Any Symbol Symbol))
(define (symbol-or-default v default)
  (if (symbol? v) v default))

;; =============================================================================
;; 1. Lanchester Snowball Advantage & Compounding Ledger
;; =============================================================================

(: lanchester-snowball-advantage
   (->* (Any Any)
        (#:self-efficiency Real #:enemy-efficiency Real #:exponent Real)
        Flonum))
(define (lanchester-snowball-advantage self-army-value enemy-army-value
                                       #:self-efficiency [alpha-s 1.0] ; physics: 1.0 baseline self combat efficiency
                                       #:enemy-efficiency [alpha-e 1.0] ; physics: 1.0 baseline enemy combat efficiency
                                       #:exponent [exp-k 1.7]) ; physics: 1.7 generalized Lanchester ranged/mixed exponent
  (define a-s (->float (safe-finite-real alpha-s 1.0))) ; physics: 1.0 self efficiency fallback
  (define a-e (->float (safe-finite-real alpha-e 1.0))) ; physics: 1.0 enemy efficiency fallback
  (define s-term (* a-s (real-expt-nonneg (safe-finite-real self-army-value 0.0) exp-k))) ; physics: 0.0 army floor
  (define e-term (* a-e (real-expt-nonneg (safe-finite-real enemy-army-value 0.0) exp-k))) ; physics: 0.0 army floor
  (- s-term e-term))

(: evaluate-compounding-ledger
   (->* ()
        (#:self-workers Any
         #:enemy-workers Any
         #:self-army Any
         #:enemy-army Any
         #:self-bases Any
         #:enemy-bases Any
         #:fap-score Any)
        (Immutable-HashTable Symbol Any)))
(define (evaluate-compounding-ledger #:self-workers [self-workers 16] ; sc2-constant: 16 ideal 1-base mineral workers
                                     #:enemy-workers [enemy-workers 16] ; sc2-constant: 16 ideal 1-base mineral workers
                                     #:self-army [self-army 200] ; physics: 200 default combat value
                                     #:enemy-army [enemy-army 200] ; physics: 200 default combat value
                                     #:self-bases [self-bases 1] ; sc2-constant: 1 starting base
                                     #:enemy-bases [enemy-bases 1] ; sc2-constant: 1 starting base
                                     #:fap-score [fap-score 0]) ; physics: 0 neutral FAP score
  (define sw (safe-exact-int self-workers 16)) ; sc2-constant: 16 ideal 1-base mineral workers
  (define ew (safe-exact-int enemy-workers 16)) ; sc2-constant: 16 ideal 1-base mineral workers
  (define sa (safe-finite-real self-army 200.0)) ; physics: 200.0 default combat value
  (define ea (safe-finite-real enemy-army 200.0)) ; physics: 200.0 default combat value
  (define sb (safe-exact-int self-bases 1)) ; sc2-constant: 1 starting base
  (define eb (safe-exact-int enemy-bases 1)) ; sc2-constant: 1 starting base
  (define fs (safe-exact-int fap-score 0)) ; physics: 0 neutral FAP score
  (define worker-delta (- sw ew))
  (define base-delta (- sb eb))
  (define lanchester-delta (lanchester-snowball-advantage sa ea))
  (define dominant-driver : Symbol
    (cond
      [(> base-delta 0) 'economic-compounding-snowball] ; physics: >0 base lead
      [(> worker-delta 1) 'worker-cycle-compound-lead] ; governor-param: >1 worker lead
      [(and (> sw 12) (>= sa ea) (> sa 0.0)) ; sc2-constant: >12 starting workers
       'worker-cycle-compound-lead]
      [(not (= sa ea)) 'lanchester-army-critical-mass]
      [(= fs 0) 'lanchester-army-critical-mass] ; physics: 0 neutral FAP tie
      [else 'neutral-parity]))
  (define directive : Symbol
    (cond
      [(< fs -15) 'retreat-and-regroup] ; governor-param: -15 retreat hysteresis band
      [(> fs 35)  'press-attack] ; governor-param: +35 press-attack band
      [(or (> sa 100.0) (> sw 14)) 'probe-poke] ; pro-data: >100 army value or >14 workers poke
      [else 'hold-macro-neutral]))
  ((inst hash Symbol Any)
   'dominant-driver dominant-driver
   'worker-delta worker-delta
   'base-delta base-delta
   'lanchester-delta lanchester-delta
   'net-score (+ (* 25 worker-delta) (* 150 base-delta) fs) ; governor-param: 25/worker + 150/base composite score
   'recommended-directive directive))

;; =============================================================================
;; 2. Bot Personalities & Plausible Counter Trees
;; =============================================================================

(struct bot-personality
  ([name : Symbol]
   [race : Symbol]
   [aggression : Real]
   [econ-greed : Real]
   [creep-weight : Real]
   [drop-frequency : Real]
   [flank-bias : Real])
  #:transparent)

(struct counter-branch
  ([archetype : Symbol]
   [primary-unit : Symbol]
   [fallback-unit : Symbol]
   [required-buildings : (Listof Symbol)]
   [tech-cost : Real])
  #:transparent)

(struct plausible-counter-tree
  ([name : Symbol]
   [race : Symbol]
   [default-unit : Symbol]
   [branches : (Listof counter-branch)])
  #:transparent)

(: MARV-MACRO-OPEN-PERSONALITY bot-personality)
(define MARV-MACRO-OPEN-PERSONALITY
  (bot-personality 'MARV-MACRO-OPEN-PERSONALITY 'Protoss 0.58 0.85 0.10 0.65 0.72)) ; governor-param: Protoss macro-open personality weights

(: SCARLETT-CREEP-SWARM-PERSONALITY bot-personality)
(define SCARLETT-CREEP-SWARM-PERSONALITY
  (bot-personality 'SCARLETT-CREEP-SWARM-PERSONALITY 'Zerg 0.74 0.82 0.95 0.45 0.88)) ; governor-param: Zerg creep-swarm personality weights

(: CLEM-TEMPO-MULTITASK-PERSONALITY bot-personality)
(define CLEM-TEMPO-MULTITASK-PERSONALITY
  (bot-personality 'CLEM-TEMPO-MULTITASK-PERSONALITY 'Terran 0.86 0.70 0.20 0.92 0.84)) ; governor-param: Terran tempo-multitask personality weights

;; =============================================================================
;; 3. Plausible Counter Trees, Switching Cost & Demand-Pull
;; =============================================================================

(: ZERG-COUNTER-TREE plausible-counter-tree)
(define ZERG-COUNTER-TREE
  (plausible-counter-tree
   'ZERG-COUNTER-TREE
   'Zerg
   'zergling
   (list (counter-branch 'standard-macro   'roach     'zergling '(roach-warren)               150) ; sc2-constant: 150M Roach Warren
         (counter-branch 'bio-ball         'baneling  'hydralisk '(spawning-pool baneling-nest) 150) ; sc2-constant: 100M+50G Baneling Nest
         (counter-branch 'zealot-rush      'roach     'zergling '(roach-warren)               150) ; sc2-constant: 150M Roach Warren
         (counter-branch 'mech-siege       'ravager   'roach    '(roach-warren)               150) ; sc2-constant: 150M Roach Warren
         (counter-branch 'air-fleet        'corruptor 'hydralisk '(lair spire)                350) ; sc2-constant: 200M+200G Spire tech cost
         (counter-branch 'lurker-contain   'hydralisk 'ravager  '(lair hydralisk-den)         250) ; sc2-constant: 100M+100G Hydralisk Den
         (counter-branch 'roach-ravager    'hydralisk 'roach    '(lair hydralisk-den)         250) ; sc2-constant: 100M+100G Hydralisk Den
         (counter-branch 'ling-bane-hydra  'baneling  'roach    '(spawning-pool baneling-nest) 150) ; sc2-constant: 100M+50G Baneling Nest
         (counter-branch 'stalker-colossus 'hydralisk 'lurker   '(lair hydralisk-den)         250) ; sc2-constant: 100M+100G Hydralisk Den
         (counter-branch 'sky-toss         'hydralisk 'corruptor '(lair hydralisk-den)        250) ; sc2-constant: 100M+100G Hydralisk Den
         (counter-branch 'muta-flock       'hydralisk 'queen    '(lair hydralisk-den)         250) ; sc2-constant: 100M+100G Hydralisk Den
         (counter-branch 'queen-infestor   'lurker    'ravager  '(lair hydralisk-den lurker-den) 350) ; sc2-constant: Lurker Den tech cost
         (counter-branch 'early-rush       'roach     'zergling '(roach-warren)               150)))) ; sc2-constant: 150M Roach Warren

(: PROTOSS-COUNTER-TREE plausible-counter-tree)
(define PROTOSS-COUNTER-TREE
  (plausible-counter-tree
   'PROTOSS-COUNTER-TREE
   'Protoss
   'zealot
   (list (counter-branch 'standard-macro   'zealot   'immortal '(gateway)                           150) ; sc2-constant: 150M Gateway
         (counter-branch 'zergling-flood   'zealot   'adept    '(gateway)                           150) ; sc2-constant: 150M Gateway
         (counter-branch 'roach-ravager    'immortal 'zealot   '(cybernetics-core robotics-facility) 350) ; sc2-constant: Robo tech cost
         (counter-branch 'lurker-contain   'immortal 'zealot   '(cybernetics-core robotics-facility) 350) ; sc2-constant: Robo tech cost
         (counter-branch 'bio-ball         'colossus 'stalker  '(robotics-facility robotics-bay)    500) ; sc2-constant: Robo Bay tech cost
         (counter-branch 'air-fleet        'void-ray 'tempest  '(cybernetics-core stargate)         300) ; sc2-constant: Stargate tech cost
         (counter-branch 'mech-siege       'immortal 'zealot   '(cybernetics-core robotics-facility) 350) ; sc2-constant: Robo tech cost
         (counter-branch 'stalker-colossus 'immortal 'zealot   '(cybernetics-core robotics-facility) 350) ; sc2-constant: Robo tech cost
         (counter-branch 'sky-toss         'void-ray 'tempest  '(cybernetics-core stargate)         300) ; sc2-constant: Stargate tech cost
         (counter-branch 'muta-flock       'phoenix  'archon   '(cybernetics-core stargate)         300) ; sc2-constant: Stargate tech cost
         (counter-branch 'queen-infestor   'archon   'colossus '(templar-archive)                   350) ; sc2-constant: Templar Archive tech cost
         (counter-branch 'ling-bane-hydra  'colossus 'zealot   '(robotics-facility robotics-bay)    500) ; sc2-constant: Robo Bay tech cost
         (counter-branch 'early-rush       'zealot   'stalker  '(gateway)                           150)))) ; sc2-constant: 150M Gateway

(: TERRAN-COUNTER-TREE plausible-counter-tree)
(define TERRAN-COUNTER-TREE
  (plausible-counter-tree
   'TERRAN-COUNTER-TREE
   'Terran
   'marine
   (list (counter-branch 'standard-macro   'siege-tank 'marauder '(factory)          250) ; sc2-constant: 150M+100G Factory
         (counter-branch 'zergling-flood   'widow-mine 'hellion  '(factory)          200) ; sc2-constant: Factory tech cost
         (counter-branch 'roach-ravager    'marauder   'siege-tank '(barracks-techlab) 100) ; sc2-constant: 50M+25G TechLab
         (counter-branch 'lurker-contain   'siege-tank 'marauder '(factory)          250) ; sc2-constant: 150M+100G Factory
         (counter-branch 'protoss-deathball 'marauder  'ghost    '(barracks-techlab ghost-academy) 200) ; sc2-constant: Ghost Academy tech cost
         (counter-branch 'air-fleet        'viking     'marine   '(starport)         250) ; sc2-constant: 150M+100G Starport
         (counter-branch 'bio-ball         'siege-tank 'marauder '(factory)          250) ; sc2-constant: 150M+100G Factory
         (counter-branch 'mech-siege       'siege-tank 'marauder '(factory)          250) ; sc2-constant: 150M+100G Factory
         (counter-branch 'stalker-colossus 'marauder   'ghost    '(barracks-techlab ghost-academy) 150) ; sc2-constant: Ghost Academy tech cost
         (counter-branch 'sky-toss         'viking     'marine   '(starport)         250) ; sc2-constant: 150M+100G Starport
         (counter-branch 'muta-flock       'thor       'marine   '(factory armory)   300) ; sc2-constant: Factory + Armory tech cost
         (counter-branch 'queen-infestor   'ghost      'liberator '(barracks ghost-academy) 250) ; sc2-constant: Ghost Academy tech cost
         (counter-branch 'ling-bane-hydra  'siege-tank 'hellion  '(factory)          250) ; sc2-constant: 150M+100G Factory
         (counter-branch 'early-rush       'marauder   'marine   '(barracks-techlab) 100)))) ; sc2-constant: 50M+25G TechLab

(: get-race-counter-tree (-> Any plausible-counter-tree))
(define (get-race-counter-tree race)
  (case race
    [(Zerg zerg)       ZERG-COUNTER-TREE]
    [(Protoss protoss) PROTOSS-COUNTER-TREE]
    [(Terran terran)   TERRAN-COUNTER-TREE]
    [else              ZERG-COUNTER-TREE]))

(: classify-enemy-archetype (-> Any Symbol))
(define (classify-enemy-archetype enemy-units)
  (define units : (Listof Any) (if (list? enemy-units) enemy-units '()))
  (define types : (Listof Symbol)
    (for/list : (Listof Symbol) ([e (in-list units)])
      (if (symbol? e)
          e
          (symbol-or-default (dyn-hash-ref e 'type 'unknown) 'unknown))))
  (define bio-cnt : Integer
    (count (lambda ([t : Symbol]) (not (not (memq t '(marine marauder medivac))))) types))
  (define cap-air-cnt : Integer
    (count (lambda ([t : Symbol])
             (not (not (memq t '(mutalisk void-ray voidray carrier tempest battlecruiser corruptor brood-lord broodlord)))))
           types))
  (define viking-cnt : Integer
    (count (lambda ([t : Symbol]) (not (not (memq t '(viking viking-fighter))))) types))
  (define queen-infestor-cnt : Integer
    (count (lambda ([t : Symbol]) (not (not (memq t '(queen infestor infestor-burrowed))))) types))
  (cond
    [(or (memq 'lurker types) (memq 'lurker-burrowed types) (memq 'lurker-mp-burrowed types))
     'lurker-contain]
    [(or (> cap-air-cnt 0) ; physics: >=1 capital/muta air unit
         (and (> viking-cnt 0) ; physics: >=1 Viking
              (or (< bio-cnt 5) (>= viking-cnt 3)))) ; pro-data: <5 bio or >=3 Vikings marks air fleet
     'air-fleet]
    [(>= (count (lambda ([t : Symbol]) (eq? t 'zergling)) types) 6) ; pro-data: >=6 Zerglings marks ling flood
     'zergling-flood]
    [(or (memq 'infestor types) (memq 'infestor-burrowed types) (>= queen-infestor-cnt 4)) ; pro-data: >=4 Queens/Infestors
     'queen-infestor]
    [(or (memq 'siege-tank types) (memq 'siege-tank-sieged types)) 'mech-siege]
    [(or (memq 'roach types) (memq 'ravager types)) 'roach-ravager]
    [(>= bio-cnt 5) ; pro-data: >=5 Bio units marks bio-ball
     'bio-ball]
    [(or (memq 'oracle types) (memq 'phoenix types) (memq 'banshee types)
         (memq 'liberator types) (memq 'liberator-ag types))
     'sky-toss]
    [(or (memq 'colossus types) (memq 'immortal types) (memq 'archon types)
         (memq 'disruptor types) (memq 'high-templar types) (memq 'stalker types))
     'stalker-colossus]
    [(or (memq 'hellion types) (memq 'hellbat types) (memq 'cyclone types)
         (memq 'thor types) (memq 'widow-mine types))
     'mech-siege]
    [(or (memq 'hydralisk types) (memq 'baneling types))
     'ling-bane-hydra]
    [(or (memq 'marauder types) (memq 'reaper types) (memq 'ghost types) (memq 'marine types) (memq 'medivac types))
     'bio-ball]
    [(or (memq 'zealot types) (memq 'adept types) (memq 'sentry types) (memq 'dark-templar types))
     'stalker-colossus]
    [(memq 'zergling types)
     'ling-bane-hydra]
    [(memq 'queen types)
     'queen-infestor]
    [else 'standard-macro]))

(: normalize-mastermind-bldg-sym (-> Any Symbol))
(define (normalize-mastermind-bldg-sym sym)
  (define s : Symbol
    (cond
      [(symbol? sym) sym]
      [(hash? (ann sym Any)) (symbol-or-default (dyn-hash-ref sym 'type 'unknown) 'unknown)]
      [else 'unknown]))
  (case s
    [(robotics-support-bay) 'robotics-bay]
    [(templar-archives)     'templar-archive]
    [(warpgate)             'warp-gate]
    [else                   s]))

(: compute-switching-cost
   (->* ((Listof Symbol) Any)
        (#:available-minerals Any #:available-gas Any)
        (Immutable-HashTable Symbol Any)))
(define (compute-switching-cost required-buildings existing-buildings
                                #:available-minerals [minerals 300] ; physics: 300M default switching budget
                                #:available-gas [gas 150]) ; physics: 150G default switching budget
  (define ex-list : (Listof Any) (if (list? existing-buildings) existing-buildings '()))
  (define existing-set : (Setof Symbol)
    (list->set (map normalize-mastermind-bldg-sym ex-list)))
  (define missing : (Listof Symbol)
    (filter (lambda ([b : Symbol])
              (not (set-member? existing-set (normalize-mastermind-bldg-sym b))))
            required-buildings))
  (define min-val (safe-finite-real minerals 300.0)) ; physics: 300.0M default
  (define gas-val (safe-finite-real gas 150.0)) ; physics: 150.0G default
  (define total-cost : Nonnegative-Integer (* 150 (length missing))) ; physics: 150 avg tech-structure cost
  (define feasible? : Boolean
    (or (null? missing)
        (and (<= (length missing) 1) ; governor-param: <=1 missing tech building for immediate switch
             (>= (+ min-val gas-val) (->float total-cost)))))
  ((inst hash Symbol Any)
   'feasible? feasible?
   'missing-buildings missing
   'total-cost total-cost))

(: resolve-demand-pull
   (->* (plausible-counter-tree Any Any)
        (#:minerals Any #:gas Any)
        (Immutable-HashTable Symbol Any)))
(define (resolve-demand-pull tree enemy-archetype existing-buildings
                             #:minerals [minerals 300] ; physics: 300M default switching budget
                             #:gas [gas 150]) ; physics: 150G default switching budget
  (define arch (symbol-or-default enemy-archetype 'standard-macro))
  (define branch : (Option counter-branch)
    (findf (lambda ([b : counter-branch]) (eq? (counter-branch-archetype b) arch))
           (plausible-counter-tree-branches tree)))
  (cond
    [(not branch)
     ((inst hash Symbol Any)
      'selected-unit (plausible-counter-tree-default-unit tree)
      'plausible? #t
      'switching-cost 0 ; physics: 0 switching cost on default unit
      'missing-buildings '())]
    [else
     (define sc
       (compute-switching-cost (counter-branch-required-buildings branch)
                               existing-buildings
                               #:available-minerals minerals
                               #:available-gas gas))
     (define feasible? (and (hash-ref sc 'feasible? (lambda () #f)) #t))
     (define cost (hash-ref sc 'total-cost (lambda () 0))) ; physics: 0 cost fallback
     (define missing (hash-ref sc 'missing-buildings (lambda () '())))
     (if feasible?
         ((inst hash Symbol Any)
          'selected-unit (counter-branch-primary-unit branch)
          'plausible? #t
          'switching-cost cost
          'missing-buildings missing)
         ((inst hash Symbol Any)
          'selected-unit (counter-branch-fallback-unit branch)
          'plausible? #t
          'fallback-used? #t
          'switching-cost cost
          'missing-buildings missing))]))

;; =============================================================================
;; 4. Double-Reaction Tactical Loop
;; =============================================================================

(struct mastermind-state
  ([race : Any]
   [personality : Any]
   [enemy-archetype : Symbol]
   [selected-unit : Symbol]
   [directive : Symbol]
   [double-reactions : Integer]
   [flank-angle-idx : Integer]
   [compounding-dominant : Symbol])
  #:mutable
  #:transparent)

(: make-mastermind-state (->* () (Any Any) mastermind-state))
(define (make-mastermind-state [race 'Zerg] [personality SCARLETT-CREEP-SWARM-PERSONALITY])
  (define init-unit : Symbol
    (case race
      [(Zerg zerg) 'zergling]
      [(Protoss protoss) 'zealot]
      [(Terran terran) 'marine]
      [else 'zergling]))
  (mastermind-state
   race
   personality
   'standard-macro
   init-unit
   'hold-macro-neutral
   0 ; physics: 0 initial double reactions
   0 ; physics: 0 initial flank angle index
   'lanchester-army-critical-mass))

(: step-double-reaction!
   (->* (mastermind-state)
        (#:fap-score Any
         #:enemy-units Any
         #:ally-buildings Any
         #:self-workers Any
         #:enemy-workers Any
         #:self-army Any
         #:enemy-army Any)
        mastermind-state))
(define (step-double-reaction! mstate
                               #:fap-score [fap-score 0] ; physics: 0 neutral FAP score
                               #:enemy-units [enemy-units '()]
                               #:ally-buildings [ally-buildings '()]
                               #:self-workers [self-workers 16] ; sc2-constant: 16 ideal 1-base mineral workers
                               #:enemy-workers [enemy-workers 16] ; sc2-constant: 16 ideal 1-base mineral workers
                               #:self-army [self-army 200] ; physics: 200 default combat value
                               #:enemy-army [enemy-army 200]) ; physics: 200 default combat value
  (define fs (safe-exact-int fap-score 0)) ; physics: 0 neutral FAP score
  (define arch (classify-enemy-archetype enemy-units))
  (set-mastermind-state-enemy-archetype! mstate arch)
  (define tree (get-race-counter-tree (mastermind-state-race mstate)))
  (define pull (resolve-demand-pull tree arch ally-buildings))
  (set-mastermind-state-selected-unit!
   mstate
   (symbol-or-default (hash-ref pull 'selected-unit (lambda () 'zergling)) 'zergling))
  (define ledger
    (evaluate-compounding-ledger #:self-workers self-workers
                                 #:enemy-workers enemy-workers
                                 #:self-army self-army
                                 #:enemy-army enemy-army
                                 #:fap-score fs))
  (set-mastermind-state-compounding-dominant!
   mstate
   (symbol-or-default (hash-ref ledger 'dominant-driver (lambda () 'neutral-parity)) 'neutral-parity))
  (cond
    [(or (< fs -15) (eq? arch 'lurker-contain)) ; governor-param: -15 retreat hysteresis threshold
     (set-mastermind-state-double-reactions!
      mstate (max 1 (mastermind-state-double-reactions mstate))) ; physics: >=1 triggered double reaction
     (set-mastermind-state-flank-angle-idx!
      mstate (max 1 (mastermind-state-flank-angle-idx mstate))) ; physics: >=1 flank angle index
     (set-mastermind-state-directive! mstate 'retreat-and-regroup)]
    [else
     (set-mastermind-state-directive!
      mstate
      (symbol-or-default (hash-ref ledger 'recommended-directive (lambda () 'hold-macro-neutral))
                         'hold-macro-neutral))])
  mstate)

;; =============================================================================
;; 5. Target Priority Multiplier, Posture Hysteresis & Kite Vector
;; =============================================================================

(: sc2-target-priority-multiplier (->* (Any Any) (Any) Flonum))
(define (sc2-target-priority-multiplier etype stealth-active? [explicit-changeling? #f])
  (define detector-target? : Boolean
    (not (not (or (memq etype SC2-MOBILE-DETECTOR-SYMS)
                  (memq etype SC2-STATIC-DETECTOR-SYMS)))))
  (define changeling-target? : Boolean
    (not (not (or (memq etype SC2-CHANGELING-UNIT-SYMS)
                  explicit-changeling?))))
  (cond
    [changeling-target? 4.0] ; governor-param: 4.0x immediate changeling spy elimination multiplier
    [(and detector-target? stealth-active?)
     (max 8.0 (->float SC2-DETECTOR-SNIPE-PRIORITY-BONUS))] ; governor-param: 8.0x detector snipe priority when stealth active
    [(memq etype SC2-PASSIVE-SCOUT-OR-DECOY-UNIT-SYMS) 0.05] ; governor-param: 0.05x deprioritize passive scouts/decoys
    [else 1.0])) ; physics: 1.0x neutral target priority multiplier

(: fap-posture-with-hysteresis
   (->* (Any Symbol) (#:theta-retreat Real #:theta-attack Real) Symbol))
(define (fap-posture-with-hysteresis fap-score current-posture
                                     #:theta-retreat [theta-retreat -15] ; governor-param: -15 retreat hysteresis threshold
                                     #:theta-attack [theta-attack 25]) ; governor-param: +25 attack hysteresis threshold
  (define s (safe-finite-real fap-score 0.0)) ; physics: 0.0 neutral FAP score
  (cond
    [(< s theta-retreat) 'retreat]
    [(> s theta-attack)  'attack]
    [else current-posture]))

(: compute-kite-vector (->* (Any Any Any Any) (Any) (Values Integer Integer)))
(define (compute-kite-vector ux uy ex ey [step-dist 3]) ; physics: 3t default kite step distance
  (define fx (safe-finite-real ux 32.0)) ; physics: 32.0 default X
  (define fy (safe-finite-real uy 32.0)) ; physics: 32.0 default Y
  (define fex (safe-finite-real ex 32.0)) ; physics: 32.0 default enemy X
  (define fey (safe-finite-real ey 32.0)) ; physics: 32.0 default enemy Y
  (define sd (safe-finite-real step-dist 3.0)) ; physics: 3.0t kite step distance
  (define dx (- fx fex))
  (define dy (- fy fey))
  (define mag (max 1.0 (dist2d fx fy fex fey))) ; physics: 1.0t minimum norm floor
  (values (exact-round (+ fx (* sd (/ dx mag))))
          (exact-round (+ fy (* sd (/ dy mag))))))
