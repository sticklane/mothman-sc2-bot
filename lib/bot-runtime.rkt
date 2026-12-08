#lang racket/base

(require racket/match
         racket/list
         racket/set
         racket/math
         racket/flonum
         racket/string
         racket/performance-hint
         (only-in "sc2-types.rkt"
                  normalize-race
                  normalize-known-race
                  resolve-matchup-symbol
                  build-order-spec-steps
                  pro-bo-goal
                  pro-bo-goal?
                  pro-bo-goal-target-sym)
         "sc2-tech-graph.rkt"
         (except-in "sc2-common.rkt" unit-type-sym)
         "sc2-bayesian.rkt"
         "sc2-game-constants.rkt"
         (prefix-in geo: (except-in "sc2-geometry.rkt" aabb-overlaps?))
         (prefix-in pathing: "sc2-pathing.rkt")
         (prefix-in placement: "sc2-placement.rkt")
         (prefix-in combat: "sc2-combat-eval.rkt")
         "sc2-logging.rkt"
         "perception-grid.rkt"
         "perception/frame-perception.rkt"
         "sc2-placement.rkt"
         "sc2-combat-eval.rkt"
         "tactics/order-ledger.rkt"
         "tactics/disruptor-micro.rkt"
         "tactics/pro-spellcaster-micro.rkt"
         "tactics/unit-mode-micro.rkt"
         "tactics/transport-drop-micro.rkt"
         (only-in "tactics/squad-micro.rkt"
                  current-tactical-neutral-units
                  current-tactical-expansion-centers)
         "mirror-mind-predictor.rkt"
         "opponent-world-model.rkt"
         "stall-watchdog.rkt"
         "plan/macro-ability-policy.rkt"
         "engine/arbiter.rkt"
         (except-in "tactics/concave-positioning.rkt"
                    compute-active-mining-spine-anchor)
         (only-in "../builds/registry.rkt"
                  cheese-build-spec
                  struct:cheese-build-spec
                  cheese-build-spec?
                  cheese-build-spec-id
                  cheese-build-spec-matchup
                  cheese-build-spec-race
                  cheese-build-spec-bo-spec
                  cheese-build-spec-worker-cap
                  cheese-build-spec-max-bases
                  cheese-build-spec-proxy-kind
                  cheese-build-spec-proxy-dispatch-sec
                  cheese-build-spec-proxy-worker-count
                  cheese-build-spec-proxy-buildings
                  cheese-build-spec-hit-trigger
                  cheese-build-spec-pull-workers-at-hit
                  cheese-build-spec-fallback-macro-sec
                  cheese-build-spec-army-comp
                  cheese-build-spec-key-upgrades
                  lookup-cheese-build-spec
                  select-cheese-build-spec
                  cheese-followup-plan)
         (prefix-in bo-schema: "../builds/schema.rkt")
         (only-in "../builds/evaluator.rkt" opening-viability)
         (prefix-in builds: (only-in "../builds/registry.rkt"
                                     lookup-default-playbook
                                     lookup-playbook-by-id
                                     list-playbooks-for-matchup))
         (prefix-in m2: "macro/engine.rkt")
         (prefix-in wsat: "plan/worker-saturation-policy.rkt")
         (prefix-in t2: "tactics/tactics-engine.rkt")
         (prefix-in sb2: (only-in "fairplay/selection-batcher.rkt"
                                  current-fairplay-fp4a-built-in-place-th-pts
                                  current-fairplay-fp4a-hazard-pts))
         (prefix-in fp2: "fairplay/human-attention-controller.rkt"))

(provide
 WORKER-AND-NONCOMBAT-SYMS
 PRO-CHRONO-11-STRUCTURES
 (struct-out live-bot-runtime)
 (struct-out random-stealth-harass-plan)
 (struct-out sc2-tech-node)
 SC2-TECH-GRAPH
 lookup-sc2-tech-node
 make-live-bot-runtime
 evaluate-random-stealth-harass-plan
 step-layer1-perception!
 step-layer1b-mastermind!
 step-layer1c-mirror-mind!
 step-live-bot-runtime!
 parse-frame-state-sexp
 runtime-step-sexp!
 sanitize-stale-target-actions
 filter-rush-threat-enemies
 zerg-cap-air-tech-or-unit-scouted?
 select-target-enemy-for-unit
 compute-next-posture
 NON-COMBAT-AND-SCOUT-ENEMY-SYMS
 enemy-combat-unit-excluded-sym?
 combat-unit-record?
 l1b-enemy-army-supply-and-workers
 obs-canonical-townhall-coords
 count-canonical-townhalls
 rt-role-leases
 rt-arbiter-ledger
 rt-bistable-states
 rt-opponent-world-model
 rt-scout-state
 rt-spotter-lings
 rt-tumor-state
 rt-door-state
 rt-wave-loss-state
 rt-splash-state
 rt-wall-state
 rt-skip-build-order?
 set-rt-skip-build-order?!
 reset-tactics-arena-runtime-state!
 rt-macro-engine-state
 rt-tactics-engine-state
 rt-worker-sat-state
 rt-attention-controller
 mothman-engine-v2-mode?
 rt-cheese-state
 rt-cheese-mode?
 set-rt-cheese-mode?!
 rt-cheese-started-as-random?
 set-rt-cheese-started-as-random?!
 rt-cheese-profile
 set-rt-cheese-profile!
 rt-cheese-active-spec
 cheese-mode-active?
 rt-cheese-phase
 rt-cheese-committed?
 rt-cheese-proxy-xy
 rt-cheese-opening-viability
 rt-cheese-proxy-worker-tags
 ally-forward-or-proxy-structure?
 rt-record-physical-refusal!
 rt-clear-physical-refusal!
 rt-active-physical-refusals
 rt-macro-demand-state
 rt-l2-scratch
 rt-zero-econ-last-stand?
 rt-frame-perception
 reset-wave3-tactical-state!
 bayesian-posterior-from-likelihoods
 compute-bayesian-pad-camped-posterior
 worker-carrying-minerals-or-gas?
 select-far-mineral-patch-non-carrying-worker
 bot-runtime-point-territory-margin
 bot-runtime-point-territory-zone
 bot-runtime-mobile-retreatable-unit?
 (struct-out nexus-recall-decision)
 evaluate-protoss-nexus-strategic-recall
 filter-intents-by-recall-stun
 hallucination-recon-scout-unit?
 prepare-ally-units-for-tactics
 evaluate-xelnaga-watchtower-scout-holds
 (struct-out zerg-crawler-reposition-decision)
 evaluate-zerg-crawler-reposition)


(define-inline (unit-type-sym u)
  (cond
    [(hash? u)
     (define raw (hash-ref u 'type 'unknown))
     (cond
       [(symbol? raw) raw]
       [(string? raw) (string->symbol (string-downcase raw))]
       [else 'unknown])]
    [(symbol? u) u]
    [(string? u) (string->symbol (string-downcase u))]
    [else 'unknown]))

;; Per-runtime weak map caching last-known `(cons x y)` coordinates for enemy UnitTags
;; so stale/dead/snapshot target tags (`ActionResult=207 Error_CantTargetThatUnit`) downgrade
;; cleanly to `(attack-pos uid last-x last-y)` instead of failing in SC2!
;; Per-runtime weak-hash state accessors preserving `(struct live-bot-runtime ...)`
;; positional arity while lazily initializing each per-instance container.
(define-syntax-rule (define-rt-weak-state accessor-name init-expr)
  (define accessor-name
    (let ([tbl (make-weak-hasheq)])
      (lambda (rt)
        (hash-ref! tbl rt (lambda () init-expr))))))

(define (make-resettable-rt-weak-state init-fn)
  (define tbl (make-weak-hasheq))
  (values (lambda (rt) (hash-ref! tbl rt init-fn))
          (lambda (rt) (hash-set! tbl rt (init-fn)))))

(define-rt-weak-state rt-enemy-pos-cache (make-hasheqv))
(define-rt-weak-state rt-valid-tags-cache (vector #f (make-hasheqv) #f #f -1))

(define-rt-weak-state rt-role-leases        (make-hasheqv))
(define-rt-weak-state rt-bistable-states    (make-hash))
(define-rt-weak-state rt-scout-state        (make-hasheq))
(define-rt-weak-state rt-spotter-lings      (make-hasheq))
(define-rt-weak-state rt-tumor-state        (make-hasheqv))
(define-rt-weak-state rt-door-state         (make-hasheq))
(define-rt-weak-state rt-splash-state       (make-hash))
(define-rt-weak-state rt-wall-aabbs-box     (box '()))
(define-rt-weak-state rt-enemy-race-box     (box 'Unknown))
(define-rt-weak-state rt-initial-enemy-race-box (box #f))
(define-rt-weak-state rt-experiment-box     (box #f))
(define-values (rt-creep-tracker reset-rt-creep-tracker!)
  (make-resettable-rt-weak-state (lambda () #f)))
(define-values (rt-burrow-tracker reset-rt-burrow-tracker!)
  (make-resettable-rt-weak-state (lambda () #f)))
(define-rt-weak-state rt-bayes-cache        (make-vector 34 #f))
(define-values (rt-map-elem-tracker reset-rt-map-elem-tracker!)
  (make-resettable-rt-weak-state (lambda () #f)))
(define-rt-weak-state rt-simcity-cache      (make-hash))
(define-rt-weak-state rt-sit-plan-cache     (box #f))
(define-rt-weak-state rt-wall-state         (make-hasheq))
(define-rt-weak-state rt-rush-defense-state (make-hasheqv))
(define-rt-weak-state rt-wave3-frame-box    (box -1))
(define-values (rt-macro-policy-latch reset-rt-macro-policy-latch!)
  (make-resettable-rt-weak-state make-macro-policy-latch))
(define-rt-weak-state rt-l2-scratch         (make-hasheq))
(define-rt-weak-state rt-macro-bundle-cache (box #f))
(define-rt-weak-state rt-l34-scratch        (make-hasheq))
(define-rt-weak-state rt-l5-scratch         (make-hasheq))
(define-rt-weak-state rt-l1b-cache          (box #f))
(define-rt-weak-state rt-wave-loss-state    (make-hasheq))
(define-rt-weak-state rt-endgame-sweep-state (make-hasheq))
(define-rt-weak-state rt-prev-ally-bldgs    (make-hasheqv))
(define-rt-weak-state rt-upgrade-spike-state (make-hasheq))
(define-rt-weak-state rt-l2-addon-fail-state (make-hash))
(define-rt-weak-state rt-stall-watchdog-state (make-stall-watchdog-state))
(define-rt-weak-state rt-arbiter-ledger (make-arbiter-ledger))
(define-rt-weak-state rt-prev-unit-ehp (make-hasheqv))
(define-rt-weak-state rt-skip-build-order-box (box #f))
;; Vector `#(prev-frame prev-ally-combat-tag-set prev-ally-worker-tag-set)` for inter-scenario reset in `--no-macro` batches.
(define-rt-weak-state rt-arena-batch-tracker (vector -1 (seteqv) (seteqv)))

(define (rt-skip-build-order? rt)
  (and (live-bot-runtime? rt) (unbox (rt-skip-build-order-box rt)) #t))

(define (set-rt-skip-build-order?! rt val)
  (when (live-bot-runtime? rt)
    (set-box! (rt-skip-build-order-box rt) (and val #t))))

;; True ONLY when a real home-base macro economy exists to rally/pull back to.
;; Returns `#t` on normal ladder (`skip-build-order? = #f` AND `live-th-cnt >= 1`, ZERO diff!),
;; and `#f` in Tactics Arena (`--no-macro`) as well as 0-TH unit tests / base-trade last stands.
(define (l34-has-home-economy-base? rt live-th-cnt)
  (and (not (rt-skip-build-order? rt))
       (> (or live-th-cnt 0) 0)))

;; Loop 84 (Version C "C is for Cheese"): Per-runtime weak state preserving exact 19-field
;; `(struct live-bot-runtime ...)` arity with 100% ZERO diff when `cheese-mode? = #f`.
(define-rt-weak-state rt-cheese-state (make-hasheq))
(define-rt-weak-state rt-physical-refusals-ht (make-hasheq))
(define-rt-weak-state rt-macro-demand-state (make-hasheq))
;; Single-pass Layer 1 per-frame perception snapshot cache (`#(frame au ab eu eb skip-bo? fp)`).
(define-rt-weak-state rt-frame-perception-box (box #f))

;; Clean-sheet v2 engine per-runtime weak states (preserving exact 19-field live-bot-runtime ABI).
(define-values (rt-macro-engine-state reset-rt-macro-engine-state!)
  (make-resettable-rt-weak-state m2:make-macro-engine-state))
(define-values (rt-tactics-engine-state reset-rt-tactics-engine-state!)
  (make-resettable-rt-weak-state t2:make-tactics-engine-state))
(define-values (rt-worker-sat-state reset-rt-worker-sat-state!)
  (make-resettable-rt-weak-state wsat:make-worker-sat-state))
(define-rt-weak-state rt-attention-controller-box (box #f))
;; `#(initialized? prev-frame last-race)` for first-tick / rewind camera centering in v2 mode.
(define-rt-weak-state rt-v2-cam-init-vec (vector #f -1 'Unknown))

(define (rt-attention-controller rt)
  (define b (rt-attention-controller-box rt))
  (or (unbox b)
      (let* ([r0 (if (live-bot-runtime? rt) (live-bot-runtime-actual-race rt) 'Terran)]
             [r (if (memq r0 '(Zerg Terran Protoss)) r0 'Terran)]
             [ctrl (fp2:make-human-attention-controller
                    #:profile (fp2:make-pro-fairplay-profile r)
                    #:initial-cam-x SC2-DEFAULT-HOME-BASE-X
                    #:initial-cam-y SC2-DEFAULT-HOME-BASE-Y)])
        (set-box! b ctrl)
        ctrl)))

(define (rt-frame-perception rt)
  (define v (and (live-bot-runtime? rt) (unbox (rt-frame-perception-box rt))))
  (and (vector? v) (vector-ref v 6)))

(define (rt-build-frame-perception! rt obs)
  (define fr (safe-nonneg-int (hash-ref obs 'frame 0) 0))
  (define au (hash-ref obs 'ally-units '()))
  (define raw-ab (hash-ref obs 'ally-buildings '()))
  (define ut (and (live-bot-runtime? rt) (live-bot-runtime-used-creep-tumors rt)))
  (define ab
    (if (and (set? ut) (not (set-empty? ut)))
        (filter (lambda (b)
                  (not (and (hash? b)
                            (eq? (unit-type-sym b) 'creep-tumor-burrowed)
                            (set-member? ut (hash-ref b 'id 0))))) ; physics: 0 null tag; skip inert spent tumors
                raw-ab)
        raw-ab))
  (define eu (hash-ref obs 'enemy-units '()))
  (define eb (hash-ref obs 'enemy-buildings '()))
  (define skip-bo? (rt-skip-build-order? rt))
  (define r0 (live-bot-runtime-actual-race rt))
  (define fp
    (build-frame-perception
     fr au ab eu eb
     #:minerals (hash-ref obs 'minerals 0)
     #:vespene (hash-ref obs 'gas 0)
     #:supply-used (hash-ref obs 'supply-used 0)
     #:supply-cap (hash-ref obs 'supply-cap 0)
     #:race (if (and (symbol? r0) (not (eq? r0 'Unknown))) r0 (hash-ref obs 'race 'Unknown))
     #:skip-build-order? skip-bo?))
  (when (live-bot-runtime? rt)
    (set-box! (rt-frame-perception-box rt) (vector fr au raw-ab eu eb skip-bo? fp)))
  fp)

(define (rt-ensure-frame-perception! rt obs)
  (define fr (safe-nonneg-int (hash-ref obs 'frame 0) 0))
  (define au (hash-ref obs 'ally-units '()))
  (define ab (hash-ref obs 'ally-buildings '()))
  (define eu (hash-ref obs 'enemy-units '()))
  (define eb (hash-ref obs 'enemy-buildings '()))
  (define skip-bo? (rt-skip-build-order? rt))
  (define v (and (live-bot-runtime? rt) (unbox (rt-frame-perception-box rt))))
  (if (and (vector? v)
           (= (vector-ref v 0) fr)
           (eq? (vector-ref v 1) au)
           (eq? (vector-ref v 2) ab)
           (eq? (vector-ref v 3) eu)
           (eq? (vector-ref v 4) eb)
           (eq? (vector-ref v 5) skip-bo?))
      (vector-ref v 6)
      (rt-build-frame-perception! rt obs)))

;; Closed-loop physical-refusal feedback (`rt` <-> Wire <-> Brain).
(define (rt-record-physical-refusal! rt sym reason frame [ttl-frames 64])
  (when (and (live-bot-runtime? rt) (symbol? sym))
    (define fr (if (exact-integer? frame) frame 0))
    (hash-set! (rt-physical-refusals-ht rt) sym (list reason fr (+ fr (max 1 ttl-frames))))))

(define (rt-clear-physical-refusal! rt sym)
  (when (and (live-bot-runtime? rt) (symbol? sym))
    (hash-remove! (rt-physical-refusals-ht rt) sym)))

(define (rt-active-physical-refusals rt frame [wire-refusals #f])
  (define fr (if (exact-integer? frame) frame 0))
  (define out (make-hasheq))
  (when (live-bot-runtime? rt)
    (define ht (rt-physical-refusals-ht rt))
    (for ([sym (in-list (hash-keys ht))])
      (define entry (hash-ref ht sym #f))
      (if (and (list? entry) (>= (length entry) 3) (<= (second entry) fr) (< fr (third entry)))
          (hash-set! out sym (cons (first entry) (third entry)))
          (hash-remove! ht sym))))
  (cond
    [(hash? wire-refusals)
     (for ([(sym val) (in-hash wire-refusals)] #:when (symbol? sym))
       (define-values (reason exp-f)
         (cond [(and (pair? val) (real? (cdr val))) (values (car val) (inexact->exact (round (cdr val))))]
               [(real? val) (values 'wire-refusal (inexact->exact (round val)))]
               [(symbol? val) (values val (+ fr 64))]
               [else (values 'wire-refusal (+ fr 64))]))
       (hash-set! out sym (cons reason exp-f))
       (when (live-bot-runtime? rt) (rt-record-physical-refusal! rt sym reason fr (max 1 (- exp-f fr)))))]
    [(list? wire-refusals)
     (for ([rec (in-list wire-refusals)] #:when (and (list? rec) (>= (length rec) 2) (symbol? (first rec))))
       (hash-set! out (first rec) (cons (second rec) (+ fr 64)))
       (when (live-bot-runtime? rt) (rt-record-physical-refusal! rt (first rec) (second rec) fr 64)))])
  (for/hasheq ([(k v) (in-hash out)]) (values k v)))

(define (rt-cheese-mode? rt)
  (and (live-bot-runtime? rt)
       (hash-ref (rt-cheese-state rt) 'enabled? #f)
       #t))

(define (rt-cheese-started-as-random? rt)
  (and (live-bot-runtime? rt)
       (or (hash-ref (rt-cheese-state rt) 'started-as-random? #f)
           (eq? (live-bot-runtime-configured-race rt) 'Random))
       #t))

(define (set-rt-cheese-started-as-random?! rt val)
  (when (live-bot-runtime? rt)
    (hash-set! (rt-cheese-state rt) 'started-as-random? (and val #t))))

(define (coerce-cheese-profile-arg prof)
  (cond
    [(not prof) 'auto]
    [(symbol? prof)
     (define low (string-downcase (symbol->string prof)))
     (if (or (string=? low "") (string=? low "auto")) 'auto (string->symbol low))]
    [(string? prof)
     (define low (string-downcase (string-trim prof)))
     (if (or (string=? low "") (string=? low "auto")) 'auto (string->symbol low))]
    [else 'auto]))

(define (set-rt-cheese-mode?! rt val [profile #f] [seed #f])
  (when (live-bot-runtime? rt)
    (define cst (rt-cheese-state rt))
    (hash-set! cst 'enabled? (and val #t))
    (when profile
      (hash-set! cst 'requested-profile (coerce-cheese-profile-arg profile))
      (hash-remove! cst 'active-spec))
    (when seed
      (hash-set! cst 'seed seed))))

(define (rt-cheese-profile rt)
  (if (live-bot-runtime? rt)
      (hash-ref (rt-cheese-state rt) 'requested-profile 'auto)
      'auto))

(define (set-rt-cheese-profile! rt prof)
  (when (live-bot-runtime? rt)
    (define cst (rt-cheese-state rt))
    (hash-set! cst 'requested-profile (coerce-cheese-profile-arg prof))
    (hash-remove! cst 'active-spec)))

(define (rt-cheese-active-spec rt)
  (and (live-bot-runtime? rt)
       (let ([s (hash-ref (rt-cheese-state rt) 'active-spec #f)])
         (and (cheese-build-spec? s) s))))

(define (cheese-mode-active? rt)
  (and (rt-cheese-mode? rt)
       (not (rt-skip-build-order? rt))
       (not (hash-ref (rt-cheese-state rt) 'fallback-triggered? #f))
       (cheese-build-spec? (hash-ref (rt-cheese-state rt) 'active-spec #f))))

(define (rt-cheese-phase rt)
  (if (not (rt-cheese-mode? rt))
      #f
      (let ([cst (rt-cheese-state rt)])
        (cond
          [(hash-ref cst 'fallback-triggered? #f) 'fallback]
          [(eq? (hash-ref cst 'cheese-phase #f) 'follow-up) 'follow-up]
          [(hash-ref cst 'committed? #f) 'commit]
          [else 'build]))))

(define (rt-cheese-committed? rt)
  (and (cheese-mode-active? rt)
       (or (hash-ref (rt-cheese-state rt) 'committed? #f)
           (eq? (hash-ref (rt-cheese-state rt) 'cheese-phase #f) 'follow-up))
       #t))

(define (rt-cheese-proxy-xy rt)
  (and (cheese-mode-active? rt)
       (let ([p (hash-ref (rt-cheese-state rt) 'proxy-xy #f)])
         (and (pair? p) p))))

(define (rt-cheese-opening-viability rt)
  (if (not (rt-cheese-mode? rt))
      1.0 ; physics: 1.0 baseline macro viability outside cheese mode
      (exact->inexact (hash-ref (rt-cheese-state rt) 'opening-viability 1.0)))) ; physics: 1.0 initial opening viability

(define (rt-cheese-proxy-worker-tags rt)
  (if (not (cheese-mode-active? rt))
      (seteqv)
      (let* ([cst (rt-cheese-state rt)]
             [fp (rt-frame-perception rt)]
             [alive-ws (and fp (frame-perception-ally-workers fp))]
             [alive-ht
              (and (pair? alive-ws)
                   (for/hasheqv ([w (in-list alive-ws)]
                                 #:when (and (hash? w) (> (safe-nonneg-int (hash-ref w 'id 0) 0) 0))) ; physics: >0 positive SC2 unit tag
                     (values (safe-nonneg-int (hash-ref w 'id 0) 0) w)))]
             [ptags (hash-ref cst 'proxy-worker-tags '())]
             [htags (hash-ref cst 'pulled-worker-tags '())])
        (for/fold ([s (seteqv)])
                  ([t (in-list (append (if (list? ptags) ptags '())
                                       (if (list? htags) htags '())))])
          (if (and (exact-integer? t)
                   (> t 0) ; physics: >0 positive SC2 unit tag
                   (or (not alive-ht) (hash-has-key? alive-ht t)))
              (set-add s t)
              s)))))

(define (cheese-clear-transient-state! cst)
  (for ([k (in-list '(active-spec resolved-our-race resolved-enemy-race last-frame
                      proxy-xy proxy-xy-resolved opening-viability
                      proxy-wp proxy-worker-tags proxy-worker-reached-wp
                      dispatched-proxy-builder-tags proxy-builder-deaths
                      proxy-built-any? committed? commit-frame commit-sec pulled-worker-tags
                      fallback-triggered? cannon-pylon-deaths cannon-pylon-prev-cnt
                      prism-last-phase-frame nydus-spotter-ov-id proxy-spine-pivoted?
                      cheese-phase followup-frame edge-detected?
                      commit-enemy-val-lost bo-seeded-spec-id
                      cannon-wall-spots cannon-wall-idx proxy-battery-xy
                      nydus-perch-xy bunker-choke-xy
                      proxy-xy-used-exps? proxy-xy-used-bfs?
                      prev-wounded-enemy-wids enemy-workers-killed-est))])
    (hash-remove! cst k)))

(define (cheese-canon-sym s)
  (case s
    [(barracks-tech-lab) 'barracks-techlab]
    [(factory-tech-lab) 'factory-techlab]
    [(starport-tech-lab) 'starport-techlab]
    [(warpgate) 'warp-gate-research]
    [(zergling-movementspeed) 'metabolic-boost]
    [(punisher-grenades) 'concussive-shells]
    [(cloaking-field) 'banshee-cloak]
    [else s]))

(define (cheese-obs-has-unit-or-bldg? obs req-sym)
  (define rsym (cheese-canon-sym req-sym))
  (define (matches-u? u)
    (and (hash? u)
         (let ([ut (fast-canonical-unit-sym (unit-type-sym u))])
           (or (eq? ut rsym)
               (and (eq? rsym 'warp-prism) (memq ut '(warp-prism warp-prism-phasing)))
               (and (eq? rsym 'siege-tank) (memq ut '(siege-tank siege-tank-sieged)))
               (and (eq? rsym 'viking-fighter) (memq ut '(viking viking-fighter viking-assault)))
               (and (eq? rsym 'hellion) (memq ut '(hellion hellbat)))
               (and (eq? rsym 'nydus-worm) (memq ut '(nydus-worm nydus-canal)))))))
  (or (ormap matches-u? (hash-ref obs 'ally-units '()))
      (ormap (lambda (b)
               (and (hash? b)
                    (let ([bt (fast-canonical-structure-sym (unit-type-sym b))])
                      (or (eq? bt rsym)
                          (and (eq? rsym 'nydus-worm) (memq bt '(nydus-worm nydus-canal)))))))
             (hash-ref obs 'ally-buildings '()))))

(define (cheese-obs-has-upgrade? obs req-upg)
  (define rupg (cheese-canon-sym req-upg))
  (define upgs (hash-ref obs 'researched-upgrades '()))
  (and (list? upgs)
       (ormap (lambda (u)
                (define us (if (symbol? u) (cheese-canon-sym u)
                               (if (string? u) (cheese-canon-sym (string->symbol (string-downcase u))) #f)))
                (eq? us rupg))
              upgs)))

(define (cheese-compute-live-combat-supply obs [include-queens? #f])
  (for/fold ([sup 0.0]) ([u (in-list (hash-ref obs 'ally-units '()))] #:when (hash? u))
    (define ut (fast-canonical-unit-sym (unit-type-sym u)))
    (cond
      [(and include-queens? (eq? ut 'queen))
       (fl+ sup 2.0)]
      [(and (combat-unit-record? u)
            (not (memq ut '(scv probe drone queen overlord overseer observer warp-prism warp-prism-phasing medivac))))
       (define u-sup
         (case ut
           [(zergling baneling) 0.5]
           [(ravager) 3.0]
           [else (flmax 1.0 (exact->inexact (sc2-supply-cost ut 1)))]))
       (fl+ sup u-sup)]
      [else sup])))

;; Unified forward/proxy structure spatial classifier across completed, in-progress,
;; and active constructing/in-transit building records.
(define (ally-forward-or-proxy-structure? b home-xy nat-xy proxy-xy)
  (and (hash? b)
       (let ([csym (fast-canonical-structure-sym (unit-type-sym b))]
             [rx (hash-ref b 'x #f)]
             [ry (hash-ref b 'y #f)])
         (and (not (memq csym '(creep-tumor creep-tumor-burrowed creep-tumor-queen unknown)))
              (real? rx) (real? ry)
              (let ([bx (exact->inexact rx)]
                    [by (exact->inexact ry)])
                (and (not (nan? bx)) (not (nan? by))
                     (not (infinite? bx)) (not (infinite? by))
                     (fl> bx -900.0) ; physics: >-900.0 valid on-map X coordinate
                     (fl> by -900.0) ; physics: >-900.0 valid on-map Y coordinate
                     (or (and (pair? proxy-xy)
                              (real? (car proxy-xy))
                              (real? (cdr proxy-xy))
                              (fl<= (fast-dist2d bx by
                                                 (exact->inexact (car proxy-xy))
                                                 (exact->inexact (cdr proxy-xy)))
                                    22.0)) ; physics: <=22.0t forward/proxy cluster radius around proxy-xy
                         (and (pair? home-xy)
                              (real? (car home-xy))
                              (real? (cdr home-xy))
                              (fl> (fast-dist2d bx by
                                                (exact->inexact (car home-xy))
                                                (exact->inexact (cdr home-xy)))
                                   32.0) ; physics: >32.0t beyond home main perimeter
                              (or (not (and (pair? nat-xy)
                                            (real? (car nat-xy))
                                            (real? (cdr nat-xy))))
                                  (fl> (fast-dist2d bx by
                                                    (exact->inexact (car nat-xy))
                                                    (exact->inexact (cdr nat-xy)))
                                       24.0)))))))))) ; physics: >24.0t beyond natural expansion perimeter

;; Merge completed/allied (`'ally-buildings`) and under-construction (`'in-progress-buildings`)
;; structure lists without double-counting duplicate tags or identical 0.5t lattice footprints.
(define (cheese-collect-all-ally-structures obs)
  (define l1 (let ([v (hash-ref obs 'ally-buildings '())]) (if (list? v) v '())))
  (define l2 (let ([v (hash-ref obs 'in-progress-buildings '())]) (if (list? v) v '())))
  (cond
    [(null? l2) (if (eq? (hash-ref obs '__sanitized? #f) #t) l1 (filter hash? l1))]
    [else
     (define seen-ids (mutable-seteqv))
     (define seen-pos (make-hash))
     (define acc '())
     (for ([b (in-list (append l1 l2))] #:when (hash? b))
       (define bid (safe-nonneg-int (hash-ref b 'id 0) 0)) ; physics: 0 null unit tag
       (define rx (hash-ref b 'x #f))
       (define ry (hash-ref b 'y #f))
       (define pkey
         (and (real? rx) (real? ry)
              (list (fast-canonical-structure-sym (unit-type-sym b))
                    (exact-round (* 2.0 (exact->inexact rx))) ; physics: 0.5t SC2 placement lattice key
                    (exact-round (* 2.0 (exact->inexact ry)))))) ; physics: 0.5t SC2 placement lattice key
       (define dup?
         (or (and (> bid 0) (set-member? seen-ids bid)) ; physics: >0 positive unit tag
             (and (<= bid 0) pkey (hash-has-key? seen-pos pkey)))) ; physics: <=0 untagged synthetic entry
       (unless dup?
         (when (> bid 0) (set-add! seen-ids bid)) ; physics: >0 positive unit tag
         (when pkey (hash-set! seen-pos pkey #t))
         (set! acc (cons b acc))))
     (reverse acc)]))

(define (cheese-worker-has-active-build-cmd? w oledger)
  (and (hash? w)
       (or (worker-has-engine-build-order? w)
           (let ([wid (safe-nonneg-int (hash-ref w 'id 0) 0)]) ; physics: 0 null unit tag
             (and (> wid 0) ; physics: >0 positive worker tag
                  oledger
                  (order-ledger-unit-has-active-build? oledger wid w)))
           (let ([ords (hash-ref w 'orders #f)])
             (and (list? ords)
                  (for/or ([o (in-list ords)] #:when (hash? o))
                    (define aid
                      (safe-nonneg-int (hash-ref o 'ability-id (hash-ref o 'ability_id 0)) 0)) ; physics: 0 null ability
                    (and (> aid 0) ; physics: >0 positive ability ID
                         (eq? (fast-order-protection-class aid) 'build-structure))))))))

(define (cheese-worker-active-build-at-proxy? w oledger home-xy nat-xy proxy-xy dispatched-pbuilders)
  (and (cheese-worker-has-active-build-cmd? w oledger)
       (let* ([ords (hash-ref w 'orders #f)]
              [ord0 (and (list? ords) (pair? ords) (hash? (car ords)) (car ords))]
              [tx0 (or (hash-ref w 'order-target-x #f)
                       (and ord0 (or (hash-ref ord0 'target-x #f) (hash-ref ord0 'x #f))))]
              [ty0 (or (hash-ref w 'order-target-y #f)
                       (and ord0 (or (hash-ref ord0 'target-y #f) (hash-ref ord0 'y #f))))]
              [wx (hash-ref w 'x #f)]
              [wy (hash-ref w 'y #f)]
              [wid (safe-nonneg-int (hash-ref w 'id 0) 0)]) ; physics: 0 null unit tag
         (or (and (real? tx0) (real? ty0)
                  (ally-forward-or-proxy-structure?
                   (hasheq 'type 'pylon 'x tx0 'y ty0)
                   home-xy nat-xy proxy-xy))
             (and (real? wx) (real? wy)
                  (or (memv wid dispatched-pbuilders)
                      (not (and (real? tx0) (real? ty0))))
                  (ally-forward-or-proxy-structure?
                   (hasheq 'type 'pylon 'x wx 'y wy)
                   home-xy nat-xy proxy-xy))))))

(define (cheese-hit-trigger-met? cspec obs elapsed-sec live-combat-sup #:proxy-xy [pxy #f])
  (define ht (cheese-build-spec-hit-trigger cspec))
  (define prof-id (cheese-build-spec-id cspec))
  (define min-sup (exact->inexact (hash-ref ht 'min-combat-supply 0))) ; physics: 0 supply floor
  (define min-sec (exact->inexact (hash-ref ht 'min-sec 0.0))) ; physics: 0.0s time floor
  (define key-unit (hash-ref ht 'key-unit-req #f))
  (define key-upg (hash-ref ht 'key-upgrade-req #f))
  (define base-hit?
    (and (fl>= live-combat-sup min-sup)
         (fl>= elapsed-sec min-sec)
         (or (not key-unit) (cheese-obs-has-unit-or-bldg? obs key-unit))
         (or (not key-upg)
             (cheese-obs-has-upgrade? obs key-upg)
             ;; Failsafe: never stall forever if research structure was sniped past hit-time + 50s
             (fl>= elapsed-sec (fl+ min-sec 50.0))))) ; pro-data: +50.0s sniped-research failsafe runway
  (or base-hit?
      ;; Loop 87F (Track 2 #3): Broaden commit detection for trading proxy-gate/prism hits so
      ;; pvt-proxy-4gate & pvz-32p-8gate never stall in 'build -> 'fallback while actively attacking!
      (let* ([ally-us (let ([v (hash-ref obs 'ally-units '())]) (if (list? v) v '()))]
             [ally-bs (cheese-collect-all-ally-structures obs)]
             [bx0 (exact->inexact (fast-finite-real (hash-ref obs 'base-x 32.0) 32.0))] ; physics: 32.0t fallback main X
             [by0 (exact->inexact (fast-finite-real (hash-ref obs 'base-y 32.0) 32.0))] ; physics: 32.0t fallback main Y
             [nx0 (exact->inexact (fast-finite-real (hash-ref obs 'natural-x (fl+ bx0 16.0)) (fl+ bx0 16.0)))] ; physics: 16.0t fallback nat offset
             [ny0 (exact->inexact (fast-finite-real (hash-ref obs 'natural-y (fl+ by0 16.0)) (fl+ by0 16.0)))] ; physics: 16.0t fallback nat offset
             [home-xy (cons bx0 by0)]
             [nat-xy (cons nx0 ny0)]
             [ex (exact->inexact (fast-finite-real (hash-ref obs 'enemy-x 158.0) 158.0))] ; physics: 158.0t fallback enemy X
             [ey (exact->inexact (fast-finite-real (hash-ref obs 'enemy-y 158.0) 158.0))] ; physics: 158.0t fallback enemy Y
             [enx (exact->inexact (fast-finite-real (hash-ref obs 'enemy-natural-x (hash-ref obs 'enemy-expand-x ex)) ex))]
             [eny (exact->inexact (fast-finite-real (hash-ref obs 'enemy-natural-y (hash-ref obs 'enemy-expand-y ey)) ey))]
             [live-combat-cnt 0] ; physics: 0 initial combat unit count
             [live-zealot-cnt 0] ; physics: 0 initial zealot count
             [combat-near-enemy-cnt 0] ; physics: 0 initial forward combat count
             [has-active-fwd-prism? #f])
        (for ([u (in-list ally-us)] #:when (hash? u))
          (define raw-ut (unit-type-sym u))
          (define ut (fast-canonical-unit-sym raw-ut))
          (define ux (and (real? (hash-ref u 'x #f)) (exact->inexact (hash-ref u 'x 0.0)))) ; physics: 0.0 coordinate fallback
          (define uy (and (real? (hash-ref u 'y #f)) (exact->inexact (hash-ref u 'y 0.0)))) ; physics: 0.0 coordinate fallback
          (when (or (eq? raw-ut 'warp-prism-phasing)
                    (and (eq? ut 'warp-prism) ux uy
                         (or (fl<= (fast-dist2d ux uy ex ey) 26.0) ; physics: <=26.0t forward prism proximity
                             (fl<= (fast-dist2d ux uy enx eny) 26.0)))) ; physics: <=26.0t forward prism proximity
            (set! has-active-fwd-prism? #t))
          (when (and (combat-unit-record? u)
                     (not (memq ut '(scv probe drone queen overlord overseer observer warp-prism warp-prism-phasing medivac))))
            (set! live-combat-cnt (add1 live-combat-cnt))
            (when (eq? ut 'zealot)
              (set! live-zealot-cnt (add1 live-zealot-cnt)))
            (when (and ux uy
                       (or (fl<= (fast-dist2d ux uy ex ey) 28.0) ; physics: <=28.0t enemy base attack zone
                           (fl<= (fast-dist2d ux uy enx eny) 28.0))) ; physics: <=28.0t enemy natural attack zone
              (set! combat-near-enemy-cnt (add1 combat-near-enemy-cnt)))))
        (define proxy-prod-ready?
          (for/or ([b (in-list ally-bs)])
            (and (hash? b)
                 (>= (exact->inexact (hash-ref b 'build-progress 1.0)) 0.99) ; physics: >=0.99 completed facility
                 (let ([bt (fast-canonical-structure-sym (unit-type-sym b))])
                   (and (memq bt '(gateway warp-gate robotics-facility stargate barracks))
                        (ally-forward-or-proxy-structure? b home-xy nat-xy pxy))))))
        (define has-proxy-cannon-hit?
          (and (eq? (cheese-build-spec-proxy-kind cspec) 'close-cannon)
               (for/or ([b (in-list ally-bs)])
                 (and (hash? b)
                      (eq? (fast-canonical-structure-sym (unit-type-sym b)) 'photon-cannon)
                      (ally-forward-or-proxy-structure? b home-xy nat-xy pxy)))))
        (or (and has-proxy-cannon-hit?
                 (fl>= elapsed-sec min-sec))
            (and (eq? prof-id 'pvt-proxy-4gate-zealot-stalker)
                 (fl>= elapsed-sec min-sec)
                 proxy-prod-ready?
                 (>= live-combat-cnt 4)) ; pro-data: >=4 combat units for 4-gate commit
            (and (eq? prof-id 'pvz-32p-8gate-chargelot-prism)
                 (fl>= elapsed-sec (fl- min-sec 15.0)) ; pro-data: -15.0s early prism warp-in window
                 has-active-fwd-prism?
                 (>= live-zealot-cnt 6)) ; pro-data: >=6 chargelots with forward prism
            (and (fl>= elapsed-sec (fl+ min-sec 15.0)) ; pro-data: +15.0s active siege commit window
                 (fl>= live-combat-sup (flmax 6.0 (fl* 0.55 min-sup))) ; pro-data: >=6.0 supply or 55% hit threshold
                 (>= combat-near-enemy-cnt 3)))))) ; pro-data: >=3 combat units engaging enemy base

(define (cheese-normalize-known-race v)
  (cond
    [(symbol? v)
     (case v
       [(Zerg zerg) 'Zerg]
       [(Terran terran) 'Terran]
       [(Protoss protoss) 'Protoss]
       [else #f])]
    [(string? v)
     (let ([s (string-downcase (string-trim v))])
       (cond
         [(string=? s "zerg") 'Zerg]
         [(string=? s "terran") 'Terran]
         [(string=? s "protoss") 'Protoss]
         [else #f]))]
    [else #f]))

(define (cheese-infer-enemy-race-from-obs rt obs [ctx-eff-er #f])
  (or (cheese-normalize-known-race (unbox (rt-enemy-race-box rt)))
      (cheese-normalize-known-race ctx-eff-er)
      (cheese-normalize-known-race (hash-ref obs 'enemy-race #f))
      (cheese-normalize-known-race (hash-ref obs 'opponent-requested-race #f))
      (cheese-normalize-known-race (unbox (rt-initial-enemy-race-box rt)))
      (for/or ([e (in-list (append (hash-ref obs 'enemy-units '())
                                   (hash-ref obs 'enemy-buildings '())))])
        (and (hash? e)
             (not (eq? (hash-ref e 'is-hallucination #f) #t))
             (not (eq? (hash-ref e 'hallucination #f) #t))
             (not (eq? (hash-ref e 'hallucination? #f) #t))
             (not (eq? (hash-ref e 'changeling? #f) #t))
             (let ([t (unit-type-sym e)])
               (cond
                 [(memq t '(drone zergling roach ravager baneling hydralisk queen overlord hatchery spawning-pool extractor)) 'Zerg]
                 [(memq t '(scv marine marauder reaper hellion siege-tank command-center orbital-command barracks supply-depot refinery)) 'Terran]
                 [(memq t '(probe zealot stalker adept sentry immortal warp-prism nexus pylon gateway assimilator cybernetics-core forge)) 'Protoss]
                 [else #f]))))
      'Unknown))

;; Synchronize Version C cheese state for the current step.
;; Fast `#f` path when `(not (rt-cheese-mode? rt))` (ZERO overhead on normal macro).
(define (cheese-sync-state! rt obs [ctx-eff-er #f])
  (cond
    [(or (not (rt-cheese-mode? rt)) (rt-skip-build-order? rt)) #f]
    [else
     (define cst (rt-cheese-state rt))
     (define frame (safe-nonneg-int (hash-ref obs 'frame 0) 0))
     (define prev-f (hash-ref cst 'last-frame -1))
     (when (and (>= prev-f 0) (< frame prev-f))
       (cheese-clear-transient-state! cst))
     (hash-set! cst 'last-frame frame)
     (define elapsed-sec (/ (exact->inexact frame) 22.4))
     ;; Resolve our actual rolled race from `obs` FIRST (falling back to ally units/bldgs if
     ;; `obs 'race` is 'Random/"Random", then `actual-race`) so `Mothman-XC` (`BotRace: "Random"`)
     ;; ALWAYS passes its real rolled race ('Zerg/'Terran/'Protoss - NEVER 'Random!) at frame 0.
     (define our-race
       (let* ([detected (detect-actual-race-from-obs obs (live-bot-runtime-actual-race rt))]
              [norm-det (cheese-normalize-known-race detected)])
         (or norm-det
             (cheese-normalize-known-race
              (detect-actual-race-from-obs (hash-remove (hash-remove obs 'actual-race) 'race)
                                           (live-bot-runtime-actual-race rt)))
             (cheese-normalize-known-race (live-bot-runtime-actual-race rt))
             'Zerg)))
     (define eff-er (cheese-infer-enemy-race-from-obs rt obs ctx-eff-er))
     (define req-prof (hash-ref cst 'requested-profile 'auto))
     (define seed (hash-ref cst 'seed 0))
     (define started-rand? (rt-cheese-started-as-random? rt))
     (define cur-spec (hash-ref cst 'active-spec #f))
     (define prev-our-r (hash-ref cst 'resolved-our-race #f))
     (define prev-er (hash-ref cst 'resolved-enemy-race 'Unknown))
     (define random-first-sighting?
       (and (cheese-build-spec? cur-spec)
            (eq? our-race prev-our-r)
            (not (memq prev-er '(Zerg Terran Protoss)))
            (memq eff-er '(Zerg Terran Protoss))
            #t))
     (define random-reveal-mismatch-abort?
       (and random-first-sighting?
            (not (memq (cheese-build-spec-matchup cur-spec) '(ZvX TvX PvX)))
            (not (eq? (cheese-build-spec-matchup cur-spec)
                      (resolve-matchup-symbol our-race eff-er)))))
     (when random-first-sighting?
       (hash-set! cst 'resolved-enemy-race eff-er))
     (define cspec
       (cond
         [random-first-sighting? cur-spec]
         [(and (cheese-build-spec? cur-spec)
               (eq? our-race prev-our-r)
               (or (not (eq? req-prof 'auto))
                   (eq? eff-er prev-er)
                   (not (memq eff-er '(Zerg Terran Protoss)))
                   (>= elapsed-sec 45.0))) ; pro-data: >=45.0s known-matchup spec lock
          cur-spec]
         [else
          (define picked
            (select-cheese-build-spec our-race eff-er req-prof seed
                                      #:started-as-random? started-rand?))
          (hash-set! cst 'active-spec picked)
          (hash-set! cst 'resolved-our-race our-race)
          (hash-set! cst 'resolved-enemy-race eff-er)
          picked]))
     (define live-combat-sup
       (cheese-compute-live-combat-supply
        obs
        (and (memq 'queen (cheese-build-spec-army-comp cspec)) #t)))
     (define base-x-sync
       (exact->inexact (fast-finite-real (hash-ref obs 'base-x SC2-DEFAULT-HOME-BASE-X)
                                         SC2-DEFAULT-HOME-BASE-X)))
     (define base-y-sync
       (exact->inexact (fast-finite-real (hash-ref obs 'base-y SC2-DEFAULT-HOME-BASE-Y)
                                         SC2-DEFAULT-HOME-BASE-Y)))
     (define nat-x-sync
       (exact->inexact (fast-finite-real (hash-ref obs 'natural-x (fl+ base-x-sync 16.0)) ; physics: 16.0t fallback natural offset
                                         (fl+ base-x-sync 16.0)))) ; physics: 16.0t fallback natural offset
     (define nat-y-sync
       (exact->inexact (fast-finite-real (hash-ref obs 'natural-y (fl+ base-y-sync 16.0)) ; physics: 16.0t fallback natural offset
                                         (fl+ base-y-sync 16.0)))) ; physics: 16.0t fallback natural offset
     (define enemy-x-sync
       (exact->inexact (fast-finite-real (hash-ref obs 'enemy-x SC2-DEFAULT-ENEMY-BASE-X)
                                         SC2-DEFAULT-ENEMY-BASE-X)))
     (define enemy-y-sync
       (exact->inexact (fast-finite-real (hash-ref obs 'enemy-y SC2-DEFAULT-ENEMY-BASE-Y)
                                         SC2-DEFAULT-ENEMY-BASE-Y)))
     (define home-xy-sync (cons base-x-sync base-y-sync))
     (define nat-xy-sync (cons nat-x-sync nat-y-sync))
     (define proxy-spec? (not (eq? (cheese-build-spec-proxy-kind cspec) 'none)))
     (when (and proxy-spec? (not (pair? (hash-ref cst 'proxy-xy #f))))
       (hash-set! cst 'proxy-xy
                  (cons (fl+ base-x-sync (fl* 0.62 (fl- enemy-x-sync base-x-sync))) ; physics: 62% forward proxy anchor
                        (fl+ base-y-sync (fl* 0.62 (fl- enemy-y-sync base-y-sync)))))) ; physics: 62% forward proxy anchor
     (define pxy0 (hash-ref cst 'proxy-xy #f))
     (define all-ally-bldgs-sync (cheese-collect-all-ally-structures obs))
     (define placed-fwd-bldgs
       (for/list ([b (in-list all-ally-bldgs-sync)]
                  #:when (and (ally-forward-or-proxy-structure? b home-xy-sync nat-xy-sync pxy0)
                              (not (eq? (hash-ref b 'in-transit? #f) #t))
                              (fl> (exact->inexact (hash-ref b 'build-progress 1.0)) 0.0))) ; physics: >0.0 placed foundation progress
         b))
     (define in-transit-fwd-bldgs
       (for/list ([b (in-list all-ally-bldgs-sync)]
                  #:when (and (ally-forward-or-proxy-structure? b home-xy-sync nat-xy-sync pxy0)
                              (eq? (hash-ref b 'in-transit? #f) #t)))
         b))
     (when (and proxy-spec?
                (pair? placed-fwd-bldgs)
                (not (hash-ref cst 'proxy-xy-resolved #f)))
       (define fb0 (car placed-fwd-bldgs))
       (hash-set! cst 'proxy-xy
                  (cons (exact->inexact (hash-ref fb0 'x base-x-sync))
                        (exact->inexact (hash-ref fb0 'y base-y-sync))))
       (hash-set! cst 'proxy-xy-resolved #t))
     (define pxy (hash-ref cst 'proxy-xy #f))
     (define any-bldg-near-proxy? (pair? placed-fwd-bldgs))
     (define any-cannon-near-proxy?
       (and (eq? (cheese-build-spec-proxy-kind cspec) 'close-cannon)
            (for/or ([b (in-list placed-fwd-bldgs)])
              (eq? (fast-canonical-structure-sym (unit-type-sym b)) 'photon-cannon))))
     (when any-bldg-near-proxy?
       (hash-set! cst 'proxy-built-any? #t))
     (define fallback-sec (exact->inexact (cheese-build-spec-fallback-macro-sec cspec)))
     (define proxy-destroyed-fallback?
       (and (not (eq? (cheese-build-spec-proxy-kind cspec) 'none))
            (hash-ref cst 'proxy-built-any? #f)
            (fl>= elapsed-sec 180.0)
            (fl< live-combat-sup 4.0)
            (not any-bldg-near-proxy?)))
     ;; Loop 87D/87E: State-driven 'build -> 'commit -> 'follow-up -> 'fallback engine!
     ;; Strictly record 'commit-sec on first 'commit and gate BOTH edge & held transitions on
     ;; committed? + post-commit runway so 'commit is NEVER skipped!
     (define fplan (cheese-followup-plan (cheese-build-spec-id cspec) eff-er))
     (define cur-phase0 (hash-ref cst 'cheese-phase (if (hash-ref cst 'committed? #f) 'commit 'build)))
     (define in-followup0? (eq? cur-phase0 'follow-up))
     (define committed-now? (and (hash-ref cst 'committed? #f) #t))
     (define commit-sec
       (let ([cs (hash-ref cst 'commit-sec #f)]
             [cf (hash-ref cst 'commit-frame #f)])
         (cond
           [(real? cs) (exact->inexact cs)]
           [(real? cf) (/ (exact->inexact cf) 22.4)]
           [committed-now? 0.0]
           [else 99999.0])))
     (define post-commit-sec (fl- elapsed-sec commit-sec))
     (define cur-min-ch (exact->inexact (safe-finite-real (hash-ref obs 'minerals 0) 0)))
     (define fp-sync (rt-ensure-frame-perception! rt obs))
     (define ally-u-sync (hash-ref obs 'ally-units '()))
     (define enemy-u-sync (hash-ref obs 'enemy-units '()))
     (define cur-th-cnt-sync (length (frame-perception-ally-ths fp-sync)))
     (define cur-worker-cnt-sync
       (- (length (frame-perception-ally-workers fp-sync)) (fp-ally-count fp-sync 'mule)))
     (hash-set! cst 'peak-worker-cnt (max (hash-ref cst 'peak-worker-cnt 0) cur-worker-cnt-sync))
     ;; Track approximate enemy worker kills (from obs 'enemy-workers-killed or observed vanished wounded workers)
     (define prev-wounded-ew (hash-ref cst 'prev-wounded-enemy-wids '()))
     (define cur-ew-ids (make-hasheqv))
     (define next-wounded-ew '())
     (for ([e (in-list (frame-perception-enemy-workers fp-sync))]
           #:when (and (hash? e)
                       (exact-integer? (hash-ref e 'id 0))
                       (> (hash-ref e 'id 0) 0)))
       (define eid (hash-ref e 'id 0))
       (hash-set! cur-ew-ids eid #t)
       (when (fl<= (exact->inexact (unit-total-hp-and-shield e)) 22.0)
         (set! next-wounded-ew (cons eid next-wounded-ew))))
     (define newly-killed-ew
       (for/sum ([wid (in-list prev-wounded-ew)]
                 #:when (not (hash-has-key? cur-ew-ids wid)))
         1))
     (when (> newly-killed-ew 0)
       (hash-set! cst 'enemy-workers-killed-est
                  (+ (hash-ref cst 'enemy-workers-killed-est 0) newly-killed-ew)))
     (hash-set! cst 'prev-wounded-enemy-wids next-wounded-ew)
     (define owm-sync (rt-opponent-world-model rt))
     (define owm-sum-sync (and owm-sync (opponent-world-model-last-summary owm-sync)))
     (define owm-attr-sync
       (cond
         [(hash? (hash-ref obs 'bilateral-attrition #f))
          (hash-ref obs 'bilateral-attrition)]
         [(and owm-sync (>= (opponent-world-model-last-frame owm-sync) 0)) ; physics: >=0 initialized OWM frame
          (owm-bilateral-attrition owm-sync #:frame frame)]
         [else (hasheq)]))
     (define enemy-workers-killed
       (max (safe-nonneg-int (hash-ref obs 'enemy-workers-killed 0) 0) ; physics: 0 floor
            (safe-nonneg-int (hash-ref owm-attr-sync 'enemy-workers-killed 0) 0) ; physics: 0 floor
            (if owm-sum-sync (opponent-world-summary-workers-killed owm-sum-sync) 0) ; physics: 0 floor
            (hash-ref cst 'enemy-workers-killed-est 0))) ; physics: 0 floor
     (define own-workers-lost-sync
       (max (safe-nonneg-int (hash-ref obs 'own-workers-lost 0) 0) ; physics: 0 floor
            (safe-nonneg-int (hash-ref owm-attr-sync 'own-workers-lost 0) 0))) ; physics: 0 floor
     (define own-res-lost-sync
       (max (safe-nonneg-int (hash-ref obs 'own-total-resources-lost 0) 0) ; physics: 0 floor
            (safe-nonneg-int (hash-ref owm-attr-sync 'own-total-resources-lost 0) 0))) ; physics: 0 floor
     (define enemy-res-lost-sync
       (max (safe-nonneg-int (hash-ref obs 'enemy-total-resources-lost 0) 0) ; physics: 0 floor
            (safe-nonneg-int (hash-ref owm-attr-sync 'enemy-total-resources-lost 0) 0) ; physics: 0 floor
            (* 50 enemy-workers-killed))) ; physics: 50M per killed enemy worker
     (define net-wk-diff-sync (- enemy-workers-killed own-workers-lost-sync))
     (define net-res-diff-sync
       (let ([ov (hash-ref obs 'net-resources-lost-diff #f)])
         (if (real? ov)
             (exact->inexact ov)
             (exact->inexact (- enemy-res-lost-sync own-res-lost-sync)))))
     (define r60-ratio-sync
       (exact->inexact (safe-finite-real (hash-ref owm-attr-sync 'rolling-60s-trade-ratio 1.0) 1.0))) ; physics: 1.0 neutral trade ratio
     (define (combat-list-value us)
       (for/fold ([v 0.0]) ([u (in-list us)] #:when (hash? u))
         (define ut (fast-canonical-unit-sym (unit-type-sym u)))
         (if (and (combat-unit-record? u)
                  (not (memq ut '(scv probe drone overlord overseer observer))))
             (fl+ v (exact->inexact (+ (sc2-min-cost ut 50) (sc2-gas-cost ut 0))))
             v)))
     (define my-army-val (combat-list-value ally-u-sync))
     (define visible-enemy-army-val (combat-list-value enemy-u-sync))
     (define owm-believed-enemy-army-val
       (flmax (let ([ebv (hash-ref obs 'enemy-believed-army-value
                                   (hash-ref obs 'believed-enemy-army-val
                                             (hash-ref obs 'owm-believed-enemy-army-val #f)))])
                (if (real? ebv) (exact->inexact ebv) 0.0)) ; physics: 0.0 unpopulated default
              (if owm-sum-sync
                  (flmax (exact->inexact (opponent-world-summary-believed-total-army-value owm-sum-sync))
                         (fl* 75.0 (exact->inexact (opponent-world-summary-believed-total-army-supply owm-sum-sync)))) ; physics: ~75M+G per supply floor
                  0.0))) ; physics: 0.0 uninitialized OWM floor
     (define enemy-army-val (flmax visible-enemy-army-val owm-believed-enemy-army-val))
     (define enemy-combat-or-struct-lost-sync
       (max (safe-nonneg-int (hash-ref obs 'enemy-total-resources-lost 0) 0) ; physics: 0 floor
            (+ (safe-nonneg-int (hash-ref obs 'enemy-army-val-killed 0) 0) ; physics: 0 floor
               (safe-nonneg-int (hash-ref obs 'enemy-struct-val-destroyed 0) 0)) ; physics: 0 floor
            (safe-nonneg-int (hash-ref owm-attr-sync 'enemy-total-resources-lost 0) 0) ; physics: 0 floor
            (+ (safe-nonneg-int (hash-ref owm-attr-sync 'enemy-army-val-killed 0) 0) ; physics: 0 floor
               (safe-nonneg-int (hash-ref owm-attr-sync 'enemy-struct-val-destroyed 0) 0)) ; physics: 0 floor
            (if owm-sum-sync
                (+ (safe-nonneg-int (opponent-world-summary-destroyed-min owm-sum-sync) 0) ; physics: 0 floor
                   (safe-nonneg-int (opponent-world-summary-destroyed-gas owm-sum-sync) 0)) ; physics: 0 floor
                0) ; physics: 0 floor
            enemy-res-lost-sync))
     (define enemy-nat-x-sync
       (exact->inexact
        (fast-finite-real (hash-ref obs 'enemy-natural-x
                                    (hash-ref obs 'enemy-expand-x
                                              (hash-ref obs 'enemy-exp-x enemy-x-sync)))
                          enemy-x-sync)))
     (define enemy-nat-y-sync
       (exact->inexact
        (fast-finite-real (hash-ref obs 'enemy-natural-y
                                    (hash-ref obs 'enemy-expand-y
                                              (hash-ref obs 'enemy-exp-y enemy-y-sync)))
                          enemy-y-sync)))
     (define vanguard-near-enemy-base-26t?
       (for/or ([u (in-list ally-u-sync)]
                #:when (and (hash? u)
                            (real? (hash-ref u 'x #f))
                            (real? (hash-ref u 'y #f))
                            (let ([ut (fast-canonical-unit-sym (unit-type-sym u))])
                              (and (combat-unit-record? u)
                                   (not (memq ut '(scv probe drone overlord overseer observer)))))))
         (define ux (exact->inexact (hash-ref u 'x -9999.0))) ; physics: -9999 off-map sentinel
         (define uy (exact->inexact (hash-ref u 'y -9999.0))) ; physics: -9999 off-map sentinel
         (or (fl<= (fast-dist2d ux uy enemy-x-sync enemy-y-sync) 26.0) ; physics: <=26.0t enemy Main contact
             (fl<= (fast-dist2d ux uy enemy-nat-x-sync enemy-nat-y-sync) 26.0)))) ; physics: <=26.0t enemy Natural contact
     (define post-commit-contact-or-arrival?
       (or (> (- enemy-combat-or-struct-lost-sync
                 (safe-nonneg-int (hash-ref cst 'commit-enemy-val-lost 0) 0)) ; physics: 0 baseline snapshot
              0) ; physics: >0 enemy combat/structure value destroyed post-commit
           vanguard-near-enemy-base-26t?
           (fl>= post-commit-sec 68.0))) ; pro-data: >=68.0s cross-map walk + contact window
     (define enemy-confirmed-bases
       (max (safe-nonneg-int (hash-ref obs 'enemy-confirmed-bases 0) 0)
            (if owm-sum-sync (opponent-world-summary-confirmed-bases owm-sum-sync) 0)
            (length (frame-perception-enemy-ths fp-sync))))
     (define edge-sec (if (hash? fplan) (exact->inexact (hash-ref fplan 'edge-sec 220.0)) 9999.0))
     (define held-sec (if (hash? fplan) (exact->inexact (hash-ref fplan 'held-sec 270.0)) 9999.0))
     (define grad-sec (if (hash? fplan) (exact->inexact (hash-ref fplan 'graduate-sec fallback-sec)) fallback-sec))
     (define prism-wave-bank?
       (and (eq? (cheese-build-spec-id cspec) 'pvz-32p-8gate-chargelot-prism)
            (cheese-obs-has-unit-or-bldg? obs 'warp-prism)
            (fl< elapsed-sec 330.0)
            (fl< cur-min-ch 850.0)))
     (define cheese-edge-detected?
       (and (hash? fplan)
            committed-now?
            (fl>= elapsed-sec edge-sec)
            (fl>= post-commit-sec 30.0) ; pro-data: >=30.0s post-commit execution window
            post-commit-contact-or-arrival?
            (not prism-wave-bank?)
            (or (and (>= enemy-workers-killed 5) (>= net-wk-diff-sync 3)) ; pro-data: >=5 enemy worker kills with >=+3 net lead
                (>= net-wk-diff-sync 4) ; pro-data: >=+4 net worker kill lead
                (fl> net-res-diff-sync 250.0) ; pro-data: >+250 net resource damage dealt
                (and (fl> my-army-val 0.0) ; physics: >0 alive combat army
                     (fl> my-army-val (fl* 1.35 (flmax 150.0 enemy-army-val)))) ; pro-data: >1.35x believed army value advantage
                (and (fl>= my-army-val (fl* 1.15 enemy-army-val)) ; governor-param: >=1.15x believed army parity required
                     (or (and (fl>= elapsed-sec 255.0) (<= enemy-confirmed-bases 1)) ; pro-data: >=255s opponent pinned on 1 base
                         (fl>= cur-min-ch 420.0)))))) ; pro-data: >=420M expansion bank ready while holding >=1.15x army parity
     (define cheese-held-transition?
       (and (hash? fplan)
            (not prism-wave-bank?)
            (or (and committed-now?
                     (fl>= elapsed-sec held-sec)
                     (fl>= post-commit-sec 55.0))
                ;; Late uncommitted emergency backstop (+120s past held-sec) so opening 'commit
                ;; ALWAYS has full runway to execute instead of jumping build -> follow-up!
                (fl>= elapsed-sec (fl+ held-sec 120.0)))))
     ;; Graduate smoothly to full 'fallback macro at graduate-sec / 3 bases / 48 workers (or timeout/proxy-loss)
     (define followup-graduated?
       (and in-followup0?
            (or (fl>= elapsed-sec grad-sec)
                (>= cur-th-cnt-sync 3)
                (>= cur-worker-cnt-sync 48))))
     (define legacy-timeout-fallback?
       (and (not in-followup0?)
            (fl>= elapsed-sec fallback-sec)))
     (define no-fplan-float-fallback?
       (and (not (hash? fplan))
            committed-now?
            (fl>= elapsed-sec 240.0)
            (fl>= cur-min-ch 450.0)
            (not prism-wave-bank?)))
     ;; Loop 87F (Track 2 #2): Cannon Rush deadlock early-abort -> pivot smoothly into 'fallback
     ;; macro instead of floating 570..1305M in ph=build with 0 proxy cannons until 180s!
     (define has-proxy-cannon-sync?
       (or any-cannon-near-proxy?
           (> (order-ledger-pending-count-for-type (live-bot-runtime-order-ledger rt) 'photon-cannon frame) 0)))
     (define cannon-pylon-deaths-sync (hash-ref cst 'cannon-pylon-deaths 0))
     (define has-live-proxy-probe-sync?
       (let ([ptags (let ([v (hash-ref cst 'proxy-worker-tags '())]) (if (list? v) v '()))])
         (for/or ([u (in-list ally-u-sync)])
           (and (hash? u)
                (eq? (unit-type-sym u) 'probe)
                (or (memv (hash-ref u 'id 0) ptags)
                    (and (pair? pxy) (real? (hash-ref u 'x #f)) (real? (hash-ref u 'y #f))
                         (fl<= (fast-dist2d (exact->inexact (car pxy)) (exact->inexact (cdr pxy))
                                            (exact->inexact (hash-ref u 'x -999.0))
                                            (exact->inexact (hash-ref u 'y -999.0)))
                               32.0)))))))
     (define cannon-deadlock-fallback?
       (and (eq? (cheese-build-spec-proxy-kind cspec) 'close-cannon)
            (not has-proxy-cannon-sync?)
            (or (>= cannon-pylon-deaths-sync 3) ; governor-param: >=3 dead proxy Pylons aborts cannon rush
                (and (fl>= elapsed-sec 105.0) (fl>= cur-min-ch 350.0)) ; pro-data: 1:45 stalled cannon float abort
                (and (fl>= elapsed-sec 95.0) ; pro-data: 1:35 dead-probe cannon abort
                     (>= cannon-pylon-deaths-sync 2) ; governor-param: >=2 dead Pylons
                     (not has-live-proxy-probe-sync?)))))
     ;; Unified active constructing/in-transit proxy builder detection + continuous physical
     ;; Opening Viability (`P_viable` in `[0.0, 1.0]`) replacing hardcoded timer cliffs.
     (define oledger-sync (live-bot-runtime-order-ledger rt))
     (define ctable-sync (rt-construction-table rt))
     (define cur-proxy-wtags
       (let ([v (hash-ref cst 'proxy-worker-tags '())]) (if (list? v) v '())))
     (define prev-dispatched-pbuilders
       (let ([v (hash-ref cst 'dispatched-proxy-builder-tags '())]) (if (list? v) v '())))
     (define all-dispatched-pbuilders
       (remove-duplicates
        (filter (lambda (t) (and (exact-integer? t) (> t 0))) ; physics: positive SC2 worker tags
                (append prev-dispatched-pbuilders cur-proxy-wtags))
        =))
     (when (pair? all-dispatched-pbuilders)
       (hash-set! cst 'dispatched-proxy-builder-tags all-dispatched-pbuilders))
     (define alive-wmap-sync (make-hasheqv))
     (for ([u (in-list ally-u-sync)]
           #:when (and (hash? u) (> (safe-nonneg-int (hash-ref u 'id 0) 0) 0))) ; physics: >0 alive unit tag
       (hash-set! alive-wmap-sync (safe-nonneg-int (hash-ref u 'id 0) 0) u)) ; physics: >0 alive unit tag
     (define dead-proxy-builders-sync
       (if (and (pair? all-dispatched-pbuilders) (pair? ally-u-sync))
           (count (lambda (wid) (not (hash-has-key? alive-wmap-sync wid)))
                  all-dispatched-pbuilders)
           0)) ; physics: 0 dead proxy builders when none dispatched
     (hash-set! cst 'proxy-builder-deaths dead-proxy-builders-sync)
     (define active-proxy-build-order?
       (and proxy-spec?
            (or (pair? in-transit-fwd-bldgs)
                (for/or ([(_ck crec) (in-hash ctable-sync)] #:when (vector? crec))
                  (define c-state (vector-ref crec 0)) ; governor-param: slot 0 lifecycle state
                  (define c-sym (vector-ref crec 1)) ; governor-param: slot 1 structure symbol
                  (define c-wid (vector-ref crec 3)) ; governor-param: slot 3 builder worker tag
                  (define c-tx (vector-ref crec 5)) ; governor-param: slot 5 target X
                  (define c-ty (vector-ref crec 6)) ; governor-param: slot 6 target Y
                  (and (memq c-state '(issued-build under-construction))
                       (hash-has-key? alive-wmap-sync c-wid)
                       (ally-forward-or-proxy-structure?
                        (hasheq 'type c-sym 'x c-tx 'y c-ty)
                        home-xy-sync nat-xy-sync pxy)))
                (and oledger-sync
                     (for/or ([rs (in-list (in-progress-order-ledger-reserved-sites oledger-sync))])
                       (define r-wid (reserved-build-site-builder-id rs))
                       (define rw (hash-ref alive-wmap-sync r-wid #f))
                       (and (> (reserved-build-site-expires-frame rs) frame)
                            rw
                            (cheese-worker-has-active-build-cmd? rw oledger-sync)
                            (ally-forward-or-proxy-structure?
                             (hasheq 'type (reserved-build-site-bldg-sym rs)
                                     'x (reserved-build-site-x rs)
                                     'y (reserved-build-site-y rs))
                             home-xy-sync nat-xy-sync pxy))))
                (for/or ([u (in-list ally-u-sync)] #:when (hash? u))
                  (and (memq (fast-canonical-unit-sym (unit-type-sym u)) '(scv probe drone))
                       (cheese-worker-active-build-at-proxy?
                        u oledger-sync home-xy-sync nat-xy-sync pxy all-dispatched-pbuilders))))))
     ;; Enemy home-cheese / cannon-rush / severe home worker collapse abort -> full defensive macro!
     (define enemy-home-cheese-abort?
       (or (and (fl< elapsed-sec 300.0) ; physics: early-game home cheese window (< 5:00)
                (or (> (fp-enemy-count fp-sync 'photon-cannon) 0) ; physics: >=1 enemy cannon
                    (> (fp-enemy-count fp-sync 'bunker) 0) ; physics: >=1 enemy bunker
                    (> (fp-enemy-count fp-sync 'spine-crawler) 0) ; physics: >=1 enemy spine
                    (>= (fp-enemy-count fp-sync 'pylon) 2)) ; physics: >=2 enemy pylons
                (let* ([eg (frame-perception-enemy-all-grid fp-sync)]
                       [bx (hash-ref obs 'base-x #f)] [by (hash-ref obs 'base-y #f)]
                       [nx (hash-ref obs 'natural-x #f)] [ny (hash-ref obs 'natural-y #f)]
                       [home-pts
                        (append (for/list ([th (in-list (frame-perception-ally-ths fp-sync))]
                                           #:when (and (hash? th) (real? (hash-ref th 'x #f)) (real? (hash-ref th 'y #f))))
                                  (cons (exact->inexact (hash-ref th 'x 0.0)) (exact->inexact (hash-ref th 'y 0.0)))) ; physics: 0.0 fallback coord
                                (if (and (real? bx) (real? by)) (list (cons (exact->inexact bx) (exact->inexact by))) '())
                                (if (and (real? nx) (real? ny)) (list (cons (exact->inexact nx) (exact->inexact ny))) '()))]
                       [seen-sd? #f]
                       [near-pylons (mutable-set)])
                  (for ([pt (in-list home-pts)] #:break seen-sd?)
                    (fp-grid-for-each-within
                     eg (car pt) (cdr pt) 38.0 ; physics: 38.0t home main/natural cheese perimeter
                     (lambda (e _d2)
                       (when (fp-entry-bldg? e)
                         (define s (fp-entry-sym e))
                         (cond
                           [(memq s '(photon-cannon bunker spine-crawler)) (set! seen-sd? #t)]
                           [(eq? s 'pylon)
                            (define tg (fp-entry-tag e))
                            (set-add! near-pylons (if (and (exact-integer? tg) (> tg 0)) tg (cons (fp-entry-x e) (fp-entry-y e))))]))) ; physics: >0 positive tag
                     #:include-bldgs? #t))
                  (or seen-sd? (>= (set-count near-pylons) 2)))) ; physics: >=2 close enemy pylons
           (and (fl>= elapsed-sec 90.0) ; physics: 90s post-opening collapse threshold
                (<= cur-worker-cnt-sync 10) ; physics: severe home worker collapse (<= 10 workers)
                (fl< my-army-val 400.0) ; physics: insufficient army value (< 400M+G) to justify staying in cheese
                (or (> cur-worker-cnt-sync 0) ; physics: >0 observed workers
                    (> (hash-ref cst 'peak-worker-cnt 0) 0) ; physics: >0 prior observed workers
                    (hash-has-key? obs 'mineral-harvesters)))))
     (define prev-tel-sync (live-bot-runtime-last-telemetry rt))
     (define rush-post-sync
       (flmax (if (hash? prev-tel-sync)
                  (exact->inexact (safe-finite-real (hash-ref prev-tel-sync 'rush-posterior 0.0) 0.0)) ; physics: 0.0 default rush posterior
                  0.0) ; physics: 0.0 default rush posterior
              (flmax (if owm-sync
                         (exact->inexact (safe-finite-real (owm-inferred-proxy-rush-floor owm-sync) 0.0)) ; physics: 0.0 default floor
                         0.0) ; physics: 0.0 default floor
                     (if owm-sum-sync
                         (exact->inexact (opponent-world-summary-rush-posterior-floor owm-sum-sync))
                         0.0)))) ; physics: 0.0 default floor
     (define imm-sup-sync
       (if owm-sum-sync
           (exact->inexact (opponent-world-summary-imminent-reachable-supply owm-sum-sync))
           0.0)) ; physics: 0.0 default imminent reachable supply
     (define hit-min-s0
       (exact->inexact (hash-ref (cheese-build-spec-hit-trigger cspec) 'min-sec 120.0))) ; pro-data: 120.0s default hit timing
     (define late-cheese-rush-abort?
       (and (not committed-now?)
            (>= frame 2240) ; pro-data: >= 1:40 (2240f @ 22.4fps) early rush confirmation horizon
            (fl>= rush-post-sync 0.88) ; governor-param: >= 0.88 Bayesian enemy rush posterior
            (or (fl>= hit-min-s0 200.0) ; pro-data: >= 200.0s late-spike cheese yields to rush defense
                (and (>= cur-th-cnt-sync 2) ; physics: >= 2 TownHalls started or ready
                     (fl>= hit-min-s0 160.0))) ; pro-data: >= 160.0s expanded cheese yields to rush hold
            (fl< live-combat-sup (flmax 8.0 (fl* 0.80 imm-sup-sync))))) ; physics: < max(8.0, 0.80 * imminent_sup) defender deficit
     (define stalled-cheese-macro-abort?
       (and (not prism-wave-bank?)
            (or (and (fl>= elapsed-sec 245.0) ; pro-data: 4:05 1-base cheese stall horizon
                     (<= cur-th-cnt-sync 1) ; physics: still on <= 1 townhall
                     (>= enemy-confirmed-bases 2) ; pro-data: opponent established >= 2 bases
                     (< enemy-workers-killed 4) ; pro-data: < 4 worker kills indicates held opening
                     (fl< my-army-val (flmax 250.0 (fl* 0.85 enemy-army-val)))) ; pro-data: < 0.85x enemy army or < 250M+G floor
                (and (fl>= elapsed-sec 285.0) ; pro-data: 4:45 held follow-up army deficit horizon
                     (<= cur-th-cnt-sync 2) ; physics: <= 2 townhalls in held follow-up
                     (fl>= enemy-army-val 550.0) ; pro-data: >= 550M+G defending enemy army
                     (fl< my-army-val (fl* 0.65 enemy-army-val)))))) ; pro-data: < 0.65x army value deficit
     ;; Continuous physical Opening Viability `P_viable` in `[0.0, 1.0]`:
     (define v-proxy
       (cond
         [(not proxy-spec?) 1.0] ; physics: 1.0 full structural viability for non-proxy playbook
         [(pair? placed-fwd-bldgs)
          (if cannon-deadlock-fallback?
              0.10 ; governor-param: 0.10 stalled close-cannon viability (<0.22 abort floor)
              (let ([bscore
                     (for/fold ([acc 0.0]) ([b (in-list placed-fwd-bldgs)]) ; physics: 0.0 initial score
                       (define bp (flmin 1.0 (flmax 0.20 (exact->inexact (hash-ref b 'build-progress 1.0))))) ; physics: [0.20, 1.0] foundation progress weight
                       (define hp-f
                         (let ([p (hash-ref b 'hp-pct #f)]
                               [hp (safe-finite-real (hash-ref b 'hp 100.0) 100.0)] ; physics: 100.0 HP fallback
                               [mhp (flmax 1.0 (exact->inexact (safe-finite-real (hash-ref b 'max-hp 400.0) 400.0)))]) ; physics: >=1.0 max-HP denominator
                           (flmin 1.0 (flmax 0.20 (if (real? p) (exact->inexact p) (fl/ (exact->inexact hp) mhp)))))) ; physics: [0.20, 1.0] structure health fraction
                       (fl+ acc (fl* bp hp-f)))])
                (flmin 1.0 (fl+ 0.68 (fl* 0.32 (flmin 1.0 bscore))))))] ; governor-param: [0.68, 1.0] active placed-proxy viability
         [(hash-ref cst 'proxy-built-any? #f)
          (cond
            [(fl>= live-combat-sup 4.0) ; pro-data: >=4.0 combat supply keeps forward push viable
             (flmin 0.78 (flmax 0.28 (fl/ live-combat-sup 10.0)))] ; governor-param: [0.28, 0.78] surviving army viability
            [active-proxy-build-order? 0.58] ; governor-param: 0.58 active rebuild order viability
            [(or cannon-deadlock-fallback?
                 (>= dead-proxy-builders-sync 2) ; pro-data: >=2 killed proxy builders with wiped proxy
                 (fl>= elapsed-sec 180.0)) ; pro-data: >=180.0s wiped proxy with <4.0 supply
             0.08] ; governor-param: 0.08 wiped-proxy viability (<0.22 abort floor)
            [else
             (flmax 0.25 (fl- 0.60 (fl* 0.0018 elapsed-sec)))])] ; governor-param: smooth rebuild grace decay prior to 180s
         [else
          (cond
            [cannon-deadlock-fallback? 0.10] ; governor-param: 0.10 stalled close-cannon viability
            [active-proxy-build-order? 0.70] ; governor-param: 0.70 active BUILD_* proxy constructor floor
            [else
             (define t-disp (exact->inexact (cheese-build-spec-proxy-dispatch-sec cspec)))
             (define walk-d
               (if (pair? pxy)
                   (fast-dist2d base-x-sync base-y-sync
                                (exact->inexact (car pxy))
                                (exact->inexact (cdr pxy)))
                   84.0)) ; physics: 84.0t default cross-map proxy distance
             (define walk-sec
               (if (eq? (cheese-build-spec-proxy-kind cspec) 'nydus-main)
                   18.0 ; physics: 18.0s Nydus Worm emergence duration
                   (flmin 42.0 (flmax 28.0 (fl/ walk-d 2.8125))))) ; physics: 2.8125 tiles/s worker walk clamped to [28s, 42s]
             (define t-expect (fl+ (flmax 18.0 t-disp) walk-sec)) ; physics: dispatch sec + cross-map walk sec
             (define surv-fac
               (flexp (fl* -0.88 (exact->inexact dead-proxy-builders-sync)))) ; governor-param: 0.88 decay per killed builder (>=2 -> <=0.172)
             (define overdue (flmax 0.0 (fl- elapsed-sec (fl+ t-expect 8.0)))) ; physics: 8.0s gather/placement slack past arrival
             (define time-fac
               (flexp (fl- (flexpt (fl/ overdue 19.5) 2.0)))) ; governor-param: 19.5s Gaussian establishment sigma
             (fl* surv-fac time-fac)])]))
     (define hit-min-sec-sync
       (exact->inexact (hash-ref (cheese-build-spec-hit-trigger cspec) 'min-sec 120.0))) ; pro-data: 120.0s default hit timing
     (define v-econ
       (cond
         [(or enemy-home-cheese-abort? late-cheese-rush-abort? stalled-cheese-macro-abort? no-fplan-float-fallback?)
          0.05] ; governor-param: 0.05 collapsed home/stalled economy viability
         [(and (not prism-wave-bank?)
               (fl>= elapsed-sec (fl+ hit-min-sec-sync 35.0)) ; pro-data: +35.0s post-hit evaluation window
               (<= cur-th-cnt-sync 1) ; physics: <=1 owned base
               (>= enemy-confirmed-bases 2) ; pro-data: >=2 confirmed enemy bases
               (< enemy-workers-killed 4) ; pro-data: <4 enemy worker kills
               (fl< my-army-val (fl* 1.10 (flmax 200.0 enemy-army-val)))) ; pro-data: <1.10x army compensation
          (define post-hit-over (fl- elapsed-sec (fl+ hit-min-sec-sync 35.0))) ; pro-data: seconds past post-hit grace
          (flmax 0.25 (flexp (fl* -0.012 post-hit-over)))] ; governor-param: smooth deficit decay toward 0.25
         [else 1.0])) ; physics: 1.0 unpenalized economic viability
     (define p-viable
       (opening-viability
        #:proxy-viability v-proxy
        #:econ-viability v-econ
        #:own-total-resources-lost own-res-lost-sync
        #:enemy-total-resources-lost enemy-res-lost-sync
        #:net-resources-lost-diff net-res-diff-sync
        #:net-workers-killed-diff net-wk-diff-sync
        #:rolling-60s-trade-ratio r60-ratio-sync)) ; physics: [0.0, 1.0] bilateral-attrition opening viability
     (hash-set! cst 'opening-viability p-viable)
     (define opening-viability-collapsed?
       (fl< p-viable 0.22)) ; governor-param: <0.22 continuous opening viability abort floor
     (define pb0-sync (builds:lookup-playbook-by-id (cheese-build-spec-id cspec)))
     (define cm0-sync (and pb0-sync (bo-schema:bo-playbook-cheese-meta pb0-sync)))
     (define static-fu-id-sync (and cm0-sync (bo-schema:bo-cheese-meta-followup-build-id cm0-sync)))
     (define fu-id-sync
       (let* ([known-er? (and (memq eff-er '(Zerg Terran Protoss)) #t)]
              [def-pb (and known-er? (builds:lookup-default-playbook our-race eff-er))]
              [static-pb (and static-fu-id-sync (builds:lookup-playbook-by-id static-fu-id-sync))])
         (if (and def-pb
                  (or (not static-pb)
                      (not (eq? (bo-schema:bo-playbook-matchup static-pb)
                                (bo-schema:bo-playbook-matchup def-pb)))))
             (bo-schema:bo-playbook-id def-pb)
             static-fu-id-sync)))
     (when (and fu-id-sync
                (hash-ref cst 'followup-build-id #f)
                (not (eq? (hash-ref cst 'followup-build-id #f) fu-id-sync)))
       (hash-set! cst 'followup-build-id fu-id-sync))
     (define mst-sync (rt-macro-engine-state rt))
     (define mst-act-pb (and (m2:macro-engine-state? mst-sync) (m2:macro-engine-state-active-playbook mst-sync)))
     (define mst-br-rsn (and (m2:macro-engine-state? mst-sync) (m2:macro-engine-state-bo-branched-reason mst-sync)))
     (define mst-post (and (m2:macro-engine-state? mst-sync) (m2:macro-engine-state-last-posture mst-sync)))
     (define bo-executor-aborted-cheese?
       (and (not in-followup0?)
            (bo-schema:bo-playbook? mst-act-pb)
            (or (and (eq? (hash-ref cst 'bo-seeded-spec-id #f) (cheese-build-spec-id cspec))
                     (not (eq? (bo-schema:bo-playbook-id mst-act-pb) (cheese-build-spec-id cspec))))
                (and mst-br-rsn (memq mst-post '(defend-rush defend-worker-rush))))))
     (when (or random-reveal-mismatch-abort? bo-executor-aborted-cheese?
               followup-graduated? legacy-timeout-fallback? proxy-destroyed-fallback?
               no-fplan-float-fallback? cannon-deadlock-fallback? opening-viability-collapsed?
               enemy-home-cheese-abort? late-cheese-rush-abort? stalled-cheese-macro-abort?)
       (define ret-wht-sync
         (hash-ref! (rt-scout-state rt) 'v2-returning-worker-ht (lambda () (make-hasheqv))))
       (define recall-pwids (mutable-seteqv))
       (for ([pw (in-list cur-proxy-wtags)] #:when (and (exact-integer? pw) (> pw 0))) ; physics: >0 unit tag
         (set-add! recall-pwids pw))
       (for ([kv (in-list (hash->list ctable-sync))] #:when (and (pair? kv) (vector? (cdr kv))))
         (define crec (cdr kv))
         (when (and (memq (vector-ref crec 0) '(walking-to-reveal issued-build))
                    (or (and (> (vector-length crec) 11) (eq? (vector-ref crec 11) #t)) ; governor-param: slot 11 proxy flag
                        (ally-forward-or-proxy-structure?
                         (hasheq 'type (vector-ref crec 1) 'x (vector-ref crec 5) 'y (vector-ref crec 6))
                         home-xy-sync nat-xy-sync pxy)))
           (set-add! recall-pwids (vector-ref crec 3)) ; governor-param: slot 3 builder tag
           (hash-remove! ctable-sync (car kv))))
       (for ([wid (in-set recall-pwids)])
         (define w0 (hash-ref alive-wmap-sync wid #f))
         (define constructing-placed?
           (and w0
                (for/or ([fb (in-list placed-fwd-bldgs)])
                  (and (< (exact->inexact (hash-ref fb 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS)
                       (<= (fast-dist2d (exact->inexact (hash-ref w0 'x base-x-sync))
                                        (exact->inexact (hash-ref w0 'y base-y-sync))
                                        (exact->inexact (hash-ref fb 'x -9999.0))
                                        (exact->inexact (hash-ref fb 'y -9999.0)))
                           4.5))))) ; physics: <=4.5t actively constructing placed foundation
         (unless constructing-placed?
           (hash-set! ret-wht-sync wid -1000))) ; governor-param: -1000 immediate home recall
       (hash-set! cst 'fallback-triggered? #t)
       (hash-set! cst 'cheese-phase 'fallback)
       (when fu-id-sync (hash-set! cst 'followup-build-id fu-id-sync))
       (hash-set! cst 'proxy-worker-tags '())
       (hash-set! cst 'pulled-worker-tags '()))
     (cond
       [(hash-ref cst 'fallback-triggered? #f) #f]
       [else
        (when (and (not (hash-ref cst 'committed? #f))
                   (cheese-hit-trigger-met? cspec obs elapsed-sec live-combat-sup #:proxy-xy pxy))
          (hash-set! cst 'committed? #t)
          (hash-set! cst 'commit-frame frame)
          (hash-set! cst 'commit-sec elapsed-sec)
          (hash-set! cst 'commit-enemy-val-lost enemy-combat-or-struct-lost-sync)
          (when (not (eq? (hash-ref cst 'cheese-phase 'build) 'follow-up))
            (hash-set! cst 'cheese-phase 'commit)))
        (when (and (not (eq? (hash-ref cst 'cheese-phase 'build) 'follow-up))
                   (or cheese-edge-detected? cheese-held-transition?))
          (hash-set! cst 'cheese-phase 'follow-up)
          (hash-set! cst 'followup-frame frame)
          (when fu-id-sync (hash-set! cst 'followup-build-id fu-id-sync))
          (when cheese-edge-detected?
            (hash-set! cst 'edge-detected? #t))
          ;; Release pulled workers and proxy workers cleanly in 'follow-up so Cannon Rush & proxies
          ;; stop spending minerals on extra proxy cannons and pivot immediately into 2-base army!
          (hash-set! cst 'pulled-worker-tags '())
          (hash-set! cst 'proxy-worker-tags '()))
        ;; Release dead or idle finished proxy workers once forward structures are placed
        ;; and no active `BUILD_*` order remains on the worker, handing them back to home return.
        (when (pair? cur-proxy-wtags)
          (define pb-sync (builds:lookup-playbook-by-id (cheese-build-spec-id cspec)))
          (define req-proxy-cnt-ht (make-hasheq))
          (when pb-sync
            (for ([st (in-list (bo-schema:bo-playbook-steps pb-sync))]
                  #:when (and (eq? (bo-schema:bo-step-kind st) 'build)
                              (eq? (bo-schema:bo-directives-placement (bo-schema:bo-step-directives st)) 'proxy)))
              (define ssym (fast-canonical-structure-sym (bo-schema:bo-step-target-sym st)))
              (hash-set! req-proxy-cnt-ht ssym
                         (max (hash-ref req-proxy-cnt-ht ssym 0) ; physics: 0 initial target count
                              (bo-schema:bo-step-target-count st)))))
          (define obs-bldg-cnt-ht (make-hasheq))
          (for ([b (in-list all-ally-bldgs-sync)] #:when (hash? b))
            (define bsym0 (unit-type-sym b))
            (define bsym (if (eq? bsym0 'supply-depot-lowered) 'supply-depot (fast-canonical-structure-sym bsym0)))
            (hash-set! obs-bldg-cnt-ht bsym (add1 (hash-ref obs-bldg-cnt-ht bsym 0)))) ; physics: +1 structure count
          (define all-proxy-steps-placed?
            (and (> (hash-count req-proxy-cnt-ht) 0) ; physics: >=1 proxy build step in playbook
                 (for/and ([(bsym req-n) (in-hash req-proxy-cnt-ht)])
                   (>= (hash-ref obs-bldg-cnt-ht bsym 0) req-n)))) ; physics: 0 unbuilt default
          (define only-protoss-pylon-placed?
            (and (eq? (cheese-build-spec-race cspec) 'Protoss)
                 (pair? placed-fwd-bldgs)
                 (for/and ([b (in-list placed-fwd-bldgs)])
                   (eq? (fast-canonical-structure-sym (unit-type-sym b)) 'pylon))))
          (define fwd-structures-placed?
            (or all-proxy-steps-placed?
                (and (zero? (hash-count req-proxy-cnt-ht)) any-bldg-near-proxy?)
                (and any-bldg-near-proxy?
                     (eq? (hash-ref cst 'cheese-phase 'build) 'commit)
                     (not (eq? (cheese-build-spec-proxy-kind cspec) 'close-cannon)))
                (and any-bldg-near-proxy?
                     (not only-protoss-pylon-placed?)
                     (for/and ([b (in-list placed-fwd-bldgs)])
                       (>= (exact->inexact (hash-ref b 'build-progress 1.0)) ; physics: 1.0 completed default
                           SC2-BUILD-COMPLETE-PROGRESS)))))
          (define ctable-active-wids (mutable-seteqv))
          (for ([(_ck crec) (in-hash ctable-sync)] #:when (vector? crec))
            (when (memq (vector-ref crec 0) '(walking-to-reveal issued-build under-construction)) ; governor-param: slot 0 lifecycle state
              (set-add! ctable-active-wids (vector-ref crec 3)))) ; governor-param: slot 3 builder worker tag
          (define kept-ptags
            (filter
             (lambda (wid)
               (and (exact-integer? wid)
                    (> wid 0) ; physics: >0 positive SC2 worker tag
                    (or (zero? (hash-count alive-wmap-sync)) ; physics: 0 observed units preserves tags across sparse ticks
                        (let ([w (hash-ref alive-wmap-sync wid #f)])
                          (and w
                               (or (set-member? ctable-active-wids wid)
                                   (cheese-worker-has-active-build-cmd? w oledger-sync)
                                   (and (not all-proxy-steps-placed?)
                                        (or active-proxy-build-order?
                                            (not fwd-structures-placed?)))))))))
             (let ([v (hash-ref cst 'proxy-worker-tags '())]) (if (list? v) v '()))))
          (hash-set! cst 'proxy-worker-tags kept-ptags))
        (when (and (> (hash-count alive-wmap-sync) 0) ; physics: >0 observed allied units
                   (pair? (hash-ref cst 'pulled-worker-tags '())))
          (hash-set! cst 'pulled-worker-tags
                     (filter (lambda (wid) (hash-has-key? alive-wmap-sync wid))
                             (let ([v (hash-ref cst 'pulled-worker-tags '())]) (if (list? v) v '())))))
        cspec])]))

(define-values (rt-disruptor-tracker reset-rt-disruptor-tracker!)
  (make-resettable-rt-weak-state make-disruptor-tactical-tracker))
(define-values (rt-spell-claims reset-rt-spell-claims!)
  (make-resettable-rt-weak-state make-spell-claims))
(define-values (rt-unit-mode-tracker reset-rt-unit-mode-tracker!)
  (make-resettable-rt-weak-state make-unit-mode-tracker))
(define-values (rt-transport-tracker reset-rt-transport-tracker!)
  (make-resettable-rt-weak-state make-transport-tracker))
(define-values (rt-opponent-world-model reset-rt-opponent-world-model!)
  (make-resettable-rt-weak-state make-opponent-world-model))
(define-rt-weak-state rt-construction-table (make-hash))
(define-rt-weak-state rt-rejected-sites-ht (make-hash))
(define-rt-weak-state rt-halted-resume-ht (make-hasheqv))
(define-rt-weak-state rt-addon-swap-state (make-hash))

(define (reset-wave3-tactical-state! rt)
  (reset-rt-disruptor-tracker! rt)
  (reset-rt-spell-claims! rt)
  (reset-rt-unit-mode-tracker! rt)
  (reset-rt-transport-tracker! rt)
  (reset-rt-opponent-world-model! rt)
  (let ([ct (rt-construction-table rt)]) (when (hash? ct) (hash-clear! ct)))
  (let ([rs (rt-rejected-sites-ht rt)]) (when (hash? rs) (hash-clear! rs)))
  (let ([hr (rt-halted-resume-ht rt)]) (when (hash? hr) (hash-clear! hr)))
  (let ([as (rt-addon-swap-state rt)]) (when (hash? as) (hash-clear! as)))
  (set-box! (rt-wave3-frame-box rt) -1) ; governor-param: -1 uninitialized frame sentinel
  (set-box! (rt-macro-bundle-cache rt) #f)
  (set-box! (rt-l1b-cache rt) #f)
  (let ([s (rt-l2-scratch rt)]) (when (hash? s) (hash-clear! s)))
  (let ([s (rt-l34-scratch rt)]) (when (hash? s) (hash-clear! s)))
  (let ([s (rt-l5-scratch rt)]) (when (hash? s) (hash-clear! s)))
  (let ([s (rt-endgame-sweep-state rt)]) (when (hash? s) (hash-clear! s)))
  (let ([s (rt-prev-ally-bldgs rt)]) (when (hash? s) (hash-clear! s)))
  (let ([s (rt-upgrade-spike-state rt)]) (when (hash? s) (hash-clear! s)))
  (let ([s (rt-l2-addon-fail-state rt)]) (when (hash? s) (hash-clear! s)))
  (reset-stall-watchdog-state! (rt-stall-watchdog-state rt))
  (reset-arbiter-ledger! (rt-arbiter-ledger rt))
  (let ([pr (rt-physical-refusals-ht rt)]) (when (hash? pr) (hash-clear! pr)))
  (let ([md (rt-macro-demand-state rt)]) (when (hash? md) (hash-clear! md)))
  (let ([pe (rt-prev-unit-ehp rt)]) (when (hash? pe) (hash-clear! pe)))
  (let ([st (rt-splash-state rt)])
    (when (hash? st)
      (for ([k (in-list (hash-keys st))])
        (when (or (pair? k)
                  (memq k '(disruptor-directive-frame
                            disruptor-directive-set
                            wave3-preserved-frame
                            wave3-preserved-set
                            wm-disarmed-ht
                            mode-dwell-ht
                            wm-dwell-ht
                            lib-dwell-ht
                            vik-dwell-ht
                            thor-dwell-ht
                            bc-jump-ready-ht
                            bc-yamato-ready-ht
                            tank-dwell-ht)))
          (hash-remove! st k)))))
  (void))

;; Loop 83: Complete inter-scenario runtime state reset for Tactics Arena `--no-macro` batches.
;; Preserves `bot-name`, `configured-race`, `actual-race`, `doctrine`, and `rt-skip-build-order?`,
;; while wiping all cross-scenario mutable memory (wave-loss pullback, bistable latches, mirror-mind
;; enemy-tech cache, tactical-brain, arbiter-ledger, door-state/l65f-last-contact-frame, cortex
;; EPM/APM buckets, cooldowns, order-ledger, staging-groups, adept-shade-birth-table, etc.).
(define (reset-tactics-arena-runtime-state! rt)
  (when (live-bot-runtime? rt)
    (define cfg-race (live-bot-runtime-configured-race rt))
    (define eff-race
      (let ([ar (live-bot-runtime-actual-race rt)])
        (if (memq ar '(Zerg Terran Protoss))
            ar
            (if (eq? cfg-race 'Random) 'Zerg cfg-race))))
    (define def-post (default-posture-for-race cfg-race))
    (define old-mstate (live-bot-runtime-mastermind rt))
    (define eff-pers
      (or (and (mastermind-state? old-mstate) (mastermind-state-personality old-mstate))
          (default-personality-for-race eff-race)))
    (define old-cortex (live-bot-runtime-cortex rt))
    (define prof-sym
      (if (and (vector? old-cortex) (= (vector-length old-cortex) 4))
          (vector-ref old-cortex 0)
          'Serral))
    (define epm-cap
      (if (and (vector? old-cortex) (= (vector-length old-cortex) 4))
          (vector-ref old-cortex 3)
          320)) ; pro-data: Spec 03 Section 3.1 mean EPM cap <= 320
    (set-live-bot-runtime-posture! rt def-post)
    (set-live-bot-runtime-posture-history! rt (list def-post))
    (set-live-bot-runtime-perception! rt (make-perception-grid))
    (set-live-bot-runtime-mastermind! rt (make-mastermind-state eff-race eff-pers))
    (set-live-bot-runtime-mirror-mind! rt (make-mirror-mind-state #:our-race eff-race))
    (set-live-bot-runtime-ledger! rt #f)
    (set-live-bot-runtime-cast-limiter! rt
      (make-ability-cast-limiter #:max-per-frame 2 #:refractory-frames 16))
    (set-live-bot-runtime-cortex! rt
      (vector prof-sym SC2-DEFAULT-HOME-BASE-X SC2-DEFAULT-HOME-BASE-Y epm-cap))
    (let ([uct (live-bot-runtime-used-creep-tumors rt)])
      (when (set-mutable? uct) (set-clear! uct)))
    (set-live-bot-runtime-cooldown-tracker! rt (make-hasheq))
    (set-live-bot-runtime-bookmarks-initialized?! rt #f)
    (set-live-bot-runtime-last-telemetry! rt (hash))
    (set-live-bot-runtime-order-ledger! rt (make-order-ledger))
    (set-live-bot-runtime-tactical-brain! rt #f)
    (reset-wave3-tactical-state! rt)
    (reset-rt-creep-tracker! rt)
    (reset-rt-burrow-tracker! rt)
    (reset-rt-map-elem-tracker! rt)
    (reset-rt-macro-policy-latch! rt)
      (for ([h (in-list (list (rt-enemy-pos-cache rt)
                            (rt-role-leases rt)
                            (rt-bistable-states rt)
                            (rt-scout-state rt)
                            (rt-spotter-lings rt)
                            (rt-tumor-state rt)
                            (rt-door-state rt)
                            (rt-splash-state rt)
                            (rt-simcity-cache rt)
                            (rt-wall-state rt)
                            (rt-rush-defense-state rt)
                            (rt-wave-loss-state rt)
                            (rt-loss-recovery-state rt)
                            (rt-construction-table rt)
                            (rt-rejected-sites-ht rt)
                            (rt-halted-resume-ht rt)
                            (rt-addon-swap-state rt)))])
      (when (hash? h) (hash-clear! h)))
    (let ([vt (rt-valid-tags-cache rt)])
      (when (vector? vt)
        (vector-set! vt 0 #f)
        (when (hash? (vector-ref vt 1)) (hash-clear! (vector-ref vt 1)))
        (vector-set! vt 2 #f)
        (vector-set! vt 3 #f)
        (vector-set! vt 4 -1)))
    (let ([bc (rt-bayes-cache rt)])
      (when (vector? bc) (vector-fill! bc #f)))
    (let ([pc (rt-combat-pred-cache rt)])
      (when (vector? pc)
        (vector-fill! pc #f)
        (vector-set! pc 5 -9999)))
    (set-box! (rt-wall-aabbs-box rt) '())
    (set-box! (rt-enemy-race-box rt) 'Unknown)
    (set-box! (rt-initial-enemy-race-box rt) #f)
    (set-box! (rt-experiment-box rt) #f)
    (set-box! (rt-sit-plan-cache rt) #f)
    (set-box! (rt-frame-perception-box rt) #f)
    (reset-rt-macro-engine-state! rt)
    (reset-rt-tactics-engine-state! rt)
    (reset-rt-worker-sat-state! rt)
    (set-box! (rt-attention-controller-box rt) #f)
    (let ([cv (rt-v2-cam-init-vec rt)])
      (when (vector? cv)
        (vector-set! cv 0 #f)
        (vector-set! cv 1 -1)
        (vector-set! cv 2 'Unknown)))
    (let ([tr (rt-arena-batch-tracker rt)])
      (when (vector? tr)
        (vector-set! tr 0 -1)
        (vector-set! tr 1 (seteqv))
        (vector-set! tr 2 (seteqv))))
    (cheese-clear-transient-state! (rt-cheese-state rt))
    (let ([l2s (rt-l2-scratch rt)])
      (when (hash? l2s)
        (hash-remove! l2s 'v2-last-nexus-recall-loop)
        (hash-remove! l2s 'v2-active-recall-stun-until-by-tag)
        (hash-remove! l2s 'v2-watchtower-scouts-ht)
        (hash-remove! l2s 'v2-watchtower-move-frame-ht)
        (hash-remove! l2s 'v2-crawler-uproot-ht)))
    (reset-sc2-nexus-recharge-cooldown!))
  (void))

(define (extract-alive-ally-unit-tag-sets obs)
  (for/fold ([combat-s (seteqv)] [worker-s (seteqv)])
            ([u (in-list (hash-ref obs 'ally-units '()))]
             #:when (and (hash? u)
                         (not (eq? (hash-ref u 'snapshot? #f) #t))))
    (define uid (hash-ref u 'id #f))
    (cond
      [(not (and (exact-integer? uid) (> uid 0)))
       (values combat-s worker-s)]
      [(combat-unit-record? u)
       (values (set-add combat-s uid) worker-s)]
      [(memq (unit-type-sym u) '(probe scv drone))
       (values combat-s (set-add worker-s uid))]
      [else
       (values combat-s worker-s)])))

(define ORDER-PROT-CACHE (make-hasheqv))
(define CAN-ATK-AIR-CACHE (make-hasheq))
(define CAN-ATK-GND-CACHE (make-hasheq))
(define UNIT-FLYING-SYM-CACHE (make-hasheq))
(define UNIT-DETECTOR-SYM-CACHE (make-hasheq))
(define CANON-STRUCT-CACHE (make-hasheq))
(define CANON-UNIT-CACHE (make-hasheq))
(define UNIT-COMBAT-STATS-CACHE (make-hasheq))
(define ENEMY-SYM-FLAGS-CACHE (make-hasheq))

(define ZERG-SHALLOW-BURROW-SET
  (hasheq 'roach-burrowed #t 'infestor-burrowed #t 'lurker-burrowed #t 'lurker-mp-burrowed #t
          'zergling-burrowed #t 'baneling-burrowed #t 'drone-burrowed #t 'queen-burrowed #t
          'widow-mine-burrowed #t))

(define RUNTIME-MISSING (string->uninterned-symbol "runtime-missing"))

(define (fast-enemy-sym-flags sym)
  (or (hash-ref ENEMY-SYM-FLAGS-CACHE sym #f)
      (let ([flags (+ (if (hash-ref RUNTIME-UNTARGETABLE-SET sym #f) 1 0)
                      (if (hash-ref RUNTIME-CHANGELING-SET sym #f) 2 0)
                      (if (hash-ref RUNTIME-MOBILE-DET-SET sym #f) 4 0)
                      (if (hash-ref RUNTIME-STATIC-DET-SET sym #f) 8 0)
                      (if (hash-ref RUNTIME-PASSIVE-DECOY-SET sym #f) 16 0)
                      (if (hash-ref RUNTIME-STRUCT-SYM-SET sym #f) 32 0)
                      (if (hash-ref RUNTIME-LIGHT-BIO-SET sym #f) 64 0)
                      (if (hash-ref RUNTIME-ARMORED-SET sym #f) 128 0)
                      (if (fast-unit-is-flying-sym? sym) 256 0))])
        (hash-set! ENEMY-SYM-FLAGS-CACHE sym flags)
        flags)))

(define (fast-finite-real v default)
  (if (and (real? v) (= (- v v) 0))
      v
      default))

(define (fast-order-protection-class ab-id)
  (if (or (not (exact-integer? ab-id)) (<= ab-id 0)) ; physics: <=0 null ability ID
      'idle
      (let ([v (hash-ref ORDER-PROT-CACHE ab-id #f)])
        (or v
            (let ([c (or (sc2-order-protection-class ab-id)
                         (cond
                           [(or (hash-has-key? V2-BUILD-SYM-BY-ABILITY ab-id)
                                (= ab-id 1909) ; physics: AbilityId.BUILD_SHIELDBATTERY = 1909
                                (= ab-id 2112)) ; physics: AbilityId.BUILD_LURKERDEN = 2112
                            'build-structure]
                           [(= ab-id 2324) 'channel] ; physics: AbilityId.EFFECT_LOCKON = 2324
                           [(or (= ab-id 1764) (= ab-id 349) (= ab-id 1825)) 'cast-walk] ; physics: Auto-Turret / cast-walk ability IDs
                           [else #f]))])
              (when c
                (hash-set! ORDER-PROT-CACHE ab-id c))
              c)))))

(define (fast-can-attack-air? sym)
  (let ([v (hash-ref CAN-ATK-AIR-CACHE sym 'miss)])
    (if (eq? v 'miss)
        (let ([c (sc2-unit-can-attack-air? sym)])
          (hash-set! CAN-ATK-AIR-CACHE sym c)
          c)
        v)))

(define (fast-can-attack-ground? sym)
  (let ([v (hash-ref CAN-ATK-GND-CACHE sym 'miss)])
    (if (eq? v 'miss)
        (let ([c (sc2-unit-can-attack-ground? sym)])
          (hash-set! CAN-ATK-GND-CACHE sym c)
          c)
        v)))

(define (fast-unit-is-flying-sym? sym)
  (let ([v (hash-ref UNIT-FLYING-SYM-CACHE sym 'miss)])
    (if (eq? v 'miss)
        (let ([c (sc2-unit-is-flying-sym? sym)])
          (hash-set! UNIT-FLYING-SYM-CACHE sym c)
          c)
        v)))

(define (fast-unit-is-detector-sym? sym)
  (let ([v (hash-ref UNIT-DETECTOR-SYM-CACHE sym 'miss)])
    (if (eq? v 'miss)
        (let ([c (sc2-unit-is-detector-sym? sym)])
          (hash-set! UNIT-DETECTOR-SYM-CACHE sym c)
          c)
        v)))

(define (fast-canonical-structure-sym sym)
  (if (symbol? sym)
      (let ([v (hash-ref CANON-STRUCT-CACHE sym #f)])
        (or v
            (let ([c (sc2-canonical-structure-sym sym)])
              (hash-set! CANON-STRUCT-CACHE sym c)
              c)))
      'unknown))

(define (fast-canonical-unit-sym sym)
  (if (symbol? sym)
      (let ([v (hash-ref CANON-UNIT-CACHE sym #f)])
        (or v
            (let ([c (sc2-canonical-unit-sym sym)])
              (hash-set! CANON-UNIT-CACHE sym c)
              c)))
      'unknown))

(define (fast-unit-combat-stats sym)
  (let ([v (hash-ref UNIT-COMBAT-STATS-CACHE sym #f)])
    (or v
        (let ([c (sc2-unit-combat-stats sym)])
          (hash-set! UNIT-COMBAT-STATS-CACHE sym c)
          c))))

(define (unit-total-hp-and-shield u [default-hp SC2-DRONE-MAX-HP])
  (if (not (eq? (hash-ref u 'hull-hp RUNTIME-MISSING) RUNTIME-MISSING))
      (hash-ref u 'hp default-hp)
      (+ (hash-ref u 'hp default-hp)
         (hash-ref u 'shield 0))))

(define RUNTIME-STRUCT-SYM-SET
  (for/hasheq ([s (in-list SC2-ALL-STRUCTURE-SYMS)]) (values s #t)))
(define RUNTIME-TOWNHALL-SYM-SET
  (for/hasheq ([s (in-list SC2-TOWNHALL-STRUCTURE-SYMS)]) (values s #t)))
(define RUNTIME-UNTARGETABLE-SET
  (for/hasheq ([s (in-list SC2-UNTARGETABLE-OR-DECOY-UNIT-SYMS)]) (values s #t)))
(define RUNTIME-CHANGELING-SET
  (for/hasheq ([s (in-list SC2-CHANGELING-UNIT-SYMS)]) (values s #t)))
(define RUNTIME-MOBILE-DET-SET
  (for/hasheq ([s (in-list SC2-MOBILE-DETECTOR-SYMS)]) (values s #t)))
(define RUNTIME-STATIC-DET-SET
  (for/hasheq ([s (in-list SC2-STATIC-DETECTOR-SYMS)]) (values s #t)))
(define RUNTIME-LOCUST-SET
  (hasheq 'locust #t 'locust-mp #t 'locustmp #t 'locust-flying #t 'locust-mp-flying #t
          'locust-precursor #t 'locustmpprecursor #t))
(define RUNTIME-LOCUST-FLYING-SET
  (hasheq 'locust-flying #t 'locust-mp-flying #t))
(define RUNTIME-SWARM-HOST-SET
  (hasheq 'swarm-host #t 'swarm-host-mp #t 'swarm-host-burrowed #t 'swarm-host-burrowed-mp #t))
(define RUNTIME-PASSIVE-DECOY-SET
  (for/hasheq ([s (in-list (append SC2-PASSIVE-SCOUT-OR-DECOY-UNIT-SYMS
                                   '(locust-mp locustmp locust-mp-flying
                                     locust-precursor locustmpprecursor)))])
    (values s #t)))
(define RUNTIME-STEALTH-SET
  (for/hasheq ([s (in-list SC2-CLOAKED-OR-BURROW-STEALTH-SYMS)]) (values s #t)))
(define RUNTIME-LIGHT-BIO-SET
  (hasheq 'marine #t 'zergling #t 'zealot #t 'adept #t 'hydralisk #t
          'probe #t 'scv #t 'drone #t 'reaper #t 'hellion #t 'sentry #t
          'high-templar #t 'ghost #t))
(define RUNTIME-ARMORED-SET
  (hasheq 'marauder #t 'roach #t 'stalker #t 'immortal #t 'siege-tank #t
          'siege-tank-sieged #t 'thor #t 'ultralisk #t 'colossus #t))
(define RUNTIME-TUMOR-SET
  (hasheq 'creep-tumor #t 'creep-tumor-burrowed #t 'creep-tumor-queen #t))
(define RUNTIME-STATIC-DEF-AND-NYDUS-SET
  (hasheq 'photon-cannon #t 'shield-battery #t 'bunker #t 'missile-turret #t
          'planetary-fortress #t 'nydus-network #t 'nydus-canal #t 'nydus-worm #t
          'spine-crawler #t 'spine-crawler-uprooted #t 'spore-crawler #t
          'spore-crawler-uprooted #t 'swarm-host #t 'swarm-host-burrowed #t))
(define RUNTIME-ALLY-MAP-ELEM-RECALL-SET
  (hasheq 'warp-prism #t 'warp-prism-phasing #t 'nexus #t 'mothership #t
          'medivac #t 'overlord-transport #t 'dropperlord #t))
(define RUNTIME-WALL-BLOCK-BLDG-SET
  (hasheq 'engineering-bay #t 'pylon #t 'hatchery #t 'refinery #t 'assimilator #t 'extractor #t))

(define (fast-enemy-unit-targetable? e)
  (cond
    [(hash? e)
     (define ty (hash-ref e 'type 'unknown))
     (and (not (hash-ref RUNTIME-UNTARGETABLE-SET ty #f))
          (not (eq? (hash-ref e 'hallucination #f) #t)))]
    [(symbol? e) (not (hash-ref RUNTIME-UNTARGETABLE-SET e #f))]
    [else #t]))

(define (worker-has-engine-build-order? w)
  (and (hash? w)
       (or (eq? (hash-ref w 'has-build-order? #f) #t)
           (memq (hash-ref w 'order-kind #f) '(build expand))
           (let ([ab-id (hash-ref w 'order-ability-id 0)]) ; physics: 0 null ability ID
             (and (exact-integer? ab-id)
                  (> ab-id 0) ; physics: >0 positive ability ID
                  (eq? (fast-order-protection-class ab-id) 'build-structure)))
           (let ([ords (hash-ref w 'orders #f)])
             (and (list? ords)
                  (for/or ([o (in-list ords)] #:when (hash? o))
                    (define aid
                      (safe-nonneg-int (hash-ref o 'ability-id (hash-ref o 'ability_id 0)) 0)) ; physics: 0 null ability ID
                    (and (> aid 0) ; physics: >0 positive ability ID
                         (eq? (fast-order-protection-class aid) 'build-structure))))))
       #t))

(define CARRYING-BUFF-SYMS
  (set 271 272 273 274 275 276
       'carry-mineral-field-minerals
       'carry-high-yield-mineral-field-minerals
       'carry-harvestable-vespene-geyser-gas
       'carry-vespene-geyser-gas
       'carry-vespene-geyser-gas-protoss
       'carry-vespene-geyser-gas-zerg
       'carry-rich-vespene-geyser-gas
       'carry-protoss-vespene-geyser-gas
       'carry-zerg-vespene-geyser-gas))

(define CARRYING-GAS-BUFF-SYMS
  (set 273 274 275 276
       'carry-harvestable-vespene-geyser-gas
       'carry-vespene-geyser-gas
       'carry-vespene-geyser-gas-protoss
       'carry-vespene-geyser-gas-zerg
       'carry-rich-vespene-geyser-gas
       'carry-protoss-vespene-geyser-gas
       'carry-zerg-vespene-geyser-gas))

;; Checks all SC2 HARVEST_RETURN ability IDs (167 MULE, 296 SCV, 299 Probe, 1184 Drone, 3667 generic);
;; note 295/298/1183/3666 are HARVEST_GATHER so empty-handed miners walking to patches stay non-carrying.
(define HARVEST-RETURN-ABILITY-IDS '(167 296 299 1184 3667))
(define HARVEST-RETURN-ABILITY-SYMS
  '(harvest-return harvest-return-drone harvest-return-scv harvest-return-probe))
(define GAS-TARGET-TYPE-SYMS
  '(vespene-geyser rich-vespene-geyser space-platform-geyser protoss-vespene-geyser
    purifiers-vespene-geyser shakuras-vespene-geyser extractor assimilator refinery))

(define (worker-list-has-set-member? xs st)
  (and (list? xs)
       (for/or ([x (in-list xs)])
         (set-member? st x))))

(define (worker-carrying-minerals-or-gas? w)
  (and (hash? w)
       (or (eq? (hash-ref w 'carrying-minerals? #f) #t)
           (eq? (hash-ref w 'carrying-resource? #f) #t)
           (eq? (hash-ref w 'carrying? #f) #t)
           (eq? (hash-ref w 'carrying-cargo? #f) #t)
           (eq? (hash-ref w 'has-cargo? #f) #t)
           (let ([ab-id (hash-ref w 'order-ability-id 0)])
             (and (exact-integer? ab-id)
                  (memv ab-id HARVEST-RETURN-ABILITY-IDS)
                  #t))
           (let ([ab-sym (hash-ref w 'order-ability-sym #f)])
             (and ab-sym (memq ab-sym HARVEST-RETURN-ABILITY-SYMS) #t))
           (let ([ab-sym2 (hash-ref w 'order-ability #f)])
             (and ab-sym2 (memq ab-sym2 HARVEST-RETURN-ABILITY-SYMS) #t))
           (worker-list-has-set-member? (hash-ref w 'buffs #f) CARRYING-BUFF-SYMS)
           (worker-list-has-set-member? (hash-ref w 'buff-ids #f) CARRYING-BUFF-SYMS)
           (let ([ords (hash-ref w 'orders #f)])
             (and (pair? ords)
                  (hash? (car ords))
                  (let* ([o0 (car ords)]
                         [oid (or (hash-ref o0 'ability_id #f)
                                  (hash-ref o0 'ability-id 0))]
                         [osym (or (hash-ref o0 'ability-sym #f)
                                   (hash-ref o0 'ability #f))])
                    (or (and (exact-integer? oid) (memv oid HARVEST-RETURN-ABILITY-IDS))
                        (and osym (memq osym HARVEST-RETURN-ABILITY-SYMS)))))))))

(define (worker-harvesting-gas? w)
  (and (hash? w)
       (or (eq? (hash-ref w 'on-gas? #f) #t)
           (eq? (hash-ref w 'harvesting-gas? #f) #t)
           (eq? (hash-ref w 'resource-kind #f) 'gas)
           (and (memq (hash-ref w 'role #f) '(gas geyser extractor assimilator refinery gas-harvester)) #t)
           (and (memq (hash-ref w 'order-target-type #f) GAS-TARGET-TYPE-SYMS) #t)
           (worker-list-has-set-member? (hash-ref w 'buffs #f) CARRYING-GAS-BUFF-SYMS)
           (worker-list-has-set-member? (hash-ref w 'buff-ids #f) CARRYING-GAS-BUFF-SYMS))))

(define (select-far-mineral-patch-non-carrying-worker workers base-x base-y [mineral-patches '()])
  (cond
    [(or (not (list? workers)) (null? workers)) #f]
    [(null? (cdr workers)) (car workers)]
    [else
     (define fbx (if (flonum? base-x) base-x (exact->inexact base-x)))
     (define fby (if (flonum? base-y) base-y (exact->inexact base-y)))
     (define non-carrying
       (for/list ([w (in-list workers)]
                  #:when (and (hash? w) (not (worker-carrying-minerals-or-gas? w))))
         w))
     (define pool0 (if (pair? non-carrying) non-carrying workers))
     (define non-gas
       (for/list ([w (in-list pool0)]
                  #:when (and (hash? w) (not (worker-harvesting-gas? w))))
         w))
     (define cands (if (pair? non-gas) non-gas pool0))
     (define near-patches
       (if (or (not (list? mineral-patches)) (null? mineral-patches))
           '()
           (for/list ([mp (in-list mineral-patches)]
                      #:when (and (hash? mp)
                                  (real? (hash-ref mp 'x #f))
                                  (real? (hash-ref mp 'y #f)))
                      #:when (let* ([mx0 (hash-ref mp 'x 0.0)]
                                    [my0 (hash-ref mp 'y 0.0)]
                                    [mx (if (flonum? mx0) mx0 (exact->inexact mx0))]
                                    [my (if (flonum? my0) my0 (exact->inexact my0))]
                                    [dx (fl- mx fbx)]
                                    [dy (fl- my fby)]
                                    [d2 (fl+ (fl* dx dx) (fl* dy dy))])
                               (fl<= d2 156.25)))
             (define mx0 (hash-ref mp 'x 0.0))
             (define my0 (hash-ref mp 'y 0.0))
             (define mx (if (flonum? mx0) mx0 (exact->inexact mx0)))
             (define my (if (flonum? my0) my0 (exact->inexact my0)))
             (define dx (fl- mx fbx))
             (define dy (fl- my fby))
             (define d (flsqrt (fl+ (fl* dx dx) (fl* dy dy))))
             (define pid (or (hash-ref mp 'id #f) (hash-ref mp 'tag 0)))
             (vector mx my d (if (exact-integer? pid) pid 0)))))
     (define far-patches
       (cond
         [(null? near-patches) '()]
         [else
          (define ge71
            (for/list ([p (in-list near-patches)]
                       #:when (fl>= (vector-ref p 2) 7.1))
              p))
          (if (pair? ge71)
              ge71
              (let* ([sorted (sort near-patches fl> #:key (lambda (p) (vector-ref p 2)))]
                     [half-k (max 1 (quotient (add1 (length sorted)) 2))])
                (take sorted half-k)))]))
     (define-values (best-w _best-score)
       (for/fold ([bw #f] [bsc -inf.0]) ([w (in-list cands)] #:when (hash? w))
         (define wx0 (hash-ref w 'x fbx))
         (define wy0 (hash-ref w 'y fby))
         (define wx (if (flonum? wx0) wx0 (exact->inexact wx0)))
         (define wy (if (flonum? wy0) wy0 (exact->inexact wy0)))
         (define bdx (fl- wx fbx))
         (define bdy (fl- wy fby))
         (define db (flsqrt (fl+ (fl* bdx bdx) (fl* bdy bdy))))
         (define within-135? (fl<= db 13.5))
         (define sc
           (if (null? far-patches)
               (if within-135? (fl+ 1000.0 db) (fl- db))
               (let* ([otgt (or (hash-ref w 'order-target-id #f)
                                (hash-ref w 'order-target-tag 0))]
                      [otgt-int (if (exact-integer? otgt) otgt 0)])
                 (define-values (min-fd on-far-tgt?)
                   (for/fold ([md +inf.0] [tgt? #f]) ([fp (in-list far-patches)])
                     (define fdx (fl- wx (vector-ref fp 0)))
                     (define fdy (fl- wy (vector-ref fp 1)))
                     (define fd (flsqrt (fl+ (fl* fdx fdx) (fl* fdy fdy))))
                     (define pid (vector-ref fp 3))
                     (values (flmin md fd)
                             (or tgt? (and (> pid 0) (= otgt-int pid))))))
                 (fl+ (fl+ (if (fl<= min-fd 2.2) 1000.0 0.0)
                           (if on-far-tgt? 200.0 0.0))
                      (fl+ (if within-135? (fl+ 50.0 db) -50.0)
                           (fl- (fl* 20.0 min-fd)))))))
         (if (or (not bw) (fl> sc bsc))
             (values w sc)
             (values bw bsc))))
     (or best-w (car cands))]))

(define (populate-valid-enemy-tags-and-pos! sanitized-obs [pos-cache #f] #:valid-tags-out [valid-out #f])
  (define raw-eu (hash-ref sanitized-obs 'enemy-units '()))
  (define raw-eb (hash-ref sanitized-obs 'enemy-buildings '()))
  (define valid-enemy-tags
    (cond
      [(hash? valid-out) (hash-clear! valid-out) valid-out]
      [else (make-hasheqv)]))
  (define pos-tbl (if (hash? pos-cache) pos-cache (make-hasheqv)))
  (define (record-enemy-list! xs)
    (when (list? xs)
      (for ([e (in-list xs)] #:when (hash? e))
        (define eid (hash-ref e 'id 0))
        (when (and (exact-integer? eid) (> eid 0))
          (define ex (hash-ref e 'x #f))
          (define ey (hash-ref e 'y #f))
          (when (and (real? ex) (real? ey))
            (define fx (if (flonum? ex) ex (exact->inexact ex)))
            (define fy (if (flonum? ey) ey (exact->inexact ey)))
            (define prev (hash-ref pos-tbl eid #f))
            (unless (and (pair? prev) (fl= (car prev) fx) (fl= (cdr prev) fy))
              (hash-set! pos-tbl eid (cons fx fy))))
          (unless (or (eq? (hash-ref e 'snapshot? #f) #t)
                      (not (eqv? (hash-ref e 'display-type 1) 1))
                      (let ([ehp (hash-ref e 'hp 1)])
                        (not (and (real? ehp) (> ehp 0)))))
            (hash-set! valid-enemy-tags eid #t))))))
  (record-enemy-list! raw-eu)
  (record-enemy-list! raw-eb)
  ;; L59-P3 (`nc-09`/`nc-10`): Include live attackable neutral units (destructible rocks &
  ;; collapsible rock towers: `hp > 0`, `max-hp > 0`, non-mineral/geyser/watchtower) in
  ;; `valid-enemy-tags` so `sanitize-stale-target-actions` never rewrites `(attack-unit uid rock-tag)`
  ;; into fallback `attack-pos` (which never shoots neutral rocks in SC2)!
  (let ([raw-nu (hash-ref sanitized-obs 'neutral-units '())])
    (when (list? raw-nu)
      (for ([n (in-list raw-nu)] #:when (hash? n))
        (define mc (hash-ref n 'mineral-contents 0))
        (when (or (not (real? mc)) (<= mc 0))
          (define vc (hash-ref n 'vespene-contents 0))
          (when (or (not (real? vc)) (<= vc 0))
            (define nhp (hash-ref n 'hp 0))
            (when (and (real? nhp) (> nhp 0))
              (define nid (hash-ref n 'id (hash-ref n 'tag 0)))
              (define nmhp (hash-ref n 'max-hp 0))
              (define utid (hash-ref n 'unit-type-id 0))
              (define nsym (unit-type-sym n))
              (when (and (exact-integer? nid) (> nid 0)
                         (real? nmhp) (> nmhp 0)
                         (not (memv utid '(149 472 473 474)))
                         (not (and (symbol? nsym)
                                   (regexp-match? #rx"(?i:unbuildable|plate|brick)" (symbol->string nsym)))))
                (define nx (hash-ref n 'x #f))
                (define ny (hash-ref n 'y #f))
                (when (and (real? nx) (real? ny))
                  (hash-set! pos-tbl nid (cons (if (flonum? nx) nx (exact->inexact nx))
                                               (if (flonum? ny) ny (exact->inexact ny)))))
                (hash-set! valid-enemy-tags nid #t))))))))
  (values valid-enemy-tags pos-tbl))

(define (ensure-rt-valid-enemy-tags! rt sanitized-obs)
  (define cache (rt-valid-tags-cache rt))
  (define step-cnt (live-bot-runtime-step-count rt))
  (define eu (hash-ref sanitized-obs 'enemy-units '()))
  (define eb (hash-ref sanitized-obs 'enemy-buildings '()))
  (if (or (eq? (vector-ref cache 0) sanitized-obs)
          (and (vector-ref cache 0)
               (eqv? (vector-ref cache 4) step-cnt)
               (eq? (vector-ref cache 2) eu)
               (eq? (vector-ref cache 3) eb)))
      (vector-ref cache 1)
      (let ([ht (vector-ref cache 1)])
        (populate-valid-enemy-tags-and-pos! sanitized-obs (rt-enemy-pos-cache rt) #:valid-tags-out ht)
        (vector-set! cache 0 sanitized-obs)
        (vector-set! cache 2 eu)
        (vector-set! cache 3 eb)
        (vector-set! cache 4 step-cnt)
        ht)))

(define (sanitize-stale-target-actions actions obs
                                       #:pos-cache [pos-cache #f]
                                       #:precomputed-valid-tags [given-valid #f])
  (cond
    [(and given-valid (or (not (list? actions)) (null? actions)))
     '()]
    [else
     (define sanitized-obs (if (hash? obs) obs (hash)))
     (define fallback-ex (exact->inexact (hash-ref sanitized-obs 'enemy-x 140.0)))
     (define fallback-ey (exact->inexact (hash-ref sanitized-obs 'enemy-y 140.0)))
     (define-values (valid-enemy-tags pos-tbl)
       (if given-valid
           (values given-valid (if (hash? pos-cache) pos-cache (make-hasheqv)))
           (populate-valid-enemy-tags-and-pos! sanitized-obs pos-cache)))
     (define (resolve-last-known-pos tid [def-x fallback-ex] [def-y fallback-ey])
       (define pt (hash-ref pos-tbl tid #f))
       (if (pair? pt)
           (values (car pt) (cdr pt))
           (values def-x def-y)))
     (for/list ([act (in-list (if (list? actions) actions '()))])
    (if (not (pair? act))
        act
        (case (car act)
          [(attack attack-unit)
           (let ([r1 (cdr act)])
             (if (and (pair? r1) (pair? (cdr r1)) (null? (cddr r1))
                      (exact-integer? (cadr r1)))
                 (let ([tid (cadr r1)])
                   (if (hash-ref valid-enemy-tags tid #f)
                       act
                       (let-values ([(lx ly) (resolve-last-known-pos tid)])
                         (list 'attack-pos (car r1) lx ly))))
                 act))]
          [(focus-fire)
           (let ([r1 (cdr act)])
             (if (and (pair? r1) (pair? (cdr r1)) (exact-integer? (cadr r1))
                      (list? (cddr r1)))
                 (let ([tid (cadr r1)]
                       [rest (cddr r1)])
                   (if (hash-ref valid-enemy-tags tid #f)
                       act
                       (let-values ([(lx ly)
                                     (if (and (pair? rest) (pair? (cdr rest))
                                              (real? (car rest)) (real? (cadr rest)))
                                         (resolve-last-known-pos tid
                                                                 (exact->inexact (car rest))
                                                                 (exact->inexact (cadr rest)))
                                         (resolve-last-known-pos tid))])
                         (list 'attack-pos (car r1) lx ly))))
                 act))]
          [(clear-gas-steal)
           (let ([r1 (cdr act)])
             (if (and (pair? r1) (pair? (cdr r1)) (pair? (cddr r1)) (null? (cdddr r1))
                      (exact-integer? (car r1)) (real? (cadr r1)) (real? (caddr r1)))
                 (if (hash-ref valid-enemy-tags (car r1) #f)
                     act
                     (list 'clear-gas-steal 0 (exact->inexact (cadr r1)) (exact->inexact (caddr r1))))
                 act))]
          [(pull-workers-attack)
           (let ([r1 (cdr act)])
             (if (and (pair? r1) (pair? (cdr r1)) (pair? (cddr r1)) (pair? (cdddr r1))
                      (null? (cddddr r1))
                      (exact-integer? (cadr r1)) (real? (caddr r1)) (real? (cadddr r1)))
                 (let ([tid (cadr r1)])
                   (if (or (<= tid 0) (hash-ref valid-enemy-tags tid #f))
                       act
                       (list 'pull-workers-attack (car r1) 0 (exact->inexact (caddr r1)) (exact->inexact (cadddr r1)))))
                 act))]
          [else act])))]))

(define WORKER-AND-NONCOMBAT-SYMS
  '(drone probe scv overlord overseer queen larva egg cocoon mule observer
    overlord-cocoon transport-overlord-cocoon baneling-cocoon ravager-cocoon
    brood-lord-cocoon lurker-egg lurker-mp-egg
    creep-tumor creep-tumor-burrowed creep-tumor-queen
    warp-prism warp-prism-phasing observer-siege-mode overseer-siege-mode
    medivac overlord-transport
    interceptor auto-turret point-defense-drone raven-repair-drone
    adept-phase-shift disruptor-phased))

(define PRO-CHRONO-11-STRUCTURES
  '(robotics-facility
    stargate
    forge
    twilight-council
    templar-archive
    templar-archives
    cybernetics-core
    robotics-support-bay
    robotics-bay
    fleet-beacon
    dark-shrine
    gateway
    warp-gate
    nexus))

(struct live-bot-runtime
  (bot-name
   configured-race
   actual-race
   posture
   posture-history
   perception
   mastermind
   mirror-mind
   doctrine
   ledger
   cast-limiter
   cortex
   used-creep-tumors
   cooldown-tracker
   bookmarks-initialized?
   step-count
   last-telemetry
   order-ledger
   tactical-brain)
  #:mutable
  #:transparent)

(define (default-posture-for-race race)
  (case race
    [(Zerg zerg)       'Macro12Hatch]
    [(Protoss protoss) 'ForgeFastExpand]
    [(Terran terran)   'OneRaxFE]
    [(Random random)   'RandomRollOpening]
    [else              'Macro12Hatch]))

(define (default-personality-for-race race)
  (case race
    [(Zerg zerg)       SCARLETT-CREEP-SWARM-PERSONALITY]
    [(Protoss protoss) MARV-MACRO-OPEN-PERSONALITY]
    [(Terran terran)   CLEM-TEMPO-MULTITASK-PERSONALITY]
    [else              CLEM-TEMPO-MULTITASK-PERSONALITY]))

(define normalize-race-sym normalize-race)
(define *last-rt-init-gc-bytes* 0)

(define (make-live-bot-runtime #:bot-name [bot-name 'mothman-bot]
                               #:race [race 'Zerg]
                               #:personality [personality #f]
                               #:build-order [_build-order #f]
                               #:cortex-profile [cortex-profile 'Serral]
                               #:postures [_postures '()]
                               #:squads [_squads '()]
                               #:state-machine [_sm #f]
                               #:doctrine [doctrine #f]
                               #:epm-cap [epm-cap 320] ; pro-data: Spec 03 Section 3.1 mean EPM cap <= 320
                               #:initial-posture [init-posture #f]
                               #:skip-build-order? [skip-build-order? #f]
                               #:cheese-mode? [cheese-mode? #f]
                               #:cheese-profile [cheese-profile 'auto]
                               #:cheese-seed [cheese-seed 0]
                               #:started-as-random? [started-as-random? #f])
  (if (>= (abs (- (current-memory-use) *last-rt-init-gc-bytes*)) (* 2 1024 1024)) ; governor-param: 2 MiB pre-match OnGameStart heap drain
      (begin
        (collect-garbage)
        (set! *last-rt-init-gc-bytes* (current-memory-use)))
      (collect-garbage 'minor))
  (define norm-race (normalize-race-sym race))
  (define eff-race (if (eq? norm-race 'Random) 'Zerg norm-race))
  (define pers (or personality (default-personality-for-race norm-race)))
  (define post (or init-posture (default-posture-for-race norm-race)))
  (define prof-sym
    (cond
      [(symbol? cortex-profile) cortex-profile]
      [else 'Serral]))
  (define rt
    (live-bot-runtime
     bot-name
     norm-race
     eff-race
     post
     (list post)
     (make-perception-grid)
     (make-mastermind-state eff-race pers)
     (make-mirror-mind-state #:our-race eff-race)
     doctrine
     #f
     (make-ability-cast-limiter #:max-per-frame 2 #:refractory-frames 16)
     (vector prof-sym SC2-DEFAULT-HOME-BASE-X SC2-DEFAULT-HOME-BASE-Y epm-cap)
     (mutable-set)
     (make-hasheq)
     #f
     0
     (hash)
     (make-order-ledger)
     #f))
  (when skip-build-order?
    (set-rt-skip-build-order?! rt #t))
  (define norm-cprof (coerce-cheese-profile-arg cheese-profile))
  (when (or cheese-mode? (not (eq? norm-cprof 'auto)))
    (set-rt-cheese-mode?! rt #t norm-cprof cheese-seed))
  (when (or started-as-random? (eq? norm-race 'Random))
    (set-rt-cheese-started-as-random?! rt #t))
  rt)

(struct random-stealth-harass-plan
  (active?
   rolled-race
   doctrine-name
   stealth-phase
   deny-scout-choke?
   perimeter-flight-path?
   fake-normal-front?
   priority-tech-building
   priority-harass-units
   early-push-threshold)
  #:transparent)

(define (evaluate-random-stealth-harass-plan configured-race actual-race frame-num)
  (define is-random? (member configured-race '(Random random "Random" "random")))
  (define r-sym (normalize-race-sym actual-race))
  (define fn (safe-nonneg-int frame-num 0))
  (cond
    [(not is-random?)
     (random-stealth-harass-plan #f r-sym 'standard-known-race 'none #f #f #f #f '() 28)]
    [(eq? r-sym 'Zerg)
     ;; Doctrine 1: Lambo / Serral 5-Roach + 1-Ravager Pressure (19-Drone Fake-Macro Natural)
     ;; Holds Overlord-1 off the direct center flight lane until 1:35 (loop 2128), shows standard
     ;; Hatchery-first at natural while hiding Roach Warren in back main mineral pocket.
     (random-stealth-harass-plan
      #t
      'Zerg
      'lambo-stealth-5-roach-ravager-pressure
      (if (< fn 2128) 'conceal-overlord-and-back-warren 'roach-ravager-wall-breaker)
      #t
      #t
      #t
      'roach-warren
      '(roach ravager zergling)
      14)]
    [(eq? r-sym 'Terran)
     ;; Doctrine 2: Maru / Clem Marine-First Ramp Denial -> 1-1-1 Widow Mine Drop / Cloaked Banshee
     ;; Skips Reaper (which reveals race at 1:25) in favor of 1st Marine on high-ground ramp to snipe
     ;; incoming Probe/SCV/Overlord scout before it sees the back-corner Factory + Starport.
     (random-stealth-harass-plan
      #t
      'Terran
      'maru-marine-first-scout-denial-111-harass
      (if (< fn 2464) 'ramp-marine-scout-denial 'widow-mine-banshee-harass)
      #t
      #t
      #t
      'factory
      '(marine marauder widow-mine medivac banshee)
      16)]
    [(eq? r-sym 'Protoss)
     ;; Doctrine 3: MaxPax / herO Fake-Normal Ramp Core -> Perimeter Stargate Oracle + Double-Adept Shade
     ;; Shows normal 14-Pylon + 16-Gateway + 20-Nexus + 20-CyberCore at main ramp, hides 2nd Pylon + Stargate
     ;; in back-corner of main, routes Oracle along map-edge dead-air + shades 2 Adepts into natural.
     (random-stealth-harass-plan
      #t
      'Protoss
      'maxpax-fake-normal-core-perimeter-oracle-adept
      (if (< fn 2464) 'fake-normal-ramp-hide-stargate 'perimeter-oracle-double-adept-pincer)
      #t
      #t
      #t
      'stargate
      '(adept stalker oracle)
      14)]
    [else
     (random-stealth-harass-plan #f r-sym 'standard-known-race 'none #f #f #f #f '() 28)]))


;; =============================================================================
;; Total Numeric, Coordinate, and Observation Sanitizers
;; (Shared helpers imported from `sc2-common.rkt`.)
;; =============================================================================

(define safe-coord safe-tile-coord)

(define NON-COMBAT-AND-SCOUT-ENEMY-SYMS
  '(overlord overseer observer overlord-transport overseer-siege-mode observer-siege-mode
    warp-prism-phasing
    changeling changeling-zealot changeling-marine changeling-marine-shield
    changeling-zergling changeling-zergling-wings
    larva egg cocoon overlord-cocoon transport-overlord-cocoon baneling-cocoon ravager-cocoon
    brood-lord-cocoon lurker-egg lurker-mp-egg mule
    interceptor auto-turret point-defense-drone raven-repair-drone
    adept-phase-shift disruptor-phased kd8-charge parasitic-bomb-dummy
    oracle-stasis-trap stasis-ward force-field broodling-escort))

(define NON-COMBAT-AND-SCOUT-ENEMY-HT
  (for/hasheq ([s (in-list NON-COMBAT-AND-SCOUT-ENEMY-SYMS)])
    (values s #t)))

(define COMBAT-UNIT-EXCLUDED-SYM-CACHE
  (let ([ht (make-hasheq)])
    (for ([s (in-list WORKER-AND-NONCOMBAT-SYMS)]) (hash-set! ht s #t))
    (for ([s (in-list NON-COMBAT-AND-SCOUT-ENEMY-SYMS)]) (hash-set! ht s #t))
    ht))

(define (combat-unit-excluded-sym? t)
  (let ([v (hash-ref COMBAT-UNIT-EXCLUDED-SYM-CACHE t 'miss)])
    (if (eq? v 'miss)
        (let ([c (sc2-non-combat-or-summon-sym? t)])
          (hash-set! COMBAT-UNIT-EXCLUDED-SYM-CACHE t c)
          c)
        v)))

(define (enemy-combat-unit-excluded-sym? t)
  (and (not (or (eq? t 'queen) (eq? t 'queen-burrowed)))
       (combat-unit-excluded-sym? t)))

(define (enemy-queen-near-home? e bx by nx ny)
  (define ex (and (hash? e) (hash-ref e 'x #f)))
  (define ey (and (hash? e) (hash-ref e 'y #f)))
  (and (real? ex) (real? ey)
       (or (<= (fast-dist2d ex ey bx by) 44.0) ; physics: 44t home+natural defense perimeter
           (<= (fast-dist2d ex ey nx ny) 44.0))))
 ; physics: 44t home+natural defense perimeter

(define SCOUT-OR-DUMMY-ENEMY-SYM-CACHE
  (let ([ht (make-hasheq)])
    (for ([s (in-list NON-COMBAT-AND-SCOUT-ENEMY-SYMS)]) (hash-set! ht s #t))
    ht))

(define (fast-scout-or-noncombat-enemy-sym? t)
  (let ([v (hash-ref SCOUT-OR-DUMMY-ENEMY-SYM-CACHE t 'miss)])
    (if (eq? v 'miss)
        (let ([c (sc2-non-combat-or-summon-sym? t)])
          (hash-set! SCOUT-OR-DUMMY-ENEMY-SYM-CACHE t c)
          c)
        v)))

(define (fast-dist2d x1 y1 x2 y2)
  (if (and (real? x1) (= (- x1 x1) 0) (real? y1) (= (- y1 y1) 0)
           (real? x2) (= (- x2 x2) 0) (real? y2) (= (- y2 y2) 0))
      (let ([dx (- (exact->inexact x2) (exact->inexact x1))]
            [dy (- (exact->inexact y2) (exact->inexact y1))])
        (sqrt (+ (* dx dx) (* dy dy))))
      (dist2d x1 y1 x2 y2)))

(define (combat-unit-record? u [enemy? #f])
  (and (hash? u)
       (let ([t (unit-type-sym u)])
         (and (not (if enemy? (enemy-combat-unit-excluded-sym? t) (combat-unit-excluded-sym? t)))
              (not (eq? (hash-ref u 'is-hallucination #f) #t))
              (not (eq? (hash-ref u 'hallucination #f) #t))
              (not (eq? (hash-ref u 'hallucination? #f) #t))))))

;; Private sentinel distinguishing an absent optional hash key from an explicit #f value.
(define SANITIZE-MISSING (string->uninterned-symbol "sanitize-missing"))

(define (sanitized-nonneg-int? v)
  (and (exact-integer? v) (>= v 0)))

(define (sanitized-tile-coord? v)
  (if (exact-integer? v)
      (and (>= v 0) (<= v 256))
      (and (flonum? v)
           (fl>= v 0.0)
           (fl<= v 256.0)
           (fl= v (fl* (flround (fl* v 2.0)) 0.5)))))

(define (sanitize-opt-nonneg-0 v) (safe-nonneg-int v 0))
(define (sanitize-opt-nonneg-12 v) (safe-nonneg-int v 12))
(define (sanitize-opt-nonneg-16 v) (safe-nonneg-int v 16))
(define (sanitize-opt-exact-10 v) (safe-exact-int v 10))
(define (sanitize-opt-unit-interval-1 v) (max 0.0 (min 1.0 (safe-finite-real v 1.0))))
(define (sanitize-opt-nonneg-real-1 v) (max 0.0 (safe-finite-real v 1.0)))
(define (sanitize-opt-nonneg-real-3 v) (max 0.0 (safe-finite-real v 3.0)))

(define ALLY-BLDG-FLAGS-CACHE (make-hasheq))
(define (fast-ally-bldg-flags bt)
  (define cached (hash-ref ALLY-BLDG-FLAGS-CACHE bt -1))
  (if (>= cached 0)
      cached
      (let ([f (bitwise-ior
                (if (fast-unit-is-detector-sym? bt) 1 0)
                (if (eq? bt 'armory) 2 0)
                (if (memq bt '(hatchery lair hive nexus command-center orbital-command planetary-fortress
                               command-center-flying orbital-command-flying)) 4 0)
                (if (hash-ref RUNTIME-TUMOR-SET bt #f) 8 0)
                (if (hash-ref RUNTIME-WALL-BLOCK-BLDG-SET bt #f) 16 0)
                (if (eq? bt 'supply-depot-lowered) 32 0)
                (if (or (hash-ref RUNTIME-STATIC-DEF-AND-NYDUS-SET bt #f)
                        (hash-ref RUNTIME-STATIC-DEF-AND-NYDUS-SET (fast-canonical-structure-sym bt) #f))
                    64
                    0)
                (if (hash-ref RUNTIME-ALLY-MAP-ELEM-RECALL-SET bt #f) 128 0))])
        (hash-set! ALLY-BLDG-FLAGS-CACHE bt f)
        f)))

(define BAYES-EB-FLAGS-CACHE (make-hasheq))
(define (fast-bayes-eb-flags bt)
  (define cached (hash-ref BAYES-EB-FLAGS-CACHE bt -1))
  (if (>= cached 0)
      cached
      (let ([f (bitwise-ior
                (if (memq bt '(supply-depot supply-depot-lowered barracks gateway cybernetics-core forge pylon)) 1 0)
                (if (memq bt '(gateway warp-gate barracks factory starport spawning-pool roach-warren)) 2 0)
                (if (hash-ref RUNTIME-TOWNHALL-SYM-SET bt #f) 4 0)
                (if (memq bt '(gateway warp-gate barracks factory starport spawning-pool photon-cannon bunker pylon hatchery)) 8 0)
                (if (eq? bt 'supply-depot-lowered) 16 0)
                (if (memq bt '(photon-cannon shield-battery bunker missile-turret spine-crawler spore-crawler)) 32 0)
                (if (memq bt '(assimilator assimilator-rich refinery refinery-rich extractor extractor-rich)) 64 0))])
        (hash-set! BAYES-EB-FLAGS-CACHE bt f)
        f)))

(define BAYES-EU-FLAGS-HT
  (let ([ht (make-hasheq)])
    (for ([s (in-list '(oracle phoenix mutalisk banshee medivac warp-prism liberator void-ray))])
      (hash-set! ht s 1))
    (for ([s (in-list '(drone probe scv larva egg mule))])
      (hash-set! ht s (bitwise-ior (hash-ref ht s 0) 2)))
    ht))

(define *sanitize-list-ring* (make-vector 4 #f)) ; governor-param: 4-slot zero-ephemeron LRU ring
(define *sanitize-list-ring-idx* 0)

(define (sanitize-record-list raw fn def-x def-y)
  (cond
    [(not (list? raw)) '()]
    [(null? raw) '()]
    [(for/or ([e (in-vector *sanitize-list-ring*)])
       (and e
            (eq? (vector-ref e 0) raw)
            (eq? (vector-ref e 1) fn)
            (equal? (vector-ref e 2) def-x)
            (equal? (vector-ref e 3) def-y)
            (vector-ref e 4)))
     => values]
    [else
     (define all-imm? #t)
     (define res
       (let loop ([rem raw] [acc-rev '()] [idx 0] [same? #t])
         (cond
           [(null? rem)
            (if same? raw (reverse acc-rev))]
           [else
            (define item (car rem))
            (unless (and (hash? item) (immutable? item))
              (set! all-imm? #f))
            (define nitem (fn item def-x def-y))
            (cond
              [(and same? (eq? nitem item))
               (loop (cdr rem) '() (add1 idx) #t)]
              [same?
               (define prefix-rev
                 (let copy ([p raw] [n idx] [acc '()])
                   (if (zero? n) acc (copy (cdr p) (sub1 n) (cons (car p) acc)))))
               (loop (cdr rem) (cons nitem prefix-rev) (add1 idx) #f)]
              [else
               (loop (cdr rem) (cons nitem acc-rev) (add1 idx) #f)])])))
     (when all-imm?
       (vector-set! *sanitize-list-ring* *sanitize-list-ring-idx* (vector raw fn def-x def-y res))
       (set! *sanitize-list-ring-idx* (modulo (add1 *sanitize-list-ring-idx*) 4)))
     res]))

(define (apply-hash-chgs h chgs)
  (let loop ([rem chgs] [acc h])
    (if (null? rem)
        acc
        (loop (cddr rem) (hash-set acc (car rem) (cadr rem))))))

(define (apply-sanitized-chgs base-h chgs)
  (cond
    [(null? chgs) base-h]
    [(null? (cddr chgs)) (hash-set base-h (car chgs) (cadr chgs))]
    [(null? (cddddr chgs)) (hash-set* base-h (car chgs) (cadr chgs) (caddr chgs) (cadddr chgs))]
    [else (apply-hash-chgs base-h chgs)]))

(define-inline (sanitize-record-core rec default-x default-y bldg?)
  (define base-h (if (immutable? rec) rec (for/hash ([(k v) (in-hash rec)]) (values k v))))
  (define chgs '())
  (define id-v (hash-ref base-h 'id SANITIZE-MISSING))
  (cond
    [(eq? id-v SANITIZE-MISSING) (set! chgs (cons 'id (cons 101 chgs)))]
    [(not (and (exact-integer? id-v) (>= id-v 0)))
     (define nv (safe-nonneg-int id-v 101))
     (unless (eq? nv id-v) (set! chgs (cons 'id (cons nv chgs))))])
  (define tp-v (hash-ref base-h 'type SANITIZE-MISSING))
  (cond
    [(eq? tp-v SANITIZE-MISSING) (set! chgs (cons 'type (cons 'unknown chgs)))]
    [(not (symbol? tp-v))
     (define nv (if (string? tp-v) (string->symbol (string-downcase tp-v)) 'unknown))
     (unless (eq? nv tp-v) (set! chgs (cons 'type (cons nv chgs))))])
  (define xv (hash-ref base-h 'x SANITIZE-MISSING))
  (cond
    [(eq? xv SANITIZE-MISSING)
     (set! chgs (cons 'x (cons (safe-coord default-x default-x) chgs)))]
    [(and (flonum? xv) (fl>= xv 0.0) (fl<= xv 256.0))
     (define r (fl* (flround (fl* xv 2.0)) 0.5))
     (unless (fl= xv r) (set! chgs (cons 'x (cons r chgs))))]
    [(and (exact-integer? xv) (>= xv 0) (<= xv 256)) (void)]
    [else
     (define nv (safe-coord xv default-x))
     (unless (equal? nv xv) (set! chgs (cons 'x (cons nv chgs))))])
  (define yv (hash-ref base-h 'y SANITIZE-MISSING))
  (cond
    [(eq? yv SANITIZE-MISSING)
     (set! chgs (cons 'y (cons (safe-coord default-y default-y) chgs)))]
    [(and (flonum? yv) (fl>= yv 0.0) (fl<= yv 256.0))
     (define r (fl* (flround (fl* yv 2.0)) 0.5))
     (unless (fl= yv r) (set! chgs (cons 'y (cons r chgs))))]
    [(and (exact-integer? yv) (>= yv 0) (<= yv 256)) (void)]
    [else
     (define nv (safe-coord yv default-y))
     (unless (equal? nv yv) (set! chgs (cons 'y (cons nv chgs))))])
  (define raw-hp (hash-ref base-h 'hp SANITIZE-MISSING))
  (define raw-mhp (hash-ref base-h 'max-hp SANITIZE-MISSING))
  (define hp-val
    (cond
      [(eq? raw-hp SANITIZE-MISSING)
       (define def-hp
         (if bldg?
             (if (and (exact-integer? raw-mhp) (>= raw-mhp 1)) raw-mhp 500)
             45))
       (set! chgs (cons 'hp (cons def-hp chgs)))
       def-hp]
      [(and (exact-integer? raw-hp) (>= raw-hp 1)) raw-hp]
      [else
       (define nv (max 1 (safe-nonneg-int raw-hp (if bldg? 500 45))))
       (unless (eq? nv raw-hp) (set! chgs (cons 'hp (cons nv chgs))))
       nv]))
  (define max-hp-val
    (cond
      [(eq? raw-mhp SANITIZE-MISSING)
       (if bldg?
           (let ([m (max 500 hp-val)])
             (set! chgs (cons 'max-hp (cons m chgs)))
             m)
           500)]
      [(and (exact-integer? raw-mhp) (>= raw-mhp 1)) raw-mhp]
      [else
       (define m (max 1 (safe-nonneg-int raw-mhp hp-val)))
       (unless (equal? m raw-mhp) (set! chgs (cons 'max-hp (cons m chgs))))
       m]))
  (define raw-hpp (hash-ref base-h 'hp-pct SANITIZE-MISSING))
  (cond
    [(eq? raw-hpp SANITIZE-MISSING)
     (when bldg?
       (define pct (flmax 0.0 (flmin 1.0 (fl/ (->fl hp-val) (->fl max-hp-val)))))
       (set! chgs (cons 'hp-pct (cons pct chgs))))]
    [(or (and (flonum? raw-hpp) (fl>= raw-hpp 0.0) (fl<= raw-hpp 1.0))
         (and (real? raw-hpp) (inexact? raw-hpp) (>= raw-hpp 0.0) (<= raw-hpp 1.0)))
     (void)]
    [else
     (define nv (sanitize-opt-unit-interval-1 raw-hpp))
     (unless (equal? nv raw-hpp) (set! chgs (cons 'hp-pct (cons nv chgs))))])
  (when bldg?
    (define bp (hash-ref base-h 'build-progress SANITIZE-MISSING))
    (cond
      [(eq? bp SANITIZE-MISSING)
       (define uc (hash-ref base-h 'under-construction #f))
       (set! chgs (cons 'build-progress (cons (if uc 0.5 1.0) chgs)))]
      [(or (and (flonum? bp) (fl>= bp 0.0) (fl<= bp 1.0))
           (and (real? bp) (inexact? bp) (>= bp 0.0) (<= bp 1.0)))
       (void)]
      [else
       (define nv (flmax 0.0 (flmin 1.0 (safe-finite-real bp 1.0))))
       (unless (equal? nv bp) (set! chgs (cons 'build-progress (cons nv chgs))))])
    (define ih (hash-ref base-h 'ideal-harvesters SANITIZE-MISSING))
    (unless (or (eq? ih SANITIZE-MISSING) (and (exact-integer? ih) (>= ih 0)))
      (define nv (sanitize-opt-nonneg-16 ih))
      (unless (equal? nv ih) (set! chgs (cons 'ideal-harvesters (cons nv chgs)))))
    (define ah (hash-ref base-h 'assigned-harvesters SANITIZE-MISSING))
    (unless (or (eq? ah SANITIZE-MISSING) (and (exact-integer? ah) (>= ah 0)))
      (define nv (sanitize-opt-nonneg-16 ah))
      (unless (equal? nv ah) (set! chgs (cons 'assigned-harvesters (cons nv chgs))))))
  (define sh (hash-ref base-h 'shield SANITIZE-MISSING))
  (unless (or (eq? sh SANITIZE-MISSING) (and (exact-integer? sh) (>= sh 0)))
    (define nv (sanitize-opt-nonneg-0 sh))
    (unless (equal? nv sh) (set! chgs (cons 'shield (cons nv chgs)))))
  (define en (hash-ref base-h 'energy SANITIZE-MISSING))
  (unless (or (eq? en SANITIZE-MISSING) (and (exact-integer? en) (>= en 0)))
    (define nv
      (if (and (real? en) (not (nan? en)) (not (infinite? en)))
          (max 0 (inexact->exact (floor en))) ; physics: floor energy so 74.6e never falsely unlocks 75e spells
          (sanitize-opt-nonneg-0 en)))
    (unless (equal? nv en) (set! chgs (cons 'energy (cons nv chgs)))))
  (define zv (hash-ref base-h 'z SANITIZE-MISSING))
  (unless (or (eq? zv SANITIZE-MISSING) (exact-integer? zv))
    (define nv (sanitize-opt-exact-10 zv))
    (unless (equal? nv zv) (set! chgs (cons 'z (cons nv chgs)))))
  (define au (hash-ref base-h 'atk-upg SANITIZE-MISSING))
  (define aul (hash-ref base-h 'attack-upgrade-level SANITIZE-MISSING))
  (cond
    [(and (eq? au SANITIZE-MISSING) (not (eq? aul SANITIZE-MISSING)))
     (define nv (sanitize-opt-nonneg-0 aul))
     (set! chgs (cons 'atk-upg (cons nv chgs)))
     (unless (equal? nv aul) (set! chgs (cons 'attack-upgrade-level (cons nv chgs))))]
    [(not (eq? au SANITIZE-MISSING))
     (define nv (sanitize-opt-nonneg-0 au))
     (unless (equal? nv au) (set! chgs (cons 'atk-upg (cons nv chgs))))
     (when (eq? aul SANITIZE-MISSING)
       (set! chgs (cons 'attack-upgrade-level (cons nv chgs))))])
  (define aru (hash-ref base-h 'arm-upg SANITIZE-MISSING))
  (define arul (hash-ref base-h 'armor-upgrade-level SANITIZE-MISSING))
  (cond
    [(and (eq? aru SANITIZE-MISSING) (not (eq? arul SANITIZE-MISSING)))
     (define nv (sanitize-opt-nonneg-0 arul))
     (set! chgs (cons 'arm-upg (cons nv chgs)))
     (unless (equal? nv arul) (set! chgs (cons 'armor-upgrade-level (cons nv chgs))))]
    [(not (eq? aru SANITIZE-MISSING))
     (define nv (sanitize-opt-nonneg-0 aru))
     (unless (equal? nv aru) (set! chgs (cons 'arm-upg (cons nv chgs))))
     (when (eq? arul SANITIZE-MISSING)
       (set! chgs (cons 'armor-upgrade-level (cons nv chgs))))])
  (define su (hash-ref base-h 'shd-upg SANITIZE-MISSING))
  (define sul (hash-ref base-h 'shield-upgrade-level SANITIZE-MISSING))
  (cond
    [(and (eq? su SANITIZE-MISSING) (not (eq? sul SANITIZE-MISSING)))
     (define nv (sanitize-opt-nonneg-0 sul))
     (set! chgs (cons 'shd-upg (cons nv chgs)))
     (unless (equal? nv sul) (set! chgs (cons 'shield-upgrade-level (cons nv chgs))))]
    [(not (eq? su SANITIZE-MISSING))
     (define nv (sanitize-opt-nonneg-0 su))
     (unless (equal? nv su) (set! chgs (cons 'shd-upg (cons nv chgs))))
     (when (eq? sul SANITIZE-MISSING)
       (set! chgs (cons 'shield-upgrade-level (cons nv chgs))))])
  (define dpsv (hash-ref base-h 'dps SANITIZE-MISSING))
  (unless (or (eq? dpsv SANITIZE-MISSING) (and (exact-integer? dpsv) (>= dpsv 0)))
    (define nv (sanitize-opt-nonneg-12 dpsv))
    (unless (equal? nv dpsv) (set! chgs (cons 'dps (cons nv chgs)))))
  (define spv (hash-ref base-h 'speed SANITIZE-MISSING))
  (unless (or (eq? spv SANITIZE-MISSING)
              (and (flonum? spv) (fl>= spv 0.0) (fl< spv +inf.0))
              (and (real? spv) (inexact? spv) (>= spv 0.0) (< spv +inf.0)))
    (define nv (sanitize-opt-nonneg-real-3 spv))
    (unless (equal? nv spv) (set! chgs (cons 'speed (cons nv chgs)))))
  (define drr (hash-ref base-h 'damage-rate-ratio SANITIZE-MISSING))
  (unless (or (eq? drr SANITIZE-MISSING)
              (and (flonum? drr) (fl>= drr 0.0) (fl< drr +inf.0))
              (and (real? drr) (inexact? drr) (>= drr 0.0) (< drr +inf.0)))
    (define nv (sanitize-opt-nonneg-real-1 drr))
    (unless (equal? nv drr) (set! chgs (cons 'damage-rate-ratio (cons nv chgs)))))
  (define dtm (hash-ref base-h 'damage-taken-multiplier SANITIZE-MISSING))
  (unless (or (eq? dtm SANITIZE-MISSING)
              (and (flonum? dtm) (fl>= dtm 0.0) (fl< dtm +inf.0))
              (and (real? dtm) (inexact? dtm) (>= dtm 0.0) (< dtm +inf.0)))
    (define nv (sanitize-opt-nonneg-real-1 dtm))
    (unless (equal? nv dtm) (set! chgs (cons 'damage-taken-multiplier (cons nv chgs)))))
  (apply-sanitized-chgs base-h chgs))

(define (sanitize-unit-record u [default-x 32.5] [default-y 32.5])
  (if (hash? u)
      (sanitize-record-core u default-x default-y #f)
      (hash 'id 101 'type 'zergling 'x default-x 'y default-y 'hp 35)))

(define (sanitize-bldg-record b [default-x 32.5] [default-y 32.5])
  (if (hash? b)
      (sanitize-record-core b default-x default-y #t)
      (hash 'id 201 'type 'hatchery 'x default-x 'y default-y 'hp 1500 'max-hp 1500 'hp-pct 1.0 'build-progress 1.0)))

(define (sanitize-effect-record eff)
  (cond
    [(hash? eff)
     (define raw-t (hash-ref eff 'type 'none))
     (define t (if (symbol? raw-t) raw-t 'none))
     (define alliance
       (safe-nonneg-int (hash-ref eff 'alliance (if (hash-ref eff 'friendly? #f) 1 0)) 0)) ; physics: 1 = Self alliance
     (define friendly?
       (or (and (hash-ref eff 'friendly? #f) #t)
           (= alliance 1))) ; physics: 1 = Self alliance
     (define base-eff
       (hash 'type t
             'x (safe-coord (hash-ref eff 'x 0.0) 0.0)
             'y (safe-coord (hash-ref eff 'y 0.0) 0.0)
             'alliance alliance
             'friendly? friendly?
             'owner (safe-nonneg-int (hash-ref eff 'owner 0) 0) ; physics: 0 default owner id
             'effect-id (safe-nonneg-int (hash-ref eff 'effect-id (hash-ref eff 'effect_id 0)) 0))) ; physics: 0 default effect id
     (define raw-r (hash-ref eff 'radius #f))
     (if (and (real? raw-r) (> raw-r 0.0) (not (nan? raw-r)) (< raw-r +inf.0)) ; physics: >0 finite SC2 effect radius
         (hash-set base-eff 'radius (exact->inexact raw-r))
         base-eff)]
    [(and (list? eff) (= (length eff) 3))
     (hash 'type (if (symbol? (first eff)) (first eff) 'none)
           'x (safe-coord (second eff) 0.0)
           'y (safe-coord (third eff) 0.0)
           'alliance 0 ; physics: 0 unknown alliance
           'friendly? #f
           'owner 0 ; physics: 0 unknown owner
           'effect-id 0)] ; physics: 0 unknown effect id
    [else
     (hash 'type 'none 'x 0.0 'y 0.0 'alliance 0 'friendly? #f 'owner 0 'effect-id 0)])) ; physics: empty effect fallback

(define (sanitize-obs-hash obs)
  (cond
    [(not (hash? obs)) (sanitize-obs-hash (hash))]
    [(and (immutable? obs) (eq? (hash-ref obs '__sanitized? #f) #t)) obs]
    [else
     (define base-h (if (immutable? obs) obs (for/hash ([(k v) (in-hash obs)]) (values k v))))
     (define frame (safe-nonneg-int (hash-ref base-h 'frame 0) 0))
     (define minerals (safe-nonneg-int (hash-ref base-h 'minerals 200) 0))
     (define gas (safe-nonneg-int (hash-ref base-h 'gas 0) 0))
     (define supply-used (safe-nonneg-int (hash-ref base-h 'supply-used 12) 12))
     (define supply-cap (min 200 (safe-nonneg-int (hash-ref base-h 'supply-cap 15) 15)))
     (define supply-left
       (max 0 (safe-exact-int (hash-ref base-h 'supply-left (- supply-cap supply-used))
                              (max 0 (- supply-cap supply-used)))))
     (define pending-supply (safe-nonneg-int (hash-ref base-h 'pending-supply 0) 0))
     (define pending-workers (safe-nonneg-int (hash-ref base-h 'pending-workers 0) 0))
     (define depleting-bases
       (safe-nonneg-int (hash-ref base-h 'depleting-bases
                                  (if (or (eq? (hash-ref base-h 'mined-out #f) #t)
                                          (eq? (hash-ref base-h 'mined-out? #f) #t))
                                      1
                                      0))
                        0))
     (define busy-facilities (safe-nonneg-int (hash-ref base-h 'busy-facilities 0) 0))
     (define busy-townhalls (safe-nonneg-int (hash-ref base-h 'busy-townhalls 0) 0))
     (define enemy-workers-killed (safe-nonneg-int (hash-ref base-h 'enemy-workers-killed 0) 0))
     (define mineral-patch-id (safe-nonneg-int (hash-ref base-h 'mineral-patch-id 504) 504))
     (define base-x (safe-coord (hash-ref base-h 'base-x 32.5) 32.5))
     (define base-y (safe-coord (hash-ref base-h 'base-y 32.5) 32.5))
     (define enemy-x (safe-coord (hash-ref base-h 'enemy-x 160.5) 160.5))
     (define enemy-y (safe-coord (hash-ref base-h 'enemy-y 160.5) 160.5))
     (define dir-computed? #f)
     (define cached-ux 0.0)
     (define cached-uy 0.0)
     (define (ensure-dir!)
       (unless dir-computed?
         (let* ([dx (exact->inexact (- enemy-x base-x))]
                [dy (exact->inexact (- enemy-y base-y))]
                [d  (max 1.0 (sqrt (+ (* dx dx) (* dy dy))))])
           (set! cached-ux (/ dx d))
           (set! cached-uy (/ dy d))
           (set! dir-computed? #t))))
     (define raw-nat-x (hash-ref base-h 'natural-x SANITIZE-MISSING))
     (define raw-nat-y (hash-ref base-h 'natural-y SANITIZE-MISSING))
     (define prelim-nat-x
       (if (sanitized-tile-coord? raw-nat-x)
           raw-nat-x
           (let ()
             (ensure-dir!)
             (define def-nx (safe-coord (+ base-x (* 18.0 cached-ux)) 45.0))
             (safe-coord (if (eq? raw-nat-x SANITIZE-MISSING) def-nx raw-nat-x) def-nx))))
     (define prelim-nat-y
       (if (sanitized-tile-coord? raw-nat-y)
           raw-nat-y
           (let ()
             (ensure-dir!)
             (define def-ny (safe-coord (+ base-y (* 18.0 cached-uy)) 45.0))
             (safe-coord (if (eq? raw-nat-y SANITIZE-MISSING) def-ny raw-nat-y) def-ny))))
     (define-values (nat-x nat-y)
       (placement:sanitize-home-natural-anchor
        base-x base-y prelim-nat-x prelim-nat-y enemy-x enemy-y
        (safe-coord (hash-ref base-h 'map-width 200.0) 200.0) ; physics: 200.0t default map width
        (safe-coord (hash-ref base-h 'map-height 200.0) 200.0) ; physics: 200.0t default map height
        (hash-ref base-h 'our-ground-bfs #f)))
     (define raw-au (hash-ref base-h 'ally-units '()))
     (define raw-ab (hash-ref base-h 'ally-buildings '()))
     (define raw-eu (hash-ref base-h 'enemy-units '()))
     (define raw-eb (hash-ref base-h 'enemy-buildings '()))
     (define raw-eff (hash-ref base-h 'effects '()))
     (define ally-units
       (sanitize-record-list raw-au sanitize-unit-record base-x base-y))
     (define ally-buildings
       (sanitize-record-list raw-ab sanitize-bldg-record base-x base-y))
     (define third-x-raw (hash-ref base-h 'third-x #f))
     (define third-y-raw (hash-ref base-h 'third-y #f))
     (define has-explicit-third?
       (and (finite-real? third-x-raw)
            (finite-real? third-y-raw)))
     (define owned-third-th
       (and (not has-explicit-third?)
            (let ([fbx (exact->inexact base-x)]
                  [fby (exact->inexact base-y)]
                  [fnx (exact->inexact nat-x)]
                  [fny (exact->inexact nat-y)])
              (for/first ([b (in-list ally-buildings)]
                          #:when (and (hash? b)
                                      (memq (fast-canonical-structure-sym (hash-ref b 'type 'none))
                                            '(hatchery lair hive nexus command-center orbital-command planetary-fortress))
                                      (let* ([bx (exact->inexact (hash-ref b 'x base-x))]
                                             [by (exact->inexact (hash-ref b 'y base-y))]
                                             [dx1 (fl- bx fbx)]
                                             [dy1 (fl- by fby)]
                                             [dx2 (fl- bx fnx)]
                                             [dy2 (fl- by fny)])
                                        (and (fl> (fl+ (fl* dx1 dx1) (fl* dy1 dy1)) 49.0)
                                             (fl> (fl+ (fl* dx2 dx2) (fl* dy2 dy2)) 49.0)))))
                b))))
     (define third-x
       (if has-explicit-third?
           (safe-coord third-x-raw 60.5)
           (if owned-third-th
               (safe-coord (hash-ref owned-third-th 'x 60.5) 60.5)
               (begin
                 (ensure-dir!)
                 (safe-coord (+ base-x (* 24.25 cached-ux) (* -14.0 cached-uy)) 60.5)))))
     (define third-y
       (if has-explicit-third?
           (safe-coord third-y-raw 40.5)
           (if owned-third-th
               (safe-coord (hash-ref owned-third-th 'y 40.5) 40.5)
               (begin
                 (ensure-dir!)
                 (safe-coord (+ base-y (* 24.25 cached-uy) (* 14.0 cached-ux)) 40.5)))))
     (define raw-eexp-x
       (let ([v (hash-ref base-h 'enemy-expand-x SANITIZE-MISSING)])
         (if (eq? v SANITIZE-MISSING)
             (let ([v2 (hash-ref base-h 'enemy-exp-x SANITIZE-MISSING)])
               (if (eq? v2 SANITIZE-MISSING) (hash-ref base-h 'enemy-natural-x SANITIZE-MISSING) v2))
             v)))
     (define enemy-exp-x
       (if (sanitized-tile-coord? raw-eexp-x)
           raw-eexp-x
           (let ()
             (ensure-dir!)
             (define def-eex (safe-coord (- enemy-x (* 18.0 cached-ux)) 148.0))
             (safe-coord (if (eq? raw-eexp-x SANITIZE-MISSING) def-eex raw-eexp-x) def-eex))))
     (define raw-eexp-y
       (let ([v (hash-ref base-h 'enemy-expand-y SANITIZE-MISSING)])
         (if (eq? v SANITIZE-MISSING)
             (let ([v2 (hash-ref base-h 'enemy-exp-y SANITIZE-MISSING)])
               (if (eq? v2 SANITIZE-MISSING) (hash-ref base-h 'enemy-natural-y SANITIZE-MISSING) v2))
             v)))
     (define enemy-exp-y
       (if (sanitized-tile-coord? raw-eexp-y)
           raw-eexp-y
           (let ()
             (ensure-dir!)
             (define def-eey (safe-coord (- enemy-y (* 18.0 cached-uy)) 148.0))
             (safe-coord (if (eq? raw-eexp-y SANITIZE-MISSING) def-eey raw-eexp-y) def-eey))))
     (define enemy-units
       (sanitize-record-list raw-eu sanitize-unit-record nat-x nat-y))
     (define enemy-buildings
       (sanitize-record-list raw-eb sanitize-bldg-record enemy-x enemy-y))
     (define effects
       (if (and (list? raw-eff) (pair? raw-eff))
           (for/list ([e (in-list raw-eff)]) (sanitize-effect-record e))
           '()))
     (define vis-secs
       (let ([vs (hash-ref base-h 'visible-sectors '(0 1 2 3))])
         (cond
           [(not (list? vs)) '(0 1 2 3)]
           [(for/and ([v (in-list vs)]) (and (exact-integer? v) (>= v 0) (< v 64))) vs]
           [else
            (for/list ([raw (in-list vs)]
                       #:when (let ([idx (if (exact-integer? raw) raw (safe-exact-int raw -1))])
                                (and (>= idx 0) (< idx 64))))
              (if (exact-integer? raw) raw (safe-exact-int raw -1)))])))
     (define res-upgs
       (let ([ru (hash-ref base-h 'researched-upgrades '())])
         (cond
           [(or (not (list? ru)) (null? ru)) '()]
           [(for/and ([u (in-list ru)]) (symbol? u)) ru]
           [else (for/list ([u (in-list ru)] #:when (symbol? u)) u)])))
     (define pend-upgs
       (let ([pu (hash-ref base-h 'pending-upgrades '())])
         (cond
           [(or (not (list? pu)) (null? pu)) '()]
           [(for/and ([u (in-list pu)]) (symbol? u)) pu]
           [else (for/list ([u (in-list pu)] #:when (symbol? u)) u)])))
     (define nuke-points
       (let* ([raw-pts (hash-ref base-h 'nuke-points '())]
              [pts-from-list
               (if (list? raw-pts)
                   (for/list ([p (in-list raw-pts)]
                              #:when (and (pair? p) (real? (car p)) (real? (cdr p))))
                     (cons (safe-coord (car p) nat-x) (safe-coord (cdr p) nat-y)))
                   '())]
              [pts-from-effects
               (for/fold ([acc '()]) ([ef (in-list (if (list? raw-eff) raw-eff '()))] #:when (hash? ef))
                 (define eid (hash-ref ef 'effect-id (hash-ref ef 'id 0)))
                 (define esym (hash-ref ef 'type (hash-ref ef 'effect #f)))
                 (if (or (eqv? eid 7) (eq? esym 'nuke-persistent) (eq? esym 'nuke))
                     (let ([ex (hash-ref ef 'x #f)]
                           [ey (hash-ref ef 'y #f)]
                           [pos-list (hash-ref ef 'positions '())])
                       (cond
                         [(and (real? ex) (real? ey))
                          (cons (cons (safe-coord ex nat-x) (safe-coord ey nat-y)) acc)]
                         [(pair? pos-list)
                          (for/fold ([a2 acc]) ([pp (in-list pos-list)])
                            (cond
                              [(and (pair? pp) (real? (car pp)) (real? (cdr pp)))
                               (cons (cons (safe-coord (car pp) nat-x) (safe-coord (cdr pp) nat-y)) a2)]
                              [(and (hash? pp) (real? (hash-ref pp 'x #f)) (real? (hash-ref pp 'y #f)))
                               (cons (cons (safe-coord (hash-ref pp 'x) nat-x) (safe-coord (hash-ref pp 'y) nat-y)) a2)]
                              [else a2]))]
                         [else acc]))
                     acc))]
              [na-raw (hash-ref base-h 'nuke-alert #f)]
              [pts-from-alert
               (if (and (pair? na-raw) (real? (car na-raw)) (real? (cdr na-raw)))
                   (list (cons (safe-coord (car na-raw) nat-x) (safe-coord (cdr na-raw) nat-y)))
                   '())]
              [combined (append pts-from-list pts-from-effects pts-from-alert)])
         (reverse
          (for/fold ([uniq '()]) ([pt (in-list combined)])
            (if (for/or ([u (in-list uniq)])
                  (and (< (abs (- (car pt) (car u))) 0.5)
                       (< (abs (- (cdr pt) (cdr u))) 0.5)))
                uniq
                (cons pt uniq))))))
     (define nuke-alert
       (let ([na (hash-ref base-h 'nuke-alert #f)])
         (cond
           [(pair? nuke-points) (car nuke-points)]
           [(not na) #f]
           [(pair? na) (cons (safe-coord (car na) nat-x) (safe-coord (cdr na) nat-y))]
           [else (cons nat-x nat-y)])))
     (define out-h
       (if (eq? (hash-ref base-h '__sanitized? #f) #t)
           base-h
           (hash-set base-h '__sanitized? #t)))
     (define-syntax-rule (push-obs-eq k v)
       (unless (eq? (hash-ref base-h k SANITIZE-MISSING) v)
         (set! out-h (hash-set out-h k v))))
     (define-syntax-rule (push-obs-eqv k v)
       (unless (equal? (hash-ref base-h k SANITIZE-MISSING) v)
         (set! out-h (hash-set out-h k v))))
     (define-syntax-rule (push-opt-key k pred? sanitizer)
       (let ([ov (hash-ref base-h k SANITIZE-MISSING)])
         (unless (or (eq? ov SANITIZE-MISSING) (pred? ov))
           (let ([nv (sanitizer ov)])
             (unless (equal? nv ov)
               (set! out-h (hash-set out-h k nv)))))))
     (push-obs-eq 'frame frame)
     (push-obs-eq 'minerals minerals)
     (push-obs-eq 'gas gas)
     (push-obs-eq 'supply-used supply-used)
     (push-obs-eq 'supply-cap supply-cap)
     (push-obs-eq 'supply-left supply-left)
     (push-obs-eq 'pending-supply pending-supply)
     (push-obs-eq 'pending-workers pending-workers)
     (push-obs-eq 'depleting-bases depleting-bases)
     (push-obs-eq 'busy-facilities busy-facilities)
     (push-obs-eq 'busy-townhalls busy-townhalls)
     (push-obs-eq 'enemy-workers-killed enemy-workers-killed)
     (push-obs-eq 'mineral-patch-id mineral-patch-id)
     (push-obs-eqv 'base-x base-x)
     (push-obs-eqv 'base-y base-y)
     (push-obs-eqv 'natural-x nat-x)
     (push-obs-eqv 'natural-y nat-y)
     (push-obs-eqv 'third-x third-x)
     (push-obs-eqv 'third-y third-y)
     (push-obs-eqv 'enemy-x enemy-x)
     (push-obs-eqv 'enemy-y enemy-y)
     (push-obs-eqv 'enemy-expand-x enemy-exp-x)
     (push-obs-eqv 'enemy-exp-x enemy-exp-x)
     (push-obs-eqv 'enemy-expand-y enemy-exp-y)
     (push-obs-eqv 'enemy-exp-y enemy-exp-y)
     (push-obs-eq 'ally-units ally-units)
     (push-obs-eq 'ally-buildings ally-buildings)
     (push-obs-eq 'enemy-units enemy-units)
     (push-obs-eq 'enemy-buildings enemy-buildings)
     (push-obs-eq 'effects effects)
     (push-obs-eq 'visible-sectors vis-secs)
     (push-obs-eq 'researched-upgrades res-upgs)
     (push-obs-eq 'pending-upgrades pend-upgs)
     (push-obs-eqv 'nuke-alert nuke-alert)
     (push-obs-eqv 'nuke-alert-active?
                   (and (or nuke-alert
                            (eq? (hash-ref base-h 'nuke-alert-active? #f) #t)
                            (let ([als (hash-ref base-h 'alerts '())])
                              (and (list? als) (or (memv 1 als) (memq 'nuclear-launch-detected als))))) ; sc2-constant: Alert.NuclearLaunchDetected = 1
                        #t))
     (push-obs-eqv 'nuke-points nuke-points)
     (push-opt-key 'gas-workers sanitized-nonneg-int? sanitize-opt-nonneg-0)
     (push-opt-key 'our-terrain-z exact-integer? sanitize-opt-exact-10)
     (push-opt-key 'enemy-terrain-z exact-integer? sanitize-opt-exact-10)
     (push-opt-key 'mineral-harvesters sanitized-nonneg-int? sanitize-opt-nonneg-0)
     (push-opt-key 'ideal-mineral-harvesters sanitized-nonneg-int? sanitize-opt-nonneg-0)
     (push-opt-key 'gas-harvesters sanitized-nonneg-int? sanitize-opt-nonneg-0)
     (push-opt-key 'ideal-gas-harvesters sanitized-nonneg-int? sanitize-opt-nonneg-0)
     (push-opt-key 'army-supply sanitized-nonneg-int? sanitize-opt-nonneg-0)
     out-h]))

(define (detect-actual-race-from-obs obs fallback-race)
  (define obs-race (hash-ref obs 'actual-race (hash-ref obs 'race #f)))
  (cond
    [(and obs-race (not (memq obs-race '(Random random "Random" "random"))))
     (normalize-race-sym obs-race)]
    [else
     (define all-types
       (append (map (lambda (u) (fast-canonical-unit-sym (unit-type-sym u)))
                    (hash-ref obs 'ally-units '()))
               (map (lambda (b) (fast-canonical-structure-sym (unit-type-sym b)))
                    (hash-ref obs 'ally-buildings '()))))
     (cond
       [(ormap (lambda (t) (memq t '(drone overlord overseer hatchery lair hive spawning-pool zergling roach queen))) all-types)
        'Zerg]
       [(ormap (lambda (t) (memq t '(probe nexus pylon gateway warp-gate forge cybernetics-core zealot stalker adept sentry))) all-types)
        'Protoss]
       [(ormap (lambda (t) (memq t '(scv command-center orbital-command planetary-fortress supply-depot barracks factory starport marine marauder siege-tank))) all-types)
        'Terran]
       [else fallback-race])]))

;; =============================================================================
;; Layer 1: Spatial Perception & Frame-0 Random Race Resolution
;; =============================================================================

(define (step-layer1-perception! rt raw-obs
                                 #:sanitized? [sanitized? #f]
                                 #:skip-legacy-grid? [skip-legacy-grid? #f])
  (define obs (if sanitized? raw-obs (sanitize-obs-hash raw-obs)))
  (define frame (hash-ref obs 'frame 0))
  (define resolved-race (detect-actual-race-from-obs obs (live-bot-runtime-actual-race rt)))
  (set-live-bot-runtime-actual-race! rt resolved-race)
  (set-mastermind-state-race! (live-bot-runtime-mastermind rt) resolved-race)
  (set-mirror-mind-state-our-race! (live-bot-runtime-mirror-mind rt) resolved-race)
  (when (and (eq? (live-bot-runtime-configured-race rt) 'Random)
             (not (eq? resolved-race 'Random))
             (not (live-bot-runtime-doctrine rt)))
    (define cur-pers (mastermind-state-personality (live-bot-runtime-mastermind rt)))
    (define target-pers (default-personality-for-race resolved-race))
    (when (and (bot-personality? cur-pers)
               (bot-personality? target-pers)
               (memq (bot-personality-name cur-pers)
                     '(SCARLETT-CREEP-SWARM-PERSONALITY
                       MARV-MACRO-OPEN-PERSONALITY
                       CLEM-TEMPO-MULTITASK-PERSONALITY))
               (not (eq? (bot-personality-name cur-pers)
                         (bot-personality-name target-pers))))
      (set-mastermind-state-personality! (live-bot-runtime-mastermind rt) target-pers)))
  (define (finite-nonneg-coord? v)
    (if (flonum? v)
        (and (fl>= v 0.0) (fl= (fl- v v) 0.0))
        (and (real? v) (>= v 0) (= (- v v) 0))))
  (define ally-units
    (let ([raw (hash-ref obs 'ally-units '())])
      (let loop ([rem raw])
        (cond
          [(null? rem) raw]
          [(let ([u (car rem)])
             (and (hash? u)
                  (not (and (finite-nonneg-coord? (hash-ref u 'x #f))
                            (finite-nonneg-coord? (hash-ref u 'y #f))))))
           (map (lambda (u)
                  (if (hash? u)
                      (let ([ux (hash-ref u 'x #f)]
                            [uy (hash-ref u 'y #f)])
                        (if (and (finite-nonneg-coord? ux) (finite-nonneg-coord? uy))
                            u
                            (let ([nx (safe-nonneg-int ux 32)]
                                  [ny (safe-nonneg-int uy 32)])
                              (if (and (eqv? ux nx) (eqv? uy ny))
                                  u
                                  (hash-set (hash-set u 'x nx) 'y ny)))))
                      u))
                raw)]
          [else (loop (cdr rem))]))))
  (define enemy-units
    (let ([raw (hash-ref obs 'enemy-units '())])
      (let loop ([rem raw])
        (cond
          [(null? rem) raw]
          [(let ([u (car rem)])
             (and (hash? u)
                  (not (and (finite-nonneg-coord? (hash-ref u 'x #f))
                            (finite-nonneg-coord? (hash-ref u 'y #f))))))
           (map (lambda (u)
                  (if (hash? u)
                      (let ([ux (hash-ref u 'x #f)]
                            [uy (hash-ref u 'y #f)])
                        (if (and (finite-nonneg-coord? ux) (finite-nonneg-coord? uy))
                            u
                            (let ([nx (safe-nonneg-int ux 160)]
                                  [ny (safe-nonneg-int uy 160)])
                              (if (and (eqv? ux nx) (eqv? uy ny))
                                  u
                                  (hash-set (hash-set u 'x nx) 'y ny)))))
                      u))
                raw)]
          [else (loop (cdr rem))]))))
  (define visible-sectors (hash-ref obs 'visible-sectors '(0 1 2 3)))
  ;; Loop 64 P0 #0 (`#1738`): Hoist Opponent World Model into Layer 1 Perception BEFORE
  ;; `step-layer1c-mirror-mind!` so Mirror Mind consumes fresh same-frame opponent beliefs
  ;; (zero 1-step stale belief lag), while L2 Phase 6 reuses the same-frame summary!
  (define owm-inst-l1 (rt-opponent-world-model rt))
  (define live-obs-owm-l1? (and (hash? raw-obs) (hash-has-key? raw-obs 'mineral-harvesters)))
  (when (and owm-inst-l1
             (or (eq? (hash-ref obs 'enable-opponent-world-model #f) #t)
                 (pair? (hash-ref obs 'dead-unit-tags '()))
                 (and live-obs-owm-l1?
                      (or (<= frame 128) ; physics: <=128 opening frames (~5.7s) initialize live OWM
                          (>= (opponent-world-model-last-frame owm-inst-l1) 0))))) ; physics: >=0 active OWM session
    (define prev-tel-l1 (live-bot-runtime-last-telemetry rt))
    (define raw-er-l1 (hash-ref obs 'enemy-race 'Unknown))
    (define eff-er-l1
      (if (memq raw-er-l1 '(Protoss Terran Zerg))
          raw-er-l1
          (if (hash? prev-tel-l1)
              (hash-ref prev-tel-l1 'effective-enemy-race raw-er-l1)
              raw-er-l1)))
    (define enemy-exp-x-l1
      (hash-ref obs 'enemy-expand-x
                (lambda ()
                  (hash-ref obs 'enemy-exp-x
                            (lambda () (safe-coord (* 0.85 (hash-ref obs 'enemy-x 160.0)) 148.0))))))
    (define enemy-exp-y-l1
      (hash-ref obs 'enemy-expand-y
                (lambda ()
                  (hash-ref obs 'enemy-exp-y
                            (lambda () (safe-coord (* 0.85 (hash-ref obs 'enemy-y 160.0)) 148.0))))))
    (define exp-pads-l1
      (let ([ep (hash-ref obs 'expansion-pads #f)]
            [ec (hash-ref obs 'expansion-candidates #f)])
        (cond
          [(and (list? ep) (pair? ep)) ep]
          [(and (list? ec) (pair? ec)) ec]
          [else '()])))
    (define orbit-confirmed-main?
      (let ([ss-l1 (rt-scout-state rt)])
        (and (hash? ss-l1)
             (eq? (hash-ref ss-l1 'v2-scout-phase #f) 'orbit-enemy-main)
             (>= (hash-ref ss-l1 'v2-scout-orbit-steps 0) 3) ; pro-data: >=3 high-ground 8.5t orbit quadrants swept
             (let ([ex-l1 (exact->inexact (safe-coord (hash-ref obs 'enemy-x 160.0) 160.0))] ; physics: 160.0 default enemy X
                   [ey-l1 (exact->inexact (safe-coord (hash-ref obs 'enemy-y 160.0) 160.0))]) ; physics: 160.0 default enemy Y
               (for/or ([eb (in-list (let ([ebs (hash-ref obs 'enemy-buildings '())]) (if (list? ebs) ebs '())))]
                        #:when (hash? eb))
                 (and (memq (fast-canonical-structure-sym (unit-type-sym eb))
                            '(command-center orbital-command planetary-fortress hatchery lair hive nexus))
                      (<= (fast-dist2d ex-l1 ey-l1
                                       (exact->inexact (safe-finite-real (hash-ref eb 'x -999.0) -999.0)) ; physics: -999 sentinel
                                       (exact->inexact (safe-finite-real (hash-ref eb 'y -999.0) -999.0))) ; physics: -999 sentinel
                          8.0))))))) ; physics: <=8.0t enemy main TownHall visible from high-ground orbit
    (step-opponent-world-model!
     owm-inst-l1
     (hash-set* obs
                'our-race resolved-race
                'enemy-race eff-er-l1
                'enemy-exp-x enemy-exp-x-l1
                'enemy-exp-y enemy-exp-y-l1
                'expansion-pads exp-pads-l1
                'scouted-enemy-main? (or (eq? (hash-ref obs 'scouted-enemy-main? #f) #t)
                                         orbit-confirmed-main?))))
  (unless skip-legacy-grid?
    (perception-grid-ingest-frame!
     (live-bot-runtime-perception rt)
     frame
     ally-units
     enemy-units
     visible-sectors)))

;; =============================================================================
;; Layer 1b: ZeroSpace Mastermind & Posture State Machine
;; =============================================================================

(define filter-rush-threat-cache-cell (make-thread-cell #f))

(define (filter-rush-threat-enemies enemy-units [base-x 32.5] [base-y 32.5] [nat-x 45.0] [nat-y 45.0])
  (define bx (if (flonum? base-x) base-x (exact->inexact base-x)))
  (define by (if (flonum? base-y) base-y (exact->inexact base-y)))
  (define nx (if (flonum? nat-x) nat-x (exact->inexact nat-x)))
  (define ny (if (flonum? nat-y) nat-y (exact->inexact nat-y)))
  (define cached (thread-cell-ref filter-rush-threat-cache-cell))
  (if (and cached
           (eq? (vector-ref cached 0) enemy-units)
           (fl= (vector-ref cached 1) bx)
           (fl= (vector-ref cached 2) by)
           (fl= (vector-ref cached 3) nx)
           (fl= (vector-ref cached 4) ny))
      (vector-ref cached 5)
      (let ([res
             (for/list ([e (in-list (if (list? enemy-units) enemy-units '()))]
                        #:when (and (hash? e)
                                    (let ([t (unit-type-sym e)])
                                      (and (not (fast-scout-or-noncombat-enemy-sym? t))
                                           (not (eq? (hash-ref e 'changeling? #f) #t))
                                           (not (eq? (hash-ref e 'is-hallucination #f) #t))
                                           (not (eq? (hash-ref e 'hallucination? #f) #t))
                                           (not (eq? (hash-ref e 'hallucination #f) #t))
                                           (or (not (or (eq? t 'drone) (eq? t 'probe) (eq? t 'scv)))
                                               (let ([ex-raw (safe-coord (hash-ref e 'x nx) nx)]
                                                     [ey-raw (safe-coord (hash-ref e 'y ny) ny)])
                                                 (define ex (if (flonum? ex-raw) ex-raw (exact->inexact ex-raw)))
                                                 (define ey (if (flonum? ey-raw) ey-raw (exact->inexact ey-raw)))
                                                 (define dx1 (fl- bx ex))
                                                 (define dy1 (fl- by ey))
                                                 (define dx2 (fl- nx ex))
                                                 (define dy2 (fl- ny ey))
                                                 (or (fl<= (fl+ (fl* dx1 dx1) (fl* dy1 dy1)) 2025.0)
                                                     (fl<= (fl+ (fl* dx2 dx2) (fl* dy2 dy2)) 2025.0))))))))
               e)])
        (when (and (list? enemy-units)
                   (or (null? enemy-units)
                       (and (hash? (car enemy-units)) (immutable? (car enemy-units)))))
          (thread-cell-set! filter-rush-threat-cache-cell (vector enemy-units bx by nx ny res)))
        res)))

;; L96B: First-principles canonical expansion base clustering & Town Hall placement filter.
;; Excludes flying Town Halls, hallucinations, off-pad/mid-map Town Halls (when map expansion
;; pads or mineral patches are present on `obs`), and duplicate Town Halls within the same
;; expansion cluster (`<= 14.0t`, such as Zerg macro Hatcheries or Terran in-main CCs).
(define (grounded-townhall-hash? b)
  (and (hash? b)
       (not (eq? (hash-ref b 'flying #f) #t))
       (not (eq? (hash-ref b 'flying? #f) #t))
       (not (eq? (hash-ref b 'is-flying #f) #t))
       (not (eq? (hash-ref b 'is-hallucination #f) #t))
       (not (eq? (hash-ref b 'hallucination #f) #t))
       (not (eq? (hash-ref b 'hallucination? #f) #t))
       (let ([raw-t (unit-type-sym b)])
         (and (not (memq raw-t '(command-center-flying orbital-command-flying)))
              (not (not (memq (fast-canonical-structure-sym raw-t)
                              '(command-center orbital-command planetary-fortress
                                nexus hatchery lair hive))))))))

(define (extract-pad-coord-pair p)
  (cond
    [(and (pair? p) (real? (car p)) (real? (cdr p)))
     (cons (exact->inexact (car p)) (exact->inexact (cdr p)))]
    [(and (pair? p) (real? (car p)) (pair? (cdr p)) (real? (cadr p)))
     (cons (exact->inexact (car p)) (exact->inexact (cadr p)))]
    [(and (hash? p) (real? (hash-ref p 'x #f)) (real? (hash-ref p 'y #f)))
     (cons (exact->inexact (hash-ref p 'x)) (exact->inexact (hash-ref p 'y)))]
    [else #f]))

(define (obs-canonical-townhall-coords-and-coordless obs bldg-list)
  (define raw-pads
    (let ([p1 (hash-ref obs 'expansion-pads #f)]
          [p2 (hash-ref obs 'expansion-candidates #f)])
      (cond [(and (list? p1) (pair? p1)) p1]
            [(and (list? p2) (pair? p2)) p2]
            [else '()])))
  (define raw-mps
    (let ([m1 (hash-ref obs 'mineral-patches #f)])
      (if (and (list? m1) (>= (length m1) 4)) m1 '()))) ; physics: >=4 mineral patches form a canonical base cluster
  (define raw-geysers
    (let ([g1 (hash-ref obs 'geysers (hash-ref obs 'vespene-geysers #f))])
      (if (and (list? g1) (>= (length g1) 2)) g1 '()))) ; physics: >=2 geysers indicate map resource geometry
  (define has-map-geometry? (or (pair? raw-pads) (pair? raw-mps) (pair? raw-geysers)))
  (define known-anchor-pts
    (if (not has-map-geometry?)
        '()
        (let* ([push-xy!
                (lambda (kx ky acc)
                  (define vx (hash-ref obs kx #f))
                  (define vy (hash-ref obs ky #f))
                  (if (and (real? vx) (real? vy))
                      (cons (cons (exact->inexact vx) (exact->inexact vy)) acc)
                      acc))]
               [a0 (push-xy! 'base-x 'base-y '())]
               [a1 (push-xy! 'natural-x 'natural-y (push-xy! 'nat-x 'nat-y a0))]
               [a2 (push-xy! 'third-x 'third-y a1)]
               [a3 (push-xy! 'fourth-x 'fourth-y a2)]
               [a4 (push-xy! 'enemy-x 'enemy-y a3)]
               [a5 (push-xy! 'enemy-natural-x 'enemy-natural-y
                             (push-xy! 'enemy-expand-x 'enemy-expand-y
                                       (push-xy! 'enemy-exp-x 'enemy-exp-y a4)))]
               [a6 (push-xy! 'enemy-third-x 'enemy-third-y a5)]
               [a7 (push-xy! 'enemy-fourth-x 'enemy-fourth-y a6)])
          (for/fold ([acc a7]) ([rp (in-list raw-pads)])
            (define pt (extract-pad-coord-pair rp))
            (if pt (cons pt acc) acc)))))
  (define (canonical-pt? bx by)
    (or (not has-map-geometry?)
        (for/or ([ap (in-list known-anchor-pts)])
          (define dx (- bx (car ap)))
          (define dy (- by (cdr ap)))
          (<= (+ (* dx dx) (* dy dy)) 49.0)) ; physics: 7.0t^2 canonical expansion pad center tolerance
        (for/or ([mp (in-list raw-mps)])
          (and (hash? mp)
               (real? (hash-ref mp 'x #f))
               (real? (hash-ref mp 'y #f))
               (let ([dx (- bx (exact->inexact (hash-ref mp 'x)))]
                     [dy (- by (exact->inexact (hash-ref mp 'y)))])
                 (<= (+ (* dx dx) (* dy dy)) 64.0)))) ; physics: 8.0t^2 canonical mineral patch proximity
        (for/or ([gy (in-list raw-geysers)])
          (and (hash? gy)
               (real? (hash-ref gy 'x #f))
               (real? (hash-ref gy 'y #f))
               (let ([dx (- bx (exact->inexact (hash-ref gy 'x)))]
                     [dy (- by (exact->inexact (hash-ref gy 'y)))])
                 (<= (+ (* dx dx) (* dy dy)) 90.25)))))) ; physics: 9.5t^2 canonical vespene geyser proximity
  (define-values (rev-coords coordless-cnt)
    (for/fold ([dedup '()] [cless 0]) ([b (in-list (if (list? bldg-list) bldg-list '()))])
      (cond
        [(not (grounded-townhall-hash? b))
         (values dedup cless)]
        [(and (real? (hash-ref b 'x #f)) (real? (hash-ref b 'y #f)))
         (define bx (exact->inexact (hash-ref b 'x)))
         (define by (exact->inexact (hash-ref b 'y)))
         (if (and (canonical-pt? bx by)
                  (not (for/or ([ex (in-list dedup)])
                         (define dx (- bx (car ex)))
                         (define dy (- by (cdr ex)))
                         (<= (+ (* dx dx) (* dy dy)) 196.0)))) ; physics: 14.0t^2 distinct canonical base cluster separation
             (values (cons (cons bx by) dedup) cless)
             (values dedup cless))]
        [else
         (values dedup (add1 cless))])))
  (values (reverse rev-coords) coordless-cnt))

(define (obs-canonical-townhall-coords obs bldg-list)
  (define-values (coords _cless) (obs-canonical-townhall-coords-and-coordless obs bldg-list))
  coords)

(define (count-canonical-townhalls obs bldg-list)
  (define-values (coords cless) (obs-canonical-townhall-coords-and-coordless obs bldg-list))
  (+ (length coords) cless))

(define (l1b-enemy-army-supply-and-workers obs rt frame)
  (define enemy-units (hash-ref obs 'enemy-units '()))
  (define enemy-bldgs (hash-ref obs 'enemy-buildings '()))
  (define base-x (safe-coord (hash-ref obs 'base-x 32.5) 32.5)) ; physics: default main anchor
  (define base-y (safe-coord (hash-ref obs 'base-y 32.5) 32.5)) ; physics: default main anchor
  (define nat-x (safe-coord (hash-ref obs 'natural-x (hash-ref obs 'nat-x 45.0)) 45.0)) ; physics: default natural anchor
  (define nat-y (safe-coord (hash-ref obs 'natural-y (hash-ref obs 'nat-y 45.0)) 45.0)) ; physics: default natural anchor
  (define wstate (rt-wave-loss-state rt))
  (define-values (raw-vis-sup distant-enemy-queens)
    (for/fold ([sup 0.0] [dq 0]) ([e (in-list enemy-units)])
      (if (hash? e)
          (let ([ut (unit-type-sym e)])
            (if (and (fast-enemy-unit-targetable? ut)
                     (not (hash-ref NON-COMBAT-AND-SCOUT-ENEMY-HT ut #f))
                     (not (eq? (hash-ref e 'is-hallucination #f) #t))
                     (not (eq? (hash-ref e 'hallucination #f) #t))
                     (not (eq? (hash-ref e 'hallucination? #f) #t)))
                (cond
                  [(or (eq? ut 'queen) (eq? ut 'queen-burrowed))
                   (if (enemy-queen-near-home? e base-x base-y nat-x nat-y)
                       (values (+ sup 2.0) dq) ; physics: 2.0 supply per attacking enemy Queen inside 44t perimeter
                       (values sup (add1 dq)))]
                  [(not (combat-unit-excluded-sym? ut))
                   (values (+ sup (max 0.5 (exact->inexact (sc2-supply-cost (fast-canonical-unit-sym ut))))) dq)] ; physics: SC2 min unit supply
                  [else (values sup dq)])
                (values sup dq)))
          (values sup dq))))
  (define vis-enemy-army-sup
    (+ raw-vis-sup (* 2.0 (max 0 (- distant-enemy-queens 2))))) ; pro-data: >2 distant Queens exceed standard 2-Hatchery macro injectors
  (define vis-enemy-workers
    (for/sum ([e (in-list enemy-units)])
      (if (and (hash? e)
               (memq (fast-canonical-unit-sym (unit-type-sym e)) '(drone probe scv)))
          1
          0)))
  (define vis-enemy-ths
    (count-canonical-townhalls obs enemy-bldgs))
  (define remembered-sup (exact->inexact (hash-ref wstate 'recent-enemy-army-supply 0.0)))
  (define remembered-frame (hash-ref wstate 'recent-enemy-army-frame -9999))
  (define decayed-remembered
    (if (> remembered-sup 0.0)
        (max 0.0 (* remembered-sup (max 0.0 (- 1.0 (/ (max 0 (- frame remembered-frame)) 672.0)))))
        0.0))
  (define explicit-army (hash-ref obs 'estimated-enemy-army-supply #f))
  (define est-enemy-army
    (cond
      [(finite-real? explicit-army) (max 0.0 (exact->inexact explicit-army))]
      [(> vis-enemy-army-sup 0.0) (max vis-enemy-army-sup decayed-remembered)]
      [else decayed-remembered]))
  (define mmstate (live-bot-runtime-mirror-mind rt))
  (define mmledger (and mmstate (mirror-mind-state-last-shadow-ledger mmstate)))
  (define explicit-workers (hash-ref obs 'estimated-enemy-workers #f))
  (define est-enemy-workers
    (cond
      [(real? explicit-workers) (max 0 (inexact->exact (round explicit-workers)))]
      [else
       (define ledger-workers
         (if (shadow-ledger? mmledger)
             (inexact->exact (round (max 0.0 (exact->inexact (shadow-ledger-predicted-enemy-workers mmledger)))))
             0))
       (max vis-enemy-workers ledger-workers (* 12 (max 1 vis-enemy-ths)))]))
  (values vis-enemy-army-sup est-enemy-army est-enemy-workers vis-enemy-ths))

(define (compute-next-posture rt raw-obs [raw-fap-score 0]
                              #:rush-enemies [pre-rush-enemies #f]
                              #:ally-unit-types [pre-ally-unit-types #f]
                              #:ally-bldgs [pre-ally-bldgs #f]
                              #:combat-army-supply [pre-combat-sup #f]
                              #:est-enemy-army-supply [pre-est-enemy-army #f]
                              #:worker-count [pre-worker-cnt #f]
                              #:est-enemy-workers [pre-est-enemy-workers #f]
                              #:wave-loss-pullback? [pre-wave-loss-pullback? #f])
  (define obs (sanitize-obs-hash raw-obs))
  (define fap-score (safe-finite-real (hash-ref obs 'fap-score raw-fap-score) 0.0))
  (define frame (hash-ref obs 'frame 0))
  (define cfg-race (live-bot-runtime-configured-race rt))
  (define act-race (live-bot-runtime-actual-race rt))
  (define cur (live-bot-runtime-posture rt))
  (define base-x (hash-ref obs 'base-x 32.5))
  (define base-y (hash-ref obs 'base-y 32.5))
  (define nat-x (hash-ref obs 'natural-x 45.0))
  (define nat-y (hash-ref obs 'natural-y 45.0))
  (define ally-units (hash-ref obs 'ally-units '()))
  (define enemy-units (hash-ref obs 'enemy-units '()))
  (define rush-enemies
    (or pre-rush-enemies
        (filter-rush-threat-enemies enemy-units base-x base-y nat-x nat-y)))
  (define ally-unit-types
    (or pre-ally-unit-types
        (map unit-type-sym ally-units)))
  (define ally-bldgs
    (or pre-ally-bldgs
        (map unit-type-sym (hash-ref obs 'ally-buildings '()))))

  (define has-economy-army-obs?
    (or (hash-has-key? raw-obs 'mineral-harvesters)
        (hash-has-key? raw-obs 'supply-used)
        (hash-has-key? raw-obs 'supply-cap)
        (hash-has-key? raw-obs 'army-supply)
        (hash-has-key? raw-obs 'food-army)
        (hash-has-key? raw-obs 'workers)
        (hash-has-key? raw-obs 'food-workers)
        (pair? (hash-ref raw-obs 'ally-units '()))))
  (define combat-army-supply
    (if (real? pre-combat-sup)
        (exact->inexact pre-combat-sup)
        (let ([unit-sup
               (for/fold ([sup 0.0]) ([u (in-list ally-units)])
                 (if (and (hash? u)
                          (let ([t (unit-type-sym u)])
                            (and (not (combat-unit-excluded-sym? t))
                                 (not (eq? (hash-ref u 'is-hallucination #f) #t))
                                 (not (eq? (hash-ref u 'hallucination #f) #t))
                                 (not (eq? (hash-ref u 'hallucination? #f) #t)))))
                     (+ sup (max 0.5 (exact->inexact (sc2-supply-cost (fast-canonical-unit-sym (unit-type-sym u))))))
                     sup))])
          (if (> unit-sup 0.0)
              unit-sup
              (exact->inexact (safe-finite-real (hash-ref obs 'army-supply (hash-ref obs 'food-army 0)) 0.0))))))
  (define worker-count
    (if (real? pre-worker-cnt)
        (inexact->exact (round pre-worker-cnt))
        (let ([raw-w (for/sum ([t (in-list ally-unit-types)])
                       (if (memq t '(drone probe scv)) 1 0))])
          (if (<= raw-w 2)
              (max raw-w
                   (safe-nonneg-int (hash-ref obs 'workers (hash-ref obs 'food-workers 0)) 0)
                   (+ (safe-nonneg-int (hash-ref obs 'mineral-harvesters 0) 0)
                      (safe-nonneg-int (hash-ref obs 'gas-harvesters 0) 0)))
              raw-w))))
  (define-values (_vis-e-sup computed-est-e-sup computed-est-e-workers _vis-e-ths)
    (if (and (real? pre-est-enemy-army) (real? pre-est-enemy-workers))
        (values 0.0 (exact->inexact pre-est-enemy-army) (inexact->exact (round pre-est-enemy-workers)) 0)
        (l1b-enemy-army-supply-and-workers obs rt frame)))
  (define est-enemy-army-supply
    (if (real? pre-est-enemy-army) (exact->inexact pre-est-enemy-army) computed-est-e-sup))
  (define est-enemy-workers
    (if (real? pre-est-enemy-workers) (inexact->exact (round pre-est-enemy-workers)) computed-est-e-workers))
  (define food-used (safe-nonneg-int (hash-ref obs 'supply-used 12) 12))
  (define food-cap (safe-nonneg-int (hash-ref obs 'supply-cap 15) 15))
  (define not-supply-blocked? (or (< food-used food-cap) (>= food-cap 194)))
  (define wstate (rt-wave-loss-state rt))
  (define pullback-until (hash-ref wstate 'pullback-until-frame -1))
  (define wave-pullback?
    (or pre-wave-loss-pullback?
        (< frame pullback-until)))

  (define in-crisis?
    (not (not (memq cur '(EarlyScoutCrisis CrisisZealotRush CrisisZerglingFlood CrisisEarlyBust)))))
  (define in-victory?
    (not (not (memq cur '(MothmanApexVictory SwarmVictory ProtossArmadaVictory
                          TerranDominionVictory ChameleonSupremeVictory)))))
  (define in-midgame-recovery-or-contain?
    (not (not (memq cur '(StalkerImmortalColossus MacroHydraLurker BioTankMedivac
                          MidGameBioTankContain DragoonReaverVanguard MutaLurkerContain
                          VesselGhostPush TriRaceVanguardContain)))))

  ;; Hysteresis band [-8, -2] (±3 around -5) for crisis entry/exit
  (define rush-fap-threat?
    (if in-crisis?
        (<= fap-score -2.0)
        (< fap-score -8.0)))

  (define rush-threat?
    (and (< frame 2500)
         (>= (length rush-enemies) 3)
         rush-fap-threat?))

  ;; Multi-factor Victory gates (Bug 2):
  ;; Enter *Victory ONLY with real army, economy, and supply headroom:
  ;;   army >= 28, army >= 1.25 * est-enemy-army, workers >= min(36, 0.85 * est-enemy-workers), not supply-blocked.
  ;; Pull back to macro-contain/defend when army < 0.85 * est-enemy-army OR wave loses >35% supply without killing a base.
  (define victory-enter-multi-factor-ok?
    (or (not has-economy-army-obs?)
        (and (>= combat-army-supply 28.0)
             (>= combat-army-supply (* 1.25 est-enemy-army-supply))
             (>= worker-count (min 36 (* 0.85 est-enemy-workers)))
             not-supply-blocked?
             (not wave-pullback?))))
  (define victory-pullback-triggered?
    (and in-victory?
         has-economy-army-obs?
         (or wave-pullback?
             (< combat-army-supply 16.0)
             (and (> est-enemy-army-supply 0.0)
                  (< combat-army-supply (* 0.85 est-enemy-army-supply))))))

  ;; Hysteresis deadband: enter >= +13.0 (or no rush & >= +8.0), exit <= -5.0, catastrophic < -15.0
  (define catastrophic-deficit? (or (< fap-score -15.0) victory-pullback-triggered?))
  (define victory-fap-ok?
    (cond
      [catastrophic-deficit? #f]
      [in-victory?           (> fap-score -5.0)]
      [else
       (and victory-enter-multi-factor-ok?
            (or (>= fap-score 13.0)
                (and (null? rush-enemies) (>= fap-score 8.0))))]))

  (cond
    [(and (eq? cfg-race 'Random)
          (or (eq? act-race 'Random)
              (not (hash-has-key? raw-obs 'mineral-harvesters))))
     (define victory-ready?
       (or (>= frame 3500)
           (memq 'ghost ally-unit-types)
           (memq 'colossus ally-unit-types)
           (memq 'corruptor ally-unit-types)
           in-victory?))
     (cond
       [rush-threat? 'EarlyScoutCrisis]
       [(and victory-ready? victory-fap-ok?)
        'MothmanApexVictory]
       [(and victory-ready? catastrophic-deficit?)
        'MidGameBioTankContain]
       [(and victory-ready? (eq? cur 'MidGameBioTankContain))
        'MidGameBioTankContain]
       [(or (>= frame 1800)
            (memq 'starport ally-bldgs)
            (memq 'spire ally-bldgs)
            (memq 'robotics-facility ally-bldgs))
        'TriRaceVanguardContain]
       [(>= frame 350) 'AdaptiveCounterRecovery]
       [else 'RandomRollOpening])]
    [(eq? act-race 'Zerg)
     (define victory-ready?
       (or (>= frame 3200)
           (memq 'hive ally-bldgs)
           (memq 'corruptor ally-unit-types)
           in-victory?))
     (cond
       [rush-threat? 'CrisisZealotRush]
       [(and victory-ready? victory-fap-ok?)
        'SwarmVictory]
       [(and victory-ready? catastrophic-deficit?)
        'MacroHydraLurker]
       [(and victory-ready? (eq? cur 'MacroHydraLurker))
        'MacroHydraLurker]
       [(or (memq 'lair ally-bldgs) (memq 'spire ally-bldgs) (>= frame 1800))
        'MutaLurkerContain]
       ;; Loop 81: Mirror Protoss/Terran < 2:00 (< 2688f) live guard so Zerg never enters
       ;; `SunkenLairRecovery` at f=300 without real observed enemy aggression.
       [(if (and (hash-has-key? raw-obs 'mineral-harvesters) (< frame 2688))
            (let-values ([(w-cnt c-cnt)
                          (for/fold ([w 0] [c 0]) ([e (in-list rush-enemies)])
                            (define et (unit-type-sym e))
                            (if (or (eq? et 'drone) (eq? et 'probe) (eq? et 'scv))
                                (values (add1 w) c)
                                (values w (add1 c))))])
              (or (> c-cnt 0) (>= w-cnt 2) (eq? cur 'CrisisZealotRush)))
            (or (>= frame 300) (memq 'spawning-pool ally-bldgs)))
        'SunkenLairRecovery]
       [else 'Macro12Hatch])]
    [(eq? act-race 'Protoss)
     (define victory-ready?
       (or (>= frame 2600)
           (memq 'stalker ally-unit-types)
           (memq 'colossus ally-unit-types)
           in-victory?))
     (cond
       [rush-threat? 'CrisisZerglingFlood]
       [(and victory-ready? victory-fap-ok?)
        'ProtossArmadaVictory]
       [(and victory-ready? catastrophic-deficit?)
        'StalkerImmortalColossus]
       [(and victory-ready? (eq? cur 'StalkerImmortalColossus))
        'StalkerImmortalColossus]
       [(or (memq 'cybernetics-core ally-bldgs) (memq 'robotics-facility ally-bldgs) (>= frame 1800))
        'DragoonReaverVanguard]
       ;; Loop 81: In live matches before 2:00 (< 2688f), NEVER enter `CannonWallRecovery`
       ;; without real observed enemy aggression (>= 1 combat unit, >= 2 rush workers, or
       ;; recovering from `CrisisZerglingFlood`), staying locked to `ForgeFastExpand`!
       [(if (and (hash-has-key? raw-obs 'mineral-harvesters) (< frame 2688))
            (let-values ([(w-cnt c-cnt)
                          (for/fold ([w 0] [c 0]) ([e (in-list rush-enemies)])
                            (define et (unit-type-sym e))
                            (if (or (eq? et 'drone) (eq? et 'probe) (eq? et 'scv))
                                (values (add1 w) c)
                                (values w (add1 c))))])
              (or (> c-cnt 0) (>= w-cnt 2) (eq? cur 'CrisisZerglingFlood)))
            (or (>= frame 300) (memq 'gateway ally-bldgs) (memq 'warp-gate ally-bldgs) (memq 'forge ally-bldgs)))
        'CannonWallRecovery]
       [else 'ForgeFastExpand])]
    [else ;; Terran
     (define victory-ready?
       (or (>= frame 3200)
           (memq 'ghost ally-unit-types)
           in-victory?))
     (cond
       [rush-threat? 'CrisisEarlyBust]
       [(and victory-ready? victory-fap-ok?)
        'MothmanApexVictory]
       [(and victory-ready? catastrophic-deficit?)
        'BioTankMedivac]
       [(and victory-ready? (eq? cur 'BioTankMedivac))
        'BioTankMedivac]
       [(or (memq 'starport ally-bldgs) (memq 'siege-tank ally-unit-types) (>= frame 1800))
        'VesselGhostPush]
       ;; L59-P2 + L63B Bug #1B:
       ;; In live matches before 2:00 (< 2688f), NEVER enter `BunkerSiegeRecovery` on a single
       ;; enemy worker scout (<= 1 worker, 0 combat units in `rush-enemies`); require at least
       ;; 1 combat unit or >= 2 rush workers (or recovering from `CrisisEarlyBust`).
       [(if (and (hash-has-key? raw-obs 'mineral-harvesters) (< frame 2688))
            (let-values ([(w-cnt c-cnt)
                          (for/fold ([w 0] [c 0]) ([e (in-list rush-enemies)])
                            (define et (unit-type-sym e))
                            (if (or (eq? et 'drone) (eq? et 'probe) (eq? et 'scv))
                                (values (add1 w) c)
                                (values w (add1 c))))])
              (or (> c-cnt 0) (>= w-cnt 2) (eq? cur 'CrisisEarlyBust)))
            (or (>= frame 300) (memq 'barracks ally-bldgs)))
        'BunkerSiegeRecovery]
       [else 'OneRaxFE])]))

(define (step-layer1b-mastermind! rt raw-obs #:sanitized? [sanitized? #f])
  (define obs (if sanitized? raw-obs (sanitize-obs-hash raw-obs)))
  (define frame (safe-nonneg-int (hash-ref obs 'frame 0) 0))
  (define ally-units (hash-ref obs 'ally-units '()))
  (define enemy-units (hash-ref obs 'enemy-units '()))
  (define enemy-bldgs (hash-ref obs 'enemy-buildings '()))
  (define base-x (hash-ref obs 'base-x 32.5))
  (define base-y (hash-ref obs 'base-y 32.5))
  (define nat-x (hash-ref obs 'natural-x 45.0))
  (define nat-y (hash-ref obs 'natural-y 45.0))
  (define ally-combat-rev '())
  (define ally-unit-types-rev '())
  (define worker-cnt 0)
  (define combat-army-supply 0.0)
  (for ([u (in-list ally-units)])
    (define t (unit-type-sym u))
    (set! ally-unit-types-rev (cons t ally-unit-types-rev))
    (when (hash? u)
      (when (memq t '(drone probe scv))
        (set! worker-cnt (add1 worker-cnt)))
      (when (and (not (combat-unit-excluded-sym? t))
                 (not (eq? (hash-ref u 'is-hallucination #f) #t))
                 (not (eq? (hash-ref u 'hallucination #f) #t))
                 (not (eq? (hash-ref u 'hallucination? #f) #t)))
        (set! combat-army-supply
              (+ combat-army-supply
                 (max 0.5 (exact->inexact (sc2-supply-cost (fast-canonical-unit-sym t))))))
        (set! ally-combat-rev (cons u ally-combat-rev)))))
  (define eff-worker-cnt
    (if (<= worker-cnt 2)
        (max worker-cnt
             (safe-nonneg-int (hash-ref obs 'workers (hash-ref obs 'food-workers 0)) 0)
             (+ (safe-nonneg-int (hash-ref obs 'mineral-harvesters 0) 0)
                (safe-nonneg-int (hash-ref obs 'gas-harvesters 0) 0)))
        worker-cnt))
  (define ally-combat (reverse ally-combat-rev))
  (define ally-unit-types (reverse ally-unit-types-rev))
  (define enemy-combat (filter-rush-threat-enemies enemy-units base-x base-y nat-x nat-y))
  (define-values (vis-enemy-army-sup est-enemy-army-sup est-enemy-workers _vis-e-ths)
    (l1b-enemy-army-supply-and-workers obs rt frame))
  ;; Update remembered enemy army supply & wave-loss (>35% supply without enemy base kill) state
  (define wstate (rt-wave-loss-state rt))
  (when (<= frame 4)
    (hash-clear! wstate))
  (when (> vis-enemy-army-sup 0.0)
    (hash-set! wstate 'recent-enemy-army-supply
               (if (or (>= vis-enemy-army-sup (hash-ref wstate 'recent-enemy-army-supply 0.0))
                       (> (- frame (hash-ref wstate 'recent-enemy-army-frame -9999)) 112))
                   vis-enemy-army-sup
                   (hash-ref wstate 'recent-enemy-army-supply 0.0)))
    (hash-set! wstate 'recent-enemy-army-frame frame))
  ;; Detect enemy Town Hall destruction when a previously seen grounded enemy TH vanishes under friendly vision
  (define seen-th-coords (hash-ref wstate 'seen-enemy-ths (hash)))
  (define cur-th-coords
    (for/fold ([acc (hash)]) ([eb (in-list enemy-bldgs)])
      (if (grounded-townhall-hash? eb)
          (let ([tid (hash-ref eb 'id #f)]
                [ex (hash-ref eb 'x #f)]
                [ey (hash-ref eb 'y #f)])
            (if (and (exact-integer? tid) (> tid 0) (real? ex) (real? ey))
                (hash-set acc tid (cons (exact->inexact ex) (exact->inexact ey)))
                acc))
          acc)))
  (define base-killed-this-step?
    (for/or ([(tid xy) (in-hash seen-th-coords)])
      (and (not (hash-has-key? cur-th-coords tid))
           (for/or ([u (in-list ally-combat)])
             (<= (fast-dist2d (hash-ref u 'x 9999.0) (hash-ref u 'y 9999.0) (car xy) (cdr xy))
                 20.0)))))
  (hash-set! wstate 'seen-enemy-ths
             (for/fold ([m cur-th-coords]) ([(tid xy) (in-hash seen-th-coords)])
               (if (or (hash-has-key? cur-th-coords tid) base-killed-this-step?)
                   m
                   ;; Keep unkilled TH coords up to ~45s so destruction is caught when scouted
                   (hash-set m tid xy))))
  (when base-killed-this-step?
    (hash-set! wstate 'l86-base-killed-frame frame)
    (hash-set! wstate 'killed-base-since-peak? #t)
    (hash-set! wstate 'peak-wave-supply combat-army-supply))
  (define cur-posture-now (live-bot-runtime-posture rt))
  (define attack-wave-now?
    (or (not (not (memq cur-posture-now '(MothmanApexVictory SwarmVictory ProtossArmadaVictory
                                           TerranDominionVictory ChameleonSupremeVictory))))
        (eq? (hash-ref (rt-bistable-states rt) 'army-attack-wave #f) #t)))
  (define live-th-cnt-pb
    (count (lambda (b)
             (and (hash? b)
                  (not (eq? (hash-ref b 'flying #f) #t))
                  (not (eq? (hash-ref b 'flying? #f) #t))
                  (not (eq? (hash-ref b 'is-flying #f) #t))
                  (memq (fast-canonical-structure-sym (unit-type-sym b))
                        '(command-center orbital-command planetary-fortress
                          nexus hatchery lair hive))))
           (hash-ref obs 'ally-buildings '())))
  (define wave-loss-pullback? #f)
  (cond
    [attack-wave-now?
     (define prev-peak (exact->inexact (hash-ref wstate 'peak-wave-supply 0.0)))
     (when (not (hash-ref wstate 'wave-active? #f))
       (hash-set! wstate 'wave-active? #t)
       (hash-set! wstate 'killed-base-since-peak? #f)
       (hash-set! wstate 'peak-wave-supply combat-army-supply))
     (define cur-peak (max prev-peak combat-army-supply))
     (hash-set! wstate 'peak-wave-supply cur-peak)
     ;; Loop 76B P0 (A1 `#2388`) + Loop 83 + Loop 84: Never arm 10s wave-loss pullback when
     ;; no real home-base economy exists (`0` THs OR `--no-macro`) OR a Version C cheese is
     ;; committed, preserving 100% of normal ladder (`>= 1`-TH, `skip-build-order? = #f`, `cheese = #f`)!
     (when (and (l34-has-home-economy-base? rt live-th-cnt-pb)
                (not (rt-cheese-committed? rt))
                (or (and (> est-enemy-army-sup 0.0)
                         (< combat-army-supply (* 0.85 est-enemy-army-sup)))
                    (and (>= cur-peak 16.0)
                         (< combat-army-supply (* 0.65 cur-peak))
                         (not (hash-ref wstate 'killed-base-since-peak? #f)))))
       (set! wave-loss-pullback? #t)
       (hash-set! wstate 'pullback-until-frame (+ frame 224))
       (hash-set! wstate 'wave-active? #f)
       (hash-set! wstate 'peak-wave-supply 0.0))]
    [else
     (hash-set! wstate 'wave-active? #f)
     (hash-set! wstate 'peak-wave-supply 0.0)])
  (hash-set! wstate 'est-enemy-army-supply est-enemy-army-sup)
  (hash-set! wstate 'combat-army-supply combat-army-supply)
  (define fap-score
    (let ([ov (hash-ref obs 'fap-score #f)])
      (if (finite-real? ov)
          (safe-finite-real ov 0.0)
          (fap-evaluate-engagement ally-combat enemy-combat))))
  (define ally-bldgs (map unit-type-sym (hash-ref obs 'ally-buildings '())))
  (define mstate (live-bot-runtime-mastermind rt))
  (step-double-reaction! mstate
                         #:fap-score fap-score
                         #:enemy-units enemy-units
                         #:ally-buildings ally-bldgs
                         #:self-workers (max 4 eff-worker-cnt)
                         #:enemy-workers (max 4 est-enemy-workers)
                         #:self-army (inexact->exact (round (* 50.0 combat-army-supply)))
                         #:enemy-army (inexact->exact (round (* 50.0 est-enemy-army-sup))))
  (when (live-bot-runtime-doctrine rt)
    (define new-p (step-doctrine-loadout! (live-bot-runtime-doctrine rt)
                                          #:fap-score fap-score
                                          #:under-rush? (< fap-score -20)))
    (set-mastermind-state-personality! mstate new-p))
  (define next-posture
    (compute-next-posture rt obs fap-score
                          #:rush-enemies enemy-combat
                          #:ally-unit-types ally-unit-types
                          #:ally-bldgs ally-bldgs
                          #:combat-army-supply combat-army-supply
                          #:est-enemy-army-supply est-enemy-army-sup
                          #:worker-count eff-worker-cnt
                          #:est-enemy-workers est-enemy-workers
                          #:wave-loss-pullback? wave-loss-pullback?))
  (define old-posture (live-bot-runtime-posture rt))
  (define posture-actions
    (if (not (eq? next-posture old-posture))
        (let* ([new-hist (append (live-bot-runtime-posture-history rt) (list next-posture))]
               [capped-hist (if (> (length new-hist) 32)
                                (drop new-hist (- (length new-hist) 32))
                                new-hist)])
          (set-live-bot-runtime-posture! rt next-posture)
          (set-live-bot-runtime-posture-history! rt capped-hist)
          (list (list 'posture-transition next-posture)))
        '()))
  (values posture-actions fap-score))

;; =============================================================================
;; Layer 1c: Adaptive Mirror-Mind Opponent Prediction Layer
;; =============================================================================

;; W5-P0-1c-rt: Strip passive CreepTumors before crossing the Typed/Untyped boundary into
;; `step-mirror-mind-predictor!` (cuts L1c 3.88ms -> 0.66ms in 300-tumor ZvZ while keeping
;; at most 1 enemy tumor if no other enemy units/buildings exist for Zerg race inference).
(define (runtime-strip-creep-tumors-list xs [keep-one-if-all-tumors? #f])
  (if (not (pair? xs))
      xs
      (let loop ([rem xs] [acc '()] [first-tumor #f] [stripped? #f])
        (cond
          [(null? rem)
           (cond
             [(not stripped?) xs]
             [(and keep-one-if-all-tumors? (null? acc) first-tumor)
              (list first-tumor)]
             [else (reverse acc)])]
          [else
           (define item (car rem))
           (if (and (hash? item)
                    (hash-ref RUNTIME-TUMOR-SET (unit-type-sym item) #f))
               (loop (cdr rem) acc (or first-tumor item) #t)
               (loop (cdr rem) (cons item acc) first-tumor stripped?))]))))

;; L36-P0-3 (`#834`): Compute our researched combat upgrade tier matching
;; `infer-enemy-implied-tech-and-upgrades` (`max-atk + max-arm + max-shd`, floor 1 if any upgrade)
;; so `mirror-enemy-upgrade-advantage` no longer compares enemy tier against hardcoded `0`!
(define (runtime-compute-our-upgrade-tier researched-upgs)
  (if (not (list? researched-upgs))
      0
      (let-values ([(ma mr ms any?)
                    (for/fold ([a 0] [r 0] [s 0] [any? #f]) ([u (in-list researched-upgs)])
                      (define sym (cond [(symbol? u) u] [(string? u) (string->symbol (string-downcase u))] [else #f]))
                      (if (not sym)
                          (values a r s any?)
                          (let* ([st (symbol->string sym)]
                                 [lvl (cond
                                        [(or (regexp-match? #rx"(^|-)3$|level-?3$" st)
                                             (regexp-match? #rx"level3$" st)) 3]
                                        [(or (regexp-match? #rx"(^|-)2$|level-?2$" st)
                                             (regexp-match? #rx"level2$" st)) 2]
                                        [(or (regexp-match? #rx"(^|-)1$|level-?1$" st)
                                             (regexp-match? #rx"level1$" st)) 1]
                                        [else 0])]
                                 [is-shd? (and (> lvl 0) (regexp-match? #rx"shield" st))]
                                 [is-arm? (and (> lvl 0) (not is-shd?) (regexp-match? #rx"armor|plating|carapace" st))]
                                 [is-atk? (and (> lvl 0) (not is-shd?) (not is-arm?) (regexp-match? #rx"weapon|attack|missile|melee" st))])
                            (values (if is-atk? (max a lvl) a)
                                    (if is-arm? (max r lvl) r)
                                    (if is-shd? (max s lvl) s)
                                    #t))))])
        (max (+ ma mr ms) (if any? 1 0)))))

(define (step-layer1c-mirror-mind! rt obs)
  (define mmstate (live-bot-runtime-mirror-mind rt))
  (define owm-sum
    (and rt
         (opponent-world-model-last-summary (rt-opponent-world-model rt))))
  ;; L59 Tier-1A (`#1499`): Wire `record-enemy-tech-building-destroyed!` when previously seen
  ;; enemy tech buildings appear in `dead-tags`/`dead-units` so destroyed enemy tech is cleared!
  (when (and rt mmstate (hash? obs))
    (define ds-mm (rt-door-state rt))
    (define seen-tb
      (or (hash-ref ds-mm 'l59-seen-enemy-tech-bldgs #f)
          (let ([ht (make-hasheqv)])
            (hash-set! ds-mm 'l59-seen-enemy-tech-bldgs ht)
            ht)))
    (define eb-list (hash-ref obs 'enemy-buildings '()))
    (define eu-list (hash-ref obs 'enemy-units '()))
    (when (list? eb-list)
      (for ([eb (in-list eb-list)] #:when (hash? eb))
        (define bid (hash-ref eb 'id #f))
        (when (and (exact-integer? bid) (> bid 0))
          (define bt (fast-canonical-structure-sym (unit-type-sym eb)))
          (when (memq bt '(spawning-pool roach-warren baneling-nest lair hive hydralisk-den
                           spire greater-spire infestation-pit lurker-den ultralisk-cavern nydus-network
                           barracks factory starport armory ghost-academy fusion-core engineering-bay
                           gateway cybernetics-core robotics-facility robotics-bay stargate fleet-beacon
                           twilight-council templar-archive dark-shrine forge))
            (hash-set! seen-tb bid bt)))))
    (define dead-tags-obs
      (let ([dt (hash-ref obs 'dead-tags '())]
            [du (hash-ref obs 'dead-units '())])
        (cond
          [(and (list? dt) (pair? dt)) dt]
          [(and (list? du) (pair? du)) du]
          [else '()])))
    (when (and (pair? dead-tags-obs) (> (hash-count seen-tb) 0))
      (for ([did (in-list dead-tags-obs)] #:when (exact-integer? did))
        (define dead-bt (hash-ref seen-tb did #f))
        (when dead-bt
          (record-enemy-tech-building-destroyed! mmstate dead-bt (if (list? eu-list) eu-list '()) #:bldg-id did)
          (hash-remove! seen-tb did)))))
  (define obs0
    (if (hash? obs)
        (let* ([raw-eu (hash-ref obs 'enemy-units '())]
               [raw-eb (hash-ref obs 'enemy-buildings '())]
               [raw-ab (hash-ref obs 'ally-buildings '())]
               [eu* (runtime-strip-creep-tumors-list raw-eu (null? raw-eb))]
               [eb* (runtime-strip-creep-tumors-list raw-eb (null? eu*))]
               [ab* (runtime-strip-creep-tumors-list raw-ab #f)]
               [o1 (if (eq? eu* raw-eu) obs (hash-set obs 'enemy-units eu*))]
               [o2 (if (eq? eb* raw-eb) o1 (hash-set o1 'enemy-buildings eb*))])
          (if (eq? ab* raw-ab) o2 (hash-set o2 'ally-buildings ab*)))
        obs))
  (define obs*
    (if (hash? obs0)
        (let* ([o1 (if (and owm-sum (not (hash-has-key? obs0 'believed-enemy-army-value)))
                       (hash-set obs0 'believed-enemy-army-value
                                 (opponent-world-summary-believed-total-army-value owm-sum))
                       obs0)]
               [owm-wk (if owm-sum (opponent-world-summary-workers-killed owm-sum) 0)]
               [obs-wk (safe-nonneg-int (hash-ref o1 'enemy-workers-killed 0) 0)]
               [eff-wk (max owm-wk obs-wk)]
               [o2 (if (or (> eff-wk obs-wk) (not (hash-has-key? o1 'enemy-workers-killed)))
                       (hash-set o1 'enemy-workers-killed eff-wk)
                       o1)]
               [o3 (if (hash-has-key? o2 'our-upgrade-tier)
                       o2
                       (hash-set o2 'our-upgrade-tier
                                 (runtime-compute-our-upgrade-tier
                                  (hash-ref o2 'researched-upgrades '()))))]
               ;; Loop 86C (Track C1): Feed OWM confirmed + estimated enemy bases/gases into
               ;; MirrorMind so shadow-ledger scales past 2 geysers & retains fogged structures.
               [owm-conf-b (if owm-sum (opponent-world-summary-confirmed-bases owm-sum) 0)]
               [owm-est-b (if owm-sum (owm-estimated-enemy-bases owm-sum) 1)]
               [owm-conf-g (if owm-sum (opponent-world-summary-confirmed-geysers owm-sum) 0)]
               [owm-est-g (if owm-sum (owm-estimated-enemy-gases owm-sum) 0)]
               [o4 (if (and owm-sum (not (hash-has-key? o3 'enemy-confirmed-bases)))
                       (hash-set o3 'enemy-confirmed-bases owm-conf-b)
                       o3)]
               [o5 (if (and owm-sum (not (hash-has-key? o4 'enemy-estimated-bases)))
                       (hash-set o4 'enemy-estimated-bases owm-est-b)
                       o4)]
               [o6 (if (and owm-sum (not (hash-has-key? o5 'enemy-confirmed-gases)))
                       (hash-set o5 'enemy-confirmed-gases owm-conf-g)
                       o5)]
               [o7 (if (and owm-sum (not (hash-has-key? o6 'enemy-estimated-gases)))
                       (hash-set o6 'enemy-estimated-gases owm-est-g)
                       o6)]
               [o8 (if owm-sum
                       (hash-set* o7
                                  'owm-estimated-enemy-workers
                                  (opponent-world-summary-estimated-workers owm-sum)
                                  'owm-believed-enemy-army-val
                                  (opponent-world-summary-believed-total-army-value owm-sum)
                                  'owm-believed-enemy-army-sup
                                  (opponent-world-summary-believed-total-army-supply owm-sum)
                                  'owm-estimated-enemy-bases
                                  owm-est-b)
                       o7)])
          o8)
        obs0))
  (step-mirror-mind-predictor! mmstate obs*))

;; Weak-keyed peak economy/army tracker & Slice 1.5C opportunity-cost / loss-recovery helpers.
(define-rt-weak-state rt-loss-recovery-state (make-hasheq))

;; L58 BUG #4 (`#58 Creepy` / `#31 sc2ai`): Immediately exempt Zerg Spire from
;; `zerg-defer-spire-over-hydraden?` whenever ANY `tempest`, `carrier`,
;; `fleet-beacon`, or `>= 2` `stargate` is scouted live OR remembered in OWM/tech-obs!
(define (zerg-cap-air-tech-or-unit-scouted? enemy-units enemy-bldgs owm-kc owm-bc [tech-obs #f])
  (define vis-cap-unit?
    (for/or ([e (in-list (or enemy-units '()))])
      (and (hash? e)
           (memq (fast-canonical-unit-sym (unit-type-sym e)) '(tempest carrier))
           #t)))
  (define vis-fb?
    (for/or ([eb (in-list (or enemy-bldgs '()))])
      (and (hash? eb)
           (eq? (fast-canonical-structure-sym (unit-type-sym eb)) 'fleet-beacon))))
  (define vis-sg-cnt
    (for/sum ([eb (in-list (or enemy-bldgs '()))])
      (if (and (hash? eb)
               (eq? (fast-canonical-structure-sym (unit-type-sym eb)) 'stargate))
          1
          0)))
  (define owm-cap-unit?
    (and (hash? owm-kc)
         (or (> (hash-ref owm-kc 'tempest 0) 0)
             (> (hash-ref owm-kc 'carrier 0) 0))))
  (define owm-fb?
    (and (hash? owm-bc)
         (> (hash-ref owm-bc 'fleet-beacon 0) 0)))
  (define owm-sg-cnt
    (if (hash? owm-bc) (hash-ref owm-bc 'stargate 0) 0))
  (define tobs-fb-or-cap?
    (and (enemy-tech-observation? tech-obs)
         (or (not (not (memq 'fleet-beacon (enemy-tech-observation-implied-tech-buildings tech-obs))))
             (not (not (memq 'fleet-beacon (enemy-tech-observation-active-research-buildings tech-obs)))))))
  (or vis-cap-unit? vis-fb? (>= vis-sg-cnt 2)
      owm-cap-unit? owm-fb? (>= owm-sg-cnt 2)
      tobs-fb-or-cap?))


;; =============================================================================
;; Layer 3 & 4: Squad Split (Monoidal Finger Tree), Tactical Micro, Spells,
;;              Transport Juggle & Adversarial Anti-ForceField / Anti-Kite Leash
;; =============================================================================

;; Select the best targetable enemy unit for `attacker-type` within weapon domain
;; (filters out untargetable projectiles/larva/eggs, enforces air/ground weapon
;; domain matching, de-prioritizes passive scouts/decoys/interceptors/broodlings
;; when real threats exist, and prioritizes Light/Bio clumps for Banelings).
(define PREP-LIGHT-XS (make-flvector 256))
(define PREP-LIGHT-YS (make-flvector 256))

(define (prep-enemy-target-descriptors enemy-units include-nearby-light?
                                       [carrier-mode 'none]
                                       [locust-clear? #f])
  ;; Loop 79 B3: Anti-Carrier Binary Commitment pre-pass (`'carrier-snipe` vs `'interceptor-burn`).
  ;; Zero overhead when `carrier-mode` is `'none`.
  (define-values (live-interceptor-cnt primary-snipe-carrier-id)
    (if (eq? carrier-mode 'none)
        (values 0 #f)
        (for/fold ([icnt 0] [best-cid #f] [best-cehp +inf.0] #:result (values icnt best-cid))
                  ([e (in-list enemy-units)] #:when (hash? e))
          (define et (fast-canonical-unit-sym (unit-type-sym e)))
          (cond
            [(or (eq? (hash-ref e 'hallucination #f) #t)
                 (eq? (hash-ref e 'snapshot? #f) #t))
             (values icnt best-cid best-cehp)]
            [(eq? et 'interceptor)
             (values (add1 icnt) best-cid best-cehp)]
            [(and (eq? carrier-mode 'carrier-snipe) (eq? et 'carrier))
             (define cid (hash-ref e 'id -1))
             (define cehp (exact->inexact (unit-total-hp-and-shield e)))
             (if (and (exact-integer? cid) (> cid 0)
                      (or (not best-cid)
                          (fl< cehp (fl- best-cehp 1.0))
                          (and (fl<= (flabs (fl- cehp best-cehp)) 1.0)
                               (< cid best-cid))))
                 (values icnt cid cehp)
                 (values icnt best-cid best-cehp))]
            [else (values icnt best-cid best-cehp)]))))
  (define-values (light-xs light-ys light-cnt)
    (if include-nearby-light?
        (let* ([n (length enemy-units)]
               [cap (flvector-length PREP-LIGHT-XS)]
               [xs (if (<= n cap) PREP-LIGHT-XS (make-flvector n))]
               [ys (if (<= n cap) PREP-LIGHT-YS (make-flvector n))])
          (let loop ([rem enemy-units] [cnt 0])
            (if (null? rem)
                (values xs ys cnt)
                (let ([o (car rem)])
                  (if (bitwise-bit-set? (fast-enemy-sym-flags (unit-type-sym o)) 6)
                      (let ([ox-raw (hash-ref o 'x 0.0)]
                            [oy-raw (hash-ref o 'y 0.0)])
                        (flvector-set! xs cnt (if (flonum? ox-raw) ox-raw (exact->inexact ox-raw)))
                        (flvector-set! ys cnt (if (flonum? oy-raw) oy-raw (exact->inexact oy-raw)))
                        (loop (cdr rem) (add1 cnt)))
                      (loop (cdr rem) cnt))))))
        (values #f #f 0)))
  (let loop ([rem enemy-units] [rev '()])
    (if (null? rem)
        (reverse rev)
        (let* ([e (car rem)]
               [et (unit-type-sym e)]
               [flags (fast-enemy-sym-flags et)])
          (if (or (bitwise-bit-set? flags 0)
                  (eq? (hash-ref e 'hallucination #f) #t))
              (loop (cdr rem) rev)
              (let* ([ex-raw (hash-ref e 'x 9999.0)]
                     [ey-raw (hash-ref e 'y 9999.0)]
                     [ex (if (flonum? ex-raw) ex-raw (exact->inexact ex-raw))]
                     [ey (if (flonum? ey-raw) ey-raw (exact->inexact ey-raw))]
                     [eflying?
                      (or (bitwise-bit-set? flags 8)
                          (eq? (hash-ref e 'is-flying #f) #t)
                          (eq? (hash-ref e 'flying? #f) #t)
                          (eq? (hash-ref e 'flying #f) #t))]
                     [hp-raw (hash-ref e 'hp 100.0)]
                     [hp
                      (cond
                        [(and (flonum? hp-raw) (fl= (fl- hp-raw hp-raw) 0.0)) hp-raw]
                        [(exact-integer? hp-raw) (->fl hp-raw)]
                        [else (exact->inexact (fast-finite-real hp-raw 100.0))])]
                     [changeling?
                      (or (bitwise-bit-set? flags 1)
                          (eq? (hash-ref e 'changeling? #f) #t))]
                     [mobile-det? (bitwise-bit-set? flags 2)]
                     [static-det? (bitwise-bit-set? flags 3)]
                     [passive-raw? (bitwise-bit-set? flags 4)]
                     [is-interceptor? (eq? et 'interceptor)]
                     [is-carrier? (eq? et 'carrier)]
                     [is-locust? (hash-has-key? RUNTIME-LOCUST-SET et)]
                     [is-flying-locust? (hash-has-key? RUNTIME-LOCUST-FLYING-SET et)]
                     [passive?
                      (and passive-raw?
                           (not (and (eq? carrier-mode 'interceptor-burn) is-interceptor?))
                           (not (and locust-clear? is-locust?))
                           (not is-flying-locust?))]
                     [struct? (bitwise-bit-set? flags 5)]
                     [light-bio? (bitwise-bit-set? flags 6)]
                     [armored? (bitwise-bit-set? flags 7)]
                     [worker? (and (memq et '(scv probe drone mule)) #t)]
                     [is-detector? (or mobile-det? static-det?)]
                     [combat-threat?
                      (and (not worker?) (not struct?) (not passive?) (not changeling?))]
                     [carrier-locust-adj
                      (cond
                        [(and (eq? carrier-mode 'carrier-snipe) is-carrier?)
                         (if (and primary-snipe-carrier-id
                                  (eqv? (hash-ref e 'id -1) primary-snipe-carrier-id))
                             -240.0
                             -180.0)]
                        [(and (eq? carrier-mode 'interceptor-burn) is-interceptor?)
                         -140.0]
                        [(and (eq? carrier-mode 'interceptor-burn) is-carrier? (>= live-interceptor-cnt 4))
                         180.0]
                        [is-flying-locust? -40.0]
                        [else 0.0])]
                     [base-adj
                      (fl+ carrier-locust-adj
                           (fl+ (if changeling? -220.0 0.0)
                                (fl+ (if struct? 30.0 0.0)
                                     ;; L55-T12: Focus revealed Dark Templars (`-45.0`) ahead of Warp Prisms;
                                     ;; Loop 63: Focus exposed Swarm Hosts (`-60.0`) ahead of screening units/Locusts!
                                     (cond
                                       [(eq? et 'dark-templar) -45.0]
                                       [(hash-has-key? RUNTIME-SWARM-HOST-SET et) -60.0]
                                       [else 0.0]))))]
                     [adj-plain
                      (if passive? (fl+ base-adj 250.0) base-adj)]
                     ;; L43-P0-1a + L44-P0-1c (General Detector-First Across ALL 3 Races & `d01`/`d02`):
                     ;; When our local squad has cloaked/burrowed combat units, strongly boost ALL
                     ;; enemy detectors (`-360.0`) so Vikings/Phoenixes/Corruptors/Stalkers/Hydras/DTs
                     ;; snipe live Observers/Ravens/Overseers/Turrets/Cannons/Spores first!
                     [adj-stealth
                      (fl+ base-adj
                           (fl+ (if is-detector? -360.0 0.0)
                                (fl+ (if (and eflying?
                                              (memq et '(banshee oracle liberator-ag void-ray battlecruiser carrier brood-lord broodlord)))
                                         -90.0
                                         0.0)
                                     (if (and passive? (not mobile-det?)) 250.0 0.0))))]
                     [bane-light-bonus
                      (if (and include-nearby-light? light-bio?)
                          (let jloop ([j 0] [cnt 0])
                            (if (= j light-cnt)
                                (fl- -45.0 (fl* 12.0 (->fl cnt)))
                                (let ([dx (fl- ex (flvector-ref light-xs j))])
                                  (if (fl<= (flabs dx) 2.2)
                                      (let ([dy (fl- ey (flvector-ref light-ys j))])
                                        (jloop (add1 j)
                                               (if (fl<= (fl+ (fl* dx dx) (fl* dy dy)) 4.84)
                                                   (add1 cnt)
                                                   cnt)))
                                      (jloop (add1 j) cnt)))))
                          (if (or armored? struct?) 80.0 0.0))])
                (loop (cdr rem)
                      (cons (vector e ex ey eflying? hp adj-plain adj-stealth bane-light-bonus
                                    worker? combat-threat? is-detector?)
                            rev))))))))

(define (select-target-enemy-from-prepped ux uy prepped [attacker-type 'marine] [ally-has-stealth? #f])
  (define baneling-attacker? (eq? attacker-type 'baneling))
  (define sieged-tank-attacker? (eq? attacker-type 'siege-tank-sieged))
  (define adept-attacker? (eq? attacker-type 'adept))
  (define hellion-attacker? (eq? attacker-type 'hellion))
  (define raider-attacker?
    (and (memq attacker-type '(hellion adept oracle banshee mutalisk zergling reaper dark-templar zealot)) #t))
  (define stealth-active?
    (or ally-has-stealth?
        (hash-ref RUNTIME-STEALTH-SET attacker-type #f)))
  (define can-air? (fast-can-attack-air? attacker-type))
  (define can-gnd? (fast-can-attack-ground? attacker-type))
  ;; L55-T1 (`#75 PvT who`): Ground AA units penalize flying enemies hovering over unpathable
  ;; cliff dead-airspace when beyond `(+ air-range 1.0)`, so Stalkers/Marines/Hydras shoot
  ;; reachable mineral-line Banshees instead of slamming into cliff walls!
  (define attacker-ground? (not (fast-unit-is-flying-sym? attacker-type)))
  (define attacker-stats (fast-unit-combat-stats attacker-type))
  (define attacker-gnd-range
    (if (hash? attacker-stats) (exact->inexact (hash-ref attacker-stats 'ground-range 0.0)) 0.0))
  (define attacker-air-range
    (if (hash? attacker-stats) (exact->inexact (hash-ref attacker-stats 'air-range 6.0)) 6.0))
  (define attacker-cliff-air-lim (fl+ attacker-air-range 1.0))
  (define attacker-cliff-air-lim2 (fl* attacker-cliff-air-lim attacker-cliff-air-lim))
  (define fx (if (flonum? ux) ux (exact->inexact ux)))
  (define fy (if (flonum? uy) uy (exact->inexact uy)))
  ;; Guard non-Blink ground ranged units from suicide-walking through heavy active frontline DPS
  ;; (`>= 3` enemy combat units within `wpn-range + 1.0`) to chase out-of-range rear detectors/Pylons!
  (define non-blink-ranged-ground?
    (and attacker-ground? (not (eq? attacker-type 'dark-templar)) (fl>= attacker-gnd-range 3.0)))
  (define det-reach-lim (fl+ (flmax attacker-gnd-range attacker-air-range) 2.0))
  (define det-reach-r2 (fl* det-reach-lim det-reach-lim))
  (define frontline-dps-blocking?
    (and stealth-active?
         non-blink-ranged-ground?
         (let ([fl-r2 (fl* (fl+ attacker-gnd-range 1.0) (fl+ attacker-gnd-range 1.0))])
           (let fl-loop ([rem prepped] [cnt 0])
             (cond
               [(>= cnt 3) #t]
               [(null? rem) #f]
               [else
                (let ([rv (car rem)])
                  (if (and (vector-ref rv 9) (not (vector-ref rv 8)) (not (vector-ref rv 10)))
                      (let ([rdx (fl- (vector-ref rv 1) fx)] [rdy (fl- (vector-ref rv 2) fy)])
                        (fl-loop (cdr rem) (if (fl<= (fl+ (fl* rdx rdx) (fl* rdy rdy)) fl-r2) (add1 cnt) cnt)))
                      (fl-loop (cdr rem) cnt)))])))))
  ;; L44-P0-1a (`#04 PvT` / `#82 PvT`): Gate `-85.0` `raider-adj` worker focus strictly to
  ;; mineral-line runby context (nearby non-worker enemy combat threats `<= 8.0t` are light:
  ;; `<= 3` for dedicated harassers, `<= 2` for Zealots/Zerglings/DTs/Reapers), NEVER pulling
  ;; Zealots/Adepts/Zerglings off a real frontal army clash!
  (define raider-runby-context?
    (and raider-attacker?
         (let ([max-local-combat (if (memq attacker-type '(hellion adept oracle banshee mutalisk)) 3 2)])
           (let rloop ([rem prepped] [cnt 0])
             (cond
               [(> cnt max-local-combat) #f]
               [(null? rem) #t]
               [else
                (let ([rv (car rem)])
                  (if (vector-ref rv 9)
                      (let* ([rdx (fl- (vector-ref rv 1) fx)]
                             [rdy (fl- (vector-ref rv 2) fy)])
                        (if (fl<= (fl+ (fl* rdx rdx) (fl* rdy rdy)) 64.0)
                            (rloop (cdr rem) (add1 cnt))
                            (rloop (cdr rem) cnt)))
                      (rloop (cdr rem) cnt)))])))))
  (define focus-r (if (flonum? SC2-ENGAGEMENT-FOCUS-FIRE-RADIUS)
                      SC2-ENGAGEMENT-FOCUS-FIRE-RADIUS
                      (exact->inexact SC2-ENGAGEMENT-FOCUS-FIRE-RADIUS)))
  (define focus-r2 (fl* focus-r focus-r))
  ;; L49-W1 + L49-W2 (Unified Squad-Wide Detector Snipe Focus + Sole Powering Pylon Disable):
  ;; When our squad has cloaked/burrowed allies (`stealth-active?`), if a single live enemy `pylon`
  ;; (within `<= 22t`) is the SOLE power source (`<= 6.5t`) of `>= 2` live `photon-cannon`s, target
  ;; that `400`-EHP Pylon FIRST (`-520.0` bonus) to disable all powered Cannons simultaneously!
  ;; Otherwise deterministically pick ONE primary live enemy detector (lowest EHP, lowest tag ID).
  (define sole-power-pylon-id
    (and stealth-active?
         can-gnd?
         (let* ([live-pylons
                 (for/list ([v (in-list prepped)]
                            #:when (let ([e0 (vector-ref v 0)])
                                     (and (hash? e0)
                                          (not (eq? (hash-ref e0 'snapshot? #f) #t))
                                          (eq? (fast-canonical-structure-sym (unit-type-sym e0)) 'pylon))))
                   v)]
                [live-cannons
                 (for/list ([v (in-list prepped)]
                            #:when (let ([e0 (vector-ref v 0)])
                                     (and (hash? e0)
                                          (not (eq? (hash-ref e0 'snapshot? #f) #t))
                                          (eq? (fast-canonical-structure-sym (unit-type-sym e0)) 'photon-cannon))))
                   v)])
           (and (pair? live-pylons)
                (>= (length live-cannons) 2)
                (for/fold ([best-id #f] [best-ehp +inf.0] #:result best-id)
                          ([pv (in-list live-pylons)])
                  (define pe (vector-ref pv 0))
                  (define px (vector-ref pv 1))
                  (define py (vector-ref pv 2))
                  (define dx (fl- px fx))
                  (define dy (fl- py fy))
                  (define d2 (fl+ (fl* dx dx) (fl* dy dy)))
                  (if (fl<= d2 484.0)
                      (let ([sole-cnt
                             (for/sum ([cv (in-list live-cannons)])
                               (define cx (vector-ref cv 1))
                               (define cy (vector-ref cv 2))
                               (define cdx (fl- cx px))
                               (define cdy (fl- cy py))
                               (if (fl<= (fl+ (fl* cdx cdx) (fl* cdy cdy)) 42.25)
                                   (let ([other-p?
                                          (for/or ([opv (in-list live-pylons)])
                                            (and (not (eq? opv pv))
                                                 (let ([odx (fl- cx (vector-ref opv 1))]
                                                       [ody (fl- cy (vector-ref opv 2))])
                                                   (fl<= (fl+ (fl* odx odx) (fl* ody ody)) 42.25))))])
                                     (if other-p? 0 1))
                                   0))])
                        (if (>= sole-cnt 2)
                            (let* ([tid (hash-ref pe 'id 0)]
                                   [ehp (exact->inexact (unit-total-hp-and-shield pe))]
                                   [better? (or (not best-id)
                                                (fl< ehp (fl- best-ehp 1.0))
                                                (and (fl<= (flabs (fl- ehp best-ehp)) 1.0)
                                                     (< tid best-id)))])
                              (if better? (values tid ehp) (values best-id best-ehp)))
                            (values best-id best-ehp)))
                      (values best-id best-ehp)))))))
  (define primary-det-id
    (or sole-power-pylon-id
        (and stealth-active?
             (let loop-d ([rem prepped] [best-id #f] [best-ehp +inf.0])
               (if (null? rem)
                   best-id
                   (let* ([v (car rem)]
                          [edet? (vector-ref v 10)])
                     (if (not edet?)
                         (loop-d (cdr rem) best-id best-ehp)
                         (let* ([e0 (vector-ref v 0)]
                                [efly? (vector-ref v 3)]
                                [cv (and (hash? e0) (hash-ref e0 'cloak #f))]
                                [undet? (or (eqv? cv 1) (eq? cv 'cloaked))]
                                [hit? (and (not undet?) (if efly? can-air? can-gnd?))]
                                [dx (fl- (vector-ref v 1) fx)]
                                [dy (fl- (vector-ref v 2) fy)]
                                [d2 (fl+ (fl* dx dx) (fl* dy dy))])
                           (if (and hit? (fl<= d2 484.0) (hash? e0))
                               (let* ([tid (hash-ref e0 'id 0)]
                                      [ehp (exact->inexact (unit-total-hp-and-shield e0))]
                                      [better? (or (not best-id)
                                                   (fl< ehp (fl- best-ehp 1.0))
                                                   (and (fl<= (flabs (fl- ehp best-ehp)) 1.0)
                                                        (< tid best-id)))])
                                 (if better?
                                     (loop-d (cdr rem) tid ehp)
                                     (loop-d (cdr rem) best-id best-ehp)))
                               (loop-d (cdr rem) best-id best-ehp))))))))))
  (let loop ([rem prepped]
             [best-valid #f]
             [best-valid-sc +inf.0]
             [best-any #f]
             [best-any-sc +inf.0])
    (if (null? rem)
        (if best-valid
            (values best-valid #t)
            (values best-any #f))
        (let* ([v (car rem)]
               [e0 (vector-ref v 0)]
               [eflying? (vector-ref v 3)]
               ;; W11-P0-4-rt (`w11-tac-2`): Never unit-target undetected `cloak=1` enemies!
               [undetected-clk?
                (and (hash? e0)
                     (let ([cv (hash-ref e0 'cloak #f)])
                       (or (eqv? cv 1) (eq? cv 'cloaked))))]
               [raw-valid? (and (not undetected-clk?)
                                (if eflying? can-air? can-gnd?))])
          (if (or raw-valid? (not best-valid))
              (let* ([ex (vector-ref v 1)]
                     [ey (vector-ref v 2)]
                     [dx (fl- ex fx)]
                     [dy (fl- ey fy)]
                     [d2 (fl+ (fl* dx dx) (fl* dy dy))]
                     ;; W10-TAC-4: SC2 Sieged Tank 2.0t edge-to-edge min-range deadzone (>=3.25t center-to-center)
                     [valid? (and raw-valid?
                                  (or (not sieged-tank-attacker?)
                                      (fl>= d2 10.5625)))])
                (if (and (not valid?) best-valid)
                    (loop (cdr rem) best-valid best-valid-sc best-any best-any-sc)
                    (let* ([edet? (vector-ref v 10)]
                           [skip-far-det-pull? (and frontline-dps-blocking? (fl> d2 det-reach-r2))]
                           [adj-base (if (and stealth-active? (not (and edet? skip-far-det-pull?)))
                                         (vector-ref v 6)
                                         (vector-ref v 5))]
                           [hp (vector-ref v 4)]
                           [eworker? (vector-ref v 8)]
                           ;; L43-P0-1c + L44-P0-1a (Runby-Only Worker Focus): Raiders prioritize
                           ;; mineral-line workers ONLY in mineral-line runby context!
                           [raider-adj
                            (cond
                              [(and raider-runby-context? eworker? (fl<= d2 196.0))
                               (define base-w-adj -85.0)
                               (cond
                                 [adept-attacker?
                                  (fl+ base-w-adj (fl* 1.15 hp))]
                                 [(and hellion-attacker? (fl<= d2 42.25) (fl> d2 0.01))
                                  (define inv-d (fl/ 1.0 (flsqrt d2)))
                                  (define rvx (fl* dx inv-d))
                                  (define rvy (fl* dy inv-d))
                                  (define aligned-cnt
                                    (for/fold ([cnt 0]) ([ov (in-list prepped)])
                                      (if (and (vector-ref ov 8) (not (eq? ov v)))
                                          (let* ([odx (fl- (vector-ref ov 1) fx)]
                                                 [ody (fl- (vector-ref ov 2) fy)]
                                                 [proj (fl+ (fl* odx rvx) (fl* ody rvy))])
                                            (if (and (fl>= proj 0.0)
                                                     (fl<= proj 5.5)
                                                     (fl<= (flabs (fl- (fl* odx rvy) (fl* ody rvx))) 0.65))
                                                (add1 cnt)
                                                cnt))
                                          cnt)))
                                  (fl- base-w-adj (fl* 18.0 (->fl aligned-cnt)))]
                                 [else base-w-adj])]
                              [else 0.0])]
                           [is-primary-det?
                            (and primary-det-id (hash? e0) (eqv? (hash-ref e0 'id -1) primary-det-id))]
                           [primary-det-adj
                            (cond
                              [skip-far-det-pull? 0.0]
                              [(and is-primary-det? edet?) -140.0]
                              [is-primary-det? -520.0]
                              [else 0.0])]
                           [cliff-air-pen
                            (if (and attacker-ground?
                                     eflying?
                                     (hash? e0)
                                     (eq? (hash-ref e0 'over-unpathable-airspace? #f) #t)
                                     (fl> d2 attacker-cliff-air-lim2))
                                220.0
                                0.0)]
                           [adj (fl+ (fl+ (fl+ (if baneling-attacker? (fl+ adj-base (vector-ref v 7)) adj-base)
                                               raider-adj)
                                          primary-det-adj)
                                     cliff-air-pen)]
                           [cur-best (if valid? best-valid-sc best-any-sc)]
                           [pruned?
                            (and (not (and stealth-active? edet?))
                                 (not is-primary-det?)
                                 (fl< cur-best +inf.0)
                                 (if (fl> d2 focus-r2)
                                     (let ([margin (fl- cur-best (fl+ adj (fl+ 100.0 (fl* 0.02 hp))))])
                                       (or (fl<= margin 0.0)
                                           (fl> (fl* 16.0 d2) (fl* margin margin))))
                                     (let ([margin (fl- cur-best (fl+ adj (fl* 0.05 hp)))])
                                       (or (fl<= margin 0.0)
                                           (fl> (fl* 4.0 d2) (fl* margin margin))))))])
                      (if pruned?
                          (loop (cdr rem) best-valid best-valid-sc best-any best-any-sc)
                          (let* ([e (vector-ref v 0)]
                                 [d (flsqrt d2)]
                                 [sc (fl+ adj
                                          (if (fl<= d focus-r)
                                              (fl+ (fl* 2.0 d) (fl* 0.05 hp))
                                              (fl+ 100.0 (fl+ (fl* 4.0 d) (fl* 0.02 hp)))))])
                            (if valid?
                                (if (fl< sc best-valid-sc)
                                    (loop (cdr rem) e sc best-any best-any-sc)
                                    (loop (cdr rem) best-valid best-valid-sc best-any best-any-sc))
                                (if (fl< sc best-any-sc)
                                    (loop (cdr rem) best-valid best-valid-sc e sc)
                                    (loop (cdr rem) best-valid best-valid-sc best-any best-any-sc))))))))
              (loop (cdr rem) best-valid best-valid-sc best-any best-any-sc))))))

(define (select-target-enemy-for-unit ux uy enemy-units [attacker-type 'marine] [ally-has-stealth? #f]
                                      [carrier-mode 'none] [locust-clear? #f])
  (define baneling-attacker? (eq? attacker-type 'baneling))
  (define prepped (prep-enemy-target-descriptors enemy-units baneling-attacker? carrier-mode locust-clear?))
  (define-values (tgt _valid?)
    (select-target-enemy-from-prepped ux uy prepped attacker-type ally-has-stealth?))
  tgt)
(define-rt-weak-state rt-combat-pred-cache (vector #f #f #f #f #f -9999 #f))
;; W15-P0-2-rt: Symmetry-Agnostic + Dual Ground-BFS Voronoi Territory Partition & Mobile Unit Classifier
(define SC2-MOBILE-RETREATABLE-BASE-SET
  (hasheq 'reaper #t 'hellion #t 'banshee #t 'medivac #t
          'oracle #t 'phoenix #t 'warp-prism #t 'warp-prism-phasing #t
          'adept #t 'mutalisk #t))

(define (unit-medivac-loaded? u)
  (and (hash? u)
       (or (pair? (hash-ref u 'passengers '()))
           (> (safe-nonneg-int (hash-ref u 'cargo-space-taken 0) 0) 0))))

;; `SC2-POWER-SPIKE-UPGRADE-SET` lives in `lib/tactics/operation-controller.rkt` as `OP-POWER-SPIKE-UPGRADE-SET`.

(define (bot-runtime-mobile-retreatable-unit? u #:researched-upgrades [researched-upgs '()] #:small-ling-runby? [small-ling-runby? #f])
  (define ut (fast-canonical-unit-sym (if (symbol? u) u (unit-type-sym u))))
  (or (and (eq? ut 'medivac)
           (if (hash? u) (unit-medivac-loaded? u) #t))
      (and (not (eq? ut 'medivac))
           (hash-has-key? SC2-MOBILE-RETREATABLE-BASE-SET ut))
      (and (eq? ut 'stalker)
           (or (memq 'blink researched-upgs)
               (memq 'blink-tech researched-upgs)
               (memv 87 researched-upgs))
           #t)
      (and (eq? ut 'zergling) (and small-ling-runby? #t))))

(define (l34-eval-bfs-dist bfs x y)
  (cond
    [(not bfs) +inf.0]
    [(procedure? bfs)
     (define d (if (procedure-arity-includes? bfs 3)
                   (bfs x y 2)
                   (bfs x y)))
     (if (and (real? d) (= (- d d) 0) (< d 1e8))
         (if (flonum? d) d (exact->inexact d))
         +inf.0)]
    [else
     (define d (placement:sc2-ground-bfs-dist-at bfs x y 2))
     (if (and (real? d) (= (- d d) 0) (< d 1e8))
         (if (flonum? d) d (exact->inexact d))
         +inf.0)]))

(define (build-territory-info obs ally-bldgs enemy-bldgs bx by ex ey)
  (define fbx (exact->inexact (safe-finite-real bx 32.0)))
  (define fby (exact->inexact (safe-finite-real by 32.0)))
  (define fex (exact->inexact (safe-finite-real ex 140.0)))
  (define fey (exact->inexact (safe-finite-real ey 140.0)))
  (define our-bfs (and (hash? obs) (hash-ref obs 'our-ground-bfs #f)))
  (define enemy-bfs (and (hash? obs) (hash-ref obs 'enemy-ground-bfs #f)))
  (define has-dual-bfs? (and our-bfs enemy-bfs #t))
  (define raw-sym-kind (and (hash? obs) (hash-ref obs 'map-symmetry-kind #f)))
  (define sym-kind
    (or raw-sym-kind
        (let ([mw (and (hash? obs) (hash-ref obs 'map-width #f))]
              [mh (and (hash? obs) (hash-ref obs 'map-height #f))])
          (and (real? mw) (real? mh) (> mw 0) (> mh 0)
               (placement:sc2-detect-map-symmetry
                (cons fbx fby) (cons fex fey) mw mh
                (let ([pads (hash-ref obs 'expansion-candidates '())])
                  (if (list? pads) pads '())))))))
  (define raw-ally-ths
    (for/list ([b (in-list ally-bldgs)]
               #:when (and (hash? b)
                           (or (bitwise-bit-set? (fast-ally-bldg-flags (unit-type-sym b)) 2)
                               (memq (fast-canonical-structure-sym (unit-type-sym b))
                                     '(hatchery lair hive nexus command-center orbital-command planetary-fortress)))
                           (real? (hash-ref b 'x #f))
                           (real? (hash-ref b 'y #f))))
      (define tx (exact->inexact (safe-finite-real (hash-ref b 'x fbx) fbx)))
      (define ty (exact->inexact (safe-finite-real (hash-ref b 'y fby) fby)))
      (vector tx ty (if has-dual-bfs? (l34-eval-bfs-dist our-bfs tx ty) 0.0))))
  (define live-th-recs
    (if (pair? raw-ally-ths)
        raw-ally-ths
        (list (vector fbx fby 0.0))))
  (define raw-enemy-ths
    (for/list ([b (in-list enemy-bldgs)]
               #:when (and (hash? b)
                           (memq (fast-canonical-structure-sym (unit-type-sym b))
                                 '(hatchery lair hive nexus command-center orbital-command planetary-fortress))
                           (real? (hash-ref b 'x #f))
                           (real? (hash-ref b 'y #f))))
      (define tx (exact->inexact (safe-finite-real (hash-ref b 'x fex) fex)))
      (define ty (exact->inexact (safe-finite-real (hash-ref b 'y fey) fey)))
      (vector tx ty (if has-dual-bfs? (l34-eval-bfs-dist enemy-bfs tx ty) 0.0))))
  (define has-enemy-main-rec?
    (for/or ([r (in-list raw-enemy-ths)])
      (fl<= (fast-dist2d (vector-ref r 0) (vector-ref r 1) fex fey) 10.0)))
  (define enemy-th-recs
    (if has-enemy-main-rec?
        raw-enemy-ths
        (cons (vector fex fey 0.0) raw-enemy-ths)))
  (define mid-x (fl* 0.5 (fl+ fbx fex)))
  (define mid-y (fl* 0.5 (fl+ fby fey)))
  (define span-dx (fl- fex fbx))
  (define span-dy (fl- fey fby))
  (define span-len (flmax 1.0 (flsqrt (fl+ (fl* span-dx span-dx) (fl* span-dy span-dy)))))
  (vector our-bfs enemy-bfs has-dual-bfs? sym-kind
          fbx fby fex fey
          live-th-recs enemy-th-recs
          mid-x mid-y (fl/ span-dx span-len) (fl/ span-dy span-len) span-len))

(define (compute-territory-details/info info x y air?)
  (define fx (exact->inexact (safe-finite-real x 0.0)))
  (define fy (exact->inexact (safe-finite-real y 0.0)))
  (define our-bfs (vector-ref info 0))
  (define enemy-bfs (vector-ref info 1))
  (define has-dual-bfs? (vector-ref info 2))
  (define sym-kind (vector-ref info 3))
  (define fbx (vector-ref info 4))
  (define fby (vector-ref info 5))
  (define fex (vector-ref info 6))
  (define fey (vector-ref info 7))
  (define live-th-recs (vector-ref info 8))
  (define enemy-th-recs (vector-ref info 9))
  (define mid-x (vector-ref info 10))
  (define mid-y (vector-ref info 11))
  (define ax-x (vector-ref info 12))
  (define ax-y (vector-ref info 13))
  (define min-eucl-ours
    (for/fold ([best +inf.0]) ([r (in-list live-th-recs)])
      (flmin best (fast-dist2d fx fy (vector-ref r 0) (vector-ref r 1)))))
  (define min-eucl-enemy
    (for/fold ([best +inf.0]) ([r (in-list enemy-th-recs)])
      (flmin best (fast-dist2d fx fy (vector-ref r 0) (vector-ref r 1)))))
  (cond
    [air?
     (values (fl- min-eucl-enemy min-eucl-ours) min-eucl-ours #f)]
    [has-dual-bfs?
     (define d-o0 (l34-eval-bfs-dist our-bfs fx fy))
     (define d-e0 (l34-eval-bfs-dist enemy-bfs fx fy))
     (cond
       [(and (fl< d-o0 1e8) (fl< d-e0 1e8))
        ;; Base-anchored expansion offset for claimed 3rd/4th+ bases with exact
        ;; triangle-inequality cliff guard (`|d_main(p) - d_main(B)| <= dist2d(p, B) + 8.0`)
        ;; so we never cheat across an impassable cliff/wall!
        (define d-o-eff
          (for/fold ([best d-o0]) ([r (in-list live-th-recs)])
            (define db (vector-ref r 2))
            (if (fl< db 1e8)
                (let ([de (fast-dist2d fx fy (vector-ref r 0) (vector-ref r 1))]
                      [dd (flabs (fl- d-o0 db))])
                  (if (fl<= dd (fl+ de 8.0))
                      (flmin best (flmax de dd))
                      best))
                best)))
        (define d-e-eff
          (for/fold ([best d-e0]) ([r (in-list enemy-th-recs)])
            (define db (vector-ref r 2))
            (if (fl< db 1e8)
                (let ([de (fast-dist2d fx fy (vector-ref r 0) (vector-ref r 1))]
                      [dd (flabs (fl- d-e0 db))])
                  (if (fl<= dd (fl+ de 8.0))
                      (flmin best (flmax de dd))
                      best))
                best)))
        ;; W15c (`#443/#446`): Real SC2 main-ramp detours (`eucl=15t, d-o-eff=33t`) are
        ;; walkable own territory, NEVER cliff-blocked! Require `d-o-eff > 46` AND `> eucl + 26`
        ;; so only genuine unpathable cliff chasms (`70-220+` tiles) set `cliff-blocked?`.
        (define cliff-blocked?
          (and (fl> d-o-eff 46.0)
               (fl> d-o-eff (fl+ min-eucl-ours 26.0))))
        (values (fl- d-e-eff d-o-eff) d-o-eff cliff-blocked?)]
       [else
        (compute-territory-details/info
         (vector #f #f #f sym-kind fbx fby fex fey live-th-recs enemy-th-recs
                 mid-x mid-y ax-x ax-y (vector-ref info 14))
         fx fy #f)])]
    [else
     (define voronoi-m (fl- min-eucl-enemy min-eucl-ours))
     (define multi-base-override?
       (and (or (> (length live-th-recs) 1) (> (length enemy-th-recs) 1))
            (or (fl<= min-eucl-ours 28.0) (fl<= min-eucl-enemy 28.0))))
     (define margin
       (if multi-base-override?
           voronoi-m
           (case sym-kind
             [(mirror-horizontal)
              (fl* 2.0 (if (fl< fbx fex) (fl- mid-x fx) (fl- fx mid-x)))]
             [(mirror-vertical)
              (fl* 2.0 (if (fl< fby fey) (fl- mid-y fy) (fl- fy mid-y)))]
             [(mirror-diagonal-main mirror-diagonal-anti)
              (fl* 2.0 (fl+ (fl* (fl- mid-x fx) ax-x) (fl* (fl- mid-y fy) ax-y)))]
             [else voronoi-m])))
     (values margin min-eucl-ours #f)]))

(define (classify-territory-zone margin d-o-eff cliff-blocked?)
  (cond
    [(or (fl>= margin 6.0)
         (and (not cliff-blocked?) (fl<= d-o-eff 28.0)))
     'own-territory]
    [(fl>= margin -8.0)
     'contested-frontline]
    [else
     'deep-enemy-territory]))

(define (bot-runtime-point-territory-margin obs x y #:air? [air? #f])
  (define ally-b (let ([v (hash-ref obs 'ally-buildings '())]) (if (list? v) v '())))
  (define enemy-b (let ([v (hash-ref obs 'enemy-buildings '())]) (if (list? v) v '())))
  (define info (build-territory-info obs ally-b enemy-b
                                     (hash-ref obs 'base-x 32.0) (hash-ref obs 'base-y 32.0)
                                     (hash-ref obs 'enemy-x 140.0) (hash-ref obs 'enemy-y 140.0)))
  (define-values (m _do _cb) (compute-territory-details/info info x y air?))
  m)

(define (bot-runtime-point-territory-zone obs x y #:air? [air? #f])
  (define ally-b (let ([v (hash-ref obs 'ally-buildings '())]) (if (list? v) v '())))
  (define enemy-b (let ([v (hash-ref obs 'enemy-buildings '())]) (if (list? v) v '())))
  (define info (build-territory-info obs ally-b enemy-b
                                     (hash-ref obs 'base-x 32.0) (hash-ref obs 'base-y 32.0)
                                     (hash-ref obs 'enemy-x 140.0) (hash-ref obs 'enemy-y 140.0)))
  (define-values (m d-o cb) (compute-territory-details/info info x y air?))
  (classify-territory-zone m d-o cb))

;; Clean-sheet v2 engine is the sole runtime engine (legacy monolith deleted).
(define (mothman-engine-v2-mode? [_raw-obs #f])
  #t)

(define V2-BUILD-SYM-BY-ABILITY
  (make-immutable-hasheqv
   '((1152 . hatchery) (1155 . spawning-pool) (1156 . evolution-chamber)
     (1157 . hydralisk-den) (1158 . spire) (1159 . ultralisk-cavern)
     (1160 . infestation-pit) (1161 . nydus-network) (1162 . baneling-nest)
     (1163 . lurker-den) (1165 . roach-warren) (1166 . spine-crawler)
     (1167 . spore-crawler) (1768 . nydus-worm) (1154 . extractor)
     (318 . command-center) (319 . supply-depot) (320 . refinery)
     (321 . barracks) (322 . engineering-bay) (323 . missile-turret)
     (324 . bunker) (326 . sensor-tower) (327 . ghost-academy)
     (328 . factory) (329 . starport) (331 . armory) (333 . fusion-core)
     (880 . nexus) (881 . pylon) (882 . assimilator) (883 . gateway)
     (884 . forge) (885 . fleet-beacon) (886 . twilight-council)
     (887 . photon-cannon) (889 . stargate) (890 . templar-archive)
     (891 . dark-shrine) (892 . robotics-bay) (893 . robotics-facility)
     (894 . cybernetics-core) (895 . shield-battery))))

(define V2-TRAIN-SYM-BY-ABILITY
  (make-immutable-hasheqv
   '((1342 . drone) (1343 . zergling) (1344 . overlord) (1345 . hydralisk)
     (1346 . mutalisk) (1348 . ultralisk) (1351 . roach) (1352 . infestor)
     (1353 . corruptor) (1354 . viper) (1356 . swarm-host) (1632 . queen)
     (524 . scv) (560 . marine) (561 . reaper) (562 . ghost) (563 . marauder)
     (591 . siege-tank) (594 . thor) (595 . hellion) (596 . hellbat)
     (597 . cyclone) (614 . widow-mine) (620 . medivac) (621 . banshee)
     (622 . raven) (623 . battlecruiser) (624 . viking) (626 . liberator)
     (1006 . probe) (916 . zealot) (917 . stalker) (919 . high-templar)
     (920 . dark-templar) (921 . sentry) (922 . adept) (976 . warp-prism)
     (977 . observer) (978 . colossus) (979 . immortal) (994 . disruptor)
     (946 . phoenix) (948 . carrier) (950 . void-ray) (954 . oracle)
     (955 . tempest) (110 . mothership))))

(define V2-WARP-SYM-BY-ABILITY
  (make-immutable-hasheqv
   '((1413 . zealot) (1414 . stalker) (1416 . high-templar)
     (1417 . dark-templar) (1418 . sentry) (1419 . adept))))

(define V2-ADDON-SYM-BY-ABILITY
  (make-immutable-hasheqv
   '((3682 . tech-lab) (3683 . reactor)
     (421 . barracks-techlab) (422 . barracks-reactor)
     (454 . factory-techlab) (455 . factory-reactor)
     (487 . starport-techlab) (488 . starport-reactor))))

(define V2-MORPH-SYM-BY-ABILITY
  (make-immutable-hasheqv
   '((4121 . baneling) (2330 . ravager) (2332 . lurker) (1372 . brood-lord)
     (1448 . overseer) (2708 . overlord-transport)
     (1216 . lair) (1218 . hive) (1220 . greater-spire)
     (1450 . planetary-fortress) (1516 . orbital-command)
     (1518 . warp-gate) (1520 . gateway))))

(define V2-RESEARCH-SYM-BY-ABILITY
  (make-immutable-hasheqv
   '((1253 . zergling-movementspeed) (1252 . zergling-attackspeed)
     (216 . glial-reconstitution) (217 . tunneling-claws)
     (1482 . centrifugal-hooks) (1282 . grooved-spines)
     (1283 . muscular-augments) (1284 . hydralisk-frenzy)
     (3709 . adaptive-talons) (3710 . lurker-range)
     (265 . chitinous-plating) (263 . anabolic-synthesis)
     (1225 . burrow) (1223 . pneumatized-carapace) (1455 . neural-parasite)
     (1186 . zerg-melee-weapons-1) (1187 . zerg-melee-weapons-2) (1188 . zerg-melee-weapons-3)
     (1192 . zerg-missile-weapons-1) (1193 . zerg-missile-weapons-2) (1194 . zerg-missile-weapons-3)
     (1189 . zerg-ground-armor-1) (1190 . zerg-ground-armor-2) (1191 . zerg-ground-armor-3)
     (1312 . zerg-flyer-weapons-1) (1313 . zerg-flyer-weapons-2) (1314 . zerg-flyer-weapons-3)
     (1315 . zerg-flyer-armor-1) (1316 . zerg-flyer-armor-2) (1317 . zerg-flyer-armor-3)
     (730 . stimpack) (731 . combat-shield) (732 . concussive-shells)
     (761 . infernal-preigniter) (764 . drilling-claws)
     (765 . lock-on-range) (766 . smart-servos)
     (769 . cyclone-lock-on-damage) (770 . hurricane-thrusters)
     (650 . hi-sec-auto-tracking) (790 . banshee-cloak)
     (799 . hyperflight-rotors) (807 . interference-matrix)
     (1533 . advanced-ballistics) (1535 . caduceus-reactor)
     (820 . personal-cloaking) (1532 . weapon-refit)
     (652 . terran-infantry-weapons-1) (653 . terran-infantry-weapons-2) (654 . terran-infantry-weapons-3)
     (656 . terran-infantry-armor-1) (657 . terran-infantry-armor-2) (658 . terran-infantry-armor-3)
     (855 . terran-vehicle-weapons-1) (856 . terran-vehicle-weapons-2) (857 . terran-vehicle-weapons-3)
     (864 . terran-vehicle-plating-1) (865 . terran-vehicle-plating-2) (866 . terran-vehicle-plating-3)
     (861 . terran-ship-weapons-1) (862 . terran-ship-weapons-2) (863 . terran-ship-weapons-3)
     (1568 . warp-gate-research) (1571 . hallucination)
     (1592 . charge) (1593 . blink) (1594 . resonating-glaives)
     (1126 . psi-storm) (2720 . shadow-stride) (1097 . extended-thermal-lance)
     (1093 . gravitic-booster) (1094 . gravitic-drive)
     (46 . anion-pulse-crystals) (48 . flux-vanes) (49 . tectonic-destabilizers)
     (1062 . protoss-ground-weapons-1) (1063 . protoss-ground-weapons-2) (1064 . protoss-ground-weapons-3)
     (1065 . protoss-ground-armor-1) (1066 . protoss-ground-armor-2) (1067 . protoss-ground-armor-3)
     (1068 . protoss-shields-1) (1069 . protoss-shields-2) (1070 . protoss-shields-3)
     (1562 . protoss-air-weapons-1) (1563 . protoss-air-weapons-2) (1564 . protoss-air-weapons-3)
     (1565 . protoss-air-armor-1) (1566 . protoss-air-armor-2) (1567 . protoss-air-armor-3))))

(define V2-SELF-SPELL-BY-ABILITY
  (make-immutable-hasheqv
   '((3675 . stimpack) (380 . stim-marine) (253 . stim-marauder)
     (76 . guardian-shield) (181 . spawn-changeling)
     (146 . hallucination-archon) (148 . hallucination-colossus)
     (150 . hallucination-high-templar) (152 . hallucination-immortal)
     (154 . hallucination-phoenix) (156 . hallucination-probe)
     (158 . hallucination-stalker) (160 . hallucination-void-ray)
     (162 . hallucination-warp-prism) (164 . hallucination-zealot)
     (2114 . hallucination-oracle) (2389 . hallucination-disruptor)
     (2391 . hallucination-adept)
     (3661 . burrow-down) (3662 . burrow-up)
     (2095 . burrow-widow-mine) (2097 . unburrow-widow-mine)
     (2108 . burrow-lurker) (2110 . unburrow-lurker)
     (388 . siege-mode) (390 . unsiege-mode)
     (392 . cloak-banshee) (393 . decloak-banshee)
     (382 . cloak-ghost) (383 . decloak-ghost)
     (2116 . medivac-boost)
     (403 . morph-viking-assault) (405 . morph-viking-fighter)
     (2560 . morph-liberator-aa)
     (2362 . morph-thor-high-impact) (2364 . morph-thor-explosive)
     (1998 . morph-hellbat) (1978 . morph-hellion)
     (556 . morph-supply-depot-lower) (558 . morph-supply-depot-raise)
     (2328 . immortal-barrier) (2393 . prismatic-alignment)
     (2375 . pulsar-beam) (2376 . pulsar-beam-off)
     (1042 . build-interceptors) (32 . salvage) (3679 . lift)
     (1528 . morph-warp-prism-phasing) (1530 . morph-warp-prism-transport)
     (3739 . morph-observer-mode) (3741 . morph-observer-siege-mode)
     (3743 . morph-oversight-mode) (3745 . morph-overseer-mode)
     (1692 . overlord-generate-creep) (4109 . hydralisk-frenzy)
     (42 . baneling-explode) (408 . bunker-unload)
     (1438 . nydus-unload) (2371 . nydus-worm-unload)
     (1725 . spine-crawler-uproot) (1727 . spore-crawler-uproot)
     (3681 . uproot) (314 . cancel-build)
     (2594 . cancel-adept-phase-shift) (2596 . cancel-adept-shade))))

(define V2-POINT-SPELL-BY-ABILITY
  (make-immutable-hasheqv
   '((1628 . emp-round) (1036 . psi-storm) (1526 . force-field)
     (3687 . blink) (1442 . blink-stalker) (2700 . shadow-stride)
     (2544 . adept-phase-shift) (2346 . purification-nova)
     (2146 . oracle-revelation) (2505 . stasis-ward)
     (2244 . time-warp) (3757 . mass-recall) (142 . mothership-mass-recall)
     (74 . fungal-growth) (4111 . microbial-shroud)
     (2338 . corrosive-bile) (2063 . blinding-cloud)
     (2704 . spawn-locusts) (2387 . locust-swoop)
     (1694 . spawn-creep-tumor) (1733 . spread-creep-tumor) (3691 . build-creep-tumor)
     (1729 . spine-crawler-root) (1731 . spore-crawler-root) (3680 . root)
     (399 . scanner-sweep) (2358 . tactical-jump)
     (2588 . kd8-charge) (1764 . auto-turret)
     (2558 . morph-liberator-ag) (1622 . nuke-calldown)
     (3678 . land) (3669 . unload-all-at)
     (396 . medivac-unload-all-at) (913 . warp-prism-unload-all-at)
     (1408 . overlord-unload-all-at))))

(define V2-UNIT-SPELL-BY-ABILITY
  (make-immutable-hasheqv
   '((251 . inject-larva) (1664 . transfusion) (249 . neural-parasite)
     (2067 . abduct) (2542 . parasitic-bomb) (2073 . viper-consume)
     (1825 . contaminate) (2324 . caustic-spray)
     (171 . calldown-mule) (255 . supply-drop)
     (386 . heal) (3685 . repair)
     (407 . bunker-load) (1437 . nydus-load) (2370 . nydus-worm-load)
     (2714 . steady-targeting) (401 . yamato-cannon)
     (3747 . interference-matrix) (3753 . anti-armor-missile)
     (2350 . lock-on) (2099 . widow-mine-attack)
     (3755 . chrono-boost) (4107 . battery-overcharge)
     (4126 . energy-recharge) (4113 . shield-battery-recharge)
     (140 . feedback) (173 . graviton-beam) (1 . smart)))) ; physics: AbilityId.SMART = 1

;; Projects Layer 4.5 `fairplay-step-result` to canonical `TypedBotAction` S-expressions for
;; offline unit tests and telemetry (live wire serializes `fairplay-step-result` 1:1).
(define (fairplay-step-result->bot-sexps fp-res)
  (define cam (fp2:fairplay-step-result-wire-camera-action fp-res))
  (define cam-acts
    (if (fp2:fairplay-camera-move? cam)
        (list (list 'camera-focus
                    (fp2:fairplay-camera-move-cam-x cam)
                    (fp2:fairplay-camera-move-cam-y cam)))
        '()))
  (define unit-acts-rev '())
  (for ([cmd (in-list (fp2:fairplay-step-result-wire-unit-commands fp-res))])
    (define ab-id (fp2:fairplay-unit-cmd-ability-id cmd))
    (define kind (fp2:fairplay-unit-cmd-target-kind cmd))
    (define tags (fp2:fairplay-unit-cmd-unit-tags cmd))
    (define tx (fp2:fairplay-unit-cmd-target-x cmd))
    (define ty (fp2:fairplay-unit-cmd-target-y cmd))
    (define ttag (fp2:fairplay-unit-cmd-target-unit-tag cmd))
    (cond
      [(and (= ab-id 23) (eq? kind 'point)) ; physics: SC2 ATTACK point
       (for ([u (in-list tags)])
         (set! unit-acts-rev (cons (list 'attack-pos u tx ty) unit-acts-rev)))]
      [(and (= ab-id 23) (eq? kind 'unit)) ; physics: SC2 ATTACK unit
       (for ([u (in-list tags)])
         (set! unit-acts-rev (cons (list 'attack-unit u ttag) unit-acts-rev)))]
      [(= ab-id 16) ; physics: SC2 MOVE
       (for ([u (in-list tags)])
         (set! unit-acts-rev (cons (list 'move u tx ty) unit-acts-rev)))]
      [(= ab-id 17) ; physics: SC2 PATROL
       (for ([u (in-list tags)])
         (set! unit-acts-rev (cons (list 'patrol u tx ty) unit-acts-rev)))]
      [(= ab-id 18) ; physics: SC2 HOLD_POSITION
       (for ([u (in-list tags)])
         (set! unit-acts-rev (cons (list 'hold-position u) unit-acts-rev)))]
      [(= ab-id 3666) ; physics: SC2 HARVEST_GATHER
       (unless (fp2:fairplay-unit-cmd-queue? cmd)
         (for ([u (in-list tags)])
           (set! unit-acts-rev (cons (list 'harvest-mineral u ttag) unit-acts-rev))))]
      [(= ab-id 3690) ; physics: SC2 RALLY_WORKERS (valid telemetry-head in parse-bot-action-sexp)
       (for ([u (in-list tags)])
         (set! unit-acts-rev (cons (list 'noop 'rally-workers u ttag) unit-acts-rev)))]
      [(= ab-id 3668) ; physics: SC2 LOAD transport
       (when (and (> ttag 0) (pair? tags))
         (set! unit-acts-rev (cons (list 'noop 'load-transport (car tags) ttag) unit-acts-rev)))]
      [(= ab-id 1766) ; physics: SC2 MORPH_ARCHON (exact 2 Templar tags)
       (when (= (length tags) 2)
         (set! unit-acts-rev (cons (list 'morph tags 'archon) unit-acts-rev)))]
      [(hash-ref V2-BUILD-SYM-BY-ABILITY ab-id #f)
       => (lambda (bsym)
            (if (memq bsym '(hatchery command-center nexus))
                (set! unit-acts-rev (cons (list 'expand bsym tx ty) unit-acts-rev))
                (set! unit-acts-rev (cons (list 'build bsym tx ty) unit-acts-rev))))]
      [(hash-ref V2-ADDON-SYM-BY-ABILITY ab-id #f)
       => (lambda (asym)
            (set! unit-acts-rev (cons (list 'build asym tx ty) unit-acts-rev)))]
      [(hash-ref V2-WARP-SYM-BY-ABILITY ab-id #f)
       => (lambda (wsym)
            (for ([u (in-list tags)])
              (set! unit-acts-rev (cons (list 'warp-in u wsym tx ty) unit-acts-rev))))]
      [(hash-ref V2-TRAIN-SYM-BY-ABILITY ab-id #f)
       => (lambda (tsym)
            (for ([u (in-list tags)])
              (set! unit-acts-rev (cons (list 'train-unit u tsym) unit-acts-rev))))]
      [(hash-ref V2-MORPH-SYM-BY-ABILITY ab-id #f)
       => (lambda (msym)
            (for ([u (in-list tags)])
              (set! unit-acts-rev (cons (list 'morph u msym) unit-acts-rev))))]
      [(hash-ref V2-RESEARCH-SYM-BY-ABILITY ab-id #f)
       => (lambda (rsym)
            (set! unit-acts-rev (cons (list 'research rsym) unit-acts-rev)))]
      [(and (eq? kind 'point) (hash-ref V2-POINT-SPELL-BY-ABILITY ab-id #f))
       => (lambda (ssym)
            (for ([u (in-list tags)])
              (set! unit-acts-rev (cons (list 'cast-spell u ssym tx ty) unit-acts-rev))))]
      [(and (eq? kind 'unit) (> ttag 0) (hash-ref V2-UNIT-SPELL-BY-ABILITY ab-id #f))
       => (lambda (ssym)
            (for ([u (in-list tags)])
              (set! unit-acts-rev (cons (list 'cast-spell u ssym ttag) unit-acts-rev))))]
      [(hash-ref V2-SELF-SPELL-BY-ABILITY ab-id #f)
       => (lambda (ssym)
            (for ([u (in-list tags)])
              (set! unit-acts-rev (cons (list 'cast-spell u ssym) unit-acts-rev))))]
      [else
       (set! unit-acts-rev
             (cons (list 'noop ab-id tags kind tx ty ttag) unit-acts-rev))]))
  (append cam-acts (reverse unit-acts-rev)))

(define V2-SQUAD-CG-SLOTS
  (hasheq 'main-army 1 ; governor-param: CG 1 main combat squad
          'harass-prong-a 2 ; governor-param: CG 2 primary harass squad
          'harass-prong-b 2 ; governor-param: CG 2 shared harass slot (zero CG 0 collision)
          'reinforce-staging 0 ; governor-param: CG 0 dedicated collision-free reinforce staging
          'home-defense 3 ; governor-param: CG 3 home defense squad
          'casters 6 ; governor-param: CG 6 dedicated primary casters
          'caster-core 6 ; governor-param: CG 6 dedicated primary casters alias
          'detectors-support 7 ; governor-param: CG 7 dedicated detectors and siege support
          'siege-line 7 ; governor-param: CG 7 dedicated siege support alias
          'recon-scout 9 ; governor-param: CG 9 continuous recon and map spotters
          'worker-scout 9)) ; governor-param: CG 9 worker scout alias

;; Computes initial camera `(cx, cy)` on first tick or after rewind / arena reset:
;;   1. Centroid of owned combat units (so mid-fight unit tests fixate immediately on tick 1)
;;   2. First owned TownHall
;;   3. Centroid of owned workers
;;   4. `(base-x, base-y)` fallback
(define (v2-compute-initial-camera-xy step-fp base-x base-y)
  (define combat-us (if (frame-perception? step-fp) (frame-perception-ally-combat-units step-fp) '()))
  (define ths (if (frame-perception? step-fp) (frame-perception-ally-ths step-fp) '()))
  (define ws (if (frame-perception? step-fp) (frame-perception-ally-workers step-fp) '()))
  (define (mean-xy recs)
    (define n (length recs))
    (if (zero? n)
        (values (exact->inexact base-x) (exact->inexact base-y))
        (values (/ (for/sum ([r (in-list recs)]) (exact->inexact (hash-ref r 'x base-x)))
                   (exact->inexact n))
                (/ (for/sum ([r (in-list recs)]) (exact->inexact (hash-ref r 'y base-y)))
                   (exact->inexact n)))))
  (cond
    [(pair? combat-us) (mean-xy combat-us)]
    [(pair? ths)
     (define th0 (car ths))
     (values (exact->inexact (hash-ref th0 'x base-x))
             (exact->inexact (hash-ref th0 'y base-y)))]
    [(pair? ws) (mean-xy ws)]
    [else (values (exact->inexact base-x) (exact->inexact base-y))]))

(define (rt-zero-econ-last-stand? rt)
  (and (live-bot-runtime? rt)
       (eq? (hash-ref (rt-l2-scratch rt) 'zero-econ-last-stand? #f) #t)))

(define (v2-unit-hallucination? u)
  (and (hash? u)
       (or (eq? (hash-ref u 'is-hallucination #f) #t)
           (eq? (hash-ref u 'hallucination? #f) #t)
           (eq? (hash-ref u 'hallucination #f) #t))))

(define (v2-visible-hostile-threat-at? x y enemy-units enemy-bldgs radius)
  (or (ormap (lambda (e)
               (and (hash? e)
                    (not (eq? (hash-ref e 'snapshot? #f) #t))
                    (not (v2-unit-hallucination? e))
                    (combat-unit-record? e #t)
                    (<= (fast-dist2d x y
                                     (exact->inexact (hash-ref e 'x 9999.0)) ; physics: off-map sentinel
                                     (exact->inexact (hash-ref e 'y 9999.0))) ; physics: off-map sentinel
                        radius)))
             enemy-units)
      (ormap (lambda (eb)
               (and (hash? eb)
                    (not (eq? (hash-ref eb 'snapshot? #f) #t))
                    (>= (exact->inexact (hash-ref eb 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS)
                    (memq (fast-canonical-structure-sym (unit-type-sym eb))
                          '(photon-cannon bunker spine-crawler spore-crawler missile-turret planetary-fortress))
                    (<= (fast-dist2d x y
                                     (exact->inexact (hash-ref eb 'x 9999.0)) ; physics: off-map sentinel
                                     (exact->inexact (hash-ref eb 'y 9999.0))) ; physics: off-map sentinel
                        radius)))
             enemy-bldgs)))

(define (hallucination-recon-scout-unit? u enemy-units [enemy-bldgs '()])
  (and (v2-unit-hallucination? u)
       (let ([usym (fast-canonical-unit-sym (unit-type-sym u))])
         (cond
           [(memq usym '(phoenix oracle void-ray)) #t]
           [(memq usym '(probe stalker))
            (define ux (exact->inexact (hash-ref u 'x 0.0)))
            (define uy (exact->inexact (hash-ref u 'y 0.0)))
            (not (v2-visible-hostile-threat-at? ux uy enemy-units enemy-bldgs 18.0))] ; physics: 18.0t out-of-combat scout radius
           [else #f]))))

(define (prepare-ally-units-for-tactics ally-units enemy-units
                                        [enemy-bldgs '()]
                                        [excluded-tag-set (seteqv)])
  (reverse
   (for/fold ([acc '()]) ([u (in-list ally-units)])
     (cond
       [(not (hash? u)) acc]
       [(set-member? excluded-tag-set (hash-ref u 'id 0)) acc] ; physics: 0 null tag
       [(v2-unit-hallucination? u)
        (define usym (fast-canonical-unit-sym (unit-type-sym u)))
        (if (hallucination-recon-scout-unit? u enemy-units enemy-bldgs)
            (cons (cond
                    [(eq? usym 'probe)
                     (hash-set* u 'type 'stalker 'is-hallucination #t 'hallucination? #t)]
                    [(eq? usym 'oracle)
                     (hash-set* u 'energy 0.0 'is-hallucination #t 'hallucination? #t)] ; physics: 0e hallucinated Oracle scout
                    [else u])
                  acc)
            (if (eq? usym 'probe)
                acc
                (cons (hash-set* u 'is-hallucination #f 'hallucination? #f 'hallucination #f 'energy 0.0) ; physics: 0e tank hallucination
                      acc)))]
       [else (cons u acc)]))))

(struct nexus-recall-decision
  (nexus-tag target-x target-y mode captured-tags captured-supply captured-value)
  #:transparent)

(define (v2-unit-combat-supply u)
  (define explicit-s (hash-ref u 'supply #f))
  (cond
    [(and (real? explicit-s) (> explicit-s 0)) (exact->inexact explicit-s)]
    [else
     (define usym (fast-canonical-unit-sym (unit-type-sym u)))
     (cond
       [(eq? usym 'archon) 4.0] ; sc2-constant: Archon = 4 supply
       [(memq usym '(zergling baneling)) 0.5] ; sc2-constant: 0.5 supply per zergling/baneling
       [else
        (define nd (lookup-sc2-tech-node usym))
        (if nd
            (/ (exact->inexact (sc2-tech-node-supply-cost nd))
               (exact->inexact (max 1 (sc2-unit-spawn-count usym))))
            2.0)])])) ; physics: 2.0 fallback combat supply

(define (v2-unit-combat-val u)
  (define explicit-v (hash-ref u 'value #f))
  (cond
    [(and (real? explicit-v) (> explicit-v 0)) (exact->inexact explicit-v)]
    [else
     (define usym (fast-canonical-unit-sym (unit-type-sym u)))
     (define cp (sc2-unit-total-cost-pair usym '(100 . 0)))
     (max 25.0 (+ (exact->inexact (car cp)) (exact->inexact (cdr cp))))])) ; sc2-constant: min + gas resource value

(define (v2-unit-sc2-radius u)
  (define explicit-r (hash-ref u 'radius #f))
  (if (and (real? explicit-r) (> explicit-r 0.0))
      (exact->inexact explicit-r)
      (case (fast-canonical-unit-sym (unit-type-sym u))
        [(archon) 1.0] ; sc2-constant: Archon 1.0t radius
        [(colossus immortal stalker) 0.625] ; sc2-constant: medium-large Protoss hull radius
        [(high-templar dark-templar) 0.375] ; sc2-constant: Templar hull radius
        [else 0.5]))) ; sc2-constant: 0.5t standard unit radius

(define (filter-intents-by-recall-stun intents stun-ht loop)
  (cond
    [(or (not (hash? stun-ht)) (zero? (hash-count stun-ht))) intents]
    [else
     (for ([k (in-list (hash-keys stun-ht))])
       (when (<= (hash-ref stun-ht k -1) loop)
         (hash-remove! stun-ht k)))
     (if (zero? (hash-count stun-ht))
         intents
         (filter-map
          (lambda (ic)
            (if (= (fp2:intent-cmd-ability-id ic) 3757) ; physics: 3757 = EFFECT_MASSRECALL_NEXUS
                ic
                (let ([rem (filter (lambda (t) (>= loop (hash-ref stun-ht t -1)))
                                   (fp2:intent-cmd-unit-tags ic))])
                  (and (pair? rem)
                       (struct-copy fp2:intent-cmd ic [unit-tags rem])))))
          intents))]))

(define (v2-enemy-combat-power-within cx cy enemy-units enemy-bldgs radius)
  (+ (for/sum ([e (in-list enemy-units)]
               #:when (and (hash? e)
                           (not (eq? (hash-ref e 'snapshot? #f) #t))
                           (not (v2-unit-hallucination? e))
                           (combat-unit-record? e #t)
                           (<= (fast-dist2d cx cy
                                            (exact->inexact (hash-ref e 'x 9999.0)) ; physics: off-map sentinel
                                            (exact->inexact (hash-ref e 'y 9999.0))) ; physics: off-map sentinel
                               radius)))
       (v2-unit-combat-val e))
     (for/sum ([eb (in-list enemy-bldgs)]
               #:when (and (hash? eb)
                           (not (eq? (hash-ref eb 'snapshot? #f) #t))
                           (>= (exact->inexact (hash-ref eb 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS)
                           (memq (fast-canonical-structure-sym (unit-type-sym eb))
                                 '(photon-cannon bunker spine-crawler planetary-fortress))
                           (<= (fast-dist2d cx cy
                                            (exact->inexact (hash-ref eb 'x 9999.0)) ; physics: off-map sentinel
                                            (exact->inexact (hash-ref eb 'y 9999.0))) ; physics: off-map sentinel
                               radius)))
       (if (eq? (fast-canonical-structure-sym (unit-type-sym eb)) 'planetary-fortress) 550.0 150.0)))) ; sc2-constant: PF/static-def value

(define (v2-select-recall-2p5-disc main-units nova-pts)
  (for/fold ([best-tx #f] [best-ty #f] [best-tags '()] [best-sup 0.0] [best-val -1.0])
            ([u (in-list main-units)])
    (define ux (exact->inexact (hash-ref u 'x 0.0)))
    (define uy (exact->inexact (hash-ref u 'y 0.0)))
    (if (ormap (lambda (np) (<= (fast-dist2d ux uy (car np) (cdr np)) 14.0)) nova-pts) ; physics: 14.0t active Nova guard
        (values best-tx best-ty best-tags best-sup best-val)
        (let-values ([(ctags csup cval)
                      (for/fold ([ts '()] [ss 0.0] [vs 0.0]) ([a (in-list main-units)])
                        (define ax (exact->inexact (hash-ref a 'x 0.0)))
                        (define ay (exact->inexact (hash-ref a 'y 0.0)))
                        (define arad (v2-unit-sc2-radius a))
                        (if (<= (fast-dist2d ux uy ax ay) (+ 2.5 arad)) ; sc2-constant: 2.5t Nexus Mass Recall radius
                            (values (cons (hash-ref a 'id 0) ts)
                                    (+ ss (v2-unit-combat-supply a))
                                    (+ vs (v2-unit-combat-val a)))
                            (values ts ss vs)))])
          (if (and (>= csup 8.0) (> cval best-val)) ; physics: >=8.0 captured supply recall floor
              (values ux uy (reverse ctags) csup cval)
              (values best-tx best-ty best-tags best-sup best-val))))))

(define (v2-undetected-dark-templar? u enemy-units enemy-bldgs)
  (and (eq? (fast-canonical-unit-sym (unit-type-sym u)) 'dark-templar)
       (let ([ux (exact->inexact (hash-ref u 'x 0.0))]
             [uy (exact->inexact (hash-ref u 'y 0.0))])
         (not (or (ormap (lambda (e)
                           (and (hash? e)
                                (not (eq? (hash-ref e 'snapshot? #f) #t))
                                (not (v2-unit-hallucination? e))
                                (memq (fast-canonical-unit-sym (unit-type-sym e))
                                      '(observer observer-siege-mode raven overseer overseer-siege-mode))
                                (<= (fast-dist2d ux uy
                                                 (exact->inexact (hash-ref e 'x 9999.0))
                                                 (exact->inexact (hash-ref e 'y 9999.0)))
                                    24.0))) ; physics: 24.0t enemy mobile detector horizon
                         enemy-units)
                  (ormap (lambda (eb)
                           (and (hash? eb)
                                (>= (exact->inexact (hash-ref eb 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS)
                                (memq (fast-canonical-structure-sym (unit-type-sym eb))
                                      '(photon-cannon missile-turret spore-crawler))
                                (<= (fast-dist2d ux uy
                                                 (exact->inexact (hash-ref eb 'x 9999.0))
                                                 (exact->inexact (hash-ref eb 'y 9999.0)))
                                    24.0))) ; physics: 24.0t enemy static detector horizon
                         enemy-bldgs))))))

(define (v2-select-safe-home-recall-nexus ready-nxs bound-cg4-tags base-x base-y nat-x nat-y enemy-units enemy-bldgs)
  (define (nx-zero-enemies-16t? nxx nxy)
    (and (not (ormap (lambda (e)
                       (and (hash? e)
                            (not (eq? (hash-ref e 'snapshot? #f) #t))
                            (not (v2-unit-hallucination? e))
                            (not (memq (fast-canonical-unit-sym (unit-type-sym e))
                                       '(larva egg cocoon adept-phase-shift changeling changeling-zealot
                                         changeling-marine changeling-marine-shield changeling-zergling changeling-zergling-wings)))
                            (<= (fast-dist2d nxx nxy
                                             (exact->inexact (hash-ref e 'x 9999.0))
                                             (exact->inexact (hash-ref e 'y 9999.0)))
                                16.0))) ; physics: 16.0t safe Recall arrival Nexus perimeter
                     enemy-units))
         (not (ormap (lambda (eb)
                       (and (hash? eb)
                            (not (eq? (hash-ref eb 'snapshot? #f) #t))
                            (<= (fast-dist2d nxx nxy
                                             (exact->inexact (hash-ref eb 'x 9999.0))
                                             (exact->inexact (hash-ref eb 'y 9999.0)))
                                16.0))) ; physics: 16.0t safe Recall arrival Nexus perimeter
                     enemy-bldgs))))
  (define home-cands
    (filter (lambda (b)
              (define bid (hash-ref b 'id 0)) ; physics: 0 null tag
              (define bx (exact->inexact (hash-ref b 'x base-x)))
              (define by (exact->inexact (hash-ref b 'y base-y)))
              (and (list? bound-cg4-tags)
                   (memv bid bound-cg4-tags)
                   (>= (exact->inexact (safe-finite-real (hash-ref b 'energy 0.0) 0.0)) 50.0) ; sc2-constant: 50e Mass Recall
                   (or (<= (fast-dist2d bx by base-x base-y) 32.0) ; physics: 32.0t Main/Natural home cluster
                       (<= (fast-dist2d bx by nat-x nat-y) 24.0)) ; physics: 24.0t Natural home cluster
                   (nx-zero-enemies-16t? bx by)))
            ready-nxs))
  (and (pair? home-cands)
       (argmin (lambda (b)
                 (fast-dist2d base-x base-y
                              (exact->inexact (hash-ref b 'x base-x))
                              (exact->inexact (hash-ref b 'y base-y))))
               home-cands)))

(define (v2-home-crisis-recall-due? ready-nxs main-units mcx mcy base-x base-y nat-x nat-y
                                    ally-units ally-bldgs enemy-units enemy-bldgs)
  (and (> (fast-dist2d mcx mcy base-x base-y) 45.0) ; physics: >45.0t deep expeditionary separation
       (not (ormap (lambda (eb)
                     (and (hash? eb)
                          (not (eq? (hash-ref eb 'snapshot? #f) #t))
                          (memq (fast-canonical-structure-sym (unit-type-sym eb))
                                '(nexus command-center orbital-command planetary-fortress hatchery lair hive))
                          (let ([ebx (exact->inexact (hash-ref eb 'x 9999.0))]
                                [eby (exact->inexact (hash-ref eb 'y 9999.0))])
                            (ormap (lambda (au)
                                     (<= (fast-dist2d (exact->inexact (hash-ref au 'x 0.0))
                                                      (exact->inexact (hash-ref au 'y 0.0))
                                                      ebx eby)
                                         12.0)) ; physics: 12.0t active enemy TownHall siege suppression
                                   main-units))))
                   enemy-bldgs))
       (ormap (lambda (hnx)
                (define hx (exact->inexact (hash-ref hnx 'x base-x)))
                (define hy (exact->inexact (hash-ref hnx 'y base-y)))
                (and (or (<= (fast-dist2d hx hy base-x base-y) 24.0) ; physics: Main Nexus zone
                         (<= (fast-dist2d hx hy nat-x nat-y) 24.0)) ; physics: Natural Nexus zone
                     (> (fast-dist2d mcx mcy hx hy) 45.0) ; physics: >45.0t from threatened home Nexus
                     (let ([inv-val (v2-enemy-combat-power-within hx hy enemy-units enemy-bldgs 18.0)]) ; physics: 18.0t base crisis radius
                       (and (>= inv-val 250.0) ; physics: >=250.0 enemy combat value invading Main/Natural
                            (let ([def-val
                                   (+ (for/sum ([au (in-list ally-units)]
                                                #:when (and (hash? au)
                                                            (not (v2-unit-hallucination? au))
                                                            (combat-unit-record? au #f)
                                                            (<= (fast-dist2d hx hy
                                                                             (exact->inexact (hash-ref au 'x 9999.0))
                                                                             (exact->inexact (hash-ref au 'y 9999.0)))
                                                                18.0))) ; physics: 18.0t local defender radius
                                        (v2-unit-combat-val au))
                                      (for/sum ([ab (in-list ally-bldgs)]
                                                #:when (and (hash? ab)
                                                            (>= (exact->inexact (hash-ref ab 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS)
                                                            (memq (fast-canonical-structure-sym (unit-type-sym ab))
                                                                  '(photon-cannon shield-battery))
                                                            (<= (fast-dist2d hx hy
                                                                             (exact->inexact (hash-ref ab 'x 9999.0))
                                                                             (exact->inexact (hash-ref ab 'y 9999.0)))
                                                                18.0))) ; physics: 18.0t local static defense
                                        (if (eq? (fast-canonical-structure-sym (unit-type-sym ab)) 'photon-cannon) 150.0 100.0)))])
                              (< def-val (* 0.50 inv-val))))))) ; physics: <0.50x local home defense parity
              ready-nxs)))

(define (evaluate-protoss-nexus-strategic-recall
         #:loop loop
         #:last-recall-loop [last-recall-loop -9999]
         #:base-x base-x
         #:base-y base-y
         #:nat-x [nat-x base-x]
         #:nat-y [nat-y base-y]
         #:ally-bldgs ally-bldgs
         #:ally-units ally-units
         #:enemy-units enemy-units
         #:enemy-bldgs [enemy-bldgs '()]
         #:main-army-tags [main-army-tags #f]
         #:bound-cg4-tags [bound-cg4-tags '()])
  (define eff-last (if (< loop last-recall-loop) -9999 last-recall-loop)) ; governor-param: rewind-safe timestamp
  (and (>= (- loop eff-last) 2912) ; sc2-constant: 2912f (130.0s) SC2 5.0.14 global Nexus Recall cooldown
       (let* ([ready-nxs
               (filter (lambda (b)
                         (and (hash? b)
                              (> (hash-ref b 'id 0) 0) ; physics: positive structure tag
                              (eq? (fast-canonical-structure-sym (unit-type-sym b)) 'nexus)
                              (>= (exact->inexact (hash-ref b 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS)))
                       ally-bldgs)]
              [caster-nx
               (and (pair? ready-nxs)
                    (v2-select-safe-home-recall-nexus
                     ready-nxs bound-cg4-tags base-x base-y nat-x nat-y enemy-units enemy-bldgs))]
              [tag-filter (and (list? main-army-tags) (pair? main-army-tags) (list->seteqv main-army-tags))]
              [nova-pts
               (for/list ([u (in-list ally-units)]
                          #:when (and (hash? u)
                                      (or (eq? (fast-canonical-unit-sym (unit-type-sym u)) 'disruptor-phased)
                                          (= (safe-nonneg-int (hash-ref u 'type-id (hash-ref u 'unit-type-id 0)) 0) 733)))) ; sc2-constant: 733 DisruptorPhased
                 (cons (exact->inexact (hash-ref u 'x 0.0)) (exact->inexact (hash-ref u 'y 0.0))))]
              [main-units
               (if (not caster-nx)
                   '()
                   (filter (lambda (u)
                             (define uid (and (hash? u) (hash-ref u 'id 0)))
                             (and uid (> uid 0)
                                  (or (not tag-filter) (set-member? tag-filter uid))
                                  (not (eq? (hash-ref u 'snapshot? #f) #t))
                                  (not (v2-unit-hallucination? u))
                                  (combat-unit-record? u #f)
                                  (not (memq (fast-canonical-unit-sym (unit-type-sym u))
                                             '(observer observer-siege-mode warp-prism-phasing adept-phase-shift
                                               disruptor-phased oracle-stasis-trap stasis-ward interceptor)))
                                  (not (v2-undetected-dark-templar? u enemy-units enemy-bldgs))))
                           ally-units))]
              [tot-sup (for/sum ([u (in-list main-units)]) (v2-unit-combat-supply u))])
         (and caster-nx
              (>= tot-sup 14.0) ; physics: >=14.0 combat supply minimum strategic recall cohort
              (let-values ([(rtx rty ctags csup cval) (v2-select-recall-2p5-disc main-units nova-pts)])
                (let* ([mcx (/ (for/sum ([u (in-list main-units)])
                                 (* (v2-unit-combat-supply u) (exact->inexact (hash-ref u 'x base-x))))
                               tot-sup)]
                       [mcy (/ (for/sum ([u (in-list main-units)])
                                 (* (v2-unit-combat-supply u) (exact->inexact (hash-ref u 'y base-y))))
                               tot-sup)]
                       [eval-cx (if rtx rtx mcx)]
                       [eval-cy (if rty rty mcy)]
                       [no-nova-14t?
                        (not (ormap (lambda (np) (<= (fast-dist2d eval-cx eval-cy (car np) (cdr np)) 14.0)) nova-pts))] ; physics: 14.0t Nova guard
                       [min-nx-d
                        (for/fold ([bd +inf.0]) ([nx (in-list ready-nxs)])
                          (min bd (fast-dist2d eval-cx eval-cy
                                               (exact->inexact (hash-ref nx 'x base-x))
                                               (exact->inexact (hash-ref nx 'y base-y)))))]
                       [e-val-22t (v2-enemy-combat-power-within eval-cx eval-cy enemy-units enemy-bldgs 22.0)] ; physics: 22.0t siege/Colossus battle horizon
                       [our-val-22t
                        (for/sum ([u (in-list main-units)]
                                  #:when (<= (fast-dist2d eval-cx eval-cy
                                                          (exact->inexact (hash-ref u 'x 0.0))
                                                          (exact->inexact (hash-ref u 'y 0.0)))
                                             22.0)) ; physics: 22.0t local expeditionary cohort radius
                          (v2-unit-combat-val u))]
                       [mode-a?
                        (and (> min-nx-d 40.0) ; physics: >40.0t deep expeditionary distance from nearest ready Nexus
                             (>= e-val-22t 600.0) ; physics: >=600.0 lethal enemy army value
                             (< (/ our-val-22t (max 1.0 e-val-22t)) 0.45))] ; physics: <0.45x outnumbered wipe ratio
                       [mode-b?
                        (and (not mode-a?)
                             (v2-home-crisis-recall-due?
                              ready-nxs main-units mcx mcy base-x base-y nat-x nat-y
                              ally-units ally-bldgs enemy-units enemy-bldgs))])
                  (and no-nova-14t?
                       (or mode-a? mode-b?)
                       rtx rty
                       (nexus-recall-decision (hash-ref caster-nx 'id 0) ; physics: 0 null tag fallback
                                              rtx rty
                                              (if mode-a? 'wipe-save 'base-trade)
                                              ctags csup cval))))))))

(define (v2-extract-neutral-watchtowers neutral-units)
  (if (not (list? neutral-units))
      '()
      (for/fold ([acc '()]) ([nu (in-list neutral-units)])
        (if (and (hash? nu)
                 (real? (hash-ref nu 'x #f))
                 (real? (hash-ref nu 'y #f))
                 (or (= (safe-nonneg-int (hash-ref nu 'type-id (hash-ref nu 'unit-type-id 0)) 0) 149) ; sc2-constant: 149 XelNagaTower
                     (memq (unit-type-sym nu) '(xelnaga-tower xel-naga-tower watchtower))))
            (cons (cons (exact->inexact (hash-ref nu 'x 0.0))
                        (exact->inexact (hash-ref nu 'y 0.0)))
                  acc)
            acc))))

(define (v2-light-ground-watchtower-scout? u)
  (and (hash? u)
       (> (hash-ref u 'id 0) 0) ; physics: positive unit tag
       (not (eq? (hash-ref u 'snapshot? #f) #t))
       (not (v2-unit-hallucination? u))
       (>= (exact->inexact (hash-ref u 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS)
       (> (exact->inexact (safe-finite-real (hash-ref u 'hp 1.0) 1.0)) 0.0) ; physics: >0 HP alive
       (and (memq (fast-canonical-unit-sym (unit-type-sym u))
                  '(zergling marine reaper zealot adept))
            #t)))

(define (v2-unit-has-move-order-near? u wx wy rad)
  (and (hash? u)
       (or (let ([aid0 (safe-nonneg-int (hash-ref u 'order-ability-id 0) 0)] ; physics: 0 null ability
                 [tx0 (hash-ref u 'order-target-x #f)]
                 [ty0 (hash-ref u 'order-target-y #f)])
             (and (memv aid0 '(16 3794)) ; physics: 16/3794 = MOVE
                  (real? tx0) (real? ty0)
                  (<= (fast-dist2d (exact->inexact tx0) (exact->inexact ty0) wx wy) rad)))
           (let ([ords (hash-ref u 'orders #f)])
             (and (list? ords)
                  (for/or ([o (in-list ords)] #:when (hash? o))
                    (define aid (safe-nonneg-int (hash-ref o 'ability-id (hash-ref o 'ability_id 0)) 0)) ; physics: 0 null ability
                    (define ox (hash-ref o 'target-x (hash-ref o 'tx #f)))
                    (define oy (hash-ref o 'target-y (hash-ref o 'ty #f)))
                    (and (memv aid '(16 3794)) ; physics: 16/3794 = MOVE
                         (real? ox) (real? oy)
                         (<= (fast-dist2d (exact->inexact ox) (exact->inexact oy) wx wy) rad))))))))

(define (v2-assign-watchtower-scouts towers exist-ht army-us ally-units enemy-units enemy-bldgs
                                     base-x base-y enemy-x enemy-y map-w map-h tot-sup)
  (define mcx (/ (for/sum ([u (in-list army-us)]) (* (v2-unit-combat-supply u) (exact->inexact (hash-ref u 'x base-x)))) tot-sup))
  (define mcy (/ (for/sum ([u (in-list army-us)]) (* (v2-unit-combat-supply u) (exact->inexact (hash-ref u 'y base-y)))) tot-sup))
  (define-values (eff-ex eff-ey)
    (if (<= (fast-dist2d base-x base-y enemy-x enemy-y) 45.0) ; physics: fallback opposite spawn when enemy-x near base-x
        (values (- map-w base-x) (- map-h base-y))
        (values enemy-x enemy-y)))
  (define by-id (for/hasheqv ([u (in-list ally-units)] #:when (and (hash? u) (> (hash-ref u 'id 0) 0))) (values (hash-ref u 'id 0) u)))
  (define kept (make-hasheqv))
  (for ([(uid tw) (in-hash exist-ht)] #:when (< (hash-count kept) 2)) ; governor-param: <=2 watchtowers held
    (define u (hash-ref by-id uid #f))
    (define wx (exact->inexact (car tw)))
    (define wy (exact->inexact (cdr tw)))
    (when (and (v2-light-ground-watchtower-scout? u)
               (ormap (lambda (t) (<= (fast-dist2d wx wy (car t) (cdr t)) 2.5)) towers)
               (not (v2-visible-hostile-threat-at? wx wy enemy-units enemy-bldgs 16.0)) ; physics: 16.0t enemy release radius
               (not (v2-visible-hostile-threat-at? (exact->inexact (hash-ref u 'x wx))
                                                   (exact->inexact (hash-ref u 'y wy))
                                                   enemy-units enemy-bldgs 16.0)))
      (hash-set! kept uid (cons wx wy))))
  (define cands (filter v2-light-ground-watchtower-scout? army-us))
  (for ([tw (in-list (sort towers < #:key (lambda (t) (fast-dist2d mcx mcy (car t) (cdr t)))))]
        #:when (< (hash-count kept) 2)) ; governor-param: <=2 watchtowers held
    (define wx (car tw))
    (define wy (cdr tw))
    (when (and (not (for/or ([(_u kt) (in-hash kept)]) (<= (fast-dist2d wx wy (car kt) (cdr kt)) 4.0)))
               (or (<= (fast-dist2d wx wy mcx mcy) 32.0) ; physics: 32.0t main-army control horizon
                   (<= (fast-dist2d wx wy base-x base-y) (+ (fast-dist2d wx wy eff-ex eff-ey) 1.0))) ; physics: our side of map midpoint
               (not (v2-visible-hostile-threat-at? wx wy enemy-units enemy-bldgs 20.0)) ; physics: 20.0t safe unclaimed tower radius
               (not (ormap (lambda (a)
                             (and (hash? a)
                                  (<= (fast-dist2d wx wy
                                                   (exact->inexact (hash-ref a 'x 9999.0))
                                                   (exact->inexact (hash-ref a 'y 9999.0)))
                                      2.2))) ; sc2-constant: 2.2t XelNaga Watchtower capture radius
                           ally-units)))
      (define chosen
        (findf (lambda (u)
                 (and (not (hash-has-key? kept (hash-ref u 'id 0)))
                      (not (v2-visible-hostile-threat-at? (exact->inexact (hash-ref u 'x base-x))
                                                          (exact->inexact (hash-ref u 'y base-y))
                                                          enemy-units enemy-bldgs 16.0)))) ; physics: 16.0t safe peel radius
               (sort cands < #:key (lambda (u)
                                     (fast-dist2d wx wy
                                                  (exact->inexact (hash-ref u 'x base-x))
                                                  (exact->inexact (hash-ref u 'y base-y)))))))
      (when chosen
        (hash-set! kept (hash-ref chosen 'id 0) (cons wx wy)))))
  (define moves
    (for/fold ([acc '()]) ([(uid tw) (in-hash kept)])
      (define u (hash-ref by-id uid #f))
      (define wx (exact->inexact (car tw)))
      (define wy (exact->inexact (cdr tw)))
      (define ux (exact->inexact (hash-ref u 'x wx)))
      (define uy (exact->inexact (hash-ref u 'y wy)))
      (define dx (- base-x wx))
      (define dy (- base-y wy))
      (define db (fast-dist2d wx wy base-x base-y))
      (define pad-x (if (> db 1e-6) (+ wx (* 1.8 (/ dx db))) (+ wx 1.8))) ; physics: 1.8t stand-pad outside 2x2 tower inside 2.2t ring
      (define pad-y (if (> db 1e-6) (+ wy (* 1.8 (/ dy db))) wy))
      (if (and (> (fast-dist2d ux uy wx wy) 2.8) ; physics: 2.8t arrival deadband (covers 3.0t minimap quantization)
               (not (v2-unit-has-move-order-near? u wx wy 3.5)) ; physics: 3.5t active MOVE order suppression radius
               (not (v2-unit-has-move-order-near? u pad-x pad-y 3.5)))
          (cons (vector uid pad-x pad-y wx wy) acc)
          acc)))
  (values (for/hasheqv ([(k v) (in-hash kept)]) (values k v)) (reverse moves)))

(define (evaluate-xelnaga-watchtower-scout-holds
         #:loop loop
         #:base-x base-x #:base-y base-y
         #:enemy-x enemy-x #:enemy-y enemy-y
         #:map-width [map-w 200.0] #:map-height [map-h 200.0]
         #:neutral-units neutral-units
         #:ally-units ally-units
         #:enemy-units enemy-units
         #:enemy-bldgs [enemy-bldgs '()]
         #:main-army-tags [main-army-tags #f]
         #:crisis-defense? [crisis-defense? #f]
         #:existing-assignments [existing-assignments #f])
  (define towers (reverse (v2-extract-neutral-watchtowers neutral-units)))
  (define exist-ht (if (hash? existing-assignments) existing-assignments (hasheqv)))
  (cond
    [(or crisis-defense? (< loop 2688) (null? towers)) ; pro-data: 2:00 (2688f) watchtower hold window
     (values (hasheqv) '())]
    [else
     (define allowed-set
       (and (list? main-army-tags)
            (for/fold ([s (list->seteqv main-army-tags)]) ([k (in-hash-keys exist-ht)]) (set-add s k))))
     (define army-us
       (filter (lambda (u)
                 (and (hash? u) (> (hash-ref u 'id 0) 0)
                      (or (not allowed-set) (set-member? allowed-set (hash-ref u 'id 0)))
                      (not (v2-unit-hallucination? u)) (combat-unit-record? u #f)))
               ally-units))
     (define tot-sup (for/sum ([u (in-list army-us)]) (v2-unit-combat-supply u)))
     (if (< tot-sup 12.0) ; pro-data: >=12.0 main-army combat supply before peeling watchtower scout
         (values (hasheqv) '())
         (v2-assign-watchtower-scouts towers exist-ht army-us ally-units enemy-units enemy-bldgs
                                      base-x base-y enemy-x enemy-y map-w map-h tot-sup))]))

(struct zerg-crawler-reposition-decision
  (stage crawler-tag crawler-kind ability-id target-x target-y forward-x forward-y priority salience region-id)
  #:transparent)

(define (v2-crawler-2x2-tile-valid? bldg-sym rx ry ally-bldgs enemy-bldgs mineral-patches geysers expansion-pads map-grids
                                    #:phys-aabbs [pre-phys-aabbs #f]
                                    #:addon-aabbs [pre-addon-aabbs #f])
  (define cref
    (and (hash? map-grids)
         (let ([c (or (hash-ref map-grids 'creep-ref #f) (hash-ref map-grids 'creep-pred #f))])
           (and (procedure? c) (procedure-arity-includes? c 2) c))))
  (define bref
    (and (hash? map-grids)
         (let ([p (or (hash-ref map-grids 'placement-ref #f) (hash-ref map-grids 'placement-pred #f))])
           (and (procedure? p) (procedure-arity-includes? p 2) p))))
  (define x0 (inexact->exact (floor (- rx 1.0)))) ; sc2-constant: 2x2 crawler half-width = 1.0t
  (define y0 (inexact->exact (floor (- ry 1.0)))) ; sc2-constant: 2x2 crawler half-height = 1.0t
  (define creep-ok?
    (if cref
        (placement:footprint-on-creep? bldg-sym rx ry cref)
        (ormap (lambda (b)
                 (and (hash? b)
                      (>= (exact->inexact (hash-ref b 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS)
                      (memq (fast-canonical-structure-sym (unit-type-sym b))
                            '(hatchery lair hive creep-tumor-burrowed))
                      (<= (fast-dist2d rx ry
                                       (exact->inexact (hash-ref b 'x 9999.0))
                                       (exact->inexact (hash-ref b 'y 9999.0)))
                          9.8))) ; sc2-constant: 9.8t mature Hatchery/Tumor creep radius
               ally-bldgs)))
  (define grid-ok?
    (and (placement:sc2-grid-pathable? map-grids rx ry #t)
         (or (not bref)
             (for*/and ([ix (in-list (list x0 (add1 x0)))]
                        [iy (in-list (list y0 (add1 y0)))])
               (define v (bref ix iy))
               (or (eq? v #t) (and (real? v) (> v 0))))))) ; physics: positive placement grid cell
  (define resource-clear?
    (and (not (ormap (lambda (m)
                       (and (hash? m)
                            (<= (fast-dist2d rx ry
                                             (exact->inexact (hash-ref m 'x 9999.0))
                                             (exact->inexact (hash-ref m 'y 9999.0)))
                                2.2))) ; sc2-constant: 2x2 crawler vs 2x1 mineral patch clearance
                     mineral-patches))
         (not (ormap (lambda (g)
                       (and (hash? g)
                            (<= (fast-dist2d rx ry
                                             (exact->inexact (hash-ref g 'x 9999.0))
                                             (exact->inexact (hash-ref g 'y 9999.0)))
                                2.8))) ; sc2-constant: 2x2 crawler vs 3x3 geyser clearance
                     geysers))))
  (and creep-ok?
       grid-ok?
       resource-clear?
       (let-values ([(phys-aabbs addon-aabbs)
                     (if pre-phys-aabbs
                         (values pre-phys-aabbs (or pre-addon-aabbs '()))
                         (placement:collect-placement-blocking-aabbs
                          #:ally-bldgs (append ally-bldgs enemy-bldgs)))])
         (placement:placement-site-free? bldg-sym rx ry phys-aabbs addon-aabbs expansion-pads))))

(define (v2-find-valid-crawler-root-tile crawler-kind cx cy eff-ex eff-ey
                                         ally-bldgs enemy-bldgs mineral-patches geysers expansion-pads map-grids
                                         #:emergency? [emergency? #f]
                                         #:aabb-cache-box [aabb-cache-box #f])
  (define bldg-sym (if (eq? crawler-kind 'spine) 'spine-crawler 'spore-crawler))
  (define raw-cands
    (cond
      [emergency?
       (sort (for*/list ([dx (in-range -5 6)] [dy (in-range -5 6)] ; physics: <=5.0t emergency root search window
                         #:when (<= (+ (* dx dx) (* dy dy)) 25))
               (cons (exact->inexact (+ (exact-round cx) dx))
                     (exact->inexact (+ (exact-round cy) dy))))
             < #:key (lambda (p) (fast-dist2d cx cy (car p) (cdr p))))]
      [(eq? crawler-kind 'spine)
       (define ang0 (atan (- eff-ey cy) (- eff-ex cx)))
       (for*/list ([r (in-list '(6.5 7.5 8.5 6.0 9.5))] ; physics: 6.0..9.5t forward approach arc for Spine
                   [da (in-list '(0.0 0.35 -0.35 0.70 -0.70 1.05 -1.05))])
         (cons (exact->inexact (round (+ cx (* r (cos (+ ang0 da))))))
               (exact->inexact (round (+ cy (* r (sin (+ ang0 da))))))))]
      [else
       (define near-mps
         (filter (lambda (m)
                   (and (hash? m)
                        (<= (fast-dist2d cx cy
                                         (exact->inexact (hash-ref m 'x 9999.0))
                                         (exact->inexact (hash-ref m 'y 9999.0)))
                            11.0))) ; physics: 11.0t local mineral line
                 mineral-patches))
       (define ang0
         (if (pair? near-mps)
             (let ([mx (/ (for/sum ([m (in-list near-mps)]) (exact->inexact (hash-ref m 'x cx))) (exact->inexact (length near-mps)))]
                   [my (/ (for/sum ([m (in-list near-mps)]) (exact->inexact (hash-ref m 'y cy))) (exact->inexact (length near-mps)))])
               (atan (- my cy) (- mx cx)))
             (+ (atan (- eff-ey cy) (- eff-ex cx)) pi))) ; physics: mineral-line side opposite enemy vector
       (for*/list ([r (in-list '(4.5 5.5 6.0 4.0 6.5))] ; physics: 4.0..6.5t mineral-side arc for Spore
                   [da (in-list '(0.0 0.40 -0.40 0.80 -0.80 1.20 -1.20))])
         (cons (exact->inexact (round (+ cx (* r (cos (+ ang0 da))))))
               (exact->inexact (round (+ cy (* r (sin (+ ang0 da))))))))]))
  ;; Hoist `collect-placement-blocking-aabbs` ONCE outside the 35-point candidate loop!
  (define-values (hoisted-phys-aabbs hoisted-addon-aabbs)
    (let ([cached (and aabb-cache-box (unbox aabb-cache-box))])
      (if (pair? cached)
          (values (car cached) (cdr cached))
          (let-values ([(pa aa)
                        (placement:collect-placement-blocking-aabbs
                         #:ally-bldgs (append ally-bldgs enemy-bldgs))])
            (when aabb-cache-box (set-box! aabb-cache-box (cons pa aa)))
            (values pa aa)))))
  (for/first ([pt (in-list (remove-duplicates raw-cands equal?))]
              #:when (v2-crawler-2x2-tile-valid?
                      bldg-sym (car pt) (cdr pt) ally-bldgs enemy-bldgs mineral-patches geysers expansion-pads map-grids
                      #:phys-aabbs hoisted-phys-aabbs
                      #:addon-aabbs hoisted-addon-aabbs))
    pt))

(define (v2-step-uprooted-crawler u loop birth-loop saved-fx saved-fy forward-ths eff-ex eff-ey
                                  ally-bldgs enemy-units enemy-bldgs mineral-patches geysers expansion-pads map-grids)
  (define uid (hash-ref u 'id 0)) ; physics: 0 null tag
  (define ux (exact->inexact (hash-ref u 'x 0.0)))
  (define uy (exact->inexact (hash-ref u 'y 0.0)))
  (define kind (if (eq? (unit-type-sym u) 'spine-crawler-uprooted) 'spine 'spore))
  (define root-ab (if (eq? kind 'spine) 1729 1731)) ; sc2-constant: 1729 SPINECRAWLERROOT, 1731 SPORECRAWLERROOT
  (define emerg?
    (or (v2-visible-hostile-threat-at? ux uy enemy-units enemy-bldgs 12.0) ; physics: 12.0t enemy contact emergency root
        (> (- loop birth-loop) 896))) ; physics: 896f (40.0s) cross-base 1.40tps uprooted crawler transit watchdog
  (define aabb-box (box #f))
  (define emerg-pt
    (and emerg?
         (v2-find-valid-crawler-root-tile
          kind ux uy eff-ex eff-ey ally-bldgs enemy-bldgs mineral-patches geysers expansion-pads map-grids
          #:emergency? #t
          #:aabb-cache-box aabb-box)))
  (cond
    [emerg-pt
     (zerg-crawler-reposition-decision 'emergency-root uid kind root-ab (car emerg-pt) (cdr emerg-pt) ux uy 2 0.65 'crawler-reposition)]
    [else
     (define bsym (if (eq? kind 'spine) 'spine-crawler 'spore-crawler))
     (define cap-need (if (eq? kind 'spine) 2 1)) ; pro-data: <2 Spines or <1 Spore at forward 3rd/4th
     (define (th-needs-crawler? th)
       (define tx (exact->inexact (hash-ref th 'x ux)))
       (define ty (exact->inexact (hash-ref th 'y uy)))
       (< (count (lambda (b)
                   (and (hash? b)
                        (eq? (fast-canonical-structure-sym (unit-type-sym b)) bsym)
                        (<= (fast-dist2d tx ty (exact->inexact (hash-ref b 'x 9999.0)) (exact->inexact (hash-ref b 'y 9999.0))) 14.0)))
                 ally-bldgs)
          cap-need))
     (define saved-th
       (and saved-fx saved-fy
            (findf (lambda (th)
                     (and (<= (fast-dist2d saved-fx saved-fy
                                           (exact->inexact (hash-ref th 'x ux))
                                           (exact->inexact (hash-ref th 'y uy)))
                              6.0) ; physics: <=6.0t keeps locked destination TownHall
                          (th-needs-crawler? th)))
                   forward-ths)))
     (define need-th (or saved-th (findf th-needs-crawler? forward-ths)))
     (define fx (cond [need-th (exact->inexact (hash-ref need-th 'x ux))] [saved-fx saved-fx] [(pair? forward-ths) (exact->inexact (hash-ref (car forward-ths) 'x ux))] [else ux]))
     (define fy (cond [need-th (exact->inexact (hash-ref need-th 'y uy))] [saved-fy saved-fy] [(pair? forward-ths) (exact->inexact (hash-ref (car forward-ths) 'y uy))] [else uy]))
     (define rpt
       (or (v2-find-valid-crawler-root-tile
            kind fx fy eff-ex eff-ey ally-bldgs enemy-bldgs mineral-patches geysers expansion-pads map-grids
            #:aabb-cache-box aabb-box)
           (v2-find-valid-crawler-root-tile
            kind ux uy eff-ex eff-ey ally-bldgs enemy-bldgs mineral-patches geysers expansion-pads map-grids
            #:emergency? #t
            #:aabb-cache-box aabb-box)))
     (and rpt
          (if (<= (fast-dist2d ux uy (car rpt) (cdr rpt)) 3.5) ; physics: <=3.5t arrival root threshold
              (zerg-crawler-reposition-decision 'root uid kind root-ab (car rpt) (cdr rpt) fx fy 2 0.65 'crawler-reposition)
              (zerg-crawler-reposition-decision 'transit uid kind 16 (car rpt) (cdr rpt) fx fy 3 0.0 'crawler-reposition)))]))

(define (v2-detect-surplus-crawler-uproot ready-ths forward-ths base-x base-y nat-x nat-y eff-ex eff-ey spm
                                          ally-bldgs enemy-units enemy-bldgs mineral-patches geysers expansion-pads map-grids)
  (and (>= (length ready-ths) 3) ; pro-data: >=3 ready Zerg TownHalls before forward crawler transfer
       (pair? forward-ths)
       (<= spm 36.0) ; pro-data: <=36.0 SPM headroom ceiling
       (not (v2-visible-hostile-threat-at? base-x base-y enemy-units enemy-bldgs 28.0)) ; physics: 28.0t peaceful Main
       (not (v2-visible-hostile-threat-at? nat-x nat-y enemy-units enemy-bldgs 28.0)) ; physics: 28.0t peaceful Natural
       (let ()
         (define (ready-crawlers-at bsym cx cy)
           (filter (lambda (b)
                     (and (hash? b) (> (hash-ref b 'id 0) 0)
                          (>= (exact->inexact (hash-ref b 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS)
                          (eq? (fast-canonical-structure-sym (unit-type-sym b)) bsym)
                          (<= (fast-dist2d cx cy (exact->inexact (hash-ref b 'x 9999.0)) (exact->inexact (hash-ref b 'y 9999.0))) 14.0)))
                   ally-bldgs))
         (define (count-crawlers-at bsym cx cy)
           (count (lambda (b)
                    (and (hash? b)
                         (eq? (fast-canonical-structure-sym (unit-type-sym b)) bsym)
                         (<= (fast-dist2d cx cy (exact->inexact (hash-ref b 'x 9999.0)) (exact->inexact (hash-ref b 'y 9999.0))) 14.0)))
                  ally-bldgs))
         (define aabb-box (box #f))
         (define main-spines (ready-crawlers-at 'spine-crawler base-x base-y))
         (define nat-spines (ready-crawlers-at 'spine-crawler nat-x nat-y))
         (define spine-fwd
           (and (or (>= (length main-spines) 1) (>= (length nat-spines) 3)) ; pro-data: >=1 Main Spine or >=3 Natural Spines
                (findf (lambda (th)
                         (define fx (exact->inexact (hash-ref th 'x base-x)))
                         (define fy (exact->inexact (hash-ref th 'y base-y)))
                         (and (not (v2-visible-hostile-threat-at? fx fy enemy-units enemy-bldgs 14.0))
                              (< (count-crawlers-at 'spine-crawler fx fy) 2) ; pro-data: <2 Spines at forward base
                              (v2-find-valid-crawler-root-tile
                               'spine fx fy eff-ex eff-ey ally-bldgs enemy-bldgs mineral-patches geysers expansion-pads map-grids
                               #:aabb-cache-box aabb-box)))
                       forward-ths)))
         (cond
           [spine-fwd
            (define src (if (pair? main-spines) (car main-spines) (car nat-spines)))
            (zerg-crawler-reposition-decision
             'uproot (hash-ref src 'id 0) 'spine 1725 ; sc2-constant: 1725 SPINECRAWLERUPROOT
             (exact->inexact (hash-ref src 'x base-x)) (exact->inexact (hash-ref src 'y base-y))
             (exact->inexact (hash-ref spine-fwd 'x base-x)) (exact->inexact (hash-ref spine-fwd 'y base-y))
             3 0.40 'crawler-reposition)]
           [else
            (define main-spores (ready-crawlers-at 'spore-crawler base-x base-y))
            (define nat-spores (ready-crawlers-at 'spore-crawler nat-x nat-y))
            (define spore-fwd
              (and (or (>= (length main-spores) 2) (>= (length nat-spores) 2)) ; pro-data: >=2 Spores at same back base
                   (findf (lambda (th)
                            (define fx (exact->inexact (hash-ref th 'x base-x)))
                            (define fy (exact->inexact (hash-ref th 'y base-y)))
                            (and (not (v2-visible-hostile-threat-at? fx fy enemy-units enemy-bldgs 14.0))
                                 (zero? (count-crawlers-at 'spore-crawler fx fy)) ; pro-data: 0 Spores at forward base
                                 (v2-find-valid-crawler-root-tile
                                  'spore fx fy eff-ex eff-ey ally-bldgs enemy-bldgs mineral-patches geysers expansion-pads map-grids
                                  #:aabb-cache-box aabb-box)))
                          forward-ths)))
            (and spore-fwd
                 (let ([src (if (>= (length main-spores) 2) (car main-spores) (car nat-spores))])
                   (zerg-crawler-reposition-decision
                    'uproot (hash-ref src 'id 0) 'spore 1727 ; sc2-constant: 1727 SPORECRAWLERUPROOT
                    (exact->inexact (hash-ref src 'x base-x)) (exact->inexact (hash-ref src 'y base-y))
                    (exact->inexact (hash-ref spore-fwd 'x base-x)) (exact->inexact (hash-ref spore-fwd 'y base-y))
                    3 0.40 'crawler-reposition)))]))))

(define (evaluate-zerg-crawler-reposition
         #:loop loop
         #:base-x base-x #:base-y base-y
         #:nat-x nat-x #:nat-y nat-y
         #:enemy-x enemy-x #:enemy-y enemy-y
         #:map-width [map-w 200.0] #:map-height [map-h 200.0]
         #:spm [spm 0.0]
         #:ally-bldgs ally-bldgs
         #:ally-units [ally-units '()]
         #:enemy-units [enemy-units '()]
         #:enemy-bldgs [enemy-bldgs '()]
         #:mineral-patches [mineral-patches '()]
         #:geysers [geysers '()]
         #:expansion-pads [expansion-pads '()]
         #:map-grids [map-grids #f]
         #:uproot-state-ht [uproot-state-ht #f])
  (define-values (eff-ex eff-ey)
    (if (<= (fast-dist2d base-x base-y enemy-x enemy-y) 45.0) ; physics: fallback opposite spawn
        (values (- map-w base-x) (- map-h base-y))
        (values enemy-x enemy-y)))
  (define seen-up (mutable-seteqv))
  (define has-rooted-crawler? #f)
  (define uprooted
    (for/fold ([acc '()]) ([r (in-list (append ally-bldgs ally-units))])
      (define rid (if (hash? r) (hash-ref r 'id 0) 0))
      (define rsym (and (hash? r) (unit-type-sym r)))
      (when (and (not has-rooted-crawler?)
                 (memq rsym '(spine-crawler spore-crawler)))
        (set! has-rooted-crawler? #t))
      (if (and (> rid 0) (not (set-member? seen-up rid))
               (> (exact->inexact (safe-finite-real (hash-ref r 'hp 1.0) 1.0)) 0.0)
               (memq rsym '(spine-crawler-uprooted spore-crawler-uprooted)))
          (begin (set-add! seen-up rid) (cons r acc))
          acc)))
  (cond
    [(and (null? uprooted) (not has-rooted-crawler?)) #f]
    [else
     (define ready-ths
       (filter (lambda (b)
                 (and (hash? b) (> (hash-ref b 'id 0) 0)
                      (>= (exact->inexact (hash-ref b 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS)
                      (memq (fast-canonical-structure-sym (unit-type-sym b)) '(hatchery lair hive))))
               ally-bldgs))
     (define gbfs (and (hash? map-grids) (hash-ref map-grids 'our-ground-bfs #f)))
     (define forward-ths
       (sort (filter (lambda (th)
                       (define tx (exact->inexact (hash-ref th 'x base-x)))
                       (define ty (exact->inexact (hash-ref th 'y base-y)))
                       (and (> (fast-dist2d tx ty base-x base-y) 14.0) ; physics: outside Main
                            (> (fast-dist2d tx ty nat-x nat-y) 14.0) ; physics: outside Natural
                            (or (not gbfs) (< (placement:sc2-ground-bfs-dist-at gbfs tx ty) 9999.0)))) ; physics: ground-reachable
                     ready-ths)
             < #:key (lambda (th) (fast-dist2d eff-ex eff-ey (exact->inexact (hash-ref th 'x base-x)) (exact->inexact (hash-ref th 'y base-y))))))
     (if (pair? uprooted)
         (let* ([u0 (car (reverse uprooted))]
                [uid (hash-ref u0 'id 0)]
                [st-v (and (hash? uproot-state-ht) (hash-ref uproot-state-ht uid #f))]
                [b-loop (if (vector? st-v) (vector-ref st-v 0) loop)]
                [sfx (and (vector? st-v) (vector-ref st-v 2))]
                [sfy (and (vector? st-v) (vector-ref st-v 3))])
           (v2-step-uprooted-crawler u0 loop b-loop sfx sfy forward-ths eff-ex eff-ey
                                     ally-bldgs enemy-units enemy-bldgs mineral-patches geysers expansion-pads map-grids))
         (v2-detect-surplus-crawler-uproot ready-ths forward-ths base-x base-y nat-x nat-y eff-ex eff-ey spm
                                           ally-bldgs enemy-units enemy-bldgs mineral-patches geysers expansion-pads map-grids))]))

;; Clean-Sheet v2 Single-Step Pipeline (Stages 2 -> 3 -> 4 -> 5).
(define (step-v2-macro-tactics-fairplay! rt obs raw-obs step-fp arena-reset-triggered? [skip-sexp? #f])
  (define frame (safe-nonneg-int (hash-ref obs 'frame 0) 0))
  (define skip-bo? (rt-skip-build-order? rt))
  (define base-x (exact->inexact (hash-ref obs 'base-x SC2-DEFAULT-HOME-BASE-X)))
  (define base-y (exact->inexact (hash-ref obs 'base-y SC2-DEFAULT-HOME-BASE-Y)))
  (define enemy-x (exact->inexact (hash-ref obs 'enemy-x SC2-DEFAULT-ENEMY-BASE-X)))
  (define enemy-y (exact->inexact (hash-ref obs 'enemy-y SC2-DEFAULT-ENEMY-BASE-Y)))
  (define our-ground-bfs (hash-ref obs 'our-ground-bfs #f))
  (define raw-nat-x-step (exact->inexact (hash-ref obs 'natural-x (+ base-x 16.0)))) ; physics: 16t fallback natural offset
  (define raw-nat-y-step (exact->inexact (hash-ref obs 'natural-y (+ base-y 16.0)))) ; physics: 16t fallback natural offset
  (define-values (nat-x nat-y)
    (placement:sanitize-home-natural-anchor
     base-x base-y raw-nat-x-step raw-nat-y-step enemy-x enemy-y
     (exact->inexact (safe-coord (hash-ref obs 'map-width 200.0) 200.0)) ; physics: 200.0t default map width
     (exact->inexact (safe-coord (hash-ref obs 'map-height 200.0) 200.0)) ; physics: 200.0t default map height
     our-ground-bfs))
  (define third-x (exact->inexact (hash-ref obs 'third-x (+ base-x 28.0)))) ; physics: 28t fallback third offset
  (define third-y (exact->inexact (hash-ref obs 'third-y (+ base-y 12.0)))) ; physics: 12t fallback third offset
  (define enemy-exp-x (exact->inexact (hash-ref obs 'enemy-expand-x SC2-DEFAULT-ENEMY-EXPAND-X)))
  (define enemy-exp-y (exact->inexact (hash-ref obs 'enemy-expand-y SC2-DEFAULT-ENEMY-EXPAND-Y)))

  (define race
    (let ([r0 (live-bot-runtime-actual-race rt)]
          [ro (hash-ref obs 'race 'Terran)])
      (cond
        [(memq r0 '(Zerg Terran Protoss)) r0]
        [(memq ro '(Zerg Terran Protoss)) ro]
        [else 'Terran])))

  ;; Reconcile order ledger against current SC2 observation
  (define oledger (live-bot-runtime-order-ledger rt))
  (order-ledger-reconcile-observation! oledger obs)

  ;; Resolve known enemy race & entity lists early for initial / snapshot setup
  (define ally-units (hash-ref obs 'ally-units '()))
  (define ally-bldgs (cheese-collect-all-ally-structures obs))
  ;; Partition non-tumor structures once per step so producer/slot/escrow loops skip 60..213 creep tumors!
  (define-values (non-tumor-ally-bldgs bldg-tumor-recs)
    (partition (lambda (b)
                 (not (and (hash? b)
                           (memq (unit-type-sym b) '(creep-tumor creep-tumor-queen creep-tumor-burrowed)))))
               ally-bldgs))
  (define enemy-units (hash-ref obs 'enemy-units '()))
  (define enemy-bldgs (hash-ref obs 'enemy-buildings '()))
  (define researched-upgs (hash-ref obs 'researched-upgrades '()))
  (define pending-upgs (hash-ref obs 'pending-upgrades '()))

  ;; Ensure attention controller profile matches resolved race and center camera on
  ;; first tick, rewind, arena reset, or synthetic frame-0 -> midgame (>112f) snapshot jump.
  (define cam-init-v (rt-v2-cam-init-vec rt))
  (define prev-v2-f (vector-ref cam-init-v 1))
  (define prev-v2-r (vector-ref cam-init-v 2))
  (when (not (eq? prev-v2-r race))
    (define prev-ctrl (unbox (rt-attention-controller-box rt)))
    (define cx0 (if prev-ctrl (fp2:attention-feedback-cam-x (fp2:attention-controller-feedback prev-ctrl)) base-x))
    (define cy0 (if prev-ctrl (fp2:attention-feedback-cam-y (fp2:attention-controller-feedback prev-ctrl)) base-y))
    (set-box! (rt-attention-controller-box rt)
              (fp2:make-human-attention-controller
               #:profile (fp2:make-pro-fairplay-profile race)
               #:initial-cam-x cx0
               #:initial-cam-y cy0))
    (vector-set! cam-init-v 2 race))
  (define ctrl (rt-attention-controller rt))
  (define cold-init-or-rewind?
    (or (not (vector-ref cam-init-v 0))
        arena-reset-triggered?
        (and (>= prev-v2-f 0) (< frame prev-v2-f))))
  (define synth-snapshot-jump?
    (and (= prev-v2-f 0) (> frame 112))) ; physics: >112f jump from frame 0 marks synthetic midgame snapshot
  (when (or cold-init-or-rewind? synth-snapshot-jump?)
    (define-values (icx icy) (v2-compute-initial-camera-xy step-fp base-x base-y))
    (when cold-init-or-rewind?
      (reset-rt-macro-engine-state! rt)
      (reset-rt-tactics-engine-state! rt)
      (reset-rt-worker-sat-state! rt)
      (let ([ut (live-bot-runtime-used-creep-tumors rt)])
        (when (set-mutable? ut) (set-clear! ut)))
      (let ([l2s (rt-l2-scratch rt)])
        (when (hash? l2s)
          (hash-remove! l2s 'v2-tumor-backoff-ht)
          (hash-remove! l2s 'v2-tumor-birth-ht)
          (hash-remove! l2s 'v2-tumor-attempt-ht)
          (hash-remove! l2s 'v2-last-tumor-spread-frame)
          (hash-remove! l2s 'v2-last-crawler-eval-frame)
          (hash-remove! l2s 'v2-last-wt-eval-frame)
          (hash-remove! l2s 'v2-simcity-memo-sig)
          (hash-remove! l2s 'v2-simcity-memo-ht)
          (hash-remove! l2s 'v2-last-creep-cam-frame)
          (hash-remove! l2s 'v2-last-creep-check-frame)
          (hash-remove! l2s 'v2-prod-rally-ht)
          (hash-remove! l2s 'v2-last-prod-rally-frame)
          (hash-remove! l2s 'v2-last-prod-rally-attempt-frame)
          (hash-remove! l2s 'v2-prev-emitted-cg-ht)
          (hash-remove! l2s 'v2-cached-choke-key)
          (hash-remove! l2s 'v2-cached-chokes)
          (hash-remove! l2s 'chokes)
          (hash-remove! l2s 'v2-recent-bldg-death-sites)
          (hash-remove! l2s 'v2-recent-th-death-sites)
          (hash-remove! l2s 'v2-th-birth-xy-ht)
          (hash-remove! l2s 'v2-last-tac-pos)
          (hash-remove! l2s 'v2-worker-rush-latch-until-frame)
          (hash-remove! l2s 'v2-ally-last-dmg-frame-ht)
          (hash-remove! l2s 'v2-th-threat-schmitt-ht)
          (hash-remove! l2s 'v2-sticky-def-worker-tags)
          (hash-remove! l2s 'v2-released-def-gather-ht)
          (hash-remove! l2s 'v2-last-def-leash-rel-frame)
          (hash-remove! l2s 'v2-prev-prong-b-nonempty?)
          (hash-remove! l2s 'v2-prev-cg0-owner)
          (hash-remove! l2s 'v2-last-recon-cast-frame)
          (hash-remove! l2s 'v2-last-nexus-recall-loop)
          (hash-remove! l2s 'v2-active-recall-stun-until-by-tag)
          (hash-remove! l2s 'v2-watchtower-scouts-ht)
          (hash-remove! l2s 'v2-watchtower-move-frame-ht)
          (hash-remove! l2s 'v2-crawler-uproot-ht)
          (hash-remove! l2s 'v2-last-crawler-cast-frame)
          (hash-remove! l2s 'v2-unbound-prod-since-ht)
          (hash-remove! l2s 'v2-last-prom-pbind-f)
          (hash-remove! l2s 'v2-pending-build-escrow)
          (hash-remove! l2s 'v2-terran-lift-cd-ht)
          (hash-remove! l2s 'v2-supply-dropped-depot-tags)
          (hash-remove! l2s 'v2-nuke-evac-until-ht)
          (hash-remove! l2s 'v2-nuke-evac-cmd-ht)
          (hash-remove! l2s 'v2-nuke-mode-exit-ht)
          (hash-remove! l2s 'v2-active-nuke-zones)
          (hash-remove! l2s 'v2-nuke-alert-until-frame)
          (hash-remove! l2s 'v2-prev-raw-nuke-alert?)
          (hash-remove! l2s 'v2-last-nuke-alert-scan-frame)
          (hash-remove! l2s 'nuke-alert-active?)
          (hash-remove! l2s 'v2-det-unbound-since-ht)
          (hash-remove! l2s 'v2-det-bind-last-frame-ht)))
      (let ([pb (rt-prev-ally-bldgs rt)])
        (when (hash? pb) (hash-clear! pb)))
      (let ([pe (rt-prev-unit-ehp rt)])
        (when (hash? pe) (hash-clear! pe)))
      (let ([ss (rt-scout-state rt)])
        (when (hash? ss) (hash-clear! ss)))
      (let ([ds (rt-door-state rt)])
        (when (hash? ds) (hash-remove! ds 'v2-depot-lower-ht))))
    (fp2:reset-human-attention-controller! ctrl
                                           #:initial-cam-x icx
                                           #:initial-cam-y icy
                                           #:sync-wire-cam? (or arena-reset-triggered? skip-bo?))
    ;; Bind pre-existing completed structures into CG 4..8 so mid-game snapshot tests
    ;; (e.g. frame 12000 with 5 ready Hatcheries) start with existing bases/facilities bound.
    (define (ready-bldg-rec? b)
      (and (hash? b)
           (> (hash-ref b 'id 0) 0)
           (>= (exact->inexact (hash-ref b 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS)))
    (define th-tags
      (for/list ([b (in-list (frame-perception-ally-ths step-fp))] #:when (ready-bldg-rec? b))
        (hash-ref b 'id 0)))
    (when (pair? th-tags)
      (fp2:attention-controller-bind-control-group! ctrl 4 th-tags #:append? #t)) ; governor-param: CG 4 TownHalls
    (for ([b (in-list ally-bldgs)] #:when (ready-bldg-rec? b))
      (define bid (hash-ref b 'id 0))
      (define csym (fast-canonical-structure-sym (unit-type-sym b)))
      (cond
        [(memq csym '(barracks barracks-techlab barracks-tech-lab barracks-reactor gateway warp-gate))
         (fp2:attention-controller-bind-control-group! ctrl 5 (list bid) #:append? #t)] ; governor-param: CG 5 infantry/gateway
        [(memq csym '(factory factory-techlab factory-tech-lab factory-reactor robotics-facility))
         (fp2:attention-controller-bind-control-group! ctrl 6 (list bid) #:append? #t)] ; governor-param: CG 6 mech/robo
        [(memq csym '(starport starport-techlab starport-tech-lab starport-reactor stargate))
         (fp2:attention-controller-bind-control-group! ctrl 7 (list bid) #:append? #t)])) ; governor-param: CG 7 air
    (define tech-tags
      (for/list ([b (in-list (frame-perception-ally-tech-bldgs step-fp))] #:when (ready-bldg-rec? b))
        (hash-ref b 'id 0)))
    (when (pair? tech-tags)
      (fp2:attention-controller-bind-control-group! ctrl 8 tech-tags #:append? #t)) ; governor-param: CG 8 upgrade/tech bays
    (vector-set! cam-init-v 0 #t))
  (vector-set! cam-init-v 1 frame)
  ;; Track active Nuke strike zones `(vector nx ny first-seen-f last-seen-f)` across full `320f` calldown
  ;; (`+24f` post-disappearance guard, capped at `340f` from `first-seen-f`) + `320f` `Alert=1` window.
  (define visible-nuke-pts
    (let ([raw-nps (hash-ref obs 'nuke-points '())])
      (if (list? raw-nps)
          (filter-map (lambda (np)
                        (cond
                          [(and (pair? np) (real? (car np)) (real? (cdr np)))
                           (cons (exact->inexact (car np)) (exact->inexact (cdr np)))]
                          [(and (hash? np) (real? (hash-ref np 'x #f)) (real? (hash-ref np 'y #f)))
                           (cons (exact->inexact (hash-ref np 'x)) (exact->inexact (hash-ref np 'y)))]
                          [else #f]))
                      raw-nps)
          '())))
  (define active-nuke-pts
    (let* ([l2s-nz (rt-l2-scratch rt)]
           [prev-zs (filter (lambda (z)
                              (and (vector? z)
                                   (>= frame (vector-ref z 2))
                                   (<= (- frame (vector-ref z 3)) 24))) ; physics: 24f (~1.1s) post-disappearance guard
                            (hash-ref l2s-nz 'v2-active-nuke-zones '()))]
           [merged-zs
            (for/fold ([zs prev-zs]) ([vp (in-list visible-nuke-pts)])
              (define vx (car vp))
              (define vy (cdr vp))
              (define hit? #f)
              (define upd
                (for/list ([z (in-list zs)])
                  (if (and (not hit?) (<= (fast-dist2d vx vy (vector-ref z 0) (vector-ref z 1)) 2.0)) ; physics: <=2.0t same red-dot match
                      (begin (set! hit? #t) (vector vx vy (vector-ref z 2) frame))
                      z)))
              (if hit? upd (append upd (list (vector vx vy frame frame)))))]
           [live-zs
            (filter (lambda (z)
                      (<= frame (min (+ (vector-ref z 2) 340) ; physics: 340f max cap from first-seen-f (320f calldown + 20f)
                                     (+ (vector-ref z 3) 24)))) ; physics: +24f post-disappearance guard
                    merged-zs)])
      (hash-set! l2s-nz 'v2-active-nuke-zones merged-zs)
      (for/list ([z (in-list live-zs)]) (cons (vector-ref z 0) (vector-ref z 1)))))
  (define nuke-alert-active?
    (let* ([l2s-na (rt-l2-scratch rt)]
           [raw-als (hash-ref raw-obs 'alerts (hash-ref obs 'alerts '()))]
           [raw-sig? (and (or (hash-ref raw-obs 'nuke-alert #f)
                              (hash-ref raw-obs 'nuke-alert-active? #f)
                              (and (list? raw-als) (or (memv 1 raw-als) (memq 'nuclear-launch-detected raw-als))) ; sc2-constant: Alert=1
                              (hash-ref obs 'nuke-alert #f))
                          #t)]
           [prev-sig? (hash-ref l2s-na 'v2-prev-raw-nuke-alert? #f)]
           [prev-until (let ([u (hash-ref l2s-na 'v2-nuke-alert-until-frame -1)]) (if (> (- u frame) 400) -1 u))] ; physics: 400f rewind reset
           [next-until (if (and raw-sig? (or (not prev-sig?) (<= prev-until frame)))
                           (max prev-until (+ frame 320)) ; physics: 320f (14.3s) SC2 Nuke calldown alert window
                           prev-until)]
           [act? (or (pair? active-nuke-pts) (< frame next-until))])
      (hash-set! l2s-na 'v2-prev-raw-nuke-alert? raw-sig?)
      (hash-set! l2s-na 'v2-nuke-alert-until-frame next-until)
      (hash-set! l2s-na 'nuke-alert-active? act?)
      act?))
  (set! obs (hash-set* obs 'nuke-points active-nuke-pts 'nuke-alert-active? nuke-alert-active?))
  (define step-mps
    (let ([raw (hash-ref obs 'mineral-patches '())])
      (if (list? raw) (filter hash? raw) '())))
  (define step-geysers
    (let ([raw (hash-ref obs 'geysers '())])
      (if (list? raw) (filter hash? raw) '())))
  (define expansion-pads
    (let ([ec (hash-ref obs 'expansion-candidates #f)]
          [ep (hash-ref obs 'expansion-pads #f)])
      (cond
        [(and (list? ec) (pair? ec)) ec]
        [(and (list? ep) (pair? ep)) ep]
        [else (list (cons nat-x nat-y) (cons third-x third-y))])))
  (define raw-map-grids (hash-ref obs 'map-grids #f))
  (define obs-top-cgrid (hash-ref obs 'creep-grid #f))
  (define obs-top-cref (hash-ref obs 'creep-ref #f))
  (define map-grids
    (let* ([mg0 (if (and (not (hash? raw-map-grids)) (or obs-top-cgrid obs-top-cref))
                    (hasheq)
                    raw-map-grids)]
           [mg1 (if (and (hash? mg0) our-ground-bfs (not (hash-has-key? mg0 'our-ground-bfs)))
                    (hash-set mg0 'our-ground-bfs our-ground-bfs)
                    mg0)]
           [mg2 (if (and (hash? mg1) obs-top-cgrid (not (hash-has-key? mg1 'creep-grid)))
                    (hash-set mg1 'creep-grid obs-top-cgrid)
                    mg1)])
      (if (and (hash? mg2) (procedure? obs-top-cref) (not (hash-has-key? mg2 'creep-ref)))
          (hash-set mg2 'creep-ref obs-top-cref)
          mg2)))
  (define b-owm (rt-opponent-world-model rt))

  (define enemy-race
    (let ([boxed (unbox (rt-enemy-race-box rt))]
          [obs-er (hash-ref obs 'enemy-race (hash-ref obs 'opponent-requested-race 'Unknown))])
      (cond
        [(memq boxed '(Zerg Terran Protoss)) boxed]
        [(memq obs-er '(Zerg Terran Protoss))
         (set-box! (rt-enemy-race-box rt) obs-er)
         obs-er]
        [else
         (define inferred
           (for/or ([e (in-list (append enemy-units enemy-bldgs))] #:when (hash? e))
             (define nd (lookup-sc2-tech-node (fast-canonical-structure-sym (fast-canonical-unit-sym (unit-type-sym e)))))
             (and nd (memq (sc2-tech-node-race nd) '(Zerg Terran Protoss)) (sc2-tech-node-race nd))))
         (when inferred (set-box! (rt-enemy-race-box rt) inferred))
         (or inferred 'Random)])))

  ;; Partition workers, structures, addons, and open producer queues in 1 pass
  (define workers
    (filter (lambda (u)
              (and (hash? u)
                   (memq (fast-canonical-unit-sym (unit-type-sym u)) '(scv probe drone))))
            ally-units))
  (define claimed-builders (mutable-seteqv))
  (define claimed-producers (mutable-seteqv))
  (for ([w (in-list workers)])
    (define wid (hash-ref w 'id 0))
    (when (and (> wid 0)
               (or (worker-has-engine-build-order? w)
                   (order-ledger-unit-has-active-build? oledger wid w)))
      (set-add! claimed-builders wid)))

  ;; Track deferred ledger & lifecycle commits until fairplay-step-result confirms wire admission
  (define pending-ledger-records '())
  (define pending-construction-commits '())
  (define pending-halted-resumes '())
  (define pending-scout-wid #f)
  (define pending-scout-commit #f)
  (define pending-return-wids '())
  (define pending-depot-lower-bids '())
  (define pending-scan-actor #f)
  (define pending-scan-pre-push? #f)
  (define pending-nuke-alert-scan? #f)
  (define pending-creep-edge-scan? #f)
  (define pending-zerg-egg-binds '())
  (define pending-energy-recharge-actor #f)
  (define pending-offscreen-expand-hold #f)
  (define pending-offscreen-build-hold #f)
  (define pending-terran-lift-bids '())
  (define pending-supply-drop #f)
  (define pending-nuke-evac-commits '())
  (define pending-nuke-mode-exits '())
  (define pending-detector-bind #f)
  (define pending-last-stand-tags '())
  (define pending-tumor-spread-tids '())
  (define pending-queen-tumor-qtag #f)
  (define pending-prod-rally #f)
  (define pending-recon-cast #f)
  (define pending-released-def-wids '())
  (define pending-recall-decision #f)
  (define pending-crawler-uproot #f)
  (define pending-crawler-root #f)
  (define pending-crawler-move #f)
  (define pending-watchtower-move #f)

  (define workers-by-id (make-hasheqv))
  (for ([w (in-list workers)])
    (define wid (hash-ref w 'id 0)) ; physics: 0 null unit-tag sentinel
    (when (> wid 0) ; physics: positive SC2 unit tag
      (hash-set! workers-by-id wid w)))

  (define real-ready-th-pts
    (for/list ([th (in-list (frame-perception-ally-completed-ths step-fp))]
               #:when (and (hash? th)
                           (>= (exact->inexact (hash-ref th 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS) ; physics: 1.0 completed default
                           (not (eq? (hash-ref th 'flying? #f) #t))
                           (not (eq? (hash-ref th 'is-flying #f) #t))
                           (real? (hash-ref th 'x #f))
                           (real? (hash-ref th 'y #f))))
      (cons (exact->inexact (hash-ref th 'x base-x))
            (exact->inexact (hash-ref th 'y base-y)))))
  (define th-birth-xy-ht
    (hash-ref! (rt-l2-scratch rt) 'v2-th-birth-xy-ht (lambda () (make-hasheqv))))
  (for ([th (in-list (frame-perception-ally-ths step-fp))]
        #:when (and (hash? th)
                    (> (hash-ref th 'id 0) 0) ; physics: positive SC2 TownHall tag
                    (not (eq? (hash-ref th 'in-transit? #f) #t))
                    (not (eq? (hash-ref th 'flying? #f) #t))
                    (not (eq? (hash-ref th 'is-flying #f) #t))
                    (real? (hash-ref th 'x #f))
                    (real? (hash-ref th 'y #f))))
    (hash-ref! th-birth-xy-ht (hash-ref th 'id 0)
               (lambda ()
                 (cons (exact->inexact (hash-ref th 'x base-x))
                       (exact->inexact (hash-ref th 'y base-y))))))
  (define legal-own-gather-th-pts
    (for/list ([th (in-list (frame-perception-ally-ths step-fp))]
               #:when (and (hash? th)
                           (>= (exact->inexact (hash-ref th 'build-progress 1.0)) 0.85) ; pro-data: >=0.85 build-progress coming-online pre-split threshold
                           (not (eq? (hash-ref th 'flying? #f) #t))
                           (not (eq? (hash-ref th 'is-flying #f) #t))
                           (real? (hash-ref th 'x #f))
                           (real? (hash-ref th 'y #f))))
      (cons (exact->inexact (hash-ref th 'x base-x))
            (exact->inexact (hash-ref th 'y base-y)))))
  (define built-in-place-own-th-pts
    (for/fold ([acc '()]) ([th (in-list (frame-perception-ally-ths step-fp))])
      (if (and (hash? th)
               (>= (exact->inexact (hash-ref th 'build-progress 1.0)) 0.85) ; pro-data: >=0.85 build-progress nearly-ready threshold
               (not (eq? (hash-ref th 'flying? #f) #t))
               (not (eq? (hash-ref th 'is-flying #f) #t))
               (real? (hash-ref th 'x #f))
               (real? (hash-ref th 'y #f)))
          (let* ([tid (hash-ref th 'id 0)] ; physics: 0 null tag
                 [thx (exact->inexact (hash-ref th 'x base-x))]
                 [thy (exact->inexact (hash-ref th 'y base-y))]
                 [bpt (if (> tid 0) (hash-ref th-birth-xy-ht tid #f) (cons thx thy))])
            (if (and bpt (<= (fast-dist2d thx thy (car bpt) (cdr bpt)) 3.0)) ; physics: <=3.0t matches auditor birth-pinned th-utag->vec
                (cons bpt acc)
                acc))
          acc)))
  (define own-ready-th-pts
    (if (pair? real-ready-th-pts)
        real-ready-th-pts
        (list (cons base-x base-y))))
  (define (min-dist-to-own-th wx wy)
    (for/fold ([bd +inf.0]) ([pt (in-list own-ready-th-pts)]) ; physics: +inf.0 initial min dist
      (min bd (fast-dist2d wx wy (car pt) (cdr pt)))))
  (define (per-base-macro-id-at px py)
    (define ths (frame-perception-ally-ths step-fp))
    (if (pair? ths)
        (let-values ([(best-idx best-d)
                      (for/fold ([bi 1] [bd +inf.0]) ; physics: 1-based base index
                                ([th (in-list ths)]
                                 [idx (in-naturals 1)]) ; physics: 1-based base index
                        (define d
                          (fast-dist2d px py
                                       (exact->inexact (hash-ref th 'x base-x))
                                       (exact->inexact (hash-ref th 'y base-y))))
                        (if (< d bd) (values idx d) (values bi bd)))])
          (string->symbol (format "base-macro-~a" best-idx)))
        'base-macro-1))

  ;; Instance-scoped allied worker/structure HP+shield loss timestamps and 2,688f (120s)
  ;; structure-death corpse coordinates (`recent-bldg-death-sites`).
  (define ally-dmg-frame-ht
    (hash-ref! (rt-l2-scratch rt) 'v2-ally-last-dmg-frame-ht (lambda () (make-hasheqv))))
  (define prev-ehp-ht (rt-prev-unit-ehp rt))
  (for ([rec (in-list (append workers ally-bldgs))] #:when (hash? rec))
    (define uid (hash-ref rec 'id 0)) ; physics: 0 null tag
    (when (> uid 0) ; physics: positive SC2 unit tag
      (define cur-ehp (exact->inexact (safe-finite-real (unit-total-hp-and-shield rec) 45.0))) ; physics: 45.0 worker HP default
      (define prev-ehp (hash-ref prev-ehp-ht uid #f))
      (when (and prev-ehp (< cur-ehp (- prev-ehp 0.5))) ; physics: >0.5 net HP+shield drop marks active hit
        (hash-set! ally-dmg-frame-ht uid frame))
      (hash-set! prev-ehp-ht uid cur-ehp)))
  (define prev-bldgs-ht (rt-prev-ally-bldgs rt))
  (define ally-bt-top (frame-perception-ally-by-tag step-fp))
  (define dead-tags-top
    (let ([dt (hash-ref obs 'dead-unit-tags '())])
      (if (list? dt) (list->seteqv (filter exact-positive-integer? dt)) (seteqv))))
  (define recent-bldg-death-sites
    (let ([kept (filter (lambda (v) (and (vector? v) (> (vector-ref v 2) frame)))
                        (hash-ref (rt-l2-scratch rt) 'v2-recent-bldg-death-sites '()))])
      (if (or cold-init-or-rewind? synth-snapshot-jump?)
          kept
          (for/fold ([acc kept]) ([(bid pvec) (in-hash prev-bldgs-ht)])
            (define psym (vector-ref pvec 0))
            (define pbx (vector-ref pvec 1))
            (define pby (vector-ref pvec 2))
            (define pf (vector-ref pvec 3))
            (if (and (not (and (hash? ally-bt-top) (hash-has-key? ally-bt-top bid)))
                     (or (set-member? dead-tags-top bid)
                         (and (<= (- frame pf) 64) ; physics: <=64f contiguous step window
                              (not (ormap (lambda (cb)
                                            (and (hash? cb)
                                                 (<= (fast-dist2d pbx pby
                                                                  (exact->inexact (hash-ref cb 'x -9999.0))
                                                                  (exact->inexact (hash-ref cb 'y -9999.0)))
                                                     2.5))) ; physics: 2.5t same-pad morph replacement radius
                                          ally-bldgs)))))
                (cons (vector pbx pby (+ frame 2688) psym) ; pro-data: 2688f (120.0s) corpse rebuild exclusion TTL
                      (filter (lambda (v) (> (fast-dist2d pbx pby (vector-ref v 0) (vector-ref v 1)) 3.0)) acc))
                acc)))))
  (hash-set! (rt-l2-scratch rt) 'v2-recent-bldg-death-sites recent-bldg-death-sites)
  (define recent-th-death-sites
    (let ([kept-th
           (filter (lambda (v)
                     (and (vector? v)
                          (>= frame (vector-ref v 2))
                          (< (- frame (vector-ref v 2)) 2688))) ; pro-data: 2688f (120.0s) destroyed-TownHall pad cooldown
                   (hash-ref (rt-l2-scratch rt) 'v2-recent-th-death-sites '()))])
      (if (or cold-init-or-rewind? synth-snapshot-jump?)
          kept-th
          (for/fold ([acc kept-th]) ([(bid pvec) (in-hash prev-bldgs-ht)])
            (define psym (vector-ref pvec 0))
            (define pbx (vector-ref pvec 1))
            (define pby (vector-ref pvec 2))
            (define pf (vector-ref pvec 3))
            (if (and (memq psym '(hatchery lair hive nexus command-center orbital-command planetary-fortress))
                     (not (and (hash? ally-bt-top) (hash-has-key? ally-bt-top bid)))
                     (or (set-member? dead-tags-top bid)
                         (and (<= (- frame pf) 64) ; physics: <=64f contiguous step window
                              (not (ormap (lambda (cb)
                                            (and (hash? cb)
                                                 (<= (fast-dist2d pbx pby
                                                                  (exact->inexact (hash-ref cb 'x -9999.0))
                                                                  (exact->inexact (hash-ref cb 'y -9999.0)))
                                                     2.5))) ; physics: 2.5t same-pad morph replacement radius
                                          ally-bldgs)))))
                (cons (vector pbx pby frame)
                      (filter (lambda (v) (> (fast-dist2d pbx pby (vector-ref v 0) (vector-ref v 1)) 5.0)) acc))
                acc)))))
  (hash-set! (rt-l2-scratch rt) 'v2-recent-th-death-sites recent-th-death-sites)
  (hash-clear! prev-bldgs-ht)
  (for ([b (in-list ally-bldgs)] #:when (hash? b))
    (define bid (hash-ref b 'id 0)) ; physics: 0 null tag
    (define raw-bs (unit-type-sym b))
    (when (and (> bid 0)
               (not (eq? (hash-ref b 'in-transit? #f) #t))
               (not (eq? (hash-ref b 'flying? #f) #t))
               (not (eq? (hash-ref b 'is-flying #f) #t))
               (not (memq raw-bs '(creep-tumor creep-tumor-queen creep-tumor-burrowed)))
               (real? (hash-ref b 'x #f)) (real? (hash-ref b 'y #f)))
      (hash-set! prev-bldgs-ht bid
                 (vector (fast-canonical-structure-sym raw-bs)
                         (exact->inexact (hash-ref b 'x base-x))
                         (exact->inexact (hash-ref b 'y base-y))
                         frame))))

  ;; Universal FP-4a mineral-gather legality filter: collect known/believed enemy TownHall
  ;; coordinates and forbid HARVEST_GATHER unless an owned ready/coming-online (>=0.85) non-flying
  ;; TownHall sits within <= 14.5t AND no known enemy TownHall lies within <= 19.0t.
  (define known-enemy-th-pts
    (let ([raw-eths
           (append
            (for/list ([eth (in-list (frame-perception-enemy-ths step-fp))]
                       #:when (and (hash? eth)
                                   (real? (hash-ref eth 'x #f))
                                   (real? (hash-ref eth 'y #f))))
              (cons (exact->inexact (hash-ref eth 'x enemy-x))
                    (exact->inexact (hash-ref eth 'y enemy-y))))
            (for/list ([eb (in-list enemy-bldgs)]
                       #:when (and (hash? eb)
                                   (memq (fast-canonical-structure-sym (unit-type-sym eb))
                                         '(hatchery lair hive nexus command-center
                                           orbital-command planetary-fortress
                                           command-center-flying orbital-command-flying))
                                   (real? (hash-ref eb 'x #f))
                                   (real? (hash-ref eb 'y #f))))
              (cons (exact->inexact (hash-ref eb 'x enemy-x))
                    (exact->inexact (hash-ref eb 'y enemy-y))))
            (if b-owm
                (for/list ([pt (in-list (owm-confirmed-enemy-base-pts b-owm))]
                           #:when (and (pair? pt) (real? (car pt)) (real? (cdr pt))))
                  (cons (exact->inexact (car pt)) (exact->inexact (cdr pt))))
                '()))])
      (filter (lambda (ep)
                (not (ormap (lambda (tp)
                              (<= (fast-dist2d (car ep) (cdr ep) (car tp) (cdr tp)) 10.0)) ; physics: <=10.0t recaptured by own TH
                            legal-own-gather-th-pts)))
              raw-eths)))
  (define has-relocated-own-th?
    (< (length built-in-place-own-th-pts) (length legal-own-gather-th-pts)))
  (define fogged-reloc-hazard-pad-pts
    (if (not (eq? race 'Terran))
        '() ; physics: only Terran CommandCenter/OrbitalCommand can lift & relocate
        (let ([ally-grid-fp4 (frame-perception-ally-all-grid step-fp)]
              [raw-map-pads
               (append
                (for/fold ([acc '()]) ([p (in-list expansion-pads)])
                  (cond
                    [(and (pair? p) (real? (car p)) (real? (cdr p)))
                     (cons (cons (exact->inexact (car p)) (exact->inexact (cdr p))) acc)]
                    [(and (hash? p) (real? (hash-ref p 'x #f)) (real? (hash-ref p 'y #f)))
                     (cons (cons (exact->inexact (hash-ref p 'x)) (exact->inexact (hash-ref p 'y))) acc)]
                    [else acc]))
                (if (and (hash-has-key? obs 'enemy-x) (hash-has-key? obs 'enemy-y))
                    (list (cons enemy-x enemy-y))
                    '())
                (if (and (hash-has-key? obs 'enemy-natural-x) (hash-has-key? obs 'enemy-natural-y))
                    (list (cons enemy-exp-x enemy-exp-y))
                    '()))])
          (filter
           (lambda (pt)
             (define px (car pt))
             (define py (cdr pt))
             (and (andmap (lambda (tp)
                            (> (fast-dist2d px py (car tp) (cdr tp)) 10.0)) ; physics: >10.0t excludes own occupied/relocated pad
                          legal-own-gather-th-pts)
                  (not (and (fp-grid-ormap-within
                             ally-grid-fp4 px py 9.0 ; physics: <=9.0t live allied sight confirms pad clear
                             (lambda (ae _d2)
                               (define au (fp-entry-unit ae))
                               (not (and (hash? au) (eq? (hash-ref au 'in-transit? #f) #t))))
                             #:include-bldgs? #t)
                            (not (ormap (lambda (ep)
                                          (<= (fast-dist2d px py (car ep) (cdr ep)) 10.0)) ; physics: 0 enemy TownHalls on visible pad
                                        known-enemy-th-pts))))))
           raw-map-pads))))
  (define (runtime-mineral-legal-for-gather? mx my mcontents)
    (and (> mcontents 0) ; physics: >0M remaining mineral contents
         (pair? legal-own-gather-th-pts)
         (or (ormap (lambda (bp)
                      (<= (fast-dist2d mx my (car bp) (cdr bp)) 14.0)) ; physics: <=14.0t built-in-place own TH (<15.0t auditor bound)
                    built-in-place-own-th-pts)
             (and has-relocated-own-th?
                  (ormap (lambda (tp)
                           (<= (fast-dist2d mx my (car tp) (cdr tp))
                               wsat:SC2-LEGAL-MINERAL-OWN-TH-MAX-DIST))
                         legal-own-gather-th-pts)
                  (andmap (lambda (ep)
                            (> (fast-dist2d mx my (car ep) (cdr ep)) 19.5)) ; physics: >19.5t clearance from known enemy THs on relocated CC
                          known-enemy-th-pts)
                  (andmap (lambda (fp-pt)
                            (> (fast-dist2d mx my (car fp-pt) (cdr fp-pt)) 19.5)) ; physics: >19.5t clearance from fogged neighbor pads on relocated CC
                          fogged-reloc-hazard-pad-pts)))))

  ;; Zero-Economy Zombie Lingering detector (#5176675): when workers == 0, minerals < 50,
  ;; zero active worker trains / affordable larva / MULE recovery, and frame > 6720 (5:00),
  ;; enter clean last-stand mode so surviving units rally instead of idling for 14 minutes.
  (define raw-obs-minerals (safe-nonneg-int (hash-ref obs 'minerals 0) 0)) ; physics: 0M floor
  (define active-worker-trains
    (+ (for/sum ([b (in-list ally-bldgs)] #:when (hash? b))
         (define top-ab (safe-nonneg-int (hash-ref b 'order-ability-id 0) 0)) ; physics: 0 null ability
         (define ords (hash-ref b 'orders '()))
         (+ (if (memv top-ab '(524 1006 1342)) 1 0) ; physics: 524 SCV, 1006 Probe, 1342 Drone
            (if (list? ords)
                (for/sum ([o (in-list ords)] #:when (hash? o))
                  (define oab
                    (safe-nonneg-int (hash-ref o 'ability-id (hash-ref o 'ability_id 0)) 0)) ; physics: 0 null ability
                  (if (and (memv oab '(524 1006 1342)) (not (= oab top-ab))) 1 0)) ; physics: avoid double-counting top order
                0)))
       (for/sum ([u (in-list ally-units)] #:when (hash? u))
         (define usym (fast-canonical-unit-sym (unit-type-sym u)))
         (define uab (safe-nonneg-int (hash-ref u 'order-ability-id 0) 0)) ; physics: 0 null ability
         (if (or (eq? usym 'egg) (= uab 1342)) 1 0)) ; physics: Zerg Drone egg morph
       (safe-nonneg-int (hash-ref obs 'pending-workers 0) 0))) ; physics: 0 pending workers default
  (define affordable-larva-workers
    (if (>= raw-obs-minerals 50) ; physics: 50M SC2 worker mineral cost
        (+ (for/sum ([u (in-list ally-units)] #:when (hash? u))
             (if (eq? (fast-canonical-unit-sym (unit-type-sym u)) 'larva) 1 0)) ; physics: Larva count
           (safe-nonneg-int (hash-ref obs 'larva-count 0) 0)) ; physics: 0 larva-count default
        0)) ; physics: <50M cannot morph a Drone from idle Larva
  (define terran-mule-recovery?
    (and (eq? race 'Terran)
         (pair? real-ready-th-pts)
         (or (ormap (lambda (u)
                      (and (hash? u)
                           (eq? (fast-canonical-unit-sym (unit-type-sym u)) 'mule)))
                    ally-units)
             (ormap (lambda (b)
                      (and (hash? b)
                           (eq? (fast-canonical-structure-sym (unit-type-sym b)) 'orbital-command)
                           (>= (safe-finite-real (hash-ref b 'energy 0.0) 0.0) 50.0))) ; physics: 50 energy Calldown MULE
                    ally-bldgs))))
  (define zero-econ-last-stand?
    (and (not skip-bo?)
         (> frame 6720) ; pro-data: 6720f = 5:00 LotV game clock
         (null? workers)
         (< raw-obs-minerals 50) ; physics: <50M insufficient for any SC2 worker
         (= active-worker-trains 0) ; physics: 0 workers in production
         (= affordable-larva-workers 0) ; physics: 0 affordable Larva morphs
         (not terran-mule-recovery?)))
  (hash-set! (rt-l2-scratch rt) 'zero-econ-last-stand? zero-econ-last-stand?)

  ;; Synchronize clean enemy capital-air counts and observed/inferred upgrade sets across
  ;; visible enemy units, Mirror-Mind, and OWM so Macro and Tactics react immediately
  ;; to mass capital-air (FastBC / Carrier / Tempest / BroodLord) and enemy upgrades (Ghost / +2/+2).
  (define vis-cap-air-cnt 0)
  (define vis-cap-air-val 0.0)
  (define vis-enemy-upg-set (mutable-seteq))
  (define vis-max-atk 0)
  (define vis-max-arm 0)
  (define vis-max-shd 0)
  (define (add-tiered-upgs! s1 s2 s3 lvl)
    (when (>= lvl 1) (set-add! vis-enemy-upg-set s1)) ; physics: +1 upgrade tier
    (when (>= lvl 2) (set-add! vis-enemy-upg-set s2)) ; physics: +2 upgrade tier
    (when (>= lvl 3) (set-add! vis-enemy-upg-set s3))) ; physics: +3 upgrade tier
  (for ([eu (in-list enemy-units)]
        #:when (and (hash? eu)
                    (not (eq? (hash-ref eu 'is-hallucination #f) #t))
                    (not (eq? (hash-ref eu 'hallucination? #f) #t))
                    (not (eq? (hash-ref eu 'changeling? #f) #t))))
    (define esym (fast-canonical-unit-sym (unit-type-sym eu)))
    (when (memq esym '(battlecruiser carrier tempest brood-lord broodlord mothership))
      (set! vis-cap-air-cnt (add1 vis-cap-air-cnt))
      (define cp (sc2-unit-total-cost-pair esym '(400 . 250))) ; physics: 400M/250G capital ship fallback cost
      (set! vis-cap-air-val
            (+ vis-cap-air-val
               (exact->inexact (car cp))
               (* 1.5 (exact->inexact (cdr cp))))) ; physics: 1.5x gas combat value weight
      (when b-owm
        (define cap-beacon
          (case esym
            [(battlecruiser) 'fusion-core]
            [(carrier tempest mothership) 'fleet-beacon]
            [else 'greater-spire]))
        (set-add! (opponent-world-model-implied-tech-set b-owm) cap-beacon)))
    (when (and b-owm (eq? esym 'ghost))
      (set-add! (opponent-world-model-implied-tech-set b-owm) 'ghost-academy))
    (define atk-l
      (min 3 (safe-nonneg-int (hash-ref eu 'attack-upgrade-level (hash-ref eu 'atk-upg 0)) 0))) ; physics: 0..3 SC2 weapon upgrade tier
    (define arm-l
      (min 3 (safe-nonneg-int (hash-ref eu 'armor-upgrade-level (hash-ref eu 'arm-upg 0)) 0))) ; physics: 0..3 SC2 armor upgrade tier
    (define shd-l
      (min 3 (safe-nonneg-int (hash-ref eu 'shield-upgrade-level (hash-ref eu 'shd-upg 0)) 0))) ; physics: 0..3 SC2 shield upgrade tier
    (when (> atk-l vis-max-atk) (set! vis-max-atk atk-l))
    (when (> arm-l vis-max-arm) (set! vis-max-arm arm-l))
    (when (> shd-l vis-max-shd) (set! vis-max-shd shd-l))
    (when (> atk-l 0) ; physics: >0 active weapon upgrade
      (cond
        [(memq esym '(battlecruiser viking viking-fighter banshee liberator liberator-ag raven medivac))
         (add-tiered-upgs! 'terran-ship-weapons-1 'terran-ship-weapons-2 'terran-ship-weapons-3 atk-l)]
        [(memq esym '(siege-tank siege-tank-sieged hellion hellbat cyclone thor widow-mine viking-assault))
         (add-tiered-upgs! 'terran-vehicle-weapons-1 'terran-vehicle-weapons-2 'terran-vehicle-weapons-3 atk-l)]
        [(memq esym '(marine marauder reaper ghost scv))
         (add-tiered-upgs! 'terran-infantry-weapons-1 'terran-infantry-weapons-2 'terran-infantry-weapons-3 atk-l)]
        [(memq esym '(phoenix void-ray voidray oracle carrier tempest mothership))
         (add-tiered-upgs! 'protoss-air-weapons-1 'protoss-air-weapons-2 'protoss-air-weapons-3 atk-l)]
        [(memq esym '(zealot stalker sentry adept immortal colossus archon dark-templar high-templar probe))
         (add-tiered-upgs! 'protoss-ground-weapons-1 'protoss-ground-weapons-2 'protoss-ground-weapons-3 atk-l)]
        [(memq esym '(mutalisk corruptor brood-lord broodlord))
         (add-tiered-upgs! 'zerg-flyer-attacks-1 'zerg-flyer-attacks-2 'zerg-flyer-attacks-3 atk-l)]
        [(memq esym '(roach ravager hydralisk lurker lurker-mp queen))
         (add-tiered-upgs! 'zerg-missile-attacks-1 'zerg-missile-attacks-2 'zerg-missile-attacks-3 atk-l)]
        [(memq esym '(zergling baneling ultralisk drone))
         (add-tiered-upgs! 'zerg-melee-attacks-1 'zerg-melee-attacks-2 'zerg-melee-attacks-3 atk-l)]))
    (when (> arm-l 0) ; physics: >0 active armor upgrade
      (cond
        [(memq esym '(battlecruiser viking viking-fighter viking-assault banshee liberator liberator-ag
                      raven medivac siege-tank siege-tank-sieged hellion hellbat cyclone thor widow-mine))
         (add-tiered-upgs! 'terran-vehicle-and-ship-plating-1
                           'terran-vehicle-and-ship-plating-2
                           'terran-vehicle-and-ship-plating-3
                           arm-l)]
        [(memq esym '(marine marauder reaper ghost scv))
         (add-tiered-upgs! 'terran-infantry-armor-1 'terran-infantry-armor-2 'terran-infantry-armor-3 arm-l)]
        [(memq esym '(phoenix void-ray voidray oracle carrier tempest mothership warp-prism observer))
         (add-tiered-upgs! 'protoss-air-armor-1 'protoss-air-armor-2 'protoss-air-armor-3 arm-l)]
        [(memq esym '(zealot stalker sentry adept immortal colossus disruptor archon dark-templar high-templar probe))
         (add-tiered-upgs! 'protoss-ground-armor-1 'protoss-ground-armor-2 'protoss-ground-armor-3 arm-l)]
        [(memq esym '(mutalisk corruptor brood-lord broodlord overlord overseer viper))
         (add-tiered-upgs! 'zerg-flyer-carapace-1 'zerg-flyer-carapace-2 'zerg-flyer-carapace-3 arm-l)]
        [(memq esym '(zergling baneling roach ravager hydralisk lurker lurker-mp infestor swarm-host ultralisk queen drone))
         (add-tiered-upgs! 'zerg-ground-carapace-1 'zerg-ground-carapace-2 'zerg-ground-carapace-3 arm-l)]))
    (when (> shd-l 0) ; physics: >0 active Protoss shield upgrade
      (add-tiered-upgs! 'protoss-shields-1 'protoss-shields-2 'protoss-shields-3 shd-l))
    (define clk-state (hash-ref eu 'cloak 0)) ; physics: 0 uncloaked default
    (define cloaked?
      (or (eqv? clk-state 1) ; physics: CloakState=1 Cloaked
          (eqv? clk-state 2) ; physics: CloakState=2 CloakedDetected
          (eq? clk-state 'cloaked)
          (eq? (hash-ref eu 'cloaked? #f) #t)))
    (when cloaked?
      (cond
        [(eq? esym 'ghost) (set-add! vis-enemy-upg-set 'personal-cloaking)]
        [(eq? esym 'banshee) (set-add! vis-enemy-upg-set 'cloaking-field)])))
  (define mm-step-st (live-bot-runtime-mirror-mind rt))
  (define mm-step-tech (and mm-step-st (mirror-mind-state-last-tech-observation mm-step-st)))
  (when mm-step-tech
    (for ([u (in-list (enemy-tech-observation-observed-upgrades mm-step-tech))] #:when (symbol? u))
      (set-add! vis-enemy-upg-set u))
    (set! vis-max-atk (max vis-max-atk (enemy-tech-observation-max-enemy-atk-upgrade mm-step-tech)))
    (set! vis-max-arm (max vis-max-arm (enemy-tech-observation-max-enemy-arm-upgrade mm-step-tech)))
    (set! vis-max-shd (max vis-max-shd (enemy-tech-observation-max-enemy-shd-upgrade mm-step-tech))))
  (let ([raw-eu (hash-ref obs 'enemy-upgrades (hash-ref obs 'observed-enemy-upgrades '()))])
    (when (list? raw-eu)
      (for ([u (in-list raw-eu)] #:when (symbol? u))
        (set-add! vis-enemy-upg-set u))))
  (when b-owm
    (for ([u (in-list (owm-calibrated-upgrades b-owm))] #:when (symbol? u))
      (set-add! vis-enemy-upg-set u))
    (for ([u (in-set vis-enemy-upg-set)])
      (set-add! (opponent-world-model-observed-upgrades-set b-owm) u))
    (when (> vis-max-atk (opponent-world-model-max-atk-upg b-owm))
      (set-opponent-world-model-max-atk-upg! b-owm vis-max-atk))
    (when (> vis-max-arm (opponent-world-model-max-arm-upg b-owm))
      (set-opponent-world-model-max-arm-upg! b-owm vis-max-arm))
    (when (> vis-max-shd (opponent-world-model-max-shd-upg b-owm))
      (set-opponent-world-model-max-shd-upg! b-owm vis-max-shd)))
  (define owm-cap-bd (if b-owm (owm-capital-and-siege-breakdown b-owm) (hasheq)))
  (define clean-enemy-capital-air-count
    (max vis-cap-air-cnt (safe-nonneg-int (hash-ref owm-cap-bd 'capital-air-count 0) 0))) ; physics: 0 floor
  (define clean-enemy-capital-air-value
    (max vis-cap-air-val
         (exact->inexact (safe-finite-real (hash-ref owm-cap-bd 'capital-air-val 0.0) 0.0)))) ; physics: 0.0 floor
  (define clean-enemy-upgrades
    (if b-owm
        (set->list (opponent-world-model-observed-upgrades-set b-owm))
        (set->list vis-enemy-upg-set)))
  (define clean-enemy-max-atk
    (if b-owm (opponent-world-model-max-atk-upg b-owm) vis-max-atk))
  (define clean-enemy-max-arm
    (if b-owm (opponent-world-model-max-arm-upg b-owm) vis-max-arm))
  (define clean-enemy-max-shd
    (if b-owm (opponent-world-model-max-shd-upg b-owm) vis-max-shd))

  ;; Reconcile leased scout / returning-worker deaths and safe `<= 14.0t` own-TownHall handback
  ;; up front so `pick-builder-worker` sees exact active mission ownership.
  (define scout-st-top (rt-scout-state rt))
  (define ret-wht
    (let ([existing (hash-ref scout-st-top 'v2-returning-worker-ht #f)])
      (if (hash? existing)
          existing
          (let ([ht (make-hasheqv)])
            (hash-set! scout-st-top 'v2-returning-worker-ht ht)
            ht))))
  (for ([rwid (in-list (hash-keys ret-wht))])
    (define rw (hash-ref workers-by-id rwid #f))
    (when (or (not rw)
              (<= (min-dist-to-own-th (exact->inexact (hash-ref rw 'x base-x))
                                      (exact->inexact (hash-ref rw 'y base-y)))
                  14.0)) ; physics: <=14.0t inside own ready TownHall safe gather zone
      (hash-remove! ret-wht rwid)))
  (let ([swid0 (hash-ref scout-st-top 'v2-scout-worker-id #f)])
    (when swid0
      (define sw0 (hash-ref workers-by-id swid0 #f))
      (cond
        [(not sw0)
         (hash-remove! scout-st-top 'v2-scout-worker-id)
         (hash-remove! scout-st-top 'v2-scout-phase)
         (hash-remove! ret-wht swid0)]
        [(and (eq? (hash-ref scout-st-top 'v2-scout-phase 'to-enemy-nat) 'returning-home)
              (<= (min-dist-to-own-th (exact->inexact (hash-ref sw0 'x base-x))
                                      (exact->inexact (hash-ref sw0 'y base-y)))
                  14.0)) ; physics: <=14.0t safely arrived at own ready TownHall
         (hash-remove! scout-st-top 'v2-scout-worker-id)
         (hash-remove! scout-st-top 'v2-scout-phase)
         (hash-remove! ret-wht swid0)])))

  ;; Reconcile rejected placement sites (`'action-errors` + `'wire-placement-refusals`) &
  ;; Unified 5-State Construction Lifecycle (`'walking-to-reveal`, `'issued-build`,
  ;; `'halted`, `'under-construction`, `'completed`) BEFORE Stage 2 macro budgeting!
  (define ctable (rt-construction-table rt))
  (define rej-sites-ht (rt-rejected-sites-ht rt))
  (for ([rk (in-list (hash-keys rej-sites-ht))])
    (when (<= (hash-ref rej-sites-ht rk 0) frame) ; physics: expired site blacklist entry
      (hash-remove! rej-sites-ht rk)))
  (define early-creep-ref
    (and (not (eq? race 'Zerg))
         (placement:extract-simcity-creep-ref (hash-ref obs 'map-grids #f))))
  (define (early-site-crept-for-nonzerg? bsym cx cy)
    (and (procedure? early-creep-ref)
         (let ([cs (fast-canonical-structure-sym bsym)])
           (and (not (memq cs '(refinery assimilator refinery-rich assimilator-rich)))
                (let ([hw (cond
                            [(memq cs '(command-center orbital-command planetary-fortress nexus)) 2.5] ; physics: 5x5 TownHall half-width
                            [(memq cs '(supply-depot supply-depot-lowered pylon missile-turret
                                        photon-cannon shield-battery sensor-tower dark-shrine)) 1.0] ; physics: 2x2 half-width
                            [else 1.5])]) ; physics: 3x3 half-width
                  (not (placement:footprint-free-of-creep? cx cy hw hw early-creep-ref)))))))

  (define obs-action-errors
    (let ([ae (hash-ref obs 'action-errors '())])
      (if (list? ae) ae '())))
  (define error-actor-ids (mutable-seteqv))
  (for ([ae (in-list obs-action-errors)] #:when (hash? ae))
    (define e-uid
      (safe-nonneg-int (hash-ref ae 'unit-tag (hash-ref ae 'unit-id 0)) 0)) ; physics: 0 null tag
    (define e-res
      (safe-nonneg-int (hash-ref ae 'result (hash-ref ae 'error 0)) 0)) ; physics: 0 null error code
    (when (and (> e-uid 0) ; physics: positive unit tag
               (or (<= 40 e-res 69) ; physics: error.proto placement/tech/warp refusal codes 40..69
                   (= e-res 84) ; physics: MustTargetVisibleLocation = 84
                   (= e-res 85))) ; physics: MustTargetWalkableLocation = 85
      (set-add! error-actor-ids e-uid)))

  (for ([ck (in-list (hash-keys ctable))])
    (define crec (hash-ref ctable ck #f))
    (when (vector? crec)
      (define c-state (vector-ref crec 0)) ; governor-param: slot 0 lifecycle state
      (define c-sym (vector-ref crec 1)) ; governor-param: slot 1 canonical structure sym
      (define c-wid (vector-ref crec 3)) ; governor-param: slot 3 builder worker tag
      (define c-tx (vector-ref crec 5)) ; governor-param: slot 5 target X
      (define c-ty (vector-ref crec 6)) ; governor-param: slot 6 target Y
      (define c-start (vector-ref crec 9)) ; governor-param: slot 9 started frame
      (define c-last-cmd (vector-ref crec 10)) ; governor-param: slot 10 last wire command frame
      (define real-bldg
        (findf (lambda (b)
                 (and (hash? b)
                      (not (eq? (hash-ref b 'in-transit? #f) #t))
                      (eq? (fast-canonical-structure-sym (unit-type-sym b)) c-sym)
                      (<= (fast-dist2d c-tx c-ty
                                       (exact->inexact (hash-ref b 'x -999.0)) ; physics: -999 off-map sentinel
                                       (exact->inexact (hash-ref b 'y -999.0))) ; physics: -999 off-map sentinel
                          5.0))) ; physics: <=5.0t structure placement match radius
               ally-bldgs))
      (cond
        [(set-member? error-actor-ids c-wid)
         (hash-set! rej-sites-ht
                    (cons (exact-round c-tx) (exact-round c-ty))
                    (+ frame 672)) ; governor-param: 672f (30.0s) failed build site blacklist TTL
         (hash-remove! ctable ck)]
        [real-bldg
         (define bp (exact->inexact (hash-ref real-bldg 'build-progress 1.0))) ; physics: 1.0 complete progress
         (cond
           [(>= bp SC2-BUILD-COMPLETE-PROGRESS)
            (hash-remove! ctable ck)]
           [(eq? (hash-ref real-bldg 'halted #f) #t)
            (vector-set! crec 0 'halted)] ; governor-param: transition -> 'halted
           [else
            (vector-set! crec 0 'under-construction)])] ; governor-param: transition -> 'under-construction
        [(memq c-state '(halted under-construction))
         ;; Foundation vanished (destroyed or cancelled)
         (hash-remove! ctable ck)]
        [else
         (define w-rec (hash-ref workers-by-id c-wid #f))
         (define c-proxy-or-far?
           (or (and (> (vector-length crec) 11) (eq? (vector-ref crec 11) #t)) ; governor-param: slot 11 proxy build flag
               (> (fast-dist2d base-x base-y c-tx c-ty) 32.0))) ; physics: >32.0t cross-map forward/proxy build walk
         (define max-walk-ttl (if c-proxy-or-far? 1008 448)) ; physics: 1008f (45.0s) cross-map walk TTL vs 448f (20.0s) local TTL
         (cond
           [(and (eq? c-state 'walking-to-reveal)
                 (early-site-crept-for-nonzerg? c-sym c-tx c-ty))
            (hash-set! rej-sites-ht
                       (cons (exact-round c-tx) (exact-round c-ty))
                       (+ frame 448)) ; governor-param: 448f (20.0s) crept site blacklist TTL
            (hash-remove! ctable ck)]
           [(or (not w-rec) (> (- frame c-start) max-walk-ttl))
            (hash-remove! ctable ck)]
           [(and (eq? c-state 'issued-build)
                 (>= (- frame c-last-cmd) 24) ; governor-param: 24f (~1.1s) engine order confirmation window
                 (not (worker-has-engine-build-order? w-rec)))
            (define wx (exact->inexact (hash-ref w-rec 'x base-x)))
            (define wy (exact->inexact (hash-ref w-rec 'y base-y)))
            (when (<= (fast-dist2d wx wy c-tx c-ty) 5.0) ; physics: <=5.0t arrived at blocked build site
              (hash-set! rej-sites-ht
                         (cons (exact-round c-tx) (exact-round c-ty))
                         (+ frame 448))) ; governor-param: 448f (20.0s) blocked site blacklist TTL
            (hash-remove! ctable ck)]
           [else
            (set-add! claimed-builders c-wid)])])))

  ;; Reconcile Zerg `used-tumors`, maturation cooldowns (`256f` when observed incomplete),
  ;; and `action-errors` / `48f` retry recovery (retiring `tid` ONLY on confirmed spread).
  (define tumor-backoff-ht
    (hash-ref! (rt-l2-scratch rt) 'v2-tumor-backoff-ht (lambda () (make-hasheqv))))
  (define tumor-birth-ht
    (hash-ref! (rt-l2-scratch rt) 'v2-tumor-birth-ht (lambda () (make-hasheqv))))
  (define tumor-attempt-ht
    (hash-ref! (rt-l2-scratch rt) 'v2-tumor-attempt-ht (lambda () (make-hasheqv))))
  (define any-error-actor-ids (mutable-seteqv))
  (for ([ae (in-list obs-action-errors)] #:when (hash? ae))
    (define e-uid (safe-nonneg-int (hash-ref ae 'unit-tag (hash-ref ae 'unit-id 0)) 0)) ; physics: 0 null tag
    (define e-res (safe-nonneg-int (hash-ref ae 'result (hash-ref ae 'error 0)) 0)) ; physics: 0 null error code
    (when (and (> e-uid 0) (> e-res 0)) ; physics: non-zero SC2 ActionResult error
      (set-add! any-error-actor-ids e-uid)))
  (define all-ally-tumor-recs
    (let* ([seen-tids (mutable-seteqv)]
           [already-sanitized? (eq? (hash-ref obs '__sanitized? #f) #t)]
           [raw-ct (hash-ref raw-obs 'ally-creep-tumors (hash-ref obs 'ally-creep-tumors '()))]
           [extra-tumors
            (cond
              [(not (list? raw-ct)) '()]
              [already-sanitized? raw-ct]
              [else (for/list ([r (in-list raw-ct)] #:when (hash? r)) (sanitize-bldg-record r base-x base-y))])]
           [cand-pool (if already-sanitized?
                          (append bldg-tumor-recs extra-tumors)
                          (append bldg-tumor-recs extra-tumors ally-units))])
      (for/fold ([acc '()] #:result (reverse acc))
                ([r (in-list cand-pool)]
                 #:when (and (hash? r)
                             (memq (unit-type-sym r) '(creep-tumor creep-tumor-queen creep-tumor-burrowed))))
        (define tid (hash-ref r 'id 0)) ; physics: 0 null tag
        (if (and (> tid 0) (not (set-member? seen-tids tid)))
            (begin (set-add! seen-tids tid) (cons r acc))
            acc))))
  (let ([used-tumors (live-bot-runtime-used-creep-tumors rt)])
    (when (set-mutable? used-tumors)
      (for ([b (in-list all-ally-tumor-recs)])
        (define tid (hash-ref b 'id 0)) ; physics: 0 null tag
        (define tsym (unit-type-sym b))
        (when (and (> tid 0) ; physics: positive tumor tag
                   (not (and (set-member? used-tumors tid)
                             (not (set-member? any-error-actor-ids tid))))
                   (memq tsym '(creep-tumor creep-tumor-queen creep-tumor-burrowed)))
          (define bp (exact->inexact (hash-ref b 'build-progress 1.0))) ; physics: 1.0 complete default
          (cond
            [(or (< bp SC2-BUILD-COMPLETE-PROGRESS)
                 (memq tsym '(creep-tumor creep-tumor-queen)))
             (hash-set! tumor-birth-ht tid (+ frame 256))] ; physics: 256f (~11.4s) LotV tumor burrow maturation cooldown
            [(set-member? any-error-actor-ids tid)
             (set-remove! used-tumors tid)
             (hash-set! tumor-backoff-ht tid (+ frame 48))] ; governor-param: 48f retry backoff after SC2 rejection
            [(eq? tsym 'creep-tumor-burrowed)
             (define ords (hash-ref b 'orders '()))
             (define top-aid (safe-nonneg-int (hash-ref b 'order-ability-id 0) 0)) ; physics: 0 null ability
             (define active-spread?
               (or (memv top-aid '(1733 3691 3692)) ; physics: 1733/3691/3692 CreepTumor spread ability IDs
                   (and (list? ords)
                        (ormap (lambda (o)
                                 (and (hash? o)
                                      (memv (safe-nonneg-int (hash-ref o 'ability-id (hash-ref o 'ability_id 0)) 0) ; physics: 0 null ability
                                            '(1733 3691 3692)))) ; physics: 1733/3691/3692 CreepTumor spread ability IDs
                               ords))))
             (define av (hash-ref tumor-attempt-ht tid #f))
             (define post-attempt-cd?
               (and (vector? av)
                    (> (exact->inexact (hash-ref b 'cooldown 0.0)) 0.0))) ; physics: >0.0s post-spread cooldown
             (define child-spawned-within-90f?
               (and (vector? av)
                    (>= frame (vector-ref av 0))
                    (<= (- frame (vector-ref av 0)) 90) ; physics: <=90f (4.0s) child tumor spawn window
                    (let ([bx0 (exact->inexact (hash-ref b 'x nat-x))]
                          [by0 (exact->inexact (hash-ref b 'y nat-y))]
                          [known-near (vector-ref av 3)])
                      (for/or ([r2 (in-list all-ally-tumor-recs)])
                        (define cid (hash-ref r2 'id 0)) ; physics: 0 null tag
                        (and (> cid 0) ; physics: positive tumor tag
                             (not (= cid tid))
                             (not (set-member? known-near cid))
                             (<= (fast-dist2d bx0 by0
                                              (exact->inexact (hash-ref r2 'x -9999.0))
                                              (exact->inexact (hash-ref r2 'y -9999.0)))
                                 10.5)))))) ; physics: <=10.5t child tumor spawn radius
             (when (or active-spread? post-attempt-cd? child-spawned-within-90f?)
               (set-add! used-tumors tid)
               (hash-remove! tumor-attempt-ht tid)
               (hash-set! (rt-l2-scratch rt) 'v2-last-tumor-spread-frame frame))])))))

  ;; ---------------------------------------------------------------------------
  ;; Stage 2: Clean-Sheet Macro Engine (`m2:step-macro-engine!`, skipped in `--no-macro`)
  ;; ---------------------------------------------------------------------------
  (define fb-pre (fp2:attention-controller-feedback ctrl frame))
  (define eff-cam-x (fp2:attention-feedback-cam-x fb-pre))
  (define eff-cam-y (fp2:attention-feedback-cam-y fb-pre))
  (define bound-cg-ht (fp2:attention-feedback-bound-control-group-tags fb-pre))
  (define (zerg-combat-egg-cg-slot k)
    (case k
      [(1343 1351 1345 1353 1348 zergling roach hydralisk corruptor ultralisk) 1] ; governor-param: CG 1 egg-hotkey main army
      [(1346 mutalisk) 2] ; governor-param: CG 2 egg-hotkey Muta flank
      [(1354 1352 viper infestor) 6] ; governor-param: CG 6 egg-hotkey dedicated casters
      [else #f]))
  (define bound-cg4-pts
    (let ([bt (frame-perception-ally-by-tag step-fp)])
      (for/fold ([acc '()]) ([htag (in-list (hash-ref bound-cg-ht 4 '()))]) ; governor-param: CG 4 TownHalls
        (define hb (and (hash? bt) (hash-ref bt htag #f)))
        (if (and (hash? hb) (real? (hash-ref hb 'x #f)) (real? (hash-ref hb 'y #f)))
            (cons (cons (exact->inexact (hash-ref hb 'x base-x))
                        (exact->inexact (hash-ref hb 'y base-y)))
                  acc)
            acc))))
  (define (within-bound-cg4-hatch? lx ly)
    (for/or ([hxy (in-list bound-cg4-pts)])
      (<= (fast-dist2d lx ly (car hxy) (cdr hxy)) 7.5))) ; physics: 7.5t SC2 Hatchery larva/egg ring
  ;; Legal Zerg Egg-Hotkeying (CG 4 -> Larva -> Morph -> Shift+1/2/6) for morphing combat Eggs
  (when (and (eq? race 'Zerg) (pair? bound-cg4-pts))
    (define egg-by-cg (make-hasheqv))
    (for ([u (in-list ally-units)] #:when (and (hash? u) (eq? (unit-type-sym u) 'egg)))
      (define eid (hash-ref u 'id 0)) ; physics: 0 null tag
      (when (and (> eid 0) ; physics: positive Egg tag
                 (within-bound-cg4-hatch? (exact->inexact (hash-ref u 'x base-x))
                                          (exact->inexact (hash-ref u 'y base-y))))
        (define ords (hash-ref u 'orders '()))
        (define aids
          (if (and (list? ords) (pair? ords))
              (for/fold ([acc '()]) ([o (in-list ords)])
                (define aid (cond [(exact-integer? o) o]
                                  [(hash? o) (safe-nonneg-int (hash-ref o 'ability-id (hash-ref o 'ability_id 0)) 0)]
                                  [else 0]))
                (if (> aid 0) (cons aid acc) acc))
              (let ([a0 (safe-nonneg-int (hash-ref u 'order-ability-id 0) 0)])
                (if (> a0 0) (list a0) '()))))
        (define tcg (ormap zerg-combat-egg-cg-slot aids))
        (when (and tcg (not (memv eid (hash-ref bound-cg-ht tcg '()))))
          (hash-set! egg-by-cg tcg (cons eid (hash-ref egg-by-cg tcg '()))))))
    (for ([(tcg etags) (in-hash egg-by-cg)] #:when (pair? etags))
      (fp2:attention-controller-bind-control-group! ctrl tcg etags #:append? #t)))
  (define bound-cg48-tags
    (for*/seteqv ([idx (in-list '(4 5 6 7 8))] ; physics: CG 4..8 macro structure control groups
                  [t (in-list (hash-ref bound-cg-ht idx '()))])
      t))
  (define bound-cg09-tags
    (for*/seteqv ([(_idx ts) (in-hash bound-cg-ht)]
                  [t (in-list ts)])
      t))
  (define macro-intents '())
  (define macro-cam-bids '())
  (define step-morphing-unit-tags (mutable-seteqv))
  (define m-out #f)
  (define any-ally-gas-bldg-has-vespene?
    (for/or ([b (in-list non-tumor-ally-bldgs)] #:when (hash? b))
      (and (memq (fast-canonical-structure-sym (unit-type-sym b))
                 '(refinery assimilator extractor refinery-rich assimilator-rich extractor-rich))
           (> (safe-nonneg-int (or (hash-ref b 'vespene-contents #f)
                                   (hash-ref b 'vespene 0)) ; physics: 0 unpopulated default
                               0) ; physics: 0 floor
              0)))) ; physics: >0 live vespene reserve observed on allied gas structure
  (define (ally-gas-bldg-depleted? b)
    (and (hash? b)
         (>= (exact->inexact (hash-ref b 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS) ; physics: 1.0 completed default
         (not (eq? (hash-ref b 'flying? #f) #t))
         (not (eq? (hash-ref b 'is-flying #f) #t))
         (memq (fast-canonical-structure-sym (unit-type-sym b))
               '(refinery assimilator extractor refinery-rich assimilator-rich extractor-rich))
         (let ([vc (hash-ref b 'vespene-contents (hash-ref b 'vespene #f))]
               [ih (hash-ref b 'ideal-harvesters #f)])
           (and (real? vc)
                (<= vc 0) ; physics: <=0 explicit vespene contents on geyser
                (or any-ally-gas-bldg-has-vespene?
                    (not (real? ih))
                    (<= ih 0)))))) ; physics: SC2 raw.proto sets ideal_harvesters=0 on depleted geyser
  (define exclude-depleted-geysers?
    (> frame 5376)) ; pro-data: >240.0s (5376f) post-opening BO handoff excludes depleted geysers

  (unless skip-bo?
    (define bldg-by-tag (make-hasheqv))
    (for ([b (in-list non-tumor-ally-bldgs)] #:when (hash? b))
      (define bid (hash-ref b 'id 0)) ; physics: 0 null tag
      (when (> bid 0) (hash-set! bldg-by-tag bid b))) ; physics: positive building tag

    (define (bldg-order-cnt b)
      (define oc (hash-ref b 'order-count #f))
      (cond
        [(exact-nonnegative-integer? oc) oc]
        [(list? (hash-ref b 'orders #f)) (length (hash-ref b 'orders '()))]
        [(> (safe-nonneg-int (hash-ref b 'order-ability-id 0) 0) 0) 1] ; physics: 1 active top-level order
        [else 0])) ; physics: 0 idle building orders

    (define (bldg-ready? b)
      (and (>= (exact->inexact (hash-ref b 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS) ; physics: 1.0 complete structure
           (not (eq? (hash-ref b 'flying? #f) #t))
           (not (eq? (hash-ref b 'is-flying #f) #t))))

    (define (terran-fac-addon-kind b)
      (define atag (safe-nonneg-int (hash-ref b 'add-on-tag 0) 0)) ; physics: 0 no-addon sentinel
      (define ab
        (cond
          [(> atag 0) (hash-ref bldg-by-tag atag #f)] ; physics: positive addon unit tag
          [else
           ;; Geometric fallback for synthetic unit tests that spawn addons at (+ bx 2.5, - by 0.5)
           ;; without setting `'add-on-tag` on the parent facility.
           (define exp-ax (+ (exact->inexact (hash-ref b 'x base-x)) 2.5)) ; physics: SC2 Terran addon X offset +2.5t
           (define exp-ay (- (exact->inexact (hash-ref b 'y base-y)) 0.5)) ; physics: SC2 Terran addon Y offset -0.5t
           (findf (lambda (cand)
                    (and (hash? cand)
                         (memq (fast-canonical-structure-sym (unit-type-sym cand))
                               '(barracks-techlab barracks-tech-lab barracks-reactor
                                 factory-techlab factory-tech-lab factory-reactor
                                 starport-techlab starport-tech-lab starport-reactor
                                 tech-lab techlab reactor))
                         (<= (fast-dist2d exp-ax exp-ay
                                          (exact->inexact (hash-ref cand 'x -999.0)) ; physics: -999 sentinel
                                          (exact->inexact (hash-ref cand 'y -999.0))) ; physics: -999 sentinel
                             1.6))) ; physics: <=1.6t addon attachment tolerance
                  ally-bldgs)]))
      (cond
        [(and ab (bldg-ready? ab))
         (define asym (fast-canonical-structure-sym (unit-type-sym ab)))
         (cond
           [(memq asym '(barracks-techlab barracks-tech-lab factory-techlab factory-tech-lab starport-techlab starport-tech-lab tech-lab techlab))
            (cons 'techlab ab)]
           [(memq asym '(barracks-reactor factory-reactor starport-reactor reactor))
            (cons 'reactor ab)]
           [else #f])]
        [(or (> atag 0) ab) (cons 'building #f)] ; physics: >0 addon tag under construction
        [else #f]))

    (define rdy-bldg-ht (make-hasheq))
    (define tot-bldg-ht (make-hasheq))
    (define open-slots-ht (make-hasheq))
    (define slot-next-free-ht (make-hasheq))
    (define in-progress-etas-ht (make-hasheq))
    (define (record-min-eta! ht k sec-val)
      (define sv (max 0.0 (exact->inexact sec-val))) ; physics: >=0.0s remaining ETA
      (define prev (hash-ref ht k #f))
      (when (or (not prev) (< sv prev))
        (hash-set! ht k sv)))
    (define (tech-build-sec sym [fallback-sec 25.0]) ; physics: 25.0s default build duration fallback
      (define nd (lookup-sc2-tech-node sym))
      (if nd
          (/ (exact->inexact (max 1 (sc2-tech-node-build-frames nd))) SC2-FASTER-FPS) ; physics: build_frames / 22.4 fps
          fallback-sec))
    (define (bldg-first-order-rem-sec b [fallback-sec 18.0]) ; physics: 18.0s average unit train duration fallback
      (define ords (hash-ref b 'orders '()))
      (define ord0 (and (list? ords) (pair? ords) (hash? (car ords)) (car ords)))
      (define prog
        (max 0.0 ; physics: 0.0 progress floor
             (min 1.0 ; physics: 1.0 progress ceiling
                  (exact->inexact
                   (or (and ord0 (hash-ref ord0 'progress #f))
                       (hash-ref b 'order-progress 0.0)))))) ; physics: 0.0 default order progress
      (define asym (and ord0 (hash-ref ord0 'ability-sym #f)))
      (define dur-sec (if (symbol? asym) (tech-build-sec asym fallback-sec) fallback-sec))
      (* (- 1.0 prog) dur-sec)) ; physics: (1 - progress) * train_sec

    ;; Pre-seed all producer & researcher slot keys to `0` so `resource-ledger` never refills
    ;; a busy (`oc > 0`) structure back to `rdy-cnt` via `(ensure-slot! k fallback)`.
    (for ([sk (in-list '(townhall-any townhall townhall-bare townhall-hatch townhall-lair
                         barracks barracks-techlab barracks-techlab-research barracks-reactor barracks-naked barracks-bare
                         factory factory-techlab factory-techlab-research factory-reactor factory-naked factory-bare
                         starport starport-techlab starport-techlab-research starport-reactor starport-naked starport-bare
                         warp-gate gateway robotics-facility stargate
                         spawning-pool roach-warren baneling-nest evolution-chamber
                         hydralisk-den lurker-den infestation-pit spire ultralisk-cavern
                         engineering-bay armory ghost-academy fusion-core
                         forge cybernetics-core twilight-council robotics-bay
                         fleet-beacon templar-archive dark-shrine))])
      (hash-set! open-slots-ht sk 0)) ; physics: 0 initial open slots
    (define (inc-ht! ht k [n 1]) ; physics: +1 default counter increment
      (hash-set! ht k (+ n (hash-ref ht k 0)))) ; physics: 0 initial counter
    (define (bldg-admissible-now? b)
      (define bid (hash-ref b 'id 0)) ; physics: 0 null tag
      (or (<= bid 0) ; physics: tagless synthetic test record
          (set-member? bound-cg09-tags bid)
          (fp2:in-fairplay-viewport?
           eff-cam-x eff-cam-y
           (exact->inexact (hash-ref b 'x base-x))
           (exact->inexact (hash-ref b 'y base-y)))))
    (define unbound-primary-prods '())
    (define unbound-secondary-prods '())
    ;; Record O(1) creep-tumor counts from `step-fp` and scan ONLY `non-tumor-ally-bldgs`
    ;; so 60..213 burrowed creep tumors are never scanned as unit producers or open-slot structures!
    (for ([tsym (in-list '(creep-tumor creep-tumor-burrowed creep-tumor-queen))])
      (define tc (fp-ally-total-count step-fp tsym))
      (define rc (fp-ally-count step-fp tsym))
      (when (> tc 0) (hash-set! tot-bldg-ht tsym tc)) ; physics: >0 live tumor count
      (when (> rc 0) (hash-set! rdy-bldg-ht tsym rc))) ; physics: >0 ready tumor count

    (for ([b (in-list non-tumor-ally-bldgs)]
          #:when (and (hash? b)
                      (not (and exclude-depleted-geysers?
                                (ally-gas-bldg-depleted? b)))))
      (define raw-s (unit-type-sym b))
      (define csym
        (case raw-s
          [(supply-depot-lowered) 'supply-depot]
          [(barracks-tech-lab) 'barracks-techlab]
          [(factory-tech-lab) 'factory-techlab]
          [(starport-tech-lab) 'starport-techlab]
          [(lurker-den-mp) 'lurker-den]
          [(robotics-support-bay) 'robotics-bay]
          [(templar-archives) 'templar-archive]
          [else (fast-canonical-structure-sym raw-s)]))
      (inc-ht! tot-bldg-ht csym 1) ; physics: +1 total structure count
      (define bprog (exact->inexact (hash-ref b 'build-progress 1.0))) ; physics: 1.0 completed default
      (when (< bprog SC2-BUILD-COMPLETE-PROGRESS)
        (define base-rem-sec (* (- 1.0 (max 0.0 bprog)) (tech-build-sec csym 30.0))) ; physics: (1 - build_progress) * build_sec
        (define in-tr-eta
          (if (eq? (hash-ref b 'in-transit? #f) #t)
              (+ base-rem-sec 6.0) ; physics: ~6.0s residual walk buffer on engine in-transit build
              base-rem-sec))
        (record-min-eta! in-progress-etas-ht csym in-tr-eta))
      (when (bldg-ready? b)
        (inc-ht! rdy-bldg-ht csym 1) ; physics: +1 ready structure count
        (define adm? (bldg-admissible-now? b))
        (unless adm?
          (cond
            [(memq csym '(robotics-facility stargate factory starport barracks
                          gateway warp-gate))
             (set! unbound-primary-prods (cons b unbound-primary-prods))]
            [(memq csym '(engineering-bay armory fusion-core ghost-academy
                          forge cybernetics-core twilight-council robotics-bay fleet-beacon
                          templar-archive dark-shrine
                          evolution-chamber spire greater-spire hydralisk-den lurker-den
                          infestation-pit ultralisk-cavern
                          spawning-pool roach-warren baneling-nest
                          barracks-techlab factory-techlab starport-techlab))
             (set! unbound-secondary-prods (cons b unbound-secondary-prods))]))
        (define oc (bldg-order-cnt b))
        (cond
          [(memq csym '(command-center orbital-command planetary-fortress hatchery lair hive nexus))
           (if (and adm? (zero? oc))
               (begin
                 (inc-ht! open-slots-ht 'townhall-any 1) ; physics: +1 open townhall slot
                 (inc-ht! open-slots-ht 'townhall 1) ; physics: +1 open townhall slot
                 (record-min-eta! slot-next-free-ht 'townhall 0.0) ; physics: 0.0s immediately free
                 (record-min-eta! slot-next-free-ht 'townhall-any 0.0) ; physics: 0.0s immediately free
                 (when (eq? csym 'command-center) (inc-ht! open-slots-ht 'townhall-bare 1)) ; physics: +1 bare CC
                 (when (eq? csym 'hatchery) (inc-ht! open-slots-ht 'townhall-hatch 1)) ; physics: +1 bare Hatchery
                 (when (eq? csym 'lair) (inc-ht! open-slots-ht 'townhall-lair 1))) ; physics: +1 Lair
               (let ([rem-s (if (zero? oc) 1.5 (bldg-first-order-rem-sec b 12.0))]) ; governor-param: 1.5s bind-glance ETA vs 12.0s worker cycle
                 (record-min-eta! slot-next-free-ht 'townhall rem-s)
                 (record-min-eta! slot-next-free-ht 'townhall-any rem-s)))]
          [(memq csym '(barracks factory starport))
           (define ak (terran-fac-addon-kind b))
           (define tl-slot (string->symbol (string-append (symbol->string csym) "-techlab")))
           (define rx-slot (string->symbol (string-append (symbol->string csym) "-reactor")))
           (define nk-slot (string->symbol (string-append (symbol->string csym) "-naked")))
           (define bare-slot (string->symbol (string-append (symbol->string csym) "-bare")))
           (define rem-s (if (zero? oc) 1.5 (bldg-first-order-rem-sec b 21.0))) ; governor-param: 1.5s bind-glance ETA vs 21.0s prod cycle
           (cond
             [(and ak (eq? (car ak) 'techlab))
              (if (and adm? (zero? oc))
                  (begin
                    (inc-ht! open-slots-ht tl-slot 1) ; physics: +1 open techlab facility slot
                    (inc-ht! open-slots-ht csym 1) ; physics: +1 open facility slot
                    (record-min-eta! slot-next-free-ht tl-slot 0.0) ; physics: 0.0s immediately free
                    (record-min-eta! slot-next-free-ht csym 0.0)) ; physics: 0.0s immediately free
                  (begin
                    (record-min-eta! slot-next-free-ht tl-slot rem-s)
                    (record-min-eta! slot-next-free-ht csym rem-s)))
              (when (and (cdr ak) (bldg-admissible-now? (cdr ak)) (zero? (bldg-order-cnt (cdr ak))))
                (inc-ht! open-slots-ht
                         (string->symbol (string-append (symbol->string tl-slot) "-research"))
                         1))] ; physics: +1 open techlab research slot
             [(and ak (eq? (car ak) 'reactor))
              (define free-rx (max 0 (- 2 oc))) ; physics: Reactor provides 2 concurrent slots
              (if (and adm? (> free-rx 0)) ; physics: >=1 open admissible Reactor slot
                  (begin
                    (inc-ht! open-slots-ht rx-slot free-rx)
                    (inc-ht! open-slots-ht csym free-rx)
                    (record-min-eta! slot-next-free-ht rx-slot 0.0) ; physics: 0.0s immediately free
                    (record-min-eta! slot-next-free-ht csym 0.0)) ; physics: 0.0s immediately free
                  (begin
                    (record-min-eta! slot-next-free-ht rx-slot rem-s)
                    (record-min-eta! slot-next-free-ht csym rem-s)))]
             [(not ak)
              (if (and adm? (zero? oc))
                  (begin
                    (inc-ht! open-slots-ht nk-slot 1) ; physics: +1 naked slot
                    (inc-ht! open-slots-ht bare-slot 1) ; physics: +1 bare slot
                    (inc-ht! open-slots-ht csym 1) ; physics: +1 facility slot
                    (record-min-eta! slot-next-free-ht nk-slot 0.0) ; physics: 0.0s immediately free
                    (record-min-eta! slot-next-free-ht csym 0.0)) ; physics: 0.0s immediately free
                  (begin
                    (record-min-eta! slot-next-free-ht nk-slot rem-s)
                    (record-min-eta! slot-next-free-ht csym rem-s)))])]
          [(eq? csym 'warp-gate)
           (define wg-cd (max 0.0 (exact->inexact (hash-ref b 'warp-cooldown (hash-ref b 'cooldown 0.0))))) ; physics: >=0.0s WarpGate cooldown
           (when (not (eq? (hash-ref b 'powered? #t) #f))
             (if (and adm? (zero? oc) (<= wg-cd 0.0)) ; physics: 0.0s ready admissible WarpGate
                 (begin
                   (inc-ht! open-slots-ht 'warp-gate 1) ; physics: +1 open WarpGate
                   (inc-ht! open-slots-ht 'gateway 1) ; physics: +1 open Gateway-class slot
                   (record-min-eta! slot-next-free-ht 'warp-gate 0.0) ; physics: 0.0s immediately free
                   (record-min-eta! slot-next-free-ht 'gateway 0.0)) ; physics: 0.0s immediately free
                 (let ([w-eta (if (and (zero? oc) (<= wg-cd 0.0))
                                  1.5 ; governor-param: 1.5s bind-glance ETA
                                  (max wg-cd (bldg-first-order-rem-sec b 20.0)))]) ; physics: 20.0s WarpGate cycle
                   (record-min-eta! slot-next-free-ht 'warp-gate w-eta)
                   (record-min-eta! slot-next-free-ht 'gateway w-eta))))]
          [(eq? csym 'gateway)
           (when (not (eq? (hash-ref b 'powered? #t) #f))
             (if (and adm? (zero? oc))
                 (begin
                   (inc-ht! open-slots-ht 'gateway 1) ; physics: +1 open Gateway
                   (record-min-eta! slot-next-free-ht 'gateway 0.0)) ; physics: 0.0s immediately free
                 (record-min-eta! slot-next-free-ht 'gateway
                                  (if (zero? oc) 1.5 (bldg-first-order-rem-sec b 27.0)))))] ; governor-param: 1.5s bind-glance ETA vs 27.0s Gateway cycle
          [(memq csym '(robotics-facility stargate
                        spawning-pool roach-warren baneling-nest evolution-chamber
                        hydralisk-den lurker-den infestation-pit spire greater-spire ultralisk-cavern
                        engineering-bay armory ghost-academy fusion-core
                        forge cybernetics-core twilight-council robotics-bay
                        fleet-beacon templar-archive dark-shrine))
           (when (not (eq? (hash-ref b 'powered? #t) #f))
             (if (and adm? (zero? oc))
                 (begin
                   (inc-ht! open-slots-ht csym 1) ; physics: +1 open tech/prod slot
                   (record-min-eta! slot-next-free-ht csym 0.0)) ; physics: 0.0s immediately free
                 (record-min-eta! slot-next-free-ht csym
                                  (if (zero? oc) 1.5 (bldg-first-order-rem-sec b 30.0)))))]))) ; governor-param: 1.5s bind-glance ETA vs 30.0s tech/prod cycle

    ;; Emit dedicated `'producer-bind-glance` (`0.94` salience, `12f` dwell) whenever any
    ;; completed combat/tech producer is unbound AND off-screen (`<= 10.0t` cluster centroid).
    ;; Prioritize `unbound-secondary-prods` (`CG 8` upgrade/tech bays) whenever ANY bay has
    ;; waited `>= 160f` (`7.1s`), so newly built forward `Barracks` never starve `EBay`/`Armory`!
    (define ordered-sec-prods (reverse unbound-secondary-prods))
    (define unbound-prod-pool
      (append (reverse unbound-primary-prods) ordered-sec-prods))
    (let ([l2s-pb0 (rt-l2-scratch rt)])
      (define wait-ht0
        (or (hash-ref l2s-pb0 'v2-unbound-prod-since-ht #f)
            (let ([h (make-hasheqv)])
              (hash-set! l2s-pb0 'v2-unbound-prod-since-ht h)
              h)))
      (define live-unb-ids (mutable-seteqv))
      (for ([pb (in-list unbound-prod-pool)])
        (define pbid (hash-ref pb 'id 0)) ; physics: 0 null tag
        (when (> pbid 0) ; physics: positive SC2 structure tag
          (set-add! live-unb-ids pbid)
          (hash-ref! wait-ht0 pbid (lambda () frame))))
      (for ([old-id (in-list (hash-keys wait-ht0))])
        (when (or (not (set-member? live-unb-ids old-id))
                  (< frame (hash-ref wait-ht0 old-id 0))) ; physics: rewind safety
          (hash-remove! wait-ht0 old-id))))
    (when (pair? unbound-prod-pool)
      (define l2s-pb (rt-l2-scratch rt))
      (define wait-ht (hash-ref l2s-pb 'v2-unbound-prod-since-ht))
      (define priority-upg-bay-syms
        '(engineering-bay armory fusion-core ghost-academy
          forge cybernetics-core twilight-council robotics-bay fleet-beacon
          evolution-chamber spire greater-spire hydralisk-den lurker-den
          infestation-pit ultralisk-cavern templar-archive dark-shrine))
      (define overdue-sec-bays
        (filter (lambda (pb)
                  (define pbid (hash-ref pb 'id 0)) ; physics: 0 null tag
                  (define psym (fast-canonical-structure-sym (unit-type-sym pb)))
                  (and (memq psym priority-upg-bay-syms)
                       (>= (- frame (hash-ref wait-ht pbid frame)) 160))) ; pro-data: >=160f (7.1s) overdue CG 8 upgrade/tech bay priority
                ordered-sec-prods))
      (define lead-pb
        (if (pair? overdue-sec-bays)
            (argmin (lambda (pb) (hash-ref wait-ht (hash-ref pb 'id 0) frame)) overdue-sec-bays)
            (car unbound-prod-pool)))
      (define lead-id (hash-ref lead-pb 'id 0)) ; physics: 0 null tag
      (define since-f (hash-ref! wait-ht lead-id (lambda () frame)))
      (define last-prom-f (hash-ref l2s-pb 'v2-last-prom-pbind-f -1000)) ; governor-param: -1000 initial never-promoted frame
      (define promote-pbind?
        (and (>= (- frame since-f) 68) ; pro-data: >= 3.0s (68f) starved unbound producer/bay triggers brief bind glance
             (>= (- frame (if (< frame last-prom-f) -1000 last-prom-f)) 180) ; governor-param: >= 8.0s (180f) cooldown between promoted glances
             (<= (fp2:attention-feedback-spm-rolling-60s fb-pre) 44.0) ; pro-data: <= 44.0 SPM ceiling for CG 8 research-bay / producer sync
             (not (fp-enemy-near-th-26? step-fp)))) ; physics: never steal camera during <= 26t inner TownHall breach
      (when promote-pbind?
        (hash-set! l2s-pb 'v2-last-prom-pbind-f frame))
      (define lpx (exact->inexact (hash-ref lead-pb 'x base-x)))
      (define lpy (exact->inexact (hash-ref lead-pb 'y base-y)))
      (define cluster-pbs
        (filter (lambda (pb)
                  (define pbx (exact->inexact (hash-ref pb 'x lpx)))
                  (define pby (exact->inexact (hash-ref pb 'y lpy)))
                  (and (<= (fast-dist2d lpx lpy pbx pby) 10.0) ; physics: <=10.0t co-screen producer cluster radius
                       (<= (abs (- pby lpy)) 7.0))) ; physics: <=7.0t Y-span stays strictly inside 24x16 viewport
                unbound-prod-pool))
      (define n-pb (max 1 (length cluster-pbs))) ; physics: >=1 cluster count floor
      (define pcx (/ (for/sum ([pb (in-list cluster-pbs)]) (exact->inexact (hash-ref pb 'x lpx))) n-pb))
      (define pcy (/ (for/sum ([pb (in-list cluster-pbs)]) (exact->inexact (hash-ref pb 'y lpy))) n-pb))
      (set! macro-cam-bids
            (cons (fp2:camera-bid 'producer-bind-glance pcx pcy
                                  (if promote-pbind? 1.18 0.94) ; governor-param: 1.18 promoted (>1.15 poke) vs 0.94 standard salience
                                  #f
                                  (if promote-pbind? 8 12)) ; governor-param: 8f quick promoted glance vs 12f standard dwell
                  macro-cam-bids)))

    ;; Reconcile active walking builds in `ctable` (`'walking-to-reveal` / `'issued-build`):
    ;; Escrow unpaid `(min-cost, gas-cost)` and count toward `tot-bldg-ht` + `in-progress-etas-ht`
    ;; ONLY when not already covered by an `'in-transit? #t` building on `ally-bldgs`!
    (define walking-escrow-min 0) ; physics: 0M initial walking-builder escrow
    (define walking-escrow-gas 0) ; physics: 0G initial walking-builder escrow
    (define walking-bldg-cnt-ht (make-hasheq))
    (for ([(_ck crec) (in-hash ctable)] #:when (vector? crec))
      (define c-state (vector-ref crec 0)) ; governor-param: lifecycle state slot
      (when (memq c-state '(walking-to-reveal issued-build))
        (define c-sym (vector-ref crec 1)) ; governor-param: structure symbol slot
        (define c-wid (vector-ref crec 3)) ; governor-param: builder worker tag slot
        (define c-tx (vector-ref crec 5)) ; governor-param: target X slot
        (define c-ty (vector-ref crec 6)) ; governor-param: target Y slot
        (define c-mcost (vector-ref crec 7)) ; governor-param: mineral escrow slot
        (define c-gcost (vector-ref crec 8)) ; governor-param: gas escrow slot
        (define w-rec (hash-ref workers-by-id c-wid #f))
        (define walk-sec
          (if w-rec
              (/ (fast-dist2d (exact->inexact (hash-ref w-rec 'x base-x))
                              (exact->inexact (hash-ref w-rec 'y base-y))
                              c-tx c-ty)
                 2.8125) ; physics: 2.8125 tiles/sec LotV SCV/Probe/Drone movement speed
              6.0)) ; physics: 6.0s fallback walk duration
        (record-min-eta! in-progress-etas-ht c-sym (+ (tech-build-sec c-sym 30.0) walk-sec)) ; physics: build_sec + walk_sec
        (define covered-in-transit?
          (for/or ([b (in-list ally-bldgs)])
            (and (hash? b)
                 (eq? (hash-ref b 'in-transit? #f) #t)
                 (eq? (fast-canonical-structure-sym (unit-type-sym b)) c-sym)
                 (<= (fast-dist2d c-tx c-ty
                                  (exact->inexact (hash-ref b 'x -999.0)) ; physics: -999 sentinel
                                  (exact->inexact (hash-ref b 'y -999.0))) ; physics: -999 sentinel
                     5.0)))) ; physics: <=5.0t match radius
        (unless covered-in-transit?
          (set! walking-escrow-min (+ walking-escrow-min c-mcost))
          (set! walking-escrow-gas (+ walking-escrow-gas c-gcost))
          (inc-ht! walking-bldg-cnt-ht c-sym 1)))) ; physics: +1 unmatched walking build

    ;; Reconcile pre-wire off-screen `'base-expand` escrow (`<= 96f` TTL while camera / minimap
    ;; confirms `MOVE 16` or `BUILD_*`) so unit training never spends expansion minerals mid-glance!
    (define active-pending-expand-escrow
      (let ([pe (hash-ref (rt-l2-scratch rt) 'v2-pending-expand-escrow #f)])
        (and (vector? pe)
             (let ([p-sym (vector-ref pe 0)] ; governor-param: expansion structure symbol slot
                   [p-wid (vector-ref pe 1)] ; governor-param: builder worker tag slot
                   [p-tx (vector-ref pe 2)] ; governor-param: pad X slot
                   [p-ty (vector-ref pe 3)] ; governor-param: pad Y slot
                   [p-mcost (vector-ref pe 4)] ; governor-param: mineral escrow slot
                   [p-gcost (vector-ref pe 5)] ; governor-param: gas escrow slot
                   [p-start (vector-ref pe 6)]) ; governor-param: started frame slot
               (define covered-by-ctable-or-th?
                 (or (for/or ([(_ck crec) (in-hash ctable)] #:when (vector? crec))
                       (and (memq (vector-ref crec 0) '(walking-to-reveal issued-build halted under-construction))
                            (<= (fast-dist2d p-tx p-ty (vector-ref crec 5) (vector-ref crec 6)) 5.0))) ; physics: <=5.0t pad match
                     (for/or ([b (in-list ally-bldgs)] #:when (hash? b))
                       (and (eq? (fast-canonical-structure-sym (unit-type-sym b)) p-sym)
                            (<= (fast-dist2d p-tx p-ty
                                             (exact->inexact (hash-ref b 'x -999.0)) ; physics: -999 sentinel
                                             (exact->inexact (hash-ref b 'y -999.0))) ; physics: -999 sentinel
                                5.0))))) ; physics: <=5.0t TownHall foundation match
               (define exp-site-crept?
                 (early-site-crept-for-nonzerg? p-sym p-tx p-ty))
               (when exp-site-crept?
                 (hash-set! rej-sites-ht (cons (exact-round p-tx) (exact-round p-ty)) (+ frame 448))) ; governor-param: 448f crept pad blacklist
               (cond
                 [(or covered-by-ctable-or-th?
                      exp-site-crept?
                      (< frame p-start) ; physics: replay rewind reset
                      (> (- frame p-start) 96) ; governor-param: 96f (~4.3s) pre-wire glance escrow TTL
                      (not (hash-ref workers-by-id p-wid #f))
                      (< (safe-nonneg-int (hash-ref obs 'minerals 0) 0) p-mcost)) ; physics: raw bank below TownHall cost
                  (hash-remove! (rt-l2-scratch rt) 'v2-pending-expand-escrow)
                  #f]
                 [else
                  (set-add! claimed-builders p-wid)
                  (set! walking-escrow-min (+ walking-escrow-min p-mcost))
                  (set! walking-escrow-gas (+ walking-escrow-gas p-gcost))
                  (inc-ht! walking-bldg-cnt-ht p-sym 1) ; physics: +1 pre-wire pending expansion
                  (record-min-eta! in-progress-etas-ht p-sym (+ (tech-build-sec p-sym 30.0) 6.0)) ; physics: build_sec + 6.0s approach
                  pe])))))

    ;; Reconcile pre-wire off-screen `'build` mineral/gas escrow (`<= 64f` TTL) so `CG 4..7`
    ;; global-hotkey unit training never cannibalizes pending off-screen SupplyDepot, Pylon,
    ;; EngineeringBay, Armory, Forge, EvolutionChamber, or tech structure minerals/gas!
    (define active-pending-build-escrow
      (let ([pb-esc (hash-ref (rt-l2-scratch rt) 'v2-pending-build-escrow #f)])
        (and (vector? pb-esc)
             (let ([p-sym (vector-ref pb-esc 0)] ; governor-param: build structure symbol slot
                   [p-wid (vector-ref pb-esc 1)] ; governor-param: builder worker tag slot
                   [p-tx (vector-ref pb-esc 2)] ; governor-param: build site X slot
                   [p-ty (vector-ref pb-esc 3)] ; governor-param: build site Y slot
                   [p-mcost (vector-ref pb-esc 4)] ; governor-param: mineral escrow slot
                   [p-gcost (vector-ref pb-esc 5)] ; governor-param: gas escrow slot
                   [p-start (vector-ref pb-esc 6)]) ; governor-param: started frame slot
               (define covered-by-ctable-or-bldg?
                 (or (for/or ([(_ck crec) (in-hash ctable)] #:when (vector? crec))
                       (and (memq (vector-ref crec 0) '(walking-to-reveal issued-build halted under-construction))
                            (eq? (vector-ref crec 1) p-sym)
                            (<= (fast-dist2d p-tx p-ty (vector-ref crec 5) (vector-ref crec 6)) 5.0))) ; physics: <=5.0t site match
                     (for/or ([b (in-list ally-bldgs)] #:when (hash? b))
                       (and (eq? (let ([rs (unit-type-sym b)])
                                   (if (eq? rs 'supply-depot-lowered) 'supply-depot (fast-canonical-structure-sym rs)))
                                 p-sym)
                            (<= (fast-dist2d p-tx p-ty
                                             (exact->inexact (hash-ref b 'x -999.0)) ; physics: -999 sentinel
                                             (exact->inexact (hash-ref b 'y -999.0))) ; physics: -999 sentinel
                                5.0))))) ; physics: <=5.0t placed foundation match
               (define bldg-site-crept?
                 (early-site-crept-for-nonzerg? p-sym p-tx p-ty))
               (when (or (set-member? error-actor-ids p-wid) bldg-site-crept?)
                 (hash-set! rej-sites-ht (cons (exact-round p-tx) (exact-round p-ty)) (+ frame 448))) ; governor-param: 448f failed/crept site blacklist
               (cond
                 [(or covered-by-ctable-or-bldg?
                      bldg-site-crept?
                      (set-member? error-actor-ids p-wid)
                      (< frame p-start) ; physics: replay rewind reset
                      (> (- frame p-start) 64) ; governor-param: 64f (~2.9s) pre-wire build glance escrow TTL
                      (not (hash-ref workers-by-id p-wid #f))
                      (< (safe-nonneg-int (hash-ref obs 'minerals 0) 0) p-mcost) ; physics: raw bank below mineral cost
                      (< (safe-nonneg-int (hash-ref obs 'gas 0) 0) p-gcost)) ; physics: raw bank below vespene cost
                  (hash-remove! (rt-l2-scratch rt) 'v2-pending-build-escrow)
                  #f]
                 [else
                  (set-add! claimed-builders p-wid)
                  (set! walking-escrow-min (+ walking-escrow-min p-mcost))
                  (set! walking-escrow-gas (+ walking-escrow-gas p-gcost))
                  (inc-ht! walking-bldg-cnt-ht p-sym 1) ; physics: +1 pre-wire pending build
                  (record-min-eta! in-progress-etas-ht p-sym (+ (tech-build-sec p-sym 25.0) 3.0)) ; physics: build_sec + 3.0s glance
                  pb-esc])))))

    ;; Include in-flight worker build orders not yet placed on the map in `tot-bldg-ht`
    (for ([bsym (in-list KNOWN-BUILDING-ORDER-SYMS)])
      (define pend
        (max (order-ledger-pending-count-for-type oledger bsym frame)
             (hash-ref walking-bldg-cnt-ht bsym 0))) ; physics: 0 default count
      (when (> pend 0) ; physics: >=1 pending build
        (define cur-in-prog
          (max 0 (- (hash-ref tot-bldg-ht bsym 0) (hash-ref rdy-bldg-ht bsym 0)))) ; physics: >=0 in-progress count
        (when (> pend cur-in-prog)
          (inc-ht! tot-bldg-ht bsym (- pend cur-in-prog)))))

    (define unit-cnt-ht (make-hasheq))
    (define larva-recs '())
    (define (extract-record-order-aids rec)
      (define ords (hash-ref rec 'orders #f))
      (cond
        [(and (list? ords) (pair? ords))
         (for/fold ([acc '()]) ([o (in-list ords)])
           (define aid
             (cond
               [(exact-integer? o) o]
               [(hash? o)
                (safe-nonneg-int (hash-ref o 'ability-id (hash-ref o 'ability_id 0)) 0)]
               [else 0]))
           (if (> aid 0) (cons aid acc) acc))]
        [else
         (define aid0 (safe-nonneg-int (hash-ref rec 'order-ability-id 0) 0))
         (if (> aid0 0) (list aid0) '())]))

    (define (record-train-aid! aid)
      (case aid
        ;; Zerg Larva & Hatchery training
        [(1342) (inc-ht! unit-cnt-ht 'drone 1)] ; physics: LARVATRAIN_DRONE
        [(1344) (inc-ht! unit-cnt-ht 'overlord 1)] ; physics: LARVATRAIN_OVERLORD
        [(1343) (inc-ht! unit-cnt-ht 'zergling 2)] ; physics: LARVATRAIN_ZERGLING hatches 2 lings
        [(1351) (inc-ht! unit-cnt-ht 'roach 1)] ; physics: LARVATRAIN_ROACH
        [(1345) (inc-ht! unit-cnt-ht 'hydralisk 1)] ; physics: LARVATRAIN_HYDRALISK
        [(1346) (inc-ht! unit-cnt-ht 'mutalisk 1)] ; physics: LARVATRAIN_MUTALISK
        [(1353) (inc-ht! unit-cnt-ht 'corruptor 1)] ; physics: LARVATRAIN_CORRUPTOR
        [(1352) (inc-ht! unit-cnt-ht 'infestor 1)] ; physics: LARVATRAIN_INFESTOR
        [(1356) (inc-ht! unit-cnt-ht 'swarm-host 1)] ; physics: LARVATRAIN_SWARMHOST
        [(1348) (inc-ht! unit-cnt-ht 'ultralisk 1)] ; physics: LARVATRAIN_ULTRALISK
        [(1354) (inc-ht! unit-cnt-ht 'viper 1)] ; physics: LARVATRAIN_VIPER
        [(1632) (inc-ht! unit-cnt-ht 'queen 1)] ; physics: TRAIN_QUEEN
        ;; Terran structure training
        [(524)  (inc-ht! unit-cnt-ht 'scv 1)] ; physics: TRAIN_SCV
        [(560)  (inc-ht! unit-cnt-ht 'marine 1)] ; physics: TRAIN_MARINE
        [(561)  (inc-ht! unit-cnt-ht 'reaper 1)] ; physics: TRAIN_REAPER
        [(562)  (inc-ht! unit-cnt-ht 'ghost 1)] ; physics: TRAIN_GHOST
        [(563)  (inc-ht! unit-cnt-ht 'marauder 1)] ; physics: TRAIN_MARAUDER
        [(591)  (inc-ht! unit-cnt-ht 'siege-tank 1)] ; physics: TRAIN_SIEGETANK
        [(594)  (inc-ht! unit-cnt-ht 'thor 1)] ; physics: TRAIN_THOR
        [(595)  (inc-ht! unit-cnt-ht 'hellion 1)] ; physics: TRAIN_HELLION
        [(596)  (inc-ht! unit-cnt-ht 'hellbat 1)] ; physics: TRAIN_HELLBAT
        [(597)  (inc-ht! unit-cnt-ht 'cyclone 1)] ; physics: TRAIN_CYCLONE
        [(614)  (inc-ht! unit-cnt-ht 'widow-mine 1)] ; physics: TRAIN_WIDOWMINE
        [(620)  (inc-ht! unit-cnt-ht 'medivac 1)] ; physics: TRAIN_MEDIVAC
        [(621)  (inc-ht! unit-cnt-ht 'banshee 1)] ; physics: TRAIN_BANSHEE
        [(622)  (inc-ht! unit-cnt-ht 'raven 1)] ; physics: TRAIN_RAVEN
        [(623)  (inc-ht! unit-cnt-ht 'battlecruiser 1)] ; physics: TRAIN_BATTLECRUISER
        [(624)  (inc-ht! unit-cnt-ht 'viking 1)] ; physics: TRAIN_VIKINGFIGHTER
        [(626)  (inc-ht! unit-cnt-ht 'liberator 1)] ; physics: TRAIN_LIBERATOR
        ;; Protoss structure training (Gateway / Robo / Stargate / Nexus)
        [(1006) (inc-ht! unit-cnt-ht 'probe 1)] ; physics: TRAIN_PROBE
        [(110)  (inc-ht! unit-cnt-ht 'mothership 1)] ; physics: TRAIN_MOTHERSHIP
        [(916)  (inc-ht! unit-cnt-ht 'zealot 1)] ; physics: TRAIN_ZEALOT
        [(917)  (inc-ht! unit-cnt-ht 'stalker 1)] ; physics: TRAIN_STALKER
        [(919)  (inc-ht! unit-cnt-ht 'high-templar 1)] ; physics: TRAIN_HIGHTEMPLAR
        [(920)  (inc-ht! unit-cnt-ht 'dark-templar 1)] ; physics: TRAIN_DARKTEMPLAR
        [(921)  (inc-ht! unit-cnt-ht 'sentry 1)] ; physics: TRAIN_SENTRY
        [(922)  (inc-ht! unit-cnt-ht 'adept 1)] ; physics: TRAIN_ADEPT
        [(976)  (inc-ht! unit-cnt-ht 'warp-prism 1)] ; physics: TRAIN_WARPPRISM
        [(977)  (inc-ht! unit-cnt-ht 'observer 1)] ; physics: TRAIN_OBSERVER
        [(978)  (inc-ht! unit-cnt-ht 'colossus 1)] ; physics: TRAIN_COLOSSUS
        [(979)  (inc-ht! unit-cnt-ht 'immortal 1)] ; physics: TRAIN_IMMORTAL
        [(994)  (inc-ht! unit-cnt-ht 'disruptor 1)] ; physics: TRAIN_DISRUPTOR
        [(946)  (inc-ht! unit-cnt-ht 'phoenix 1)] ; physics: TRAIN_PHOENIX
        [(948)  (inc-ht! unit-cnt-ht 'carrier 1)] ; physics: TRAIN_CARRIER
        [(950)  (inc-ht! unit-cnt-ht 'void-ray 1)] ; physics: TRAIN_VOIDRAY
        [(954)  (inc-ht! unit-cnt-ht 'oracle 1)] ; physics: TRAIN_ORACLE
        [(955)  (inc-ht! unit-cnt-ht 'tempest 1)] ; physics: TRAIN_TEMPEST
        [else (void)]))

    (for ([u (in-list ally-units)]
          #:when (and (hash? u)
                      (not (or (eq? (hash-ref u 'is-hallucination #f) #t)
                               (eq? (hash-ref u 'hallucination? #f) #t)
                               (equal? (hash-ref u 'is-hallucination #f) 1))))) ; physics: 1 = SC2 hallucinated unit (0 real supply/count)
      (define raw-usym (unit-type-sym u))
      (case raw-usym
        [(larva)
         (define lid (hash-ref u 'id 0))
         (when (> lid 0) (set! larva-recs (cons u larva-recs)))]
        [(egg)
         (for ([aid (in-list (extract-record-order-aids u))])
           (record-train-aid! aid))]
        [(baneling-cocoon)
         (inc-ht! unit-cnt-ht 'baneling 1)]
        [(ravager-cocoon)
         (inc-ht! unit-cnt-ht 'ravager 1)]
        [(lurker-egg lurker-mp-egg)
         (inc-ht! unit-cnt-ht 'lurker 1)]
        [(brood-lord-cocoon)
         (inc-ht! unit-cnt-ht 'brood-lord 1)]
        [(overseer-cocoon)
         (inc-ht! unit-cnt-ht 'overseer 1)]
        [(transport-overlord-cocoon overlord-transport-cocoon overlord-transport)
         (inc-ht! unit-cnt-ht 'overlord-transport 1)
         (inc-ht! unit-cnt-ht 'overlord 1)]
        [(overlord-cocoon)
         (define aids (extract-record-order-aids u))
         (if (memv 2708 aids) ; physics: MORPH_OVERLORDTRANSPORT
             (begin
               (inc-ht! unit-cnt-ht 'overlord-transport 1)
               (inc-ht! unit-cnt-ht 'overlord 1))
             (inc-ht! unit-cnt-ht 'overseer 1))]
        [(cocoon)
         (for ([aid (in-list (extract-record-order-aids u))])
           (case aid
             [(4121) (inc-ht! unit-cnt-ht 'baneling 1)] ; physics: MORPH_BANELING
             [(2330) (inc-ht! unit-cnt-ht 'ravager 1)] ; physics: MORPH_RAVAGER
             [(2332) (inc-ht! unit-cnt-ht 'lurker 1)] ; physics: MORPH_LURKER
             [(1372) (inc-ht! unit-cnt-ht 'brood-lord 1)] ; physics: MORPH_BROODLORD
             [(1448) (inc-ht! unit-cnt-ht 'overseer 1)] ; physics: MORPH_OVERSEER
             [(2708) (inc-ht! unit-cnt-ht 'overlord-transport 1)] ; physics: MORPH_OVERLORDTRANSPORT
             [else (void)]))]
        [else
         (define usym (fast-canonical-unit-sym raw-usym))
         (inc-ht! unit-cnt-ht usym 1)]))

    ;; Include active in-progress unit training orders on `non-tumor-ally-bldgs`
    (for ([b (in-list non-tumor-ally-bldgs)] #:when (and (hash? b) (bldg-ready? b)))
      (for ([aid (in-list (extract-record-order-aids b))])
        (record-train-aid! aid)))

    ;; Prefer Larva on-screen or within 7.5t of a bound CG 4 Hatchery/Lair/Hive first,
    ;; then closest to Main Base.
    (define fix-pre-larva? (fp2:attention-feedback-fixation-ready? fb-pre))
    (define (larva-cg4-admissible-rank lu)
      (define lx (exact->inexact (hash-ref lu 'x base-x)))
      (define ly (exact->inexact (hash-ref lu 'y base-y)))
      (if (or (and fix-pre-larva? (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y lx ly 23.0 15.0)) ; physics: 23x15 viewport inset
              (within-bound-cg4-hatch? lx ly))
          0 ; governor-param: rank 0 for immediately admissible CG 4 / on-screen Larva
          1)) ; governor-param: rank 1 for unbound off-screen Larva
    (define sorted-larva-recs
      (sort (reverse larva-recs)
            (lambda (a b)
              (define ra (larva-cg4-admissible-rank a))
              (define rb (larva-cg4-admissible-rank b))
              (if (not (= ra rb))
                  (< ra rb)
                  (< (fast-dist2d base-x base-y
                                  (exact->inexact (hash-ref a 'x base-x))
                                  (exact->inexact (hash-ref a 'y base-y)))
                     (fast-dist2d base-x base-y
                                  (exact->inexact (hash-ref b 'x base-x))
                                  (exact->inexact (hash-ref b 'y base-y))))))))
    (define larva-tags
      (map (lambda (lu) (hash-ref lu 'id 0)) sorted-larva-recs))

    (define larva-cnt
      (max (length larva-tags)
           (safe-nonneg-int (hash-ref obs 'larva-count 0) 0)))

    (define gas-harvesters
      (let ([explicit-gh (or (hash-ref raw-obs 'gas-harvesters #f)
                             (hash-ref raw-obs 'vespene-harvesters #f))])
        (if (real? explicit-gh)
            (safe-nonneg-int explicit-gh 0) ; physics: 0 gas harvesters floor
            (for/sum ([b (in-list non-tumor-ally-bldgs)]
                      #:when (and (hash? b)
                                  (not (ally-gas-bldg-depleted? b))
                                  (memq (fast-canonical-structure-sym (unit-type-sym b))
                                        '(refinery assimilator extractor))))
              (safe-nonneg-int (hash-ref b 'assigned-harvesters 0) 0))))) ; physics: 0 assigned harvesters floor

    (define min-harvesters
      (let ([explicit-mh (hash-ref raw-obs 'mineral-harvesters #f)])
        (if (real? explicit-mh)
            (safe-nonneg-int explicit-mh 0) ; physics: 0 mineral harvesters floor
            (max 0 (- (length workers) gas-harvesters (set-count claimed-builders)))))) ; physics: >=0 mineral harvesters

    (define supply-sym
      (case race [(Zerg) 'overlord] [(Protoss) 'pylon] [else 'supply-depot]))
    (define in-prog-supply-providers
      (case race
        [(Zerg)
         (for/sum ([u (in-list ally-units)] #:when (hash? u))
           (if (and (eq? (unit-type-sym u) 'egg)
                    (memv 1344 (extract-record-order-aids u))) ; physics: 1344 = LARVATRAIN_OVERLORD
               1 ; physics: +1 Overlord egg
               0))] ; physics: 0 non-Overlord egg
        [else
         (max 0 (- (hash-ref tot-bldg-ht supply-sym 0)
                   (hash-ref rdy-bldg-ht supply-sym 0)))])) ; physics: incomplete/walking supply structures
    (define base-pending-supply-pts
      (cond
        [(real? (hash-ref raw-obs 'pending-supply-points #f))
         (safe-nonneg-int (hash-ref raw-obs 'pending-supply-points 0) 0)] ; physics: canonical pending supply points
        [else
         (* 8 ; physics: 8 supply points per Supply Depot / Pylon / Overlord
            (max (safe-nonneg-int (hash-ref obs 'pending-supply 0) 0) ; physics: pending provider count
                 in-prog-supply-providers))]))
    (define pending-supply
      (max (+ base-pending-supply-pts
              (* 8 (hash-ref walking-bldg-cnt-ht supply-sym 0))) ; physics: 8 supply points per walking supply builder
           (* 8 (order-ledger-pending-count-for-type oledger supply-sym frame)) ; physics: 8 supply points per ledger supply order
           (* 8 in-prog-supply-providers))) ; physics: 8 supply points per in-progress provider

    (define raw-refusals
      (rt-active-physical-refusals rt frame (hash-ref obs 'wire-placement-refusals #f)))
    (define ledger-refusals
      (for/hasheq ([(ksym kval) (in-hash raw-refusals)])
        (values ksym (if (pair? kval) (cdr kval) kval))))

    (define opening-viability-now (rt-cheese-opening-viability rt))
    (define cphase-step (rt-cheese-phase rt))
    (define cheese-followup-or-fallback?
      (and (rt-cheese-mode? rt)
           (not (rt-skip-build-order? rt))
           (memq cphase-step '(follow-up fallback))
           #t))
    (define cheese-opening-window?
      (and (cheese-mode-active? rt)
           (not cheese-followup-or-fallback?)))
    (define cspec-step (rt-cheese-active-spec rt))
    (define cpb0-step (and cspec-step (builds:lookup-playbook-by-id (cheese-build-spec-id cspec-step))))
    (define cmeta0-step (and cpb0-step (bo-schema:bo-playbook-cheese-meta cpb0-step)))
    (define base-fb-step
      (cond
        [cmeta0-step (max 60.0 (exact->inexact (bo-schema:bo-cheese-meta-fallback-macro-sec cmeta0-step)))] ; pro-data: >=60.0s fallback horizon
        [cspec-step (max 60.0 (exact->inexact (cheese-build-spec-fallback-macro-sec cspec-step)))] ; pro-data: >=60.0s fallback horizon
        [else 300.0])) ; pro-data: 300.0s default cheese window
    (define eff-fb-step
      (max 60.0 (* (max 0.22 (min 1.0 opening-viability-now)) base-fb-step))) ; governor-param: non-tautological viability-scaled fallback sec
    (define sec-now-step (/ (exact->inexact frame) SC2-FASTER-FPS)) ; physics: frame / 22.4 fps
    (define smooth-cheese-window-rem
      (if cheese-opening-window?
          (max 0.0 (min 1.0 (/ (- eff-fb-step sec-now-step) eff-fb-step))) ; physics: [0.0, 1.0] remaining cheese window fraction (0.0 at eff-fb)
          0.0)) ; physics: 0.0 once graduated to follow-up/fallback or outside cheese mode
    (define eff-fu-id-step
      (let* ([raw-fu (or (hash-ref (rt-cheese-state rt) 'followup-build-id #f)
                         (and cmeta0-step (bo-schema:bo-cheese-meta-followup-build-id cmeta0-step)))]
             [known-er-step? (and (memq enemy-race '(Zerg Terran Protoss)) #t)]
             [def-pb-step (and known-er-step? (builds:lookup-default-playbook race enemy-race))]
             [raw-fu-pb (and raw-fu (builds:lookup-playbook-by-id raw-fu))])
        (if (and def-pb-step
                 (or (not raw-fu-pb)
                     (not (eq? (bo-schema:bo-playbook-matchup raw-fu-pb)
                               (bo-schema:bo-playbook-matchup def-pb-step)))))
            (bo-schema:bo-playbook-id def-pb-step)
            raw-fu)))
    (define followup-pb-step
      (and (rt-cheese-mode? rt)
           (not (rt-skip-build-order? rt))
           eff-fu-id-step
           (builds:lookup-playbook-by-id eff-fu-id-step)))
    (define override-pb
      (cond
        [cheese-followup-or-fallback?
         (or followup-pb-step (builds:lookup-default-playbook race enemy-race))]
        [cheese-opening-window?
         (cond
           [(and (>= sec-now-step eff-fb-step) followup-pb-step)
            followup-pb-step]
           [(and cpb0-step cmeta0-step)
            (struct-copy bo-schema:bo-playbook cpb0-step
                         [cheese-meta (struct-copy bo-schema:bo-cheese-meta cmeta0-step
                                                   [fallback-macro-sec eff-fb-step]
                                                   [followup-build-id (or eff-fu-id-step
                                                                          (bo-schema:bo-cheese-meta-followup-build-id cmeta0-step))])])]
           [else cpb0-step])]
        [else #f]))

    (define proxy-pt
      (or (rt-cheese-proxy-xy rt)
          (let ([pt (cons (+ base-x (* 0.62 (- enemy-x base-x))) ; physics: 62% forward proxy anchor
                          (+ base-y (* 0.62 (- enemy-y base-y))))]) ; physics: 62% forward proxy anchor
            (when (rt-cheese-mode? rt)
              (hash-set! (rt-cheese-state rt) 'proxy-xy pt))
            pt)))

    (define avail-min-after-escrow
      (max 0 (- (safe-nonneg-int (hash-ref obs 'minerals 0) 0) walking-escrow-min))) ; physics: deduct unpaid walking-builder mineral escrow
    (define avail-gas-after-escrow
      (max 0 (- (safe-nonneg-int (hash-ref obs 'gas 0) 0) walking-escrow-gas))) ; physics: deduct unpaid walking-builder gas escrow

    (define raw-wr-trig-now?
      (and (<= frame 2464) ; pro-data: <=110.0s (2464f) early worker-rush latch trigger window
           (or (let ([ts-wr (fp-threat-summary step-fp)])
                 (and ts-wr (threat-summary-worker-rush? ts-wr)))
               (let ([sum-wr (and b-owm (opponent-world-model-last-summary b-owm))])
                 (and sum-wr (opponent-world-summary-early-worker-rush-active? sum-wr)))
               (>= (count (lambda (e)
                            (and (hash? e)
                                 (memq (fast-canonical-unit-sym (unit-type-sym e)) '(probe scv drone))
                                 (<= (fast-dist2d base-x base-y
                                                  (exact->inexact (hash-ref e 'x 9999.0))
                                                  (exact->inexact (hash-ref e 'y 9999.0)))
                                     22.0))) ; physics: <=22.0t Main TownHall early worker rush perimeter
                          enemy-units)
                   5)))) ; pro-data: >=5 enemy workers rushing Main pre-110s latches defend-worker-rush
    (when raw-wr-trig-now?
      (hash-set! (rt-l2-scratch rt) 'v2-worker-rush-latch-until-frame
                 (max (hash-ref (rt-l2-scratch rt) 'v2-worker-rush-latch-until-frame -1)
                      (+ frame 336)))) ; pro-data: >=336f (15.0s) defend-worker-rush anti-flicker hold
    (define wr-latched-now?
      (<= frame (hash-ref (rt-l2-scratch rt) 'v2-worker-rush-latch-until-frame -1)))

    (define step-bilateral-attrition
      (if (and b-owm (>= (opponent-world-model-last-frame b-owm) 0)) ; physics: >=0 active OWM frame
          (owm-bilateral-attrition b-owm #:frame frame)
          (owm-bilateral-attrition #f)))

    (define m-in
      (m2:macro-step-input
       frame
       race
       enemy-race
       avail-min-after-escrow
       avail-gas-after-escrow
       (safe-nonneg-int (hash-ref obs 'supply-used 0) 0) ; physics: 0 supply-used floor
       (safe-nonneg-int (hash-ref obs 'supply-cap 15) 15) ; physics: 15 LotV initial supply cap
       pending-supply
       larva-cnt
       min-harvesters
       gas-harvesters
       (for/hasheq ([(k v) (in-hash rdy-bldg-ht)]) (values k v))
       (for/hasheq ([(k v) (in-hash tot-bldg-ht)]) (values k v))
       (for/hasheq ([(k v) (in-hash unit-cnt-ht)]) (values k v))
       #f
       researched-upgs
       pending-upgs
       (for/hasheq ([(k v) (in-hash open-slots-ht)]) (values k v))
       (for/hasheq ([(k v) (in-hash slot-next-free-ht)]) (values k v))
       (for/hasheq ([(k v) (in-hash in-progress-etas-ht)]) (values k v))
       ledger-refusals
       step-fp
       b-owm
       override-pb
       (hasheq 'main (cons base-x base-y)
               'natural (cons nat-x nat-y)
               'third (cons third-x third-y)
               'enemy-main (cons enemy-x enemy-y)
               'enemy-natural (cons enemy-exp-x enemy-exp-y)
               'proxy proxy-pt
               'opening-viability opening-viability-now
               'cheese-window-rem smooth-cheese-window-rem
               'rush-posterior (let ([lt (live-bot-runtime-last-telemetry rt)])
                                 (if (hash? lt)
                                     (exact->inexact (safe-finite-real (hash-ref lt 'rush-posterior 0.0) 0.0)) ; physics: 0.0 default rush posterior
                                     0.0)) ; physics: 0.0 default rush posterior
               'zero-econ-last-stand? zero-econ-last-stand?
               'worker-rush-latched? wr-latched-now?
               'nuke-alert-active? nuke-alert-active?
               'nuke-points active-nuke-pts
               'last-proactive-scan-loop
               (let ([psf (hash-ref (rt-l2-scratch rt) 'v2-last-advance-scan-frame -9999)]) ; physics: -9999 initial ready frame
                 (if (< frame psf) -9999 psf)) ; physics: rewind-safe advance scan loop
               'last-energy-recharge-frame
               (let ([prf (hash-ref (rt-l2-scratch rt) 'v2-last-energy-recharge-frame -9999)]) ; physics: -9999 initial ready frame
                 (if (< frame prf) -9999 prf)) ; physics: rewind-safe recharge loop
               'recharge-off-cooldown?
               (let* ([prf (hash-ref (rt-l2-scratch rt) 'v2-last-energy-recharge-frame -9999)] ; physics: -9999 initial ready frame
                      [eff-prf (if (< frame prf) -9999 prf)]) ; physics: rewind-safe recharge loop
                 (>= (- frame eff-prf) 1344)) ; physics: 60.0s (1344f @ 22.4 fps) SC2 Energy Recharge cooldown
               'active-tumor-count
               (let ([ut (live-bot-runtime-used-creep-tumors rt)])
                 (for/sum ([b (in-list all-ally-tumor-recs)] #:when (hash? b))
                   (define tid (hash-ref b 'id 0)) ; physics: 0 null tag
                   (define tsym (unit-type-sym b))
                   (if (or (memq tsym '(creep-tumor creep-tumor-queen))
                           (and (eq? tsym 'creep-tumor-burrowed)
                                (> tid 0) ; physics: positive tumor tag
                                (not (and (set? ut) (set-member? ut tid)))))
                       1 ; physics: +1 active unspent creep tumor
                       0))) ; physics: 0 spent/non-tumor structure
               'enemy-capital-air-count clean-enemy-capital-air-count
               'enemy-capital-air-value clean-enemy-capital-air-value
               'enemy-upgrades clean-enemy-upgrades
               'enemy-max-atk-upg clean-enemy-max-atk
               'enemy-max-arm-upg clean-enemy-max-arm
               'enemy-max-shd-upg clean-enemy-max-shd
               'bilateral-attrition step-bilateral-attrition
               'own-workers-lost (hash-ref step-bilateral-attrition 'own-workers-lost 0) ; physics: 0 default
               'own-army-val-lost (hash-ref step-bilateral-attrition 'own-army-val-lost 0) ; physics: 0 default
               'own-struct-val-lost (hash-ref step-bilateral-attrition 'own-struct-val-lost 0) ; physics: 0 default
               'own-total-resources-lost (hash-ref step-bilateral-attrition 'own-total-resources-lost 0) ; physics: 0 default
               'own-recent-60s-lost-val (hash-ref step-bilateral-attrition 'own-recent-60s-lost-val 0) ; physics: 0 default
               'own-recent-60s-lost (hash-ref step-bilateral-attrition 'own-recent-60s-lost-val 0) ; physics: 0 default
               'enemy-workers-killed (hash-ref step-bilateral-attrition 'enemy-workers-killed 0) ; physics: 0 default
               'enemy-army-val-killed (hash-ref step-bilateral-attrition 'enemy-army-val-killed 0) ; physics: 0 default
               'enemy-struct-val-destroyed (hash-ref step-bilateral-attrition 'enemy-struct-val-destroyed 0) ; physics: 0 default
               'enemy-total-resources-lost (hash-ref step-bilateral-attrition 'enemy-total-resources-lost 0) ; physics: 0 default
               'enemy-recent-60s-killed-val (hash-ref step-bilateral-attrition 'enemy-recent-60s-killed-val 0) ; physics: 0 default
               'enemy-recent-60s-killed (hash-ref step-bilateral-attrition 'enemy-recent-60s-killed-val 0) ; physics: 0 default
               'net-workers-killed-diff (hash-ref step-bilateral-attrition 'net-workers-killed-diff 0) ; physics: 0 default
               'net-army-trade-diff (hash-ref step-bilateral-attrition 'net-army-trade-diff 0) ; physics: 0 default
               'net-resources-lost-diff (hash-ref step-bilateral-attrition 'net-resources-lost-diff 0) ; physics: 0 default
               'rolling-60s-trade-ratio (hash-ref step-bilateral-attrition 'rolling-60s-trade-ratio 1.0)))) ; physics: 1.0 parity default

    (when (and cheese-opening-window? cspec-step)
      (hash-set! (rt-cheese-state rt) 'bo-seeded-spec-id (cheese-build-spec-id cspec-step)))
    (set! m-out (m2:step-macro-engine! (rt-macro-engine-state rt) m-in))

    ;; Synchronize `rt-cheese-state` on the exact step `bo-executor` branches/aborts out of
    ;; the active cheese playbook and cancel/recall pre-dispatched unplaced proxy builders!
    (let* ([bof-out (and m-out (m2:macro-step-output-bo-front m-out))]
           [act-pb-out (and (bo-schema:bo-front-result? bof-out) (bo-schema:bo-front-result-active-playbook bof-out))]
           [forced-p-out (and (bo-schema:bo-front-result? bof-out) (bo-schema:bo-front-result-forced-posture bof-out))]
           [br-rsn-out (and (bo-schema:bo-front-result? bof-out) (bo-schema:bo-front-result-branched-reason bof-out))]
           [m-post-out (and m-out (m2:macro-step-output-posture m-out))]
           [bo-aborted-now?
            (and (cheese-mode-active? rt)
                 (not (memq (rt-cheese-phase rt) '(follow-up fallback)))
                 cspec-step
                 (or (and (eq? (hash-ref (rt-cheese-state rt) 'bo-seeded-spec-id #f)
                               (cheese-build-spec-id cspec-step))
                          (bo-schema:bo-playbook? act-pb-out)
                          (not (eq? (bo-schema:bo-playbook-id act-pb-out) (cheese-build-spec-id cspec-step))))
                     (memq forced-p-out '(defend-rush defend-worker-rush))
                     (and br-rsn-out (memq m-post-out '(defend-rush defend-worker-rush)))))])
      (when (or bo-aborted-now? (and (rt-cheese-mode? rt) (eq? (rt-cheese-phase rt) 'fallback)))
        (define cst-ab0 (rt-cheese-state rt))
        (define recall-pwids (mutable-seteqv))
        (for ([pw (in-list (let ([v (hash-ref cst-ab0 'proxy-worker-tags '())]) (if (list? v) v '())))]
              #:when (and (exact-integer? pw) (> pw 0))) ; physics: >0 worker tag
          (set-add! recall-pwids pw))
        (when bo-aborted-now?
          (hash-set! cst-ab0 'fallback-triggered? #t)
          (hash-set! cst-ab0 'cheese-phase 'fallback)
          (when eff-fu-id-step (hash-set! cst-ab0 'followup-build-id eff-fu-id-step))
          (hash-set! cst-ab0 'proxy-worker-tags '())
          (hash-set! cst-ab0 'pulled-worker-tags '()))
        (define (proxy-site-rec? bsym bx0 by0)
          (ally-forward-or-proxy-structure? (hasheq 'type bsym 'x bx0 'y by0) (cons base-x base-y) (cons nat-x nat-y) proxy-pt))
        (for ([kv (in-list (hash->list ctable))] #:when (and (pair? kv) (vector? (cdr kv))))
          (define crec (cdr kv))
          (when (and (memq (vector-ref crec 0) '(walking-to-reveal issued-build))
                     (or (and (> (vector-length crec) 11) (eq? (vector-ref crec 11) #t)) ; governor-param: slot 11 proxy flag
                         (proxy-site-rec? (vector-ref crec 1) (vector-ref crec 5) (vector-ref crec 6))))
            (set-add! recall-pwids (vector-ref crec 3)) ; governor-param: slot 3 builder tag
            (set-remove! claimed-builders (vector-ref crec 3))
            (hash-remove! ctable (car kv))))
        (when (and (vector? active-pending-build-escrow)
                   (or (and (> (vector-length active-pending-build-escrow) 7) (eq? (vector-ref active-pending-build-escrow 7) #t))
                       (proxy-site-rec? (vector-ref active-pending-build-escrow 0)
                                        (vector-ref active-pending-build-escrow 2)
                                        (vector-ref active-pending-build-escrow 3))))
          (set-add! recall-pwids (vector-ref active-pending-build-escrow 1)) ; governor-param: slot 1 builder tag
          (set-remove! claimed-builders (vector-ref active-pending-build-escrow 1))
          (set! active-pending-build-escrow #f)
          (hash-remove! (rt-l2-scratch rt) 'v2-pending-build-escrow))
        (when oledger
          (define kept-rs
            (for/fold ([acc '()]) ([rs (in-list (in-progress-order-ledger-reserved-sites oledger))])
              (if (proxy-site-rec? (reserved-build-site-bldg-sym rs) (reserved-build-site-x rs) (reserved-build-site-y rs))
                  (begin (set-add! recall-pwids (reserved-build-site-builder-id rs)) acc)
                  (cons rs acc))))
          (set-in-progress-order-ledger-reserved-sites! oledger (reverse kept-rs)))
        (for ([w (in-list workers)])
          (define wid (hash-ref w 'id 0)) ; physics: 0 null tag
          (define wx (exact->inexact (hash-ref w 'x base-x)))
          (define wy (exact->inexact (hash-ref w 'y base-y)))
          (when (and (> wid 0)
                     (or (set-member? recall-pwids wid)
                         (and (worker-has-engine-build-order? w)
                              (> (fast-dist2d wx wy base-x base-y) 32.0) ; physics: >32.0t outside Main
                              (> (fast-dist2d wx wy nat-x nat-y) 24.0))) ; physics: >24.0t outside Natural
                     (not (for/or ([b (in-list ally-bldgs)] #:when (hash? b))
                            (and (not (eq? (hash-ref b 'in-transit? #f) #t))
                                 (< (exact->inexact (hash-ref b 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS)
                                 (<= (fast-dist2d wx wy
                                                  (exact->inexact (hash-ref b 'x -9999.0))
                                                  (exact->inexact (hash-ref b 'y -9999.0)))
                                     4.5))))) ; physics: <=4.5t actively constructing placed foundation
            (set-remove! claimed-builders wid)
            (hash-set! ret-wht wid -1000))))) ; governor-param: -1000 triggers immediate home MOVE recall

    ;; Update demand state for downstream consumers / telemetry
    (define fr-out (m2:macro-step-output-flow-report m-out))
    (define dem-st (rt-macro-demand-state rt))
    (hash-set! dem-st 'mineral-demand-rate (m2:flow-stoichiometry-report-mineral-demand-rate fr-out))
    (hash-set! dem-st 'gas-demand-rate (m2:flow-stoichiometry-report-gas-demand-rate fr-out))
    (hash-set! dem-st 'desired-gas-workers (m2:flow-stoichiometry-report-target-gas-workers fr-out))

    ;; Helper: select closest available harvest worker to `(tx, ty)`, strictly
    ;; excluding active scouts (`'v2-scout-worker-id`, `pending-scout-wid`) and
    ;; active proxy workers (`proxy-wtags` when `(not prefer-proxy?)`).
    (define proxy-wtags (rt-cheese-proxy-worker-tags rt))
    (define (pick-builder-worker tx ty [prefer-proxy? #f])
      (define active-scout-wid (hash-ref scout-st-top 'v2-scout-worker-id #f))
      (define avail
        (filter (lambda (w)
                  (define wid (hash-ref w 'id 0)) ; physics: 0 null tag
                  (and (> wid 0) ; physics: positive worker tag
                       (not (set-member? claimed-builders wid))
                       (not (and active-scout-wid (= wid active-scout-wid)))
                       (not (and pending-scout-wid (= wid pending-scout-wid)))
                       (or prefer-proxy? (not (set-member? proxy-wtags wid)))))
                workers))
      (define non-ret-avail
        (if (and (not prefer-proxy?) (> (hash-count ret-wht) 0)) ; physics: >0 returning cross-map workers
            (let ([hw (filter (lambda (w) (not (hash-has-key? ret-wht (hash-ref w 'id 0)))) avail)])
              (if (pair? hw) hw avail))
            avail))
      (define cands
        (if (and prefer-proxy? (not (set-empty? proxy-wtags)))
            (let ([pw (filter (lambda (w) (set-member? proxy-wtags (hash-ref w 'id 0))) non-ret-avail)])
              (if (pair? pw) pw non-ret-avail))
            non-ret-avail))
      (and (pair? cands)
           (let ([best (argmin (lambda (w)
                                 (+ (if (worker-carrying-minerals-or-gas? w) 18.0 0.0) ; physics: prefer non-cargo worker
                                    (fast-dist2d tx ty
                                                 (exact->inexact (hash-ref w 'x base-x))
                                                 (exact->inexact (hash-ref w 'y base-y)))))
                               cands)])
             (set-add! claimed-builders (hash-ref best 'id 0)) ; physics: 0 null tag
             best)))

    ;; Helper: fallback spiral placement when offline unit tests omit `map-grids`
    (define active-swap-land-pts
      (let ([sw-ht (rt-addon-swap-state rt)])
        (if (not (hash? sw-ht))
            '()
            (for/fold ([acc '()]) ([kv (in-list (hash->list sw-ht))])
              (define k (car kv))
              (define v (cdr kv))
              (cond
                [(not (and (exact-integer? k) (> k 0))) acc] ; physics: >0 structure tag key
                [(and (pair? ally-bldgs) (not (hash-has-key? bldg-by-tag k)))
                 (hash-remove! sw-ht k)
                 (hash-remove! sw-ht (cons 'land-assign-f k))
                 (hash-remove! sw-ht (cons 'was-airborne? k))
                 (hash-remove! sw-ht (cons 'wait-lift k))
                 acc]
                [(and (pair? v) (real? (car v)) (real? (cdr v)))
                 (cons (cons (exact->inexact (car v)) (exact->inexact (cdr v))) acc)]
                [else acc])))))
    (define step-reserved-pts
      (append
       active-swap-land-pts
       (if (vector? active-pending-build-escrow)
           (list (cons (exact->inexact (vector-ref active-pending-build-escrow 2)) ; governor-param: escrow target-x slot
                       (exact->inexact (vector-ref active-pending-build-escrow 3)))) ; governor-param: escrow target-y slot
           '())
       (if (vector? active-pending-expand-escrow)
           (list (cons (exact->inexact (vector-ref active-pending-expand-escrow 2)) ; governor-param: expand escrow target-x slot
                       (exact->inexact (vector-ref active-pending-expand-escrow 3)))) ; governor-param: expand escrow target-y slot
           '())))
    (define spillover-auto-bldg-syms
      '(supply-depot pylon gateway barracks factory starport robotics-facility stargate))
    (define high-tech-main-only-syms
      '(templar-archive dark-shrine robotics-bay fleet-beacon infestation-pit
        lurker-den spire greater-spire ultralisk-cavern fusion-core ghost-academy
        forge twilight-council cybernetics-core engineering-bay armory evolution-chamber))
    (define simcity-step-sig
      (list race enemy-race
            (exact-round base-x) (exact-round base-y)
            (exact-round nat-x) (exact-round nat-y)
            (length non-tumor-ally-bldgs)
            (count bldg-ready? non-tumor-ally-bldgs)
            (for/fold ([acc 0]) ([b (in-list non-tumor-ally-bldgs)] #:when (hash? b)) ; physics: 0 initial coordinate checksum
              (bitwise-xor acc
                           (+ (* 131 (exact-round (exact->inexact (hash-ref b 'x 0.0)))) ; governor-param: 131 hash prime
                              (exact-round (exact->inexact (hash-ref b 'y 0.0)))))) ; physics: 0.0 fallback coord
            (hash-count rej-sites-ht)
            (hash-count ctable)
            (length (in-progress-order-ledger-reserved-sites oledger))
            (length recent-bldg-death-sites)))
    (define simcity-memo-ht
      (let* ([l2s-sc (rt-l2-scratch rt)]
             [prev-sig (hash-ref l2s-sc 'v2-simcity-memo-sig #f)]
             [ht0 (hash-ref! l2s-sc 'v2-simcity-memo-ht (lambda () (make-hash)))])
        (when (or (not (equal? prev-sig simcity-step-sig))
                  (> (hash-count ht0) 128)) ; governor-param: 128 max cached SimCity queries
          (hash-clear! ht0)
          (hash-set! l2s-sc 'v2-simcity-memo-sig simcity-step-sig))
        ht0))
    (define bldg14-memo-ht (make-hash))
    (define (count-ally-bldgs-within-14 px py)
      (hash-ref!
       bldg14-memo-ht
       (cons px py)
       (lambda ()
         (for/sum ([b (in-list non-tumor-ally-bldgs)]
                   #:when (and (hash? b)
                               (real? (hash-ref b 'x #f))
                               (real? (hash-ref b 'y #f))))
           (if (<= (fast-dist2d px py
                                (exact->inexact (hash-ref b 'x -999.0))
                                (exact->inexact (hash-ref b 'y -999.0)))
                   14.0) ; physics: 14.0t per-base SimCity footprint radius
               1
               0)))))
    (define (owned-ready-th-within-14 px py)
      (for/or ([th (in-list (frame-perception-ally-completed-ths step-fp))])
        (and (hash? th)
             (bldg-ready? th)
             (real? (hash-ref th 'x #f))
             (real? (hash-ref th 'y #f))
             (let ([tx (exact->inexact (hash-ref th 'x -999.0))]
                   [ty (exact->inexact (hash-ref th 'y -999.0))])
               (and (<= (fast-dist2d px py tx ty) 14.0) ; physics: 14.0t TownHall base match radius
                    (cons tx ty))))))
    (define spillover-anchor-memo-ht (make-hasheq))
    (define (resolve-auto-spillover-anchor-uncached canon-b)
      (define terran-prod-cluster?
        (and (eq? race 'Terran)
             (memq canon-b '(barracks factory starport))))
      (define main-spill-floor
        (cond
          [terran-prod-cluster? 13] ; pro-data: keep Terran addon-swap production clustered on Main up to 13 structures
          [(eq? canon-b 'supply-depot) 11] ; pro-data: Main plateau holds ~8-11 Depots + production before outer spillover
          [else 7])) ; governor-param: 7 non-Terran Main structure spillover floor
      (cond
        [(or (< (length non-tumor-ally-bldgs) 9) ; governor-param: >= 9 total structures before base spillover
             (not (memq canon-b spillover-auto-bldg-syms)))
         (cons base-x base-y)]
        [else
         (define main-cnt (count-ally-bldgs-within-14 base-x base-y))
         (cond
           [(< main-cnt main-spill-floor)
            (cons base-x base-y)]
           [else
            (define unblock-home-only?
              (and (memq canon-b '(pylon supply-depot))
                   (>= step-sup-used-bldg step-sup-cap-bldg))) ; governor-param: hard supply-blocked unblock Pylon/Depot clamps to Main/Natural
            (define (th-safe? pt)
              (and (pair? pt)
                   (if unblock-home-only?
                       (outer-th-safe? pt)
                       (< (enemy-combat-val-within-18t (car pt) (cdr pt)) 100.0)))) ; governor-param: < 100.0 enemy threat floor
            (define nat-th
              (and (> (fast-dist2d base-x base-y nat-x nat-y) 10.0) ; physics: distinct natural base
                   (owned-ready-th-within-14 nat-x nat-y)))
            (define nat-cnt
              (if nat-th (count-ally-bldgs-within-14 (car nat-th) (cdr nat-th)) 0)) ; physics: 0 fallback count
            (define third-th0
              (and (> (fast-dist2d base-x base-y third-x third-y) 10.0) ; physics: distinct third base
                   (or (not nat-th) (> (fast-dist2d (car nat-th) (cdr nat-th) third-x third-y) 10.0)) ; physics: distinct from natural
                   (owned-ready-th-within-14 third-x third-y)))
            (define third-cnt
              (if third-th0 (count-ally-bldgs-within-14 (car third-th0) (cdr third-th0)) 999)) ; governor-param: 999 sentinel when unowned
            (define outer-th-pts
              (sort
               (for/fold ([acc '()])
                         ([th (in-list (frame-perception-ally-completed-ths step-fp))]
                          #:when (and (hash? th) (bldg-ready? th)
                                      (real? (hash-ref th 'x #f)) (real? (hash-ref th 'y #f))))
                 (define tx (exact->inexact (hash-ref th 'x -999.0))) ; physics: off-map sentinel
                 (define ty (exact->inexact (hash-ref th 'y -999.0))) ; physics: off-map sentinel
                 (define pt (cons tx ty))
                 (if (and (> (fast-dist2d base-x base-y tx ty) 14.0) ; physics: non-main expansion TH
                          (or (not nat-th) (> (fast-dist2d (car nat-th) (cdr nat-th) tx ty) 10.0)) ; physics: non-natural expansion TH
                          (or (not third-th0) (> (fast-dist2d (car third-th0) (cdr third-th0) tx ty) 10.0)) ; physics: non-3rd expansion TH
                          (th-safe? pt)
                          (< (count-ally-bldgs-within-14 tx ty) 10)) ; governor-param: < 10 structures per 3rd..8th expansion ring
                     (cons pt acc)
                     acc))
               < #:key (lambda (pt)
                         (+ (* 12.0 (exact->inexact (count-ally-bldgs-within-14 (car pt) (cdr pt)))) ; governor-param: prefer emptier owned base
                            (fast-dist2d base-x base-y (car pt) (cdr pt))))))
            (cond
              [(and nat-th (th-safe? nat-th) (< nat-cnt 8)) nat-th] ; governor-param: spill to Natural up to 8 structures
              [(and (not unblock-home-only?) third-th0 (th-safe? third-th0) (< third-cnt 8)) third-th0] ; governor-param: spill to 3rd up to 8 structures
              [(and (not unblock-home-only?) (pair? outer-th-pts)) (car outer-th-pts)]
              [(and nat-th (th-safe? nat-th) (< nat-cnt 12)) nat-th] ; governor-param: secondary Natural capacity before Main fallback
              [else (cons base-x base-y)])])]))
    (define (resolve-auto-spillover-anchor bsym)
      (define canon-b (fast-canonical-structure-sym bsym))
      (hash-ref! spillover-anchor-memo-ht canon-b
                 (lambda () (resolve-auto-spillover-anchor-uncached canon-b))))
    (define (ally-or-walking-struct-near? px py syms rad)
      (or (for/or ([b (in-list non-tumor-ally-bldgs)]
                   #:when (and (hash? b)
                               (memq (fast-canonical-structure-sym (unit-type-sym b)) syms)
                               (real? (hash-ref b 'x #f))
                               (real? (hash-ref b 'y #f))))
            (<= (fast-dist2d px py
                             (exact->inexact (hash-ref b 'x -9999.0)) ; physics: off-map sentinel
                             (exact->inexact (hash-ref b 'y -9999.0))) ; physics: off-map sentinel
                rad))
          (for/or ([(_ck crec) (in-hash ctable)]
                   #:when (and (vector? crec)
                               (memq (vector-ref crec 0) '(walking-to-reveal issued-build))
                               (memq (vector-ref crec 1) syms)))
            (<= (fast-dist2d px py (vector-ref crec 5) (vector-ref crec 6)) rad))))
    (define (ready-pylon-near-outer? px py [rad 13.5]) ; physics: 13.5t outer Nexus Pylon reach
      (for/or ([b (in-list non-tumor-ally-bldgs)]
               #:when (and (hash? b)
                           (bldg-ready? b)
                           (memq (fast-canonical-structure-sym (unit-type-sym b)) '(pylon warp-prism-phasing))
                           (real? (hash-ref b 'x #f))
                           (real? (hash-ref b 'y #f))))
        (<= (fast-dist2d px py
                         (exact->inexact (hash-ref b 'x -9999.0)) ; physics: off-map sentinel
                         (exact->inexact (hash-ref b 'y -9999.0))) ; physics: off-map sentinel
            rad)))
    (define step-sup-used-bldg (safe-nonneg-int (hash-ref obs 'supply-used 0) 0)) ; physics: 0 supply-used floor
    (define step-sup-cap-bldg (safe-nonneg-int (hash-ref obs 'supply-cap 15) 15)) ; physics: 15 LotV initial supply cap
    (define (zero-enemy-combat-within-18t? cx cy)
      (not (fp-grid-ormap-within
            (frame-perception-enemy-all-grid step-fp) cx cy 18.0 ; physics: 18.0t zero-enemy combat threat exclusion radius
            (lambda (ee _d2) (and (not (fp-entry-bldg? ee)) (combat-unit-record? (fp-entry-unit ee) #t)))
            #:include-bldgs? #f)))
    (define (corpse-site-within-12t? cx cy)
      (for/or ([ds (in-list recent-bldg-death-sites)] #:when (and (vector? ds) (> (vector-ref ds 2) frame)))
        (<= (fast-dist2d cx cy (vector-ref ds 0) (vector-ref ds 1)) 12.0))) ; physics: 12.0t corpse rebuild exclusion radius
    (define (outer-th-safe? pt)
      (and (pair? pt)
           (zero-enemy-combat-within-18t? (car pt) (cdr pt))
           (not (corpse-site-within-12t? (car pt) (cdr pt)))))
    (define (find-unprotected-outer-th-pt bsym)
      (define cs (fast-canonical-structure-sym bsym))
      (define skip-unblock-pylon?
        (and (memq cs '(pylon supply-depot))
             (>= step-sup-used-bldg step-sup-cap-bldg))) ; governor-param: hard supply-blocked unblock Pylon/Depot stays at safe Main/Natural
      (and (not skip-unblock-pylon?)
           (memq cs '(pylon photon-cannon shield-battery spine-crawler spore-crawler missile-turret))
           (let-values ([(main-def-cnt nat-def-cnt)
                         (for/fold ([mc 0] [nc 0])
                                   ([b (in-list non-tumor-ally-bldgs)]
                                    #:when (and (hash? b)
                                                (memq (fast-canonical-structure-sym (unit-type-sym b))
                                                      '(pylon photon-cannon shield-battery spine-crawler
                                                        spore-crawler missile-turret bunker))
                                                (real? (hash-ref b 'x #f))
                                                (real? (hash-ref b 'y #f))))
                           (define bx0 (exact->inexact (hash-ref b 'x -9999.0))) ; physics: off-map sentinel
                           (define by0 (exact->inexact (hash-ref b 'y -9999.0))) ; physics: off-map sentinel
                           (values (if (<= (fast-dist2d bx0 by0 base-x base-y) 16.0) (add1 mc) mc) ; physics: 16.0t Main zone
                                   (if (<= (fast-dist2d bx0 by0 nat-x nat-y) 16.0) (add1 nc) nc)))]) ; physics: 16.0t Natural zone
             (define nat-has-th?
               (ormap (lambda (th)
                        (and (hash? th) (bldg-ready? th)
                             (<= (fast-dist2d nat-x nat-y
                                              (exact->inexact (hash-ref th 'x -9999.0))
                                              (exact->inexact (hash-ref th 'y -9999.0)))
                                 10.0))) ; physics: <=10.0t Natural TownHall match
                      (frame-perception-ally-completed-ths step-fp)))
             (and (>= main-def-cnt 1) ; governor-param: Main has >=1 static/pylon
                  (or (not nat-has-th?) (>= nat-def-cnt 1)) ; governor-param: Natural covered before outer >44t spillover
                  (>= (+ main-def-cnt nat-def-cnt) 2) ; governor-param: >=2 Main+Nat static/pylons before outer >44t redirect
                  (let ([outer-cands
                         (for/fold ([acc '()])
                                   ([th (in-list (frame-perception-ally-completed-ths step-fp))]
                                    #:when (and (hash? th)
                                                (bldg-ready? th)
                                                (real? (hash-ref th 'x #f))
                                                (real? (hash-ref th 'y #f))))
                           (define tx0 (exact->inexact (hash-ref th 'x -9999.0)))
                           (define ty0 (exact->inexact (hash-ref th 'y -9999.0)))
                           (define dm (fast-dist2d tx0 ty0 base-x base-y))
                           (define cand-pt (cons tx0 ty0))
                           (if (and (> dm 44.0) ; physics: >44.0t outer 3rd/4th+ expansion threshold
                                    (> (fast-dist2d tx0 ty0 nat-x nat-y) 16.0) ; physics: distinct from Natural
                                    (outer-th-safe? cand-pt)
                                    (if (eq? cs 'pylon)
                                        (not (ally-or-walking-struct-near? tx0 ty0 '(pylon) 8.5)) ; physics: 8.5t outer Pylon coverage
                                        (not (ally-or-walking-struct-near? tx0 ty0 (list cs) 15.0)))) ; physics: 15.0t outer static coverage
                               (cons cand-pt acc)
                               acc))])
                    (and (pair? outer-cands)
                         (argmin (lambda (pt)
                                   (+ (if (and (memq cs '(photon-cannon shield-battery))
                                               (not (ready-pylon-near-outer? (car pt) (cdr pt))))
                                          1000.0 0.0) ; governor-param: prefer already-powered outer Nexus first
                                      (fast-dist2d (car pt) (cdr pt) base-x base-y)))
                                 outer-cands)))))))
    (define (enemy-combat-val-within-18t cx cy)
      (for/sum ([eu (in-list enemy-units)]
                #:when (and (hash? eu) (combat-unit-record? eu #t)
                            (real? (hash-ref eu 'x #f)) (real? (hash-ref eu 'y #f))))
        (if (<= (fast-dist2d cx cy
                             (exact->inexact (hash-ref eu 'x 9999.0))
                             (exact->inexact (hash-ref eu 'y 9999.0)))
                18.0) ; physics: 18.0t live enemy combat threat exclusion radius
            (let ([cp (sc2-unit-total-cost-pair (fast-canonical-unit-sym (unit-type-sym eu)) '(100 . 0))])
              (max 50.0 (+ (exact->inexact (car cp)) (* 1.5 (exact->inexact (cdr cp))))))
            0.0)))
    (define (non-def-build-site-unsafe? bsym placement-dir cx cy)
      (define cb (fast-canonical-structure-sym bsym))
      (and (not (eq? placement-dir 'proxy))
           (not (memq cb '(photon-cannon shield-battery spine-crawler spore-crawler
                           missile-turret bunker planetary-fortress)))
           (or (and (eq? cb 'pylon) (not (zero-enemy-combat-within-18t? cx cy)))
               (>= (enemy-combat-val-within-18t cx cy) 100.0) ; governor-param: >=100.0 enemy combat value threat floor
               (corpse-site-within-12t? cx cy))))
    (define (structure-half-width-fb cs)
      (cond
        [(memq cs '(command-center orbital-command planetary-fortress nexus hatchery lair hive)) 2.5] ; physics: 5x5 TownHall half-width
        [(memq cs '(supply-depot supply-depot-lowered pylon missile-turret photon-cannon
                    shield-battery spine-crawler spore-crawler sensor-tower spire greater-spire
                    dark-shrine tech-lab reactor barracks-tech-lab barracks-reactor
                    factory-tech-lab factory-reactor starport-tech-lab starport-reactor)) 1.0] ; physics: 2x2 footprint half-width
        [else 1.5])) ; physics: 3x3 standard structure half-width
    (define step-creep-ref (placement:extract-simcity-creep-ref map-grids))
    (define step-place-ref
      (and (hash? map-grids)
           (let ([p (hash-ref map-grids 'placement-ref #f)])
             (and (procedure? p) (procedure-arity-includes? p 2) p)))) ; physics: 2-arg (ix, iy) placement grid
    (define fb-static-cache #f)
    (define (ensure-fb-static-cache!)
      (or fb-static-cache
          (let ([ba (for/list ([b (in-list non-tumor-ally-bldgs)]
                               #:when (and (hash? b)
                                           (not (eq? (hash-ref b 'flying? #f) #t))
                                           (not (eq? (hash-ref b 'is-flying #f) #t))
                                           (not (memq (unit-type-sym b)
                                                      '(barracks-flying factory-flying starport-flying
                                                        command-center-flying orbital-command-flying)))
                                           (real? (hash-ref b 'x #f)) (real? (hash-ref b 'y #f))))
                      (vector (exact->inexact (hash-ref b 'x -9999.0)) ; physics: off-map sentinel
                              (exact->inexact (hash-ref b 'y -9999.0)) ; physics: off-map sentinel
                              (structure-half-width-fb (fast-canonical-structure-sym (unit-type-sym b)))))]
                [mp (for/list ([m (in-list step-mps)]
                               #:when (and (hash? m) (real? (hash-ref m 'x #f)) (real? (hash-ref m 'y #f))))
                      (cons (exact->inexact (hash-ref m 'x -9999.0))
                            (exact->inexact (hash-ref m 'y -9999.0))))]
                [gy (for/list ([g (in-list step-geysers)]
                               #:when (and (hash? g) (real? (hash-ref g 'x #f)) (real? (hash-ref g 'y #f))))
                      (cons (exact->inexact (hash-ref g 'x -9999.0))
                            (exact->inexact (hash-ref g 'y -9999.0))))])
            (define c (vector ba mp gy))
            (set! fb-static-cache c)
            c)))
    (define (rect-build-clear-fb? cx cy half check-creep?)
      (define sc (ensure-fb-static-cache!))
      (and (or (not check-creep?)
               (not (procedure? step-creep-ref))
               (placement:footprint-free-of-creep? cx cy half half step-creep-ref))
           (or (not (procedure? step-place-ref))
               (let ([x0 (inexact->exact (floor (- cx half)))]
                     [x1 (inexact->exact (floor (+ cx (- half 0.01))))] ; physics: inclusive tile max
                     [y0 (inexact->exact (floor (- cy half)))]
                     [y1 (inexact->exact (floor (+ cy (- half 0.01))))]) ; physics: inclusive tile max
                 (for*/and ([ix (in-range x0 (add1 x1))] [iy (in-range y0 (add1 y1))])
                   (let ([pv (step-place-ref ix iy)])
                     (or (eq? pv #t) (and (number? pv) (> pv 0))))))) ; physics: buildable tile > 0
           (for/and ([bv (in-list (vector-ref sc 0))])
             (define bh (vector-ref bv 2))
             (or (>= (abs (- cx (vector-ref bv 0))) (+ half bh 0.25)) ; physics: 0.25t AABB clearance margin
                 (>= (abs (- cy (vector-ref bv 1))) (+ half bh 0.25)))) ; physics: 0.25t AABB clearance margin
           (for/and ([mp (in-list (vector-ref sc 1))])
             (> (fast-dist2d cx cy (car mp) (cdr mp)) (+ half 1.6))) ; physics: mineral patch footprint clearance
           (for/and ([gy (in-list (vector-ref sc 2))])
             (> (fast-dist2d cx cy (car gy) (cdr gy)) (+ half 2.1))) ; physics: 3x3 vespene geyser clearance
           (for/and ([pt (in-list step-reserved-pts)])
             (> (fast-dist2d cx cy (car pt) (cdr pt)) (+ (* 2.0 half) 0.25))) ; physics: active step reservation clearance
           (for/and ([(rxy exp-f) (in-hash rej-sites-ht)] #:when (> exp-f frame))
             (> (fast-dist2d cx cy (exact->inexact (car rxy)) (exact->inexact (cdr rxy))) 2.0)) ; physics: rejected site clearance
           (for/and ([(_ck crec) (in-hash ctable)]
                     #:when (and (vector? crec) (memq (vector-ref crec 0) '(walking-to-reveal issued-build))))
             (> (fast-dist2d cx cy (vector-ref crec 5) (vector-ref crec 6)) (+ (* 2.0 half) 0.25))) ; physics: in-flight builder clearance
           (for/and ([rs (in-list (in-progress-order-ledger-reserved-sites oledger))])
             (> (fast-dist2d cx cy (reserved-build-site-x rs) (reserved-build-site-y rs)) (+ (* 2.0 half) 0.25))))) ; physics: ledger site clearance
    (define (build-fallback-site-clear? bsym cx cy #:require-home-wall? [req-hw? #f] #:require-addon? [req-addon? #f])
      (define cs (fast-canonical-structure-sym bsym))
      (define half (structure-half-width-fb cs))
      (define check-creep? (not (eq? race 'Zerg)))
      (and (or (not req-hw?)
               (placement:home-wall-point-legal? cx cy base-x base-y enemy-x enemy-y our-ground-bfs))
           (rect-build-clear-fb? cx cy half check-creep?)
           (or (not req-addon?)
               (rect-build-clear-fb? (+ cx 2.5) (- cy 0.5) 1.0 check-creep?)))) ; physics: +2.5x/-0.5y 2x2 Terran addon offset
    (define (find-unoccupied-safe-build-fallback bsym anchor-x anchor-y
                                                 #:require-home-wall? [req-hw? #f]
                                                 #:require-addon? [req-addon? #f]
                                                 #:home-clamp-only? [home-only? #f])
      (define cs (fast-canonical-structure-sym bsym))
      (define even-foot? (= (structure-half-width-fb cs) 1.0)) ; physics: 2x2 snaps to integer .0 lattice
      (define (snap-v v) (if even-foot? (exact->inexact (exact-round v)) (+ (floor v) 0.5))) ; physics: .0 vs .5 SC2 build lattice
      (define th-anchors
        (append
         (list (cons anchor-x anchor-y))
         (sort
          (for/fold ([acc '()])
                    ([th (in-list (frame-perception-ally-completed-ths step-fp))]
                     #:when (and (hash? th) (bldg-ready? th)
                                 (real? (hash-ref th 'x #f)) (real? (hash-ref th 'y #f))))
            (define tx (exact->inexact (hash-ref th 'x -9999.0))) ; physics: off-map sentinel
            (define ty (exact->inexact (hash-ref th 'y -9999.0))) ; physics: off-map sentinel
            (if (and (< (enemy-combat-val-within-18t tx ty) 100.0) ; governor-param: < 100.0 safe base floor
                     (or (not home-only?) (<= (fast-dist2d base-x base-y tx ty) 34.0))) ; physics: <= 34.0t home-clamped perimeter
                (cons (cons tx ty) acc)
                acc))
          < #:key (lambda (pt) (fast-dist2d anchor-x anchor-y (car pt) (cdr pt))))
         (list (cons base-x base-y))))
      (or (for*/or ([apt (in-list th-anchors)]
                    [rad (in-list '(5.5 7.5 9.5 11.5 13.5 15.5 17.5))] ; physics: concentric build rings outside TownHall
                    [ai (in-range 16)]) ; governor-param: 16 angular spokes (22.5 deg)
            (define ang (* ai (/ (* 2.0 pi) 16.0))) ; physics: 2*pi/16 spoke angle
            (define cx (snap-v (+ (car apt) (* rad (cos ang)))))
            (define cy (snap-v (+ (cdr apt) (* rad (sin ang)))))
            (and (or (not home-only?) (<= (fast-dist2d base-x base-y cx cy) 34.0)) ; physics: <= 34.0t Main distance clamp
                 (build-fallback-site-clear? bsym cx cy #:require-home-wall? req-hw? #:require-addon? req-addon?)
                 (cons cx cy)))
          (and (not req-addon?)
               (cons (snap-v (+ anchor-x 8.5)) (snap-v (+ anchor-y 6.5)))))) ; physics: last-resort offset when 100% grid saturated
    (define (resolve-structure-xy bsym raw-placement-dir hint-xy)
      (define canon-b0 (fast-canonical-structure-sym bsym))
      (define high-tech-main-only?
        (and (memq canon-b0 high-tech-main-only-syms)
             (not (eq? raw-placement-dir 'proxy))
             (not (and (eq? raw-placement-dir 'natural-wall)
                       (= (hash-ref tot-bldg-ht canon-b0 0) 0) ; physics: 0 existing copies allows explicit 1st natural-wall piece
                       (not (and (eq? canon-b0 'evolution-chamber)
                                 (memq enemy-race '(Zerg zerg))))))))
      (define one-base-rush-main-hold?
        (and (eq? race 'Protoss)
             (eq? raw-placement-dir 'auto)
             (<= (length (frame-perception-ally-ths step-fp)) 1) ; physics: <= 1 owned/in-progress Nexus
             m-out
             (memq (m2:macro-step-output-posture m-out) '(defend-rush defend-worker-rush))
             (memq canon-b0 '(pylon shield-battery photon-cannon gateway))))
      (define emergency-unblock-pylon?
        (and (memq canon-b0 '(pylon supply-depot))
             (not (eq? raw-placement-dir 'proxy))
             (>= step-sup-used-bldg step-sup-cap-bldg))) ; governor-param: hard supply-blocked unblock Pylon/Depot stays at safe Main/Natural
      (define emergency-unblock-main-rear?
        (and (eq? canon-b0 'supply-depot)
             emergency-unblock-pylon?
             (memq raw-placement-dir '(auto main))
             (or (pair? recent-bldg-death-sites)
                 (not (zero-enemy-combat-within-18t? base-x base-y))
                 (not (zero-enemy-combat-within-18t? nat-x nat-y)))))
      (define placement-dir
        (cond
          [high-tech-main-only?
           (if (eq? raw-placement-dir 'in-main-safe) 'in-main-safe 'main)]
          [emergency-unblock-main-rear? 'in-main-safe]
          [one-base-rush-main-hold? 'main]
          [else raw-placement-dir]))
      (define outer-def-cand-pt
        (and (not high-tech-main-only?)
             (not emergency-unblock-pylon?)
             (not (memq placement-dir '(proxy main in-main-safe natural-wall)))
             (find-unprotected-outer-th-pt bsym)))
      (define anchor-pt
        (cond
          [high-tech-main-only? (cons base-x base-y)]
          [(and (pair? hint-xy) (real? (car hint-xy)) (real? (cdr hint-xy)))
           (define hx0 (exact->inexact (car hint-xy)))
           (define hy0 (exact->inexact (cdr hint-xy)))
           (cond
             [(and emergency-unblock-pylon?
                   (or (> (fast-dist2d hx0 hy0 base-x base-y) 44.0) ; physics: >44.0t outer 3rd+ Nexus excluded during unblock
                       (not (outer-th-safe? (cons hx0 hy0)))))
              (resolve-auto-spillover-anchor bsym)]
             [(and outer-def-cand-pt
                   (<= (fast-dist2d hx0 hy0 base-x base-y) 44.0) ; physics: <=44.0t inner base already covered
                   (ally-or-walking-struct-near? hx0 hy0 (list canon-b0) 15.0)) ; physics: >=1 existing static/pylon at hinted base
              outer-def-cand-pt]
             [else (cons hx0 hy0)])]
          [(eq? placement-dir 'proxy) proxy-pt]
          [outer-def-cand-pt outer-def-cand-pt]
          [(memq placement-dir '(natural natural-wall))
           (if (and emergency-unblock-pylon? (not (outer-th-safe? (cons nat-x nat-y))))
               (cons base-x base-y)
               (cons nat-x nat-y))]
          [(eq? placement-dir 'third)
           (if emergency-unblock-pylon?
               (resolve-auto-spillover-anchor bsym)
               (cons third-x third-y))]
          [(eq? placement-dir 'auto) (resolve-auto-spillover-anchor bsym)]
          [else (cons base-x base-y)]))
      (define ax (car anchor-pt))
      (define ay (cdr anchor-pt))
      (define (min-enemy-combat-dist qx qy)
        (for/fold ([md 99.0]) ; physics: 99.0t clear sentinel
                  ([eu (in-list enemy-units)]
                   #:when (and (hash? eu) (combat-unit-record? eu #t)
                               (real? (hash-ref eu 'x #f)) (real? (hash-ref eu 'y #f))))
          (min md (fast-dist2d qx qy
                               (exact->inexact (hash-ref eu 'x 9999.0)) ; physics: 9999 sentinel
                               (exact->inexact (hash-ref eu 'y 9999.0)))))) ; physics: 9999 sentinel
      (define (safer-main-rear-site qx qy req-hw?)
        (if (not (eq? race 'Terran))
            (cons qx qy)
            (let ()
              (define static-def-sym?
                (memq canon-b0 '(shield-battery photon-cannon bunker spine-crawler spore-crawler missile-turret)))
              (define cur-ed (min-enemy-combat-dist qx qy))
              (define in-weapon-or-corpse?
                (and (not static-def-sym?)
                     (or (<= cur-ed 13.5) ; physics: <=13.5t active enemy weapon/siege range envelope
                         (corpse-site-within-12t? qx qy))))
              (if (not in-weapon-or-corpse?)
                  (cons qx qy)
                  (let* ([even-foot? (= (structure-half-width-fb canon-b0) 1.0)] ; physics: 2x2 snaps to .0 lattice
                         [snap-v (lambda (v) (if even-foot? (exact->inexact (exact-round v)) (+ (floor v) 0.5)))] ; physics: .0 vs .5 lattice
                         [away-ang (atan (- base-y nat-y) (- base-x nat-x))]
                         [best-pt (cons qx qy)]
                         [best-ed (if (corpse-site-within-12t? qx qy) (- cur-ed 6.0) cur-ed)]) ; governor-param: 6.0t corpse penalty
                    (for* ([rad (in-list '(7.5 9.5 11.5 13.5 6.0 15.5))] ; physics: 6.0..15.5t Main rear rings
                           [k (in-list '(0 1 -1 2 -2 3 -3 4 -4 5 -5 6 -6 7 -7 8))]) ; governor-param: rear-first angular fan
                      (define ang (+ away-ang (* k (/ pi 8.0)))) ; physics: pi/8 rad spoke step
                      (define cx (snap-v (+ base-x (* rad (cos ang)))))
                      (define cy (snap-v (+ base-y (* rad (sin ang)))))
                      (when (and (<= (fast-dist2d base-x base-y cx cy) 20.0) ; physics: <=20.0t Main plateau clamp
                                 (build-fallback-site-clear? bsym cx cy #:require-home-wall? req-hw?))
                        (define ced0 (min-enemy-combat-dist cx cy))
                        (define ced (if (corpse-site-within-12t? cx cy) (- ced0 6.0) ced0)) ; governor-param: 6.0t corpse penalty
                        (when (> ced (+ best-ed 0.75)) ; physics: >0.75t strictly safer Main tile
                          (set! best-ed ced)
                          (set! best-pt (cons cx cy)))))
                    best-pt)))))
      (cond
        [map-grids
         (define (make-rsites)
           (append
            (if (and (eq? placement-dir 'in-main-safe) (not (eq? race 'Terran)))
                '()
                (for/list ([ds (in-list recent-bldg-death-sites)] #:when (and (vector? ds) (> (vector-ref ds 2) frame)))
                  (hasheq 'x (vector-ref ds 0) 'y (vector-ref ds 1)
                          'bldg-sym 'planetary-fortress 'builder-id 0 'expires-frame (vector-ref ds 2)))) ; physics: preserve corpse keep-out on Terran in-main-safe
            (for/list ([pt (in-list step-reserved-pts)])
              (hasheq 'x (car pt) 'y (cdr pt) 'bldg-sym bsym 'builder-id 0 'expires-frame (+ frame 96))) ; governor-param: 96f site reservation
            (for/list ([(rxy exp-f) (in-hash rej-sites-ht)] #:when (> exp-f frame))
              (hasheq 'x (exact->inexact (car rxy))
                      'y (exact->inexact (cdr rxy))
                      'bldg-sym bsym
                      'builder-id 0 ; physics: 0 blacklisted site sentinel
                      'expires-frame exp-f))
            (for/list ([(_ck crec) (in-hash ctable)]
                       #:when (and (vector? crec)
                                   (memq (vector-ref crec 0) '(walking-to-reveal issued-build)))) ; governor-param: lifecycle state slot
              (hasheq 'x (vector-ref crec 5) ; governor-param: target X slot
                      'y (vector-ref crec 6) ; governor-param: target Y slot
                      'bldg-sym (vector-ref crec 1) ; governor-param: structure symbol slot
                      'builder-id (vector-ref crec 3) ; governor-param: builder worker tag slot
                      'expires-frame (+ frame 224))) ; governor-param: 224f active walking-builder site reservation
            (for/list ([rs (in-list (in-progress-order-ledger-reserved-sites oledger))])
              (hasheq 'x (reserved-build-site-x rs)
                      'y (reserved-build-site-y rs)
                      'bldg-sym (reserved-build-site-bldg-sym rs)
                      'builder-id (reserved-build-site-builder-id rs)
                      'expires-frame (reserved-build-site-expires-frame rs)))))
         ;; Preserve true `(base-x, base-y) -> (nat-x, nat-y)` ramp/choke geometry for
         ;; `'main`, `'in-main-safe`, `'natural`, `'natural-wall`, and Main `'auto` placements,
         ;; even when `bo-executor` supplies `hint-xy = (cons nat-x nat-y)` or `(cons base-x base-y)`.
         ;; Never pass `(enemy-x, enemy-y)` as `sim-nx/sim-ny` or emit a home/natural wall outside
         ;; `placement:home-wall-point-legal?`!
         (define hint-is-home-base-or-nat?
           (or (<= (fast-dist2d ax ay base-x base-y) 14.0) ; physics: <=14.0t Main base anchor match
               (<= (fast-dist2d ax ay nat-x nat-y) 14.0))) ; physics: <=14.0t Natural base/wall anchor match
         (define keep-main-nat-frame?
           (and (not (eq? placement-dir 'proxy))
                hint-is-home-base-or-nat?
                (or (memq placement-dir '(main in-main-safe natural natural-wall))
                    (and (eq? placement-dir 'auto)
                         (or (<= (fast-dist2d ax ay base-x base-y) 8.0) ; physics: <=8.0t Main anchor match
                             (<= (fast-dist2d ax ay nat-x nat-y) 14.0)))))) ; physics: <=14.0t Natural defensive/spillover anchor match
         (define sim-bx (if keep-main-nat-frame? base-x ax))
         (define sim-by (if keep-main-nat-frame? base-y ay))
         (define-values (sim-nx sim-ny)
           (if keep-main-nat-frame?
               (values nat-x nat-y)
               (let* ([fdx (- enemy-x ax)]
                      [fdy (- enemy-y ay)]
                      [fd (max 1.0 (sqrt (+ (* fdx fdx) (* fdy fdy))))]) ; physics: >=1.0t direction norm floor
                 (values (+ ax (* 8.5 (/ fdx fd))) ; physics: 8.5t (7.5..9.5t) outer forward choke reference inside power/creep
                         (+ ay (* 8.5 (/ fdy fd))))))) ; physics: 8.5t (7.5..9.5t) outer forward choke reference inside power/creep
         (define outer-def-or-pylon-sym?
           (memq (fast-canonical-structure-sym bsym)
                 '(supply-depot pylon photon-cannon shield-battery spine-crawler spore-crawler missile-turret bunker)))
         (define (near-ally-th-16? px py)
           (and (real? px) (real? py)
                (for/or ([b (in-list non-tumor-ally-bldgs)]
                         #:when (and (hash? b)
                                     (memq (fast-canonical-structure-sym (unit-type-sym b))
                                           '(hatchery lair hive nexus command-center
                                             orbital-command planetary-fortress))
                                     (real? (hash-ref b 'x #f))
                                     (real? (hash-ref b 'y #f))))
                  (<= (fast-dist2d (exact->inexact px) (exact->inexact py)
                                   (exact->inexact (hash-ref b 'x -9999.0)) ; physics: off-map sentinel
                                   (exact->inexact (hash-ref b 'y -9999.0))) ; physics: off-map sentinel
                      16.0)))) ; physics: <=16.0t owned/in-progress TownHall static-defense perimeter
         (define hint-at-ally-th?
           (and outer-def-or-pylon-sym?
                (> (fast-dist2d ax ay base-x base-y) 16.0) ; physics: >16.0t beyond Main base
                (near-ally-th-16? ax ay)))
         (define enforce-home-wall-guard?
           (and (not (eq? placement-dir 'proxy))
                (not (eq? placement-dir 'third))
                (not hint-at-ally-th?)
                (or (memq placement-dir '(main in-main-safe natural natural-wall))
                    (and (eq? placement-dir 'auto)
                         (or (<= (fast-dist2d ax ay base-x base-y) 14.0) ; physics: <=14.0t Main SimCity zone
                             (<= (fast-dist2d ax ay nat-x nat-y) 14.0)))))) ; physics: <=14.0t Natural SimCity zone
         (define allow-choke-wall?
           (<= (fast-dist2d sim-bx sim-by base-x base-y) 10.0)) ; physics: <=10.0t Main/Natural frame only; never choke-wall 3rd..8th spillover
         (define local-reserved-pts
           (filter (lambda (pt)
                     (or (<= (fast-dist2d sim-bx sim-by (car pt) (cdr pt)) 28.0) ; physics: <=28.0t local Main/base SimCity radius
                         (<= (fast-dist2d sim-nx sim-ny (car pt) (cdr pt)) 24.0))) ; physics: <=24.0t local Natural/choke SimCity radius
                   step-reserved-pts))
         (define memo-key
           (list canon-b0 placement-dir allow-choke-wall?
                 (exact-round (* 2.0 sim-bx)) ; physics: 0.5t lattice key
                 (exact-round (* 2.0 sim-by)) ; physics: 0.5t lattice key
                 (exact-round (* 2.0 sim-nx)) ; physics: 0.5t lattice key
                 (exact-round (* 2.0 sim-ny)) ; physics: 0.5t lattice key
                 local-reserved-pts))
         (define cached-sxy (hash-ref simcity-memo-ht memo-key #f))
         (define-values (sx sy)
           (if cached-sxy
               (values (car cached-sxy) (cdr cached-sxy))
               (let-values ([(rx ry)
                             (placement:solve-pro-simcity-layout-placement
                              bsym race sim-bx sim-by sim-nx sim-ny
                              #:enemy-x enemy-x
                              #:enemy-y enemy-y
                              #:ally-bldgs (if (> (length bldg-tumor-recs) 8) ; governor-param: <=8 tumor hubs cap on 200-tumor maps
                                               (append non-tumor-ally-bldgs (take bldg-tumor-recs 8)) ; governor-param: <=8 tumor hubs
                                               ally-bldgs)
                              #:mineral-patches step-mps
                              #:geysers step-geysers
                              #:reserved-sites (make-rsites)
                              #:reserved-aabbs '()
                              #:expansion-pads expansion-pads
                              #:map-grids map-grids
                              #:frame frame
                              #:enemy-race enemy-race
                              #:placement-dir placement-dir
                              #:allow-choke-wall? allow-choke-wall?)])
                 (hash-set! simcity-memo-ht memo-key (cons rx ry))
                 (values rx ry))))
         (define-values (raw-fx raw-fy)
           (if (and (real? sx) (not (nan? sx)) (real? sy) (not (nan? sy)))
               (values (exact->inexact sx) (exact->inexact sy))
               (let ([fb-pt (find-unoccupied-safe-build-fallback
                             bsym ax ay #:require-home-wall? enforce-home-wall-guard?)])
                 (values (car fb-pt) (cdr fb-pt)))))
         (define-values (fx fy)
           (if (or (not enforce-home-wall-guard?)
                   (and outer-def-or-pylon-sym? (near-ally-th-16? raw-fx raw-fy))
                   (placement:home-wall-point-legal? raw-fx raw-fy base-x base-y enemy-x enemy-y our-ground-bfs))
               (values raw-fx raw-fy)
               (let* ([ref-x (if (memq placement-dir '(natural natural-wall)) nat-x base-x)]
                      [ref-y (if (memq placement-dir '(natural natural-wall)) nat-y base-y)]
                      [vdx (- nat-x base-x)]
                      [vdy (- nat-y base-y)]
                      [vd (max 1.0 (sqrt (+ (* vdx vdx) (* vdy vdy))))] ; physics: >=1.0t direction norm floor
                      [fbx (+ ref-x (* 5.5 (/ vdx vd)))] ; physics: 5.5t safe home-side offset
                      [fby (+ ref-y (* 5.5 (/ vdy vd)))]) ; physics: 5.5t safe home-side offset
                 (if (build-fallback-site-clear? bsym fbx fby #:require-home-wall? #t)
                     (values fbx fby)
                     (let ([fb2 (find-unoccupied-safe-build-fallback bsym ref-x ref-y #:require-home-wall? #t)])
                       (values (car fb2) (cdr fb2)))))))
         (if (and (not (eq? placement-dir 'in-main-safe))
                  (non-def-build-site-unsafe? bsym placement-dir fx fy))
             (resolve-structure-xy bsym 'in-main-safe #f)
             (let* ([solved-pt (if (eq? placement-dir 'in-main-safe)
                                   (safer-main-rear-site fx fy enforce-home-wall-guard?)
                                   (cons fx fy))]
                    [fx (car solved-pt)]
                    [fy (cdr solved-pt)])
               (set! step-reserved-pts (cons solved-pt step-reserved-pts))
               (when (and (rt-cheese-mode? rt)
                          (or (eq? placement-dir 'proxy)
                              (ally-forward-or-proxy-structure?
                               (hasheq 'type bsym 'x fx 'y fy)
                               (cons base-x base-y) (cons nat-x nat-y) proxy-pt)))
                 (let ([cst-pxy (rt-cheese-state rt)])
                   (unless (hash-ref cst-pxy 'proxy-xy-resolved #f)
                     (hash-set! cst-pxy 'proxy-xy solved-pt)
                     (hash-set! cst-pxy 'proxy-xy-resolved #t)
                     (set! proxy-pt solved-pt))))
               solved-pt))]
        [else
         (define outer-def-offline?
           (and (memq (fast-canonical-structure-sym bsym)
                      '(supply-depot pylon photon-cannon shield-battery spine-crawler spore-crawler missile-turret bunker))
                (for/or ([b (in-list non-tumor-ally-bldgs)]
                         #:when (and (hash? b)
                                     (memq (fast-canonical-structure-sym (unit-type-sym b))
                                           '(hatchery lair hive nexus command-center
                                             orbital-command planetary-fortress))
                                     (real? (hash-ref b 'x #f))
                                     (real? (hash-ref b 'y #f))))
                  (<= (fast-dist2d ax ay
                                   (exact->inexact (hash-ref b 'x -9999.0)) ; physics: off-map sentinel
                                   (exact->inexact (hash-ref b 'y -9999.0))) ; physics: off-map sentinel
                      16.0)))) ; physics: <=16.0t owned/in-progress TownHall static-defense perimeter
         (define enforce-home-offline-guard?
           (and (not (eq? placement-dir 'proxy))
                (not (eq? placement-dir 'third))
                (not outer-def-offline?)
                (or (memq placement-dir '(main in-main-safe natural natural-wall))
                    (and (eq? placement-dir 'auto)
                         (or (<= (fast-dist2d ax ay base-x base-y) 14.0) ; physics: <=14.0t Main SimCity zone
                             (<= (fast-dist2d ax ay nat-x nat-y) 14.0)))))) ; physics: <=14.0t Natural SimCity zone
         (define safe-ax
           (if (and enforce-home-offline-guard?
                    (not (placement:home-wall-point-legal? ax ay base-x base-y enemy-x enemy-y our-ground-bfs)))
               (if (memq placement-dir '(natural natural-wall)) nat-x base-x)
               ax))
         (define safe-ay
           (if (and enforce-home-offline-guard?
                    (not (placement:home-wall-point-legal? ax ay base-x base-y enemy-x enemy-y our-ground-bfs)))
               (if (memq placement-dir '(natural natural-wall)) nat-y base-y)
               ay))
         (define idx (length step-reserved-pts))
         (define back-ang (+ pi (atan (- nat-y base-y) (- nat-x base-x)))) ; physics: back-of-main safe mineral-pocket vector
         (define ang
           (if (eq? placement-dir 'in-main-safe)
               (+ back-ang (* 0.35 (- (exact->inexact (modulo idx 5)) 2.0))) ; physics: rear-pocket fan
               (* 0.85 (exact->inexact idx)))) ; physics: golden-angle offline placement ring
         (define rad (+ 6.5 (* 1.5 (exact->inexact (quotient idx 6))))) ; physics: >=6.5t clear of TownHall
         (define raw-fx (+ safe-ax (* rad (cos ang))))
         (define raw-fy (+ safe-ay (* rad (sin ang))))
         (define-values (fx fy)
           (if (build-fallback-site-clear? bsym raw-fx raw-fy #:require-home-wall? enforce-home-offline-guard?)
               (values raw-fx raw-fy)
               (let ([fb-off (find-unoccupied-safe-build-fallback
                              bsym safe-ax safe-ay #:require-home-wall? enforce-home-offline-guard?)])
                 (values (car fb-off) (cdr fb-off)))))
         (if (and (not (eq? placement-dir 'in-main-safe))
                  (non-def-build-site-unsafe? bsym placement-dir fx fy))
             (resolve-structure-xy bsym 'in-main-safe #f)
             (let* ([solved-pt (if (eq? placement-dir 'in-main-safe)
                                   (safer-main-rear-site fx fy enforce-home-offline-guard?)
                                   (cons fx fy))]
                    [fx (car solved-pt)]
                    [fy (cdr solved-pt)])
               (set! step-reserved-pts (cons solved-pt step-reserved-pts))
               (when (and (rt-cheese-mode? rt)
                          (or (eq? placement-dir 'proxy)
                              (ally-forward-or-proxy-structure?
                               (hasheq 'type bsym 'x fx 'y fy)
                               (cons base-x base-y) (cons nat-x nat-y) proxy-pt)))
                 (let ([cst-pxy (rt-cheese-state rt)])
                   (unless (hash-ref cst-pxy 'proxy-xy-resolved #f)
                     (hash-set! cst-pxy 'proxy-xy solved-pt)
                     (hash-set! cst-pxy 'proxy-xy-resolved #t)
                     (set! proxy-pt solved-pt))))
               solved-pt))]))

    ;; Helper: pick open Vespene Geyser tag + `(gx, gy)` near owned TownHalls
    (define claimed-geyser-tags (mutable-seteqv))
    (define (pick-open-geyser)
      (define th-pts
        (let ([ths (frame-perception-ally-ths step-fp)])
          (if (pair? ths)
              (map (lambda (b) (cons (exact->inexact (hash-ref b 'x base-x))
                                     (exact->inexact (hash-ref b 'y base-y))))
                   ths)
              (list (cons base-x base-y)))))
      (define open-gs
        (filter (lambda (g)
                  (define gid (hash-ref g 'id 0))
                  (define gx (exact->inexact (hash-ref g 'x 0.0)))
                  (define gy (exact->inexact (hash-ref g 'y 0.0)))
                  (and (> gid 0)
                       (not (set-member? claimed-geyser-tags gid))
                       (> (safe-nonneg-int (or (hash-ref g 'vespene-contents #f)
                                               (hash-ref g 'vespene 1500)) ; physics: 1500G default live geyser contents
                                           1500) ; physics: 1500G default live geyser contents
                          0) ; physics: >0 non-depleted geyser
                       (ormap (lambda (tp) (<= (fast-dist2d gx gy (car tp) (cdr tp)) 12.5)) th-pts) ; physics: geyser within base ring
                       (not (ormap (lambda (b)
                                     (and (memq (fast-canonical-structure-sym (unit-type-sym b))
                                                '(refinery assimilator extractor))
                                          (<= (fast-dist2d gx gy
                                                           (exact->inexact (hash-ref b 'x -999.0))
                                                           (exact->inexact (hash-ref b 'y -999.0)))
                                              2.5))) ; physics: 3x3 gas structure footprint overlap
                                   (append ally-bldgs enemy-bldgs)))))
                step-geysers))
      (and (pair? open-gs)
           (let* ([fix-g? (fp2:attention-feedback-fixation-ready? fb-pre)]
                  [on-gs
                   (if fix-g?
                       (filter (lambda (g)
                                 (fp2:in-fairplay-viewport?
                                  eff-cam-x eff-cam-y
                                  (exact->inexact (hash-ref g 'x base-x))
                                  (exact->inexact (hash-ref g 'y base-y))
                                  22.0 15.0)) ; physics: 22x15 safe on-screen viewport margin
                               open-gs)
                       '())]
                  [pool-gs (if (pair? on-gs) on-gs open-gs)]
                  [best (argmin (lambda (g)
                                  (fast-dist2d base-x base-y
                                               (exact->inexact (hash-ref g 'x base-x))
                                               (exact->inexact (hash-ref g 'y base-y))))
                                pool-gs)])
             (set-add! claimed-geyser-tags (hash-ref best 'id 0)) ; physics: 0 null tag
             best)))

    ;; Helper: pick up to `n` ready idle admissible structures (`CG 0..9` or on-screen)
    ;; matching predicate, excluding unbound off-screen tags and supporting `rank-fn`.
    (define (pick-producer-bldgs n pred? [rank-fn #f])
      (define raw-matches
        (filter (lambda (b)
                  (define bid (hash-ref b 'id 0)) ; physics: 0 null tag
                  (and (> bid 0) ; physics: positive building tag
                       (not (set-member? claimed-producers bid))
                       (bldg-ready? b)
                       (bldg-admissible-now? b)
                       (pred? b)))
                non-tumor-ally-bldgs))
      (define matches
        (sort raw-matches <
              #:key (lambda (b)
                      (define bid (hash-ref b 'id 0)) ; physics: 0 null tag
                      (+ (if rank-fn (* 10.0 (exact->inexact (rank-fn b))) 0.0) ; governor-param: primary addon/slot preference
                         (if (set-member? bound-cg48-tags bid) 0.0 1.0))))) ; governor-param: CG 4..8 bound structure ahead of on-screen
      (define chosen (take matches (min n (length matches))))
      (for ([b (in-list chosen)])
        (set-add! claimed-producers (hash-ref b 'id 0))) ; physics: 0 null tag
      chosen)

    (define vis-ref-fn
      (and (hash? map-grids)
           (let ([vf (hash-ref map-grids 'visibility-ref #f)])
             (and (procedure? vf) (procedure-arity-includes? vf 2) vf)))) ; physics: 2-arg (x, y) visibility grid accessor
    (define pathing-ref-fn
      (and (hash? map-grids)
           (let ([pf (or (hash-ref map-grids 'pathing-ref #f)
                         (hash-ref map-grids 'pathing-pred #f))])
             (and (procedure? pf) (procedure-arity-includes? pf 2) pf)))) ; physics: 2-arg (x, y) pathing grid accessor
    (define placement-ref-fn
      (and (hash? map-grids)
           (let ([plf (or (hash-ref map-grids 'placement-ref #f)
                          (hash-ref map-grids 'placement-pred #f))])
             (and (procedure? plf) (procedure-arity-includes? plf 2) plf)))) ; physics: 2-arg (x, y) placement grid accessor
    (define creep-ref-fn
      (and (hash? map-grids)
           (let ([cf (or (hash-ref map-grids 'creep-ref #f)
                         (hash-ref map-grids 'creep-pred #f))])
             (and (procedure? cf) (procedure-arity-includes? cf 2) cf)))) ; physics: 2-arg (x, y) creep grid accessor
    (define (grid-pos? gfn gx gy [default-ok? #t])
      (if gfn
          (let ([v (gfn (exact-floor gx) (exact-floor gy))])
            (cond [(real? v) (> v 0)] [(boolean? v) v] [else default-ok?])) ; physics: >0 positive grid cell
          default-ok?))
    (define (visibility-at-xy tx ty)
      (if vis-ref-fn
          (let ([v (vis-ref-fn (exact-floor tx) (exact-floor ty))])
            (if (real? v) (exact-floor v) 2)) ; physics: 2 = Visible default
          2)) ; physics: 2 = Visible when no visibility grid is provided
    (define step-obs-grid-box (box #f))
    (define (ensure-step-obs-grid!)
      (or (unbox step-obs-grid-box)
          (let ([grid (make-hasheqv)])
            (define (ins! ox oy hw hh circ-flag)
              (define flv (flvector ox oy hw hh circ-flag))
              (define ix0 (exact-floor (fl* 0.125 (fl- ox hw)))) ; physics: 1/8.0t spatial bucket index
              (define ix1 (exact-floor (fl* 0.125 (fl+ ox hw)))) ; physics: 1/8.0t spatial bucket index
              (define iy0 (exact-floor (fl* 0.125 (fl- oy hh)))) ; physics: 1/8.0t spatial bucket index
              (define iy1 (exact-floor (fl* 0.125 (fl+ oy hh)))) ; physics: 1/8.0t spatial bucket index
              (for* ([ix (in-range ix0 (add1 ix1))] [iy (in-range iy0 (add1 iy1))])
                (define k (+ (* iy 1024) ix)) ; physics: 1024 stride 2D cell key
                (hash-set! grid k (cons flv (hash-ref grid k '())))))
            (define (scan-bldgs! blist)
              (for ([b (in-list blist)]
                    #:when (and (hash? b) (not (eq? (hash-ref b 'flying? #f) #t)) (not (eq? (hash-ref b 'is-flying #f) #t))
                                (real? (hash-ref b 'x #f)) (real? (hash-ref b 'y #f))))
                (define-values (bhw bhh) (sc2-structure-half-dims (fast-canonical-structure-sym (unit-type-sym b))))
                (ins! (exact->inexact (hash-ref b 'x -999.0)) (exact->inexact (hash-ref b 'y -999.0)) bhw bhh 0.0)))
            (define (scan-res! rlist)
              (for ([r (in-list rlist)] #:when (and (hash? r) (real? (hash-ref r 'x #f)) (real? (hash-ref r 'y #f))))
                (ins! (exact->inexact (hash-ref r 'x -999.0)) (exact->inexact (hash-ref r 'y -999.0)) 1.6 1.6 1.0))) ; physics: 1.6t resource half-footprint
            (scan-bldgs! non-tumor-ally-bldgs)
            (scan-bldgs! enemy-bldgs)
            (scan-res! step-mps)
            (scan-res! step-geysers)
            (set-box! step-obs-grid-box grid)
            grid)))
    (define (point-clear-of-obstacles? cx cy pad-margin)
      (and (placement:placement-in-playable-bounds? cx cy)
           (let* ([grid (ensure-step-obs-grid!)]
                  [fcx (exact->inexact cx)]
                  [fcy (exact->inexact cy)]
                  [fpad (exact->inexact pad-margin)]
                  [ix0 (exact-floor (fl* 0.125 (fl- fcx fpad)))]
                  [ix1 (exact-floor (fl* 0.125 (fl+ fcx fpad)))]
                  [iy0 (exact-floor (fl* 0.125 (fl- fcy fpad)))]
                  [iy1 (exact-floor (fl* 0.125 (fl+ fcy fpad)))])
             (not (for*/or ([ix (in-range ix0 (add1 ix1))]
                            [iy (in-range iy0 (add1 iy1))]
                            [flv (in-list (hash-ref grid (+ (* iy 1024) ix) '()))]) ; physics: 1024 stride 2D cell key
                    (define dx (flabs (fl- fcx (flvector-ref flv 0))))
                    (define dy (flabs (fl- fcy (flvector-ref flv 1))))
                    (if (fl> (flvector-ref flv 4) 0.5) ; physics: circular resource vs AABB building flag
                        (let ([rr (fl+ 1.6 fpad)]) (fl<= (fl+ (fl* dx dx) (fl* dy dy)) (fl* rr rr)))
                        (and (fl< dx (fl+ (flvector-ref flv 2) fpad))
                             (fl< dy (fl+ (flvector-ref flv 3) fpad)))))))))
    (define (maybe-push-protoss-post-build-gather! wid wx wy build-aid grp-id prio tx ty)
      (when (and (eq? race 'Protoss)
                 (<= 880 build-aid 895) ; physics: Protoss BUILD_* warp-structure ability IDs 880..895
                 (> frame 336) ; physics: >336f (>15.0s) preserves FP-3 opening close-patch lock
                 (pair? step-mps)
                 (fp2:attention-feedback-fixation-ready? fb-pre)
                 (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y wx wy)
                 (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y tx ty 22.0 15.0))
        (define co-mps
          (filter (lambda (mp)
                    (define mid (hash-ref mp 'id 0)) ; physics: 0 null tag
                    (and (> mid 0) ; physics: positive mineral tag
                         (let ([mx (exact->inexact (hash-ref mp 'x 9999.0))]
                               [my (exact->inexact (hash-ref mp 'y 9999.0))]
                               [mc (safe-nonneg-int (or (hash-ref mp 'mineral-contents #f)
                                                        (hash-ref mp 'minerals 1500)) ; physics: 1500M default patch reserve
                                                    1500)]) ; physics: default 1500M patch
                           (and (runtime-mineral-legal-for-gather? mx my mc)
                                (<= (fast-dist2d tx ty mx my) 14.5) ; physics: <=14.5t co-screen with build site
                                (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y mx my 22.0 15.0)))))
                  step-mps))
        (when (pair? co-mps)
          (define best-mp
            (argmin (lambda (mp)
                      (fast-dist2d tx ty
                                   (exact->inexact (hash-ref mp 'x tx))
                                   (exact->inexact (hash-ref mp 'y ty))))
                    co-mps))
          (set! macro-intents
                (cons (fp2:make-intent-cmd
                       #:source 'macro-build
                       #:priority (min 3 (max 2 (add1 prio))) ; governor-param: P2/P3 runs strictly after P1 BUILD_*
                       #:squad-or-group-id grp-id
                       #:unit-tags (list wid)
                       #:ability-id 3666 ; physics: AbilityId.HARVEST_GATHER = 3666
                       #:target-kind 'unit
                       #:target-x (exact->inexact (hash-ref best-mp 'x tx))
                       #:target-y (exact->inexact (hash-ref best-mp 'y ty))
                       #:target-unit-tag (hash-ref best-mp 'id 0) ; physics: mineral patch tag
                       #:queue? #t)
                      macro-intents)))))
    (define escrow-protected-build-syms
      '(supply-depot pylon
        engineering-bay armory fusion-core ghost-academy
        forge cybernetics-core twilight-council templar-archive dark-shrine robotics-bay fleet-beacon
        evolution-chamber hydralisk-den lurker-den infestation-pit spire greater-spire ultralisk-cavern
        spawning-pool roach-warren baneling-nest nydus-network))
    (define upgrade-bay-2x-prewalk-syms
      '(engineering-bay armory forge evolution-chamber))
    (define tech-1x-prewalk-syms
      '(cybernetics-core hydralisk-den ghost-academy fusion-core infestation-pit lurker-den
        spire greater-spire ultralisk-cavern twilight-council templar-archive dark-shrine
        robotics-bay fleet-beacon))
    (define (placed-bldg-copy-count sym)
      (for/sum ([b (in-list ally-bldgs)] #:when (hash? b))
        (define rs (unit-type-sym b))
        (if (eq? (if (eq? rs 'supply-depot-lowered) 'supply-depot (fast-canonical-structure-sym rs)) sym)
            1 0))) ; physics: 1 per placed foundation/completed copy
    (define (active-committed-bldg-copy-count sym [excl-ck #f] [excl-wid 0]) ; physics: 0 null tag
      (define placed (placed-bldg-copy-count sym))
      (define ct-wids (mutable-seteqv))
      (for ([(ck crec) (in-hash ctable)]
            #:when (and (vector? crec)
                        (not (equal? ck excl-ck))
                        (not (= (vector-ref crec 3) excl-wid))
                        (memq (vector-ref crec 0) '(walking-to-reveal issued-build))
                        (eq? (vector-ref crec 1) sym)))
        (define ctx (vector-ref crec 5))
        (define cty (vector-ref crec 6))
        (define in-transit-dup?
          (for/or ([b (in-list ally-bldgs)] #:when (hash? b))
            (and (eq? (hash-ref b 'in-transit? #f) #t)
                 (eq? (fast-canonical-structure-sym (unit-type-sym b)) sym)
                 (<= (fast-dist2d ctx cty
                                  (exact->inexact (hash-ref b 'x -999.0)) ; physics: -999 sentinel
                                  (exact->inexact (hash-ref b 'y -999.0))) 5.0)))) ; physics: <=5.0t match
        (unless in-transit-dup?
          (set-add! ct-wids (vector-ref crec 3))))
      (define pend-cnt
        (for/sum ([pr (in-list pending-construction-commits)])
          (if (and (vector? pr)
                   (eq? (vector-ref pr 1) sym)
                   (not (= (vector-ref pr 3) excl-wid))
                   (not (set-member? ct-wids (vector-ref pr 3))))
              1 0))) ; physics: +1 same-step pending commit
      (+ placed (set-count ct-wids) pend-cnt))
    (define (playbook-proxy-target-count sym)
      (define pbs-meta
        (cond
          [cmeta0-step (bo-schema:bo-cheese-meta-proxy-buildings cmeta0-step)]
          [cspec-step (cheese-build-spec-proxy-buildings cspec-step)]
          [else '()]))
      (define meta-cnt
        (count (lambda (s) (eq? (fast-canonical-structure-sym s) sym))
               (if (list? pbs-meta) pbs-meta '())))
      (define act-pb-now
        (or cpb0-step
            (and m-out
                 (bo-schema:bo-front-result? (m2:macro-step-output-bo-front m-out))
                 (bo-schema:bo-front-result-active-playbook (m2:macro-step-output-bo-front m-out)))))
      (define step-cnt
        (if (bo-schema:bo-playbook? act-pb-now)
            (for/fold ([mc 0]) ; physics: 0 initial target count
                      ([st (in-list (bo-schema:bo-playbook-steps act-pb-now))]
                       #:when (and (eq? (bo-schema:bo-step-kind st) 'build)
                                   (eq? (bo-schema:bo-step-directives-placement (bo-schema:bo-step-directives st)) 'proxy)
                                   (eq? (fast-canonical-structure-sym (bo-schema:bo-step-target-sym st)) sym)))
              (max mc (bo-schema:bo-step-target-count st)))
            0)) ; physics: 0 fallback
      (max meta-cnt step-cnt))
    (define (upgrade-or-tech-prewalk-eligible? sym)
      (or (and (memq sym upgrade-bay-2x-prewalk-syms)
               (< (active-committed-bldg-copy-count sym) 2)) ; pro-data: 1st & 2nd upgrade bays / Armory pre-walk & glance
          (and (memq sym tech-1x-prewalk-syms)
               (< (active-committed-bldg-copy-count sym) 1)))) ; physics: 1st tech enabler foundation pre-walk & glance
    (define (dispatch-build-or-walk-to-reveal! ord kind sym bw target-id tx ty is-proxy?)
      (define wid (hash-ref bw 'id 0)) ; physics: 0 null tag
      (define canon-sym (fast-canonical-structure-sym sym))
      (define dup-tech-1x-skip?
        (and (eq? kind 'build)
             (memq canon-sym tech-1x-prewalk-syms)
             (>= (active-committed-bldg-copy-count canon-sym #f wid) 1))) ; physics: deduplicate 1x tech enabler across placed/ctable/pending
      (if dup-tech-1x-skip?
          (set-remove! claimed-builders wid)
          (let ()
            (define wx (exact->inexact (hash-ref bw 'x base-x)))
            (define wy (exact->inexact (hash-ref bw 'y base-y)))
            (define mcost (sc2-min-cost canon-sym 100)) ; physics: structure mineral cost
            (define gcost (sc2-gas-cost canon-sym 0)) ; physics: structure vespene cost
      (define tier-prio
        (case (m2:macro-order-tier ord)
          [(T0-survival) 0] ; governor-param: P0 survival priority
          [(T1-core) 1] ; governor-param: P1 core macro priority
          [else 2])) ; governor-param: P2 scaling priority
      (define grp-id (if (eq? kind 'expand) 'base-expand 'base-build))
      (define worker-dist (fast-dist2d wx wy tx ty))
      (define offscreen-expand-pad?
        (and (eq? kind 'expand)
             (= target-id 0) ; physics: point-targeted TownHall expansion
             (not (and (fp2:attention-feedback-fixation-ready? fb-pre)
                       (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y tx ty 22.0 15.0))))) ; physics: 22x15 inner viewport margin
      (define offscreen-escrow-build?
        (and (eq? kind 'build)
             (= target-id 0) ; physics: point-targeted ground structure
             (memq canon-sym escrow-protected-build-syms)
             (not (and (fp2:attention-feedback-fixation-ready? fb-pre)
                       (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y tx ty 22.0 15.0))))) ; physics: 22x15 inner viewport margin
      (define active-shade-or-nova?
        (for/or ([u (in-list ally-units)] #:when (hash? u))
          (memq (unit-type-sym u) '(adept-phase-shift disruptor-phased))))
      (define urgent-t0-supply-pending?
        (for/or ([mo (in-list (m2:macro-step-output-orders m-out))])
          (and (eq? (m2:macro-order-tier mo) 'T0-survival)
               (memq (m2:macro-order-sym mo) '(pylon supply-depot)))))
      (define late-t1-tech-glance-syms
        '(ghost-academy armory fusion-core infestation-pit lurker-den spire greater-spire
          ultralisk-cavern twilight-council templar-archive dark-shrine robotics-bay fleet-beacon))
      (define first-t1-tech-build?
        (and (>= frame 4032) ; pro-data: >=3:00 mid/late-game only (preserves opening proxy/shade & 0.99 creep glance)
             (not active-shade-or-nova?)
             (not urgent-t0-supply-pending?)
             (eq? kind 'build)
             (not is-proxy?)
             (<= tier-prio 1) ; governor-param: T0/T1 tech enabler priority
             (memq canon-sym late-t1-tech-glance-syms)
             (< (placed-bldg-copy-count canon-sym)
                (if (eq? canon-sym 'armory) 2 1)) ; pro-data: 1st/2nd Armory or 1st late T1 tech foundation
             (not (fp-enemy-near-th-14? step-fp))))
      (define distant-supply-or-bay-prewalk?
        (and (eq? kind 'build)
             (not is-proxy?)
             (or (memq canon-sym '(supply-depot pylon))
                 (upgrade-or-tech-prewalk-eligible? canon-sym))
             (> worker-dist 14.0))) ; physics: >14.0t pre-walk builder for distant SupplyDepot/Pylon/upgrade-bay/Armory
      (when offscreen-expand-pad?
        (set! pending-offscreen-expand-hold (vector canon-sym wid tx ty mcost gcost frame)))
      (when offscreen-escrow-build?
        (set! pending-offscreen-build-hold (vector canon-sym wid tx ty mcost gcost frame is-proxy?)))
      (cond
        [(and (= target-id 0) ; physics: point-targeted ground structure
              (or (and (= (visibility-at-xy tx ty) 0) ; physics: 0 = Unexplored fog cell requires walk-to-reveal first
                       (> worker-dist 7.5)) ; physics: >7.5t outside worker sight reveal range
                  (and offscreen-expand-pad?
                       (> worker-dist 14.0)) ; physics: >14.0t pre-walk builder to off-screen expansion pad
                  distant-supply-or-bay-prewalk?
                  (and first-t1-tech-build?
                       (> worker-dist 12.0)))) ; physics: >12.0t pre-walk builder so worker+pad fit in one 22x15 viewport
         (when first-t1-tech-build?
           (define hold-onscreen?
             (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y wx wy 22.0 15.0))
           (set! macro-cam-bids
                 (cons (fp2:camera-bid 'base-build
                                       (if hold-onscreen? eff-cam-x wx)
                                       (if hold-onscreen? eff-cam-y wy)
                                       1.12 #t 12) ; governor-param: continuous bid feeds camera-scheduler wait-ht & 12f dwell
                       macro-cam-bids)))
         (set! pending-construction-commits
               (cons (vector 'walking-to-reveal canon-sym kind wid 0 tx ty mcost gcost frame 16 is-proxy?) ; physics: 16 = MOVE
                     pending-construction-commits))
         (set! macro-intents
               (cons (fp2:make-intent-cmd
                      #:source 'macro-build
                      #:priority (if (or (eq? kind 'expand) first-t1-tech-build?) (min 1 tier-prio) tier-prio)
                      #:squad-or-group-id grp-id
                      #:unit-tags (list wid)
                      #:ability-id 16 ; physics: AbilityId.MOVE = 16 (walk-to-reveal / pre-walk distant builder)
                      #:target-kind 'point
                      #:target-x tx
                      #:target-y ty)
                     macro-intents))]
        [else
         (define raw-icmds
           (if (> target-id 0) ; physics: unit-targeted geyser build
               (fp2:macro-order->intent-cmds ord (list wid)
                                             #:target-xy (cons tx ty)
                                             #:target-unit-tag target-id)
               (fp2:macro-order->intent-cmds ord (list wid)
                                             #:target-xy (cons tx ty))))
         (define icmds
           (if (eq? kind 'expand)
               (map (lambda (ic)
                      (struct-copy fp2:intent-cmd ic [priority (min 1 (fp2:intent-cmd-priority ic))])) ; governor-param: P1 expansion placement
                    raw-icmds)
               raw-icmds))
         (when (pair? icmds)
           (define ic0 (car icmds))
           (define build-aid (fp2:intent-cmd-ability-id ic0))
           (when first-t1-tech-build?
             (define both-onscreen?
               (and (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y tx ty 22.0 15.0)
                    (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y wx wy 22.0 15.0)))
             (set! macro-cam-bids
                   (cons (fp2:camera-bid 'base-build
                                         (if both-onscreen? eff-cam-x (* 0.5 (+ wx tx)))
                                         (if both-onscreen? eff-cam-y (* 0.5 (+ wy ty)))
                                         1.12 #t 12) ; governor-param: continuous bid feeds camera-scheduler wait-ht & 12f dwell
                         macro-cam-bids)))
           (when (and offscreen-expand-pad?
                      (not (ormap (lambda (cb) (eq? (fp2:camera-bid-region-id cb) 'base-expand))
                                  macro-cam-bids)))
             (set! macro-cam-bids
                   (cons (fp2:camera-bid 'base-expand tx ty 0.84 #f 16) ; governor-param: 0.84 salience / 16f expansion glance
                         macro-cam-bids)))
           (define emergency-supply-unblock?
             (and (memq canon-sym '(pylon supply-depot))
                  (not is-proxy?)
                  (< step-sup-cap-bldg 200) ; physics: <200 supply cap (not maxed out)
                  (>= step-sup-used-bldg (- step-sup-cap-bldg 2)) ; governor-param: >= supply-cap - 2 unblock emergency
                  (zero-enemy-combat-within-18t? tx ty)))
           (when (and offscreen-escrow-build?
                      (not first-t1-tech-build?)
                      (not active-shade-or-nova?)
                      (or emergency-supply-unblock? (not (fp-enemy-near-th-14? step-fp)))
                      (not (ormap (lambda (cb) (eq? (fp2:camera-bid-region-id cb) 'base-build))
                                  macro-cam-bids)))
             (set! macro-cam-bids
                   (cons (fp2:camera-bid 'base-build
                                         (if (<= worker-dist 14.0) (* 0.5 (+ wx tx)) tx) ; physics: <=14t midpoint keeps worker+site co-screen
                                         (if (<= worker-dist 14.0) (* 0.5 (+ wy ty)) ty) ; physics: <=14t midpoint keeps worker+site co-screen
                                         (if emergency-supply-unblock? 1.55 0.88) ; governor-param: 1.55 urgent unblock glance vs 0.88 routine build
                                         emergency-supply-unblock?
                                         (if emergency-supply-unblock? 8 12)) ; governor-param: 8f quick unblock drop vs 12f routine glance
                         macro-cam-bids)))
           (set! pending-ledger-records
                 (cons (vector wid build-aid kind sym target-id tx ty) pending-ledger-records))
           (set! pending-construction-commits
                 (cons (vector 'issued-build canon-sym kind wid target-id tx ty mcost gcost frame build-aid is-proxy?)
                       pending-construction-commits))
           (set! macro-intents (append (reverse icmds) macro-intents))
           (maybe-push-protoss-post-build-gather!
            wid wx wy build-aid (fp2:intent-cmd-squad-or-group-id ic0) (fp2:intent-cmd-priority ic0) tx ty))]))))

    ;; 2b-1. Active `'walking-to-reveal`, `'v2-pending-expand-escrow`, & `'v2-pending-build-escrow` continuation:
    ;;       once terrain is revealed (`visibility >= 1` or `<= 7.5t`), resources are ready, AND distant builder
    ;;       arrives within `<= 14.0t` (`<= 12.0t` for tech/upgrade bays), emit camera glance & `BUILD_*`!
    (define (continue-approaching-build! c-sym c-kind c-wid c-tid c-tx c-ty c-mcost c-gcost c-start c-proxy?
                                         [c-ckey #f] [c-from-build-escrow? #f])
      (define w-rec (hash-ref workers-by-id c-wid #f))
      (define cur-post-cb (and m-out (m2:macro-step-output-posture m-out)))
      (define proxy-req-n (if c-proxy? (playbook-proxy-target-count c-sym) 0)) ; physics: 0 non-proxy default
      (define dup-tech-1x-abort?
        (and (eq? c-kind 'build)
             (memq c-sym tech-1x-prewalk-syms)
             (>= (active-committed-bldg-copy-count c-sym c-ckey c-wid) 1))) ; physics: abort duplicate 2nd tech-1x builder
      (define obsolete-proxy-walk-abort?
        (and c-proxy?
             (or (memq cur-post-cb '(defend-rush defend-worker-rush))
                 cheese-followup-or-fallback?
                 (>= (placed-bldg-copy-count c-sym) proxy-req-n)))) ; physics: proxy count already satisfied or 0 on active playbook
      (cond
        [(or dup-tech-1x-abort? obsolete-proxy-walk-abort?)
         (when c-ckey (hash-remove! ctable c-ckey))
         (when c-from-build-escrow?
           (set! pending-offscreen-build-hold #f)
           (hash-remove! (rt-l2-scratch rt) 'v2-pending-build-escrow))
         (set-remove! claimed-builders c-wid)
         (when (and c-proxy? (rt-cheese-mode? rt))
           (define cst-ab (rt-cheese-state rt))
           (define pw-prev (hash-ref cst-ab 'proxy-worker-tags '()))
           (when (list? pw-prev)
             (hash-set! cst-ab 'proxy-worker-tags (filter (lambda (t) (not (equal? t c-wid))) pw-prev))))
         (when w-rec
           (define wx0 (exact->inexact (hash-ref w-rec 'x base-x)))
           (define wy0 (exact->inexact (hash-ref w-rec 'y base-y)))
           (when (> (min-dist-to-own-th wx0 wy0) 14.0) ; physics: >14.0t outside own ready TownHall recalls worker home
             (hash-set! ret-wht c-wid -1000)))] ; governor-param: -1000 triggers immediate home return MOVE
        [w-rec
         (define wx (exact->inexact (hash-ref w-rec 'x base-x)))
         (define wy (exact->inexact (hash-ref w-rec 'y base-y)))
        (define d-rem (fast-dist2d wx wy c-tx c-ty))
        (define c-grp-id (if (eq? c-kind 'expand) 'base-expand 'base-build))
        (define c-resources-ready?
          (and (>= raw-obs-minerals c-mcost)
               (>= (safe-nonneg-int (hash-ref obs 'gas 0) 0) c-gcost))) ; physics: 0G floor
        (define c-offscreen-expand?
          (and (eq? c-kind 'expand)
               (not (and (fp2:attention-feedback-fixation-ready? fb-pre)
                         (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y c-tx c-ty 22.0 15.0))))) ; physics: 22x15 inner viewport margin
        (define c-offscreen-build?
          (and (eq? c-kind 'build)
               (memq c-sym escrow-protected-build-syms)
               (not (and (fp2:attention-feedback-fixation-ready? fb-pre)
                         (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y c-tx c-ty 22.0 15.0))))) ; physics: 22x15 inner viewport margin
        (define c-first-t1-tech?
          (and (>= frame 4032) ; pro-data: >=3:00 mid/late-game only
               (not (for/or ([u (in-list ally-units)] #:when (hash? u))
                      (memq (unit-type-sym u) '(adept-phase-shift disruptor-phased))))
               (not (for/or ([mo (in-list (m2:macro-step-output-orders m-out))])
                      (and (eq? (m2:macro-order-tier mo) 'T0-survival)
                           (memq (m2:macro-order-sym mo) '(pylon supply-depot)))))
               (eq? c-kind 'build)
               (not c-proxy?)
               (memq c-sym '(ghost-academy armory fusion-core infestation-pit lurker-den spire greater-spire
                             ultralisk-cavern twilight-council templar-archive dark-shrine robotics-bay fleet-beacon))
               (< (placed-bldg-copy-count c-sym)
                  (if (eq? c-sym 'armory) 2 1)) ; pro-data: 1st/2nd Armory or 1st late T1 tech foundation
               (not (fp-enemy-near-th-14? step-fp))))
        (define c-distant-supply-or-bay?
          (and (eq? c-kind 'build)
               (not c-proxy?)
               (or (memq c-sym '(supply-depot pylon))
                   (upgrade-or-tech-prewalk-eligible? c-sym))))
        (cond
          [(and c-resources-ready?
                (or (and (not c-offscreen-expand?) (not c-first-t1-tech?) (not c-distant-supply-or-bay?))
                    (<= d-rem (if c-first-t1-tech? 12.0 14.0))) ; physics: <=12t bay / <=14t supply & expand co-screen arrival
                (or (>= (visibility-at-xy c-tx c-ty) 1) ; physics: >=1 Fogged/Visible terrain revealed
                    (<= d-rem 7.5))) ; physics: <=7.5t builder sight reveal radius
           (define build-aid (fp2:resolve-symbol-ability-id c-kind c-sym))
           (when build-aid
             (when c-first-t1-tech?
               (define both-onscreen?
                 (and (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y c-tx c-ty 22.0 15.0)
                      (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y wx wy 22.0 15.0)))
               (set! macro-cam-bids
                     (cons (fp2:camera-bid 'base-build
                                           (if both-onscreen? eff-cam-x (* 0.5 (+ wx c-tx)))
                                           (if both-onscreen? eff-cam-y (* 0.5 (+ wy c-ty)))
                                           1.12 #t 12) ; governor-param: continuous bid feeds camera-scheduler wait-ht & 12f dwell
                           macro-cam-bids)))
             (when (and c-offscreen-expand?
                        (not (ormap (lambda (cb) (eq? (fp2:camera-bid-region-id cb) 'base-expand))
                                    macro-cam-bids)))
               (set! macro-cam-bids
                     (cons (fp2:camera-bid 'base-expand (* 0.5 (+ wx c-tx)) (* 0.5 (+ wy c-ty)) 0.84 #f 16) ; governor-param: midpoint keeps worker+pad co-screen
                           macro-cam-bids)))
             (define c-emergency-supply-unblock?
               (and (memq c-sym '(pylon supply-depot))
                    (not c-proxy?)
                    (< step-sup-cap-bldg 200) ; physics: <200 supply cap (not maxed out)
                    (>= step-sup-used-bldg (- step-sup-cap-bldg 2)) ; governor-param: >= supply-cap - 2 unblock emergency
                    (zero-enemy-combat-within-18t? c-tx c-ty)))
             (when (and c-offscreen-build?
                        (not c-first-t1-tech?)
                        (or c-emergency-supply-unblock? (not (fp-enemy-near-th-14? step-fp)))
                        (not (ormap (lambda (cb) (eq? (fp2:camera-bid-region-id cb) 'base-build))
                                    macro-cam-bids)))
               (set! macro-cam-bids
                     (cons (fp2:camera-bid 'base-build (* 0.5 (+ wx c-tx)) (* 0.5 (+ wy c-ty))
                                           (if c-emergency-supply-unblock? 1.55 0.88) ; governor-param: 1.55 urgent unblock glance vs 0.88 routine
                                           c-emergency-supply-unblock?
                                           (if c-emergency-supply-unblock? 8 12)) ; governor-param: 8f quick unblock drop vs 12f routine
                           macro-cam-bids)))
             (set! pending-ledger-records
                   (cons (vector c-wid build-aid c-kind c-sym c-tid c-tx c-ty) pending-ledger-records))
             (set! pending-construction-commits
                   (cons (vector 'issued-build c-sym c-kind c-wid c-tid c-tx c-ty c-mcost c-gcost c-start build-aid c-proxy?)
                         pending-construction-commits))
             (set! macro-intents
                   (cons (fp2:make-intent-cmd
                          #:source 'macro-build
                          #:priority 1 ; governor-param: P1 revealed placement execution
                          #:squad-or-group-id c-grp-id
                          #:unit-tags (list c-wid)
                          #:ability-id build-aid
                          #:target-kind 'point
                          #:target-x c-tx
                          #:target-y c-ty)
                         macro-intents))
             (maybe-push-protoss-post-build-gather! c-wid wx wy build-aid c-grp-id 1 c-tx c-ty))]
          [else
           (when (and (not c-resources-ready?)
                      c-offscreen-build?
                      (<= d-rem 14.0) ; physics: <=14.0t approaching off-screen build site
                      (>= raw-obs-minerals (max 0 (- c-mcost 15))) ; pro-data: pre-glance within 15M of structure cost
                      (not (fp-enemy-near-th-14? step-fp))
                      (not (ormap (lambda (cb) (eq? (fp2:camera-bid-region-id cb) 'base-build))
                                  macro-cam-bids)))
             (set! macro-cam-bids
                   (cons (fp2:camera-bid 'base-build (* 0.5 (+ wx c-tx)) (* 0.5 (+ wy c-ty)) 0.88 #f 12) ; governor-param: pre-fixate camera before 100M
                         macro-cam-bids)))
           (when (and (> d-rem 2.5) ; physics: >2.5t not yet standing at build pad
                      (memv (safe-nonneg-int (hash-ref w-rec 'order-ability-id 0) 0)
                            '(0 166 295 298 1183 3666))) ; physics: 0 idle or still harvesting mineral/gas order
             (when c-first-t1-tech?
               (define w-onscreen?
                 (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y wx wy 22.0 15.0))
               (set! macro-cam-bids
                     (cons (fp2:camera-bid 'base-build
                                           (if w-onscreen? eff-cam-x wx)
                                           (if w-onscreen? eff-cam-y wy)
                                           1.12 #t 12) ; governor-param: continuous bid resumes interrupted tech walk
                           macro-cam-bids)))
             (set! pending-construction-commits
                   (cons (vector 'walking-to-reveal c-sym c-kind c-wid c-tid c-tx c-ty c-mcost c-gcost c-start 16 c-proxy?) ; physics: 16 = MOVE
                         pending-construction-commits))
             (set! macro-intents
                   (cons (fp2:make-intent-cmd
                          #:source 'macro-build
                          #:priority 1 ; governor-param: P1 continue walk-to-reveal
                          #:squad-or-group-id c-grp-id
                          #:unit-tags (list c-wid)
                          #:ability-id 16 ; physics: AbilityId.MOVE = 16
                          #:target-kind 'point
                          #:target-x c-tx
                          #:target-y c-ty)
                         macro-intents)))])]))
    (for ([kv (in-list (hash->list ctable))]
          #:when (and (pair? kv) (vector? (cdr kv))))
      (define ck (car kv))
      (define crec (cdr kv))
      (when (eq? (vector-ref crec 0) 'walking-to-reveal) ; governor-param: slot 0 lifecycle state
        (continue-approaching-build!
         (vector-ref crec 1) (vector-ref crec 2) (vector-ref crec 3) (vector-ref crec 4)
         (vector-ref crec 5) (vector-ref crec 6) (vector-ref crec 7) (vector-ref crec 8)
         (vector-ref crec 9) (and (> (vector-length crec) 11) (eq? (vector-ref crec 11) #t))
         ck #f)))
    (when (vector? active-pending-expand-escrow)
      (set! pending-offscreen-expand-hold active-pending-expand-escrow)
      (continue-approaching-build!
       (vector-ref active-pending-expand-escrow 0) 'expand
       (vector-ref active-pending-expand-escrow 1) 0 ; physics: 0 point-target sentinel
       (vector-ref active-pending-expand-escrow 2) (vector-ref active-pending-expand-escrow 3)
       (vector-ref active-pending-expand-escrow 4) (vector-ref active-pending-expand-escrow 5)
       (vector-ref active-pending-expand-escrow 6) #f #f #f))
    (when (vector? active-pending-build-escrow)
      (set! pending-offscreen-build-hold active-pending-build-escrow)
      (continue-approaching-build!
       (vector-ref active-pending-build-escrow 0) 'build
       (vector-ref active-pending-build-escrow 1) 0 ; physics: 0 point-target sentinel
       (vector-ref active-pending-build-escrow 2) (vector-ref active-pending-build-escrow 3)
       (vector-ref active-pending-build-escrow 4) (vector-ref active-pending-build-escrow 5)
       (vector-ref active-pending-build-escrow 6)
       (and (> (vector-length active-pending-build-escrow) 7)
            (eq? (vector-ref active-pending-build-escrow 7) #t))
       #f #t))
    ;; Opening `>= 65M` SCV pre-walk toward `> 18.0t` Natural-wall `SupplyDepot #1` when 0 Depots exist yet
    (when (and (eq? race 'Terran)
               (<= frame 1344) ; pro-data: <=60.0s (1344f) opening SupplyDepot #1 window
               (= (hash-ref tot-bldg-ht 'supply-depot 0) 0) ; physics: 0 existing/pending SupplyDepots
               (>= raw-obs-minerals 65) ; pro-data: >=65M (~6.5s lead time for 18..26t Natural-wall SCV walk)
               (< raw-obs-minerals 100) ; physics: <100M before normal BUILD_SUPPLYDEPOT affordability
               (not (for/or ([(_ck crec) (in-hash ctable)] #:when (vector? crec))
                      (eq? (vector-ref crec 1) 'supply-depot))))
      (define act-pb-d1
        (cond
          [(symbol? override-pb) (builds:lookup-playbook-by-id override-pb)]
          [(bo-schema:bo-playbook? override-pb) override-pb]
          [else (builds:lookup-default-playbook race enemy-race)]))
      (define d1-step
        (and (bo-schema:bo-playbook? act-pb-d1)
             (findf (lambda (st)
                      (and (eq? (bo-schema:bo-step-kind st) 'build)
                           (eq? (bo-schema:bo-step-target-sym st) 'supply-depot)))
                    (bo-schema:bo-playbook-steps act-pb-d1))))
      (define d1-pdir
        (if d1-step
            (bo-schema:bo-step-directives-placement (bo-schema:bo-step-directives d1-step))
            'auto))
      (define d1-sup
        (if (and d1-step (eq? (bo-schema:bo-trigger-kind (bo-schema:bo-step-trigger d1-step)) 'supply))
            (bo-schema:bo-trigger-threshold (bo-schema:bo-step-trigger d1-step))
            14)) ; pro-data: standard 14-supply opening SupplyDepot #1 trigger
      (when (>= (safe-nonneg-int (hash-ref obs 'supply-used 0) 0) d1-sup)
        (define d1-xy (resolve-structure-xy 'supply-depot d1-pdir #f))
        (when (> (fast-dist2d base-x base-y (car d1-xy) (cdr d1-xy)) 18.0) ; physics: >18.0t distant Natural-wall Depot #1
          (define bw (pick-builder-worker (car d1-xy) (cdr d1-xy) #f))
          (when bw
            (define wid (hash-ref bw 'id 0)) ; physics: 0 null tag
            (set! pending-construction-commits
                  (cons (vector 'walking-to-reveal 'supply-depot 'build wid 0 (car d1-xy) (cdr d1-xy) 100 0 frame 16 #f) ; physics: 100M Depot cost / 16 MOVE
                        pending-construction-commits))
            (set! macro-intents
                  (cons (fp2:make-intent-cmd
                         #:source 'macro-build
                         #:priority 1 ; governor-param: P1 opening SupplyDepot #1 pre-walk
                         #:squad-or-group-id 'base-build
                         #:unit-tags (list wid)
                         #:ability-id 16 ; physics: AbilityId.MOVE = 16
                         #:target-kind 'point
                         #:target-x (car d1-xy)
                         #:target-y (cdr d1-xy))
                        macro-intents))))))

    ;; 2b-2. Halted Terran Structure Auto-Resume (`SMART 1`) & `< 12%` HP Lethal Attack Cancel (`314`),
    ;;       plus Home-Clamped Flying Terran Facility Auto-Land Reconciler (`LAND 3678`)!
    (define terran-lift-cd-ht
      (hash-ref! (rt-l2-scratch rt) 'v2-terran-lift-cd-ht (lambda () (make-hasheqv))))
    (define (terran-lift-ready? bid)
      (>= frame (hash-ref terran-lift-cd-ht bid 0))) ; governor-param: 0 initial unlocked lift frame
    (define active-cheese-hold?
      (and (rt-cheese-committed? rt)
           (not (memq (rt-cheese-phase rt) '(follow-up fallback)))))
    (define (zero-enemy-combat-within-20t? cx cy)
      (not (for/or ([eu (in-list enemy-units)]
                    #:when (and (hash? eu) (combat-unit-record? eu #t)
                                (real? (hash-ref eu 'x #f)) (real? (hash-ref eu 'y #f))))
             (<= (fast-dist2d cx cy
                              (exact->inexact (hash-ref eu 'x 9999.0)) ; physics: off-map sentinel
                              (exact->inexact (hash-ref eu 'y 9999.0))) ; physics: off-map sentinel
                 20.0)))) ; physics: 20.0t enemy combat exclusion for Terran production landing
    (define (safe-home-terran-land-point? cx cy)
      (define main-clear-20? (zero-enemy-combat-within-20t? base-x base-y))
      (define site-safe-20? (or (zero-enemy-combat-within-20t? cx cy) (not main-clear-20?)))
      (and site-safe-20?
           (or (<= (fast-dist2d base-x base-y cx cy) 34.0) ; physics: <=34.0t home Main/Natural clamp
               (let ([nth (and (> (fast-dist2d base-x base-y nat-x nat-y) 10.0) (owned-ready-th-within-14 nat-x nat-y))]
                     [tth (and (> (fast-dist2d base-x base-y third-x third-y) 10.0) (owned-ready-th-within-14 third-x third-y))])
                 (or (and nth (zero-enemy-combat-within-20t? (car nth) (cdr nth))
                          (<= (fast-dist2d (car nth) (cdr nth) cx cy) 14.0)) ; physics: <=14.0t safe owned Natural
                     (and tth (zero-enemy-combat-within-20t? (car tth) (cdr tth))
                          (<= (fast-dist2d (car tth) (cdr tth) cx cy) 14.0))))))) ; physics: <=14.0t safe owned 3rd
    (define (resolve-safe-home-terran-land-xy fac-sym #:require-addon? [req-addon? #f])
      (define main-clear-20? (zero-enemy-combat-within-20t? base-x base-y))
      (define (cand-ok? pt max-main-d)
        (and (pair? pt) (real? (car pt)) (real? (cdr pt))
             (let ([cx (exact->inexact (car pt))] [cy (exact->inexact (cdr pt))])
               (and (<= (fast-dist2d base-x base-y cx cy) max-main-d)
                    (or (zero-enemy-combat-within-20t? cx cy) (not main-clear-20?))
                    (build-fallback-site-clear? fac-sym cx cy #:require-addon? req-addon?)
                    (or (not req-addon?) (not map-grids) (placement:terran-addon-pad-clear? cx cy obs))
                    (cons cx cy)))))
      (define (try-dir pdir)
        (define saved-res step-reserved-pts)
        (define pt (resolve-structure-xy fac-sym pdir #f))
        (define ok (cand-ok? pt 34.0)) ; physics: <=34.0t strict Main/Natural clamp
        (unless ok (set! step-reserved-pts saved-res))
        ok)
      (define chosen
        (or (try-dir 'main)
            (try-dir 'in-main-safe)
            (let ([fb-home (find-unoccupied-safe-build-fallback
                            fac-sym base-x base-y #:require-addon? req-addon? #:home-clamp-only? #t)])
              (cand-ok? fb-home 34.0)) ; physics: <=34.0t Main/Natural perimeter fallback
            (for/or ([ raw-th (in-list (list (and (> (fast-dist2d base-x base-y nat-x nat-y) 10.0)
                                                  (owned-ready-th-within-14 nat-x nat-y))
                                             (and (> (fast-dist2d base-x base-y third-x third-y) 10.0)
                                                  (owned-ready-th-within-14 third-x third-y))))]
                     #:when (and raw-th (zero-enemy-combat-within-20t? (car raw-th) (cdr raw-th))))
              (define fb-in (find-unoccupied-safe-build-fallback fac-sym (car raw-th) (cdr raw-th) #:require-addon? req-addon?))
              (and (pair? fb-in)
                   (<= (fast-dist2d (car raw-th) (cdr raw-th) (car fb-in) (cdr fb-in)) 14.0) ; physics: <=14.0t owned inner base ring
                   (zero-enemy-combat-within-20t? (car fb-in) (cdr fb-in))
                   (or (not req-addon?) (not map-grids) (placement:terran-addon-pad-clear? (car fb-in) (cdr fb-in) obs))
                   fb-in))
            (and (not req-addon?)
                 (cons (+ (floor (+ base-x 6.0)) 0.5) (+ (floor (+ base-y 4.0)) 0.5))))) ; physics: <=8t Main perimeter emergency pad
      (when chosen
        (set! step-reserved-pts (cons chosen step-reserved-pts)))
      chosen)
    (when (eq? race 'Terran)
      (define halted-ht (rt-halted-resume-ht rt))
      (define swap-st (rt-addon-swap-state rt))
      (define (cc-pad-crept-or-rejected? px py)
        (or (and (procedure? step-creep-ref)
                 (not (placement:footprint-free-of-creep? px py 2.5 2.5 step-creep-ref))) ; physics: 5x5 CC half-width 2.5t creep check
            (and (procedure? creep-ref-fn)
                 (for*/or ([dx (in-list '(-2.0 -1.0 0.0 1.0 2.0))] ; physics: 5x5 TownHall tile centers
                           [dy (in-list '(-2.0 -1.0 0.0 1.0 2.0))])
                   (grid-pos? creep-ref-fn (+ px dx) (+ py dy) #f)))
            (for/or ([(rxy exp-f) (in-hash rej-sites-ht)] #:when (> exp-f frame))
              (<= (fast-dist2d px py (exact->inexact (car rxy)) (exact->inexact (cdr rxy))) 4.5)))) ; physics: 4.5t blacklisted pad radius
      (define (pad-untaken-and-safe-18? px py [excl-bid 0]) ; physics: 0 null tag
        (and (not (cc-pad-crept-or-rejected? px py))
             (not (ormap (lambda (ep)
                           (<= (fast-dist2d px py (car ep) (cdr ep)) 30.0)) ; physics: >30.0t clearance from known enemy TownHalls avoids FP-4a overlap
                         known-enemy-th-pts))
             (not (for/or ([e (in-list (append enemy-units enemy-bldgs))]
                           #:when (and (hash? e) (real? (hash-ref e 'x #f)) (real? (hash-ref e 'y #f))))
                    (and (or (combat-unit-record? e #t) (memv e enemy-bldgs))
                         (<= (fast-dist2d px py
                                          (exact->inexact (hash-ref e 'x 9999.0)) ; physics: 9999 sentinel
                                          (exact->inexact (hash-ref e 'y 9999.0))) ; physics: 9999 sentinel
                             18.0)))) ; physics: 0 enemies within 18.0t
             (not (for/or ([b (in-list ally-bldgs)]
                           #:when (and (hash? b)
                                       (not (= (hash-ref b 'id 0) excl-bid))
                                       (real? (hash-ref b 'x #f))
                                       (real? (hash-ref b 'y #f))))
                    (define bs (fast-canonical-structure-sym (unit-type-sym b)))
                    (define bf? (or (eq? (hash-ref b 'flying? #f) #t) (eq? (hash-ref b 'is-flying #f) #t)))
                    (define d (fast-dist2d px py
                                           (exact->inexact (hash-ref b 'x -9999.0))
                                           (exact->inexact (hash-ref b 'y -9999.0))))
                    (or (and (not bf?) (<= d 4.5)) ; physics: 5x5 CC footprint clearance
                        (and (memq bs '(command-center orbital-command planetary-fortress)) (<= d 12.0))))) ; physics: 12.0t base separation
             (not (for/or ([(_ck crec) (in-hash ctable)]
                           #:when (and (vector? crec)
                                       (memq (vector-ref crec 0) '(walking-to-reveal issued-build))
                                       (eq? (vector-ref crec 2) 'expand)))
                    (<= (fast-dist2d px py (vector-ref crec 5) (vector-ref crec 6)) 12.0))) ; physics: 12.0t walking-expand separation
             (not (for/or ([(ok ov) (in-hash swap-st)]
                           #:when (and (exact-integer? ok) (> ok 0) (not (= ok excl-bid)) ; physics: >0 distinct structure tag
                                       (hash-has-key? bldg-by-tag ok)
                                       (pair? ov) (real? (car ov)) (real? (cdr ov))))
                    (<= (fast-dist2d px py (exact->inexact (car ov)) (exact->inexact (cdr ov))) 12.0))) ; physics: 12.0t active flying-pad reservation
             (not (for/or ([rp (in-list step-reserved-pts)])
                    (<= (fast-dist2d px py (car rp) (cdr rp)) 4.5))))) ; physics: 5x5 CC reservation clearance
      (define (pad-minerals-11t px py)
        (for/sum ([mp (in-list step-mps)] #:when (and (hash? mp) (real? (hash-ref mp 'x #f)) (real? (hash-ref mp 'y #f))))
          (if (<= (fast-dist2d px py (exact->inexact (hash-ref mp 'x 9999.0)) (exact->inexact (hash-ref mp 'y 9999.0))) 11.0) ; physics: 11.0t base mineral ring
              (safe-nonneg-int (or (hash-ref mp 'mineral-contents #f) (hash-ref mp 'minerals 0)) 0) ; physics: 0M floor
              0)))
      (define (pick-mineral-rich-reloc-pad [excl-bid 0])
        (define cands
          (for/fold ([acc '()]) ([p (in-list expansion-pads)])
            (define pxy
              (cond
                [(and (pair? p) (real? (car p)) (real? (cdr p)))
                 (cons (exact->inexact (car p)) (exact->inexact (cdr p)))]
                [(and (hash? p) (real? (hash-ref p 'x #f)) (real? (hash-ref p 'y #f)))
                 (cons (exact->inexact (hash-ref p 'x)) (exact->inexact (hash-ref p 'y)))]
                [else #f]))
            (if (and pxy
                     (pad-untaken-and-safe-18? (car pxy) (cdr pxy) excl-bid)
                     (> (pad-minerals-11t (car pxy) (cdr pxy)) 300)) ; physics: >300M mineral-rich expansion pad
                (cons pxy acc)
                acc)))
        (and (pair? cands)
             (argmax (lambda (pt)
                       (- (* 0.45 (fast-dist2d (car pt) (cdr pt) enemy-x enemy-y)) ; governor-param: safer away from enemy
                          (fast-dist2d (car pt) (cdr pt) base-x base-y) ; governor-param: closer to own bases
                          (if (ormap (lambda (fp-pt)
                                       (<= (fast-dist2d (car pt) (cdr pt) (car fp-pt) (cdr fp-pt)) 30.0)) ; physics: <=30.0t fogged neighbor pad proximity
                                     fogged-reloc-hazard-pad-pts)
                              35.0 ; governor-param: penalize reloc pads near fogged neighbor expansion sites
                              0.0))) ; physics: 0.0 clear pad baseline
                     cands)))
      (define grounded-home-rax-cnt
        (count (lambda (rb)
                 (and (hash? rb)
                      (not (eq? (hash-ref rb 'flying? #f) #t))
                      (not (eq? (hash-ref rb 'is-flying #f) #t))
                      (not (eq? (unit-type-sym rb) 'barracks-flying))
                      (eq? (fast-canonical-structure-sym (unit-type-sym rb)) 'barracks)
                      (bldg-ready? rb)
                      (or (<= (fast-dist2d (exact->inexact (hash-ref rb 'x base-x))
                                           (exact->inexact (hash-ref rb 'y base-y))
                                           base-x base-y)
                              40.0) ; physics: <=40.0t home/Natural Barracks
                          (<= (min-dist-to-own-th (exact->inexact (hash-ref rb 'x base-x))
                                                  (exact->inexact (hash-ref rb 'y base-y)))
                              22.0)))) ; physics: <=22.0t owned TownHall Barracks
               ally-bldgs))
      (define active-flying-rax-cnt
        (count (lambda (rb)
                 (and (hash? rb)
                      (or (eq? (unit-type-sym rb) 'barracks-flying)
                          (and (eq? (fast-canonical-structure-sym (unit-type-sym rb)) 'barracks)
                               (or (eq? (hash-ref rb 'flying? #f) #t)
                                   (eq? (hash-ref rb 'is-flying #f) #t)
                                   (let* ([rbid (hash-ref rb 'id 0)]
                                          [cd-until (hash-ref terran-lift-cd-ht rbid -9999)]
                                          [lift-f (- cd-until 1008)]) ; governor-param: recover lift-issue frame from 1008f cd
                                     (and (> rbid 0)
                                          (>= frame lift-f)
                                          (<= (- frame lift-f) 96)))))))) ; physics: <=96f (~4.3s) SC2 Barracks lift-off transition
               ally-bldgs))
      (define vis-enemy-workers-pl
        (count (lambda (eu)
                 (and (hash? eu)
                      (memq (fast-canonical-unit-sym (unit-type-sym eu)) '(scv probe drone))))
               enemy-units))
      (define owm-sum-pl (and b-owm (opponent-world-model-last-summary b-owm)))
      (define believed-enemy-workers-pl
        (cond
          [(real? (hash-ref obs 'believed-enemy-workers #f))
           (exact->inexact (hash-ref obs 'believed-enemy-workers 16.0))] ; pro-data: 16.0 1-base saturation fallback
          [(and owm-sum-pl (real? (opponent-world-summary-estimated-workers owm-sum-pl)))
           (exact->inexact (opponent-world-summary-estimated-workers owm-sum-pl))]
          [(pair? (frame-perception-enemy-ths step-fp))
           (exact->inexact vis-enemy-workers-pl)]
          [else 16.0])) ; pro-data: 16.0 1-base saturation fallback
      (define single-proxy-rax-lift-cap?
        (or (< grounded-home-rax-cnt 1) ; governor-param: <1 grounded home Barracks keeps production active
            (<= (max (exact->inexact vis-enemy-workers-pl) believed-enemy-workers-pl) 4.0) ; governor-param: <=4 believed/live enemy workers
            (and (pair? (frame-perception-enemy-ths step-fp))
                 (<= vis-enemy-workers-pl 4) ; governor-param: <=4 live enemy workers at scouted TownHall
                 (<= (length (frame-perception-enemy-ths step-fp)) 1)))) ; physics: <=1 visible enemy TownHall
      (define step-proxy-rax-lifts 0) ; physics: 0 initial same-step proxy Barracks lifts
      (for ([b (in-list ally-bldgs)] #:when (hash? b))
        (define bid (hash-ref b 'id 0)) ; physics: 0 null tag
        (define raw-bsym (unit-type-sym b))
        (define csym (fast-canonical-structure-sym raw-bsym))
        (define flying?
          (or (eq? (hash-ref b 'flying? #f) #t)
              (eq? (hash-ref b 'is-flying #f) #t)
              (memq raw-bsym '(barracks-flying factory-flying starport-flying
                               command-center-flying orbital-command-flying))))
        (define bprog (exact->inexact (hash-ref b 'build-progress 1.0))) ; physics: 1.0 completed default
        ;; (a) Halted incomplete Terran non-addon ground structure
        (when (and (> bid 0) ; physics: positive building tag
                   (not flying?)
                   (not (eq? (hash-ref b 'in-transit? #f) #t))
                   (< bprog SC2-BUILD-COMPLETE-PROGRESS)
                   (eq? (hash-ref b 'halted #f) #t)
                   (not (memq csym '(barracks-techlab barracks-reactor
                                     factory-techlab factory-reactor
                                     starport-techlab starport-reactor
                                     techlab reactor orbital-command planetary-fortress))))
          (define bx (exact->inexact (hash-ref b 'x base-x)))
          (define by (exact->inexact (hash-ref b 'y base-y)))
          (define hp-pct
            (let ([p (hash-ref b 'hp-pct #f)]
                  [hp (safe-finite-real (hash-ref b 'hp 100.0) 100.0)] ; physics: 100 HP fallback
                  [mhp (max 1.0 (safe-finite-real (hash-ref b 'max-hp 500.0) 500.0))]) ; physics: >=1.0 max-hp denominator
              (if (real? p) (exact->inexact p) (/ hp mhp))))
          (define near-enemy-attackers
            (count (lambda (e)
                     (and (hash? e)
                          (combat-unit-record? e)
                          (<= (fast-dist2d bx by
                                           (exact->inexact (hash-ref e 'x 9999.0)) ; physics: 9999 off-map sentinel
                                           (exact->inexact (hash-ref e 'y 9999.0))) ; physics: 9999 off-map sentinel
                              13.0))) ; physics: <=13.0t active lethal weapon siege/attack range
                   enemy-units))
          (cond
            [(and (< hp-pct 0.12) (> near-enemy-attackers 0)) ; pro-data: <12% HP under active enemy fire -> salvage 75% via CancelBuild
             (set! macro-intents
                   (cons (fp2:make-intent-cmd
                          #:source 'macro-train
                          #:priority 0 ; governor-param: P0 emergency cancel salvage
                          #:squad-or-group-id 'cg-macro-prod
                          #:unit-tags (list bid)
                          #:ability-id 314 ; physics: AbilityId.CANCEL_BUILDINPROGRESS = 314
                          #:target-kind 'none
                          #:target-x bx
                          #:target-y by)
                         macro-intents))]
            [(and (>= (- frame (hash-ref halted-ht bid -1000)) 24) ; governor-param: 24f (~1.1s) halted resume retry cd
                  (or (< near-enemy-attackers 3) ; governor-param: safe to resume when <3 enemy attackers within 13t
                      (<= (fast-dist2d bx by base-x base-y) 14.0))) ; physics: <=14.0t main base defense perimeter
             (define bw (pick-builder-worker bx by #f))
             (when bw
               (define wid (hash-ref bw 'id 0)) ; physics: 0 null tag
               (set! pending-halted-resumes (cons (vector wid 1 bid) pending-halted-resumes)) ; physics: 1 = SMART
               (set! macro-intents
                     (cons (fp2:make-intent-cmd
                            #:source 'macro-build
                            #:priority 1 ; governor-param: P1 halted structure auto-resume
                            #:squad-or-group-id 'base-build
                            #:unit-tags (list wid)
                            #:ability-id 1 ; physics: AbilityId.SMART = 1 (SCV right-click resume halted structure)
                            #:target-kind 'unit
                            #:target-x bx
                            #:target-y by
                            #:target-unit-tag bid)
                           macro-intents)))]))
        ;; (b0) Post-cheese stranded proxy Barracks float-home (`game-sec >= 210.0`, posture != `cheese-commit`,
        ;;      idle ready Barracks `> 40.0t` from Main with `0` allied TownHalls within `22.0t` -> lift `3679`).
        (when (and (> bid 0) ; physics: positive building tag
                   (not flying?)
                   (eq? csym 'barracks)
                   (bldg-ready? b)
                   (zero? (bldg-order-cnt b))
                   (not (set-member? claimed-producers bid))
                   (>= (/ (exact->inexact frame) SC2-FASTER-FPS) 210.0) ; pro-data: >=210.0s post-cheese proxy float-home window
                   (terran-lift-ready? bid)
                   (not (eq? (and m-out (m2:macro-step-output-posture m-out)) 'cheese-commit))
                   (not active-cheese-hold?))
          (define pbx (exact->inexact (hash-ref b 'x base-x)))
          (define pby (exact->inexact (hash-ref b 'y base-y)))
          (define pak (terran-fac-addon-kind b))
          (when (and (> (fast-dist2d pbx pby base-x base-y) 40.0) ; physics: >40.0t stranded forward proxy distance
                     (or (not single-proxy-rax-lift-cap?)
                         (< (+ active-flying-rax-cnt step-proxy-rax-lifts) 1)) ; governor-param: lift <=1 proxy Barracks at a time
                     (or (not pak)
                         (and (not (eq? (car pak) 'building))
                              (or (not (cdr pak)) (zero? (bldg-order-cnt (cdr pak))))))
                     (not (for/or ([th (in-list ally-bldgs)] #:when (hash? th))
                            (and (not (eq? (hash-ref th 'flying? #f) #t))
                                 (not (eq? (hash-ref th 'is-flying #f) #t))
                                 (memq (fast-canonical-structure-sym (unit-type-sym th))
                                       '(command-center orbital-command planetary-fortress))
                                 (<= (fast-dist2d pbx pby
                                                  (exact->inexact (hash-ref th 'x -9999.0))
                                                  (exact->inexact (hash-ref th 'y -9999.0)))
                                     22.0))))) ; physics: 0 allied TownHalls within 22.0t
            (set! step-proxy-rax-lifts (add1 step-proxy-rax-lifts))
            (set-add! claimed-producers bid)
            (set! pending-terran-lift-bids (cons bid pending-terran-lift-bids))
            (define p-on-vp? (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y pbx pby 22.0 15.0)) ; physics: 22x15 inner viewport margin
            (define l2s-pl (rt-l2-scratch rt))
            (cond
              [p-on-vp?
               (hash-set! l2s-pl 'v2-last-prom-plift-f frame)]
              [else
               (define last-pl-f (hash-ref l2s-pl 'v2-last-prom-plift-f -1000)) ; governor-param: -1000 initial never-promoted frame
               (define prom-pl?
                 (and (>= (- frame (if (< frame last-pl-f) -1000 last-pl-f)) 180) ; governor-param: >= 8.0s (180f) proxy-lift glance cadence
                      (<= (fp2:attention-feedback-spm-rolling-60s fb-pre) 40.0) ; pro-data: <= 40.0 SPM ceiling for proxy-lift glance
                      (not (fp-enemy-near-th-14? step-fp)))) ; physics: hold camera during <= 14t inner TownHall breach
               (set! macro-cam-bids
                     (cons (fp2:camera-bid 'remote-build pbx pby
                                           (if prom-pl? 1.16 0.88) ; governor-param: 1.16 promoted vs 0.88 standard proxy-lift salience
                                           prom-pl?
                                           (if prom-pl? 8 12)) ; governor-param: 8f quick promoted glance vs 12f standard dwell
                           macro-cam-bids))])
            (set! macro-intents
                  (cons (fp2:make-intent-cmd #:source 'macro-swap-addon #:priority 1 #:squad-or-group-id 'base-build
                                             #:unit-tags (list bid) #:ability-id 3679 #:target-kind 'none ; physics: AbilityId.LIFT = 3679
                                             #:target-x pbx #:target-y pby)
                        macro-intents))))
        ;; (b) Flying Terran Barracks/Factory/Starport -> land onto swap pad or safe home `<= 34.0t` site!
        (when (and (> bid 0) (not flying?) (memq csym '(barracks factory starport)) ; physics: landed cleanup
                   (or (hash-ref swap-st (cons 'was-airborne? bid) #f)
                       (> (- frame (hash-ref swap-st (cons 'land-assign-f bid) -1000)) 96))) ; physics: >96f post-lift transition window
          (hash-remove! swap-st bid)
          (hash-remove! swap-st (cons 'land-assign-f bid))
          (hash-remove! swap-st (cons 'was-airborne? bid))
          (hash-remove! swap-st (cons 'wait-lift bid)))
        (when (and (> bid 0) ; physics: positive building tag
                   flying?
                   (memq csym '(barracks factory starport))
                   (not (set-member? claimed-producers bid)))
          (hash-set! swap-st (cons 'was-airborne? bid) #t)
          (hash-set! terran-lift-cd-ht bid (+ frame 1008)) ; governor-param: >=1008f (45.0s) post-landing lift cooldown
          (define assigned-xy (hash-ref swap-st bid #f))
          (define assign-f (hash-ref! swap-st (cons 'land-assign-f bid) (lambda () frame)))
          (define air-dt (- frame (if (< frame assign-f) frame assign-f)))
          (define fbx (exact->inexact (hash-ref b 'x base-x)))
          (define fby (exact->inexact (hash-ref b 'y base-y)))
          (define donor-blocking-tag (hash-ref swap-st (cons 'wait-lift bid) #f))
          (define donor-still-landed?
            (and donor-blocking-tag
                 (<= air-dt 96) ; governor-param: <=96f max wait for swap donor lift before fallback re-land
                 (let ([db (hash-ref bldg-by-tag donor-blocking-tag #f)])
                   (and db
                        (not (eq? (hash-ref db 'flying? #f) #t))
                        (not (eq? (hash-ref db 'is-flying #f) #t))
                        (not (memq (unit-type-sym db) '(barracks-flying factory-flying starport-flying)))))))
          (define unsafe-assigned-xy?
            (and (pair? assigned-xy) (real? (car assigned-xy)) (real? (cdr assigned-xy))
                 (not (safe-home-terran-land-point? (car assigned-xy) (cdr assigned-xy)))))
          (define stale-land-xy?
            (and (pair? assigned-xy) (real? (car assigned-xy)) (real? (cdr assigned-xy))
                 (or unsafe-assigned-xy?
                     (set-member? any-error-actor-ids bid)
                     (and (> air-dt 48) ; governor-param: >48f (~2.1s) airborne without landing invalidates blocked land-xy
                          (or (zero? (bldg-order-cnt b))
                              (<= (fast-dist2d fbx fby (car assigned-xy) (cdr assigned-xy)) 4.5) ; physics: hovering over blocked site
                              (and (> air-dt 160) ; governor-param: >160f stalled near target fallback
                                   (<= (fast-dist2d fbx fby (car assigned-xy) (cdr assigned-xy)) 10.0)) ; physics: <=10.0t near pad (never blacklist mid-cross-map flight)
                              (> air-dt 1344))) ; governor-param: >1344f (60.0s) full-map flight timeout
                     (for/or ([ob (in-list ally-bldgs)]
                              #:when (and (hash? ob) (not (= (hash-ref ob 'id 0) bid))
                                          (not (eq? (hash-ref ob 'flying? #f) #t)) (not (eq? (hash-ref ob 'is-flying #f) #t))
                                          (not (memq (unit-type-sym ob) '(barracks-flying factory-flying starport-flying command-center-flying orbital-command-flying)))
                                          (real? (hash-ref ob 'x #f)) (real? (hash-ref ob 'y #f))))
                       (< (fast-dist2d (car assigned-xy) (cdr assigned-xy)
                                       (exact->inexact (hash-ref ob 'x -9999.0)) (exact->inexact (hash-ref ob 'y -9999.0)))
                          2.5)) ; physics: <2.5t occupied by grounded structure
                     (for/or ([(ok ov) (in-hash swap-st)]
                              #:when (and (exact-integer? ok) (> ok 0) (< ok bid) ; physics: lower tag keeps pad priority
                                          (hash-has-key? bldg-by-tag ok)
                                          (pair? ov) (real? (car ov)) (real? (cdr ov))))
                       (< (fast-dist2d (car assigned-xy) (cdr assigned-xy)
                                       (exact->inexact (car ov)) (exact->inexact (cdr ov)))
                          2.8))))) ; physics: <2.8t duplicate flying-facility landing tile collision
          (when (and (not donor-still-landed?) (or (zero? (bldg-order-cnt b)) stale-land-xy?))
            (when stale-land-xy?
              (unless unsafe-assigned-xy?
                (hash-set! rej-sites-ht (cons (exact-round (car assigned-xy)) (exact-round (cdr assigned-xy))) (+ frame 448))) ; governor-param: 448f blocked land-xy TTL
              (hash-remove! swap-st bid))
            (define cur-xy (hash-ref swap-st bid #f))
            (define land-xy
              (if (and (pair? cur-xy) (real? (car cur-xy)) (real? (cdr cur-xy))
                       (safe-home-terran-land-point? (car cur-xy) (cdr cur-xy)))
                  (begin
                    (set! step-reserved-pts (cons cur-xy step-reserved-pts))
                    cur-xy)
                  (let ([xy (or (resolve-safe-home-terran-land-xy csym #:require-addon? #f)
                                (cons base-x base-y))])
                    (hash-set! swap-st bid xy)
                    (hash-set! swap-st (cons 'land-assign-f bid) frame)
                    xy)))
            (set-add! claimed-producers bid)
            (define lx (car land-xy))
            (define ly (cdr land-xy))
            (define on-vp? (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y lx ly 22.0 15.0)) ; physics: 22x15 inner viewport margin
            (set! macro-cam-bids
                  (cons (fp2:camera-bid 'base-build (if on-vp? eff-cam-x lx) (if on-vp? eff-cam-y ly) 0.96 #f 12) ; governor-param: 0.96 salience / 12f land glance
                        macro-cam-bids))
            (set! macro-intents
                  (cons (fp2:make-intent-cmd #:source 'macro-swap-addon #:priority 1 #:squad-or-group-id 'base-build
                                             #:unit-tags (list bid) #:ability-id 3678 #:target-kind 'point ; physics: AbilityId.LAND = 3678
                                             #:target-x lx #:target-y ly)
                        macro-intents))))
        ;; (c) Flying CommandCenter / OrbitalCommand -> land (3678) onto safest mineral-rich untaken pad!
        (when (and (> bid 0) ; physics: positive building tag
                   (memq csym '(command-center orbital-command command-center-flying orbital-command-flying)))
          (cond
            [(not flying?)
             (hash-remove! swap-st bid)
             (hash-remove! swap-st (cons 'land-assign-f bid))]
            [(not (set-member? claimed-producers bid))
             (define assigned-cc-xy (hash-ref swap-st bid #f))
             (define cc-assign-f (hash-ref! swap-st (cons 'land-assign-f bid) (lambda () frame)))
             (define cc-air-dt (- frame (if (< frame cc-assign-f) frame cc-assign-f)))
             (define fccx (exact->inexact (hash-ref b 'x base-x)))
             (define fccy (exact->inexact (hash-ref b 'y base-y)))
             (define cc-crept-or-rej?
               (and (pair? assigned-cc-xy) (real? (car assigned-cc-xy)) (real? (cdr assigned-cc-xy))
                    (cc-pad-crept-or-rejected? (car assigned-cc-xy) (cdr assigned-cc-xy))))
             (define unsafe-cc-xy?
               (and (pair? assigned-cc-xy) (real? (car assigned-cc-xy)) (real? (cdr assigned-cc-xy))
                    (not (pad-untaken-and-safe-18? (car assigned-cc-xy) (cdr assigned-cc-xy) bid))))
             (define stale-cc-land-xy?
               (and (pair? assigned-cc-xy) (real? (car assigned-cc-xy)) (real? (cdr assigned-cc-xy))
                    (or cc-crept-or-rej?
                        unsafe-cc-xy?
                        (set-member? any-error-actor-ids bid)
                        (and (> cc-air-dt 48) ; governor-param: >48f (~2.1s) airborne without landing invalidates blocked pad
                             (or (zero? (bldg-order-cnt b))
                                 (<= (fast-dist2d fccx fccy (car assigned-cc-xy) (cdr assigned-cc-xy)) 5.0) ; physics: <=5.0t hovering over blocked 5x5 pad
                                 (and (> cc-air-dt 160) ; governor-param: >160f stalled near target fallback
                                      (<= (fast-dist2d fccx fccy (car assigned-cc-xy) (cdr assigned-cc-xy)) 10.0)) ; physics: <=10.0t near pad
                                 (> cc-air-dt 1344)))))) ; governor-param: >1344f (60.0s) full-map flight timeout
             (when (or (zero? (bldg-order-cnt b)) stale-cc-land-xy?)
               (when stale-cc-land-xy?
                 (unless (and unsafe-cc-xy? (not cc-crept-or-rej?) (not (set-member? any-error-actor-ids bid)))
                   (hash-set! rej-sites-ht
                              (cons (exact-round (car assigned-cc-xy)) (exact-round (cdr assigned-cc-xy)))
                              (+ frame 448))) ; governor-param: 448f blocked land-xy pad blacklist TTL
                 (hash-remove! swap-st bid))
               (define cur-xy (hash-ref swap-st bid #f))
               (define land-xy
                 (if (and (pair? cur-xy) (real? (car cur-xy)) (real? (cdr cur-xy))
                          (pad-untaken-and-safe-18? (car cur-xy) (cdr cur-xy) bid))
                     cur-xy
                     (let ([xy (or (pick-mineral-rich-reloc-pad bid)
                                   (let-values ([(px0 py0)
                                                  (placement:select-uncamped-expansion-pad
                                                   expansion-pads #f
                                                   #:base-x base-x #:base-y base-y #:nat-x nat-x #:nat-y nat-y
                                                   #:third-x third-x #:third-y third-y #:enemy-x enemy-x #:enemy-y enemy-y
                                                   #:townhalls (frame-perception-ally-ths step-fp)
                                                   #:enemy-units enemy-units #:enemy-bldgs enemy-bldgs
                                                   #:ally-combat-units (frame-perception-ally-combat-units step-fp)
                                                   #:live-obs? #t #:frame frame
                                                   #:destroyed-th-pads recent-th-death-sites
                                                   #:posture (hash-ref (rt-l2-scratch rt) 'v2-last-tac-pos 'hold))])
                                     (and px0 py0
                                          (let ([fx0 (exact->inexact px0)] [fy0 (exact->inexact py0)])
                                            (and (not (cc-pad-crept-or-rejected? fx0 fy0)) (cons fx0 fy0)))))
                                   (resolve-safe-home-terran-land-xy 'command-center #:require-addon? #f))])
                       (when xy
                         (hash-set! swap-st bid xy)
                         (hash-set! swap-st (cons 'land-assign-f bid) frame))
                       xy)))
               (when land-xy
                 (set-add! claimed-producers bid)
                 (define lx (car land-xy))
                 (define ly (cdr land-xy))
                 (define on-vp? (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y lx ly 22.0 15.0)) ; physics: 22x15 inner viewport margin
                 (set! macro-cam-bids
                       (cons (fp2:camera-bid 'base-expand (if on-vp? eff-cam-x lx) (if on-vp? eff-cam-y ly) 0.96 #f 12) ; governor-param: 0.96 salience / 12f land glance
                             macro-cam-bids))
                 (set! macro-intents
                       (cons (fp2:make-intent-cmd
                              #:source 'macro-swap-addon
                              #:priority 1 ; governor-param: P1 land flying CC/Orbital
                              #:squad-or-group-id 'base-expand
                              #:unit-tags (list bid)
                              #:ability-id 3678 ; physics: AbilityId.LAND = 3678
                              #:target-kind 'point
                              #:target-x lx
                              #:target-y ly)
                             macro-intents))))])))
      ;; (d) At `sec >= 600s` (`13440f`), lift (`3679`) a depleted grounded CC/Orbital
      ;;     (`<= 50` minerals & `0` live Vespene within `11.0t`, `>= 2` other THs alive)
      ;;     when a safe mineral-rich untaken expansion pad (`0` enemies within `18.0t`) exists!
      (when (and (>= frame 13440) ; pro-data: >=600.0s (13440f) late-game depleted-base relocation window
                 (pair? step-mps))
        (define any-flying-th?
          (for/or ([b (in-list ally-bldgs)] #:when (hash? b))
            (and (memq (fast-canonical-structure-sym (unit-type-sym b))
                       '(command-center orbital-command command-center-flying orbital-command-flying))
                 (or (eq? (hash-ref b 'flying? #f) #t)
                     (eq? (hash-ref b 'is-flying #f) #t)
                     (memq (unit-type-sym b) '(command-center-flying orbital-command-flying))))))
        (define grounded-th-cnt
          (for/sum ([b (in-list ally-bldgs)] #:when (hash? b))
            (if (and (not (eq? (hash-ref b 'in-transit? #f) #t))
                     (not (eq? (hash-ref b 'flying? #f) #t))
                     (not (eq? (hash-ref b 'is-flying #f) #t))
                     (memq (fast-canonical-structure-sym (unit-type-sym b))
                           '(command-center orbital-command planetary-fortress)))
                1 0)))
        (when (and (not any-flying-th?) (>= grounded-th-cnt 3)) ; physics: >=1 depleted + >=2 other friendly TownHalls alive
          (define dead-cc
            (findf (lambda (b)
                     (and (hash? b)
                          (> (hash-ref b 'id 0) 0) ; physics: positive building tag
                          (bldg-ready? b)
                          (bldg-admissible-now? b)
                          (zero? (bldg-order-cnt b))
                          (not (set-member? claimed-producers (hash-ref b 'id 0)))
                          (memq (fast-canonical-structure-sym (unit-type-sym b))
                                '(command-center orbital-command))
                          (let ([bx0 (exact->inexact (hash-ref b 'x base-x))]
                                [by0 (exact->inexact (hash-ref b 'y base-y))])
                            (and (<= (pad-minerals-11t bx0 by0) 50) ; physics: <=50 remaining minerals within 11.0t
                                 (not (for/or ([rb (in-list ally-bldgs)] #:when (hash? rb))
                                        (and (memq (fast-canonical-structure-sym (unit-type-sym rb))
                                                   '(refinery refinery-rich))
                                             (<= (fast-dist2d bx0 by0
                                                              (exact->inexact (hash-ref rb 'x 9999.0))
                                                              (exact->inexact (hash-ref rb 'y 9999.0)))
                                                 11.0) ; physics: 11.0t base geyser ring
                                             (not (ally-gas-bldg-depleted? rb))
                                             (> (safe-nonneg-int (or (hash-ref rb 'vespene-contents #f)
                                                                     (hash-ref rb 'vespene 1500)) 1500) 0))))
                                 (not (for/or ([g (in-list step-geysers)] #:when (hash? g))
                                        (define gx0 (exact->inexact (hash-ref g 'x 9999.0)))
                                        (define gy0 (exact->inexact (hash-ref g 'y 9999.0)))
                                        (and (<= (fast-dist2d bx0 by0 gx0 gy0) 11.0) ; physics: 11.0t base geyser ring
                                             (> (safe-nonneg-int (or (hash-ref g 'vespene-contents #f)
                                                                     (hash-ref g 'vespene 1500)) 1500) 0)
                                             (not (for/or ([rb (in-list ally-bldgs)] #:when (hash? rb))
                                                    (and (memq (fast-canonical-structure-sym (unit-type-sym rb))
                                                               '(refinery refinery-rich))
                                                         (<= (fast-dist2d gx0 gy0
                                                                          (exact->inexact (hash-ref rb 'x -9999.0))
                                                                          (exact->inexact (hash-ref rb 'y -9999.0)))
                                                             2.5))))))))))) ; physics: 2.5t Refinery match
                   ally-bldgs))
          (define reloc-pad (and dead-cc (pick-mineral-rich-reloc-pad (hash-ref dead-cc 'id 0))))
          (when (and dead-cc reloc-pad)
            (define dbid (hash-ref dead-cc 'id 0)) ; physics: 0 null tag
            (define dbx (exact->inexact (hash-ref dead-cc 'x base-x)))
            (define dby (exact->inexact (hash-ref dead-cc 'y base-y)))
            (when (or (not (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y dbx dby))
                      (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y dbx dby 22.0 15.0)) ; physics: strict 24x16 inner viewport margin
              (hash-set! swap-st dbid reloc-pad)
              (set-add! claimed-producers dbid)
              (set! macro-intents
                    (cons (fp2:make-intent-cmd
                           #:source 'macro-swap-addon
                           #:priority 2 ; governor-param: P2 depleted CC/Orbital lift
                           #:squad-or-group-id (per-base-macro-id-at dbx dby)
                           #:unit-tags (list dbid)
                           #:ability-id 3679 ; physics: AbilityId.LIFT = 3679
                           #:target-kind 'none
                           #:target-x dbx
                           #:target-y dby)
                          macro-intents)))))))

    ;; Protoss automatic Gateway -> WarpGate morph (`1518`) once WarpGate research completes
    (when (and (eq? race 'Protoss)
               (or (memq 'warp-gate-research researched-upgs)
                   (memq 'warpgate researched-upgs)
                   (memq 'warp-gate researched-upgs)))
      (define idle-gws
        (pick-producer-bldgs 12 ; governor-param: max batch morph Gateways per step
                             (lambda (b)
                               (and (eq? (fast-canonical-structure-sym (unit-type-sym b)) 'gateway)
                                    (zero? (bldg-order-cnt b))
                                    (not (eq? (hash-ref b 'powered? #t) #f))))))
      (when (pair? idle-gws)
        (define gw0 (car idle-gws))
        (set! macro-intents
              (cons (fp2:make-intent-cmd
                     #:source 'macro-train
                     #:priority 1 ; governor-param: P1 Gateway -> WarpGate morph
                     #:squad-or-group-id 'cg-macro-prod
                     #:unit-tags (map (lambda (b) (hash-ref b 'id 0)) idle-gws) ; physics: 0 null tag
                     #:ability-id 1518 ; physics: MORPH_WARPGATE
                     #:target-kind 'none
                     #:target-x (exact->inexact (hash-ref gw0 'x base-x))
                     #:target-y (exact->inexact (hash-ref gw0 'y base-y)))
                    macro-intents))))

    ;; Translate each committed `macro-order` into Layer 4.5 `intent-cmd`s
    (define step-warp-cache-box (box #f))
    (define step-ht-warp-cache-box (box #f))
    (for ([ord (in-list (m2:macro-step-output-orders m-out))])
      (define kind (m2:macro-order-kind ord))
      (define sym (m2:macro-order-sym ord))
      (define cnt (max 1 (m2:macro-order-count ord))) ; physics: >=1 batch count
      (define slot (m2:macro-order-producer-slot ord))
      (define pdir (m2:macro-order-placement-directive ord))
      (define hint (m2:macro-order-hint-xy ord))
      (case kind
        [(expand)
         (define active-th-cnt (length (frame-perception-ally-ths step-fp)))
         (define cur-tac-pos (hash-ref (rt-l2-scratch rt) 'v2-last-tac-pos 'hold))
         (define-values (px0 py0)
           (placement:select-uncamped-expansion-pad
            expansion-pads
            (< active-th-cnt 2) ; physics: prefer natural pad on 1st expansion
            #:base-x base-x #:base-y base-y
            #:nat-x nat-x #:nat-y nat-y
            #:third-x third-x #:third-y third-y
            #:enemy-x enemy-x #:enemy-y enemy-y
            #:townhalls (frame-perception-ally-ths step-fp)
            #:enemy-units enemy-units
            #:enemy-bldgs enemy-bldgs
            #:ally-combat-units (frame-perception-ally-combat-units step-fp)
            #:natural-blocked? #f
            #:live-obs? #t
            #:active-bases (max 1 active-th-cnt) ; physics: >=1 active base count
            #:frame frame
            #:rush-posterior 0.0 ; physics: 0.0 default rush posterior
            #:destroyed-th-pads recent-th-death-sites
            #:posture cur-tac-pos))
         (define fb-ex (exact->inexact (if (< active-th-cnt 2) nat-x third-x))) ; physics: 1st expand -> nat, else third
         (define fb-ey (exact->inexact (if (< active-th-cnt 2) nat-y third-y))) ; physics: 1st expand -> nat, else third
         (define fb-dead-cd?
           (and (not px0)
                (>= active-th-cnt 2) ; physics: outer expansion (>=3rd base)
                (ormap (lambda (v)
                         (and (vector? v)
                              (<= (fast-dist2d fb-ex fb-ey (vector-ref v 0) (vector-ref v 1)) 7.0) ; physics: <=7.0t same pad
                              (>= frame (vector-ref v 2))
                              (< (- frame (vector-ref v 2)) 2688))) ; pro-data: 2688f (120.0s) destroyed-TownHall cooldown
                       recent-th-death-sites)))
         (unless fb-dead-cd?
           (define ex (exact->inexact (or px0 fb-ex)))
           (define ey (exact->inexact (or py0 fb-ey)))
           (define bw (pick-builder-worker ex ey #f))
           (when bw
             (dispatch-build-or-walk-to-reveal! ord 'expand sym bw 0 ex ey #f)))] ; physics: 0 point-target sentinel

        [(build)
         (cond
           [(memq sym '(refinery assimilator extractor))
            (define g (pick-open-geyser))
            (when g
              (define gid (hash-ref g 'id 0)) ; physics: 0 null tag
              (define gx (exact->inexact (hash-ref g 'x base-x)))
              (define gy (exact->inexact (hash-ref g 'y base-y)))
              (define bw (pick-builder-worker gx gy #f))
              (when bw
                (dispatch-build-or-walk-to-reveal! ord 'build sym bw gid gx gy #f)))]
           [else
            (define unowned-unpowered-outer-hint?
              (and (eq? race 'Protoss)
                   (memq sym '(photon-cannon shield-battery))
                   (pair? hint) (real? (car hint)) (real? (cdr hint))
                   (> (fast-dist2d (exact->inexact (car hint)) (exact->inexact (cdr hint)) base-x base-y) 20.0) ; physics: >20.0t non-Main hint
                   (not (ally-or-walking-struct-near? (exact->inexact (car hint)) (exact->inexact (cdr hint)) '(nexus) 12.0)) ; physics: <=12.0t owned/in-progress Nexus
                   (not (ready-pylon-near-outer? (exact->inexact (car hint)) (exact->inexact (cdr hint))))))
            (define clean-hint (if unowned-unpowered-outer-hint? #f hint))
            (define outer-tgt-pt
              (cond
                [(and (pair? clean-hint) (real? (car clean-hint)) (real? (cdr clean-hint))
                      (> (fast-dist2d (exact->inexact (car clean-hint)) (exact->inexact (cdr clean-hint)) base-x base-y) 20.0)) ; physics: >20.0t outer TH hint
                 (cons (exact->inexact (car clean-hint)) (exact->inexact (cdr clean-hint)))]
                [(not (memq pdir '(proxy main in-main-safe natural-wall)))
                 (find-unprotected-outer-th-pt sym)]
                [else #f]))
            (define rewiring-outer-pylon?
              (and (eq? race 'Protoss)
                   (memq sym '(photon-cannon shield-battery))
                   outer-tgt-pt
                   (not (ready-pylon-near-outer? (car outer-tgt-pt) (cdr outer-tgt-pt)))))
            (define-values (eff-ord eff-sym eff-hint skip-unpow-outer?)
              (if rewiring-outer-pylon?
                  (if (ally-or-walking-struct-near? (car outer-tgt-pt) (cdr outer-tgt-pt) '(pylon) 9.5) ; physics: 9.5t in-progress outer Pylon
                      (values ord sym clean-hint #t)
                      (values (struct-copy m2:macro-order ord [sym 'pylon]) 'pylon outer-tgt-pt #f))
                  (values ord sym clean-hint #f)))
            (unless skip-unpow-outer?
              (define eff-pdir
                (if (and (eq? pdir 'proxy) (not (cheese-mode-active? rt)))
                    'auto
                    pdir))
              (define raw-xy (resolve-structure-xy eff-sym eff-pdir eff-hint))
              (define snapped-away-from-outer?
                (and rewiring-outer-pylon?
                     outer-tgt-pt
                     (> (fast-dist2d (car raw-xy) (cdr raw-xy) (car outer-tgt-pt) (cdr outer-tgt-pt)) 11.0))) ; physics: >11.0t snapped back to Main under siege
              (define-values (fin-ord fin-sym xy)
                (if snapped-away-from-outer?
                    (values ord sym (resolve-structure-xy sym 'in-main-safe #f))
                    (values eff-ord eff-sym raw-xy)))
              (define is-proxy? (eq? eff-pdir 'proxy))
              (define bw (pick-builder-worker (car xy) (cdr xy) is-proxy?))
              (when bw
                (dispatch-build-or-walk-to-reveal! fin-ord 'build fin-sym bw 0 (car xy) (cdr xy) is-proxy?)))])] ; physics: 0 point-target sentinel

        [(addon)
         (define parent-sym
           (case sym
             [(barracks-techlab barracks-tech-lab barracks-reactor) 'barracks]
             [(factory-techlab factory-tech-lab factory-reactor) 'factory]
             [(starport-techlab starport-tech-lab starport-reactor) 'starport]
             [else 'barracks]))
         (define (stranded-noncheese-proxy-fac? b)
           (define fbx (exact->inexact (hash-ref b 'x base-x)))
           (define fby (exact->inexact (hash-ref b 'y base-y)))
           (and (not active-cheese-hold?)
                (not (eq? (and m-out (m2:macro-step-output-posture m-out)) 'cheese-commit))
                (> (fast-dist2d fbx fby base-x base-y) 40.0) ; physics: >40.0t stranded forward proxy facility
                (not (for/or ([th (in-list ally-bldgs)] #:when (hash? th))
                       (and (not (eq? (hash-ref th 'flying? #f) #t))
                            (not (eq? (hash-ref th 'is-flying #f) #t))
                            (memq (fast-canonical-structure-sym (unit-type-sym th))
                                  '(command-center orbital-command planetary-fortress))
                            (<= (fast-dist2d fbx fby
                                             (exact->inexact (hash-ref th 'x -9999.0))
                                             (exact->inexact (hash-ref th 'y -9999.0)))
                                22.0)))))) ; physics: 0 allied TownHalls within 22.0t
         (define clear-parents
           (pick-producer-bldgs
            1 ; physics: 1 addon parent facility
            (lambda (b)
              (and (eq? (fast-canonical-structure-sym (unit-type-sym b)) parent-sym)
                   (zero? (bldg-order-cnt b))
                   (not (terran-fac-addon-kind b))
                   (not (stranded-noncheese-proxy-fac? b))
                   (or (not map-grids)
                       (placement:terran-addon-pad-clear?
                        (hash-ref b 'x base-x)
                        (hash-ref b 'y base-y)
                        obs))))))
         (cond
           [(pair? clear-parents)
            (define p0 (car clear-parents))
            (define pid (hash-ref p0 'id 0)) ; physics: 0 null tag
            (define bx (exact->inexact (hash-ref p0 'x base-x)))
            (define by (exact->inexact (hash-ref p0 'y base-y)))
            (define icmds
              (fp2:macro-order->intent-cmds ord (list pid) #:target-xy (cons bx by)))
            (when (pair? icmds)
              (define prio (fp2:intent-cmd-priority (car icmds)))
              (set! macro-cam-bids
                    (cons (fp2:make-camera-bid #:region-id 'base-build
                                               #:focus-x bx
                                               #:focus-y by
                                               #:salience (if (= prio 0) 0.98 0.80) ; governor-param: P0/P1 build camera salience
                                               #:urgent-crisis? (= prio 0) ; governor-param: P0 crisis flag
                                               #:min-dwell-loops (if (= prio 0) 12 32)) ; pro-data: 12f emergency / 32f routine dwell
                          macro-cam-bids))
              (set! macro-intents (append (reverse icmds) macro-intents)))]
           [else
            ;; All naked facilities of `parent-sym` have blocked East (+2.5, -0.5) addon pads ->
            ;; forbid relocation lifts under home siege (<26t), when any same-family facility is
            ;; already airborne/in-transit, or when Barracks grounded count would fall below max(1, total-rax - 1).
            (define addon-posture (and m-out (m2:macro-step-output-posture m-out)))
            (define addon-defend-rush?
              (or (memq addon-posture '(defend-rush defend-worker-rush))
                  wr-latched-now?
                  (eq? (live-bot-runtime-posture rt) 'defend-rush)))
            (define (bldg-airborne-or-pending? b)
              (define bid0 (hash-ref b 'id 0)) ; physics: 0 null tag
              (or (memv bid0 pending-terran-lift-bids)
                  (eq? (hash-ref b 'in-transit? #f) #t)
                  (eq? (hash-ref b 'flying? #f) #t)
                  (eq? (hash-ref b 'is-flying #f) #t)
                  (memq (unit-type-sym b) '(barracks-flying factory-flying starport-flying))))
            (define same-fam-airborne?
              (for/or ([b (in-list ally-bldgs)] #:when (hash? b))
                (and (> (hash-ref b 'id 0) 0)
                     (eq? (fast-canonical-structure-sym (unit-type-sym b)) parent-sym)
                     (bldg-airborne-or-pending? b))))
            (define-values (total-ready-rax-cnt grounded-rax-cnt)
              (for/fold ([tot 0] [gnd 0]) ([b (in-list ally-bldgs)] #:when (hash? b))
                (define bid0 (hash-ref b 'id 0)) ; physics: 0 null tag
                (if (and (> bid0 0) ; physics: positive building tag
                         (bldg-ready? b)
                         (eq? (fast-canonical-structure-sym (unit-type-sym b)) 'barracks))
                    (values (+ tot 1) (if (bldg-airborne-or-pending? b) gnd (+ gnd 1)))
                    (values tot gnd))))
            (define forbid-addon-lift?
              (or (fp-enemy-near-th-26? step-fp) ; physics: forbid addon lifts while home is under <=26t combat siege
                  same-fam-airborne? ; physics: at most 1 airborne facility per production family
                  (and (eq? parent-sym 'barracks)
                       (or (<= grounded-rax-cnt 1) ; physics: never lift last ready grounded Barracks
                           (< (- grounded-rax-cnt 1) (max 1 (- total-ready-rax-cnt 1))) ; pro-data: always keep >=max(1, total-rax - 1) grounded
                           addon-defend-rush?))))
            (define saved-res-addon step-reserved-pts)
            (define new-xy
              (and (not forbid-addon-lift?)
                   (resolve-safe-home-terran-land-xy parent-sym #:require-addon? #t)))
            (define blocked-parents
              (if new-xy
                  (pick-producer-bldgs
                   1 ; physics: 1 blocked facility to relocate
                   (lambda (b)
                     (define b-id (hash-ref b 'id 0)) ; physics: 0 null tag
                     (define bx0 (exact->inexact (hash-ref b 'x base-x)))
                     (define by0 (exact->inexact (hash-ref b 'y base-y)))
                     (and (eq? (fast-canonical-structure-sym (unit-type-sym b)) parent-sym)
                          (zero? (bldg-order-cnt b))
                          (not (terran-fac-addon-kind b))
                          (not (stranded-noncheese-proxy-fac? b))
                          (terran-lift-ready? b-id)
                          (> (fast-dist2d bx0 by0 (car new-xy) (cdr new-xy)) 2.0)))) ; physics: >2.0t distinct landing site
                  '()))
            (when (and new-xy (null? blocked-parents))
              (set! step-reserved-pts saved-res-addon))
            (when (pair? blocked-parents)
              (define bp0 (car blocked-parents))
              (define bpid (hash-ref bp0 'id 0)) ; physics: 0 null tag
              (define bpx (exact->inexact (hash-ref bp0 'x base-x)))
              (define bpy (exact->inexact (hash-ref bp0 'y base-y)))
              (set! pending-terran-lift-bids (cons bpid pending-terran-lift-bids))
              (hash-set! (rt-addon-swap-state rt) bpid new-xy)
              (hash-set! (rt-addon-swap-state rt) (cons 'land-assign-f bpid) frame)
              (set! macro-intents
                    (cons (fp2:make-intent-cmd
                           #:source 'macro-swap-addon
                           #:priority 1 ; governor-param: P1 relocate pad-blocked facility
                           #:squad-or-group-id 'base-build
                           #:unit-tags (list bpid)
                           #:ability-id 3679 ; physics: AbilityId.LIFT = 3679
                           #:target-kind 'none
                           #:target-x bpx
                           #:target-y bpy)
                          macro-intents)))])]

        [(swap-addon)
         (define want-akind
           (if (memq sym '(barracks-reactor factory-reactor starport-reactor reactor))
               'reactor
               'techlab))
         (define recip-sym
           (cond
             [(memq slot '(barracks barracks-reactor barracks-techlab)) 'barracks]
             [(memq slot '(factory factory-reactor factory-techlab)) 'factory]
             [(memq slot '(starport starport-reactor starport-techlab)) 'starport]
             [(memq sym '(barracks-techlab barracks-tech-lab barracks-reactor)) 'barracks]
             [(memq sym '(starport-techlab starport-tech-lab starport-reactor)) 'starport]
             [else 'factory]))
         (define (swap-bldg-airborne? b)
           (define bid0 (hash-ref b 'id 0)) ; physics: 0 null tag
           (or (memv bid0 pending-terran-lift-bids)
               (eq? (hash-ref b 'in-transit? #f) #t)
               (eq? (hash-ref b 'flying? #f) #t)
               (eq? (hash-ref b 'is-flying #f) #t)
               (memq (unit-type-sym b) '(barracks-flying factory-flying starport-flying))))
         (define (swap-fam-airborne? fam)
           (for/or ([b (in-list ally-bldgs)] #:when (hash? b))
             (and (> (hash-ref b 'id 0) 0)
                  (eq? (fast-canonical-structure-sym (unit-type-sym b)) fam)
                  (swap-bldg-airborne? b))))
         (define swap-rax-floor-blocked?
           (let-values ([(tot gnd)
                         (for/fold ([t 0] [g 0]) ([b (in-list ally-bldgs)] #:when (hash? b))
                           (if (and (> (hash-ref b 'id 0) 0) (bldg-ready? b)
                                    (eq? (fast-canonical-structure-sym (unit-type-sym b)) 'barracks))
                               (values (+ t 1) (if (swap-bldg-airborne? b) g (+ g 1)))
                               (values t g)))])
             (or (<= gnd 1) (< (- gnd 1) (max 1 (- tot 1)))))) ; pro-data: keep >=max(1, total-rax - 1) Barracks grounded
         (define swap-home-safe? (not (fp-enemy-near-th-26? step-fp))) ; physics: forbid swap lifts under <=26t home siege
         (define recips
           (if (and swap-home-safe?
                    (not (swap-fam-airborne? recip-sym))
                    (or (not (eq? recip-sym 'barracks)) (not swap-rax-floor-blocked?)))
               (pick-producer-bldgs
                1 ; physics: 1 naked recipient facility
                (lambda (b)
                  (and (eq? (fast-canonical-structure-sym (unit-type-sym b)) recip-sym)
                       (zero? (bldg-order-cnt b))
                       (not (terran-fac-addon-kind b)))))
               '()))
         (define donors
           (if (pair? recips)
               (pick-producer-bldgs
                1 ; physics: 1 idle addon donor facility
                (lambda (b)
                  (define cs (fast-canonical-structure-sym (unit-type-sym b)))
                  (define ak (terran-fac-addon-kind b))
                  (and (memq cs '(barracks factory starport))
                       (not (eq? cs recip-sym))
                       (not (swap-fam-airborne? cs))
                       (or (not (eq? cs 'barracks)) (not swap-rax-floor-blocked?))
                       (zero? (bldg-order-cnt b))
                       ak
                       (eq? (car ak) want-akind)
                       (or (not (cdr ak)) (zero? (bldg-order-cnt (cdr ak)))))))
               '()))
         (cond
           [(and (pair? recips) (pair? donors))
            (define r0 (car recips))
            (define d0 (car donors))
            (define rid (hash-ref r0 'id 0)) ; physics: 0 null tag
            (define did (hash-ref d0 'id 0)) ; physics: 0 null tag
            (define dx (exact->inexact (hash-ref d0 'x base-x)))
            (define dy (exact->inexact (hash-ref d0 'y base-y)))
            (define d-csym (fast-canonical-structure-sym (unit-type-sym d0)))
            (define donor-new-xy
              (or (resolve-safe-home-terran-land-xy d-csym #:require-addon? #f)
                  (cons base-x base-y)))
            (set! pending-terran-lift-bids (list* rid did pending-terran-lift-bids))
            (set! step-reserved-pts (cons (cons dx dy) step-reserved-pts))
            (define swap-st (rt-addon-swap-state rt))
            (hash-set! swap-st rid (cons dx dy))
            (hash-set! swap-st (cons 'land-assign-f rid) frame)
            (hash-set! swap-st (cons 'wait-lift rid) did)
            (hash-set! swap-st did donor-new-xy)
            (hash-set! swap-st (cons 'land-assign-f did) frame)
            (hash-set! (rt-door-state rt) 'win-swapped-addons
                       (add1 (hash-ref (rt-door-state rt) 'win-swapped-addons 0))) ; physics: +1 addon swap counter
            (set! macro-intents
                  (cons (fp2:make-intent-cmd
                         #:source 'macro-train
                         #:priority 1 ; governor-param: P1 lift recipient + donor for addon swap
                         #:squad-or-group-id 'cg-macro-prod
                         #:unit-tags (list rid did)
                         #:ability-id 3679 ; physics: AbilityId.LIFT = 3679
                         #:target-kind 'none
                         #:target-x dx
                         #:target-y dy)
                        macro-intents))]
           ;; W45-M3: Clean Reactor->TechLab lift-and-rebuild when an idle excess Reactor-Starport
           ;; or Factory has bare-slot=0, home is safe, and no same-family facility is airborne.
           [(and swap-home-safe?
                 (eq? want-akind 'techlab)
                 (memq recip-sym '(starport factory))
                 (null? recips)
                 (not (swap-fam-airborne? recip-sym)))
            (define saved-res-conv step-reserved-pts)
            (define conv-xy (resolve-safe-home-terran-land-xy recip-sym #:require-addon? #t))
            (define react-facs
              (if conv-xy
                  (pick-producer-bldgs
                   1 ; physics: 1 idle excess Reactor facility to detach and rebuild TechLab
                   (lambda (b)
                     (define bid0 (hash-ref b 'id 0)) ; physics: 0 null tag
                     (define bx0 (exact->inexact (hash-ref b 'x base-x)))
                     (define by0 (exact->inexact (hash-ref b 'y base-y)))
                     (define ak (terran-fac-addon-kind b))
                     (and (eq? (fast-canonical-structure-sym (unit-type-sym b)) recip-sym)
                          (zero? (bldg-order-cnt b))
                          ak
                          (eq? (car ak) 'reactor)
                          (terran-lift-ready? bid0)
                          (> (fast-dist2d bx0 by0 (car conv-xy) (cdr conv-xy)) 2.0)))) ; physics: >2.0t clear of old Reactor
                  '()))
            (when (and conv-xy (null? react-facs))
              (set! step-reserved-pts saved-res-conv))
            (when (pair? react-facs)
              (define rf0 (car react-facs))
              (define rfid (hash-ref rf0 'id 0)) ; physics: 0 null tag
              (define rfx (exact->inexact (hash-ref rf0 'x base-x)))
              (define rfy (exact->inexact (hash-ref rf0 'y base-y)))
              (set! pending-terran-lift-bids (cons rfid pending-terran-lift-bids))
              (hash-set! (rt-addon-swap-state rt) rfid conv-xy)
              (hash-set! (rt-addon-swap-state rt) (cons 'land-assign-f rfid) frame)
              (hash-set! (rt-door-state rt) 'win-swapped-addons
                         (add1 (hash-ref (rt-door-state rt) 'win-swapped-addons 0))) ; physics: +1 addon conversion counter
              (set! macro-intents
                    (cons (fp2:make-intent-cmd
                           #:source 'macro-swap-addon
                           #:priority 1 ; governor-param: P1 lift excess Reactor Starport/Factory onto TechLab pad
                           #:squad-or-group-id 'base-build
                           #:unit-tags (list rfid)
                           #:ability-id 3679 ; physics: AbilityId.LIFT = 3679
                           #:target-kind 'none
                           #:target-x rfx
                           #:target-y rfy)
                          macro-intents)))])]

        [(morph-bldg)
         (define parent-sym
           (case sym
             [(orbital-command planetary-fortress) 'command-center]
             [(lair) 'hatchery]
             [(hive) 'lair]
             [(greater-spire) 'spire]
             [(warp-gate warpgate) 'gateway]
             [else 'command-center]))
         (define hint-pt?
           (and (pair? hint) (real? (car hint)) (real? (cdr hint))))
         (define hx0 (if hint-pt? (exact->inexact (car hint)) base-x))
         (define hy0 (if hint-pt? (exact->inexact (cdr hint)) base-y))
         (define (eligible-pf-outer-cc? b)
           (define bid (hash-ref b 'id 0)) ; physics: 0 null tag
           (define bx (exact->inexact (hash-ref b 'x base-x)))
           (define by (exact->inexact (hash-ref b 'y base-y)))
           (and (> (fast-dist2d bx by base-x base-y) 18.0) ; physics: >18.0t excludes Main & in-main-safe float CCs
                (not (for/or ([th (in-list ally-bldgs)] #:when (and (hash? th) (not (= (hash-ref th 'id 0) bid))))
                       (and (not (eq? (hash-ref th 'flying? #f) #t))
                            (not (eq? (hash-ref th 'is-flying #f) #t))
                            (memq (fast-canonical-structure-sym (unit-type-sym th))
                                  '(command-center orbital-command planetary-fortress))
                            (<= (fast-dist2d bx by
                                             (exact->inexact (hash-ref th 'x -9999.0))
                                             (exact->inexact (hash-ref th 'y -9999.0)))
                                14.0)))))) ; physics: <=14.0t excludes off-pad macro CCs built beside an existing TH
         (define pf-hint-has-exact-cc?
           (and (eq? sym 'planetary-fortress)
                hint-pt?
                (for/or ([b (in-list ally-bldgs)] #:when (hash? b))
                  (and (bldg-ready? b)
                       (eq? (fast-canonical-structure-sym (unit-type-sym b)) 'command-center)
                       (zero? (bldg-order-cnt b))
                       (eligible-pf-outer-cc? b)
                       (<= (fast-dist2d hx0 hy0
                                        (exact->inexact (hash-ref b 'x base-x))
                                        (exact->inexact (hash-ref b 'y base-y)))
                           10.0))))) ; physics: <=10.0t exact hinted outer CC match
         (define morph-rank-fn
           (cond
             [(eq? sym 'planetary-fortress)
              (lambda (b)
                (define bx (exact->inexact (hash-ref b 'x base-x)))
                (define by (exact->inexact (hash-ref b 'y base-y)))
                (if hint-pt?
                    (fast-dist2d hx0 hy0 bx by) ; physics: nearest bare outer CC to pf-hint-xy first
                    (- (fast-dist2d base-x base-y bx by))))] ; physics: furthest bare outer CC from Main first
             [(memq sym '(orbital-command lair hive greater-spire))
              (lambda (b)
                (define bx (exact->inexact (hash-ref b 'x base-x)))
                (define by (exact->inexact (hash-ref b 'y base-y)))
                (if hint-pt?
                    (fast-dist2d hx0 hy0 bx by)
                    (fast-dist2d base-x base-y bx by)))] ; physics: nearest inner CC/Hatchery/Lair to Main first
             [else #f]))
         (define parents
           (pick-producer-bldgs
            cnt
            (lambda (b)
              (and (eq? (fast-canonical-structure-sym (unit-type-sym b)) parent-sym)
                   (zero? (bldg-order-cnt b))
                   (or (not (eq? sym 'planetary-fortress))
                       (and (eligible-pf-outer-cc? b)
                            (or (not pf-hint-has-exact-cc?)
                                (<= (fast-dist2d hx0 hy0
                                                 (exact->inexact (hash-ref b 'x base-x))
                                                 (exact->inexact (hash-ref b 'y base-y)))
                                    10.0)))))) ; physics: hold PF morph for hinted outer CC instead of inner CC
            morph-rank-fn))
         (when (pair? parents)
           (define p0 (car parents))
           (define icmds
             (fp2:macro-order->intent-cmds
              ord
              (map (lambda (b) (hash-ref b 'id 0)) parents)
              #:target-xy (cons (exact->inexact (hash-ref p0 'x base-x))
                                (exact->inexact (hash-ref p0 'y base-y)))))
           (set! macro-intents (append (reverse icmds) macro-intents)))]

        [(morph-unit-batch)
         (define-values (parent-sym per-out)
           (case sym
             [(archon)             (values 'high-templar 2)] ; physics: 2 Templars per Archon
             [(ravager)            (values 'roach 1)] ; physics: 1 Roach per Ravager
             [(baneling)           (values 'zergling 1)] ; physics: 1 Zergling per Baneling
             [(lurker)             (values 'hydralisk 1)] ; physics: 1 Hydralisk per Lurker
             [(brood-lord)         (values 'corruptor 1)] ; physics: 1 Corruptor per Brood Lord
             [(overseer overlord-transport) (values 'overlord 1)] ; physics: 1 Overlord per Overseer/Dropperlord
             [else                 (values 'zergling 1)])) ; physics: 1 parent unit fallback
         (define non-combat-morph? (memq sym '(overseer overlord-transport)))
         (define (morph-cand-bound-or-onscreen? u)
           (define uid (hash-ref u 'id 0)) ; physics: 0 null tag
           (or (set-member? bound-cg09-tags uid)
               (fp2:in-fairplay-viewport?
                eff-cam-x eff-cam-y
                (exact->inexact (hash-ref u 'x base-x))
                (exact->inexact (hash-ref u 'y base-y)))))
         (define psi-storm-researched?
           (if (set? researched-upgs)
               (or (set-member? researched-upgs 'psi-storm)
                   (set-member? researched-upgs 'psi-storm-tech))
               (and (list? researched-upgs)
                    (or (memq 'psi-storm researched-upgs)
                        (memq 'psi-storm-tech researched-upgs))
                    #t)))
         (define psi-storm-ready-or-soon?
           (or psi-storm-researched?
               (for/or ([b (in-list non-tumor-ally-bldgs)] #:when (hash? b))
                 (and (memq (fast-canonical-structure-sym (unit-type-sym b)) '(templar-archive templar-archives))
                      (memv 1126 (extract-record-order-aids b)) ; sc2-constant: 1126 = RESEARCH_PSISTORM
                      (<= (bldg-first-order-rem-sec b 79.0) 20.0))))) ; sc2-constant: 79.0s PsiStorm research; <=20.0s ETA protects >=50e HTs
         (define (ht-low-hp-survival-emerg? u)
           (define uhp (exact->inexact (safe-finite-real (hash-ref u 'hp (hash-ref u 'health 40.0)) 40.0))) ; sc2-constant: 40 HT max HP
           (define raw-mhp (exact->inexact (safe-finite-real (hash-ref u 'max-hp (hash-ref u 'health-max (hash-ref u 'max-health 40.0))) 40.0)))
           (< (/ uhp (if (> raw-mhp 0.0) raw-mhp 40.0)) 0.40)) ; governor-param: <40% HP emergency Archon merge survival
         (define raw-cands
           (filter (lambda (u)
                     (define uid (hash-ref u 'id 0)) ; physics: 0 null tag
                     (define ut-sym (fast-canonical-unit-sym (unit-type-sym u)))
                     (define ht-emerg? (and (eq? sym 'archon) (eq? ut-sym 'high-templar) (ht-low-hp-survival-emerg? u)))
                     (and (> uid 0) ; physics: positive unit tag
                          (not (set-member? claimed-producers uid))
                          (if (eq? sym 'archon)
                              (or (eq? ut-sym 'dark-templar)
                                  (and (eq? ut-sym 'high-templar)
                                       (or (not psi-storm-ready-or-soon?)
                                           ht-emerg?
                                           (< (safe-finite-real (hash-ref u 'energy 0.0) 0.0) 50.0)))) ; pro-data: never merge HT >=50.0e with Storm ready/<=20s unless <40% HP
                              (eq? ut-sym parent-sym))
                          (or non-combat-morph?
                              ht-emerg?
                              (let ([ux (exact->inexact (hash-ref u 'x base-x))]
                                    [uy (exact->inexact (hash-ref u 'y base-y))])
                                (not (ormap (lambda (e)
                                              (and (hash? e)
                                                   (combat-unit-record? e)
                                                   (<= (fast-dist2d ux uy
                                                                    (exact->inexact (hash-ref e 'x 9999.0)) ; physics: 9999 sentinel
                                                                    (exact->inexact (hash-ref e 'y 9999.0))) ; physics: 9999 sentinel
                                                       12.0))) ; physics: 12.0t frontline combat exclusion so units never cocoon mid-fight
                                            enemy-units))))))
                   ally-units))
         ;; Prioritize units already bound in CG 0..9 or inside `(eff-cam-x, eff-cam-y)` first;
         ;; for Archon merges, tie-break by ascending energy so spellless Templars merge first.
         (define cands
           (sort raw-cands <
                 #:key (lambda (u)
                         (define uid (hash-ref u 'id 0)) ; physics: 0 null tag
                         (define loc-rank
                           (cond
                             [(set-member? bound-cg09-tags uid) 0.0] ; governor-param: CG 0..9 bound unit first
                             [(fp2:in-fairplay-viewport?
                               eff-cam-x eff-cam-y
                               (exact->inexact (hash-ref u 'x base-x))
                               (exact->inexact (hash-ref u 'y base-y)))
                              1.0] ; governor-param: on-screen unit second
                             [else 2.0])) ; governor-param: off-screen unbound unit last
                         (if (eq? sym 'archon)
                             (+ (* 1000.0 loc-rank)
                                (exact->inexact (safe-finite-real (hash-ref u 'energy 0.0) 0.0))) ; physics: 0.0 energy default
                             loc-rank))))
         (define avail-groups (quotient (length cands) per-out))
         (when (> avail-groups 0)
           (define chosen (take cands (* (min cnt avail-groups) per-out)))
           (for ([u (in-list chosen)]) (set-add! claimed-producers (hash-ref u 'id 0)))
           (define-values (admissible-chosen offscreen-unbound-chosen)
             (if (= per-out 1) ; physics: single-parent Zerg unit morph
                 (partition morph-cand-bound-or-onscreen? chosen)
                 (values chosen '())))
           (when (pair? admissible-chosen)
             (for ([u (in-list admissible-chosen)])
               (set-add! step-morphing-unit-tags (hash-ref u 'id 0))) ; physics: reserve morphing unit against same-step squad MOVE
             (define u0 (car admissible-chosen))
             (define icmds-adm
               (map (lambda (ic)
                      (struct-copy fp2:intent-cmd ic [priority (min 1 (fp2:intent-cmd-priority ic))])) ; governor-param: P1 morph preempts staging move
                    (fp2:macro-order->intent-cmds
                     ord
                     (map (lambda (u) (hash-ref u 'id 0)) admissible-chosen) ; physics: 0 null tag
                     #:target-xy (cons (exact->inexact (hash-ref u0 'x base-x))
                                       (exact->inexact (hash-ref u0 'y base-y))))))
             (set! macro-intents (append (reverse icmds-adm) macro-intents)))
           (define unbound-for-glance
             (if (= per-out 1)
                 offscreen-unbound-chosen
                 (filter (lambda (u) (not (morph-cand-bound-or-onscreen? u))) chosen)))
           (when (pair? offscreen-unbound-chosen)
             (define u1 (car offscreen-unbound-chosen))
             (define icmds-off
               (fp2:macro-order->intent-cmds
                ord
                (map (lambda (u) (hash-ref u 'id 0)) offscreen-unbound-chosen) ; physics: 0 null tag
                #:target-xy (cons (exact->inexact (hash-ref u1 'x base-x))
                                  (exact->inexact (hash-ref u1 'y base-y)))))
             (set! macro-intents (append (reverse icmds-off) macro-intents)))
           (when (and (pair? unbound-for-glance)
                      (not (ormap (lambda (cb) (eq? (fp2:camera-bid-region-id cb) 'unit-morph-glance))
                                  macro-cam-bids)))
             (define lead-u (car unbound-for-glance))
             (define lx (exact->inexact (hash-ref lead-u 'x nat-x)))
             (define ly (exact->inexact (hash-ref lead-u 'y nat-y)))
             (define cluster-us
               (filter (lambda (u)
                         (<= (fast-dist2d lx ly
                                          (exact->inexact (hash-ref u 'x lx))
                                          (exact->inexact (hash-ref u 'y ly)))
                             10.0)) ; physics: <=10.0t co-screen unit cluster radius
                       unbound-for-glance))
             (define n-cl (max 1 (length cluster-us))) ; physics: >=1 cluster denominator
             (define mcx (/ (for/sum ([u (in-list cluster-us)]) (exact->inexact (hash-ref u 'x lx))) n-cl))
             (define mcy (/ (for/sum ([u (in-list cluster-us)]) (exact->inexact (hash-ref u 'y ly))) n-cl))
             (set! macro-cam-bids
                   (cons (fp2:camera-bid 'unit-morph-glance mcx mcy 0.78 #f 8) ; governor-param: 0.78 salience / 8f morph glance
                         macro-cam-bids))))]

        [(warp-in-batch)
         (define wgs
           (pick-producer-bldgs
            cnt
            (lambda (b)
              (and (eq? (fast-canonical-structure-sym (unit-type-sym b)) 'warp-gate)
                   (zero? (bldg-order-cnt b))
                   (<= (exact->inexact (hash-ref b 'warp-cooldown (hash-ref b 'cooldown 0.0))) 0.0) ; physics: 0.0s ready WarpGate
                   (not (eq? (hash-ref b 'powered? #t) #f))))))
         (when (pair? wgs)
           (define ht-safe-warp? (eq? (fast-canonical-unit-sym sym) 'high-templar))
           (define cur-warp-cache-box (if ht-safe-warp? step-ht-warp-cache-box step-warp-cache-box))
           (define warp-st
             (or (unbox cur-warp-cache-box)
                 (let* ([obs-ps (let ([ps (hash-ref obs 'power-sources '())]) (if (list? ps) (filter hash? ps) '()))]
                        [power-sources
                         (if (pair? obs-ps)
                             obs-ps
                             (append
                              (filter-map (lambda (u)
                                            (and (hash? u)
                                                 (memq (unit-type-sym u) '(warp-prism-phasing warpprismphasing))
                                                 (if (hash-has-key? u 'radius) u (hash-set u 'radius 3.75)))) ; physics: 3.75t WarpPrismPhasing field
                                          ally-units)
                              (filter (lambda (b)
                                        (and (bldg-ready? b)
                                             (eq? (fast-canonical-structure-sym (unit-type-sym b)) 'pylon)))
                                      ally-bldgs)))])
                   (if (null? power-sources)
                       (let ([empty-v (vector 'empty)])
                         (set-box! cur-warp-cache-box empty-v)
                         empty-v)
                       (let* ([enemy-warp-recs
                               (for/fold ([acc '()])
                                         ([eu (in-list enemy-units)]
                                          #:when (and (hash? eu) (combat-unit-record? eu #t)
                                                      (real? (hash-ref eu 'x #f)) (real? (hash-ref eu 'y #f))))
                                 (define raw-es (unit-type-sym eu))
                                 (define esym (fast-canonical-unit-sym raw-es))
                                 (define siege14?
                                   (or (memq raw-es '(siege-tank-sieged lurker-mp-burrowed lurker-burrowed))
                                       (and (eq? (hash-ref eu 'sieged #f) #t) (memq esym '(siege-tank lurker)))))
                                 (define fly?
                                   (or (eq? (hash-ref eu 'flying? #f) #t)
                                       (eq? (hash-ref eu 'is-flying #f) #t)
                                       (memq esym '(phoenix void-ray oracle carrier tempest mothership
                                                    mutalisk corruptor brood-lord viper viking-fighter viking
                                                    banshee liberator liberator-ag raven battlecruiser medivac warp-prism))))
                                 (define cp (sc2-unit-total-cost-pair esym '(100 . 0))) ; physics: 100M fallback unit cost
                                 (define ev (max 50.0 (+ (exact->inexact (car cp)) (* 1.5 (exact->inexact (cdr cp)))))) ; physics: 1.5x gas combat weight
                                 (cons (vector (exact->inexact (hash-ref eu 'x 9999.0))
                                               (exact->inexact (hash-ref eu 'y 9999.0))
                                               ev (not fly?) siege14?)
                                       acc))]
                              [ally-warp-recs
                               (for/fold ([acc '()])
                                         ([au (in-list ally-units)]
                                          #:when (and (hash? au) (combat-unit-record? au #f)
                                                      (real? (hash-ref au 'x #f)) (real? (hash-ref au 'y #f))))
                                 (define asym (fast-canonical-unit-sym (unit-type-sym au)))
                                 (define cp (sc2-unit-total-cost-pair asym '(100 . 0))) ; physics: 100M fallback unit cost
                                 (define av (max 50.0 (+ (exact->inexact (car cp)) (* 1.5 (exact->inexact (cdr cp)))))) ; physics: 1.5x gas combat weight
                                 (cons (vector (exact->inexact (hash-ref au 'x base-x))
                                               (exact->inexact (hash-ref au 'y base-y))
                                               av)
                                       acc))]
                              [ally-by-tag-w (frame-perception-ally-by-tag step-fp)]
                              [rear-ht-ps?
                               (lambda (ps)
                                 (define px (exact->inexact (hash-ref ps 'x nat-x)))
                                 (define py (exact->inexact (hash-ref ps 'y nat-y)))
                                 (define raw-rad (exact->inexact (hash-ref ps 'radius 6.5))) ; physics: 6.5t Pylon / 3.75t Prism
                                 (define ps-tid (safe-nonneg-int (hash-ref ps 'tag (hash-ref ps 'id 0)) 0)) ; physics: 0 null tag
                                 (define ps-rec (and (> ps-tid 0) (hash? ally-by-tag-w) (hash-ref ally-by-tag-w ps-tid #f)))
                                 (define is-p?
                                   (or (memq (unit-type-sym ps) '(warp-prism-phasing warpprismphasing))
                                       (<= raw-rad 4.5) ; physics: 3.75t Prism power field
                                       (and (hash? ps-rec) (memq (unit-type-sym ps-rec) '(warp-prism-phasing warpprismphasing)))))
                                 (and (not is-p?)
                                      (or (<= (fast-dist2d px py base-x base-y) 20.0) ; physics: <=20.0t Main base Pylon
                                          (<= (fast-dist2d px py nat-x nat-y) 18.0)) ; physics: <=18.0t Natural base Pylon
                                      (for/and ([ev (in-list enemy-warp-recs)])
                                        (>= (fast-dist2d px py (vector-ref ev 0) (vector-ref ev 1)) 22.0))))] ; physics: >=22.0t enemy combat clearance
                              [any-rear-ht-ps? (and ht-safe-warp? (ormap rear-ht-ps? power-sources))]
                              [any-ps-near-vp?
                               (and (fp2:attention-feedback-fixation-ready? fb-pre)
                                    (for/or ([ps (in-list power-sources)])
                                      (and (or (not any-rear-ht-ps?) (rear-ht-ps? ps))
                                           (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y
                                                                      (exact->inexact (hash-ref ps 'x nat-x))
                                                                      (exact->inexact (hash-ref ps 'y nat-y))
                                                                      34.0 27.0))))]) ; physics: 22x15 inner viewport + 2*6.0t Pylon field reach
                         (vector 'init power-sources enemy-warp-recs ally-warp-recs ally-by-tag-w any-ps-near-vp?))))))
           (when (eq? (vector-ref warp-st 0) 'init)
             (define power-sources (vector-ref warp-st 1))
             (define enemy-warp-recs (vector-ref warp-st 2))
             (define ally-warp-recs (vector-ref warp-st 3))
             (define ally-by-tag-w (vector-ref warp-st 4))
             (define any-ps-near-vp? (vector-ref warp-st 5))
             (define (local-vals-14t qx qy)
               (values
                (for/sum ([av (in-list ally-warp-recs)])
                  (if (<= (fast-dist2d qx qy (vector-ref av 0) (vector-ref av 1)) 14.0) (vector-ref av 2) 0.0)) ; physics: 14.0t support radius
                (for/sum ([ev (in-list enemy-warp-recs)])
                  (if (<= (fast-dist2d qx qy (vector-ref ev 0) (vector-ref ev 1)) 14.0) (vector-ref ev 2) 0.0)))) ; physics: 14.0t threat radius
             (define warp-posture (and m-out (m2:macro-step-output-posture m-out)))
             (define (ps-meta ps px py raw-rad)
               (define-values (ps-av14 ps-ev14) (local-vals-14t px py))
               (define on-cam? (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y px py 22.0 15.0)) ; physics: strict 24x16 inner viewport margin
               (define ps-tid (safe-nonneg-int (hash-ref ps 'tag (hash-ref ps 'id 0)) 0)) ; physics: 0 null tag
               (define ps-rec (and (> ps-tid 0) (hash? ally-by-tag-w) (hash-ref ally-by-tag-w ps-tid #f)))
               (define is-prism?
                 (or (memq (unit-type-sym ps) '(warp-prism-phasing warpprismphasing))
                     (<= raw-rad 4.5) ; physics: 3.75t WarpPrismPhasing power field vs 6.5t Pylon
                     (and (hash? ps-rec) (memq (unit-type-sym ps-rec) '(warp-prism-phasing warpprismphasing)))))
               (define dist-home (fast-dist2d px py base-x base-y))
               (define dist-nat (fast-dist2d px py nat-x nat-y))
               (define is-fwd? (> dist-home 18.0)) ; physics: >18.0t outside Main base
               (define fwd-pylon-ok?
                 (and is-fwd?
                      (or (eq? warp-posture 'cheese-commit)
                          (<= dist-nat 18.0) ; physics: <=18.0t Natural base Pylon
                          (>= ps-av14 400.0)))) ; governor-param: >=400.0 allied combat escort within 14.0t
               (define unescorted-proxy-pen
                 (if (and (not is-prism?)
                          (not fwd-pylon-ok?)
                          (> dist-home 30.0) ; physics: >30.0t forward proxy Pylon outside home perimeter
                          (> (min-dist-to-own-th px py) 20.0)) ; physics: >20.0t outside any owned ready Nexus
                     4000.0 ; governor-param: +4000.0 unescorted post-proxy Pylon penalty
                     0.0)) ; physics: 0.0 safe home/Natural/Nexus or escorted Pylon
               (define flank-prism?
                 (and (not ht-safe-warp?)
                      is-prism? (> dist-home 32.0) (<= ps-ev14 ps-av14) ; physics: >32.0t forward flank Phasing Prism
                      (<= (fp2:attention-feedback-spm-rolling-60s fb-pre) 38.0))) ; pro-data: <=38.0 SPM headroom ceiling
               (define min-enemy-d
                 (for/fold ([md 99.0]) ([ev (in-list enemy-warp-recs)]) ; physics: 99.0t clear sentinel
                   (min md (fast-dist2d px py (vector-ref ev 0) (vector-ref ev 1)))))
               (define rear-ht-safe?
                 (and (not is-prism?)
                      (or (<= dist-home 20.0) (<= dist-nat 18.0)) ; physics: Main (<=20t) / Natural (<=18t) rear Pylon
                      (>= min-enemy-d 22.0))) ; physics: >=22.0t clear of enemy combat units for 50e HighTemplar spawn
               (define base-sc
                 (if ht-safe-warp?
                     (+ (if (> ps-ev14 ps-av14) 25000.0 0.0) ; governor-param: +25000.0 contested Pylon/Prism penalty
                        (cond
                          [rear-ht-safe?
                           (+ -40000.0 ; governor-param: safe rear Main/Natural Pylon strictly outranks frontline/Prisms
                              (if on-cam? 0.0 2000.0) ; governor-param: prefer co-screen rear Pylon when both >=22t clear
                              (if (<= dist-home 20.0) 0.0 300.0))] ; governor-param: Main rear tie-break ahead of Natural
                          [(and (not is-prism?) (>= min-enemy-d 22.0))
                           (+ -15000.0 (if on-cam? 0.0 2000.0))] ; governor-param: other >=22t uncamped Pylon ahead of frontline
                          [is-prism?
                           (+ 22000.0 (if on-cam? 0.0 5000.0))] ; governor-param: frontline Prism ranked behind safe rear Pylons
                          [else
                           (+ 18000.0 (- 2200.0 (* 100.0 (min 22.0 min-enemy-d))) (if on-cam? 0.0 5000.0))]) ; governor-param: frontline Pylon last
                        (* 0.01 dist-home)) ; governor-param: closer-to-Main tie-breaker
                     (+ (if (> ps-ev14 ps-av14) 25000.0 0.0) ; governor-param: +25000.0 contested Pylon/Prism penalty
                        (if (or on-cam? flank-prism?) 0.0 10000.0) ; governor-param: on-screen or uncontested flank Prism
                        (cond [flank-prism? -500.0]
                              [is-prism? 0.0]
                              [fwd-pylon-ok? 500.0]
                              [else (+ 1500.0 unescorted-proxy-pen)]) ; governor-param: flank Prism first, safe home/Nat ahead of proxy
                        (* 0.01 (fast-dist2d px py eff-cam-x eff-cam-y))))) ; governor-param: proximity tie-breaker
               (values on-cam? flank-prism? base-sc))
             (cond
               [(not any-ps-near-vp?)
                ;; Off-screen short-circuit: O(P) center selection for `'base-warp` camera bid (0 spoke points generated!)
                (define best-off
                  (argmin car
                          (for/list ([ps (in-list power-sources)])
                            (define px (exact->inexact (hash-ref ps 'x nat-x)))
                            (define py (exact->inexact (hash-ref ps 'y nat-y)))
                            (define raw-rad (exact->inexact (hash-ref ps 'radius 6.5))) ; physics: 6.5t Pylon / 3.75t Prism radius
                            (define-values (_on? flank-p? bsc) (ps-meta ps px py raw-rad))
                            (list bsc px py flank-p?))))
                (set! warp-st (vector 'offscreen (second best-off) (third best-off) (fourth best-off)))
                (set-box! cur-warp-cache-box warp-st)]
               [else
                (define (warp-pt-enemy-safe? wx wy)
                  (define in-killzone?
                    (for/or ([ev (in-list enemy-warp-recs)])
                      (define d (fast-dist2d wx wy (vector-ref ev 0) (vector-ref ev 1)))
                      (or (and (vector-ref ev 4) (<= d 14.0)) ; physics: 14.0t Sieged Tank / Burrowed Lurker range + splash
                          (and (vector-ref ev 3) (<= d 11.5))))) ; physics: 11.5t enemy ground combat warp-in danger zone
                  (or (not in-killzone?)
                      (let-values ([(av14 ev14) (local-vals-14t wx wy)])
                        (> av14 (* 1.35 ev14))))) ; governor-param: >1.35x local allied value supremacy override
                (define (valid-warp-pt? wx wy)
                  (and (point-clear-of-obstacles? wx wy 0.65) ; physics: 0.65t ground unit radius clearance
                       (grid-pos? pathing-ref-fn wx wy #t)
                       (grid-pos? placement-ref-fn wx wy #t)
                       (for/and ([rp (in-list step-reserved-pts)])
                         (> (fast-dist2d wx wy (car rp) (cdr rp)) 1.35)))) ; physics: >1.35t same-step warp/build spoke separation
                (define (score-ps-pool ps-pool)
                  (sort
                   (filter-map
                    (lambda (ps)
                      (define px (exact->inexact (hash-ref ps 'x nat-x)))
                      (define py (exact->inexact (hash-ref ps 'y nat-y)))
                      (define raw-rad (exact->inexact (hash-ref ps 'radius 6.5))) ; physics: 6.5t Pylon / 3.75t Prism radius
                      (define max-r (min 6.0 (max 2.5 raw-rad))) ; physics: <=6.0t safe interior of power field
                      (define-values (on-cam? flank-prism? bsc) (ps-meta ps px py raw-rad))
                      (and (or (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y px py 34.0 27.0) flank-prism?) ; physics: co-screen or flank Prism only
                           (let ([cand-pts
                                  (for*/list ([r (in-list '(2.2 3.4 4.6 5.7))] ; physics: concentric warp-in rings inside power field
                                              #:when (<= r max-r)
                                              [i (in-range 12)] ; physics: 12-spoke 30-degree ring lattice
                                              [ang (in-value (* 0.5236 (exact->inexact i)))] ; physics: pi/6 = 0.5236 rad spoke spacing
                                              [wx (in-value (+ px (* r (cos ang))))]
                                              [wy (in-value (+ py (* r (sin ang))))]
                                              #:when (and (valid-warp-pt? wx wy) (warp-pt-enemy-safe? wx wy)))
                                    (cons wx wy))])
                             (and (pair? cand-pts)
                                  (vector (- bsc (exact->inexact (min 48 (length cand-pts)))) px py on-cam? cand-pts flank-prism?)))))
                    ps-pool)
                   < #:key (lambda (v) (vector-ref v 0))))
                (define scored-ps (score-ps-pool power-sources))
                (define eff-scored-ps
                  (if (pair? scored-ps)
                      scored-ps
                      (filter-map
                       (lambda (ps)
                         (define px (exact->inexact (hash-ref ps 'x nat-x)))
                         (define py (exact->inexact (hash-ref ps 'y nat-y)))
                         (and (<= (fast-dist2d px py base-x base-y) 18.0) ; physics: <=18.0t emergency Main-base Pylon fallback
                              (let* ([raw-rad (exact->inexact (hash-ref ps 'radius 6.5))]
                                     [max-r (min 6.0 (max 2.5 raw-rad))]
                                     [fb-pts
                                      (sort
                                       (for*/list ([r (in-list '(2.2 3.4 4.6 5.7))] #:when (<= r max-r)
                                                   [i (in-range 12)]
                                                   [ang (in-value (* 0.5236 (exact->inexact i)))]
                                                   [wx (in-value (+ px (* r (cos ang))))]
                                                   [wy (in-value (+ py (* r (sin ang))))]
                                                   #:when (valid-warp-pt? wx wy))
                                         (cons wx wy))
                                       > #:key (lambda (pt)
                                                 (for/fold ([md 99.0]) ([ev (in-list enemy-warp-recs)])
                                                   (min md (fast-dist2d (car pt) (cdr pt) (vector-ref ev 0) (vector-ref ev 1))))))])
                                (and (pair? fb-pts)
                                     (vector 50000.0 px py (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y px py 22.0 15.0) fb-pts #f)))))
                       power-sources)))
                (set! warp-st (vector 'onscreen eff-scored-ps))
                (set-box! cur-warp-cache-box warp-st)]))
           (define total-ready-wgs
             (count (lambda (b)
                      (and (bldg-ready? b)
                           (eq? (fast-canonical-structure-sym (unit-type-sym b)) 'warp-gate)
                           (zero? (bldg-order-cnt b))
                           (<= (exact->inexact (hash-ref b 'warp-cooldown (hash-ref b 'cooldown 0.0))) 0.0) ; physics: 0.0s ready WarpGate
                           (not (eq? (hash-ref b 'powered? #t) #f))))
                    non-tumor-ally-bldgs))
           (define warp-surge-sal?
             (and (>= total-ready-wgs 3) ; governor-param: >=3 ready off-cooldown WarpGates
                  (>= avail-min-after-escrow 300))) ; pro-data: >=300M banked for multi-WarpGate warp cycle
           (case (vector-ref warp-st 0)
             [(offscreen)
              (define p0x (vector-ref warp-st 1))
              (define p0y (vector-ref warp-st 2))
              (define p0-flank? (vector-ref warp-st 3))
              (define warp-sal
                (cond [warp-surge-sal? 0.92] [p0-flank? 0.89] [else 0.78])) ; governor-param: 0.92 multi-WG bank surge vs 0.89 flank Prism vs 0.78 routine
              (unless (ormap (lambda (cb) (eq? (fp2:camera-bid-region-id cb) 'base-warp)) macro-cam-bids)
                (set! macro-cam-bids
                      (cons (fp2:camera-bid 'base-warp p0x p0y warp-sal #f 8) ; governor-param: 8f warp-in glance
                            macro-cam-bids)))
              (define icmds (fp2:macro-order->intent-cmds ord (map (lambda (b) (hash-ref b 'id 0)) wgs) #:target-xy (cons p0x p0y))) ; physics: 0 null tag
              (set! macro-intents (append (reverse icmds) macro-intents))]
             [(onscreen)
              (define active-ps (filter (lambda (v) (pair? (vector-ref v 4))) (vector-ref warp-st 1)))
              (when (pair? active-ps)
                (define ps0 (car active-ps))
                (define p0x (vector-ref ps0 1))
                (define p0y (vector-ref ps0 2))
                (define p0-on-cam? (vector-ref ps0 3))
                (define scr-cx (if p0-on-cam? eff-cam-x p0x))
                (define scr-cy (if p0-on-cam? eff-cam-y p0y))
                (define need-n (length wgs))
                (define pooled-rev
                  (for*/fold ([acc '()])
                             ([entry (in-list active-ps)]
                              [pt (in-list (vector-ref entry 4))]
                              #:break (>= (length acc) need-n))
                    (if (and (fp2:in-fairplay-viewport? scr-cx scr-cy (car pt) (cdr pt) 22.0 15.0) ; physics: strict 24x16 inner viewport margin
                             (for/and ([rp (in-list step-reserved-pts)]) (> (fast-dist2d (car pt) (cdr pt) (car rp) (cdr rp)) 1.35)) ; physics: >1.35t cross-cache clearance
                             (for/and ([prev (in-list acc)]) (> (fast-dist2d (car pt) (cdr pt) (car prev) (cdr prev)) 1.35))) ; physics: >1.35t spoke clearance
                        (cons pt acc)
                        acc)))
                (define valid-pts (let ([pts (reverse pooled-rev)]) (if (pair? pts) pts (vector-ref ps0 4))))
                (define use-wgs (take wgs (min need-n (length valid-pts))))
                (define wpts (take valid-pts (length use-wgs)))
                (set! step-reserved-pts (append wpts step-reserved-pts))
                (for ([ent (in-list (vector-ref warp-st 1))])
                  (vector-set! ent 4 (filter (lambda (pt) (for/and ([wp (in-list wpts)]) (> (fast-dist2d (car pt) (cdr pt) (car wp) (cdr wp)) 1.35))) (vector-ref ent 4))))
                (define p0-flank-prism? (vector-ref ps0 5))
                (define warp-sal-on
                  (cond [warp-surge-sal? 0.92] [p0-flank-prism? 0.89] [else 0.78])) ; governor-param: 0.92 multi-WG bank surge vs 0.89 flank Prism vs 0.78 routine
                (unless (or p0-on-cam? (ormap (lambda (cb) (eq? (fp2:camera-bid-region-id cb) 'base-warp)) macro-cam-bids))
                  (set! macro-cam-bids (cons (fp2:camera-bid 'base-warp p0x p0y warp-sal-on #f 8) macro-cam-bids)))
                (define icmds (fp2:macro-order->intent-cmds ord (map (lambda (b) (hash-ref b 'id 0)) use-wgs) #:target-xy (cons p0x p0y) #:warp-points wpts))
                (set! macro-intents (append (reverse icmds) macro-intents)))]))]

        [(research)
         (define r-slot
           (case slot
             [(barracks-techlab barracks-techlab-research) 'barracks-techlab]
             [(factory-techlab factory-techlab-research) 'factory-techlab]
             [(starport-techlab starport-techlab-research) 'starport-techlab]
             [else slot]))
         (define bays
           (pick-producer-bldgs
            1 ; physics: 1 research bay
            (lambda (b)
              (define cs
                (case (unit-type-sym b)
                  [(barracks-tech-lab) 'barracks-techlab]
                  [(factory-tech-lab) 'factory-techlab]
                  [(starport-tech-lab) 'starport-techlab]
                  [(lurker-den-mp) 'lurker-den]
                  [(robotics-support-bay) 'robotics-bay]
                  [(templar-archives) 'templar-archive]
                  [else (fast-canonical-structure-sym (unit-type-sym b))]))
              (and (eq? cs r-slot)
                   (zero? (bldg-order-cnt b))
                   (not (eq? (hash-ref b 'powered? #t) #f))))))
         (when (pair? bays)
           (define b0 (car bays))
           (define bid (hash-ref b0 'id 0)) ; physics: 0 null tag
           (define bx (exact->inexact (hash-ref b0 'x base-x)))
           (define by (exact->inexact (hash-ref b0 'y base-y)))
           (define icmds
             (fp2:macro-order->intent-cmds ord (list bid) #:target-xy (cons bx by)))
           (when (pair? icmds)
             (define r-aid (fp2:intent-cmd-ability-id (car icmds)))
             (set! pending-ledger-records
                   (cons (vector bid r-aid 'research sym 0 bx by) pending-ledger-records)) ; physics: 0 no-target sentinel
             (set! macro-intents (append (reverse icmds) macro-intents))))]

        [else
         ;; `'train-batch` (Larva, TownHalls, Barracks/Factory/Starport, Gateway/Robo/Stargate)
         (cond
           [(eq? slot 'larva)
            (define avail-l
              (filter (lambda (lt) (not (set-member? claimed-producers lt))) larva-tags))
            (define use-l
              (cond
                [(pair? avail-l)
                 (take avail-l (min cnt (length avail-l)))]
                ;; Synthetic unit-test fallback ONLY when `raw-obs` is not a live SC2 observation
                ;; (`mineral-harvesters` absent) AND `ally-units` omitted explicit larva records:
                [(and (null? larva-tags)
                      (eq? (hash-ref raw-obs 'mineral-harvesters RUNTIME-MISSING) RUNTIME-MISSING))
                 (map (lambda (b) (hash-ref b 'id 0))
                      (pick-producer-bldgs
                       cnt
                       (lambda (b)
                         (memq (fast-canonical-structure-sym (unit-type-sym b))
                               '(hatchery lair hive)))))]
                [else '()]))
            (for ([lt (in-list use-l)]) (set-add! claimed-producers lt))
            (when (pair? use-l)
              (define lu0
                (findf (lambda (lu) (= (hash-ref lu 'id 0) (car use-l))) sorted-larva-recs))
              (define l-xy
                (if lu0
                    (cons (exact->inexact (hash-ref lu0 'x base-x))
                          (exact->inexact (hash-ref lu0 'y base-y)))
                    (cons base-x base-y)))
              (define icmds
                (fp2:macro-order->intent-cmds ord use-l #:target-xy l-xy))
              (define egg-tcg (and (pair? icmds) (zerg-combat-egg-cg-slot sym)))
              (when (and egg-tcg (pair? bound-cg4-pts))
                (define cg4-ltags
                  (filter (lambda (lt)
                            (define lrec (findf (lambda (lu) (= (hash-ref lu 'id 0) lt)) sorted-larva-recs))
                            (and lrec
                                 (within-bound-cg4-hatch? (exact->inexact (hash-ref lrec 'x base-x))
                                                          (exact->inexact (hash-ref lrec 'y base-y)))))
                          use-l))
                (when (pair? cg4-ltags)
                  (set! pending-zerg-egg-binds
                        (cons (vector egg-tcg (fp2:intent-cmd-ability-id (car icmds)) cg4-ltags)
                              pending-zerg-egg-binds))))
              (set! macro-intents (append (reverse icmds) macro-intents)))]
           [else
            (define non-tl-terran-unit?
              (memq sym '(marine reaper hellion hellbat widow-mine medivac viking-fighter viking liberator)))
            (define req-tl-terran-unit?
              (let ([nd (lookup-sc2-tech-node sym)])
                (and nd
                     (ormap (lambda (p) (memq p '(barracks-techlab factory-techlab starport-techlab)))
                            (sc2-tech-node-prereqs nd)))))
            (define non-tl-rank-fn
              (and non-tl-terran-unit?
                   (lambda (b)
                     (define ak (terran-fac-addon-kind b))
                     (cond
                       [(and ak (eq? (car ak) 'reactor)) 0.0] ; governor-param: Reactor first for non-TechLab units
                       [(not ak) 1.0] ; governor-param: naked second
                       [(and ak (eq? (car ak) 'building)) 2.0] ; governor-param: addon-in-progress third
                       [else 3.0])))) ; governor-param: TechLab last (preserve for Marauder/Ghost/Tank/Raven/Thor)
            (define train-posture (and m-out (m2:macro-step-output-posture m-out)))
            (define prefer-home-fac? (not (eq? train-posture 'cheese-commit)))
            (define (proxy-fac-rank-pen b)
              (if (and prefer-home-fac?
                       (memq (fast-canonical-structure-sym (unit-type-sym b)) '(gateway barracks))
                       (> (min-dist-to-own-th (exact->inexact (hash-ref b 'x base-x))
                                              (exact->inexact (hash-ref b 'y base-y)))
                          30.0)) ; physics: >30.0t outside any owned ready TownHall marks stranded proxy facility
                  10.0 ; governor-param: +10.0 rank penalty ranks home Gateway/Barracks ahead of proxy facilities
                  0.0)) ; physics: 0.0 home/Natural/expansion facility
            (define train-fac-rank-fn
              (if (or non-tl-rank-fn prefer-home-fac?)
                  (lambda (b)
                    (+ (proxy-fac-rank-pen b)
                       (if non-tl-rank-fn (non-tl-rank-fn b) 0.0))) ; physics: 0.0 non-addon default
                  #f))
            (define facs
              (pick-producer-bldgs
               cnt
               (lambda (b)
                 (define cs (fast-canonical-structure-sym (unit-type-sym b)))
                 (define oc (bldg-order-cnt b))
                 (cond
                   [(memq slot '(townhall townhall-any))
                    (and (memq cs '(command-center orbital-command planetary-fortress hatchery lair hive nexus))
                         (zero? oc))]
                   [(memq slot '(barracks-reactor factory-reactor starport-reactor))
                    (define p-sym
                      (case slot
                        [(barracks-reactor) 'barracks]
                        [(factory-reactor) 'factory]
                        [else 'starport]))
                    (define ak (terran-fac-addon-kind b))
                    (and (eq? cs p-sym) ak (eq? (car ak) 'reactor) (< oc 2))] ; physics: Reactor 2-slot queue
                   [(memq slot '(barracks-techlab factory-techlab starport-techlab))
                    (define p-sym
                      (case slot
                        [(barracks-techlab) 'barracks]
                        [(factory-techlab) 'factory]
                        [else 'starport]))
                    (define ak (terran-fac-addon-kind b))
                    (and (eq? cs p-sym) ak (eq? (car ak) 'techlab) (zero? oc))]
                   [(memq slot '(barracks-naked factory-naked starport-naked))
                    (define p-sym
                      (case slot
                        [(barracks-naked) 'barracks]
                        [(factory-naked) 'factory]
                        [else 'starport]))
                    (and (eq? cs p-sym) (not (terran-fac-addon-kind b)) (zero? oc))]
                   [(memq slot '(barracks factory starport))
                    (define ak (terran-fac-addon-kind b))
                    (and (eq? cs slot)
                         (cond
                           [req-tl-terran-unit?
                            (and ak (eq? (car ak) 'techlab) (zero? oc))]
                           [(and ak (eq? (car ak) 'reactor))
                            (< oc 2)] ; physics: Reactor 2-slot queue
                           [else (zero? oc)]))]
                   [else
                    (and (eq? cs slot)
                         (zero? oc)
                         (not (eq? (hash-ref b 'powered? #t) #f)))]))
               train-fac-rank-fn))
            (when (pair? facs)
              (define f0 (car facs))
              (define icmds
                (fp2:macro-order->intent-cmds
                 ord
                 (map (lambda (b) (hash-ref b 'id 0)) facs)
                 #:target-xy (cons (exact->inexact (hash-ref f0 'x base-x))
                                   (exact->inexact (hash-ref f0 'y base-y)))))
              (set! macro-intents (append (reverse icmds) macro-intents)))])]))

    ;; Translate Macro Energy Ability Decisions (`m2:macro-step-output-ability-decisions`)
    (define ab-decs (m2:macro-step-output-ability-decisions m-out))
    (when (hash? ab-decs)
      (case race
        [(Terran)
         (define scan-scratch (rt-l2-scratch rt))
         (define prev-scan-f (hash-ref scan-scratch 'v2-last-proactive-scan-frame -9999)) ; pro-data: initial ready scan frame
         (define eff-prev-scan-f (if (< frame prev-scan-f) -9999 prev-scan-f)) ; physics: reset on replay/scenario rewind
         (define prev-adv-scan-f (hash-ref scan-scratch 'v2-last-advance-scan-frame -9999)) ; pro-data: initial ready advance scan frame
         (define eff-prev-adv-scan-f (if (< frame prev-adv-scan-f) -9999 prev-adv-scan-f)) ; physics: reset on replay/scenario rewind
         (define prev-na-scan-f (hash-ref scan-scratch 'v2-last-nuke-alert-scan-frame -9999)) ; pro-data: initial ready alert scan frame
         (define eff-prev-na-scan-f (if (< frame prev-na-scan-f) -9999 prev-na-scan-f)) ; physics: rewind-safe alert scan frame
         (define prev-creep-scan-f (hash-ref scan-scratch 'v2-last-creep-scan-frame -9999)) ; pro-data: initial ready creep-edge scan frame
         (define eff-prev-creep-scan-f (if (< frame prev-creep-scan-f) -9999 prev-creep-scan-f)) ; physics: rewind-safe creep-edge scan frame
         (define best-oc-100
           (for/fold ([best #f]) ([b (in-list ally-bldgs)]
                                  #:when (and (hash? b) (bldg-ready? b)
                                              (eq? (fast-canonical-structure-sym (unit-type-sym b)) 'orbital-command)
                                              (>= (exact->inexact (hash-ref b 'energy 0.0)) 100.0))) ; physics: 50e scan + 50e reserve
             (if (or (not best) (> (exact->inexact (hash-ref b 'energy 0.0)) (exact->inexact (hash-ref best 'energy 0.0))))
                 b best)))
         (define max-oc-en
           (for/fold ([me 0.0]) ([b (in-list ally-bldgs)]
                                 #:when (and (hash? b) (bldg-ready? b)
                                             (eq? (fast-canonical-structure-sym (unit-type-sym b)) 'orbital-command)))
             (flmax me (exact->inexact (hash-ref b 'energy 0.0)))))
         (define tvz-creep-edge-xy
           (and (eq? enemy-race 'Zerg)
                best-oc-100
                (>= (- frame eff-prev-creep-scan-f) 560) ; pro-data: >=25.0s (560f) TvZ creep-clear scan cadence
                (>= (- frame eff-prev-scan-f) 268) ; pro-data: >=12.0s min scan spacing
                (let ([c-us (frame-perception-ally-combat-units step-fp)])
                  (and (>= (length c-us) 4) ; pro-data: >=4 allied combat units ready to clear revealed creep tumors
                       (let* ([lead-u (argmin (lambda (u)
                                                (fast-dist2d enemy-x enemy-y
                                                             (exact->inexact (hash-ref u 'x base-x))
                                                             (exact->inexact (hash-ref u 'y base-y))))
                                              c-us)]
                              [fx (exact->inexact (hash-ref lead-u 'x base-x))]
                              [fy (exact->inexact (hash-ref lead-u 'y base-y))]
                              [det-near? (lambda (px py)
                                           (for/or ([d (in-list (frame-perception-ally-detectors step-fp))] #:when (hash? d))
                                             (<= (fast-dist2d px py
                                                              (exact->inexact (hash-ref d 'x -9999.0))
                                                              (exact->inexact (hash-ref d 'y -9999.0)))
                                                 9.0)))] ; physics: 9.0t Raven/detector already revealing creep
                              [etumor (findf (lambda (eb)
                                               (and (hash? eb)
                                                    (memq (unit-type-sym eb) '(creep-tumor creep-tumor-burrowed creep-tumor-queen))
                                                    (let ([ex (exact->inexact (hash-ref eb 'x -9999.0))]
                                                          [ey (exact->inexact (hash-ref eb 'y -9999.0))])
                                                      (and (<= (fast-dist2d fx fy ex ey) 14.0) ; physics: <=14.0t allied combat near creep tumor
                                                           (not (det-near? ex ey))))))
                                             (append enemy-bldgs enemy-units))])
                         (cond
                           [etumor
                            (cons (exact->inexact (hash-ref etumor 'x fx))
                                  (exact->inexact (hash-ref etumor 'y fy)))]
                           [else
                            (define cref (and (hash? map-grids) (placement:extract-simcity-creep-ref map-grids)))
                            (and cref
                                 (let ([ang0 (atan (- enemy-y fy) (- enemy-x fx))])
                                   (for*/or ([d (in-list '(4.0 6.5 9.0 11.5 13.5))] ; physics: <=14.0t creep edge search
                                             [da (in-list '(0.0 0.45 -0.45))])
                                     (define px (+ fx (* d (cos (+ ang0 da)))))
                                     (define py (+ fy (* d (sin (+ ang0 da)))))
                                     (and (placement:placement-in-playable-bounds? px py)
                                          (cref (exact-round px) (exact-round py))
                                          (not (det-near? px py))
                                          (cons (max 4.0 (+ fx (* (min 14.0 (+ d 2.5)) (cos (+ ang0 da)))))
                                                (max 4.0 (+ fy (* (min 14.0 (+ d 2.5)) (sin (+ ang0 da))))))))))]))))))
         (define raw-scan-dec (hash-ref ab-decs 'proactive-scan #f))
         (define scan-dec
           (cond
             [(and (terran-scanner-sweep-decision? raw-scan-dec)
                   (terran-scanner-sweep-decision-oc-tag raw-scan-dec))
              raw-scan-dec]
             [(and nuke-alert-active?
                   (null? active-nuke-pts)
                   (pair? non-tumor-ally-bldgs)
                   (>= (- frame eff-prev-na-scan-f) 320)) ; physics: 320f (14.3s) 1 fog-edge scan per Nuke alert calldown
              (define alert-oc
                (for/fold ([best #f]) ([b (in-list ally-bldgs)]
                                       #:when (and (hash? b) (bldg-ready? b)
                                                   (eq? (fast-canonical-structure-sym (unit-type-sym b)) 'orbital-command)
                                                   (>= (exact->inexact (hash-ref b 'energy 0.0)) 50.0))) ; physics: 50.0e Scanner Sweep cost
                  (if (or (not best) (> (exact->inexact (hash-ref b 'energy 0.0)) (exact->inexact (hash-ref best 'energy 0.0))))
                      b best)))
              (define fwd-b
                (and alert-oc
                     (argmin (lambda (b)
                               (fast-dist2d enemy-x enemy-y
                                            (exact->inexact (hash-ref b 'x base-x))
                                            (exact->inexact (hash-ref b 'y base-y))))
                             non-tumor-ally-bldgs)))
              (if (and alert-oc fwd-b)
                  (let* ([fx (exact->inexact (hash-ref fwd-b 'x base-x))]
                         [fy (exact->inexact (hash-ref fwd-b 'y base-y))]
                         [ang (atan (- enemy-y fy) (- enemy-x fx))]
                         [sx (max 4.0 (+ fx (* 7.5 (cos ang))))] ; physics: 7.5t fog-edge Ghost channel offset
                         [sy (max 4.0 (+ fy (* 7.5 (sin ang))))]) ; physics: 7.5t fog-edge Ghost channel offset
                    (terran-scanner-sweep-decision (hash-ref alert-oc 'id 0) sx sy 'nuke-alert-front-scan))
                  raw-scan-dec)]
             [(and tvz-creep-edge-xy best-oc-100)
              (terran-scanner-sweep-decision (hash-ref best-oc-100 'id 0)
                                             (car tvz-creep-edge-xy)
                                             (cdr tvz-creep-edge-xy)
                                             'tvz-creep-edge-scan)]
             [(and (>= frame 4816) ; pro-data: >=3:35 (4816f) midgame enemy tech scan window
                   (>= (- frame eff-prev-scan-f)
                       (if (and (< frame 9408) (< max-oc-en 125.0)) 1680 1008)) ; pro-data: 75s (<7:00 low-energy) vs 45s stale-tech scan cadence
                   (or (not b-owm)
                       (not (owm-scouted-enemy-main? b-owm))
                       (>= (owm-tech-posterior-entropy b-owm) 0.50) ; pro-data: >=0.50 unresolved enemy tech entropy
                       (>= (owm-stale-ring-pad-count b-owm frame #:own-base-pts own-ready-th-pts #:min-stale-frames 1456) 2))) ; pro-data: >=2 stale pads
              (if best-oc-100
                  (terran-scanner-sweep-decision (hash-ref best-oc-100 'id 0) enemy-x enemy-y 'owm-stale-tech-scan)
                  raw-scan-dec)]
             [else raw-scan-dec]))
         (define is-pre-push-dec?
           (and (terran-scanner-sweep-decision? scan-dec)
                (memq (terran-scanner-sweep-decision-reason scan-dec)
                      '(proactive-army-advance-scan uphill-sieged-tank-fog-scan))
                #t))
         (define is-creep-edge-scan?
           (and (terran-scanner-sweep-decision? scan-dec)
                (eq? (terran-scanner-sweep-decision-reason scan-dec) 'tvz-creep-edge-scan)))
         (define is-stale-tech-scan?
           (and (terran-scanner-sweep-decision? scan-dec)
                (memq (terran-scanner-sweep-decision-reason scan-dec)
                      '(owm-stale-tech-scan owm-entropy-tech-scan))
                #t))
         (define is-nuke-alert-scan?
           (and (terran-scanner-sweep-decision? scan-dec)
                (eq? (terran-scanner-sweep-decision-reason scan-dec) 'nuke-alert-front-scan)))
         (define active-scan-oc
           (and (terran-scanner-sweep-decision? scan-dec)
                (let* ([raw-ot (terran-scanner-sweep-decision-oc-tag scan-dec)]
                       [orec (and raw-ot (hash-ref bldg-by-tag raw-ot #f))]
                       [oc-en (exact->inexact (if (hash? orec) (hash-ref orec 'energy 0.0) max-oc-en))])
                  (and (cond
                         [is-nuke-alert-scan? (>= (- frame eff-prev-na-scan-f) 320)] ; physics: 320f per-alert fog-edge scan guard
                         [is-stale-tech-scan?
                          (>= (- frame eff-prev-scan-f)
                              (if (and (< frame 9408) (< oc-en 100.0)) 1680 1008))] ; pro-data: 75s (<7:00 & <100e) protects MULEs (Pro 0.41 scan:MULE)
                         [is-pre-push-dec?
                          (and (>= (- frame eff-prev-adv-scan-f) 268) ; pro-data: >=12.0s (268f) spacing between pre-push scans
                               (>= (- frame eff-prev-scan-f) 48))] ; pro-data: >=48f anti-double-cast spacing after tech scan
                         [else (>= (- frame eff-prev-scan-f) 268)]) ; pro-data: >=12.0s (268f) minimum proactive scan spacing
                       (if (or (not (or is-pre-push-dec? is-creep-edge-scan?)) (and (hash? orec) (bldg-admissible-now? orec)))
                           raw-ot
                           (let ([adm-oc
                                  (for/fold ([best #f]) ([b (in-list ally-bldgs)]
                                                         #:when (and (hash? b) (bldg-ready? b) (bldg-admissible-now? b)
                                                                     (eq? (fast-canonical-structure-sym (unit-type-sym b)) 'orbital-command)
                                                                     (>= (exact->inexact (hash-ref b 'energy 0.0)) 100.0))) ; physics: 50e scan + 50e reserve
                                    (if (or (not best) (> (exact->inexact (hash-ref b 'energy 0.0)) (exact->inexact (hash-ref best 'energy 0.0))))
                                        b best))])
                             (if adm-oc (hash-ref adm-oc 'id raw-ot) raw-ot)))))))
         (define dropped-depots-set
           (hash-ref! scan-scratch 'v2-supply-dropped-depot-tags (lambda () (mutable-seteqv))))
         (define (depot-already-supply-dropped? drec)
           (define did (hash-ref drec 'id 0)) ; physics: 0 null tag
           (define bfs (hash-ref drec 'buff-ids (hash-ref drec 'buffs '())))
           (or (set-member? dropped-depots-set did)
               (eq? (hash-ref drec 'already-upgraded? #f) #t)
               (eq? (hash-ref drec 'has-supply-drop? #f) #t)
               (> (safe-nonneg-int (hash-ref drec 'max-supply 8) 8) 8) ; physics: >8 max-supply indicates +8 Extra Supplies buff
               (and (list? bfs)
                    (or (memv 19 bfs) ; physics: BuffId.SUPPLYDROP = 19
                        (memq 'supply-drop bfs)
                        (memq 'supplydrop bfs)
                        (memq 'extra-supplies bfs)))))
         (define sup-used-sd (safe-nonneg-int (hash-ref obs 'supply-used 0) 0)) ; physics: 0 supply floor
         (define sup-cap-sd (safe-nonneg-int (hash-ref obs 'supply-cap 0) 0)) ; physics: 0 supply-cap floor
         (define sd-ready-oc-recs
           (sort
            (filter (lambda (b)
                      (and (hash? b) (> (hash-ref b 'id 0) 0) (bldg-ready? b)
                           (eq? (fast-canonical-structure-sym (unit-type-sym b)) 'orbital-command)
                           (>= (exact->inexact (hash-ref b 'energy 0.0)) 50.0))) ; physics: 50.0e Extra Supplies energy cost
                    ally-bldgs)
            < #:key (lambda (b)
                      (- (if (bldg-admissible-now? b) 0.0 1000.0) ; governor-param: prefer CG 4 / on-screen Orbital
                         (exact->inexact (hash-ref b 'energy 0.0))))))
         (define sd-unbuffed-depot-recs
           (sort
            (filter (lambda (b)
                      (and (hash? b) (> (hash-ref b 'id 0) 0) (bldg-ready? b)
                           (memq (unit-type-sym b) '(supply-depot supply-depot-lowered SupplyDepot SupplyDepotLowered))
                           (not (depot-already-supply-dropped? b))))
                    ally-bldgs)
            < #:key (lambda (d)
                      (define dx (exact->inexact (hash-ref d 'x base-x)))
                      (define dy (exact->inexact (hash-ref d 'y base-y)))
                      (+ (if (and (fp2:attention-feedback-fixation-ready? fb-pre)
                                  (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y dx dy 22.0 15.0))
                             0.0 100.0) ; governor-param: prefer on-screen Depot for 0-delay cast
                         (for/fold ([md 50.0]) ([oc (in-list sd-ready-oc-recs)])
                           (min md (fast-dist2d dx dy
                                                (exact->inexact (hash-ref oc 'x base-x))
                                                (exact->inexact (hash-ref oc 'y base-y)))))))))
         (define raw-sd-dec (hash-ref ab-decs 'supply-drop #f))
         (define sd-dec
           (cond
             [(and (terran-supply-drop-decision? raw-sd-dec)
                   (exact-positive-integer? (terran-supply-drop-decision-oc-tag raw-sd-dec))
                   (exact-positive-integer? (terran-supply-drop-decision-depot-tag raw-sd-dec))
                   (let ([d0 (hash-ref bldg-by-tag (terran-supply-drop-decision-depot-tag raw-sd-dec) #f)])
                     (and (hash? d0) (bldg-ready? d0) (not (depot-already-supply-dropped? d0)))))
              (define pref-dtag
                (if (pair? sd-unbuffed-depot-recs)
                    (hash-ref (car sd-unbuffed-depot-recs) 'id (terran-supply-drop-decision-depot-tag raw-sd-dec))
                    (terran-supply-drop-decision-depot-tag raw-sd-dec)))
              (define pref-otag
                (if (pair? sd-ready-oc-recs)
                    (hash-ref (car sd-ready-oc-recs) 'id (terran-supply-drop-decision-oc-tag raw-sd-dec))
                    (terran-supply-drop-decision-oc-tag raw-sd-dec)))
              (terran-supply-drop-decision pref-otag pref-dtag)]
             [(and (>= sup-used-sd sup-cap-sd)
                   (> sup-cap-sd 0) ; physics: >0 active supply cap
                   (< sup-cap-sd 192) ; pro-data: <192 cap Supply Drop ceiling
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
                  (define rsym (unit-type-sym d))
                  (macro-depot-info (hash-ref d 'id 0)
                                    (if (memq rsym '(supply-depot-lowered SupplyDepotLowered))
                                        'supply-depot-lowered 'supply-depot)
                                    (exact->inexact (hash-ref d 'x base-x))
                                    (exact->inexact (hash-ref d 'y base-y))
                                    #t #f)))
              (define sd-cloak-now?
                (for/or ([eu (in-list enemy-units)] #:when (hash? eu))
                  (or (equal? (hash-ref eu 'cloak 0) 1) ; physics: 1 = Cloaked
                      (eq? (hash-ref eu 'burrowed? #f) #t))))
              (evaluate-terran-supply-drop-policy
               #:loop (min 20160 (max 4032 frame)) ; governor-param: clamp frame so <3:00 and >15:00 blocks also evaluate
               #:supply-used sup-used-sd
               #:supply-cap sup-cap-sd
               #:ready-ocs sd-oc-infos
               #:depots sd-dep-infos
               #:under-pressure? (fp-enemy-near-th-26? step-fp)
               #:cloak-seen? sd-cloak-now?)]
             [else #f]))
         (define active-sd-oc
           (and (terran-supply-drop-decision? sd-dec)
                (exact-positive-integer? (terran-supply-drop-decision-oc-tag sd-dec))
                (exact-positive-integer? (terran-supply-drop-decision-depot-tag sd-dec))
                (terran-supply-drop-decision-oc-tag sd-dec)))
         (define active-sd-depot
           (and active-sd-oc (terran-supply-drop-decision-depot-tag sd-dec)))
         (when (and active-sd-oc active-sd-depot)
           (define sd-dep-rec (hash-ref bldg-by-tag active-sd-depot #f))
           (when (hash? sd-dep-rec)
             (define dx (exact->inexact (hash-ref sd-dep-rec 'x base-x)))
             (define dy (exact->inexact (hash-ref sd-dep-rec 'y base-y)))
             (define sd-grp (per-base-macro-id-at dx dy))
             (define dep-on-cam?
               (and (fp2:attention-feedback-fixation-ready? fb-pre)
                    (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y dx dy 22.0 15.0))) ; physics: 22x15 inner viewport margin
             (set! pending-supply-drop (cons active-sd-oc active-sd-depot))
             (unless (or dep-on-cam?
                         (ormap (lambda (cb) (eq? (fp2:camera-bid-region-id cb) sd-grp))
                                macro-cam-bids))
               (set! macro-cam-bids
                     (cons (fp2:camera-bid sd-grp dx dy 0.98 #f 8) ; governor-param: 0.98 salience / 8f Supply Drop glance
                           macro-cam-bids)))
             (set! macro-intents
                   (cons (fp2:make-intent-cmd
                          #:source 'macro-ability
                          #:priority 0 ; governor-param: P0 supply-block relief Calldown Extra Supplies
                          #:squad-or-group-id sd-grp
                          #:unit-tags (list active-sd-oc)
                          #:ability-id 255 ; physics: AbilityId.CALLDOWN_EXTRASUPPLIES = 255
                          #:target-kind 'unit
                          #:target-x dx
                          #:target-y dy
                          #:target-unit-tag active-sd-depot)
                         macro-intents))))
         (define nuke-reserve-oc-tag
           (and nuke-alert-active?
                (pair? sd-ready-oc-recs)
                (hash-ref (car sd-ready-oc-recs) 'id #f)))
         (define mule-ocs
           (filter (lambda (ot)
                     (define need-e
                       (+ 50.0 ; physics: 50.0e MULE calldown cost
                          (if (or (equal? ot active-scan-oc) (equal? ot nuke-reserve-oc-tag)) 50.0 0.0) ; physics: +50.0e Scanner Sweep / Nuke reserve
                          (if (equal? ot active-sd-oc) 50.0 0.0))) ; physics: +50.0e Extra Supplies reserve (>=100e floor)
                     (or (<= need-e 50.0) ; physics: 50.0e standard MULE floor already enforced by policy
                         (let ([or-rec (hash-ref bldg-by-tag ot #f)])
                           (and (hash? or-rec)
                                (>= (exact->inexact (hash-ref or-rec 'energy 0.0)) need-e)))))
                   (hash-ref ab-decs 'allowed-mule-oc-tags '())))
         (when (and (pair? mule-ocs) (pair? step-mps))
           (define th-infos
             (for/list ([th (in-list (frame-perception-ally-ths step-fp))])
               (macro-th-info (hash-ref th 'id 0) ; physics: 0 null tag
                              (unit-type-sym th)
                              (exact->inexact (hash-ref th 'x base-x))
                              (exact->inexact (hash-ref th 'y base-y))
                              (bldg-ready? th)
                              #f)))
           (define e-infos
             (for/list ([e (in-list enemy-units)] #:when (hash? e))
               (macro-enemy-info (unit-type-sym e) 0 ; physics: 0 player-relative placeholder
                                 (exact->inexact (hash-ref e 'x 999.0)) ; physics: 999 off-map sentinel
                                 (exact->inexact (hash-ref e 'y 999.0)) ; physics: 999 off-map sentinel
                                 8.0 0 #f #f))) ; physics: 8.0 default z-height
           (for ([oc-tag (in-list mule-ocs)])
             (define oc-rec (hash-ref bldg-by-tag oc-tag #f))
             (define ox (exact->inexact (if oc-rec (hash-ref oc-rec 'x base-x) base-x)))
             (define oy (exact->inexact (if oc-rec (hash-ref oc-rec 'y base-y) base-y)))
             (define m-infos
               (for/list ([mp (in-list step-mps)]
                          #:when (and (> (hash-ref mp 'id 0) 0) ; physics: positive mineral tag
                                      (let ([mpx (exact->inexact (hash-ref mp 'x ox))]
                                            [mpy (exact->inexact (hash-ref mp 'y oy))])
                                        (not (ormap (lambda (np) (<= (fast-dist2d mpx mpy (car np) (cdr np)) 13.0)) ; physics: 13.0t Nuke keep-out
                                                    active-nuke-pts)))))
                 (macro-mineral-info (hash-ref mp 'id 0) ; physics: mineral unit tag
                                     (exact->inexact (hash-ref mp 'x ox))
                                     (exact->inexact (hash-ref mp 'y oy))
                                     (safe-nonneg-int (or (hash-ref mp 'mineral-contents #f)
                                                          (hash-ref mp 'minerals 1500)) ; physics: 1500M patch reserve
                                                      1500) ; physics: default 1500M patch
                                     #t)))
             (define mp-tag
               (select-safe-mule-mineral-patch-tag ox oy th-infos m-infos e-infos))
             (define mp-rec
               (and (exact-integer? mp-tag)
                    (> mp-tag 0) ; physics: positive mineral tag
                    (findf (lambda (m) (= (hash-ref m 'id 0) mp-tag)) step-mps))) ; physics: match mineral by tag
             (when mp-rec
               (define mx (exact->inexact (hash-ref mp-rec 'x ox)))
               (define my (exact->inexact (hash-ref mp-rec 'y oy)))
               (set! macro-intents
                     (cons (fp2:make-intent-cmd
                            #:source 'macro-ability
                            #:priority 1 ; governor-param: P1 per-base MULE calldown
                            #:squad-or-group-id (per-base-macro-id-at mx my)
                            #:unit-tags (list oc-tag)
                            #:ability-id 171 ; physics: CALLDOWN_MULE
                            #:target-kind 'unit
                            #:target-x mx
                            #:target-y my
                            #:target-unit-tag mp-tag)
                           macro-intents)))))
         (when (and (terran-scanner-sweep-decision? scan-dec)
                    active-scan-oc
                    (real? (terran-scanner-sweep-decision-target-x scan-dec))
                    (real? (terran-scanner-sweep-decision-target-y scan-dec)))
           (define scan-oc active-scan-oc)
           (define raw-scan-tx (exact->inexact (terran-scanner-sweep-decision-target-x scan-dec)))
           (define raw-scan-ty (exact->inexact (terran-scanner-sweep-decision-target-y scan-dec)))
           (define pre-push-near-cam?
             (and (memq (terran-scanner-sweep-decision-reason scan-dec)
                        '(proactive-army-advance-scan uphill-sieged-tank-fog-scan tvz-creep-edge-scan))
                  (fp2:attention-feedback-fixation-ready? fb-pre)
                  (<= (fast-dist2d eff-cam-x eff-cam-y raw-scan-tx raw-scan-ty) 17.5))) ; physics: 13.0t scan radius covers +17.5t from viewport edge
           (define scan-tx
             (if pre-push-near-cam?
                 (max (- eff-cam-x 10.5) (min (+ eff-cam-x 10.5) raw-scan-tx)) ; physics: 21.0t inner X viewport edge click
                 raw-scan-tx))
           (define scan-ty
             (if pre-push-near-cam?
                 (max (- eff-cam-y 6.8) (min (+ eff-cam-y 6.8) raw-scan-ty)) ; physics: 13.6t inner Y viewport edge click
                 raw-scan-ty))
           (define scan-on-cam?
             (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y scan-tx scan-ty))
           (define scan-pre-push?
             (and (memq (terran-scanner-sweep-decision-reason scan-dec)
                        '(proactive-army-advance-scan uphill-sieged-tank-fog-scan))
                  #t))
           (when (or scan-on-cam?
                     is-nuke-alert-scan?
                     (<= (fp2:attention-feedback-spm-rolling-60s fb-pre)
                         (if scan-pre-push? 40.0 38.0))) ; pro-data: <=40.0 SPM pre-push vs <=38.0 SPM periodic scan ceiling
             (set! pending-scan-actor scan-oc)
             (set! pending-scan-pre-push? scan-pre-push?)
             (set! pending-nuke-alert-scan? is-nuke-alert-scan?)
             (set! pending-creep-edge-scan? is-creep-edge-scan?)
             (unless (or scan-on-cam?
                         (ormap (lambda (cb) (eq? (fp2:camera-bid-region-id cb) 'enemy-scan))
                                macro-cam-bids))
               (set! macro-cam-bids
                     (cons (fp2:camera-bid 'enemy-scan scan-tx scan-ty
                                           (cond [is-nuke-alert-scan? 1.45] [scan-pre-push? 1.12] [else 0.90]) ; governor-param: 1.45 Nuke alert vs 1.12 pre-push vs 0.90 periodic
                                           is-nuke-alert-scan?
                                           8) ; governor-param: 8f enemy scan glance
                           macro-cam-bids)))
             (set! macro-intents
                   (cons (fp2:make-intent-cmd
                          #:source 'macro-ability
                          #:priority (if is-nuke-alert-scan? 0 1) ; governor-param: P0 Nuke alert scan vs P1 proactive scan
                          #:squad-or-group-id 'enemy-scan
                          #:unit-tags (list scan-oc)
                          #:ability-id 399 ; physics: SCANNER_SWEEP
                          #:target-kind 'point
                          #:target-x scan-tx
                          #:target-y scan-ty)
                         macro-intents))))]

        [(Protoss)
         (define rech-scratch (rt-l2-scratch rt))
         (define prev-recharge-f (hash-ref rech-scratch 'v2-last-energy-recharge-frame -9999)) ; physics: -9999 initial ready cooldown frame
         (define eff-prev-recharge-f (if (< frame prev-recharge-f) -9999 prev-recharge-f)) ; physics: reset on replay/scenario rewind
         (define recharge-off-cd? (>= (- frame eff-prev-recharge-f) 1344)) ; physics: 60.0s (1344f @ 22.4 fps) SC2 global Energy Recharge cooldown
         (define rech-dec (and recharge-off-cd? (hash-ref ab-decs 'recharge-decision #f)))
         (define hold-nxs
           (if (and recharge-off-cd? (protoss-nexus-recharge-decision? rech-dec))
               (protoss-nexus-recharge-decision-hold-nexus-tags rech-dec)
               (seteqv)))
         (cond
           [(and recharge-off-cd?
                 (protoss-nexus-recharge-decision? rech-dec)
                 (protoss-nexus-recharge-decision-cast-nexus-tag rech-dec)
                 (protoss-nexus-recharge-decision-cast-target-tag rech-dec))
            (define raw-ntag (protoss-nexus-recharge-decision-cast-nexus-tag rech-dec))
            (define ctag (protoss-nexus-recharge-decision-cast-target-tag rech-dec))
            (define crec (hash-ref (frame-perception-ally-by-tag step-fp) ctag #f))
            (define cx (exact->inexact (if (hash? crec) (hash-ref crec 'x base-x) base-x)))
            (define cy (exact->inexact (if (hash? crec) (hash-ref crec 'y base-y) base-y)))
            (define raw-nrec (hash-ref bldg-by-tag raw-ntag #f))
            (define ntag
              (if (and (hash? raw-nrec) (bldg-admissible-now? raw-nrec))
                  raw-ntag
                  (let ([adm-nx
                         (findf (lambda (b)
                                  (and (bldg-ready? b)
                                       (bldg-admissible-now? b)
                                       (eq? (fast-canonical-structure-sym (unit-type-sym b)) 'nexus)
                                       (>= (exact->inexact (hash-ref b 'energy 0.0)) 50.0) ; physics: 50e Energy Recharge cost
                                       (<= (fast-dist2d cx cy
                                                        (exact->inexact (hash-ref b 'x -9999.0))
                                                        (exact->inexact (hash-ref b 'y -9999.0)))
                                           14.5))) ; physics: <=14.5t Energy Recharge range
                                ally-bldgs)])
                    (if adm-nx (hash-ref adm-nx 'id 0) raw-ntag)))) ; physics: 0 null tag
            (set! pending-energy-recharge-actor ntag)
            (set! macro-intents
                  (cons (fp2:make-intent-cmd
                         #:source 'macro-ability
                         #:priority 1 ; governor-param: P1 Nexus Energy Recharge
                         #:squad-or-group-id (per-base-macro-id-at cx cy)
                         #:unit-tags (list ntag)
                         #:ability-id 4126 ; physics: NEXUS_ENERGY_RECHARGE
                         #:target-kind 'unit
                         #:target-x cx
                         #:target-y cy
                         #:target-unit-tag ctag)
                        macro-intents))]
           [else
            ;; Chrono Boost (`3755`) on busy non-buffed structure when Nexus >= 50 energy
            (define (chrono-nexus-ok? b)
              (and (bldg-ready? b)
                   (eq? (fast-canonical-structure-sym (unit-type-sym b)) 'nexus)
                   (not (set-member? hold-nxs (hash-ref b 'id 0))) ; physics: 0 null tag
                   (>= (exact->inexact (hash-ref b 'energy 0.0)) 50.0))) ; physics: 50e Chrono Boost cost
            (define rdy-nx
              (or (findf (lambda (b) (and (bldg-admissible-now? b) (chrono-nexus-ok? b))) ally-bldgs)
                  (findf chrono-nexus-ok? ally-bldgs)))
            (define hint-syms (hash-ref ab-decs 'chrono-hint-targets '()))
            (define chrono-tgt
              (and rdy-nx
                   (or (findf (lambda (b)
                                (define bs (hash-ref b 'buffs '()))
                                (and (bldg-ready? b)
                                     (> (bldg-order-cnt b) 0) ; physics: >0 active production/research order
                                     (memq (fast-canonical-structure-sym (unit-type-sym b)) hint-syms)
                                     (not (and (list? bs) (or (memv 281 bs) (memq 'chrono-boost bs)))))) ; physics: buff 281 Chrono Boost
                              ally-bldgs)
                       (findf (lambda (b)
                                (define bs (hash-ref b 'buffs '()))
                                (and (bldg-ready? b)
                                     (> (bldg-order-cnt b) 0) ; physics: >0 active production/research order
                                     (not (and (list? bs) (or (memv 281 bs) (memq 'chrono-boost bs)))))) ; physics: buff 281 Chrono Boost
                              ally-bldgs))))
            (when (and rdy-nx chrono-tgt)
              (define ctx (exact->inexact (hash-ref chrono-tgt 'x base-x)))
              (define cty (exact->inexact (hash-ref chrono-tgt 'y base-y)))
              (set! macro-intents
                    (cons (fp2:make-intent-cmd
                           #:source 'macro-ability
                           #:priority 1 ; governor-param: P1 Chrono Boost glance priority
                           #:squad-or-group-id (per-base-macro-id-at ctx cty)
                           #:unit-tags (list (hash-ref rdy-nx 'id 0)) ; physics: 0 null tag
                           #:ability-id 3755 ; physics: EFFECT_CHRONOBOOSTENERGYCOST
                           #:target-kind 'unit
                           #:target-x ctx
                           #:target-y cty
                           #:target-unit-tag (hash-ref chrono-tgt 'id 0)) ; physics: 0 null tag
                          macro-intents)))])]

        [(Zerg)
         (define map-w-z
           (max 64.0 ; physics: 64t min map width
                (safe-finite-real
                 (or (hash-ref obs 'map-width #f)
                     (and (hash? map-grids) (hash-ref map-grids 'width #f))
                     200.0) ; physics: 200t fallback map width
                 200.0))) ; physics: 200t fallback map width
         (define map-h-z
           (max 64.0 ; physics: 64t min map height
                (safe-finite-real
                 (or (hash-ref obs 'map-height #f)
                     (and (hash? map-grids) (hash-ref map-grids 'height #f))
                     200.0) ; physics: 200t fallback map height
                 200.0))) ; physics: 200t fallback map height
         (define-values (eff-creep-ex eff-creep-ey)
           (if (<= (fast-dist2d base-x base-y enemy-x enemy-y) 45.0) ; physics: <=45.0t means enemy-x/y defaulted near own spawn
               (values (- map-w-z base-x) (- map-h-z base-y))
               (values enemy-x enemy-y)))
         (define step-creep-claimed-pts '())
         (define total-live-map-tumors (length all-ally-tumor-recs))
         (define creep-cap-reached? (> total-live-map-tumors 96)) ; governor-param: >96 unspent + spent map creep tumors = full map coverage
         (define step-creep-spreads-emitted 0) ; physics: 0 initial creep spread intents emitted this step
         (define step-creep-blocker-idx #f)
         (define (ensure-creep-blocker-idx!)
           (or step-creep-blocker-idx
               (let ([idx (placement:build-creep-blocker-index ally-bldgs enemy-bldgs step-mps step-geysers)])
                 (set! step-creep-blocker-idx idx)
                 idx)))
         (define raw-last-spread-f (hash-ref (rt-l2-scratch rt) 'v2-last-tumor-spread-frame 0)) ; governor-param: 0 initial spread frame
         (define eff-last-spread-f (if (< frame raw-last-spread-f) 0 raw-last-spread-f)) ; governor-param: rewind-safe spread frame
         (define overdue-creep-180? (>= (- frame eff-last-spread-f) 180)) ; pro-data: >=180f (8.0s) overdue creep highway spread
         (define (pick-creep-target src-x src-y step-radii [extra-excl-pts '()])
           (define bidx (ensure-creep-blocker-idx!))
           (define eff-grids
             (let ([cf (and (hash? map-grids)
                            (or (hash-ref map-grids 'creep-ref #f)
                                (hash-ref map-grids 'creep-pred #f)))])
               (if (and (procedure? cf)
                        (procedure-arity-includes? cf 2)
                        (let ([v (cf (exact-floor src-x) (exact-floor src-y))])
                          (or (not v) (and (real? v) (<= v 0))))) ; physics: synthetic 0-creep test grid fallback
                   (hash-remove (hash-remove map-grids 'creep-ref) 'creep-pred)
                   map-grids)))
           (define (run-pick cpts)
             (placement:pick-valid-creep-tumor-target
              src-x src-y step-radii
              #:base-x base-x #:base-y base-y #:nat-x nat-x #:nat-y nat-y
              #:third-x third-x #:third-y third-y #:enemy-x eff-creep-ex #:enemy-y eff-creep-ey
              #:expansion-pads expansion-pads #:ally-bldgs ally-bldgs #:enemy-bldgs enemy-bldgs
              #:mineral-patches step-mps #:geysers step-geysers #:map-grids eff-grids
              #:rejected-sites rej-sites-ht #:claimed-pts cpts #:blocker-index bidx))
           (if (pair? extra-excl-pts)
               (or (run-pick (append extra-excl-pts step-creep-claimed-pts))
                   (run-pick step-creep-claimed-pts))
               (run-pick step-creep-claimed-pts)))
         (define qdec (hash-ref ab-decs 'queen-decision #f))
         (when (zerg-queen-ability-decision? qdec)
           (for ([pr (in-list (zerg-queen-ability-decision-inject-pairs qdec))])
             (define qtag (car pr))
             (define htag (cdr pr))
             (define hrec (hash-ref bldg-by-tag htag #f))
             (define hx (exact->inexact (if hrec (hash-ref hrec 'x base-x) base-x)))
             (define hy (exact->inexact (if hrec (hash-ref hrec 'y base-y) base-y)))
             (set! macro-intents
                   (cons (fp2:make-intent-cmd
                          #:source 'macro-ability
                          #:priority 1 ; governor-param: P1 per-base InjectLarva
                          #:squad-or-group-id (per-base-macro-id-at hx hy)
                          #:unit-tags (list qtag)
                          #:ability-id 251 ; physics: EFFECT_INJECTLARVA
                          #:target-kind 'unit
                          #:target-x hx
                          #:target-y hy
                          #:target-unit-tag htag)
                         macro-intents)))
           (define cq-tags (zerg-queen-ability-decision-creep-queen-tags qdec))
           (when (and (pair? cq-tags) (not creep-cap-reached?) (< step-creep-spreads-emitted 4)) ; governor-param: <=4 creep spreads per step
             (define q-cd-ht
               (or (hash-ref (rt-l2-scratch rt) 'v2-queen-tumor-cd-ht #f)
                   (let ([h (make-hasheqv)])
                     (hash-set! (rt-l2-scratch rt) 'v2-queen-tumor-cd-ht h)
                     h)))
             (define ally-by-tag-q (frame-perception-ally-by-tag step-fp))
             (define on-q-fired? #f)
             ;; 1. Zero-SPM opportunistic root tumor whenever a creep Queen & target are already on-screen
             (for ([qtag (in-list cq-tags)] #:unless on-q-fired?)
               (define last-qf (hash-ref q-cd-ht qtag -1000)) ; governor-param: -1000 initial never-cast frame
               (when (>= (- frame (if (< frame last-qf) -1000 last-qf)) 24) ; governor-param: 24f per-Queen recast guard
                 (define qrec (hash-ref ally-by-tag-q qtag #f))
                 (when (hash? qrec)
                   (define qx (exact->inexact (hash-ref qrec 'x nat-x)))
                   (define qy (exact->inexact (hash-ref qrec 'y nat-y)))
                   (when (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y qx qy 22.0 15.0) ; physics: 22x15 safe viewport margin
                     (define t-xy (pick-creep-target qx qy '(6.5 5.0 3.5 2.5))) ; physics: Queen creep-edge tumor range
                     (when (and t-xy
                                (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y (car t-xy) (cdr t-xy) 22.0 15.0))
                       (hash-set! q-cd-ht qtag frame)
                       (set! on-q-fired? #t)
                       (set! step-creep-spreads-emitted (add1 step-creep-spreads-emitted))
                       (set! pending-queen-tumor-qtag qtag)
                       (set! step-creep-claimed-pts (cons t-xy step-creep-claimed-pts))
                       (set! macro-cam-bids
                             (cons (fp2:camera-bid 'creep-front eff-cam-x eff-cam-y 0.90 #f 8) ; governor-param: 0-SPM hold prevents same-step pan clipping
                                   macro-cam-bids))
                       (set! macro-intents
                             (cons (fp2:make-intent-cmd
                                    #:source 'macro-ability
                                    #:priority 1 ; governor-param: P1 zero-jump on-screen Queen tumor
                                    #:squad-or-group-id 'creep-front
                                    #:unit-tags (list qtag)
                                    #:ability-id 3691 ; physics: BUILD_CREEPTUMOR_QUEEN
                                    #:target-kind 'point
                                    #:target-x (car t-xy)
                                    #:target-y (cdr t-xy))
                                   macro-intents)))))))
             ;; 2. Off-screen Queen root tumor with explicit `'creep-front` camera glance when SPM headroom allows
             (define last-oq-f (hash-ref (rt-l2-scratch rt) 'v2-last-off-q-tumor-f -1000)) ; governor-param: -1000 initial frame
             (when (and (not on-q-fired?)
                        (< step-creep-spreads-emitted 4) ; governor-param: <=4 creep spreads per step
                        (>= (- frame (if (< frame last-oq-f) -1000 last-oq-f)) 40) ; governor-param: 40f (~1.8s) off-screen check cadence
                        (<= (fp2:attention-feedback-spm-rolling-60s fb-pre) 38.0) ; pro-data: <=38.0 SPM headroom ceiling
                        (not (fp-enemy-near-th-14? step-fp))) ; physics: pause during <=14t inner TownHall breach
               (hash-set! (rt-l2-scratch rt) 'v2-last-off-q-tumor-f frame)
               (for ([qtag (in-list cq-tags)] #:unless on-q-fired?)
                 (define qrec (hash-ref ally-by-tag-q qtag #f))
                 (when (hash? qrec)
                   (define qx (exact->inexact (hash-ref qrec 'x nat-x)))
                   (define qy (exact->inexact (hash-ref qrec 'y nat-y)))
                   (define t-xy (pick-creep-target qx qy '(6.5 5.0 3.5 2.5))) ; physics: Queen creep-edge tumor range
                   (when t-xy
                     (define mid-x (* 0.5 (+ qx (car t-xy))))
                     (define mid-y (* 0.5 (+ qy (cdr t-xy))))
                     (when (and (fp2:in-fairplay-viewport? mid-x mid-y qx qy 22.0 15.0)
                                (fp2:in-fairplay-viewport? mid-x mid-y (car t-xy) (cdr t-xy) 22.0 15.0))
                       (set! on-q-fired? #t)
                       (set! step-creep-spreads-emitted (add1 step-creep-spreads-emitted))
                       (set! pending-queen-tumor-qtag qtag)
                       (set! step-creep-claimed-pts (cons t-xy step-creep-claimed-pts))
                       (set! macro-cam-bids
                             (cons (fp2:camera-bid 'creep-front mid-x mid-y
                                                   (if overdue-creep-180? 0.99 0.86) ; governor-param: 0.99 overdue boost vs 0.86 standard glance
                                                   #f 8) ; governor-param: 8f glance
                                   macro-cam-bids))
                       (set! macro-intents
                             (cons (fp2:make-intent-cmd
                                    #:source 'macro-ability
                                    #:priority 2 ; governor-param: P2 off-screen Queen tumor
                                    #:squad-or-group-id 'creep-front
                                    #:unit-tags (list qtag)
                                    #:ability-id 3691 ; physics: BUILD_CREEPTUMOR_QUEEN
                                    #:target-kind 'point
                                    #:target-x (car t-xy)
                                    #:target-y (cdr t-xy))
                                   macro-intents)))))))))
         ;; Frontier Creep Tumor highway spread (`1733`):
         ;;   - Retires `tid` into `used-tumors` immediately upon wire emission (`emitted-sigs`),
         ;;   - Puts boxed-in (`s-xy = #f`) tumors into a `160f` backoff map so Tumor #1 never blocks newer tumors,
         ;;   - Cheaply partitions ready burrowed tumors into on-screen (`<= 4`) vs off-screen (`<= 6` top frontier
         ;;     candidates evaluated ONLY when `'creep-front` `112f` / `<= 38.0` SPM glance cooldown is eligible).
         (define used-tumors (live-bot-runtime-used-creep-tumors rt))
         (when (eq? (fp2:attention-feedback-focused-region-id fb-pre) 'creep-front)
           (hash-set! (rt-l2-scratch rt) 'v2-last-creep-cam-frame frame))
         (define (tumor-frontier-key b)
           (define tx (exact->inexact (hash-ref b 'x nat-x)))
           (define ty (exact->inexact (hash-ref b 'y nat-y)))
           (- (fast-dist2d tx ty base-x base-y)
              (* 0.35 (fast-dist2d tx ty eff-creep-ex eff-creep-ey)))) ; governor-param: frontier progress toward mid-map/enemy
         (define (tumor-retry-excl-pts tid)
           (define av (hash-ref tumor-attempt-ht tid #f))
           (if (vector? av) (vector-ref av 2) '()))
         (define raw-ready-tumors
           (if (or creep-cap-reached? (>= step-creep-spreads-emitted 4)) ; governor-param: <=4 creep spreads per step & <=96 live map tumors
               '()
               (filter (lambda (b)
                         (define tid (hash-ref b 'id 0)) ; physics: 0 null tag
                         (define av (hash-ref tumor-attempt-ht tid #f))
                         (and (> tid 0) ; physics: positive tumor tag
                              (bldg-ready? b)
                              (eq? (unit-type-sym b) 'creep-tumor-burrowed)
                              (zero? (bldg-order-cnt b))
                              (<= (exact->inexact (hash-ref b 'cooldown 0.0)) 0.0) ; physics: 0.0s ready cooldown
                              (not (set-member? used-tumors tid))
                              (or (not (vector? av))
                                  (>= (- frame (if (< frame (vector-ref av 0)) -1000 (vector-ref av 0))) 48)) ; governor-param: 48f retry backoff on unconfirmed spread
                              (>= frame (hash-ref tumor-backoff-ht tid 0)) ; governor-param: 160f boxed-in backoff expiry
                              (>= frame (hash-ref tumor-birth-ht tid 0)))) ; physics: 256f maturation cooldown expiry
                       all-ally-tumor-recs)))
         (when (pair? raw-ready-tumors)
           (define-values (raw-onscreen-tumors raw-offscreen-tumors)
             (partition (lambda (b)
                          (fp2:in-fairplay-viewport?
                           eff-cam-x eff-cam-y
                           (exact->inexact (hash-ref b 'x nat-x))
                           (exact->inexact (hash-ref b 'y nat-y))
                           22.0 15.0)) ; physics: 22x15 safe margin inside 24x16 viewport
                        raw-ready-tumors))
           (define emitted-on 0) ; physics: 0 initial onscreen spread count
           (define max-rem-on (max 0 (- 4 step-creep-spreads-emitted))) ; governor-param: <=4 total creep spreads per step
           (when (and (pair? raw-onscreen-tumors) (> max-rem-on 0))
             (define sorted-on (sort raw-onscreen-tumors > #:key tumor-frontier-key))
             (for ([b (in-list (take sorted-on (min max-rem-on (length sorted-on))))]) ; governor-param: <=4 on-screen frontier tumors
               (define tid (hash-ref b 'id 0)) ; physics: 0 null tag
               (define tx0 (exact->inexact (hash-ref b 'x nat-x)))
               (define ty0 (exact->inexact (hash-ref b 'y nat-y)))
               (define s-xy (pick-creep-target tx0 ty0 '(9.0 7.5 6.0 4.5) (tumor-retry-excl-pts tid))) ; physics: <=10t Creep Tumor spawn range
               (cond
                 [(not s-xy)
                  (hash-set! tumor-backoff-ht tid (+ frame 160))] ; governor-param: 160f backoff on boxed-in tumor
                 [(fp2:in-fairplay-viewport? eff-cam-x eff-cam-y (car s-xy) (cdr s-xy) 22.0 15.0) ; physics: 22x15 safe viewport margin
                  (set! step-creep-claimed-pts (cons s-xy step-creep-claimed-pts))
                  (set! pending-tumor-spread-tids (cons (vector tid tx0 ty0 (car s-xy) (cdr s-xy)) pending-tumor-spread-tids))
                  (set! emitted-on (add1 emitted-on))
                  (set! step-creep-spreads-emitted (add1 step-creep-spreads-emitted))
                  (set! macro-intents
                        (cons (fp2:make-intent-cmd
                               #:source 'macro-ability
                               #:priority 1 ; governor-param: P1 zero-jump on-screen tumor spread
                               #:squad-or-group-id 'creep-front
                               #:unit-tags (list tid)
                               #:ability-id 1733 ; physics: BUILD_CREEPTUMOR_TUMOR
                               #:target-kind 'point
                               #:target-x (car s-xy)
                               #:target-y (cdr s-xy))
                              macro-intents))])))
           (when (> emitted-on 0) ; physics: >=1 on-screen tumor ready right now
             (hash-set! (rt-l2-scratch rt) 'v2-last-creep-cam-frame frame)
             (set! macro-cam-bids
                   (cons (fp2:camera-bid 'creep-front eff-cam-x eff-cam-y 0.90 #f 8) ; governor-param: hold current screen 0-SPM to finish cast
                         macro-cam-bids)))
           (define last-creep-f (hash-ref (rt-l2-scratch rt) 'v2-last-creep-cam-frame -1000)) ; governor-param: -1000 initial never-glanced frame
           (define eff-last-creep-f (if (< frame last-creep-f) -1000 last-creep-f)) ; governor-param: rewind-safe last glance frame
           (define last-chk-f (hash-ref (rt-l2-scratch rt) 'v2-last-creep-check-frame -1000)) ; governor-param: -1000 initial never-checked frame
           (define eff-last-chk-f (if (< frame last-chk-f) -1000 last-chk-f)) ; governor-param: rewind-safe last check frame
           (define spm-now (fp2:attention-feedback-spm-rolling-60s fb-pre))
           (define rdy-ths-creep (length (frame-perception-ally-completed-ths step-fp)))
           (define urgent-crisis?
             (or (eq? (m2:macro-step-output-posture m-out) 'defend-worker-rush)
                 (if (>= rdy-ths-creep 3) ; pro-data: >= 3 bases keeps creep highway active outside <=14t inner breach
                     (fp-enemy-near-th-14? step-fp) ; physics: <=14t inner TownHall breach pauses off-screen creep glance
                     (fp-enemy-near-th-26? step-fp)))) ; physics: <=26t 1-2 base natural/ramp defense
           (define max-rem-off (max 0 (- 4 step-creep-spreads-emitted))) ; governor-param: <=4 total creep spreads per step
           (when (and (zero? emitted-on)
                      (> max-rem-off 0)
                      (pair? raw-offscreen-tumors)
                      (not (ormap (lambda (cb) (eq? (fp2:camera-bid-region-id cb) 'creep-front)) macro-cam-bids))
                      (<= spm-now 39.0) ; pro-data: <=39.0 SPM headroom ceiling
                      (>= (- frame eff-last-creep-f) (if overdue-creep-180? 48 88)) ; governor-param: 48f overdue retry vs 88f routine creep glance interval
                      (>= (- frame eff-last-chk-f) (if overdue-creep-180? 4 24)) ; governor-param: 4f overdue continuous bid vs 24f routine retry
                      (not urgent-crisis?))
             (hash-set! (rt-l2-scratch rt) 'v2-last-creep-check-frame frame)
             (define sorted-off (sort raw-offscreen-tumors > #:key tumor-frontier-key))
             (define top6-off (take sorted-off (min 6 (length sorted-off)))) ; governor-param: <=6 top frontier off-screen candidates
             (define lead-xy #f)
             (define emitted-cnt 0) ; physics: 0 initial emitted intents
             (define sum-cx 0.0) ; physics: 0.0 centroid accumulator
             (define sum-cy 0.0) ; physics: 0.0 centroid accumulator
             (for ([b (in-list top6-off)] #:when (< emitted-cnt max-rem-off)) ; governor-param: <=4 total spreads per step
               (define tid (hash-ref b 'id 0)) ; physics: 0 null tag
               (define tx0 (exact->inexact (hash-ref b 'x nat-x)))
               (define ty0 (exact->inexact (hash-ref b 'y nat-y)))
               (when (or (not lead-xy)
                         (fp2:in-fairplay-viewport? (car lead-xy) (cdr lead-xy) tx0 ty0 14.0 10.0)) ; physics: co-screen tumor margin
                 (define s-xy (pick-creep-target tx0 ty0 '(9.0 7.5 6.0 4.5) (tumor-retry-excl-pts tid))) ; physics: <=10t Creep Tumor spawn range
                 (cond
                   [(not s-xy)
                    (hash-set! tumor-backoff-ht tid (+ frame 160))] ; governor-param: 160f backoff on boxed-in tumor
                   [else
                    (define mid-x (* 0.5 (+ tx0 (car s-xy))))
                    (define mid-y (* 0.5 (+ ty0 (cdr s-xy))))
                    (define lx0 (if lead-xy (car lead-xy) mid-x))
                    (define ly0 (if lead-xy (cdr lead-xy) mid-y))
                    (when (and (fp2:in-fairplay-viewport? lx0 ly0 tx0 ty0 22.0 15.0)
                               (fp2:in-fairplay-viewport? lx0 ly0 (car s-xy) (cdr s-xy) 22.0 15.0)) ; physics: tumor+target inside 24x16 glance
                      (unless lead-xy (set! lead-xy (cons mid-x mid-y)))
                      (set! step-creep-claimed-pts (cons s-xy step-creep-claimed-pts))
                      (set! pending-tumor-spread-tids (cons (vector tid tx0 ty0 (car s-xy) (cdr s-xy)) pending-tumor-spread-tids))
                      (set! emitted-cnt (add1 emitted-cnt))
                      (set! sum-cx (+ sum-cx (* 0.5 (+ tx0 (car s-xy)))))
                      (set! sum-cy (+ sum-cy (* 0.5 (+ ty0 (cdr s-xy)))))
                      (set! macro-intents
                            (cons (fp2:make-intent-cmd
                                   #:source 'macro-ability
                                   #:priority 3 ; governor-param: P3 off-screen frontier tumor spread
                                   #:squad-or-group-id 'creep-front
                                   #:unit-tags (list tid)
                                   #:ability-id 1733 ; physics: BUILD_CREEPTUMOR_TUMOR
                                   #:target-kind 'point
                                   #:target-x (car s-xy)
                                   #:target-y (cdr s-xy))
                                  macro-intents)))])))
             (when (> emitted-cnt 0) ; physics: >=1 valid frontier tumor spread candidate
               (set! macro-cam-bids
                     (cons (fp2:camera-bid 'creep-front
                                           (/ sum-cx (exact->inexact emitted-cnt))
                                           (/ sum-cy (exact->inexact emitted-cnt))
                                           (cond
                                             [overdue-creep-180? 0.99] ; governor-param: 0.99 overdue boost clears 0.94 producer-bind glance
                                             [(<= spm-now 36.0) 0.92] ; governor-param: 0.92 clears 0.86+0.05 idle hysteresis
                                             [else 0.68]) ; governor-param: 0.68 high-SPM conservative bid
                                           #f 8) ; governor-param: 8f creep frontier glance
                           macro-cam-bids)))))
         (define crawler-up-ht
           (hash-ref! (rt-l2-scratch rt) 'v2-crawler-uproot-ht (lambda () (make-hasheqv))))
         (define live-up-ids (mutable-seteqv))
         (for ([r (in-list (append non-tumor-ally-bldgs ally-units))]
               #:when (and (hash? r) (> (hash-ref r 'id 0) 0)
                           (memq (unit-type-sym r) '(spine-crawler-uprooted spore-crawler-uprooted))))
           (define rid (hash-ref r 'id 0))
           (set-add! live-up-ids rid)
           (unless (hash-has-key? crawler-up-ht rid)
             (hash-set! crawler-up-ht rid (vector frame -1000 #f #f)))) ; governor-param: (birth-f last-move-f fx fy)
         (for ([k (in-list (hash-keys crawler-up-ht))])
           (unless (set-member? live-up-ids k) (hash-remove! crawler-up-ht k)))
         (define has-ally-crawlers?
           (or (not (set-empty? live-up-ids))
               (> (hash-ref tot-bldg-ht 'spine-crawler 0) 0) ; physics: >=1 Spine Crawler
               (> (hash-ref tot-bldg-ht 'spore-crawler 0) 0))) ; physics: >=1 Spore Crawler
         (define raw-last-ce-f (hash-ref (rt-l2-scratch rt) 'v2-last-crawler-eval-frame -1000)) ; governor-param: -1000 initial ready frame
         (define eff-last-ce-f (if (< frame raw-last-ce-f) -1000 raw-last-ce-f)) ; physics: rewind-safe frame
         (define cdec
           (and has-ally-crawlers?
                (or (not (set-empty? live-up-ids))
                    (>= (- frame eff-last-ce-f) 16)) ; governor-param: 16-frame rooted crawler poll; every step while uprooted in transit/rooting
                (begin
                  (hash-set! (rt-l2-scratch rt) 'v2-last-crawler-eval-frame frame)
                  (evaluate-zerg-crawler-reposition
                   #:loop frame #:base-x base-x #:base-y base-y #:nat-x nat-x #:nat-y nat-y
                   #:enemy-x eff-creep-ex #:enemy-y eff-creep-ey #:map-width map-w-z #:map-height map-h-z
                   #:spm (fp2:attention-feedback-spm-rolling-60s fb-pre)
                   #:ally-bldgs ally-bldgs #:ally-units ally-units #:enemy-units enemy-units #:enemy-bldgs enemy-bldgs
                   #:mineral-patches step-mps #:geysers step-geysers #:expansion-pads expansion-pads
                   #:map-grids map-grids #:uproot-state-ht crawler-up-ht))))
         (when cdec
           (define ctag (zerg-crawler-reposition-decision-crawler-tag cdec))
           (define cab (zerg-crawler-reposition-decision-ability-id cdec))
           (define ctx (zerg-crawler-reposition-decision-target-x cdec))
           (define cty (zerg-crawler-reposition-decision-target-y cdec))
           (define last-cc-f (hash-ref (rt-l2-scratch rt) 'v2-last-crawler-cast-frame -1000))
           (define cc-ready? (>= (- frame (if (< frame last-cc-f) -1000 last-cc-f)) 64)) ; governor-param: 64f morph cast debounce
           (set-add! step-morphing-unit-tags ctag)
           (case (zerg-crawler-reposition-decision-stage cdec)
             [(uproot)
              (when cc-ready?
                (set! pending-crawler-uproot
                      (vector ctag cab (zerg-crawler-reposition-decision-forward-x cdec) (zerg-crawler-reposition-decision-forward-y cdec)))
                (set! macro-cam-bids
                      (cons (fp2:camera-bid 'crawler-reposition ctx cty
                                            (if (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y ctx cty) 0.90 0.92) #f 8) ; governor-param: 0.92 clears 0.86+0.05 idle hysteresis
                            macro-cam-bids))
                (set! macro-intents
                      (cons (fp2:make-intent-cmd #:source 'macro-ability #:priority 3 #:squad-or-group-id 'crawler-reposition
                                                 #:unit-tags (list ctag) #:ability-id cab #:target-kind 'none #:target-x ctx #:target-y cty)
                            macro-intents)))]
             [(transit)
              (define urec-t (hash-ref (frame-perception-ally-by-tag step-fp) ctag #f))
              (define ux-t (if (hash? urec-t) (exact->inexact (hash-ref urec-t 'x ctx)) ctx))
              (define uy-t (if (hash? urec-t) (exact->inexact (hash-ref urec-t 'y cty)) cty))
              (define uoab-t (if (hash? urec-t) (hash-ref urec-t 'order-ability-id 0) 0))
              (define uotx-t (and (hash? urec-t) (hash-ref urec-t 'order-target-x #f)))
              (define uoty-t (and (hash? urec-t) (hash-ref urec-t 'order-target-y #f)))
              (define already-walking-there?
                (and (= uoab-t 16) ; sc2-constant: 16 = MOVE
                     (real? uotx-t) (real? uoty-t)
                     (<= (fast-dist2d (exact->inexact uotx-t) (exact->inexact uoty-t) ctx cty) 3.0))) ; physics: <=3.0t quantized minimap tolerance
              (define cv (hash-ref crawler-up-ht ctag #f))
              (define lmf (if (vector? cv) (vector-ref cv 1) -1000))
              (when (and (not already-walking-there?)
                         (>= (- frame (if (< frame lmf) -1000 lmf)) 45)) ; sc2-constant: 45f off-screen minimap cadence
                (set! pending-crawler-move ctag)
                (set! macro-cam-bids
                      (cons (fp2:camera-bid 'crawler-reposition ux-t uy-t
                                            (if (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y ux-t uy-t) 0.90 0.92) #f 8) ; governor-param: 0.92 glance selects unbound crawler
                            macro-cam-bids))
                (set! macro-intents
                      (cons (fp2:make-intent-cmd #:source 'macro-scout #:priority 3 #:squad-or-group-id 'crawler-reposition
                                                 #:unit-tags (list ctag) #:ability-id 16 #:target-kind 'point #:target-x ctx #:target-y cty)
                            macro-intents)))]
             [(root emergency-root)
              (when (or cc-ready? (eq? (zerg-crawler-reposition-decision-stage cdec) 'emergency-root))
                (define urec (hash-ref (frame-perception-ally-by-tag step-fp) ctag #f))
                (define ux0 (if (hash? urec) (exact->inexact (hash-ref urec 'x ctx)) ctx))
                (define uy0 (if (hash? urec) (exact->inexact (hash-ref urec 'y cty)) cty))
                (define mx (* 0.5 (+ ux0 ctx)))
                (define my (* 0.5 (+ uy0 cty)))
                (set! pending-crawler-root (cons ctag cab))
                (set! macro-cam-bids
                      (cons (fp2:camera-bid 'crawler-reposition mx my
                                            (if (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y ctx cty) 0.90 0.92) #f 8) ; governor-param: 0.92 clears 0.86+0.05 idle hysteresis
                            macro-cam-bids))
                (set! macro-intents
                      (cons (fp2:make-intent-cmd #:source 'macro-ability #:priority 2 #:squad-or-group-id 'crawler-reposition
                                                 #:unit-tags (list ctag) #:ability-id cab #:target-kind 'point #:target-x ctx #:target-y cty)
                            macro-intents)))]))]))

    ;; Generalized Leased Worker-Scout Lifecycle (`lib/bot-runtime.rkt`):
    ;;   - Race-appropriate scout role: skip `00:30` 14-supply Drone scout in macro Zerg
    ;;     (Overlord #1 holds opening scout role).
    ;;   - Monotonic cursor: `'to-enemy-nat` -> latch `'v2-scout-nat-visited?` at `<= 9.0t` ->
    ;;     `'orbit-enemy-main` around a `sc2-grid-pathable?` 4-point `8.5t` clearance ring ->
    ;;     `'returning-home` on `(and (owm-scouted-enemy-main? b-owm) (>= orbit-steps 2))`,
    ;;     `hp+shields < 55%`, or `frame > 2128`.
    (define m-posture (m2:macro-step-output-posture m-out))
    ;; Periodic peacetime recon summon (`every 1456f / 65s` after `3:30` when enemy tech/bases are stale):
    ;; On-screen >=75e Sentry casts `hallucination-oracle (2114)` (or >=50e Overseer casts `spawn-changeling (181)`)
    ;; so `'recon-scout` (`CG 9`) continuously sweeps enemy expansions and hidden tech.
    (when (and (>= frame 4704) ; pro-data: >=4704f (3:30) midgame recon window
               (memq race '(Protoss Zerg))
               (fp2:attention-feedback-fixation-ready? fb-pre)
               (not (memq m-posture '(defend-worker-rush defend-rush)))
               (not (fp-enemy-near-th-26? step-fp))
               (let ([last-rf (hash-ref (rt-l2-scratch rt) 'v2-last-recon-cast-frame -9999)])
                 (>= (- frame (if (< frame last-rf) -9999 last-rf)) 1456)) ; pro-data: 1456f (65.0s) recon summon cadence
               (or (not b-owm)
                   (not (owm-scouted-enemy-main? b-owm))
                   (>= (owm-stale-ring-pad-count b-owm frame #:own-base-pts own-ready-th-pts #:min-stale-frames 1008) 1) ; pro-data: >=45.0s stale enemy pad
                   (>= (owm-tech-posterior-entropy b-owm) 0.50))) ; pro-data: >=0.50 unresolved enemy tech entropy
      (define recon-ab-id (if (eq? race 'Protoss) 2114 181)) ; physics: 2114 HALLUCINATION_ORACLE, 181 SPAWN_CHANGELING
      (define min-en (if (eq? race 'Protoss) 75.0 50.0)) ; physics: 75e Hallucination / 50e Changeling cost
      (define recon-caster
        (findf (lambda (u)
                 (define uid (and (hash? u) (hash-ref u 'id 0)))
                 (and uid (> uid 0)
                      (let ([usym (fast-canonical-unit-sym (unit-type-sym u))])
                        (if (eq? race 'Protoss)
                            (eq? usym 'sentry)
                            (memq usym '(overseer overseer-siege-mode))))
                      (>= (exact->inexact (safe-finite-real (hash-ref u 'energy 0.0) 0.0)) min-en)
                      (let ([ux (exact->inexact (hash-ref u 'x base-x))]
                            [uy (exact->inexact (hash-ref u 'y base-y))])
                        (and (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y ux uy)
                             (not (ormap (lambda (e)
                                           (and (combat-unit-record? e #t)
                                                (<= (fast-dist2d ux uy
                                                                 (exact->inexact (hash-ref e 'x 9999.0))
                                                                 (exact->inexact (hash-ref e 'y 9999.0)))
                                                    15.0))) ; physics: 15.0t outside active combat contact
                                         enemy-units))))))
               ally-units))
      (when recon-caster
        (define rcid (hash-ref recon-caster 'id 0)) ; physics: 0 null tag
        (set! pending-recon-cast (cons rcid recon-ab-id))
        (set-add! step-morphing-unit-tags rcid)
        (set! macro-intents
              (cons (fp2:make-intent-cmd
                     #:source 'macro-ability
                     #:priority 2 ; governor-param: P2 peacetime recon summon
                     #:squad-or-group-id 'recon-scout
                     #:unit-tags (list rcid)
                     #:ability-id recon-ab-id
                     #:target-kind 'none
                     #:target-x (exact->inexact (hash-ref recon-caster 'x base-x))
                     #:target-y (exact->inexact (hash-ref recon-caster 'y base-y)))
                    macro-intents))))
    (define (worker-hp-shield-frac w)
      (define hp-pct-ov (hash-ref w 'hp-pct #f))
      (cond
        [(and (real? hp-pct-ov)
              (not (hash-has-key? w 'shield))
              (not (hash-has-key? w 'max-shield)))
         (exact->inexact hp-pct-ov)]
        [(hash-has-key? w 'hull-hp)
         (define cur (max 0.0 (exact->inexact (safe-finite-real (hash-ref w 'hp 45.0) 45.0)))) ; physics: >=0.0 combined HP+shield
         (define mx (max 1.0 (exact->inexact (safe-finite-real (hash-ref w 'max-hp (hash-ref w 'hp-max 45.0)) 45.0)))) ; physics: >=1.0 max combined HP+shield
         (/ cur mx)]
        [else
         (define cur-hp (max 0.0 (exact->inexact (safe-finite-real (hash-ref w 'hp 45.0) 45.0)))) ; physics: >=0.0 hull HP
         (define mx-hp (max 1.0 (exact->inexact (safe-finite-real (hash-ref w 'max-hp (hash-ref w 'hp-max (max 1.0 cur-hp))) 45.0)))) ; physics: >=1.0 max hull HP
         (define cur-sh (max 0.0 (exact->inexact (safe-finite-real (hash-ref w 'shield 0.0) 0.0)))) ; physics: >=0.0 shield
         (define mx-sh (max cur-sh (exact->inexact (safe-finite-real (hash-ref w 'max-shield (hash-ref w 'shield-max 0.0)) 0.0)))) ; physics: >=0.0 max shield
         (/ (+ cur-hp cur-sh) (max 1.0 (+ mx-hp mx-sh)))])) ; physics: combined (hp+shield)/(max_hp+max_shield)
    (define near-enemy-main-th
      (findf (lambda (eb)
               (and (hash? eb)
                    (real? (hash-ref eb 'x #f))
                    (real? (hash-ref eb 'y #f))
                    (<= (fast-dist2d enemy-x enemy-y
                                     (exact->inexact (hash-ref eb 'x -999.0)) ; physics: -999 sentinel
                                     (exact->inexact (hash-ref eb 'y -999.0))) ; physics: -999 sentinel
                        8.0))) ; physics: <=8.0t enemy main TownHall match radius
             (frame-perception-enemy-ths step-fp)))
    (define (compute-enemy-main-orbit-waypoint q-idx)
      (define ex0 (if near-enemy-main-th (exact->inexact (hash-ref near-enemy-main-th 'x enemy-x)) enemy-x))
      (define ey0 (if near-enemy-main-th (exact->inexact (hash-ref near-enemy-main-th 'y enemy-y)) enemy-y))
      (define ref-x (if (> (fast-dist2d ex0 ey0 enemy-exp-x enemy-exp-y) 2.0) enemy-exp-x base-x)) ; physics: >2.0t distinct natural vector
      (define ref-y (if (> (fast-dist2d ex0 ey0 enemy-exp-x enemy-exp-y) 2.0) enemy-exp-y base-y)) ; physics: >2.0t distinct natural vector
      (define base-ang (atan (- ref-y ey0) (- ref-x ex0)))
      (define (valid-orbit-pt? px py)
        (and (placement:placement-in-playable-bounds? px py)
             (> (fast-dist2d px py ex0 ey0) 5.5) ; physics: >5.5t strictly outside solid 5x5 TownHall footprint
             (placement:sc2-grid-pathable? map-grids px py #t)
             (point-clear-of-obstacles? px py 0.65))) ; physics: 0.65t worker pathing margin
      (define (probe-quadrant qi)
        (define ang0 (+ base-ang (* (exact->inexact (modulo qi 4)) (* 0.5 pi)))) ; physics: 4-quadrant 90-deg ring
        (for*/or ([r (in-list '(8.5 9.5 7.2 10.5 6.5))] ; physics: 8.5t nominal perimeter orbit radius
                  [da (in-list '(0.0 0.35 -0.35 0.70 -0.70))]) ; governor-param: local cliff/mineral angular bypass
          (define ang (+ ang0 da))
          (define px (+ ex0 (* r (cos ang))))
          (define py (+ ey0 (* r (sin ang))))
          (and (valid-orbit-pt? px py) (cons px py))))
      (or (probe-quadrant q-idx)
          (probe-quadrant (+ q-idx 1)) ; physics: +1 adjacent quadrant fallback
          (probe-quadrant (+ q-idx 3)) ; physics: -1 adjacent quadrant fallback
          (probe-quadrant (+ q-idx 2)) ; physics: opposite quadrant fallback
          (let ([ang0 (+ base-ang (* (exact->inexact (modulo q-idx 4)) (* 0.5 pi)))]) ; physics: 90-deg ring fallback
            (cons (+ ex0 (* 8.5 (cos ang0))) ; physics: 8.5t clearance radius
                  (+ ey0 (* 8.5 (sin ang0))))))) ; physics: 8.5t clearance radius

    (define scout-st (rt-scout-state rt))
    (define cur-sw-id (hash-ref scout-st 'v2-scout-worker-id #f))
    (define cur-sw-rec (and cur-sw-id (hash-ref workers-by-id cur-sw-id #f)))
    (cond
      [cur-sw-rec
       (define swid (hash-ref cur-sw-rec 'id 0)) ; physics: 0 null tag
       (define swx (exact->inexact (hash-ref cur-sw-rec 'x base-x)))
       (define swy (exact->inexact (hash-ref cur-sw-rec 'y base-y)))
       (define d-nat (fast-dist2d swx swy enemy-exp-x enemy-exp-y))
       (define hp-frac (worker-hp-shield-frac cur-sw-rec))
       (define ph0 (hash-ref scout-st 'v2-scout-phase 'to-enemy-nat))
       ;; 1. Monotonic `'to-enemy-nat` -> `'orbit-enemy-main` latch at `dist <= 9.0t`
       (when (and (eq? ph0 'to-enemy-nat)
                  (or (hash-ref scout-st 'v2-scout-nat-visited? #f)
                      (<= d-nat 9.0))) ; physics: <=9.0t worker sight reveals enemy natural
         (hash-set! scout-st 'v2-scout-nat-visited? #t)
         (set! ph0 'orbit-enemy-main)
         (hash-set! scout-st 'v2-scout-phase 'orbit-enemy-main)
         (hash-set! scout-st 'v2-scout-orbit-idx 0) ; physics: quadrant 0 entry
         (hash-set! scout-st 'v2-scout-orbit-steps 0) ; physics: 0 completed orbit steps
         (hash-set! scout-st 'v2-scout-anchor-x swx)
         (hash-set! scout-st 'v2-scout-anchor-y swy)
         (hash-set! scout-st 'v2-scout-anchor-frame frame))
       ;; 2. Advance 4-point `8.5t` orbit cursor on `dist <= 4.0t` or `< 1.75t` displacement over `64f`
       (when (eq? ph0 'orbit-enemy-main)
         (define oidx0 (hash-ref scout-st 'v2-scout-orbit-idx 0)) ; physics: 0 default quadrant
         (define osteps0 (hash-ref scout-st 'v2-scout-orbit-steps 0)) ; physics: 0 default steps
         (define cur-wp (compute-enemy-main-orbit-waypoint oidx0))
         (define d-wp (fast-dist2d swx swy (car cur-wp) (cdr cur-wp)))
         (define ax0 (exact->inexact (hash-ref scout-st 'v2-scout-anchor-x swx)))
         (define ay0 (exact->inexact (hash-ref scout-st 'v2-scout-anchor-y swy)))
         (define af0 (hash-ref scout-st 'v2-scout-anchor-frame frame))
         (define disp (fast-dist2d swx swy ax0 ay0))
         (when (>= disp 1.75) ; physics: >=1.75t forward progress refreshes watchdog anchor
           (hash-set! scout-st 'v2-scout-anchor-x swx)
           (hash-set! scout-st 'v2-scout-anchor-y swy)
           (hash-set! scout-st 'v2-scout-anchor-frame frame))
         (when (or (<= d-wp 4.0) ; physics: <=4.0t perimeter waypoint arrival
                   (and (>= (- frame af0) 64) (< disp 1.75))) ; physics: <1.75t over 64f (~2.9s) stuck bypass
           (define next-idx (modulo (add1 oidx0) 4)) ; physics: 4-point perimeter ring
           (hash-set! scout-st 'v2-scout-orbit-idx next-idx)
           (hash-set! scout-st 'v2-scout-orbit-steps (add1 osteps0))
           (hash-set! scout-st 'v2-scout-anchor-x swx)
           (hash-set! scout-st 'v2-scout-anchor-y swy)
           (hash-set! scout-st 'v2-scout-anchor-frame frame)))
       ;; 3. Automatic transition -> `'returning-home`
       (when (and (not (eq? ph0 'returning-home))
                  (or (and (>= (hash-ref scout-st 'v2-scout-orbit-steps 0) 3) ; pro-data: >=3 orbit legs sweep back-of-main tech pocket
                           (or (and b-owm (owm-scouted-enemy-main? b-owm))
                               (hash? near-enemy-main-th)))
                      (< hp-frac 0.55) ; pro-data: <55% HP+shields evacuates scout before death
                      (> frame 2128) ; pro-data: >95.0s (2128f) opening scout return cutoff
                      (memq m-posture '(defend-worker-rush defend-rush))))
         (set! ph0 'returning-home)
         (hash-set! scout-st 'v2-scout-phase 'returning-home))
       (cond
         [(eq? ph0 'returning-home)
          (if (<= (min-dist-to-own-th swx swy) 14.0) ; physics: <=14.0t safely inside own ready TownHall gather zone
              (begin
                (hash-remove! scout-st 'v2-scout-worker-id)
                (hash-remove! scout-st 'v2-scout-phase)
                (hash-remove! ret-wht swid))
              (unless (hash-has-key? ret-wht swid)
                (hash-set! ret-wht swid -1000)))] ; governor-param: -1000 immediate return MOVE trigger
         [else
          (set-add! claimed-builders swid)
          (define oidx (hash-ref scout-st 'v2-scout-orbit-idx 0)) ; physics: 0 default quadrant
          (define wp-pt
            (if (eq? ph0 'to-enemy-nat)
                (cons enemy-exp-x enemy-exp-y)
                (compute-enemy-main-orbit-waypoint oidx)))
          (define wp-key (cons ph0 oidx))
          (define prev-key (hash-ref scout-st 'v2-scout-last-wp-key #f))
          (define last-cmd-f (hash-ref scout-st 'v2-scout-last-cmd-frame -1000)) ; governor-param: -1000 unissued sentinel
          (define last-att-f (hash-ref scout-st 'v2-scout-last-attempt-frame -1000)) ; governor-param: -1000 unattempted sentinel
          (define sw-idle?
            (zero? (safe-nonneg-int (hash-ref cur-sw-rec 'order-ability-id 0) 0))) ; physics: 0 idle worker order
          (when (and (>= (- frame last-att-f) 24) ; governor-param: 24f (~1.1s) retry guard
                     (or (and (not (equal? wp-key prev-key))
                              (>= (- frame last-cmd-f) 24)) ; governor-param: 24f waypoint transition steer
                         (>= (- frame last-cmd-f) 112) ; governor-param: 112f (5.0s) minimap cruise cadence
                         (and sw-idle? (>= (- frame last-cmd-f) 48)))) ; governor-param: 48f idle scout recovery
            (hash-set! scout-st 'v2-scout-last-attempt-frame frame)
            (set! pending-scout-commit (vector swid ph0 oidx))
            (set! macro-intents
                  (cons (fp2:make-intent-cmd
                         #:source 'macro-scout
                         #:priority 3 ; governor-param: P3 worker scout waypoint
                         #:squad-or-group-id 'worker-scout
                         #:unit-tags (list swid)
                         #:ability-id 16 ; physics: SC2 MOVE
                         #:target-kind 'point
                         #:target-x (car wp-pt)
                         #:target-y (cdr wp-pt))
                        macro-intents)))])]
      ;; Acquire single opening scout (`672 <= frame <= 2016`) for Terran/Protoss (and Zerg cheese only;
      ;; macro Zerg skips `00:30` 14-supply Drone scout since Overlord #1 holds the opening scout role).
      [(and (>= frame 672) ; pro-data: ~30.0s standard 14-Probe / 17-SCV scout window
            (<= frame 2016) ; pro-data: ~90.0s opening scout dispatch cutoff
            (not (and (eq? race 'Zerg) (not (cheese-mode-active? rt))))
            (not (hash-ref scout-st 'v2-scout-dispatched? #f))
            (not (memq m-posture '(defend-worker-rush defend-rush)))
            (not (and b-owm (owm-scouted-enemy-main? b-owm)))
            (>= (length workers) 14) ; pro-data: >=14 workers before sending worker scout
            (or (eq? (fp2:attention-feedback-focused-region-id fb-pre) 'worker-scout-bind)
                (>= (- frame (hash-ref scout-st 'v2-scout-last-attempt-frame -1000)) 24))) ; governor-param: 24f retry debounce
       (define new-sw (pick-builder-worker enemy-exp-x enemy-exp-y #f))
       (when new-sw
         (define swid (hash-ref new-sw 'id 0)) ; physics: 0 null tag
         (define swx (exact->inexact (hash-ref new-sw 'x base-x)))
         (define swy (exact->inexact (hash-ref new-sw 'y base-y)))
         (define sw-on-cam-fix?
           (and (fp2:attention-feedback-fixation-ready? fb-pre)
                (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y swx swy)))
         (when (and (> swid 0) (not (set-member? bound-cg09-tags swid)))
           (cond
             [sw-on-cam-fix?
              (fp2:attention-controller-bind-control-group! ctrl 9 (list swid) #:append? #t)] ; governor-param: CG 9 scout bind
             [(not (ormap (lambda (cb) (eq? (fp2:camera-bid-region-id cb) 'worker-scout-bind)) macro-cam-bids))
              (set! macro-cam-bids
                    (cons (fp2:camera-bid 'worker-scout-bind swx swy 0.86 #f 8) ; governor-param: 0.86 salience / 8f scout bind glance
                          macro-cam-bids))]))
         (define init-nat-done? (<= (fast-dist2d swx swy enemy-exp-x enemy-exp-y) 9.0)) ; physics: <=9.0t already at enemy nat
         (define init-ph (if init-nat-done? 'orbit-enemy-main 'to-enemy-nat))
         (define init-wp
           (if init-nat-done?
               (compute-enemy-main-orbit-waypoint 0) ; physics: quadrant 0 entry
               (cons enemy-exp-x enemy-exp-y)))
         (set! pending-scout-wid swid)
         (set! pending-scout-commit (vector swid init-ph 0)) ; physics: quadrant 0 initial cursor
         (hash-set! scout-st 'v2-scout-last-attempt-frame frame)
         (hash-set! scout-st 'v2-scout-phase init-ph)
         (hash-set! scout-st 'v2-scout-nat-visited? init-nat-done?)
         (hash-set! scout-st 'v2-scout-orbit-idx 0) ; physics: quadrant 0 initial cursor
         (hash-set! scout-st 'v2-scout-orbit-steps 0) ; physics: 0 initial orbit steps
         (hash-set! scout-st 'v2-scout-anchor-x swx)
         (hash-set! scout-st 'v2-scout-anchor-y swy)
         (hash-set! scout-st 'v2-scout-anchor-frame frame)
         (set! macro-intents
               (cons (fp2:make-intent-cmd
                      #:source 'macro-scout
                      #:priority 3 ; governor-param: P3 worker scout waypoint
                      #:squad-or-group-id 'worker-scout
                      #:unit-tags (list swid)
                      #:ability-id 16 ; physics: SC2 MOVE
                      #:target-kind 'point
                      #:target-x (car init-wp)
                      #:target-y (cdr init-wp))
                     macro-intents)))])

    ;; Periodic (`every 224f`) Safe Staging `RALLY_UNITS` (`3673`) on already-bound `CG 5..7` producers:
    ;; Syncs completed combat facilities directly to the forward-most safe Natural/3rd choke staging ring.
    (define last-rally-f (hash-ref (rt-l2-scratch rt) 'v2-last-prod-rally-frame -1000)) ; governor-param: -1000 initial un-rallied sentinel
    (define eff-last-rally-f (if (< frame last-rally-f) -1000 last-rally-f)) ; governor-param: rewind-safe rally timestamp
    (when (and (not zero-econ-last-stand?)
               (>= (- frame eff-last-rally-f) 224)) ; governor-param: 224f (10.0s) producer rally sync cadence
      (define bound-cg47-tags
        (for*/seteqv ([cg (in-list '(4 5 6 7))] ; governor-param: CG 4 Zerg Hatcheries + CG 5..7 combat facilities
                      [t (in-list (hash-ref bound-cg-ht cg '()))])
          t))
      (unless (set-empty? bound-cg47-tags)
        (define prod-rally-ht
          (let ([existing (hash-ref (rt-l2-scratch rt) 'v2-prod-rally-ht #f)])
            (if (hash? existing)
                existing
                (let ([ht (make-hasheqv)])
                  (hash-set! (rt-l2-scratch rt) 'v2-prod-rally-ht ht)
                  ht))))
        (define (bldg-flying? b)
          (or (eq? (hash-ref b 'flying? #f) #t) (eq? (hash-ref b 'is-flying #f) #t)))
        (define (ready-safe-th-at? px py)
          (and (ormap (lambda (th)
                        (and (hash? th) (bldg-ready? th) (not (bldg-flying? th))
                             (<= (fast-dist2d px py (exact->inexact (hash-ref th 'x base-x)) (exact->inexact (hash-ref th 'y base-y))) 8.0))) ; physics: <=8.0t TownHall match
                      (frame-perception-ally-ths step-fp))
               (not (ormap (lambda (e)
                             (and (combat-unit-record? e)
                                  (<= (fast-dist2d px py (exact->inexact (hash-ref e 'x 9999.0)) (exact->inexact (hash-ref e 'y 9999.0))) 18.0))) ; physics: 18.0t safe staging perimeter
                           enemy-units))))
        (define anch-xy
          (cond [(ready-safe-th-at? third-x third-y) (cons third-x third-y)]
                [(ready-safe-th-at? nat-x nat-y) (cons nat-x nat-y)]
                [else (cons base-x base-y)]))
        (define ax0 (car anch-xy))
        (define ay0 (cdr anch-xy))
        (define goal-x (if (and (= ax0 base-x) (= ay0 base-y)) nat-x enemy-x))
        (define goal-y (if (and (= ax0 base-x) (= ay0 base-y)) nat-y enemy-y))
        (define base-ang (atan (- goal-y ay0) (- goal-x ax0)))
        (define stage-xy
          (or (for*/or ([r (in-list '(6.5 7.5 5.5 8.5))] ; physics: 6.5t nominal choke staging ring outside TownHall
                        [da (in-list '(0.0 0.35 -0.35 0.70 -0.70))]) ; governor-param: obstacle bypass fan
                (define rx (+ ax0 (* r (cos (+ base-ang da)))))
                (define ry (+ ay0 (* r (sin (+ base-ang da)))))
                (and (placement:placement-in-playable-bounds? rx ry)
                     (placement:sc2-grid-pathable? map-grids rx ry #t)
                     (point-clear-of-obstacles? rx ry 0.85) ; physics: 0.85t unit rally clearance
                     (cons rx ry)))
              (cons (+ ax0 (* 6.0 (cos base-ang))) (+ ay0 (* 6.0 (sin base-ang)))))) ; physics: 6.0t fallback vector
        (define sx (car stage-xy))
        (define sy (cdr stage-xy))
        (define due-bids
          (for/list ([b (in-list non-tumor-ally-bldgs)]
                     #:when (and (hash? b)
                                 (let ([bid (hash-ref b 'id 0)]) ; physics: 0 null tag
                                   (and (> bid 0) ; physics: positive structure tag
                                        (set-member? bound-cg47-tags bid)
                                        (bldg-ready? b)
                                        (not (bldg-flying? b))
                                        (memq (fast-canonical-structure-sym (unit-type-sym b))
                                              '(barracks factory starport gateway robotics-facility stargate
                                                hatchery lair hive))
                                        (let ([prev (hash-ref prod-rally-ht bid #f)])
                                          (not (and (pair? prev)
                                                    (<= (fast-dist2d sx sy (car prev) (cdr prev)) 6.5)))))))) ; physics: <=6.5t already rallied to staging ring
            (hash-ref b 'id 0))) ; physics: 0 null tag
        (cond
          [(null? due-bids)
           (hash-set! (rt-l2-scratch rt) 'v2-last-prod-rally-frame frame)]
          [else
           (define onscreen-stage? (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y sx sy)) ; physics: 24x18 viewport match
           (define last-att-f (hash-ref (rt-l2-scratch rt) 'v2-last-prod-rally-attempt-frame -1000)) ; governor-param: -1000 unattempted sentinel
           (define eff-att-f (if (< frame last-att-f) -1000 last-att-f)) ; governor-param: rewind-safe attempt timestamp
           (when (or onscreen-stage?
                     (and (not (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y sx sy))
                          (<= (fp2:attention-feedback-spm-rolling-60s fb-pre) 38.0) ; pro-data: <=38.0 SPM headroom ceiling
                          (>= (- frame eff-att-f) 48))) ; governor-param: 48f off-screen rally attempt debounce
             (unless onscreen-stage?
               (hash-set! (rt-l2-scratch rt) 'v2-last-prod-rally-attempt-frame frame))
             (set! pending-prod-rally (vector due-bids sx sy))
             (set! macro-intents
                   (cons (fp2:make-intent-cmd
                          #:source 'macro-rally
                          #:priority 2 ; governor-param: P2 staging rally sync outranks idle base-tour
                          #:squad-or-group-id (per-base-macro-id-at sx sy)
                          #:unit-tags due-bids
                          #:ability-id 3673 ; physics: AbilityId.RALLY_UNITS = 3673
                          #:target-kind 'point
                          #:target-x sx
                          #:target-y sy)
                         macro-intents)))]))))

  ;; Global Action-Modality Supply Depot Lowering (`556`):
  ;; Emits `556 (MORPH_SUPPLYDEPOT_LOWER)` for any completed raised `SupplyDepot` (even off-screen,
  ;; triggering a brief per-base Fair-Play camera glance in peacetime) whenever `0` enemy combat
  ;; ground units are within `9.0t` (ignoring `< 3` passive enemy worker scouts).
  (when (pair? ally-bldgs)
    (define door-st (rt-door-state rt))
    (define depot-lower-ht
      (let ([existing (hash-ref door-st 'v2-depot-lower-ht #f)])
        (if (hash? existing)
            existing
            (let ([ht (make-hasheqv)])
              (hash-set! door-st 'v2-depot-lower-ht ht)
              ht))))
    (define (enemy-flying-rec? e esym)
      (or (eq? (hash-ref e 'flying? #f) #t)
          (eq? (hash-ref e 'is-flying #f) #t)
          (memq esym '(overlord overseer observer warp-prism
                       medivac viking-fighter banshee liberator liberator-ag raven battlecruiser
                       phoenix void-ray oracle carrier tempest mothership
                       mutalisk corruptor viper brood-lord))))
    (define (depot-safe-to-lower-at? dx dy)
      (define near-combat-gnd 0) ; physics: 0 initial nearby enemy combat ground count
      (define near-workers 0) ; physics: 0 initial nearby enemy worker count
      (for ([e (in-list enemy-units)] #:when (hash? e))
        (define ex (exact->inexact (hash-ref e 'x 9999.0))) ; physics: 9999 off-map sentinel
        (define ey (exact->inexact (hash-ref e 'y 9999.0))) ; physics: 9999 off-map sentinel
        (when (<= (fast-dist2d dx dy ex ey) 9.0) ; physics: 9.0t Supply Depot raise/lower safety radius
          (define esym (fast-canonical-unit-sym (unit-type-sym e)))
          (unless (or (enemy-flying-rec? e esym)
                      (memq esym '(larva egg cocoon mule changeling
                                   changeling-zealot changeling-marine-shield changeling-marine changeling-zergling changeling-zergling-wings)))
            (if (memq esym '(scv probe drone))
                (set! near-workers (add1 near-workers))
                (set! near-combat-gnd (add1 near-combat-gnd))))))
      (and (zero? near-combat-gnd)
           (< near-workers 3))) ; pro-data: ignore <3 passive enemy worker scouts
    (define safe-raised-depots
      (for/list ([b (in-list ally-bldgs)]
                 #:when (and (hash? b)
                             (> (hash-ref b 'id 0) 0) ; physics: positive building tag
                             (eq? (unit-type-sym b) 'supply-depot)
                             (not (eq? (hash-ref b 'lowered? #f) #t))
                             (not (eq? (hash-ref b 'in-transit? #f) #t))
                             (>= (exact->inexact (hash-ref b 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS) ; physics: 1.0 completed default
                             (>= (- frame (hash-ref depot-lower-ht (hash-ref b 'id 0) -1000)) 24) ; pro-data: 24f per-depot toggle debounce
                             (depot-safe-to-lower-at?
                              (exact->inexact (hash-ref b 'x base-x))
                              (exact->inexact (hash-ref b 'y base-y)))))
        b))
    (when (pair? safe-raised-depots)
      (define fb-cam (fp2:attention-controller-feedback ctrl))
      (define cx-cur (fp2:attention-feedback-cam-x fb-cam))
      (define cy-cur (fp2:attention-feedback-cam-y fb-cam))
      (define primary-dep
        (or (findf (lambda (b)
                     (fp2:in-fairplay-viewport?
                      cx-cur cy-cur
                      (exact->inexact (hash-ref b 'x base-x))
                      (exact->inexact (hash-ref b 'y base-y))))
                   safe-raised-depots)
            (car safe-raised-depots)))
      (define bx0 (exact->inexact (hash-ref primary-dep 'x base-x)))
      (define by0 (exact->inexact (hash-ref primary-dep 'y base-y)))
      (define onscreen-dep?
        (fp2:in-fairplay-viewport? cx-cur cy-cur bx0 by0))
      (define active-combat-seen?
        (or (ormap combat-unit-record? enemy-units)
            (fp-enemy-near-th-26? step-fp)
            (and m-out (memq (m2:macro-step-output-posture m-out) '(defend-worker-rush defend-rush)))
            (>= (length (frame-perception-enemy-workers step-fp)) 3))) ; pro-data: >=3 enemy workers marks worker rush
      ;; Never emit off-screen MORPH_SUPPLYDEPOT_LOWER (556) during combat so it never steals camera bids!
      (when (or onscreen-dep? (not active-combat-seen?))
        (define batch-deps
          (filter (lambda (b)
                    (define dbx (exact->inexact (hash-ref b 'x base-x)))
                    (define dby (exact->inexact (hash-ref b 'y base-y)))
                    (and (<= (fast-dist2d bx0 by0 dbx dby) 14.0) ; physics: <=14.0t co-screen wall/base Depot batch radius
                         (or (not onscreen-dep?)
                             (fp2:in-fairplay-viewport? cx-cur cy-cur dbx dby))))
                  safe-raised-depots))
        (define batch-bids (map (lambda (b) (hash-ref b 'id 0)) batch-deps)) ; physics: 0 null tag
        (define ths-dep (frame-perception-ally-ths step-fp))
        (define dep-macro-reg
          (if (pair? ths-dep)
              (let-values ([(bi _bd)
                            (for/fold ([bi 1] [bd +inf.0]) ; physics: 1-based base index
                                      ([th (in-list ths-dep)] [idx (in-naturals 1)]) ; physics: 1-based base index
                              (define d (fast-dist2d bx0 by0
                                                     (exact->inexact (hash-ref th 'x base-x))
                                                     (exact->inexact (hash-ref th 'y base-y))))
                              (if (< d bd) (values idx d) (values bi bd)))])
                (string->symbol (format "base-macro-~a" bi)))
              'base-macro-1))
        (when (pair? batch-bids)
          (set! pending-depot-lower-bids batch-bids)
          (set! macro-intents
                (cons (fp2:make-intent-cmd
                       #:source 'macro-ability
                       #:priority (if active-combat-seen? 3 1) ; governor-param: P1 peacetime glance vs P3 non-preempting during combat
                       #:squad-or-group-id dep-macro-reg
                       #:unit-tags batch-bids
                       #:ability-id 556 ; physics: AbilityId.MORPH_SUPPLYDEPOT_LOWER = 556
                       #:target-kind 'none
                       #:target-x bx0
                       #:target-y by0)
                      macro-intents))))))

  ;; ---------------------------------------------------------------------------
  ;; Stage 3: Worker Saturation Policy (`wsat:evaluate-worker-saturation-policy!`)
  ;; ---------------------------------------------------------------------------
  (define ally-combat-sup (frame-perception-ally-army-supply step-fp))
  (define bunker-cargo-sup
    (for/sum ([b (in-list ally-bldgs)]
              #:when (and (hash? b)
                          (eq? (fast-canonical-structure-sym (unit-type-sym b)) 'bunker)))
      (exact->inexact (safe-nonneg-int (hash-ref b 'cargo-space-taken 0) 0)))) ; physics: garrisoned Bunker cargo supply
  (define eff-home-def-sup (+ ally-combat-sup bunker-cargo-sup))
  ;; Determine emergency worker-defense lease when <4 supply faces hostile in-base threats.
  ;; Ignores <3 passive enemy scout workers unless constructing a proxy (<22.0t) or actively attacking.
  (define enemy-workers-22t
    (filter (lambda (e)
              (and (hash? e)
                   (memq (fast-canonical-unit-sym (unit-type-sym e)) '(probe scv drone))
                   (<= (min-dist-to-own-th (exact->inexact (hash-ref e 'x 9999.0))
                                           (exact->inexact (hash-ref e 'y 9999.0)))
                       22.0))) ; physics: 22.0t TownHall worker-scout / proxy perimeter
            enemy-units))
  (define enemy-w-cnt-22t (length enemy-workers-22t))
  (define (enemy-worker-hostile-22t? ew ex ey)
    (define ew-ords (hash-ref ew 'orders '()))
    (define ew-ord0 (and (list? ew-ords) (pair? ew-ords) (hash? (car ew-ords)) (car ew-ords)))
    (define ew-ab
      (let ([top-ab (safe-nonneg-int (hash-ref ew 'order-ability-id 0) 0)])
        (if (> top-ab 0) top-ab
            (if ew-ord0 (safe-nonneg-int (hash-ref ew-ord0 'ability-id (hash-ref ew-ord0 'ability_id 0)) 0) 0))))
    (or (>= enemy-w-cnt-22t 3) ; pro-data: >=3 enemy workers marks worker rush
        (hash-has-key? V2-BUILD-SYM-BY-ABILITY ew-ab)
        (memv ew-ab '(23 24 3674)) ; physics: SC2 ATTACK ability IDs
        (ormap (lambda (eb)
                 (and (hash? eb)
                      (< (exact->inexact (hash-ref eb 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS)
                      (let ([ebx (exact->inexact (hash-ref eb 'x 9999.0))]
                            [eby (exact->inexact (hash-ref eb 'y 9999.0))])
                        (and (<= (min-dist-to-own-th ebx eby) 22.0) ; physics: <=22.0t proxy structure
                             (<= (fast-dist2d ex ey ebx eby) 6.0))))) ; physics: <=6.0t active proxy builder
               enemy-bldgs)
        (ormap (lambda (a)
                 (define aid (and (hash? a) (hash-ref a 'id 0)))
                 (and aid (> aid 0)
                      (<= (- frame (hash-ref ally-dmg-frame-ht aid -9999)) 24) ; physics: <=24f (~1.1s) recent HP loss
                      (<= (fast-dist2d ex ey
                                       (exact->inexact (hash-ref a 'x -9999.0))
                                       (exact->inexact (hash-ref a 'y -9999.0)))
                          3.0))) ; physics: <=3.0t worker melee/probe attack contact
               (append workers ally-bldgs))))
  (define in-base-enemies
    (filter (lambda (e)
              (and (hash? e)
                   (not (eq? (hash-ref e 'is-hallucination #f) #t))
                   (not (eq? (hash-ref e 'hallucination? #f) #t))
                   (let* ([esym (fast-canonical-unit-sym (unit-type-sym e))]
                          [ex (exact->inexact (hash-ref e 'x 9999.0))]
                          [ey (exact->inexact (hash-ref e 'y 9999.0))])
                     (and (not (memq esym '(overlord overseer overseer-siege-mode observer observer-siege-mode
                                            overlord-transport larva egg cocoon adept-phase-shift
                                            changeling changeling-zealot changeling-marine
                                            changeling-marine-shield changeling-zergling changeling-zergling-wings)))
                          (if (memq esym '(probe scv drone))
                              (and (<= (min-dist-to-own-th ex ey) 22.0)
                                   (enemy-worker-hostile-22t? e ex ey))
                              (<= (min-dist-to-own-th ex ey) 16.0)))))) ; physics: 16.0t combat breach perimeter
            (append enemy-units enemy-bldgs)))
  (define proxy-wset-all (rt-cheese-proxy-worker-tags rt))
  (define active-scout-wid-now (hash-ref scout-st-top 'v2-scout-worker-id #f))
  (define prev-sticky-def-tags (hash-ref (rt-l2-scratch rt) 'v2-sticky-def-worker-tags '()))
  (define (def-worker-base-eligible? w)
    (define wid (hash-ref w 'id 0)) ; physics: 0 null tag
    (and (> wid 0) ; physics: positive worker tag
         (not (set-member? claimed-builders wid))
         (not (set-member? proxy-wset-all wid))
         (not (and active-scout-wid-now (= wid active-scout-wid-now)))
         (not (and pending-scout-wid (= wid pending-scout-wid)))
         (not (hash-has-key? ret-wht wid))
         (> (unit-total-hp-and-shield w) SC2-FIGHTING-WORKER-DISENGAGE-HP)))
  (define enemy-w-cnt-15t
    (count (lambda (e)
             (and (hash? e)
                  (memq (fast-canonical-unit-sym (unit-type-sym e)) '(probe scv drone))
                  (let ([ex (exact->inexact (hash-ref e 'x 9999.0))] ; physics: off-map sentinel
                        [ey (exact->inexact (hash-ref e 'y 9999.0))]) ; physics: off-map sentinel
                    (or (<= (fast-dist2d base-x base-y ex ey) 15.0) ; physics: 15.0t Main TownHall worker-rush perimeter
                        (<= (min-dist-to-own-th ex ey) 15.0))))) ; physics: 15.0t owned TownHall worker-rush perimeter
           enemy-units))
  (define active-worker-rush-hold?
    (or (and m-out (eq? (m2:macro-step-output-posture m-out) 'defend-worker-rush))
        (<= frame (hash-ref (rt-l2-scratch rt) 'v2-worker-rush-latch-until-frame -1))
        (>= enemy-w-cnt-15t 3))) ; pro-data: >=3 enemy workers within 15.0t of Main TownHall retains healthy defenders
  (define pre-combat-worker-rush?
    (and (< eff-home-def-sup 0.5) ; physics: 0 live combat units yet (pure worker-vs-worker rush defense)
         (or active-worker-rush-hold?
             (>= enemy-w-cnt-22t 3)))) ; pro-data: >=3 enemy workers marks worker rush
  (define plateau-th-recs
    (let ([ths0 (filter (lambda (th)
                          (and (hash? th)
                               (>= (exact->inexact (hash-ref th 'build-progress 1.0)) 0.85) ; pro-data: >=0.85 nearly-ready TownHall
                               (not (eq? (hash-ref th 'flying? #f) #t))
                               (not (eq? (hash-ref th 'is-flying #f) #t))))
                        (frame-perception-ally-ths step-fp))])
      (if (pair? ths0) ths0 (list (hasheq 'x base-x 'y base-y)))))
  (define (worker-within-th-plateau-leash? rec max-d)
    (and (hash? rec)
         (let ([rx (exact->inexact (hash-ref rec 'x base-x))]
               [ry (exact->inexact (hash-ref rec 'y base-y))]
               [rz (hash-ref rec 'z #f)])
           (for/or ([th (in-list plateau-th-recs)])
             (define thx (exact->inexact (hash-ref th 'x base-x)))
             (define thy (exact->inexact (hash-ref th 'y base-y)))
             (define thz (hash-ref th 'z #f))
             (and (<= (fast-dist2d rx ry thx thy) max-d)
                  (or (not (real? rz))
                      (not (real? thz))
                      (< (abs (- (exact->inexact rz) (exact->inexact thz))) 0.45))))))) ; physics: <0.45t same cliff plateau
  (define (within-def-worker-leash? rec)
    (if pre-combat-worker-rush?
        (worker-within-th-plateau-leash? rec 11.5) ; physics: <=11.5t same-plateau worker-rush leash inside 16t viewport
        (<= (min-dist-to-own-th (exact->inexact (hash-ref rec 'x base-x))
                                (exact->inexact (hash-ref rec 'y base-y)))
            22.0))) ; physics: <=22.0t post-combat TownHall chase leash
  (define eff-in-base-enemies
    (if pre-combat-worker-rush?
        (filter (lambda (e)
                  (define es (fast-canonical-unit-sym (unit-type-sym e)))
                  (if (memq es '(probe scv drone))
                      (worker-within-th-plateau-leash? e 11.5) ; physics: ignore down-ramp kiting enemy workers beyond 11.5t plateau
                      #t))
                in-base-enemies)
        in-base-enemies))
  (define lone-worker-harass-only?
    (and (not active-worker-rush-hold?)
         (< enemy-w-cnt-22t 3) ; pro-data: <3 enemy workers is lone harass/proxy, not rush
         (for/and ([e (in-list in-base-enemies)])
           (memq (fast-canonical-structure-sym (fast-canonical-unit-sym (unit-type-sym e)))
                 '(probe scv drone pylon assimilator refinery extractor)))))
  (define worker-def-sup-cap
    (if active-worker-rush-hold?
        (max 8.0 (* 1.25 (exact->inexact (max 3 enemy-w-cnt-15t)))) ; pro-data: hold worker defenders until combat supply covers worker rush
        4.0)) ; physics: <4.0 supply standard early defense gap
  (define zerg-live-or-morphing-lings
    (+ (for/sum ([u (in-list ally-units)] #:when (hash? u))
         (define us (fast-canonical-unit-sym (unit-type-sym u)))
         (cond
           [(eq? us 'zergling) 1] ; physics: +1 live Zergling
           [(eq? (unit-type-sym u) 'egg)
            (define oab0 (safe-nonneg-int (hash-ref u 'order-ability-id 0) 0)) ; physics: 0 idle order default
            (define ords (hash-ref u 'orders #f))
            (if (or (= oab0 1343) ; physics: 1343 = LARVATRAIN_ZERGLING
                    (and (list? ords)
                         (for/or ([o (in-list ords)])
                           (= (cond [(exact-integer? o) o]
                                    [(hash? o) (safe-nonneg-int (hash-ref o 'ability-id (hash-ref o 'ability_id 0)) 0)]
                                    [else 0])
                              1343)))) ; physics: 1343 = LARVATRAIN_ZERGLING
                2 ; physics: +2 morphing Zerglings per Zergling egg
                0)] ; physics: 0 non-Zergling egg
           [else 0])) ; physics: 0 non-Zergling unit
       (if (for/or ([mi (in-list macro-intents)])
             (= (fp2:intent-cmd-ability-id mi) 1343)) ; physics: 1343 = LARVATRAIN_ZERGLING queued this step
           2 ; physics: +2 same-step Zerglings queued
           0))) ; physics: 0 same-step Zergling queue
  (define zerg-pool-recs
    (if (eq? race 'Zerg)
        (filter (lambda (b)
                  (and (hash? b)
                       (eq? (fast-canonical-structure-sym (unit-type-sym b)) 'spawning-pool)))
                ally-bldgs)
        '()))
  (define zerg-has-pool? (pair? zerg-pool-recs))
  (define zerg-pool-ready?
    (and zerg-has-pool?
         (ormap (lambda (b)
                  (>= (exact->inexact (hash-ref b 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS))
                zerg-pool-recs)))
  (define zerg-live-lings
    (if (eq? race 'Zerg)
        (count (lambda (u)
                 (and (hash? u)
                      (eq? (fast-canonical-unit-sym (unit-type-sym u)) 'zergling)))
               ally-units)
        0)) ; physics: 0 live Zerglings outside Zerg
  (define zerg-vital-bldg-below-55?
    (and (eq? race 'Zerg)
         (for/or ([b (in-list ally-bldgs)] #:when (hash? b))
           (define bsym (fast-canonical-structure-sym (unit-type-sym b)))
           (define bid (hash-ref b 'id 0)) ; physics: 0 null building tag
           (and (memq bsym '(hatchery lair hive spawning-pool))
                (> bid 0) ; physics: positive building tag
                (or (hash-has-key? b 'hp) (hash-has-key? b 'health))
                (<= (- frame (hash-ref ally-dmg-frame-ht bid -9999)) 48) ; physics: <=48f recent actual HP drop required
                (let* ([bhp (exact->inexact (safe-finite-real (hash-ref b 'hp (hash-ref b 'health 1.0)) 1.0))]
                       [bp (max 0.0 (min 1.0 (exact->inexact (safe-finite-real (hash-ref b 'build-progress 1.0) 1.0))))] ; physics: [0,1] construction progress
                       [raw-mhp (exact->inexact
                                 (safe-finite-real
                                  (hash-ref b 'max-hp (hash-ref b 'health-max (hash-ref b 'max-health 0.0)))
                                  0.0))] ; physics: 0.0 unpopulated max-hp sentinel
                       [eff-mhp (if (> raw-mhp 0.0)
                                    raw-mhp
                                    (if (eq? bsym 'spawning-pool) 900.0 1500.0))] ; sc2-constant: 900 SpawningPool / 1500 Hatchery HP
                       [exp-mhp (max 1.0 (* eff-mhp (+ 0.10 (* 0.90 bp))))]) ; sc2-constant: SC2 buildings start at 10% HP and scale linearly to 100%
                  (< (/ bhp exp-mhp) 0.55)))))) ; governor-param: <0.55 normalized construction-expected HP emergency threshold
  (define n-plateau-drones-pre
    (if (and (eq? race 'Zerg) active-worker-rush-hold?)
        (count (lambda (w)
                 (and (def-worker-base-eligible? w)
                      (worker-within-th-plateau-leash? w 11.5))) ; physics: <=11.5t same-plateau Drone count
               workers)
        0)) ; physics: 0 outside Zerg worker rush
  (define n-rushers-pre
    (max (length eff-in-base-enemies)
         (if (and active-worker-rush-hold? (pair? eff-in-base-enemies)) enemy-w-cnt-15t 0))) ; physics: 0 floor
  (define zerg-prepool-kite-preserve?
    (and (eq? race 'Zerg)
         pre-combat-worker-rush?
         (not zerg-pool-ready?)
         (pair? eff-in-base-enemies)
         (not zerg-vital-bldg-below-55?)
         (< (- n-plateau-drones-pre n-rushers-pre) 4))) ; governor-param: kite immediately upon worker-rush unless Drones outnumber rushers by >=4
  (define cur-mins-def (safe-nonneg-int (hash-ref obs 'minerals 0) 0)) ; physics: 0M floor
  (define zerg-min-keep-target
    (cond
      [(not (eq? race 'Zerg)) 0] ; physics: 0 Zerg pool reserve on Terran/Protoss
      [zerg-prepool-kite-preserve?
       5] ; pro-data: keep >=5 unthreatened miners harvesting toward Pool + 150M 6-Zergling pop while kiting pre-Pool
      [(and zerg-pool-ready?
            active-worker-rush-hold?
            (< zerg-live-lings 4) ; physics: <4 live Zerglings (wait for 4..6 Ling synchronized surround)
            (< (+ n-plateau-drones-pre (* 2 zerg-live-lings)) ; physics: Drones + 2*Zerglings fighting strength
               (max enemy-w-cnt-15t (length eff-in-base-enemies))))
       4] ; pro-data: keep >=4 miners when outnumbered post-Pool until >=4 Zerglings hatch
      [(and (not zerg-has-pool?)
            (< cur-mins-def 200) ; sc2-constant: 200M SpawningPool build cost
            (< zerg-live-or-morphing-lings 2)) ; physics: <2 live or morphing Zerglings
       3] ; pro-data: keep >=3 Zerg miners before SpawningPool exists so Pool starts <=48s
      [(and zerg-has-pool?
            (not zerg-pool-ready?)
            (< cur-mins-def 100) ; sc2-constant: 100M for 2x50M (4 Zerglings) on Pool completion
            (< zerg-live-or-morphing-lings 4)) ; physics: <4 live or morphing Zerglings
       2] ; pro-data: keep >=2 Zerg miners while SpawningPool is incomplete up to 100M
      [(and zerg-pool-ready?
            (< cur-mins-def 50) ; sc2-constant: 50M needed to morph 1st Zergling pair
            (< zerg-live-or-morphing-lings 2)) ; physics: <2 live or morphing Zerglings
       2] ; physics: keep >=2 Zerg miners when Pool is complete and <50M
      [else 0]))
  (define zerg-pool-ling-bank-reserve? (> zerg-min-keep-target 0))
  (define leased-def-worker-tags
    (cond
      [(and (< eff-home-def-sup worker-def-sup-cap)
            (or (pair? eff-in-base-enemies)
                (and active-worker-rush-hold? (not pre-combat-worker-rush?) (pair? prev-sticky-def-tags)))
            (pair? workers))
       (define elig-ws
         (filter (lambda (w)
                   (and (def-worker-base-eligible? w)
                        (or (not pre-combat-worker-rush?)
                            (worker-within-th-plateau-leash? w 11.5)))) ; physics: count only <=11.5t same-plateau miners toward keep-miners
                 workers))
       (define n-avail (length elig-ws))
       (define n-rushers (max (length eff-in-base-enemies) (if (and active-worker-rush-hold? (pair? eff-in-base-enemies)) enemy-w-cnt-15t 0)))
       (define zerg-min-keep (min n-avail zerg-min-keep-target))
       (define keep-miners
         (max zerg-min-keep (if (>= n-rushers 8) 0 (min 6 n-avail)))) ; physics: keep >=6 miners unless >=8-unit all-in
       (define max-pull-avail (max 0 (- n-avail keep-miners))) ; physics: >=0 pullable workers preserving keep-miners
       (define healthy-prev-cnt
         (if active-worker-rush-hold?
             (count (lambda (pwid)
                      (define pw (hash-ref workers-by-id pwid #f))
                      (and pw (def-worker-base-eligible? pw)
                           (within-def-worker-leash? pw)))
                    prev-sticky-def-tags)
             0)) ; physics: 0 retained floor outside active worker rush
       (define (min-rusher-dist-worker w)
         (define wx0 (exact->inexact (hash-ref w 'x base-x)))
         (define wy0 (exact->inexact (hash-ref w 'y base-y)))
         (if (null? eff-in-base-enemies)
             (fast-dist2d base-x base-y wx0 wy0)
             (for/fold ([best 9999.0]) ([er (in-list eff-in-base-enemies)]) ; physics: 9999 sentinel
               (flmin best
                      (fast-dist2d wx0 wy0
                                   (exact->inexact (hash-ref er 'x base-x))
                                   (exact->inexact (hash-ref er 'y base-y)))))))
       (define raw-pull-n
         (if lone-worker-harass-only?
             (if (> n-avail 4) 1 0) ; governor-param: hard cap 1 sticky worker vs lone harassing/proxy worker
             (min max-pull-avail
                  (max healthy-prev-cnt
                       (min max-pull-avail
                            (min 12 (+ n-rushers 2))))))) ; governor-param: match rushers +2 up to 12 workers
       (define pull-n
         (if zerg-prepool-kite-preserve?
             (if (< max-pull-avail 4) 0 (min max-pull-avail (max 4 raw-pull-n))) ; pro-data: >=4-unit batched kite cohort while keeping >=5 miners
             raw-pull-n))
       (define ordered-prev-sticky
         (if (> zerg-min-keep 0)
             (sort prev-sticky-def-tags <
                   #:key (lambda (pwid)
                           (define pw (hash-ref workers-by-id pwid #f))
                           (+ (if (and pw (worker-carrying-minerals-or-gas? pw)) 50.0 0.0) ; physics: release cargo Drones to return minerals first
                              (if (and zerg-prepool-kite-preserve? pw) (min-rusher-dist-worker pw) 0.0)))) ; physics: keep harassed Drones closest to rushers
             prev-sticky-def-tags))
       (define retained-sticky
         (for/fold ([acc '()]) ([pwid (in-list ordered-prev-sticky)] #:break (>= (length acc) pull-n))
           (define pw (hash-ref workers-by-id pwid #f))
           (cond
             [(not (and pw (def-worker-base-eligible? pw))) acc]
             [(within-def-worker-leash? pw)
              (cons pwid acc)]
             [else
              (hash-set! (rt-l2-scratch rt) 'v2-last-def-leash-rel-frame frame)
              acc])))
       (define sticky-kept (reverse retained-sticky))
       (define sticky-set (list->seteqv sticky-kept))
       (define need-more (max 0 (- pull-n (length sticky-kept))))
       (define leash-rel-f (hash-ref (rt-l2-scratch rt) 'v2-last-def-leash-rel-frame -9999))
       (define fresh-wids
         (if (or (zero? need-more)
                 (and lone-worker-harass-only? (< (- frame leash-rel-f) 64))) ; governor-param: 64f anti-cascade leash debounce
             '()
             (let* ([fresh-cands
                     (filter (lambda (w)
                               (and (not (set-member? sticky-set (hash-ref w 'id 0)))
                                    (if pre-combat-worker-rush?
                                        (worker-within-th-plateau-leash? w 11.5) ; physics: <=11.5t same-plateau pool
                                        (<= (min-dist-to-own-th (exact->inexact (hash-ref w 'x base-x))
                                                                (exact->inexact (hash-ref w 'y base-y)))
                                            16.0)))) ; physics: <=16.0t local mineral-line pool
                             elig-ws)]
                    [sorted-fresh
                     (sort fresh-cands <
                           #:key (lambda (w)
                                   (+ (if (and (> zerg-min-keep 0) (worker-carrying-minerals-or-gas? w))
                                          50.0 ; physics: +50.0t keeps cargo Drones returning minerals first
                                          0.0) ; physics: 0.0t non-cargo baseline
                                      (min-rusher-dist-worker w))))])
               (map (lambda (w) (hash-ref w 'id 0))
                    (take sorted-fresh (min need-more (length sorted-fresh)))))))
       (append sticky-kept fresh-wids)]
      [else '()]))
  (hash-set! (rt-l2-scratch rt) 'v2-sticky-def-worker-tags leased-def-worker-tags)
  (define leased-def-set (list->seteqv leased-def-worker-tags))
  (define pending-prepool-kite-tags '())
  (when (and zerg-prepool-kite-preserve? (pair? leased-def-worker-tags))
    (set! macro-cam-bids
          (cons (fp2:camera-bid 'home-defense base-x base-y 1.18 #t 12) ; governor-param: 1.18 urgent pre-Pool kite hold
                macro-cam-bids))
    (define kite-recs
      (if (not (fp2:attention-feedback-fixation-ready? fb-pre))
          '()
          (filter-map (lambda (wid)
                        (define kw (hash-ref workers-by-id wid #f))
                        (and kw
                             (fp2:in-fairplay-viewport?
                              eff-cam-x eff-cam-y
                              (exact->inexact (hash-ref kw 'x base-x))
                              (exact->inexact (hash-ref kw 'y base-y))
                              22.5 15.0) ; physics: 22.5x15.0 inner viewport margin
                             kw))
                      leased-def-worker-tags)))
    (define raw-lkf (hash-ref (rt-l2-scratch rt) 'v2-prepool-kite-last-frame -1000)) ; governor-param: -1000 initial ready frame
    (define eff-lkf (if (< frame raw-lkf) -1000 raw-lkf)) ; physics: rewind-safe frame
    (when (and (>= (length kite-recs) 4) ; pro-data: >=4-unit batched pure MOVE kite cohort
               (>= (- frame eff-lkf) 18)) ; governor-param: 18f (~0.80s) smooth circular kite cadence
      (define nk (exact->inexact (length kite-recs)))
      (define kcx (/ (for/sum ([kw (in-list kite-recs)]) (exact->inexact (hash-ref kw 'x base-x))) nk))
      (define kcy (/ (for/sum ([kw (in-list kite-recs)]) (exact->inexact (hash-ref kw 'y base-y))) nk))
      (define ne (exact->inexact (max 1 (length eff-in-base-enemies)))) ; physics: >=1 denominator
      (define rcx (/ (for/sum ([er (in-list eff-in-base-enemies)]) (exact->inexact (hash-ref er 'x base-x))) ne))
      (define rcy (/ (for/sum ([er (in-list eff-in-base-enemies)]) (exact->inexact (hash-ref er 'y base-y))) ne))
      (define ang-e (atan (- rcy base-y) (- rcx base-x)))
      (define ang-d (if (> (fast-dist2d kcx kcy base-x base-y) 0.5) (atan (- kcy base-y) (- kcx base-x)) (+ pi ang-e))) ; physics: 0.5t center fallback
      (define raw-df (- ang-d ang-e))
      (define norm-df (- raw-df (* (* 2.0 pi) (round (/ raw-df (* 2.0 pi)))))) ; physics: (-pi, pi] wrapped angle
      (define prev-odir (exact->inexact (hash-ref (rt-l2-scratch rt) 'v2-prepool-kite-orbit-dir 1.0))) ; governor-param: +1.0 initial CCW orbit
      (define odir (if (and (< (abs norm-df) 1.35) (< (* norm-df prev-odir) -0.15)) (- prev-odir) prev-odir)) ; governor-param: flip orbit when blocked ahead
      (hash-set! (rt-l2-scratch rt) 'v2-prepool-kite-orbit-dir odir)
      (define kite-cands
        (for*/fold ([acc '()]) ([da (in-list '(0.0 0.35 -0.35 0.70 1.05 -0.70))] [r (in-list '(6.2 5.4 7.0 4.8))]) ; physics: 4.8..7.0t Hatchery orbit ring
          (define ca (+ ang-d (* odir (+ 1.05 da)))) ; physics: 1.05 rad (~60 deg) tangential arc advance
          (define px (+ base-x (* r (cos ca))))
          (define py (+ base-y (* r (sin ca))))
          (if (and (placement:placement-in-playable-bounds? px py)
                   (or (not map-grids) (placement:sc2-grid-pathable? map-grids px py #t))
                   (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y px py 22.0 14.5) ; physics: 22.0x14.5 inner target margin
                   (not (for/or ([ab (in-list ally-bldgs)] #:when (hash? ab))
                          (<= (fast-dist2d px py (exact->inexact (hash-ref ab 'x 9999.0)) (exact->inexact (hash-ref ab 'y 9999.0))) 2.4))) ; physics: 2.4t structure clearance
                   (not (for/or ([mp (in-list step-mps)] #:when (hash? mp))
                          (<= (fast-dist2d px py (exact->inexact (hash-ref mp 'x 9999.0)) (exact->inexact (hash-ref mp 'y 9999.0))) 1.9)))) ; physics: 1.9t mineral-line clearance
              (cons (vector (- (fast-dist2d px py rcx rcy) (* 0.25 (abs da))) px py) acc) ; governor-param: maximize rusher distance
              acc)))
      (define best-kv
        (if (pair? kite-cands)
            (argmax (lambda (v) (vector-ref v 0)) kite-cands)
            (let ([fa (+ ang-d (* odir 1.05))]) (vector 0.0 (+ base-x (* 5.6 (cos fa))) (+ base-y (* 5.6 (sin fa))))))) ; physics: 5.6t fallback arc
      (define ktags (map (lambda (kw) (hash-ref kw 'id 0)) kite-recs)) ; physics: 0 null tag
      (set! pending-prepool-kite-tags ktags)
      (set! macro-intents
            (cons (fp2:make-intent-cmd #:source 'tactical-viewport #:priority 1 #:squad-or-group-id 'home-defense
                                       #:unit-tags ktags #:ability-id 16 #:target-kind 'point ; physics: AbilityId.MOVE = 16
                                       #:target-x (vector-ref best-kv 1) #:target-y (vector-ref best-kv 2))
                  macro-intents))))

  ;; Immediate return-to-mineral gather (`3666`) whenever ANY leased defense worker is released
  ;; so released defenders never keep chasing across the map while new miners get pulled.
  ;; During `defend-worker-rush` (or `>= 3` enemy workers within `15.0t` of Main TownHall),
  ;; NEVER peel healthy defending pulled workers back to `worker-gather`!
  (define rel-def-ht
    (hash-ref! (rt-l2-scratch rt) 'v2-released-def-gather-ht (lambda () (make-hasheqv))))
  (for ([pwid (in-list prev-sticky-def-tags)])
    (unless (set-member? leased-def-set pwid)
      (define pw0 (hash-ref workers-by-id pwid #f))
      (define healthy-rush-defender?
        (and active-worker-rush-hold?
             (not zerg-pool-ling-bank-reserve?)
             (or (not pre-combat-worker-rush?) (pair? eff-in-base-enemies))
             pw0
             (> (unit-total-hp-and-shield pw0) SC2-FIGHTING-WORKER-DISENGAGE-HP)
             (within-def-worker-leash? pw0)))
      (unless healthy-rush-defender?
        (hash-set! rel-def-ht pwid frame))))
  (when pre-combat-worker-rush?
    (for ([w (in-list workers)])
      (define wid (hash-ref w 'id 0)) ; physics: 0 null tag
      (define wab (safe-nonneg-int (hash-ref w 'order-ability-id 0) 0))
      (define wx (exact->inexact (hash-ref w 'x base-x)))
      (define wy (exact->inexact (hash-ref w 'y base-y)))
      (when (and (> wid 0) ; physics: positive worker tag
                 (not (set-member? leased-def-set wid))
                 (not (set-member? claimed-builders wid))
                 (not (set-member? proxy-wset-all wid))
                 (not (and active-scout-wid-now (= wid active-scout-wid-now)))
                 (not (and pending-scout-wid (= wid pending-scout-wid)))
                 (not (memv wab '(166 167 295 296 298 299 1183 1184 3666 3667)))
                 (not (worker-within-th-plateau-leash? w 11.5)) ; physics: beyond 11.5t or off Main plateau
                 (<= (min-dist-to-own-th wx wy) 28.0)) ; physics: <=28.0t home worker recall perimeter
        (hash-remove! ret-wht wid)
        (hash-ref! rel-def-ht wid (lambda () frame)))))
  (when (> (hash-count rel-def-ht) 0)
    (define rel-onscreen-wids '())
    (define rel-offscreen-recall-wxy #f)
    (define rel-ref-xy #f)
    (define cg3-bound-now (hash-ref bound-cg-ht 3 '())) ; governor-param: CG 3 home-defense
    (for ([rwid (in-list (hash-keys rel-def-ht))])
      (define rel-f (hash-ref rel-def-ht rwid 0))
      (define rw (hash-ref workers-by-id rwid #f))
      (define rw-ab (and rw (safe-nonneg-int (hash-ref rw 'order-ability-id 0) 0)))
      (define rw-healthy-hold?
        (and active-worker-rush-hold?
             (not zerg-pool-ling-bank-reserve?)
             (or (not pre-combat-worker-rush?) (pair? eff-in-base-enemies))
             rw
             (> (unit-total-hp-and-shield rw) SC2-FIGHTING-WORKER-DISENGAGE-HP)
             (within-def-worker-leash? rw)))
      (cond
        [(or (not rw)
             rw-healthy-hold?
             (set-member? leased-def-set rwid)
             (set-member? claimed-builders rwid)
             (set-member? proxy-wset-all rwid)
             (and active-scout-wid-now (= rwid active-scout-wid-now))
             (and pending-scout-wid (= rwid pending-scout-wid))
             (memv rw-ab '(166 167 295 296 298 299 1183 1184 3666 3667)) ; physics: already gathering/returning
             (> (- frame rel-f) 224)) ; governor-param: 224f (10.0s) release-gather TTL
         (hash-remove! rel-def-ht rwid)]
        [else
         (define rwx (exact->inexact (hash-ref rw 'x base-x)))
         (define rwy (exact->inexact (hash-ref rw 'y base-y)))
         (if (> (min-dist-to-own-th rwx rwy)
                (if pre-combat-worker-rush? 28.0 (if active-worker-rush-hold? 22.0 18.0))) ; physics: 28.0t mineral-walk recall vs 18.0t routine
             (begin
               (unless (hash-has-key? ret-wht rwid) (hash-set! ret-wht rwid -1000))
               (hash-remove! rel-def-ht rwid))
             (when (> frame 336) ; physics: >336f preserves FP-3 opening close-patch lock
               (cond
                 [(and (fp2:attention-feedback-fixation-ready? fb-pre)
                       (or (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y rwx rwy 23.0 15.0)
                           (memv rwid cg3-bound-now)))
                  (unless rel-ref-xy (set! rel-ref-xy (cons rwx rwy)))
                  (set! rel-onscreen-wids (cons rwid rel-onscreen-wids))]
                 [pre-combat-worker-rush?
                  (unless rel-offscreen-recall-wxy
                    (set! rel-offscreen-recall-wxy (cons rwx rwy)))])))]))
    (define wr-staged-ht
      (hash-ref! (rt-l2-scratch rt) 'v2-wr-recall-staged-ht (lambda () (make-hasheqv))))
    (define (pick-wr-main-mp ref-xy)
      (define main-mps0
        (filter (lambda (mp)
                  (and (> (hash-ref mp 'id 0) 0)
                       (<= (fast-dist2d base-x base-y
                                        (exact->inexact (hash-ref mp 'x 9999.0))
                                        (exact->inexact (hash-ref mp 'y 9999.0)))
                           12.0))) ; physics: <=12.0t safe Main mineral patch
                step-mps))
      (and (pair? main-mps0)
           (argmin (lambda (mp)
                     (fast-dist2d (car ref-xy) (cdr ref-xy)
                                  (exact->inexact (hash-ref mp 'x base-x))
                                  (exact->inexact (hash-ref mp 'y base-y))))
                   main-mps0)))
    (when (and pre-combat-worker-rush? rel-offscreen-recall-wxy (pair? step-mps))
      (define mp0 (pick-wr-main-mp rel-offscreen-recall-wxy))
      (when mp0
        (define mpx0 (exact->inexact (hash-ref mp0 'x base-x)))
        (define mpy0 (exact->inexact (hash-ref mp0 'y base-y)))
        (define owx (car rel-offscreen-recall-wxy))
        (define owy (cdr rel-offscreen-recall-wxy))
        (define co-fit?
          (and (<= (abs (- owx mpx0)) 22.0) (<= (abs (- owy mpy0)) 14.0))) ; physics: <=22.0x14.0t co-visible in single 24x16 viewport
        (define staged-ready?
          (ormap (lambda (rwid) (<= (- frame (hash-ref wr-staged-ht rwid -1000)) 160)) ; governor-param: 160f staged recall window
                 (hash-keys rel-def-ht)))
        (unless co-fit?
          (set! pending-released-def-wids (hash-keys rel-def-ht))
          (set! macro-intents
                (cons (fp2:make-intent-cmd
                       #:source 'macro-sat #:priority 0 #:squad-or-group-id 'base-1
                       #:unit-tags (take (hash-keys rel-def-ht) (min 4 (hash-count rel-def-ht)))
                       #:ability-id 3666 #:target-kind 'unit #:target-x mpx0 #:target-y mpy0
                       #:target-unit-tag (hash-ref mp0 'id 0))
                      macro-intents)))
        (set! macro-cam-bids
              (cons (fp2:camera-bid 'home-defense
                                    (if co-fit? (* 0.5 (+ owx mpx0)) (if staged-ready? mpx0 owx))
                                    (if co-fit? (* 0.5 (+ owy mpy0)) (if staged-ready? mpy0 owy))
                                    1.19 #t 8) ; governor-param: 1.19 urgent co-screen mineral-walk recall glance
                    macro-cam-bids))))
    (when (and (pair? rel-onscreen-wids) rel-ref-xy (pair? step-mps))
      (define onscreen-legal-mps
        (filter (lambda (mp)
                  (define mid (hash-ref mp 'id 0))
                  (and (> mid 0)
                       (let ([mx (exact->inexact (hash-ref mp 'x 9999.0))]
                             [my (exact->inexact (hash-ref mp 'y 9999.0))]
                             [mc (safe-nonneg-int (or (hash-ref mp 'mineral-contents #f) (hash-ref mp 'minerals 1500)) 1500)])
                         (and (runtime-mineral-legal-for-gather? mx my mc)
                              (not (ormap (lambda (np) (<= (fast-dist2d mx my (car np) (cdr np)) 13.0)) ; physics: 13.0t Nuke keep-out
                                          active-nuke-pts))
                              (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y mx my 23.5 16.5))))) ; physics: 23.5x16.5 inside 24x18 target viewport
                step-mps))
      (cond
        [(pair? onscreen-legal-mps)
         (when pre-combat-worker-rush?
           (set! macro-cam-bids
                 (cons (fp2:camera-bid 'home-defense eff-cam-x eff-cam-y 1.19 #t 8) ; governor-param: hold co-screen viewport during recall click
                       macro-cam-bids)))
         (define sorted-rel-mps
          (sort onscreen-legal-mps <
                #:key (lambda (mp)
                        (fast-dist2d (car rel-ref-xy) (cdr rel-ref-xy)
                                     (exact->inexact (hash-ref mp 'x base-x))
                                     (exact->inexact (hash-ref mp 'y base-y))))))
        (set! pending-released-def-wids rel-onscreen-wids)
        (let loop-rel ([rem-wids rel-onscreen-wids] [mp-idx 0]) ; physics: 0 initial mineral index
          (when (pair? rem-wids)
            (define chunk-n (min 4 (length rem-wids))) ; governor-param: <= 4 workers per mineral patch resume batch
            (define chunk-wids (take rem-wids chunk-n))
            (define rmp (list-ref sorted-rel-mps (modulo mp-idx (length sorted-rel-mps))))
            (define rmx (exact->inexact (hash-ref rmp 'x base-x)))
            (define rmy (exact->inexact (hash-ref rmp 'y base-y)))
            (set! macro-intents
                  (cons (fp2:make-intent-cmd
                         #:source 'macro-ability
                         #:priority 1 ; governor-param: P1 immediate post-defense mineral resume
                         #:squad-or-group-id (per-base-macro-id-at rmx rmy)
                         #:unit-tags chunk-wids
                         #:ability-id 3666 ; physics: AbilityId.HARVEST_GATHER = 3666
                         #:target-kind 'unit
                         #:target-x rmx
                         #:target-y rmy
                          #:target-unit-tag (hash-ref rmp 'id 0)) ; physics: 0 null tag
                         macro-intents))
             (loop-rel (drop rem-wids chunk-n) (add1 mp-idx))))]
        [pre-combat-worker-rush?
         (define mp0 (pick-wr-main-mp rel-ref-xy))
         (when mp0
           (define mpx0 (exact->inexact (hash-ref mp0 'x base-x)))
           (define mpy0 (exact->inexact (hash-ref mp0 'y base-y)))
           (define owx (car rel-ref-xy))
           (define owy (cdr rel-ref-xy))
           (define co-fit?
             (and (<= (abs (- owx mpx0)) 22.0) (<= (abs (- owy mpy0)) 14.0))) ; physics: <=22.0x14.0t co-visible in single 24x16 viewport
           (for ([rwid (in-list rel-onscreen-wids)])
             (hash-set! wr-staged-ht rwid frame))
           (unless co-fit?
             (set! pending-released-def-wids rel-onscreen-wids)
             (set! macro-intents
                   (cons (fp2:make-intent-cmd
                          #:source 'macro-sat #:priority 0 #:squad-or-group-id 'base-1
                          #:unit-tags (take rel-onscreen-wids (min 4 (length rel-onscreen-wids)))
                          #:ability-id 3666 #:target-kind 'unit #:target-x mpx0 #:target-y mpy0
                          #:target-unit-tag (hash-ref mp0 'id 0))
                         macro-intents)))
           (set! macro-cam-bids
                 (cons (fp2:camera-bid 'home-defense
                                       (if co-fit? (* 0.5 (+ owx mpx0)) mpx0)
                                       (if co-fit? (* 0.5 (+ owy mpy0)) mpy0)
                                       1.19 #t 8) ; governor-param: 1.19 urgent recall pan to midpoint or Main mineral
                       macro-cam-bids)))])))

  ;; Safe Anchor Handback (`0` cross-map orphans, `0` `FP-4` enemy-base drill drops):
  ;; For ANY `'returning-home` scout or non-builder idle worker with `min_dist_to_own_th > 18.0t`,
  ;; hold `excl? = #t` in `ret-wht` and issue `'minimap-coarse` `MOVE (16)` (`112f` cadence) toward
  ;; `(base-x, base-y)`, releasing ONLY once `dist(w, own_ready_th) <= 14.0t` (or unit died).
  (when (pair? workers)
    (define active-scout-ph-now (hash-ref scout-st-top 'v2-scout-phase #f))
    (for ([rwid (in-list (hash-keys ret-wht))])
      (define rw (hash-ref workers-by-id rwid #f))
      (when (or (not rw)
                (set-member? claimed-builders rwid)
                (set-member? leased-def-set rwid)
                (set-member? proxy-wset-all rwid)
                (<= (min-dist-to-own-th (exact->inexact (hash-ref rw 'x base-x))
                                        (exact->inexact (hash-ref rw 'y base-y)))
                    14.0)) ; physics: <=14.0t safely arrived at own ready TownHall
        (hash-remove! ret-wht rwid)
        (when (and active-scout-wid-now (= rwid active-scout-wid-now))
          (hash-remove! scout-st-top 'v2-scout-worker-id)
          (hash-remove! scout-st-top 'v2-scout-phase))))
    (when (pair? real-ready-th-pts)
      (for ([w (in-list workers)])
        (define wid (hash-ref w 'id 0)) ; physics: 0 null tag
        (when (and (> wid 0) ; physics: positive worker tag
                   (not (hash-has-key? ret-wht wid))
                   (not (set-member? claimed-builders wid))
                   (not (set-member? leased-def-set wid))
                   (not (set-member? proxy-wset-all wid))
                   (not (and active-scout-wid-now
                             (= wid active-scout-wid-now)
                             (not (eq? active-scout-ph-now 'returning-home))))
                   (not (and pending-scout-wid (= wid pending-scout-wid))))
          (define wx (exact->inexact (hash-ref w 'x base-x)))
          (define wy (exact->inexact (hash-ref w 'y base-y)))
          (when (> (min-dist-to-own-th wx wy)
                   (if pre-combat-worker-rush? 28.0 (if active-worker-rush-hold? 22.0 18.0))) ; physics: 28.0t mineral-walk recall vs 18.0t routine
            (define w-ords (hash-ref w 'orders '()))
            (define w-ord0 (and (list? w-ords) (pair? w-ords) (hash? (car w-ords)) (car w-ords)))
            (define w-ab
              (let ([top-ab (safe-nonneg-int (hash-ref w 'order-ability-id 0) 0)]) ; physics: 0 null ability
                (if (> top-ab 0) ; physics: positive ability ID
                    top-ab
                    (if w-ord0
                        (safe-nonneg-int (hash-ref w-ord0 'ability-id (hash-ref w-ord0 'ability_id 0)) 0) ; physics: 0 null ability
                        0)))) ; physics: 0 null ability
            (when (memv w-ab '(0 18 3665 3793)) ; physics: idle / hold / stop worker orders
              (hash-set! ret-wht wid -1000)))))) ; governor-param: -1000 triggers immediate home MOVE
    (when (> (hash-count ret-wht) 0) ; physics: >0 active returning workers
      (define due-ret-wids
        (for/list ([(rwid last-rf) (in-hash ret-wht)]
                   #:when (let ([rw (hash-ref workers-by-id rwid #f)])
                            (and rw
                                 (let ([rab (safe-nonneg-int (hash-ref rw 'order-ability-id 0) 0)]) ; physics: 0 idle ability
                                   (or (>= (- frame last-rf) 112) ; governor-param: 112f (5.0s) minimap return cadence
                                       (and (zero? rab) (>= (- frame last-rf) 48))))))) ; governor-param: 48f idle worker recovery
          rwid))
      (when (pair? due-ret-wids)
        (define ret-anchor
          (if (<= (min-dist-to-own-th base-x base-y) 6.0) ; physics: <=6.0t main TownHall alive at (base-x, base-y)
              (cons base-x base-y)
              (car own-ready-th-pts)))
        (define urgent-build-cancel-ret?
          (ormap (lambda (rwid)
                   (define rw (hash-ref workers-by-id rwid #f))
                   (and rw (worker-has-engine-build-order? rw)))
                 due-ret-wids))
        (set! pending-return-wids due-ret-wids)
        (set! macro-intents
              (cons (fp2:make-intent-cmd
                     #:source 'macro-scout
                     #:priority (if urgent-build-cancel-ret? 1 3) ; governor-param: P1 proxy-build abort recall vs P3 routine return
                     #:squad-or-group-id 'worker-return
                     #:unit-tags due-ret-wids
                     #:ability-id 16 ; physics: AbilityId.MOVE = 16
                     #:target-kind 'point
                     #:target-x (car ret-anchor)
                     #:target-y (cdr ret-anchor))
                    macro-intents)))))

  (define nuke-evac-until-ht
    (hash-ref! (rt-l2-scratch rt) 'v2-nuke-evac-until-ht (lambda () (make-hasheqv))))
  (when (pair? active-nuke-pts)
    (for ([w (in-list workers)])
      (define wid (hash-ref w 'id 0)) ; physics: 0 null tag
      (define wx (exact->inexact (hash-ref w 'x base-x)))
      (define wy (exact->inexact (hash-ref w 'y base-y)))
      (when (and (> wid 0)
                 (ormap (lambda (np) (<= (fast-dist2d wx wy (car np) (cdr np)) 15.5)) ; physics: <=15.5t full-calldown evacuation ring keep-out
                        active-nuke-pts))
        (hash-set! nuke-evac-until-ht wid (+ frame 56)) ; physics: 56f (>28f FP-2 lockout) gather suppression
        (hash-remove! rel-def-ht wid))))

  (define sat-intents '())
  (when (and (pair? workers) (or (pair? step-mps) (pair? ally-bldgs)))
    (define th-recs (frame-perception-ally-ths step-fp))
    (define th-rally-targets-ht (make-hasheqv))
    (for ([th (in-list th-recs)] #:when (and (hash? th) (hash-has-key? th 'rally-targets)))
      (define tid (hash-ref th 'id 0)) ; physics: 0 null tag
      (when (> tid 0) ; physics: positive TownHall tag
        (hash-set! th-rally-targets-ht tid (hash-ref th 'rally-targets '()))))
    (define legal-mp-vecs
      (reverse
       (for/fold ([acc '()]) ([mp (in-list step-mps)])
         (define mid (hash-ref mp 'id 0)) ; physics: 0 null tag
         (if (<= mid 0)
             acc
             (let ([mx (exact->inexact (hash-ref mp 'x 9999.0))] ; physics: 9999 sentinel
                   [my (exact->inexact (hash-ref mp 'y 9999.0))] ; physics: 9999 sentinel
                   [mc (safe-nonneg-int (or (hash-ref mp 'mineral-contents #f)
                                            (hash-ref mp 'minerals 1500)) ; physics: 1500M default patch reserve
                                        1500)]) ; physics: default 1500M patch
               (if (runtime-mineral-legal-for-gather? mx my mc)
                   (cons (vector mid mx my mc) acc)
                   acc))))))
    (define e-grid-sat (frame-perception-enemy-all-grid step-fp))
    (define a-grid-sat (frame-perception-ally-all-grid step-fp))
    (define th-schmitt-ht
      (hash-ref! (rt-l2-scratch rt) 'v2-th-threat-schmitt-ht (lambda () (make-hasheqv))))
    (define sat-bases
      (for/list ([th (in-list th-recs)])
        (define tid (hash-ref th 'id 0)) ; physics: 0 null tag
        (define thx (exact->inexact (hash-ref th 'x base-x)))
        (define thy (exact->inexact (hash-ref th 'y base-y)))
        (define th-bp (exact->inexact (hash-ref th 'build-progress 1.0))) ; physics: 1.0 completed default
        (define th-fly? (or (eq? (hash-ref th 'flying? #f) #t) (eq? (hash-ref th 'is-flying #f) #t)))
        (define near-mp-tags
          (if (or th-fly? (< th-bp 0.85)) ; pro-data: >=0.85 build-progress coming-online pre-split threshold
              '()
              (for/fold ([mtags '()]) ([mv (in-list legal-mp-vecs)])
                (if (<= (fast-dist2d thx thy (vector-ref mv 1) (vector-ref mv 2))
                        wsat:SC2-LEGAL-MINERAL-OWN-TH-MAX-DIST)
                    (cons (vector-ref mv 0) mtags)
                    mtags))))
        (define ew-13t-cnt 0) ; physics: 0 initial enemy workers within 13t
        (define nonw-enemy-aw-val 0.0) ; physics: 0.0 initial enemy anti-worker threat
        (define enemy-combat-16t-val 0.0) ; physics: 0.0 initial 16.0t outer-base siege threat value
        (fp-grid-for-each-within
         e-grid-sat thx thy 16.0 ; physics: 16.0t outer-base siege & 13.0t anti-worker scan radius
         (lambda (ee d2)
           (define in-13t? (fl<= d2 169.0)) ; physics: 13.0t^2 inner anti-worker radius
           (define er (fp-entry-unit ee))
           (cond
             [(fp-entry-bldg? ee)
              (define ebsym (fast-canonical-structure-sym (unit-type-sym er)))
              (when (and (memq ebsym '(photon-cannon bunker spine-crawler planetary-fortress))
                         (>= (exact->inexact (hash-ref er 'build-progress 1.0)) 0.85)) ; pro-data: >=0.85 active enemy static threat
                (define bval (if (eq? ebsym 'planetary-fortress) 400.0 200.0)) ; physics: offensive static threat weight
                (set! enemy-combat-16t-val (+ enemy-combat-16t-val bval))
                (when in-13t?
                  (set! nonw-enemy-aw-val (+ nonw-enemy-aw-val 200.0))))] ; physics: 200.0 enemy static threat weight
             [else
              (define esym (fast-canonical-unit-sym (unit-type-sym er)))
              (define halluc?
                (or (eq? (hash-ref er 'is-hallucination #f) #t)
                    (eq? (hash-ref er 'hallucination? #f) #t)))
              (when (and (not halluc?) (eq? esym 'disruptor-phased))
                (set! enemy-combat-16t-val (+ enemy-combat-16t-val 300.0))) ; physics: 300.0 Nova threat
              (when (and (not halluc?) (combat-unit-record? er #f))
                (define cp16 (sc2-unit-total-cost-pair esym '(100 . 0)))
                (set! enemy-combat-16t-val
                      (+ enemy-combat-16t-val
                         (max 50.0 (+ (exact->inexact (car cp16)) (* 1.5 (exact->inexact (cdr cp16)))))))) ; physics: 1.5x gas weight
              (when in-13t?
                (cond
                  [(memq esym '(probe scv drone))
                   (set! ew-13t-cnt (add1 ew-13t-cnt))]
                  [(or halluc?
                       (memq esym '(overlord overseer overseer-siege-mode overlord-transport
                                    observer observer-siege-mode warp-prism warp-prism-phasing
                                    medivac viper corruptor phoenix viking-fighter raven
                                    larva egg cocoon adept-phase-shift changeling changeling-zealot
                                    changeling-marine changeling-marine-shield changeling-zergling changeling-zergling-wings)))
                   (void)]
                  [(eq? esym 'disruptor-phased)
                   (set! nonw-enemy-aw-val (+ nonw-enemy-aw-val 300.0))] ; physics: 300.0 Purification Nova threat
                  [else
                   (define cp (sc2-unit-total-cost-pair esym '(100 . 0)))
                   (set! nonw-enemy-aw-val
                         (+ nonw-enemy-aw-val
                            (max 50.0 (+ (exact->inexact (car cp)) (* 1.5 (exact->inexact (cdr cp)))))))]))])))
        (define enemy-aw-val
          (+ nonw-enemy-aw-val
             (if (>= ew-13t-cnt 3) (* 40.0 (exact->inexact ew-13t-cnt)) 0.0))) ; pro-data: ignore <3 passive enemy workers
        (define ally-def-val 0.0) ; physics: 0.0 initial local defender value
        (define miner-hp-loss-48f? #f)
        (fp-grid-for-each-within
         a-grid-sat thx thy 15.0 ; physics: 15.0t local defender radius
         (lambda (ae d2)
           (define ar (fp-entry-unit ae))
           (cond
             [(fp-entry-bldg? ae)
              (when (>= (exact->inexact (hash-ref ar 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS)
                (define absym (fast-canonical-structure-sym (unit-type-sym ar)))
                (set! ally-def-val
                      (+ ally-def-val
                         (cond [(eq? absym 'planetary-fortress) 650.0] ; physics: 650.0 PF defense value
                               [(memq absym '(bunker photon-cannon spine-crawler)) 200.0] ; physics: 200.0 static defense
                               [(memq absym '(shield-battery missile-turret spore-crawler)) 125.0] ; physics: 125.0 support defense
                               [else 0.0]))))]
             [else
              (when (and (not miner-hp-loss-48f?)
                         (fl<= d2 169.0) ; physics: 13.0t^2 local miner HP-loss radius
                         (fp-entry-true-worker? ae))
                (define wid (fp-entry-tag ae))
                (when (and (> wid 0) (<= (- frame (hash-ref ally-dmg-frame-ht wid -9999)) 48)) ; physics: <=48f (~2.1s) local miner HP loss
                  (set! miner-hp-loss-48f? #t)))
              (when (combat-unit-record? ar #f)
                (define cp (sc2-unit-total-cost-pair (fast-canonical-unit-sym (unit-type-sym ar)) '(100 . 0)))
                (set! ally-def-val
                      (+ ally-def-val
                         (max 50.0 (+ (exact->inexact (car cp)) (* 1.5 (exact->inexact (cdr cp))))))))])))
        (define base-hp-loss-48f?
          (and (or (> enemy-aw-val 0.0) (zero? ew-13t-cnt)) ; physics: combat or cloaked/ranged damage, not lone passive worker slap
               (or (and (> tid 0) (<= (- frame (hash-ref ally-dmg-frame-ht tid -9999)) 48)) ; physics: <=48f (~2.1s) TownHall HP loss
                   miner-hp-loss-48f?)))
        (define nuke-on-base?
          (and (pair? active-nuke-pts)
               (or (ormap (lambda (np) (<= (fast-dist2d thx thy (car np) (cdr np)) 13.0)) ; physics: <=13.0t Nuke red-dot TownHall threat
                          active-nuke-pts)
                   (ormap (lambda (mv)
                            (and (<= (fast-dist2d thx thy (vector-ref mv 1) (vector-ref mv 2))
                                     wsat:SC2-LEGAL-MINERAL-OWN-TH-MAX-DIST)
                                 (ormap (lambda (np) (<= (fast-dist2d (vector-ref mv 1) (vector-ref mv 2) (car np) (cdr np)) 13.0)) ; physics: <=13.0t mineral Nuke threat
                                        active-nuke-pts)))
                          legal-mp-vecs)
                   (ormap (lambda (gb)
                            (and (hash? gb)
                                 (memq (fast-canonical-structure-sym (unit-type-sym gb)) '(refinery assimilator extractor))
                                 (<= (fast-dist2d thx thy (exact->inexact (hash-ref gb 'x -9999.0)) (exact->inexact (hash-ref gb 'y -9999.0)))
                                     wsat:SC2-LEGAL-MINERAL-OWN-TH-MAX-DIST)
                                 (ormap (lambda (np) (<= (fast-dist2d (exact->inexact (hash-ref gb 'x -9999.0)) (exact->inexact (hash-ref gb 'y -9999.0)) (car np) (cdr np)) 13.0)) ; physics: <=13.0t gas Nuke threat
                                        active-nuke-pts)))
                          non-tumor-ally-bldgs))))
        (define outer-heavy-siege?
          (and (> (fast-dist2d thx thy base-x base-y) 16.0) ; physics: >16.0t non-Main outer TownHall
               (>= enemy-combat-16t-val 800.0) ; governor-param: >=800.0 heavy enemy siege camp value within 16.0t
               (> enemy-combat-16t-val ally-def-val))) ; governor-param: enemy siege value exceeds local defense
        (define enter-thr?
          (or (and (> enemy-aw-val 50.0) (> enemy-aw-val (* 1.25 ally-def-val))) ; governor-param: >1.25x enemy parity upper Schmitt band
              outer-heavy-siege?
              base-hp-loss-48f?
              nuke-on-base?))
        (define prev-thr-until (hash-ref th-schmitt-ht tid #f))
        (define thr?
          (cond
            [enter-thr?
             (when (> tid 0) (hash-set! th-schmitt-ht tid (+ frame (if outer-heavy-siege? 224 112)))) ; pro-data: 224f siege / 112f poke evacuation hysteresis
             (if (or nuke-on-base? outer-heavy-siege?) 'lethal #t)]
            [(and prev-thr-until (< frame prev-thr-until))
             (if (and (> (fast-dist2d thx thy base-x base-y) 16.0) ; physics: >16.0t outer TownHall
                      (>= enemy-combat-16t-val 600.0) ; governor-param: >=600.0 sustained siege Schmitt band
                      (> enemy-combat-16t-val (* 0.85 (max 40.0 ally-def-val)))) ; governor-param: 0.85x lower Schmitt release band
                 'lethal
                 #t)]
            [(and prev-thr-until (> enemy-aw-val (* 0.85 (max 40.0 ally-def-val)))) ; governor-param: 0.85x lower Schmitt release band
             (when (> tid 0) (hash-set! th-schmitt-ht tid (+ frame 48)))
             #t]
            [else
             (when (> tid 0) (hash-remove! th-schmitt-ht tid))
             #f]))
        (wsat:sat-base-info
         tid
         (fast-canonical-structure-sym (unit-type-sym th))
         thx thy
         (>= th-bp SC2-BUILD-COMPLETE-PROGRESS)
         th-fly?
         (safe-nonneg-int (hash-ref th 'assigned-harvesters 0) 0) ; physics: 0 assigned floor
         (safe-nonneg-int (hash-ref th 'ideal-harvesters SC2-IDEAL-WORKERS-PER-MINERAL-LINE)
                          SC2-IDEAL-WORKERS-PER-MINERAL-LINE)
         thr?
         near-mp-tags)))

    (define sat-gases
      (for/list ([b (in-list non-tumor-ally-bldgs)]
                 #:when (and (hash? b)
                             (memq (fast-canonical-structure-sym (unit-type-sym b))
                                   '(refinery assimilator extractor))))
        (define bx (exact->inexact (hash-ref b 'x base-x)))
        (define by (exact->inexact (hash-ref b 'y base-y)))
        (define dep? (ally-gas-bldg-depleted? b))
        (define near-th
          (and (pair? sat-bases)
               (argmin (lambda (sb)
                         (fast-dist2d bx by (wsat:sat-base-info-x sb) (wsat:sat-base-info-y sb)))
                       sat-bases)))
        (define gas-nuke-thr?
          (and (pair? active-nuke-pts)
               (ormap (lambda (np) (<= (fast-dist2d bx by (car np) (cdr np)) 13.0)) ; physics: <=13.0t gas geyser Nuke threat
                      active-nuke-pts)))
        (define gas-thr-val
          (cond
            [gas-nuke-thr? 9000.0] ; physics: >=5000.0 lethal Nuke keep-out blocks gas refill and zero-gas rescue
            [(and near-th
                  (wsat:sat-base-info-enemy-threat-near? near-th)
                  (<= (fast-dist2d bx by (wsat:sat-base-info-x near-th) (wsat:sat-base-info-y near-th)) 14.5)) ; physics: <=14.5t threatened base geyser
             (define nth-thr (wsat:sat-base-info-enemy-threat-near? near-th))
             (if (eq? nth-thr 'lethal) 6000.0 nth-thr)] ; physics: >=5000.0 lethal siege keep-out blocks gas refill/rescue
            [else #f]))
        (wsat:sat-gas-info
         (hash-ref b 'id 0) ; physics: 0 null tag
         (fast-canonical-structure-sym (unit-type-sym b))
         bx by
         (>= (exact->inexact (hash-ref b 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS) ; physics: 1.0 completed default
         (if dep?
             0 ; physics: 0G remaining on depleted gas building
             (safe-nonneg-int (or (hash-ref b 'vespene-contents #f)
                                  (hash-ref b 'vespene 1500)) ; physics: 1500G default live geyser contents
                              1500)) ; physics: default live geyser contents
         (safe-nonneg-int (hash-ref b 'assigned-harvesters 0) 0) ; physics: 0 assigned floor
         (if dep?
             0 ; physics: 0 ideal harvesters on depleted gas building
             (safe-nonneg-int (hash-ref b 'ideal-harvesters SC2-IDEAL-WORKERS-PER-GEYSER)
                              SC2-IDEAL-WORKERS-PER-GEYSER))
         (if near-th (wsat:sat-base-info-tag near-th) 0) ; physics: 0 unowned base tag
         gas-thr-val)))

    (define sat-mins
      (reverse
       (for/fold ([acc '()]) ([mv (in-list legal-mp-vecs)])
         (define mid (vector-ref mv 0))
         (define mx (vector-ref mv 1))
         (define my (vector-ref mv 2))
         (define mcontents (vector-ref mv 3))
         (define mp-nuked?
           (and (pair? active-nuke-pts)
                (ormap (lambda (np) (<= (fast-dist2d mx my (car np) (cdr np)) 13.0)) ; physics: <=13.0t mineral patch Nuke keep-out
                       active-nuke-pts)))
         (define owner-th
           (and (not mp-nuked?)
                (pair? sat-bases)
                (let ([cand (argmin (lambda (sb)
                                      (if (and (not (wsat:sat-base-info-flying? sb))
                                               (or (wsat:sat-base-info-ready? sb)
                                                   (pair? (wsat:sat-base-info-mineral-patch-tags sb))))
                                          (fast-dist2d mx my (wsat:sat-base-info-x sb) (wsat:sat-base-info-y sb))
                                          9999.0)) ; physics: 9999 non-ready base sentinel
                                    sat-bases)])
                  (and (not (wsat:sat-base-info-flying? cand))
                       (or (wsat:sat-base-info-ready? cand)
                           (pair? (wsat:sat-base-info-mineral-patch-tags cand)))
                       (<= (fast-dist2d mx my (wsat:sat-base-info-x cand) (wsat:sat-base-info-y cand))
                           wsat:SC2-LEGAL-MINERAL-OWN-TH-MAX-DIST)
                       (wsat:sat-base-info-tag cand)))))
         (if (and owner-th (> owner-th 0)) ; physics: >0 valid owned ready TownHall tag
             (cons (wsat:sat-mineral-info mid mx my mcontents owner-th #t) acc)
             acc))))

    (define sat-mules
      (if (not (eq? race 'Terran))
          '()
          (for/list ([u (in-list ally-units)]
                     #:when (and (hash? u) (eq? (fast-canonical-unit-sym (unit-type-sym u)) 'mule)))
            (wsat:sat-mule-info
             (hash-ref u 'id 0) ; physics: 0 null tag
             (exact->inexact (hash-ref u 'x base-x))
             (exact->inexact (hash-ref u 'y base-y))
             (zero? (safe-nonneg-int (hash-ref u 'order-ability-id 0) 0)))))) ; physics: 0 idle MULE order

    (define proxy-wset proxy-wset-all)
    (define scout-wid (hash-ref scout-st-top 'v2-scout-worker-id #f))
    (define sat-workers
      (for/list ([w (in-list workers)])
        (define wid (hash-ref w 'id 0)) ; physics: 0 null tag
        (define excl?
          (or (set-member? claimed-builders wid)
              (set-member? leased-def-set wid)
              (set-member? proxy-wset wid)
              (hash-has-key? ret-wht wid)
              (< frame (hash-ref nuke-evac-until-ht wid -1)) ; physics: active Nuke evacuation FP-2 gather lockout
              (and scout-wid (= wid scout-wid))
              (and pending-scout-wid (= wid pending-scout-wid))))
        (define w-ords (hash-ref w 'orders '()))
        (define w-ord0 (and (list? w-ords) (pair? w-ords) (hash? (car w-ords)) (car w-ords)))
        (define w-ab
          (let ([top-ab (safe-nonneg-int (hash-ref w 'order-ability-id 0) 0)]) ; physics: 0 null ability
            (if (> top-ab 0) ; physics: positive ability ID
                top-ab
                (if w-ord0
                    (safe-nonneg-int (hash-ref w-ord0 'ability-id (hash-ref w-ord0 'ability_id 0)) 0) ; physics: 0 null ability
                    0)))) ; physics: 0 null ability
        (define w-tgt
          (let ([top-tgt (safe-nonneg-int (hash-ref w 'order-target-id 0) 0)]) ; physics: 0 null target tag
            (if (> top-tgt 0) ; physics: positive target tag
                top-tgt
                (if w-ord0
                    (safe-nonneg-int (hash-ref w-ord0 'target-id (hash-ref w-ord0 'target_tag 0)) 0) ; physics: 0 null target tag
                    0)))) ; physics: 0 null target tag
        (define w-buffs (hash-ref w 'buffs '()))
        (define carry-gas?
          (or (eq? (hash-ref w 'carrying-vespene? #f) #t)
              (and (list? w-buffs)
                   (or (memv 273 w-buffs) (memv 274 w-buffs) (memv 275 w-buffs) ; physics: BuffId 273..275 vespene cargo
                       (memq 'carry-harvestable-vespene-geyser-gas w-buffs)
                       (memq 'carry-harvestable-vespene-geyser-gas-protoss w-buffs)
                       (memq 'carry-harvestable-vespene-geyser-gas-zerg w-buffs)))))
        (wsat:sat-worker-info
         wid
         (fast-canonical-unit-sym (unit-type-sym w))
         (exact->inexact (hash-ref w 'x base-x))
         (exact->inexact (hash-ref w 'y base-y))
         w-ab
         w-tgt
         (and (or (eq? (hash-ref w 'carrying-minerals? #f) #t)
                  (worker-carrying-minerals-or-gas? w))
              (not carry-gas?))
         (and carry-gas? #t)
         excl?
         excl?)))

    (define fr-rep (and m-out (m2:macro-step-output-flow-report m-out)))
    (define raw-sat-dirs
      (wsat:evaluate-worker-saturation-policy!
       (rt-worker-sat-state rt)
       #:loop frame
       #:race race
       #:minerals (safe-nonneg-int (hash-ref obs 'minerals 0) 0) ; physics: 0 mineral floor
       #:gas (safe-nonneg-int (hash-ref obs 'gas 0) 0) ; physics: 0 gas floor
       #:workers sat-workers
       #:bases sat-bases
       #:gas-buildings sat-gases
       #:minerals-fields sat-mins
       #:mules sat-mules
       #:heavy-worker-rush-active? (or zerg-prepool-kite-preserve? (>= (length leased-def-worker-tags) 6)) ; physics: >=6 workers pulled or Zerg pre-Pool kite-preserve
       #:gas-starvation-boost? #f
       #:apm-pressure-backoff? #f
       #:mineral-demand-rate (and fr-rep (m2:flow-stoichiometry-report-mineral-demand-rate fr-rep))
       #:gas-demand-rate (and fr-rep (m2:flow-stoichiometry-report-gas-demand-rate fr-rep))
       #:desired-gas-workers (and fr-rep (m2:flow-stoichiometry-report-target-gas-workers fr-rep))
       #:closed-loop? #t
       #:th-rally-targets (and (> (hash-count th-rally-targets-ht) 0) th-rally-targets-ht) ; physics: >0 ground-truth rally records
       #:enemy-base-coords known-enemy-th-pts))

    (define legal-gather-tags (mutable-seteqv))
    (define tgt-xy-by-tag (make-hasheqv))
    (for ([sb (in-list sat-bases)])
      (hash-set! tgt-xy-by-tag (wsat:sat-base-info-tag sb)
                 (cons (wsat:sat-base-info-x sb) (wsat:sat-base-info-y sb))))
    (for ([sg (in-list sat-gases)])
      (define gtag (wsat:sat-gas-info-tag sg))
      (when (and (> gtag 0) (wsat:sat-gas-info-ready? sg) (> (wsat:sat-gas-info-vespene-contents sg) 0)) ; physics: >0 live owned gas tag
        (set-add! legal-gather-tags gtag))
      (hash-set! tgt-xy-by-tag gtag
                 (cons (wsat:sat-gas-info-x sg) (wsat:sat-gas-info-y sg))))
    (for ([sm (in-list sat-mins)])
      (define mtag (wsat:sat-mineral-info-tag sm))
      (when (> mtag 0) ; physics: >0 legal owned-base mineral tag
        (set-add! legal-gather-tags mtag))
      (hash-set! tgt-xy-by-tag mtag
                 (cons (wsat:sat-mineral-info-x sm) (wsat:sat-mineral-info-y sm))))

    (for ([sd (in-list raw-sat-dirs)]
          #:unless (or (and skip-bo? (eq? (wsat:sat-directive-kind sd) 'rally-workers))
                       (and (eq? (wsat:sat-directive-kind sd) 'harvest-gather)
                            (not (set-member? legal-gather-tags (wsat:sat-directive-target-tag sd))))))
      (define is-rally? (eq? (wsat:sat-directive-kind sd) 'rally-workers))
      (define utags (wsat:sat-directive-unit-tags sd))
      (define ttag (wsat:sat-directive-target-tag sd))
      ;; Always pass the target mineral/geyser `(mx, my)` as `tpt` so `tk = 'unit`
      ;; viewport checks guarantee the clicked mineral patch itself is inside the viewport!
      (define tpt (hash-ref tgt-xy-by-tag ttag (cons base-x base-y)))
      (define base-ref-pt
        (if (and is-rally? (pair? utags))
            (hash-ref tgt-xy-by-tag (car utags) tpt)
            tpt))
      (define base-idx
        (or (for/or ([sb (in-list sat-bases)] [idx (in-naturals 1)]) ; physics: 1-based base index
              (and (<= (fast-dist2d (car base-ref-pt) (cdr base-ref-pt)
                                    (wsat:sat-base-info-x sb) (wsat:sat-base-info-y sb))
                       SC2-BASE-RESOURCE-RADIUS)
                   (string->symbol (format "base-~a" idx))))
            'base-main))
      (define cross-base-rally?
        (and is-rally?
             (> (fast-dist2d (car base-ref-pt) (cdr base-ref-pt) (car tpt) (cdr tpt)) 10.0))) ; physics: >10.0t cross-base TownHall worker rally
      (define ic
        (if cross-base-rally?
            (let ([clean-utags (filter (lambda (t) (and (exact-integer? t) (> t 0))) utags)]) ; physics: positive SC2 unit tags
              (and (pair? clean-utags)
                   (fp2:make-intent-cmd
                    #:source 'macro-rally
                    #:priority (if (wsat:sat-directive-urgent? sd) 1 2) ; governor-param: P1 urgent vs P2 routine rally
                    #:squad-or-group-id (per-base-macro-id-at (car tpt) (cdr tpt))
                    #:unit-tags clean-utags
                    #:ability-id 3690 ; physics: AbilityId.RALLY_WORKERS = 3690
                    #:target-kind 'point
                    #:target-x (car tpt)
                    #:target-y (cdr tpt)
                    #:target-unit-tag 0))) ; physics: 0 point-targeted minimap rally
            (fp2:sat-cmd->intent-cmd sd (car tpt) (cdr tpt) #:base-id base-idx)))
      (when ic
        (set! sat-intents (cons ic sat-intents)))))

  ;; ---------------------------------------------------------------------------
  ;; Stage 4: Clean-Sheet Squad & Combat Sim Engine (`t2:step-tactics-engine!`)
  ;; ---------------------------------------------------------------------------
  (define eff-squad-cg-slots V2-SQUAD-CG-SLOTS) ; governor-param: collision-free Pro-Parity CG 0..9 mapping
  (define t-budget (fp2:attention-feedback->tactical-budget fb-pre eff-squad-cg-slots))

  (define (parse-goal-net-push-hold line)
    (if (not (string? line))
        (values #f #f)
        (let ([mp (regexp-match #rx"push=([0-9]+\\.[0-9]+)" line)]
              [mh (regexp-match #rx"hold=([0-9]+\\.[0-9]+)" line)])
          (values (and mp (string->number (cadr mp)))
                  (and mh (string->number (cadr mh)))))))
  (define raw-posture (if m-out (m2:macro-step-output-posture m-out) 'counter-timing))
  (define-values (gn-push-step gn-hold-step)
    (parse-goal-net-push-hold (and m-out (m2:macro-step-output-telemetry-line m-out))))
  (define owm-sum-step (and b-owm (opponent-world-model-last-summary b-owm)))
  (define bel-e-sup-step
    (exact->inexact
     (max (if owm-sum-step (opponent-world-summary-believed-total-army-supply owm-sum-step) 0) ; physics: 0 default enemy supply
          (inexact->exact (round (/ (exact->inexact (fp-enemy-visible-army-val step-fp)) 75.0)))))) ; physics: ~75 val/supply fallback
  (define goal-net-defensive-hold?
    (and (not skip-bo?)
         (not zero-econ-last-stand?)
         (real? gn-push-step)
         (real? gn-hold-step)
         (< gn-push-step 0.18) ; governor-param: < 0.18 neural push activation suppresses attack
         (> gn-hold-step 0.70) ; governor-param: > 0.70 neural hold activation enforces defensive hold
         (< (- ally-combat-sup bel-e-sup-step) 0.0))) ; physics: < 0.0 negative combat supply advantage
  (define cheese-followup-active?
    (memq (rt-cheese-phase rt) '(follow-up fallback)))
  (define bel-e-val-step
    (let* ([vis-ev (exact->inexact (fp-enemy-visible-army-val step-fp))]
           [exp-ev0 (hash-ref obs 'enemy-believed-army-value #f)]
           [exp-ev (if (real? exp-ev0) (exact->inexact exp-ev0) 0.0)] ; physics: 0.0 default
           [owm-ev (if owm-sum-step
                       (flmax (exact->inexact (opponent-world-summary-believed-total-army-value owm-sum-step))
                              (* 75.0 (exact->inexact (opponent-world-summary-believed-total-army-supply owm-sum-step)))) ; physics: 75 val/sup fallback
                       0.0)]) ; physics: 0.0 default
      (flmax vis-ev (flmax exp-ev owm-ev))))
  (define ally-army-val-step (exact->inexact (fp-ally-army-val step-fp)))
  (define cheese-edge-followup-press?
    (and (eq? (rt-cheese-phase rt) 'follow-up)
         (eq? (hash-ref (rt-cheese-state rt) 'edge-detected? #f) #t)
         (not goal-net-defensive-hold?)
         (> ally-army-val-step 0.0) ; physics: >0 live allied combat army value
         (>= ally-army-val-step (* 1.15 bel-e-val-step)))) ; governor-param: >=1.15x believed army parity maintains push
  (define t-posture
    (cond
      [skip-bo? 'counter-timing]
      [zero-econ-last-stand? 'counter-timing]
      [(memq raw-posture '(defend-worker-rush defend-rush)) 'defend-rush]
      [(and (cheese-mode-active? rt) (rt-cheese-committed? rt) (not cheese-followup-active?)) 'cheese-commit]
      [goal-net-defensive-hold? 'macro-expand]
      [cheese-edge-followup-press? 'counter-timing]
      [(and cheese-followup-active? (eq? raw-posture 'cheese-commit)) 'macro-expand]
      [(memq raw-posture '(counter-timing macro-expand anti-turtle cheese-commit)) raw-posture]
      [else 'macro-expand]))
  (define safety-floor
    (cond
      [zero-econ-last-stand? 0.0] ; physics: 0.0 safety floor in zero-recovery last stand
      [m-out (m2:macro-step-output-army-safety-floor m-out)]
      [else 0.0])) ; physics: 0.0 default safety floor
  (define supply-used (safe-nonneg-int (hash-ref obs 'supply-used 0) 0)) ; physics: 0 supply-used floor
  (define step-elapsed-sec (/ (exact->inexact frame) SC2-FASTER-FPS)) ; physics: frame / 22.4 fps
  (define enemy-known-bases-step
    (max (length known-enemy-th-pts)
         (if owm-sum-step (opponent-world-summary-confirmed-bases owm-sum-step) 0) ; physics: 0 floor
         (safe-nonneg-int (hash-ref obs 'enemy-confirmed-bases 0) 0))) ; physics: 0 floor
  (define endgame-finish-push?
    (and (>= step-elapsed-sec 1200.0) ; pro-data: >=20:00 (1200.0s) late-game finish-push horizon
         (>= ally-combat-sup (max 36.0 (* 1.80 bel-e-sup-step))) ; governor-param: >=36 supply & >=1.80x enemy army finish advantage
         (or (<= enemy-known-bases-step 1) ; physics: opponent reduced to <=1 known base
             (< (let ([exp-ir (or (hash-ref obs 'min-income-rate #f)
                                  (hash-ref obs 'collection-rate-minerals #f))])
                  (if (real? exp-ir)
                      (exact->inexact exp-ir)
                      (let* ([live-owned-mps
                              (if (pair? step-mps)
                                  (count (lambda (mp)
                                           (and (hash? mp)
                                                (real? (hash-ref mp 'x #f))
                                                (real? (hash-ref mp 'y #f))
                                                (runtime-mineral-legal-for-gather?
                                                 (exact->inexact (hash-ref mp 'x 9999.0))
                                                 (exact->inexact (hash-ref mp 'y 9999.0))
                                                 (safe-nonneg-int (or (hash-ref mp 'mineral-contents #f)
                                                                      (hash-ref mp 'minerals 1500)) 1500))))
                                         step-mps)
                                  32)] ; physics: 32-patch fallback when synthetic obs omits mineral-patches
                             [raw-m-workers
                              (let ([explicit-mh (hash-ref obs 'mineral-harvesters #f)])
                                (if (real? explicit-mh)
                                    (safe-nonneg-int explicit-mh 0)
                                    (length workers)))]
                             [eff-m-workers (min raw-m-workers (* 2 live-owned-mps))]) ; physics: <=2 saturated workers per live patch
                        (* 56.4 (exact->inexact eff-m-workers))))) ; physics: 56.4 minerals/min per LotV mineral worker
                450.0)))) ; pro-data: <450 minerals/min mined-out economy cannot reach 184 supply
  (define timing-ready?
    (and (not (and (not skip-bo?)
                   (not zero-econ-last-stand?)
                   (or (eq? t-posture 'defend-rush)
                       goal-net-defensive-hold?)))
         (or skip-bo?
             zero-econ-last-stand?
             (eq? t-posture 'cheese-commit)
             (>= supply-used 184) ; physics: near-maxout 184+ supply push window
             (and (eq? t-posture 'macro-expand) endgame-finish-push?)
             (and (eq? t-posture 'counter-timing)
                  (or cheese-edge-followup-press?
                      (>= ally-combat-sup (max 12.0 (* 1.20 safety-floor)))))))) ; governor-param: timing push army threshold

  (define (enemy-fortification-count-near px py)
    (+ (for/sum ([eb (in-list enemy-bldgs)] #:when (and (hash? eb) (real? (hash-ref eb 'x #f)) (real? (hash-ref eb 'y #f))))
         (define esym (fast-canonical-structure-sym (unit-type-sym eb)))
         (if (and (memq esym '(planetary-fortress photon-cannon shield-battery bunker spine-crawler))
                  (<= (fast-dist2d px py
                                   (exact->inexact (hash-ref eb 'x 9999.0)) ; physics: 9999 off-map sentinel
                                   (exact->inexact (hash-ref eb 'y 9999.0))) ; physics: 9999 off-map sentinel
                      15.0)) ; physics: <=15.0t base choke/perimeter fortification radius
             (if (eq? esym 'planetary-fortress) 2.5 1.2) ; governor-param: Planetary > static defense weight
             0.0)) ; physics: 0.0 non-fortification
       (for/sum ([eu (in-list enemy-units)] #:when (and (hash? eu) (real? (hash-ref eu 'x #f)) (real? (hash-ref eu 'y #f))))
         (define usym (fast-canonical-unit-sym (unit-type-sym eu)))
         (if (and (memq usym '(siege-tank-sieged siege-tank lurker-mp-burrowed lurker-burrowed lurker liberator-ag widow-mine-burrowed))
                  (<= (fast-dist2d px py
                                   (exact->inexact (hash-ref eu 'x 9999.0)) ; physics: 9999 off-map sentinel
                                   (exact->inexact (hash-ref eu 'y 9999.0))) ; physics: 9999 off-map sentinel
                      15.0)) ; physics: <=15.0t siege-zone radius
             1.5 ; governor-param: sieged/entrenched unit fortification weight
             0.0)) ; physics: 0.0 non-siege unit
       (if (and owm-sum-step
                (or (<= (fast-dist2d px py enemy-x enemy-y) 12.0) ; physics: enemy Main choke
                    (<= (fast-dist2d px py enemy-exp-x enemy-exp-y) 14.0))) ; physics: enemy Natural choke
           (* 0.6 (exact->inexact (opponent-world-summary-enemy-siege-or-turtle-count owm-sum-step))) ; governor-param: fogged Main/Nat siege prior
           0.0))) ; physics: 0.0 on outer bases

  (define primary-obj-xy
    (let ([eths (frame-perception-enemy-ths step-fp)]
          [owm-pts (and b-owm (owm-confirmed-enemy-base-pts b-owm))])
      (cond
        [(and (not skip-bo?)
              (>= supply-used 180) ; pro-data: >=180 supply endgame split-map outer-base preference
              (pair? known-enemy-th-pts))
         (define best-outer-pt
           (argmax (lambda (p)
                     (define px (exact->inexact (car p)))
                     (define py (exact->inexact (cdr p)))
                     (- (* 0.35 (fast-dist2d px py enemy-x enemy-y)) ; governor-param: +0.35 * dist_from_enemy_main rewards 4th/5th bases
                        (* 5.0 (enemy-fortification-count-near px py)) ; governor-param: penalize fortified siege/static chokes
                        (* 0.04 (fast-dist2d px py base-x base-y)))) ; governor-param: mild proximity tie-breaker
                   known-enemy-th-pts))
         (cons (exact->inexact (car best-outer-pt))
               (exact->inexact (cdr best-outer-pt)))]
        [(pair? eths)
         (define e0 (car eths))
         (cons (exact->inexact (hash-ref e0 'x enemy-x))
               (exact->inexact (hash-ref e0 'y enemy-y)))]
        [(pair? enemy-bldgs)
         (define b0 (car enemy-bldgs))
         (cons (exact->inexact (hash-ref b0 'x enemy-x))
               (exact->inexact (hash-ref b0 'y enemy-y)))]
        [(and skip-bo? (pair? enemy-units))
         (define u0 (car enemy-units))
         (cons (exact->inexact (hash-ref u0 'x enemy-x))
               (exact->inexact (hash-ref u0 'y enemy-y)))]
        [(pair? owm-pts)
         (define best-pt
           (argmin (lambda (p) (fast-dist2d (exact->inexact (car p)) (exact->inexact (cdr p)) enemy-x enemy-y))
                   owm-pts))
         (cons (exact->inexact (car best-pt))
               (exact->inexact (cdr best-pt)))]
        [else (cons enemy-x enemy-y)])))

  (define defend-pts
    (let ([ths (frame-perception-ally-ths step-fp)])
      (if (pair? ths)
          (map (lambda (b) (cons (exact->inexact (hash-ref b 'x base-x))
                                 (exact->inexact (hash-ref b 'y base-y))))
               ths)
          (if skip-bo? '() (list (cons base-x base-y))))))

  ;; Per-Oracle Schmitt energy/shield hysteresis (`>= 50.0e & >= 50%` shield engage vs `< 25.0e` or `< 50%` shield retreat)
  ;; prevents boundary oscillation (`solo-osc-hits`) around the 35.0-energy squad raider threshold.
  (define oracle-schmitt-ht
    (hash-ref! (rt-l2-scratch rt) 'oracle-raid-schmitt-ht (lambda () (make-hasheqv))))
  (define-values (oracle-cnt non-oracle-protoss-raider-cnt ready-oracle-cnt)
    (if (not (eq? race 'Protoss))
        (values 0 0 0) ; physics: 0 Protoss Oracles on Terran/Zerg
        (for/fold ([oc 0] [nrc 0] [roc 0]) ([u (in-list ally-units)] #:when (hash? u))
          (define usym (fast-canonical-unit-sym (unit-type-sym u)))
          (cond
            [(eq? usym 'oracle)
             (define oid (safe-nonneg-int (hash-ref u 'id 0) 0)) ; physics: 0 null tag
             (define oen (exact->inexact (safe-finite-real (hash-ref u 'energy 0.0) 0.0))) ; physics: 0.0 energy floor
             (define osh (max 0.0 (exact->inexact (safe-finite-real (hash-ref u 'shield 60.0) 60.0)))) ; physics: 60.0 Oracle shield
             (define raw-omsh (exact->inexact (safe-finite-real (hash-ref u 'max-shield (hash-ref u 'shield-max 0.0)) 0.0))) ; physics: 0.0 unpopulated max-shield sentinel
             (define osh-f (if (> raw-omsh 0.0) (/ osh raw-omsh) 1.0)) ; physics: 1.0 full-shield ratio when max-shield unpopulated in synthetic obs
             (define prev-r? (and (> oid 0) (hash-ref oracle-schmitt-ht oid #f))) ; physics: >0 valid unit tag
             (define next-r?
               (if prev-r?
                   (and (>= oen 25.0) (>= osh-f 0.50)) ; physics: < 25.0 energy or < 50% shield latches retreat
                   (and (>= oen 50.0) (>= osh-f 0.50)))) ; physics: >= 50.0 energy & >= 50% shield latches engage
             (when (> oid 0)
               (hash-set! oracle-schmitt-ht oid next-r?))
             (values (+ oc 1) nrc (if next-r? (+ roc 1) roc))]
            [(memq usym '(adept phoenix dark-templar warp-prism))
             (values oc (+ nrc 1) roc)]
            [else
             (values oc nrc roc)]))))
  (define harass-enabled-step?
    (and (not skip-bo?)
         (or (= oracle-cnt 0)
             (> non-oracle-protoss-raider-cnt 0)
             (> ready-oracle-cnt 0))))

  (define t-intent
    (t2:macro-tactical-intent
     t-posture
     timing-ready?
     safety-floor
     primary-obj-xy
     #f
     defend-pts
     (if zerg-prepool-kite-preserve? '() leased-def-worker-tags)
     (and m-out (m2:macro-step-output-cycling-raid m-out))
     (eq? race 'Terran)
     harass-enabled-step?))

  (define step-chokes
    (let ([explicit-c (hash-ref obs 'chokes '())])
      (cond
        [(and (list? explicit-c) (pair? explicit-c)) explicit-c]
        [else
         (define l2s (rt-l2-scratch rt))
         (define ckey
           (list (exact-round base-x) (exact-round base-y)
                 (exact-round nat-x) (exact-round nat-y)
                 (exact-round enemy-x) (exact-round enemy-y)
                 (and (hash? map-grids) #t)))
         (if (equal? (hash-ref l2s 'v2-cached-choke-key #f) ckey)
             (hash-ref l2s 'v2-cached-chokes '())
             (let ([computed
                    (placement:compute-map-choke-points
                     base-x base-y nat-x nat-y
                     enemy-x enemy-y enemy-exp-x enemy-exp-y
                     map-grids
                     #:our-ground-bfs our-ground-bfs)])
               (hash-set! l2s 'v2-cached-choke-key ckey)
               (hash-set! l2s 'v2-cached-chokes computed)
               (hash-set! l2s 'chokes computed)
               computed))])))

  (define wt-crisis?
    (or zero-econ-last-stand?
        (eq? t-posture 'defend-rush)
        (pair? in-base-enemies)
        (fp-enemy-near-th-26? step-fp)))
  (define-values (wt-scouts-ht wt-moves)
    (let* ([l2s-wt (rt-l2-scratch rt)]
           [prev-wt-ht (hash-ref l2s-wt 'v2-watchtower-scouts-ht #f)]
           [raw-last-wt-f (hash-ref l2s-wt 'v2-last-wt-eval-frame -1000)] ; governor-param: -1000 initial ready frame
           [eff-last-wt-f (if (< frame raw-last-wt-f) -1000 raw-last-wt-f)]) ; physics: rewind-safe frame
      (if (and (not wt-crisis?)
               (hash? prev-wt-ht)
               (< (- frame eff-last-wt-f) 16)) ; governor-param: 16-frame watchtower scout assignment cadence
          (values prev-wt-ht '())
          (let-values ([(nht nmv)
                        (evaluate-xelnaga-watchtower-scout-holds
                         #:loop frame #:base-x base-x #:base-y base-y #:enemy-x enemy-x #:enemy-y enemy-y
                         #:map-width (exact->inexact (safe-coord (hash-ref obs 'map-width 200.0) 200.0))
                         #:map-height (exact->inexact (safe-coord (hash-ref obs 'map-height 200.0) 200.0))
                         #:neutral-units (hash-ref obs 'neutral-units '())
                         #:ally-units ally-units #:enemy-units enemy-units #:enemy-bldgs enemy-bldgs
                         #:crisis-defense? wt-crisis?
                         #:existing-assignments prev-wt-ht)])
            (hash-set! l2s-wt 'v2-last-wt-eval-frame frame)
            (hash-set! l2s-wt 'v2-watchtower-scouts-ht nht)
            (values nht nmv)))))
  (define wt-scout-tags (sort (hash-keys wt-scouts-ht) <))
  (define tac-excl-tags
    (for/fold ([s (list->seteqv wt-scout-tags)])
              ([r (in-list (append non-tumor-ally-bldgs ally-units))]
               #:when (and (hash? r) (> (hash-ref r 'id 0) 0)
                           (memq (unit-type-sym r) '(spine-crawler-uprooted spore-crawler-uprooted))))
      (set-add s (hash-ref r 'id 0))))
  (define (spatial-grid-without-tags g excl-set)
    (define old-vec (spatial-grid-entries g))
    (define n (spatial-grid-count g))
    (define kept-rev '())
    (define dropped-keys (mutable-seteqv))
    (for ([i (in-range n)])
      (define e (vector-ref old-vec i))
      (if (set-member? excl-set (fp-entry-tag e))
          (set-add! dropped-keys (fp-grid-cell-key (fp-coord->cell (fp-entry-x e))
                                                   (fp-coord->cell (fp-entry-y e))))
          (set! kept-rev (cons e kept-rev))))
    (if (set-empty? dropped-keys)
        g
        (let ([new-cells (hash-copy (spatial-grid-cells g))]
              [new-vec (list->vector (reverse kept-rev))])
          (for ([ck (in-set dropped-keys)])
            (define bkt (filter (lambda (e) (not (set-member? excl-set (fp-entry-tag e))))
                                (hash-ref new-cells ck '())))
            (if (null? bkt) (hash-remove! new-cells ck) (hash-set! new-cells ck bkt)))
          (spatial-grid (spatial-grid-cell-size g) (spatial-grid-inv-cell-size g)
                        new-cells new-vec (vector-length new-vec)))))
  (define (fp-without-excluded-ally-tags fp excl-set)
    (define (keep-rec? u) (not (set-member? excl-set (hash-ref u 'id 0)))) ; physics: 0 null tag
    (define new-by-tag (hash-copy (frame-perception-ally-by-tag fp)))
    (for ([t (in-set excl-set)]) (hash-remove! new-by-tag t))
    (struct-copy frame-perception fp
                 [ally-combat-units (filter keep-rec? (frame-perception-ally-combat-units fp))]
                 [ally-ground-combat (filter keep-rec? (frame-perception-ally-ground-combat fp))]
                 [ally-air-combat (filter keep-rec? (frame-perception-ally-air-combat fp))]
                 [ally-workers (filter keep-rec? (frame-perception-ally-workers fp))]
                 [ally-queens (filter keep-rec? (frame-perception-ally-queens fp))]
                 [ally-spellcasters (filter keep-rec? (frame-perception-ally-spellcasters fp))]
                 [ally-detectors (filter keep-rec? (frame-perception-ally-detectors fp))]
                 [ally-transports (filter keep-rec? (frame-perception-ally-transports fp))]
                 [ally-injured-transfuse (filter keep-rec? (frame-perception-ally-injured-transfuse fp))]
                 [ally-by-tag new-by-tag]
                 [ally-ground-grid (spatial-grid-without-tags (frame-perception-ally-ground-grid fp) excl-set)]
                 [ally-all-grid (spatial-grid-without-tags (frame-perception-ally-all-grid fp) excl-set)]))
  (define step-fp-tac
    (cond
      [(ormap v2-unit-hallucination? ally-units)
       (build-frame-perception
        frame (prepare-ally-units-for-tactics ally-units enemy-units enemy-bldgs tac-excl-tags)
        non-tumor-ally-bldgs enemy-units enemy-bldgs
        #:minerals (hash-ref obs 'minerals 0) #:vespene (hash-ref obs 'gas 0)
        #:supply-used (hash-ref obs 'supply-used 0) #:supply-cap (hash-ref obs 'supply-cap 0)
        #:race race #:skip-build-order? skip-bo?)]
      [(not (set-empty? tac-excl-tags))
       (fp-without-excluded-ally-tags step-fp tac-excl-tags)]
      [else step-fp]))

  (define step-effects-tac
    (let ([raw-effs (let ([es (hash-ref obs 'effects '())]) (if (list? es) es '()))])
      (if (null? active-nuke-pts)
          raw-effs
          (append
           raw-effs
           (filter-map
            (lambda (np)
              (and (not (for/or ([ef (in-list raw-effs)] #:when (hash? ef))
                          (and (or (eqv? (hash-ref ef 'effect-id (hash-ref ef 'id 0)) 7) ; sc2-constant: EffectId=7 NukePersistent
                                   (memq (hash-ref ef 'type (hash-ref ef 'effect #f)) '(nuke-persistent nuke)))
                               (real? (hash-ref ef 'x #f)) (real? (hash-ref ef 'y #f))
                               (<= (fast-dist2d (car np) (cdr np)
                                                (exact->inexact (hash-ref ef 'x 0.0))
                                                (exact->inexact (hash-ref ef 'y 0.0)))
                                   1.0)))) ; physics: <=1.0t already represented in effects
                   (hasheq 'type 'nuke-persistent 'effect-id 7 'x (car np) 'y (cdr np) 'radius 8.0))) ; sc2-constant: 8.0t Nuke blast radius
            active-nuke-pts)))))

  (define t-out
    (parameterize ([current-tactical-neutral-units (hash-ref obs 'neutral-units '())]
                   [current-tactical-expansion-centers expansion-pads])
      (t2:step-tactics-engine!
       (rt-tactics-engine-state rt)
       step-fp-tac
       b-owm
       t-intent
       t-budget
       oledger
       #:ally-upgrades researched-upgs
       #:effects step-effects-tac
       #:chokes step-chokes)))

  (define squad-tags-by-id (make-hasheq))
  (for ([sv (in-list (t2:tactics-step-result-squad-views t-out))])
    (hash-set! squad-tags-by-id (t2:squad-view-id sv) (t2:squad-view-unit-tags sv)))
  (define prong-b-tags (hash-ref squad-tags-by-id 'harass-prong-b '()))
  (define reinforce-tags (hash-ref squad-tags-by-id 'reinforce-staging '()))
  (define det-sup-tags (hash-ref squad-tags-by-id 'detectors-support '()))
  (define recon-sc-tags
    (remove-duplicates (append (hash-ref squad-tags-by-id 'recon-scout '()) wt-scout-tags)))
  (hash-set! (rt-l2-scratch rt) 'v2-prev-prong-b-nonempty? (pair? prong-b-tags))
  (define active-wscout-tag
    (or pending-scout-wid
        (let ([sw (hash-ref (rt-scout-state rt) 'v2-scout-worker-id #f)])
          (and (exact-positive-integer? sw) sw))))
  (define main-army-tag-set (list->seteqv (hash-ref squad-tags-by-id 'main-army '())))
  (define non-main-queen-tags
    (for/fold ([acc '()]) ([q (in-list (frame-perception-ally-queens step-fp))])
      (define qid (if (hash? q) (hash-ref q 'id 0) 0)) ; physics: 0 null tag
      (if (and (> qid 0) (not (set-member? main-army-tag-set qid)))
          (cons qid acc)
          acc)))
  (define primary-fragile-caster-tags
    (reverse
     (for/fold ([acc '()]) ([u (in-list ally-units)]
                            #:when (and (hash? u)
                                        (> (hash-ref u 'id 0) 0) ; physics: positive unit tag
                                        (not (v2-unit-hallucination? u))))
       (define rsym (unit-type-sym u))
       (define csym (fast-canonical-unit-sym rsym))
       (if (or (memq csym '(viper infestor infestor-burrowed high-templar ghost raven))
               (memq rsym '(viper infestor infestor-burrowed high-templar ghost raven)))
           (cons (hash-ref u 'id 0) acc) ; physics: 0 null tag
           acc))))
  (define primary-fragile-caster-set (list->seteqv primary-fragile-caster-tags))
  (define (not-primary-fragile-caster-tag? t)
    (not (set-member? primary-fragile-caster-set t)))
  (define zerg-queen-cg5-tags
    (if (eq? race 'Zerg)
        (reverse
         (for/fold ([acc '()]) ([q (in-list (frame-perception-ally-queens step-fp))] #:when (hash? q))
           (define qid (hash-ref q 'id 0)) ; physics: 0 null tag
           (if (> qid 0) (cons qid acc) acc)))
        '()))
  (define non-main-squad-tags
    (let ([s (for*/seteqv ([tl (in-list (list reinforce-tags
                                              prong-b-tags
                                              (hash-ref squad-tags-by-id 'harass-prong-a '())
                                              (hash-ref squad-tags-by-id 'home-defense '())
                                              det-sup-tags
                                              recon-sc-tags
                                              non-main-queen-tags
                                              zerg-queen-cg5-tags
                                              primary-fragile-caster-tags))]
                           [t (in-list tl)])
               t)])
      (if (exact-positive-integer? active-wscout-tag) (set-add s active-wscout-tag) s)))
  (define (bind-squad-cg-slot! cg-idx tags [append-mode? #t])
    (define steal-ok?
      (let-values ([(_ opt-kws) (procedure-keywords fp2:attention-controller-bind-control-group!)])
        (or (not opt-kws) (memq '#:steal-from-cgs opt-kws))))
    (if (and steal-ok? (memv cg-idx '(0 1 2 3 5 6 7 9))) ; governor-param: unit CGs steal unit tags cleanly
        (keyword-apply fp2:attention-controller-bind-control-group!
                       '(#:append? #:steal-from-cgs)
                       (list append-mode?
                             (cond
                               [(memv cg-idx '(6 7 9)) '(0 1 2 3 6 7 9)] ; governor-param: caster/detector/scout CGs stay cleanly partitioned
                               [(= cg-idx 5) '(0 1 2 3 9)] ; governor-param: Zerg Queen CG 5
                               [else '(0 1 2 3 7 9)])) ; governor-param: combat CGs 0..3 never steal primary casters from CG 6
                       (list ctrl cg-idx tags))
        (fp2:attention-controller-bind-control-group! ctrl cg-idx tags #:append? append-mode?)))
  (unless (set-empty? primary-fragile-caster-set)
    (for ([combat-cg (in-list '(0 1 2 3 9))]) ; governor-param: purge primary casters from combat CGs 0..3 and scout CG 9
      (define cur-cgt (hash-ref bound-cg-ht combat-cg '()))
      (when (ormap (lambda (t) (set-member? primary-fragile-caster-set t)) cur-cgt)
        (fp2:attention-controller-bind-control-group!
         ctrl combat-cg (filter not-primary-fragile-caster-tag? cur-cgt) #:append? #f))))
  ;; Bind squad control groups ONLY for squad units currently inside the fixated viewport
  (when (fp2:attention-feedback-fixation-ready? fb-pre)
    (define cx-pre (fp2:attention-feedback-cam-x fb-pre))
    (define cy-pre (fp2:attention-feedback-cam-y fb-pre))
    (define by-tag (frame-perception-ally-by-tag step-fp))
    (define cg2-harass-desired
      (filter not-primary-fragile-caster-tag?
              (remove-duplicates (append (hash-ref squad-tags-by-id 'harass-prong-a '()) prong-b-tags))))
    (define cg7-det-desired (filter not-primary-fragile-caster-tag? det-sup-tags))
    (define cg9-scout-desired
      (filter not-primary-fragile-caster-tag?
              (remove-duplicates
               (append recon-sc-tags
                       (if (exact-positive-integer? active-wscout-tag) (list active-wscout-tag) '())))))
    (define cg-bind-pairs
      (append (list (cons 0 (filter not-primary-fragile-caster-tag? reinforce-tags)) ; governor-param: CG 0 exclusive reinforce-staging
                    (cons 1 (filter not-primary-fragile-caster-tag? (hash-ref squad-tags-by-id 'main-army '()))) ; governor-param: CG 1 main-army (0 casters)
                    (cons 2 cg2-harass-desired) ; governor-param: CG 2 harass prongs
                    (cons 3 (filter not-primary-fragile-caster-tag? (hash-ref squad-tags-by-id 'home-defense '()))) ; governor-param: CG 3 home-defense
                    (cons 6 primary-fragile-caster-tags) ; governor-param: CG 6 dedicated Casters
                    (cons 7 cg7-det-desired) ; governor-param: CG 7 dedicated Detectors / Siege support
                    (cons 9 cg9-scout-desired)) ; governor-param: CG 9 dedicated Recon / Worker scouts
              (if (and (eq? race 'Zerg) (pair? zerg-queen-cg5-tags))
                  (list (cons 5 zerg-queen-cg5-tags)) ; governor-param: CG 5 Zerg Queens
                  '())))
    (for ([p (in-list cg-bind-pairs)])
      (define cg-idx (car p))
      (define onscreen-tags
        (filter (lambda (t)
                  (define u (and (hash? by-tag) (hash-ref by-tag t #f)))
                  (and (hash? u)
                       (fp2:in-fairplay-viewport?
                        cx-pre cy-pre
                        (exact->inexact (hash-ref u 'x -999.0)) ; physics: -999 sentinel
                        (exact->inexact (hash-ref u 'y -999.0))))) ; physics: -999 sentinel
                (cdr p)))
      (when (pair? onscreen-tags)
        (bind-squad-cg-slot! cg-idx onscreen-tags #t))))

  (define raw-tactical-intents
    (filter values (map fp2:tactical-batch->intent-cmd (t2:tactics-step-result-command-batches t-out))))
  (define tactical-intents
    (if (set-empty? primary-fragile-caster-set)
        raw-tactical-intents
        (let ([caster-cmd-set
               (for*/seteqv ([ic (in-list raw-tactical-intents)]
                             #:when (not (= (fp2:intent-cmd-ability-id ic) 23)) ; physics: 23 = ATTACK
                             [ut (in-list (fp2:intent-cmd-unit-tags ic))]
                             #:when (set-member? primary-fragile-caster-set ut))
                 ut)])
          (reverse
           (for/fold ([acc '()]) ([ic (in-list raw-tactical-intents)])
             (if (not (= (fp2:intent-cmd-ability-id ic) 23)) ; physics: 23 = ATTACK
                 (cons ic acc)
                 (let-values ([(non-c c-tags)
                               (partition not-primary-fragile-caster-tag? (fp2:intent-cmd-unit-tags ic))])
                   (if (null? c-tags)
                       (cons ic acc)
                       (let* ([acc1 (if (pair? non-c) (cons (struct-copy fp2:intent-cmd ic [unit-tags non-c]) acc) acc)]
                              [esc-c (filter (lambda (ct) (not (set-member? caster-cmd-set ct))) c-tags)])
                         (if (or (null? esc-c) (not (eq? (fp2:intent-cmd-target-kind ic) 'point)))
                             acc1
                             (let* ([tx0 (exact->inexact (fp2:intent-cmd-target-x ic))]
                                    [ty0 (exact->inexact (fp2:intent-cmd-target-y ic))]
                                    [abk (atan (- base-y ty0) (- base-x tx0))]
                                    [etx (if (> (fast-dist2d tx0 ty0 base-x base-y) 5.0) (+ tx0 (* 3.5 (cos abk))) tx0)] ; physics: 3.5t rear caster escort
                                    [ety (if (> (fast-dist2d tx0 ty0 base-x base-y) 5.0) (+ ty0 (* 3.5 (sin abk))) ty0)] ; physics: 3.5t rear caster escort
                                    [ok-pt? (placement:placement-in-playable-bounds? etx ety)])
                               (cons (fp2:make-intent-cmd
                                      #:source (fp2:intent-cmd-source ic)
                                      #:priority (fp2:intent-cmd-priority ic)
                                      #:squad-or-group-id 'caster-escort-cg6
                                      #:unit-tags esc-c
                                      #:ability-id 16 ; physics: AbilityId.MOVE = 16
                                      #:target-kind 'point
                                      #:target-x (if ok-pt? etx tx0)
                                      #:target-y (if ok-pt? ety ty0)
                                      #:queue? (fp2:intent-cmd-queue? ic))
                                     acc1))))))))))))
  (define tactical-cam-bids
    (map fp2:salience-req->camera-bid (t2:tactics-step-result-camera-requests t-out)))
  (define high-stakes-battle-crisis?
    (or (ormap (lambda (cb)
                 (and (fp2:camera-bid? cb)
                      (or (fp2:camera-bid-urgent-crisis? cb)
                          (>= (fp2:camera-bid-salience cb) 0.96)))) ; governor-param: >=0.96 urgent combat/retreat crisis
               tactical-cam-bids)
        (ormap (lambda (cb)
                 (and (fp2:camera-bid? cb)
                      (fp2:camera-bid-urgent-crisis? cb)
                      (>= (fp2:camera-bid-salience cb) 1.0))) ; governor-param: >=1.0 urgent home-defense/nuke crisis
               macro-cam-bids)))
  (when high-stakes-battle-crisis?
    ;; Suppress routine 0.86/0.94 camera-bind jumps while a high-stakes battle crisis is active
    (set! macro-cam-bids
          (filter (lambda (cb)
                    (not (memq (fp2:camera-bid-region-id cb) '(detector-bind worker-scout-bind))))
                  macro-cam-bids)))

  ;; Off-screen CG 6/7 `'detector-bind` camera glance (`0.94` salience, `268f` throttle per unbound tag)
  ;; suppressed during high-stakes battle crises.
  (let* ([l2s-det (rt-l2-scratch rt)]
         [det-unb-ht (hash-ref! l2s-det 'v2-det-unbound-since-ht (lambda () (make-hasheqv)))]
         [det-last-ht (hash-ref! l2s-det 'v2-det-bind-last-frame-ht (lambda () (make-hasheqv)))]
         [fb-now-det (fp2:attention-controller-feedback ctrl frame)]
         [cgs-now-det (fp2:attention-feedback-bound-control-group-tags fb-now-det)]
         [cg6-casters (hash-ref cgs-now-det 6 '())] ; governor-param: CG 6 dedicated casters
         [cg7-dets (hash-ref cgs-now-det 7 '())] ; governor-param: CG 7 dedicated detectors
         [by-tag-det (frame-perception-ally-by-tag step-fp)]
         [support-bind-pool (remove-duplicates (append det-sup-tags primary-fragile-caster-tags))]
         [live-unb-det (mutable-seteqv)])
    (for ([dt (in-list support-bind-pool)])
      (define du (and (hash? by-tag-det) (hash-ref by-tag-det dt #f)))
      (define bound-in-slot? (if (set-member? primary-fragile-caster-set dt) (memv dt cg6-casters) (memv dt cg7-dets)))
      (when (and (hash? du)
                 (not bound-in-slot?)
                 (> (exact->inexact (safe-finite-real (hash-ref du 'hp 1.0) 1.0)) 0.0) ; physics: >0 HP alive support unit
                 (or (memq (fast-canonical-unit-sym (unit-type-sym du)) '(observer overseer raven ghost viper infestor infestor-burrowed high-templar))
                     (memq (unit-type-sym du) '(viper infestor infestor-burrowed high-templar ghost raven))))
        (set-add! live-unb-det dt)
        (hash-ref! det-unb-ht dt (lambda () frame))))
    (for ([old-dt (in-list (hash-keys det-unb-ht))])
      (when (or (not (set-member? live-unb-det old-dt))
                (< frame (hash-ref det-unb-ht old-dt 0))) ; physics: rewind safety
        (hash-remove! det-unb-ht old-dt)
        (hash-remove! det-last-ht old-dt)))
    (when (and (> (set-count live-unb-det) 0)
               (not zero-econ-last-stand?)
               (not high-stakes-battle-crisis?)
               (not (ormap (lambda (cb) (eq? (fp2:camera-bid-region-id cb) 'detector-bind)) macro-cam-bids)))
      (define due-dts
        (filter (lambda (dt)
                  (and (set-member? live-unb-det dt)
                       (>= (- frame (hash-ref det-unb-ht dt frame)) 48) ; governor-param: >=48f (~2.1s) unbound threshold
                       (let ([lf (hash-ref det-last-ht dt -1000)])
                         (>= (- frame (if (< frame lf) -1000 lf)) 268)))) ; governor-param: 268f (12.0s) per-tag throttle
                support-bind-pool))
      (when (pair? due-dts)
        (define best-dt (argmin (lambda (dt) (hash-ref det-unb-ht dt frame)) due-dts))
        (define du0 (hash-ref by-tag-det best-dt))
        (define dux (exact->inexact (hash-ref du0 'x base-x)))
        (define duy (exact->inexact (hash-ref du0 'y base-y)))
        (set! pending-detector-bind (vector best-dt dux duy))
        (set! macro-cam-bids
              (cons (fp2:camera-bid 'detector-bind dux duy 0.94 #f 8) ; governor-param: 0.94 salience / 8f CG 6/7 bind glance
                    macro-cam-bids)))))

  (when (and (pair? wt-scout-tags)
             (not wt-crisis?)
             (not high-stakes-battle-crisis?)
             (not (ormap (lambda (cb) (eq? (fp2:camera-bid-region-id cb) 'worker-scout-bind)) macro-cam-bids)))
    (let* ([cg9-now (hash-ref bound-cg-ht 9 '())] ; governor-param: CG 9 scout slot
           [by-tag-wt (frame-perception-ally-by-tag step-fp)]
           [unb-wt (findf (lambda (t) (and (not (memv t cg9-now)) (hash? by-tag-wt) (hash? (hash-ref by-tag-wt t #f))))
                          wt-scout-tags)])
      (when unb-wt
        (let ([wu (hash-ref by-tag-wt unb-wt)])
          (set! macro-cam-bids
                (cons (fp2:camera-bid 'worker-scout-bind
                                      (exact->inexact (hash-ref wu 'x base-x))
                                      (exact->inexact (hash-ref wu 'y base-y))
                                      0.86 #f 8) ; governor-param: 0.86 salience / 8f watchtower scout CG 9 bind glance
                      macro-cam-bids))))))

  (when (hash? wt-scouts-ht)
    (define wt-mv-ht0 (hash-ref! (rt-l2-scratch rt) 'v2-watchtower-move-frame-ht (lambda () (make-hash))))
    (define by-tag-wt0 (frame-perception-ally-by-tag step-fp))
    (for ([(uid tw) (in-hash wt-scouts-ht)])
      (define wu (and (hash? by-tag-wt0) (hash-ref by-tag-wt0 uid #f)))
      (when (hash? wu)
        (define wx (exact->inexact (car tw)))
        (define wy (exact->inexact (cdr tw)))
        (define k (cons uid (cons (exact-round wx) (exact-round wy))))
        (define d (fast-dist2d (exact->inexact (hash-ref wu 'x wx))
                               (exact->inexact (hash-ref wu 'y wy))
                               wx wy))
        (cond
          [(<= d 2.8) ; physics: <=2.8t arrived on watchtower stand-pad -> latch 0 repeats
           (hash-set! wt-mv-ht0 k 'arrived)]
          [(and (> d 4.0) (eq? (hash-ref wt-mv-ht0 k #f) 'arrived)) ; physics: >4.0t displaced off tower clears arrived latch
           (hash-remove! wt-mv-ht0 k)]))))

  (when (and (pair? wt-moves)
             (not (ormap (lambda (ic)
                           (and (eq? (fp2:intent-cmd-squad-or-group-id ic) 'recon-scout)
                                (= (fp2:intent-cmd-ability-id ic) 16))) ; physics: 16 = MOVE
                         tactical-intents)))
    (define wt-mv-ht (hash-ref! (rt-l2-scratch rt) 'v2-watchtower-move-frame-ht (lambda () (make-hash))))
    (define due-wt
      (findf (lambda (mv)
               (define k (cons (vector-ref mv 0)
                               (cons (exact-round (vector-ref mv 3))
                                     (exact-round (vector-ref mv 4)))))
               (define st (hash-ref wt-mv-ht k -1000))
               (and (not (eq? st 'arrived))
                    (>= (- frame (if (or (not (integer? st)) (< frame st)) -1000 st)) 240))) ; governor-param: >=240f (10.7s) interrupted en-route retry cadence
             wt-moves))
    (when due-wt
      (define wid (vector-ref due-wt 0))
      (define pad-x (vector-ref due-wt 1))
      (define pad-y (vector-ref due-wt 2))
      (define wx (vector-ref due-wt 3))
      (define wy (vector-ref due-wt 4))
      (define pad-on-vp?
        (and (fp2:attention-feedback-fixation-ready? fb-pre)
             (fp2:in-fairplay-viewport? eff-cam-x eff-cam-y pad-x pad-y)))
      (define q-pad-in-ring?
        (<= (fast-dist2d (fp2:quantize-fairplay-grid pad-x fp2:FAIRPLAY-MINIMAP-GRID-TILES)
                         (fp2:quantize-fairplay-grid pad-y fp2:FAIRPLAY-MINIMAP-GRID-TILES)
                         wx wy)
            2.2)) ; sc2-constant: 2.2t XelNaga Watchtower capture radius
      (define eff-tx (if (or pad-on-vp? q-pad-in-ring?) pad-x wx))
      (define eff-ty (if (or pad-on-vp? q-pad-in-ring?) pad-y wy))
      (set! pending-watchtower-move
            (cons wid (cons wid (cons (exact-round wx) (exact-round wy)))))
      (set! macro-intents
            (cons (fp2:make-intent-cmd
                   #:source 'macro-scout #:priority 3 #:squad-or-group-id 'recon-scout
                   #:unit-tags (list wid) #:ability-id 16 #:target-kind 'point ; physics: 16 = MOVE
                   #:target-x eff-tx #:target-y eff-ty)
                  macro-intents))))

  (define urgent-recall-intents '())
  (when (eq? race 'Protoss)
    (define rdec
      (evaluate-protoss-nexus-strategic-recall
       #:loop frame
       #:last-recall-loop (hash-ref (rt-l2-scratch rt) 'v2-last-nexus-recall-loop -9999)
       #:base-x base-x #:base-y base-y #:nat-x nat-x #:nat-y nat-y
       #:ally-bldgs ally-bldgs #:ally-units ally-units #:enemy-units enemy-units #:enemy-bldgs enemy-bldgs
       #:main-army-tags (hash-ref squad-tags-by-id 'main-army '())
       #:bound-cg4-tags (hash-ref bound-cg-ht 4 '())))
    (when rdec
      (define rnx (nexus-recall-decision-nexus-tag rdec))
      (define rtx (nexus-recall-decision-target-x rdec))
      (define rty (nexus-recall-decision-target-y rdec))
      (set! pending-recall-decision rdec)
      (for ([ct (in-list (nexus-recall-decision-captured-tags rdec))])
        (set-add! step-morphing-unit-tags ct))
      (set! macro-intents
            (filter-map (lambda (ic)
                          (define rem (remv rnx (fp2:intent-cmd-unit-tags ic)))
                          (and (pair? rem) (struct-copy fp2:intent-cmd ic [unit-tags rem])))
                        macro-intents))
      (set! macro-cam-bids
            (cons (fp2:camera-bid 'strategic-recall rtx rty 0.99 #t 8) ; governor-param: P0 0.99 crisis recall camera
                  macro-cam-bids))
      (set! urgent-recall-intents
            (list (fp2:make-intent-cmd
                   #:source 'macro-ability #:priority 0 #:squad-or-group-id 'strategic-recall
                   #:unit-tags (list rnx) #:ability-id 3757 #:target-kind 'point ; sc2-constant: 3757 EFFECT_MASSRECALL_NEXUS
                   #:target-x rtx #:target-y rty)))))

  ;; Staging Transport `LOAD` (`3668`): board co-screen raid infantry into an idle staging Medivac/WarpPrism
  (define step-ally-transports (frame-perception-ally-transports step-fp))
  (when (and (not skip-bo?) (pair? step-ally-transports) (fp2:attention-feedback-fixation-ready? fb-pre))
    (define cx-tr (fp2:attention-feedback-cam-x fb-pre))
    (define cy-tr (fp2:attention-feedback-cam-y fb-pre))
    (define by-tag-tr (frame-perception-ally-by-tag step-fp))
    (define tac-urgent-tr
      (for*/seteqv ([ic (in-list tactical-intents)]
                    #:when (not (memv (fp2:intent-cmd-ability-id ic) '(16 17 23 1528))) ; physics: routine move/patrol/home-phasing yield to LOAD
                    [t (in-list (fp2:intent-cmd-unit-tags ic))])
        t))
    (define prong-ab-set
      (for*/seteqv ([tl (in-list (list (hash-ref squad-tags-by-id 'harass-prong-a '()) prong-b-tags))] [t (in-list tl)]) t))
    (define raid-elig-set
      (for/fold ([s prong-ab-set]) ([t (in-list reinforce-tags)]) (set-add s t)))
    (define (raid-cargo-sz usym)
      (cond [(memq usym '(marine baneling zergling)) 1] ; physics: 1-cargo infantry
            [(memq usym '(marauder ghost widow-mine hellion zealot adept stalker sentry high-templar dark-templar roach hydralisk queen infestor)) 2] ; physics: 2-cargo infantry
            [(memq usym '(hellbat siege-tank immortal archon disruptor ravager lurker lurker-mp)) 4] ; physics: 4-cargo heavy raid
            [(eq? usym 'ultralisk) 8] ; physics: 8-cargo Ultralisk
            [else 0])) ; physics: 0 non-passenger
    (for ([u (in-list step-ally-transports)]
          #:when (and (hash? u)
                      (memq (fast-canonical-unit-sym (unit-type-sym u))
                            '(medivac warp-prism overlord-transport))))
      (define tr-id (hash-ref u 'id 0)) ; physics: 0 null tag
      (define tx (exact->inexact (hash-ref u 'x -999.0))) ; physics: -999 sentinel
      (define ty (exact->inexact (hash-ref u 'y -999.0))) ; physics: -999 sentinel
      (define c-taken (safe-nonneg-int (hash-ref u 'cargo-space-taken 0) 0)) ; physics: 0 default cargo used
      (define c-max (let ([m (safe-nonneg-int (hash-ref u 'cargo-space-max 8) 8)]) (if (> m 0) m 8))) ; physics: 8 transport capacity
      (define c-free (- c-max c-taken))
      (define main-escort-prism?
        (and (eq? (fast-canonical-unit-sym (unit-type-sym u)) 'warp-prism)
             (memv tr-id (hash-ref squad-tags-by-id 'main-army '()))))
      (when (and (> tr-id 0) (> c-free 0) (not main-escort-prism?) (not (set-member? tac-urgent-tr tr-id))
                 (memv (safe-nonneg-int (hash-ref u 'order-ability-id 0) 0) '(0 16 17 18 23)) ; physics: 0 idle / 16 move / 17 patrol / 18 hold / 23 scan-move staging
                 (fp2:in-fairplay-viewport? cx-tr cy-tr tx ty)
                 (<= (min-dist-to-own-th tx ty) 30.0) ; physics: <=30.0t home/natural staging perimeter
                 (not (ormap (lambda (e)
                               (and (combat-unit-record? e)
                                    (<= (fast-dist2d tx ty (exact->inexact (hash-ref e 'x 9999.0)) (exact->inexact (hash-ref e 'y 9999.0))) 14.0))) ; physics: 14.0t combat guard
                             enemy-units)))
        (define pool-set (if (set-member? prong-ab-set tr-id) raid-elig-set prong-ab-set))
        (define cands
          (for/fold ([acc '()]) ([pt (in-set pool-set)])
            (define pu (and (hash? by-tag-tr) (hash-ref by-tag-tr pt #f)))
            (define csz (if (hash? pu) (raid-cargo-sz (unit-type-sym pu)) 0))
            (define px (if (hash? pu) (exact->inexact (hash-ref pu 'x -999.0)) -999.0)) ; physics: -999 sentinel
            (define py (if (hash? pu) (exact->inexact (hash-ref pu 'y -999.0)) -999.0)) ; physics: -999 sentinel
            (if (and (> csz 0) (fp2:in-fairplay-viewport? cx-tr cy-tr px py)
                     (<= (fast-dist2d tx ty px py) 12.0)) ; physics: <=12.0t staging pickup cluster
                (cons (vector pt csz px py (fast-dist2d tx ty px py)) acc)
                acc)))
        (define avail-csz (for/sum ([v (in-list cands)]) (vector-ref v 1)))
        (define fit-cands (filter (lambda (v) (<= (vector-ref v 1) c-free)) cands))
        (when (and (pair? fit-cands) (>= (+ c-taken avail-csz) 4)) ; pro-data: >=4 cargo supply minimum drop squad
          (define best-p (argmin (lambda (v) (vector-ref v 4)) fit-cands))
          (bind-squad-cg-slot! 2 (cons tr-id (map (lambda (v) (vector-ref v 0)) cands)) #t) ; governor-param: CG 2 raid transport bind
          (define stripped-tac
            (filter-map (lambda (ic)
                          (define rem (remv tr-id (fp2:intent-cmd-unit-tags ic)))
                          (and (pair? rem) (struct-copy fp2:intent-cmd ic [unit-tags rem])))
                        tactical-intents))
          (set! tactical-intents
                (cons (fp2:make-intent-cmd
                       #:source 'tactical-viewport #:priority 1 #:squad-or-group-id 'harass-prong-a
                       #:unit-tags (list tr-id) #:ability-id 3668 #:target-kind 'unit ; physics: 3668 = LOAD
                       #:target-x (vector-ref best-p 2) #:target-y (vector-ref best-p 3)
                       #:target-unit-tag (vector-ref best-p 0))
                      stripped-tac))))))

  ;; Zero-Economy Last-Stand Rally (#5176675): when zero worker recovery is possible,
  ;; rally any surviving non-squad mobile units (e.g. Overlords/Overseers/Observers) and
  ;; ready production structures toward `primary-obj-xy` instead of lingering idle for 14m.
  (define last-stand-intents '())
  (define last-stand-cam-bids '())
  (define last-stand-rally-ht
    (let ([existing (hash-ref (rt-l2-scratch rt) 'v2-last-stand-rally-ht #f)])
      (if (hash? existing)
          existing
          (let ([ht (make-hasheqv)])
            (hash-set! (rt-l2-scratch rt) 'v2-last-stand-rally-ht ht)
            ht))))
  (when cold-init-or-rewind?
    (hash-clear! last-stand-rally-ht))
  (when zero-econ-last-stand?
    (define squad-tag-set
      (for*/seteqv ([sv (in-list (t2:tactics-step-result-squad-views t-out))]
                    [ut (in-list (t2:squad-view-unit-tags sv))])
        ut))
    (define due-mobile-units
      (filter (lambda (u)
                (define uid (and (hash? u) (hash-ref u 'id 0))) ; physics: 0 null tag
                (and uid
                     (> uid 0) ; physics: positive unit tag
                     (not (set-member? squad-tag-set uid))
                     (let ([usym (fast-canonical-unit-sym (unit-type-sym u))])
                       (not (memq usym '(larva egg cocoon baneling-cocoon ravager-cocoon
                                         lurker-egg brood-lord-cocoon creep-tumor
                                         creep-tumor-burrowed creep-tumor-queen
                                         stasis-ward oracle-stasis-trap force-field))))
                     (let ([ux (exact->inexact (hash-ref u 'x base-x))]
                           [uy (exact->inexact (hash-ref u 'y base-y))]
                           [uab (safe-nonneg-int (hash-ref u 'order-ability-id 0) 0)] ; physics: 0 idle ability
                           [last-f (hash-ref last-stand-rally-ht uid -9999)]) ; governor-param: -9999 never rallied
                       (and (> (fast-dist2d ux uy (car primary-obj-xy) (cdr primary-obj-xy)) 8.0) ; physics: >8.0t outside objective
                            (or (and (memv uab '(0 18 3665 3793)) ; physics: idle/hold/stop order
                                     (>= (- frame last-f) 64)) ; governor-param: 64f idle re-rally guard
                                (>= (- frame last-f) 224)))))) ; governor-param: 224f (10.0s) last-stand rally cadence
              ally-units))
    (when (pair? due-mobile-units)
      (define cx-cur (fp2:attention-feedback-cam-x fb-pre))
      (define cy-cur (fp2:attention-feedback-cam-y fb-pre))
      (define onscreen-mob
        (filter (lambda (u)
                  (fp2:in-fairplay-viewport?
                   cx-cur cy-cur
                   (exact->inexact (hash-ref u 'x base-x))
                   (exact->inexact (hash-ref u 'y base-y))))
                due-mobile-units))
      (define batch-mob (if (pair? onscreen-mob) onscreen-mob (list (car due-mobile-units))))
      (define batch-tags (map (lambda (u) (hash-ref u 'id 0)) batch-mob)) ; physics: 0 null tag
      (define u0 (car batch-mob))
      (define u0x (exact->inexact (hash-ref u0 'x base-x)))
      (define u0y (exact->inexact (hash-ref u0 'y base-y)))
      (unless (fp2:in-fairplay-viewport? cx-cur cy-cur u0x u0y)
        (set! last-stand-cam-bids
              (cons (fp2:camera-bid 'last-stand-rally u0x u0y 0.88 #f 8) ; governor-param: 0.88 salience / 8f glance dwell
                    last-stand-cam-bids)))
      (set! pending-last-stand-tags
            (append (for/list ([ut (in-list batch-tags)]) (cons ut 16)) ; physics: 16 = MOVE
                    pending-last-stand-tags))
      (set! last-stand-intents
            (cons (fp2:make-intent-cmd
                   #:source 'macro-scout
                   #:priority 2 ; governor-param: P2 last-stand rally priority
                   #:squad-or-group-id 'last-stand-rally
                   #:unit-tags batch-tags
                   #:ability-id 16 ; physics: AbilityId.MOVE = 16
                   #:target-kind 'point
                   #:target-x (car primary-obj-xy)
                   #:target-y (cdr primary-obj-xy))
                  last-stand-intents)))
    (define due-rally-bldgs
      (filter (lambda (b)
                (define bid (and (hash? b) (hash-ref b 'id 0))) ; physics: 0 null tag
                (and bid
                     (> bid 0) ; physics: positive structure tag
                     (>= (exact->inexact (hash-ref b 'build-progress 1.0)) SC2-BUILD-COMPLETE-PROGRESS) ; physics: 1.0 ready
                     (memq (fast-canonical-structure-sym (unit-type-sym b))
                           '(hatchery lair hive barracks factory starport
                             gateway robotics-facility stargate))
                     (not (hash-has-key? last-stand-rally-ht bid))))
              ally-bldgs))
    (when (pair? due-rally-bldgs)
      (define b0 (car due-rally-bldgs))
      (define b0id (hash-ref b0 'id 0)) ; physics: 0 null tag
      (set! pending-last-stand-tags (cons (cons b0id 3673) pending-last-stand-tags)) ; physics: 3673 = RALLY_UNITS
      (set! last-stand-intents
            (cons (fp2:make-intent-cmd
                   #:source 'macro-rally
                   #:priority 3 ; governor-param: P3 structure rally priority
                   #:squad-or-group-id 'base-macro-1
                   #:unit-tags (list b0id)
                   #:ability-id 3673 ; physics: AbilityId.RALLY_UNITS = 3673
                   #:target-kind 'point
                   #:target-x (car primary-obj-xy)
                   #:target-y (cdr primary-obj-xy))
                  last-stand-intents))))

  ;; Urgent Nuke Red-Dot (`EffectId=7` / `obs['nuke-points]`) `11.5t`-Clear Evacuation:
  ;; Evacuates all friendly workers and mobile units within `<= 10.5t` of any active `(nx, ny)`
  ;; via `priority 1` `>= 4`-unit batched cohorts (`urgent? = #t` camera glance when off-screen).
  (define nuke-evac-intents '())
  (define nuke-evac-cam-bids '())
  (define evacuated-nuke-tag-set (mutable-seteqv))
  (define nuke-evac-cmd-ht
    (hash-ref! (rt-l2-scratch rt) 'v2-nuke-evac-cmd-ht (lambda () (make-hasheqv))))
  (define nuke-mode-exit-ht
    (hash-ref! (rt-l2-scratch rt) 'v2-nuke-mode-exit-ht (lambda () (make-hasheqv))))
  (define (nuke-immobilized-mode-exit-aid u)
    (define rsym (unit-type-sym u))
    (define csym (fast-canonical-unit-sym rsym))
    (define uab (safe-nonneg-int (hash-ref u 'order-ability-id 0) 0)) ; physics: 0 idle ability
    (define bur?
      (or (eq? (hash-ref u 'burrowed #f) #t)
          (eq? (hash-ref u 'burrowed? #f) #t)
          (eq? (hash-ref u 'is-burrowed #f) #t)))
    (cond
      [(or (memq rsym '(siege-tank-sieged siegetanksieged SiegeTankSieged))
           (and (eq? csym 'siege-tank) (eq? (hash-ref u 'sieged #f) #t)))
       390] ; sc2-constant: 390 = MORPH_UNSIEGE
      [(or (memq rsym '(lurker-mp-burrowed lurker-burrowed lurkermpburrowed LurkerMPBurrowed))
           (and (eq? csym 'lurker) bur?))
       2110] ; sc2-constant: 2110 = BURROWUP_LURKER
      [(or (memq rsym '(widow-mine-burrowed widowmineburrowed WidowMineBurrowed))
           (and (eq? csym 'widow-mine) bur?))
       2097] ; sc2-constant: 2097 = BURROWUP_WIDOWMINE
      [(memq rsym '(liberator-ag liberatorag LiberatorAG))
       2560] ; sc2-constant: 2560 = MORPH_LIBERATORAAMODE
      [(memq rsym '(warp-prism-phasing warpprismphasing WarpPrismPhasing))
       1530] ; sc2-constant: 1530 = MORPH_WARPPRISMTRANSPORTMODE
      [(and (eq? csym 'warp-prism) (= uab 1528)) ; sc2-constant: 1528 = in-progress MORPH_WARPPRISMPHASINGMODE
       1529] ; sc2-constant: 1529 = CANCEL_MORPHWARPPRISMPHASINGMODE
      [(memq rsym '(observer-siege-mode observersiegemode))
       3739] ; sc2-constant: 3739 = MORPH_OBSERVERMODE
      [(memq rsym '(overseer-siege-mode overseersiegemode))
       3745] ; sc2-constant: 3745 = MORPH_OVERSEERMODE
      [(or (memq rsym '(zergling-burrowed baneling-burrowed roach-burrowed hydralisk-burrowed
                        infestor-burrowed swarm-host-burrowed ultralisk-burrowed queen-burrowed drone-burrowed))
           (and bur? (memq csym '(zergling baneling roach hydralisk infestor swarm-host ultralisk queen drone))))
       3662] ; sc2-constant: 3662 = BURROWUP
      [else #f]))
  (when (pair? active-nuke-pts)
    (define all-ally-mobile-pool
      (let ([seen-m (mutable-seteqv)])
        (for/fold ([acc '()] #:result (reverse acc))
                  ([u (in-list (append workers ally-units))]
                   #:when (and (hash? u) (> (hash-ref u 'id 0) 0)
                               (real? (hash-ref u 'x #f)) (real? (hash-ref u 'y #f))))
          (define uid (hash-ref u 'id 0)) ; physics: 0 null tag
          (define rsym (unit-type-sym u))
          (define usym (fast-canonical-unit-sym rsym))
          (if (or (set-member? seen-m uid)
                  (memq rsym '(larva egg cocoon baneling-cocoon ravager-cocoon lurker-egg lurker-mp-egg
                               brood-lord-cocoon creep-tumor creep-tumor-burrowed creep-tumor-queen))
                  (memq usym '(larva egg cocoon creep-tumor stasis-ward oracle-stasis-trap force-field
                               auto-turret point-defense-drone interceptor locust-mp locust-mp-flying
                               broodling mule adept-phase-shift disruptor-phased)))
              acc
              (begin (set-add! seen-m uid) (cons u acc))))))
    (define (clear-of-all-nukes-11-5? px py)
      (define qx (fp2:quantize-fairplay-grid px fp2:FAIRPLAY-MINIMAP-GRID-TILES))
      (define qy (fp2:quantize-fairplay-grid py fp2:FAIRPLAY-MINIMAP-GRID-TILES))
      (for/and ([np2 (in-list active-nuke-pts)])
        (and (>= (fast-dist2d px py (car np2) (cdr np2)) 11.6) ; physics: >=11.5t clear of Nuke blast radius
             (>= (fast-dist2d qx qy (car np2) (cdr np2)) 11.6)))) ; physics: >=11.5t clear after 3.0t minimap quantization
    (define vp-fix-nuke? (fp2:attention-feedback-fixation-ready? fb-pre))
    (for ([np (in-list active-nuke-pts)] [np-idx (in-naturals 1)]) ; physics: 1-based nuke index
      (define nx (car np))
      (define ny (cdr np))
      (define endangered
        (filter (lambda (u)
                  (<= (fast-dist2d nx ny
                                   (exact->inexact (hash-ref u 'x 9999.0)) ; physics: off-map sentinel
                                   (exact->inexact (hash-ref u 'y 9999.0))) ; physics: off-map sentinel
                      10.5)) ; physics: <=10.5t inside Nuke blast evacuation ring
                all-ally-mobile-pool))
      (when (pair? endangered)
        (for ([u (in-list endangered)]) (set-add! evacuated-nuke-tag-set (hash-ref u 'id 0)))
        (define n-end (max 1 (length endangered))) ; physics: >=1 denominator
        (define ucx (/ (for/sum ([u (in-list endangered)]) (exact->inexact (hash-ref u 'x nx))) n-end))
        (define ucy (/ (for/sum ([u (in-list endangered)]) (exact->inexact (hash-ref u 'y ny))) n-end))
        (define any-offscreen-end?
          (ormap (lambda (u)
                   (not (and vp-fix-nuke?
                             (fp2:in-fairplay-viewport?
                              eff-cam-x eff-cam-y
                              (exact->inexact (hash-ref u 'x nx))
                              (exact->inexact (hash-ref u 'y ny))
                              22.0 15.0)))) ; physics: 22x15 inner viewport margin
                 endangered))
        (cond
          [any-offscreen-end?
           (set! nuke-evac-cam-bids
                 (cons (fp2:camera-bid 'nuke-evac ucx ucy 1.95 #t 16) ; governor-param: 1.95 max crisis salience / 16f urgent Nuke glance
                       nuke-evac-cam-bids))]
          [vp-fix-nuke?
           (set! nuke-evac-cam-bids
                 (cons (fp2:camera-bid 'nuke-evac eff-cam-x eff-cam-y 1.95 #t 12) ; governor-param: 0-SPM hold prevents same-step camera steal
                       nuke-evac-cam-bids))])
        (define safe-th-pt
          (let ([sths (filter (lambda (tp)
                                (for/and ([np2 (in-list active-nuke-pts)])
                                  (>= (fast-dist2d (car tp) (cdr tp) (car np2) (cdr np2)) 14.0))) ; physics: >=14.0t safe TownHall
                              own-ready-th-pts)])
            (and (pair? sths)
                 (argmin (lambda (tp) (fast-dist2d ucx ucy (car tp) (cdr tp))) sths))))
        (define base-ang
          (cond
            [safe-th-pt (atan (- (cdr safe-th-pt) ny) (- (car safe-th-pt) nx))]
            [(> (fast-dist2d ucx ucy nx ny) 0.5) (atan (- ucy ny) (- ucx nx))] ; physics: radial away from Nuke dot
            [else (atan (- base-y ny) (- base-x nx))]))
        (define evac-xy
          (or (for*/or ([r (in-list '(13.5 14.5 15.5 16.5 12.5 18.0))] ; physics: >=11.5t-clear evacuation ring
                        [da (in-list '(0.0 0.35 -0.35 0.70 -0.70 1.05 -1.05 1.57 -1.57 2.20 -2.20 3.14159))])
                (define px (+ nx (* r (cos (+ base-ang da)))))
                (define py (+ ny (* r (sin (+ base-ang da)))))
                (and (placement:placement-in-playable-bounds? px py)
                     (clear-of-all-nukes-11-5? px py)
                     (placement:sc2-grid-pathable? map-grids px py #t)
                     (cons px py)))
              (for*/or ([r (in-list '(14.0 15.5 17.0))] ; physics: fallback clear ring
                        [da (in-list '(0.0 0.52 -0.52 1.05 -1.05 1.57 -1.57 2.20 -2.20 3.14159))])
                (define px (+ nx (* r (cos (+ base-ang da)))))
                (define py (+ ny (* r (sin (+ base-ang da)))))
                (and (placement:placement-in-playable-bounds? px py)
                     (clear-of-all-nukes-11-5? px py)
                     (cons px py)))
              (cons (+ nx (* 14.5 (cos base-ang))) (+ ny (* 14.5 (sin base-ang)))))) ; physics: 14.5t guaranteed clear offset
        (define ex-tgt (car evac-xy))
        (define ey-tgt (cdr evac-xy))
        (define-values (immob-end mob-end)
          (partition (lambda (u) (and (nuke-immobilized-mode-exit-aid u) #t)) endangered))
        (when (pair? immob-end)
          (define exit-buckets (make-hasheqv))
          (for ([iu (in-list immob-end)])
            (define iuid (hash-ref iu 'id 0)) ; physics: 0 null tag
            (define iaid (nuke-immobilized-mode-exit-aid iu))
            (define iuab (safe-nonneg-int (hash-ref iu 'order-ability-id 0) 0)) ; physics: 0 idle ability
            (define last-mf (hash-ref nuke-mode-exit-ht iuid -1000)) ; governor-param: -1000 initial ready frame
            (define i-on-vp?
              (and vp-fix-nuke?
                   (fp2:in-fairplay-viewport?
                    eff-cam-x eff-cam-y
                    (exact->inexact (hash-ref iu 'x nx))
                    (exact->inexact (hash-ref iu 'y ny))
                    22.0 15.0))) ; physics: 22x15 inner viewport margin
            (when (and iaid
                       (or i-on-vp? (set-member? bound-cg09-tags iuid))
                       (or (not (= iuab iaid))
                           (>= (- frame (if (< frame last-mf) -1000 last-mf)) 24)) ; governor-param: 24f mode-exit retry cadence
                       (>= (- frame (if (< frame last-mf) -1000 last-mf)) 16)) ; governor-param: 16f anti-spam debounce
              (hash-set! exit-buckets iaid (cons iu (hash-ref exit-buckets iaid '())))))
          (for ([(eaid eus) (in-hash exit-buckets)])
            (define rev-eus (reverse eus))
            (define etags (map (lambda (u) (hash-ref u 'id 0)) rev-eus))
            (define u0 (car rev-eus))
            (for ([et (in-list etags)])
              (set! pending-nuke-mode-exits (cons (cons et eaid) pending-nuke-mode-exits)))
            (set! nuke-evac-intents
                  (cons (fp2:make-intent-cmd
                         #:source 'tactical-squad
                         #:priority 0 ; governor-param: P0 survival Nuke mode-exit before evacuation Move
                         #:squad-or-group-id (string->symbol (format "nuke-exit-~a-~a" np-idx eaid))
                         #:unit-tags etags
                         #:ability-id eaid
                         #:target-kind 'none
                         #:target-x (exact->inexact (hash-ref u0 'x nx))
                         #:target-y (exact->inexact (hash-ref u0 'y ny)))
                        nuke-evac-intents))))
        (define-values (on-vp-end off-end)
          (partition (lambda (u)
                       (and vp-fix-nuke?
                            (fp2:in-fairplay-viewport?
                             eff-cam-x eff-cam-y
                             (exact->inexact (hash-ref u 'x nx))
                             (exact->inexact (hash-ref u 'y ny))
                             22.0 15.0))) ; physics: 22x15 inner viewport margin
                     mob-end))
        (define off-cg-end
          (filter (lambda (u) (set-member? bound-cg09-tags (hash-ref u 'id 0))) off-end))
        (define (pad-cohort-to-4 seed-recs pred?)
          (if (or (null? seed-recs) (>= (length seed-recs) 4)) ; pro-data: >=4-unit batched cohort floor
              seed-recs
              (let* ([seed-ids (list->seteqv (map (lambda (u) (hash-ref u 'id 0)) seed-recs))]
                     [extras
                      (sort
                       (filter (lambda (u)
                                 (define uid (hash-ref u 'id 0))
                                 (and (not (set-member? seed-ids uid))
                                      (not (set-member? claimed-builders uid))
                                      (not (nuke-immobilized-mode-exit-aid u))
                                      (pred? u)
                                      (<= (fast-dist2d nx ny
                                                       (exact->inexact (hash-ref u 'x 9999.0))
                                                       (exact->inexact (hash-ref u 'y 9999.0)))
                                          16.5))) ; physics: <=16.5t nearby cohort padding ring
                               all-ally-mobile-pool)
                       < #:key (lambda (u)
                                 (fast-dist2d nx ny
                                              (exact->inexact (hash-ref u 'x nx))
                                              (exact->inexact (hash-ref u 'y ny)))))]
                     [need (- 4 (length seed-recs))]) ; pro-data: pad up to 4 units
                (append seed-recs (take extras (min need (length extras)))))))
        (define (unit-nuke-evac-due? u)
          (define uid (hash-ref u 'id 0)) ; physics: 0 null tag
          (define prev-v (hash-ref nuke-evac-cmd-ht uid #f))
          (define uab (safe-nonneg-int (hash-ref u 'order-ability-id 0) 0)) ; physics: 0 idle ability
          (or (not (vector? prev-v))
              (>= (- frame (if (< frame (vector-ref prev-v 0)) -1000 (vector-ref prev-v 0))) 24) ; governor-param: 24f retry cadence
              (and (> uab 0) (not (= uab 16))) ; physics: 16 = MOVE overridden by non-move order
              (not (clear-of-all-nukes-11-5? (vector-ref prev-v 1) (vector-ref prev-v 2)))))
        (define (mark-nuke-evac-hold! ulist)
          (for ([u (in-list ulist)])
            (define ut (hash-ref u 'id 0))
            (when (> ut 0)
              (set-add! evacuated-nuke-tag-set ut)
              (when (hash-has-key? workers-by-id ut)
                (hash-set! nuke-evac-until-ht ut (+ frame 56)))))) ; physics: 56f (>28f FP-2 lockout)
        (mark-nuke-evac-hold! on-vp-end)
        (mark-nuke-evac-hold! off-cg-end)
        (define (emit-nuke-cohort! seed-recs pad-pred? grp-sym)
          (define due-seeds (filter unit-nuke-evac-due? seed-recs))
          (when (pair? due-seeds)
            (define cohort (pad-cohort-to-4 due-seeds pad-pred?))
            (define c-tags (map (lambda (u) (hash-ref u 'id 0)) cohort)) ; physics: 0 null tag
            (mark-nuke-evac-hold! cohort)
            (for ([ut (in-list c-tags)])
              (set! pending-nuke-evac-commits
                    (cons (vector ut ex-tgt ey-tgt) pending-nuke-evac-commits)))
            (set! nuke-evac-intents
                  (cons (fp2:make-intent-cmd
                         #:source 'macro-scout
                         #:priority 0 ; governor-param: P0 survival Nuke evacuation Move
                         #:squad-or-group-id grp-sym
                         #:unit-tags c-tags
                         #:ability-id 16 ; physics: AbilityId.MOVE = 16
                         #:target-kind 'point
                         #:target-x ex-tgt
                         #:target-y ey-tgt)
                        nuke-evac-intents))))
        (emit-nuke-cohort!
         on-vp-end
         (lambda (u)
           (and vp-fix-nuke?
                (fp2:in-fairplay-viewport?
                 eff-cam-x eff-cam-y
                 (exact->inexact (hash-ref u 'x nx))
                 (exact->inexact (hash-ref u 'y ny))
                 22.0 15.0)))
         (string->symbol (format "nuke-evac-vp-~a" np-idx)))
        (emit-nuke-cohort!
         off-cg-end
         (lambda (u) (set-member? bound-cg09-tags (hash-ref u 'id 0)))
         (string->symbol (format "nuke-evac-cg-~a" np-idx))))))

  ;; ---------------------------------------------------------------------------
  ;; Stage 5: Layer 4.5 Fair-Play & Attention Controller (`fp2:step-human-attention-controller!`)
  ;; ---------------------------------------------------------------------------
  (define urgent-tactical-scans
    (filter (lambda (ic) (= (fp2:intent-cmd-ability-id ic) 399)) tactical-intents)) ; physics: 399 = SCANNER_SWEEP preempts same-OC train-scv/MULE
  (define other-tactical-intents
    (filter-map
     (lambda (ic)
       (and (not (= (fp2:intent-cmd-ability-id ic) 399)) ; physics: non-scan tactical intents
            (if (set-empty? step-morphing-unit-tags)
                ic
                (let ([rem-tags (filter (lambda (t) (not (set-member? step-morphing-unit-tags t)))
                                        (fp2:intent-cmd-unit-tags ic))])
                  (and (pair? rem-tags)
                       (struct-copy fp2:intent-cmd ic [unit-tags rem-tags]))))))
     tactical-intents))
  (define urgent-macro-scans
    (filter (lambda (ic)
              (and (= (fp2:intent-cmd-ability-id ic) 399) ; physics: 399 = SCANNER_SWEEP
                   (fp2:attention-feedback-fixation-ready? fb-pre)
                   (fp2:in-fairplay-viewport?
                    (fp2:attention-feedback-cam-x fb-pre)
                    (fp2:attention-feedback-cam-y fb-pre)
                    (fp2:intent-cmd-target-x ic)
                    (fp2:intent-cmd-target-y ic))))
            macro-intents))
  (define rem-macro-intents
    (if (null? urgent-macro-scans)
        macro-intents
        (filter (lambda (ic) (not (memq ic urgent-macro-scans))) macro-intents)))
  (define (strip-nuke-evac-tags ilist)
    (if (set-empty? evacuated-nuke-tag-set)
        ilist
        (filter-map
         (lambda (ic)
           (define rem (filter (lambda (t) (not (set-member? evacuated-nuke-tag-set t)))
                               (fp2:intent-cmd-unit-tags ic)))
           (and (pair? rem)
                (if (= (length rem) (length (fp2:intent-cmd-unit-tags ic)))
                    ic
                    (struct-copy fp2:intent-cmd ic [unit-tags rem]))))
         ilist)))
  (define (pt-within-nuke-11-5? px py)
    (for/or ([np (in-list active-nuke-pts)])
      (<= (fast-dist2d px py (car np) (cdr np)) 11.5))) ; physics: <=11.5t Nuke keep-out radius
  (define (seg-crosses-nuke-11-5? ax ay bx by)
    (define dx (- bx ax))
    (define dy (- by ay))
    (define len2 (+ (* dx dx) (* dy dy)))
    (for/or ([np (in-list active-nuke-pts)])
      (define nx (car np))
      (define ny (cdr np))
      (if (<= len2 1e-6) ; physics: degenerate zero-length segment
          (<= (fast-dist2d ax ay nx ny) 11.5) ; physics: <=11.5t Nuke keep-out radius
          (let* ([t (max 0.0 (min 1.0 (/ (+ (* (- nx ax) dx) (* (- ny ay) dy)) len2)))] ; physics: [0,1] segment projection
                 [cx (+ ax (* t dx))]
                 [cy (+ ay (* t dy))])
            (<= (fast-dist2d cx cy nx ny) 11.5))))) ; physics: <=11.5t chord intersection with Nuke keep-out
  (define (filter-tactical-intents-nuke-keepout ilist)
    (if (null? active-nuke-pts)
        (strip-nuke-evac-tags ilist)
        (let* ([ally-bt-nk (frame-perception-ally-by-tag step-fp)]
               [ally-bldg-bt-nk
                (for/fold ([h (hasheqv)]) ([ab (in-list ally-bldgs)]
                                           #:when (and (hash? ab) (> (hash-ref ab 'id 0) 0))) ; physics: positive structure tag
                  (hash-set h (hash-ref ab 'id 0) ab))]
               [enemy-bt-nk
                (for/fold ([h (hasheqv)]) ([er (in-list (append enemy-units enemy-bldgs))]
                                           #:when (and (hash? er) (> (hash-ref er 'id 0) 0)))
                  (hash-set h (hash-ref er 'id 0) er))]
               [lookup-ally-nk
                (lambda (t)
                  (or (and (hash? ally-bt-nk) (hash-ref ally-bt-nk t #f))
                      (hash-ref workers-by-id t #f)))]
               [melee-or-worker-nk?
                (lambda (u)
                  (and (hash? u)
                       (memq (fast-canonical-unit-sym (unit-type-sym u))
                             '(scv probe drone zealot zergling baneling ultralisk dark-templar hellbat broodling))))])
          (filter-map
           (lambda (ic)
             (define rem0
               (filter (lambda (t)
                         (and (not (set-member? evacuated-nuke-tag-set t))
                              (let ([u (lookup-ally-nk t)])
                                (or (not (and (hash? u) (real? (hash-ref u 'x #f)) (real? (hash-ref u 'y #f))))
                                    (not (pt-within-nuke-11-5? (exact->inexact (hash-ref u 'x 0.0))
                                                               (exact->inexact (hash-ref u 'y 0.0))))))))
                       (fp2:intent-cmd-unit-tags ic)))
             (and (pair? rem0)
                  (let ([tk (fp2:intent-cmd-target-kind ic)]
                        [ab-id (fp2:intent-cmd-ability-id ic)]
                        [with-tags (lambda (ts) (if (= (length ts) (length (fp2:intent-cmd-unit-tags ic)))
                                                    ic
                                                    (struct-copy fp2:intent-cmd ic [unit-tags ts])))])
                    (case tk
                      [(none) (with-tags rem0)]
                      [(unit)
                       (define ttag (fp2:intent-cmd-target-unit-tag ic))
                       (define erec (hash-ref enemy-bt-nk ttag #f))
                       (define trec (or erec (lookup-ally-nk ttag) (hash-ref ally-bldg-bt-nk ttag #f)))
                       (define tx (if (and (hash? trec) (real? (hash-ref trec 'x #f)))
                                      (exact->inexact (hash-ref trec 'x 0.0))
                                      (exact->inexact (fp2:intent-cmd-target-x ic))))
                       (define ty (if (and (hash? trec) (real? (hash-ref trec 'y #f)))
                                      (exact->inexact (hash-ref trec 'y 0.0))
                                      (exact->inexact (fp2:intent-cmd-target-y ic))))
                       (cond
                         [(not (pt-within-nuke-11-5? tx ty)) (with-tags rem0)]
                         [(and (hash? erec)
                               (eq? (fast-canonical-unit-sym (unit-type-sym erec)) 'ghost)
                               (memv ab-id '(23 140 324 401 1628 2067 2324))) ; sc2-constant: ranged Attack/Feedback/Snipe/Yamato/EMP/Abduct on Ghost
                          (define ranged-rem (filter (lambda (t) (not (melee-or-worker-nk? (lookup-ally-nk t)))) rem0))
                          (and (pair? ranged-rem) (with-tags ranged-rem))]
                         [else #f])]
                      [(point)
                       (define tx (exact->inexact (fp2:intent-cmd-target-x ic)))
                       (define ty (exact->inexact (fp2:intent-cmd-target-y ic)))
                       (define qtx (fp2:quantize-fairplay-grid tx fp2:FAIRPLAY-MINIMAP-GRID-TILES))
                       (define qty (fp2:quantize-fairplay-grid ty fp2:FAIRPLAY-MINIMAP-GRID-TILES))
                       (define n-r (max 1 (length rem0))) ; physics: >=1 denominator
                       (define ucx (/ (for/sum ([t (in-list rem0)])
                                        (let ([u (lookup-ally-nk t)])
                                          (if (and (hash? u) (real? (hash-ref u 'x #f))) (exact->inexact (hash-ref u 'x tx)) tx)))
                                      n-r))
                       (define ucy (/ (for/sum ([t (in-list rem0)])
                                        (let ([u (lookup-ally-nk t)])
                                          (if (and (hash? u) (real? (hash-ref u 'y #f))) (exact->inexact (hash-ref u 'y ty)) ty)))
                                      n-r))
                       (cond
                         [(not (or (pt-within-nuke-11-5? tx ty)
                                   (and (memv ab-id '(16 17 23)) (pt-within-nuke-11-5? qtx qty)) ; physics: 16/17/23 minimap-quantized target
                                   (seg-crosses-nuke-11-5? ucx ucy tx ty)))
                          (with-tags rem0)]
                         [(and (memv ab-id '(637 1036 1628)) ; sc2-constant: Bile / PsiStorm / EMP on visible Ghost
                               (for/or ([eu (in-list enemy-units)] #:when (hash? eu))
                                 (and (eq? (fast-canonical-unit-sym (unit-type-sym eu)) 'ghost)
                                      (<= (fast-dist2d tx ty (exact->inexact (hash-ref eu 'x 9999.0)) (exact->inexact (hash-ref eu 'y 9999.0))) 2.5)))) ; physics: <=2.5t AoE Ghost radius
                          (with-tags rem0)]
                         [else
                          (define near-np
                            (argmin (lambda (np) (fast-dist2d ucx ucy (car np) (cdr np))) active-nuke-pts))
                          (define nx0 (car near-np))
                          (define ny0 (cdr near-np))
                          (and (> (fast-dist2d ucx ucy nx0 ny0) 16.5) ; physics: >16.5t approaching cohort clamps to perimeter; <=16.5t holds steady
                               (let* ([ang (atan (- ucy ny0) (- ucx nx0))]
                                      [clx (+ nx0 (* 13.5 (cos ang)))] ; physics: 13.5t safe perimeter standoff
                                      [cly (+ ny0 (* 13.5 (sin ang)))]
                                      [qclx (fp2:quantize-fairplay-grid clx fp2:FAIRPLAY-MINIMAP-GRID-TILES)]
                                      [qcly (fp2:quantize-fairplay-grid cly fp2:FAIRPLAY-MINIMAP-GRID-TILES)])
                                 (and (placement:placement-in-playable-bounds? clx cly)
                                      (not (pt-within-nuke-11-5? clx cly))
                                      (not (pt-within-nuke-11-5? qclx qcly))
                                      (struct-copy fp2:intent-cmd ic [unit-tags rem0] [target-x clx] [target-y cly]))))])]
                      [else (with-tags rem0)]))))
           ilist))))
  (define recall-stun-ht
    (hash-ref! (rt-l2-scratch rt) 'v2-active-recall-stun-until-by-tag (lambda () (make-hasheqv))))
  (define all-intents
    (filter-intents-by-recall-stun
     (append urgent-recall-intents
             urgent-tactical-scans
             (reverse nuke-evac-intents)
             (reverse urgent-macro-scans)
             (strip-nuke-evac-tags (reverse rem-macro-intents))
             (strip-nuke-evac-tags (reverse sat-intents))
             (filter-tactical-intents-nuke-keepout other-tactical-intents)
             (strip-nuke-evac-tags (reverse last-stand-intents)))
     recall-stun-ht
     frame))
  (define main-army-combat-20t?
    (let ([msv (findf (lambda (sv) (eq? (t2:squad-view-id sv) 'main-army))
                      (t2:tactics-step-result-squad-views t-out))])
      (and msv
           (pair? (t2:squad-view-unit-tags msv))
           (let ([mcx (t2:squad-view-centroid-x msv)]
                 [mcy (t2:squad-view-centroid-y msv)])
             (for/or ([eu (in-list enemy-units)] #:when (and (hash? eu) (combat-unit-record? eu #t)))
               (<= (fast-dist2d mcx mcy
                                (exact->inexact (hash-ref eu 'x 9999.0))
                                (exact->inexact (hash-ref eu 'y 9999.0)))
                   20.0)))))) ; physics: <=20.0t active main-army combat radius
  (define eff-macro-cam-bids
    (if main-army-combat-20t?
        (map (lambda (cb)
               (if (and (eq? (fp2:camera-bid-region-id cb) 'creep-front)
                        (> (fp2:camera-bid-salience cb) 0.92)) ; governor-param: clamp overdue 0.99 creep boost during <=20t main-army combat
                   (struct-copy fp2:camera-bid cb [salience 0.86]) ; governor-param: 0.86 non-boosted salience during combat
                   cb))
             macro-cam-bids)
        macro-cam-bids))
  (define main-enemy-workers-15t
    (filter (lambda (e)
              (and (hash? e)
                   (memq (fast-canonical-unit-sym (unit-type-sym e)) '(probe scv drone))
                   (<= (fast-dist2d base-x base-y
                                    (exact->inexact (hash-ref e 'x 9999.0)) ; physics: off-map sentinel
                                    (exact->inexact (hash-ref e 'y 9999.0))) ; physics: off-map sentinel
                       15.0))) ; physics: <=15.0t Main TownHall worker-rush perimeter
            enemy-units))
  (define active-worker-rush-melee-15t?
    (and (>= (length main-enemy-workers-15t) 6) ; pro-data: >=6 enemy workers within 15.0t of Main TownHall
         (or (pair? leased-def-worker-tags)
             (for/or ([ew (in-list main-enemy-workers-15t)])
               (define ewx (exact->inexact (hash-ref ew 'x 9999.0)))
               (define ewy (exact->inexact (hash-ref ew 'y 9999.0)))
               (or (<= (fast-dist2d base-x base-y ewx ewy) 8.0) ; physics: <=8.0t direct TownHall/mineral-line contact
                   (for/or ([w (in-list workers)])
                     (<= (fast-dist2d ewx ewy
                                      (exact->inexact (hash-ref w 'x base-x))
                                      (exact->inexact (hash-ref w 'y base-y)))
                         6.0))))))) ; physics: <=6.0t active worker-vs-worker melee contact
  (define (clamp-wr-cam-pt fx fy)
    (if (not pre-combat-worker-rush?)
        (values fx fy)
        (let* ([dx (- fx base-x)]
               [dy (- fy base-y)]
               [d (sqrt (+ (* dx dx) (* dy dy)))])
          (if (<= d 3.5) ; physics: <=3.5t around Main TownHall keeps Main minerals + 11.5t plateau inside 16t viewport
              (values fx fy)
              (values (+ base-x (* 3.5 (/ dx d)))
                      (+ base-y (* 3.5 (/ dy d))))))))
  (define eff-tactical-cam-bids
    (if (not active-worker-rush-melee-15t?)
        (if pre-combat-worker-rush?
            (map (lambda (cb)
                   (if (eq? (fp2:camera-bid-region-id cb) 'home-defense)
                       (let-values ([(cfx cfy) (clamp-wr-cam-pt (fp2:camera-bid-focus-x cb) (fp2:camera-bid-focus-y cb))])
                         (struct-copy fp2:camera-bid cb [focus-x cfx] [focus-y cfy]))
                       cb))
                 tactical-cam-bids)
            tactical-cam-bids)
        (let* ([has-hd? (ormap (lambda (cb) (eq? (fp2:camera-bid-region-id cb) 'home-defense)) tactical-cam-bids)]
               [boosted
                (map (lambda (cb)
                       (if (eq? (fp2:camera-bid-region-id cb) 'home-defense)
                           (let-values ([(cfx cfy) (clamp-wr-cam-pt (fp2:camera-bid-focus-x cb) (fp2:camera-bid-focus-y cb))])
                             (struct-copy fp2:camera-bid cb
                                          [focus-x cfx]
                                          [focus-y cfy]
                                          [salience (max 1.18 (fp2:camera-bid-salience cb))] ; governor-param: >=1.12 (1.18 beats 1.12 build glance)
                                          [urgent-crisis? #t]))
                           cb))
                     tactical-cam-bids)])
          (if has-hd?
              boosted
              (let* ([nen (max 1 (length main-enemy-workers-15t))] ; physics: >=1 denominator
                     [ecx (/ (for/sum ([ew (in-list main-enemy-workers-15t)]) (exact->inexact (hash-ref ew 'x base-x))) nen)]
                     [ecy (/ (for/sum ([ew (in-list main-enemy-workers-15t)]) (exact->inexact (hash-ref ew 'y base-y))) nen)])
                (define-values (hcx hcy) (clamp-wr-cam-pt (* 0.5 (+ base-x ecx)) (* 0.5 (+ base-y ecy))))
                (cons (fp2:camera-bid 'home-defense hcx hcy 1.18 #t 12) ; governor-param: 1.18 crisis home-defense hold
                      boosted))))))
  (define all-cam-bids
    (append nuke-evac-cam-bids eff-macro-cam-bids eff-tactical-cam-bids last-stand-cam-bids))

  (define fp-res
    (parameterize ([sb2:current-fairplay-fp4a-built-in-place-th-pts built-in-place-own-th-pts]
                   [sb2:current-fairplay-fp4a-hazard-pts (append known-enemy-th-pts fogged-reloc-hazard-pad-pts)])
      (let-values ([(_ opt-kws) (procedure-keywords fp2:step-human-attention-controller!)])
        (if (or (not opt-kws) (memq '#:auto-sweep-cg1-exclude-tags opt-kws))
            (keyword-apply fp2:step-human-attention-controller!
                           '(#:auto-sweep-cg1-exclude-tags)
                           (list non-main-squad-tags)
                           (list ctrl step-fp frame all-intents all-cam-bids))
            (fp2:step-human-attention-controller! ctrl step-fp frame all-intents all-cam-bids)))))

  ;; Closed-Loop Wire Confirmation: Commit tactics ledger, worker saturation latches,
  ;; construction lifecycle / mineral escrow, halted-resume debounce, scout latch, and
  ;; scan cooldown STRICTLY for `(actor-tag . ability-id)` pairs present in `emitted-sigs`!
  (define emitted-sigs (fp2:fairplay-step-result-emitted-cmd-sigs fp-res))
  (t2:record-batches-in-order-ledger!
   oledger
   (t2:tactics-step-result-command-batches t-out)
   frame
   #:emitted-sigs emitted-sigs)
  (wsat:commit-worker-saturation-directives! (rt-worker-sat-state rt) emitted-sigs)

  (when (> (hash-count emitted-sigs) 0) ; physics: >=1 wire-confirmed unit command
    (for ([rec (in-list pending-ledger-records)])
      (define actor-id (vector-ref rec 0)) ; governor-param: actor tag slot
      (define req-aid (vector-ref rec 1)) ; governor-param: ability-id slot
      (when (fp2:emitted-cmd-sig-present? emitted-sigs actor-id req-aid)
        (define okind (vector-ref rec 2)) ; governor-param: order kind slot
        (define osym (vector-ref rec 3)) ; governor-param: structure/upgrade symbol slot
        (define tid (vector-ref rec 4)) ; governor-param: target unit tag slot
        (define ox (vector-ref rec 5)) ; governor-param: target X slot
        (define oy (vector-ref rec 6)) ; governor-param: target Y slot
        (order-ledger-record-issued! oledger actor-id okind osym
                                     #:target-id tid #:target-x ox #:target-y oy #:frame frame)
        (when (and (memq okind '(build expand)) (zero? tid))
          (order-ledger-reserve-build-site! oledger osym ox oy actor-id frame))))
    (for ([crec (in-list pending-construction-commits)])
      (define c-state (vector-ref crec 0)) ; governor-param: lifecycle state slot
      (define c-sym (vector-ref crec 1)) ; governor-param: structure symbol slot
      (define c-kind (vector-ref crec 2)) ; governor-param: build/expand kind slot
      (define c-wid (vector-ref crec 3)) ; governor-param: builder worker tag slot
      (define c-tid (vector-ref crec 4)) ; governor-param: target unit tag slot
      (define c-tx (vector-ref crec 5)) ; governor-param: target X slot
      (define c-ty (vector-ref crec 6)) ; governor-param: target Y slot
      (define c-mcost (vector-ref crec 7)) ; governor-param: mineral escrow slot
      (define c-gcost (vector-ref crec 8)) ; governor-param: gas escrow slot
      (define c-start (vector-ref crec 9)) ; governor-param: started frame slot
      (define c-aid (vector-ref crec 10)) ; governor-param: required wire ability-id slot
      (define c-proxy? (vector-ref crec 11)) ; governor-param: proxy builder flag slot
      (when (fp2:emitted-cmd-sig-present? emitted-sigs c-wid c-aid)
        (define ckey
          (list c-sym
                (exact-round (* 2.0 c-tx)) ; physics: 0.5t lattice coordinate key
                (exact-round (* 2.0 c-ty)))) ; physics: 0.5t lattice coordinate key
        (hash-set! ctable ckey
                   (vector c-state c-sym c-kind c-wid c-tid c-tx c-ty c-mcost c-gcost c-start frame c-proxy?))
        (when (and c-proxy? (cheese-mode-active? rt))
          (define cst (rt-cheese-state rt))
          (define prev-p (let ([v (hash-ref cst 'dispatched-proxy-builder-tags '())]) (if (list? v) v '())))
          (unless (memv c-wid prev-p)
            (hash-set! cst 'dispatched-proxy-builder-tags (cons c-wid prev-p)))
          (define prev-pw (let ([v (hash-ref cst 'proxy-worker-tags '())]) (if (list? v) v '())))
          (unless (memv c-wid prev-pw)
            (hash-set! cst 'proxy-worker-tags (cons c-wid prev-pw))))))
    (for ([hrec (in-list pending-halted-resumes)])
      (define h-wid (vector-ref hrec 0)) ; governor-param: resume SCV tag slot
      (define h-aid (vector-ref hrec 1)) ; governor-param: SMART ability-id slot
      (define h-bid (vector-ref hrec 2)) ; governor-param: halted building tag slot
      (when (fp2:emitted-cmd-sig-present? emitted-sigs h-wid h-aid)
        (hash-set! (rt-halted-resume-ht rt) h-bid frame)))
    (when (vector? pending-scout-commit)
      (define s-wid (vector-ref pending-scout-commit 0)) ; governor-param: scout worker tag slot
      (define s-ph (vector-ref pending-scout-commit 1)) ; governor-param: scout phase slot
      (define s-idx (vector-ref pending-scout-commit 2)) ; governor-param: scout orbit index slot
      (when (fp2:emitted-cmd-sig-present? emitted-sigs s-wid 16) ; physics: 16 = MOVE
        (define ss (rt-scout-state rt))
        (hash-set! ss 'v2-scout-worker-id s-wid)
        (hash-set! ss 'v2-scout-dispatched? #t)
        (hash-set! ss 'v2-scout-last-cmd-frame frame)
        (hash-set! ss 'v2-scout-last-wp-key (cons s-ph s-idx))))
    (for ([rwid (in-list pending-return-wids)])
      (when (fp2:emitted-cmd-sig-present? emitted-sigs rwid 16) ; physics: 16 = MOVE
        (hash-set! ret-wht rwid frame)))
    (when (and (pair? pending-prepool-kite-tags)
               (ormap (lambda (kwid) (fp2:emitted-cmd-sig-present? emitted-sigs kwid 16)) ; physics: 16 = MOVE
                      pending-prepool-kite-tags))
      (hash-set! (rt-l2-scratch rt) 'v2-prepool-kite-last-frame frame))
    (when (pair? pending-depot-lower-bids)
      (define door-st (rt-door-state rt))
      (define dep-ht (hash-ref door-st 'v2-depot-lower-ht #f))
      (when (hash? dep-ht)
        (for ([bid (in-list pending-depot-lower-bids)])
          (when (fp2:emitted-cmd-sig-present? emitted-sigs bid 556) ; physics: 556 = MORPH_SUPPLYDEPOT_LOWER
            (hash-set! dep-ht bid frame)))))
    (when (and pending-scan-actor
               (fp2:emitted-cmd-sig-present? emitted-sigs pending-scan-actor 399)) ; physics: 399 = SCANNER_SWEEP
      (hash-set! (rt-l2-scratch rt) 'v2-last-proactive-scan-frame frame)
      (when pending-scan-pre-push?
        (hash-set! (rt-l2-scratch rt) 'v2-last-advance-scan-frame frame))
      (when pending-nuke-alert-scan?
        (hash-set! (rt-l2-scratch rt) 'v2-last-nuke-alert-scan-frame frame))
      (when pending-creep-edge-scan?
        (hash-set! (rt-l2-scratch rt) 'v2-last-creep-scan-frame frame)))
    (for ([ebv (in-list pending-zerg-egg-binds)] #:when (vector? ebv))
      (define tcg (vector-ref ebv 0)) ; governor-param: target egg CG slot (1/2/6)
      (define ab-id (vector-ref ebv 1)) ; physics: LARVATRAIN_* ability ID
      (define emitted-eggs
        (filter (lambda (et) (fp2:emitted-cmd-sig-present? emitted-sigs et ab-id))
                (vector-ref ebv 2)))
      (when (pair? emitted-eggs)
        (fp2:attention-controller-bind-control-group! ctrl tcg emitted-eggs #:append? #t)))
    (when (and pending-energy-recharge-actor
               (fp2:emitted-cmd-sig-present? emitted-sigs pending-energy-recharge-actor 4126)) ; physics: 4126 = NEXUS_ENERGY_RECHARGE
      (hash-set! (rt-l2-scratch rt) 'v2-last-energy-recharge-frame frame))
    (when (and pending-recall-decision
               (fp2:emitted-cmd-sig-present? emitted-sigs (nexus-recall-decision-nexus-tag pending-recall-decision) 3757)) ; sc2-constant: 3757 EFFECT_MASSRECALL_NEXUS
      (hash-set! (rt-l2-scratch rt) 'v2-last-nexus-recall-loop frame)
      (for ([ctag (in-list (nexus-recall-decision-captured-tags pending-recall-decision))])
        (hash-set! recall-stun-ht ctag (+ frame 108)))) ; sc2-constant: 108f shimmer + arrival stun guard
    (when (and (vector? pending-crawler-uproot)
               (fp2:emitted-cmd-sig-present? emitted-sigs (vector-ref pending-crawler-uproot 0) (vector-ref pending-crawler-uproot 1)))
      (hash-set! (rt-l2-scratch rt) 'v2-last-crawler-cast-frame frame)
      (define cu-ht (hash-ref! (rt-l2-scratch rt) 'v2-crawler-uproot-ht (lambda () (make-hasheqv))))
      (hash-set! cu-ht (vector-ref pending-crawler-uproot 0)
                 (vector frame -1000 (vector-ref pending-crawler-uproot 2) (vector-ref pending-crawler-uproot 3))))
    (when (and (pair? pending-crawler-root)
               (fp2:emitted-cmd-sig-present? emitted-sigs (car pending-crawler-root) (cdr pending-crawler-root)))
      (hash-set! (rt-l2-scratch rt) 'v2-last-crawler-cast-frame frame))
    (when (and pending-crawler-move
               (fp2:emitted-cmd-sig-present? emitted-sigs pending-crawler-move 16)) ; physics: 16 = MOVE
      (define cu-ht (hash-ref! (rt-l2-scratch rt) 'v2-crawler-uproot-ht (lambda () (make-hasheqv))))
      (define prev-v (hash-ref cu-ht pending-crawler-move #f))
      (if (vector? prev-v)
          (hash-set! cu-ht pending-crawler-move (vector (vector-ref prev-v 0) frame (vector-ref prev-v 2) (vector-ref prev-v 3)))
          (hash-set! cu-ht pending-crawler-move (vector frame frame #f #f))))
    (when (and (pair? pending-watchtower-move)
               (fp2:emitted-cmd-sig-present? emitted-sigs (car pending-watchtower-move) 16)) ; physics: 16 = MOVE
      (define wm-ht (hash-ref! (rt-l2-scratch rt) 'v2-watchtower-move-frame-ht (lambda () (make-hash))))
      (hash-set! wm-ht (cdr pending-watchtower-move) frame))
    (when (and (pair? pending-recon-cast)
               (fp2:emitted-cmd-sig-present? emitted-sigs (car pending-recon-cast) (cdr pending-recon-cast)))
      (hash-set! (rt-l2-scratch rt) 'v2-last-recon-cast-frame frame))
    (when (pair? pending-released-def-wids)
      (define rel-def-ht (hash-ref (rt-l2-scratch rt) 'v2-released-def-gather-ht #f))
      (when (hash? rel-def-ht)
        (for ([rwid (in-list pending-released-def-wids)])
          (when (fp2:emitted-cmd-sig-present? emitted-sigs rwid 3666) ; physics: 3666 = HARVEST_GATHER
            (hash-remove! rel-def-ht rwid)))))
    (for ([p (in-list pending-last-stand-tags)])
      (when (fp2:emitted-cmd-sig-present? emitted-sigs (car p) (cdr p))
        (hash-set! last-stand-rally-ht (car p) frame)))
    (when (and pending-queen-tumor-qtag
               (fp2:emitted-cmd-sig-present? emitted-sigs pending-queen-tumor-qtag 3691)) ; physics: 3691 = BUILD_CREEPTUMOR_QUEEN
      (hash-set! (rt-l2-scratch rt) 'v2-last-tumor-spread-frame frame))
    (when (pair? pending-tumor-spread-tids)
      ;; Never add `tid` to `used-tumors` solely on wire emission (`1733`); record `48f` retry backoff
      ;; with rotated candidate exclusion until active spread order, cooldown, or child tumor confirms!
      (for ([trec (in-list pending-tumor-spread-tids)] #:when (vector? trec))
        (define tid (vector-ref trec 0)) ; governor-param: tumor tag slot
        (when (or (fp2:emitted-cmd-sig-present? emitted-sigs tid 1733) ; physics: 1733 = BUILD_CREEPTUMOR_TUMOR
                  (fp2:emitted-cmd-sig-present? emitted-sigs tid 3692)) ; physics: 3692 = BUILD_CREEPTUMOR_TUMOR alias
          (define tx0 (vector-ref trec 1)) ; governor-param: tumor X slot
          (define ty0 (vector-ref trec 2)) ; governor-param: tumor Y slot
          (define sx (vector-ref trec 3)) ; governor-param: target spread X slot
          (define sy (vector-ref trec 4)) ; governor-param: target spread Y slot
          (define prev (hash-ref tumor-attempt-ht tid #f))
          (define prev-cnt (if (vector? prev) (vector-ref prev 1) 0)) ; physics: 0 prior attempts
          (define prev-excl (if (vector? prev) (vector-ref prev 2) '()))
          (define next-excl (let ([pts (cons (cons sx sy) prev-excl)]) (if (> (length pts) 4) (list (cons sx sy)) pts))) ; governor-param: rotate <=4 failed angles
          (define known-near-ids
            (for/seteqv ([r (in-list all-ally-tumor-recs)]
                         #:when (and (not (= (hash-ref r 'id 0) tid))
                                     (<= (fast-dist2d tx0 ty0
                                                      (exact->inexact (hash-ref r 'x -9999.0))
                                                      (exact->inexact (hash-ref r 'y -9999.0)))
                                         10.5))) ; physics: <=10.5t child tumor spawn radius
              (hash-ref r 'id 0))) ; physics: 0 null tag
          (hash-set! tumor-attempt-ht tid (vector frame (add1 prev-cnt) next-excl known-near-ids)))))
    (when (vector? pending-prod-rally)
      (define pr-bids (vector-ref pending-prod-rally 0)) ; governor-param: producer tag list slot
      (define pr-x (vector-ref pending-prod-rally 1)) ; governor-param: staging rally X slot
      (define pr-y (vector-ref pending-prod-rally 2)) ; governor-param: staging rally Y slot
      (define pr-ht (hash-ref (rt-l2-scratch rt) 'v2-prod-rally-ht #f))
      (define any-rallied? #f)
      (for ([bid (in-list pr-bids)])
        (when (fp2:emitted-cmd-sig-present? emitted-sigs bid 3673) ; physics: 3673 = RALLY_UNITS
          (set! any-rallied? #t)
          (when (hash? pr-ht)
            (hash-set! pr-ht bid (cons pr-x pr-y)))))
      (when any-rallied?
        (hash-set! (rt-l2-scratch rt) 'v2-last-prod-rally-frame frame)))
    (when (pair? pending-terran-lift-bids)
      (define lht (hash-ref! (rt-l2-scratch rt) 'v2-terran-lift-cd-ht (lambda () (make-hasheqv))))
      (for ([lbid (in-list pending-terran-lift-bids)])
        (when (fp2:emitted-cmd-sig-present? emitted-sigs lbid 3679) ; physics: 3679 = LIFT
          (hash-set! lht lbid (+ frame 1008))))) ; governor-param: >=1008f (45.0s) Terran lift cooldown
    (when (and (pair? pending-supply-drop)
               (fp2:emitted-cmd-sig-present? emitted-sigs (car pending-supply-drop) 255)) ; physics: 255 = CALLDOWN_EXTRASUPPLIES
      (define sd-set (hash-ref! (rt-l2-scratch rt) 'v2-supply-dropped-depot-tags (lambda () (mutable-seteqv))))
      (set-add! sd-set (cdr pending-supply-drop)))
    (when (pair? pending-nuke-mode-exits)
      (for ([mp (in-list pending-nuke-mode-exits)])
        (when (fp2:emitted-cmd-sig-present? emitted-sigs (car mp) (cdr mp))
          (hash-set! nuke-mode-exit-ht (car mp) frame))))
    (when (pair? pending-nuke-evac-commits)
      (for ([nvec (in-list pending-nuke-evac-commits)] #:when (vector? nvec))
        (define nuid (vector-ref nvec 0)) ; governor-param: evacuated unit tag slot
        (when (fp2:emitted-cmd-sig-present? emitted-sigs nuid 16) ; physics: 16 = MOVE
          (hash-set! nuke-evac-cmd-ht nuid
                     (vector frame (vector-ref nvec 1) (vector-ref nvec 2)))))))
  (when (vector? pending-detector-bind)
    (define fb-post-det (fp2:fairplay-step-result-feedback fp-res))
    (define dt-tag (vector-ref pending-detector-bind 0)) ; governor-param: detector tag slot
    (define dt-x (vector-ref pending-detector-bind 1)) ; governor-param: detector X slot
    (define dt-y (vector-ref pending-detector-bind 2)) ; governor-param: detector Y slot
    (when (and fb-post-det
               (or (eq? (fp2:attention-feedback-focused-region-id fb-post-det) 'detector-bind)
                   (fp2:in-fairplay-viewport? (fp2:attention-feedback-cam-x fb-post-det)
                                              (fp2:attention-feedback-cam-y fb-post-det)
                                              dt-x dt-y)))
      (define det-last-ht-post
        (hash-ref! (rt-l2-scratch rt) 'v2-det-bind-last-frame-ht (lambda () (make-hasheqv))))
      (hash-set! det-last-ht-post dt-tag frame)))

  ;; Persist or clear pre-wire off-screen `'base-expand` escrow (`<= 96f` TTL) across 0-cmd fixation steps
  (when (vector? pending-offscreen-expand-hold)
    (define p-tx (vector-ref pending-offscreen-expand-hold 2)) ; governor-param: pad X slot
    (define p-ty (vector-ref pending-offscreen-expand-hold 3)) ; governor-param: pad Y slot
    (define ctable-now?
      (for/or ([(_ck crec) (in-hash ctable)] #:when (vector? crec))
        (and (memq (vector-ref crec 0) '(walking-to-reveal issued-build halted under-construction))
             (<= (fast-dist2d p-tx p-ty (vector-ref crec 5) (vector-ref crec 6)) 5.0)))) ; physics: <=5.0t pad match
    (cond
      [ctable-now?
       (hash-remove! (rt-l2-scratch rt) 'v2-pending-expand-escrow)]
      [else
       (define prev-pe (hash-ref (rt-l2-scratch rt) 'v2-pending-expand-escrow #f))
       (define keep-start
         (if (and (vector? prev-pe)
                  (<= (fast-dist2d p-tx p-ty (vector-ref prev-pe 2) (vector-ref prev-pe 3)) 5.0)) ; physics: <=5.0t same pad
             (vector-ref prev-pe 6) ; governor-param: preserve original started frame
             (vector-ref pending-offscreen-expand-hold 6)))
       (hash-set! (rt-l2-scratch rt) 'v2-pending-expand-escrow
                  (vector (vector-ref pending-offscreen-expand-hold 0)
                          (vector-ref pending-offscreen-expand-hold 1)
                          p-tx p-ty
                          (vector-ref pending-offscreen-expand-hold 4)
                          (vector-ref pending-offscreen-expand-hold 5)
                          keep-start))]))
  ;; Persist or clear pre-wire off-screen `'build` escrow (`<= 64f` TTL) across 0-cmd fixation steps
  (when (vector? pending-offscreen-build-hold)
    (define p-sym (vector-ref pending-offscreen-build-hold 0)) ; governor-param: build structure symbol slot
    (define p-tx (vector-ref pending-offscreen-build-hold 2)) ; governor-param: site X slot
    (define p-ty (vector-ref pending-offscreen-build-hold 3)) ; governor-param: site Y slot
    (define ctable-b-now?
      (for/or ([(_ck crec) (in-hash ctable)] #:when (vector? crec))
        (and (memq (vector-ref crec 0) '(walking-to-reveal issued-build halted under-construction))
             (eq? (vector-ref crec 1) p-sym)
             (<= (fast-dist2d p-tx p-ty (vector-ref crec 5) (vector-ref crec 6)) 5.0)))) ; physics: <=5.0t site match
    (cond
      [ctable-b-now?
       (hash-remove! (rt-l2-scratch rt) 'v2-pending-build-escrow)]
      [else
       (define prev-pb (hash-ref (rt-l2-scratch rt) 'v2-pending-build-escrow #f))
       (define keep-b-start
         (if (and (vector? prev-pb)
                  (eq? (vector-ref prev-pb 0) p-sym)
                  (<= (fast-dist2d p-tx p-ty (vector-ref prev-pb 2) (vector-ref prev-pb 3)) 5.0)) ; physics: <=5.0t same site
             (vector-ref prev-pb 6) ; governor-param: preserve original started frame
             (vector-ref pending-offscreen-build-hold 6)))
       (hash-set! (rt-l2-scratch rt) 'v2-pending-build-escrow
                  (vector p-sym
                          (vector-ref pending-offscreen-build-hold 1)
                          p-tx p-ty
                          (vector-ref pending-offscreen-build-hold 4)
                          (vector-ref pending-offscreen-build-hold 5)
                          keep-b-start
                          (and (> (vector-length pending-offscreen-build-hold) 7)
                               (eq? (vector-ref pending-offscreen-build-hold 7) #t))))]))

  ;; Sync runtime posture & legacy cortex snapshot fields for downstream telemetry consumers
  (when (not (eq? t-posture (live-bot-runtime-posture rt)))
    (define prev-phist (live-bot-runtime-posture-history rt))
    (set-live-bot-runtime-posture-history!
     rt
     (cons t-posture (take prev-phist (min 31 (length prev-phist)))))) ; governor-param: 32-entry posture history cap
  (set-live-bot-runtime-posture! rt t-posture)
  (define fp-res-out
    (if (pair? pending-zerg-egg-binds)
        (struct-copy fp2:fairplay-step-result fp-res [feedback (fp2:attention-controller-feedback ctrl frame)])
        fp-res))
  (define fb-post (fp2:fairplay-step-result-feedback fp-res-out))
  (define fp-tel (fp2:fairplay-step-result-telemetry fp-res-out))
  (define cortex (live-bot-runtime-cortex rt))
  (when (and (vector? cortex) (= (vector-length cortex) 4))
    (vector-set! cortex 1 (fp2:attention-feedback-cam-x fb-post))
    (vector-set! cortex 2 (fp2:attention-feedback-cam-y fb-post)))

  (define sexp-acts
    (if skip-sexp?
        '()
        (let* ([prev-cg-ht
                (let ([existing (hash-ref (rt-l2-scratch rt) 'v2-prev-emitted-cg-ht #f)])
                  (if (hash? existing)
                      existing
                      (let ([ht (make-hasheqv)])
                        (hash-set! (rt-l2-scratch rt) 'v2-prev-emitted-cg-ht ht)
                        ht)))]
               [post-cg-ht (fp2:attention-feedback-bound-control-group-tags fb-post)]
               [cg-sync-acts
                (for/fold ([acc '()]) ([cg-idx (in-range 10)]) ; physics: SC2 10 control groups 0..9
                  (define cur-tags (hash-ref post-cg-ht cg-idx '()))
                  (define prev-tags (hash-ref prev-cg-ht cg-idx '()))
                  (cond
                    [(equal? cur-tags prev-tags) acc]
                    [(null? cur-tags)
                     (hash-remove! prev-cg-ht cg-idx)
                     acc]
                    [(and (pair? prev-tags)
                          (for/and ([pt (in-list prev-tags)]) (memv pt cur-tags)))
                     (define added (filter (lambda (t) (not (memv t prev-tags))) cur-tags))
                     (define op (if (memv cg-idx '(0 1 2 3)) 'control-group-append-steal 'control-group-append)) ; governor-param: exclusive combat CGs 0..3 steal on wire
                     (hash-set! prev-cg-ht cg-idx cur-tags)
                     (cons (list op cg-idx added) acc)]
                    [else
                     (define op (if (memv cg-idx '(0 1 2 3)) 'control-group-steal 'control-group-set)) ; governor-param: exclusive combat CGs 0..3 steal on wire
                     (hash-set! prev-cg-ht cg-idx cur-tags)
                     (cons (list op cg-idx cur-tags) acc)]))])
          (append (reverse cg-sync-acts) (fairplay-step-result->bot-sexps fp-res)))))
  (define svs (t2:tactics-step-result-squad-views t-out))
  (define vanguard-cnt
    (for/sum ([sv (in-list svs)] #:when (memq (t2:squad-view-id sv) '(main-army harass-prong-a harass-prong-b)))
      (length (t2:squad-view-unit-tags sv))))
  (define reserve-cnt
    (for/sum ([sv (in-list svs)] #:when (memq (t2:squad-view-id sv) '(home-defense reinforce-staging)))
      (length (t2:squad-view-unit-tags sv))))
  (define main-sv
    (findf (lambda (sv) (eq? (t2:squad-view-id sv) 'main-army)) svs))
  (define hd-sv
    (findf (lambda (sv) (eq? (t2:squad-view-id sv) 'home-defense)) svs))
  (define main-nonempty? (and main-sv (pair? (t2:squad-view-unit-tags main-sv))))
  (define hd-nonempty? (and hd-sv (pair? (t2:squad-view-unit-tags hd-sv))))
  (define defensive-posture-clamp?
    (and (not skip-bo?)
         (not zero-econ-last-stand?)
         (or (memq raw-posture '(defend-worker-rush defend-rush))
             (eq? t-posture 'defend-rush)
             goal-net-defensive-hold?)))
  (define v2-fap-posture
    (cond
      [defensive-posture-clamp?
       (if (or (and hd-nonempty? (eq? (t2:squad-view-state hd-sv) 'commit))
               (and main-nonempty? (eq? (t2:squad-view-state main-sv) 'commit))
               (fp-enemy-near-th-38? step-fp))
           'defend
           'hold)]
      [(and main-nonempty? (eq? (t2:squad-view-state main-sv) 'commit))
       'attack]
      [(and hd-nonempty? (eq? (t2:squad-view-state hd-sv) 'commit))
       'defend]
      [(and main-nonempty?
            (eq? (t2:squad-view-state main-sv) 'retreat)
            (not (and hd-nonempty? (eq? (t2:squad-view-state hd-sv) 'commit))))
       'retreat]
      [else 'hold]))
  (hash-set! (rt-l2-scratch rt) 'v2-last-tac-pos (if zero-econ-last-stand? 'attack v2-fap-posture))

  (define v2-bo-active-goal
    (let* ([bf (and m-out (m2:macro-step-output-bo-front m-out))]
           [fsteps (and (bo-schema:bo-front-result? bf) (bo-schema:bo-front-result-frontier-steps bf))])
      (and (pair? fsteps)
           (let* ([bs0 (car fsteps)]
                  [tr (bo-schema:bo-step-trigger bs0)]
                  [ps (bo-schema:bo-step-prereqs bs0)])
             (pro-bo-goal (bo-schema:bo-step-kind bs0)
                          (bo-schema:bo-step-target-sym bs0)
                          (max 1 (bo-schema:bo-step-target-count bs0))
                          (if (and (bo-schema:bo-trigger? tr) (eq? (bo-schema:bo-trigger-kind tr) 'supply))
                              (max 0 (inexact->exact (floor (bo-schema:bo-trigger-threshold tr))))
                              0)
                          (and (pair? ps) (car ps))
                          (if (and (bo-schema:bo-trigger? tr) (eq? (bo-schema:bo-trigger-kind tr) 'time-at-least))
                              (exact->inexact (bo-schema:bo-trigger-threshold tr))
                              0.0))))))
  (define v2-resvs (if m-out (m2:macro-step-output-reservations m-out) '()))
  (define v2-saving-for
    (if (and (pair? v2-resvs) (m2:ledger-reservation? (car v2-resvs)))
        (m2:ledger-request-id (m2:ledger-reservation-req (car v2-resvs)))
        'none))
  (define v2-flow-rep (and m-out (m2:macro-step-output-flow-report m-out)))
  (define v2-prio-summary
    (hasheq 'saving-for v2-saving-for
            'reserved-min-floor (if (m2:flow-stoichiometry-report? v2-flow-rep)
                                    (m2:flow-stoichiometry-report-reserved-min-total v2-flow-rep)
                                    0)
            'reserved-gas-floor (if (m2:flow-stoichiometry-report? v2-flow-rep)
                                    (m2:flow-stoichiometry-report-reserved-gas-total v2-flow-rep)
                                    0)
            'scheduled-ids (if m-out (map m2:macro-order-sym (m2:macro-step-output-orders m-out)) '())
            'decisions '()))
  (define v2-rem-enemy-threat-sup (max 0 (inexact->exact (round bel-e-sup-step))))
  (define v2-tel
    (hasheq 'engine-mode 'v2
            'active-bases (max 1 (count-canonical-townhalls obs non-tumor-ally-bldgs))
            'fap-posture (if zero-econ-last-stand? 'attack v2-fap-posture)
            'zero-econ-last-stand? zero-econ-last-stand?
            'bo-active-goal v2-bo-active-goal
            'saving-for v2-saving-for
            'priority-summary v2-prio-summary
            'remembered-enemy-threat-supply v2-rem-enemy-threat-sup
            'remembered-enemy-threat-frame (if (> v2-rem-enemy-threat-sup 0) frame -9999)
            'enemy-capital-air-count clean-enemy-capital-air-count
            'enemy-capital-air-value clean-enemy-capital-air-value
            'enemy-upgrades clean-enemy-upgrades
            'enemy-upgrade-count (length clean-enemy-upgrades)
            'priority-log-line (if m-out (m2:macro-step-output-telemetry-line m-out) "")
            'target-workers (if m-out (m2:macro-step-output-worker-target m-out) 0)
            'reinforce-staging-tags reinforce-tags
            'leased-def-worker-tags leased-def-worker-tags
            'epm (inexact->exact (round (fp2:attention-feedback-epm-rolling-60s fb-post)))
            'apm (inexact->exact (round (fp2:attention-feedback-apm-rolling-60s fb-post)))
            'spm (fp2:attention-feedback-spm-rolling-60s fb-post)
            'cam-x (fp2:attention-feedback-cam-x fb-post)
            'cam-y (fp2:attention-feedback-cam-y fb-post)
            'fixation (if (fp2:attention-feedback-fixation-ready? fb-post) 4 0) ; physics: 4-loop visual fixation gate
            'fairplay-telemetry fp-tel))

  (values '()
          sexp-acts
          vanguard-cnt
          reserve-cnt
          sexp-acts
          (fp2:fairplay-telemetry-budget-deferred-count fp-tel)
          0
          '()
          fp-res-out
          v2-tel))

(define (step-live-bot-runtime! rt [obs-or-sexp (hash)] #:skip-sexp-roundtrip? [skip-sexp? #f])
  (define t0-step-ms (current-inexact-monotonic-milliseconds))
  (define raw-obs
    (cond
      [(hash? obs-or-sexp) obs-or-sexp]
      [(pair? obs-or-sexp) (parse-frame-state-sexp obs-or-sexp)]
      [(string? obs-or-sexp)
       (with-handlers ([exn:fail? (lambda (_e) (hash))])
         (parse-frame-state-sexp (read (open-input-string obs-or-sexp))))]
      [else (hash)]))
  (define obs (sanitize-obs-hash raw-obs))

  ;; Loop 83: Inter-scenario batch reset strictly gated on `(rt-skip-build-order? rt)`.
  ;; Triggers on (a) frame rewind, (b) pause gap > 24 game loops, or (c) 0 combat-tag overlap
  ;; (or 0 worker-tag overlap on back-to-back worker-only econ drills).
  (define arena-reset-triggered?
    (if (rt-skip-build-order? rt)
        (let*-values ([(tr) (rt-arena-batch-tracker rt)]
                      [(prev-f) (vector-ref tr 0)]
                      [(prev-ctags) (vector-ref tr 1)]
                      [(prev-wtags) (vector-ref tr 2)]
                      [(curr-f) (safe-nonneg-int (hash-ref obs 'frame 0) 0)]
                      [(curr-ctags curr-wtags) (extract-alive-ally-unit-tag-sets obs)])
          (define frame-rewind? (and (>= prev-f 0) (< curr-f prev-f)))
          (define batch-pause? (and (>= prev-f 0) (> (- curr-f prev-f) 24)))
          (define zero-combat-overlap?
            (and (not (set-empty? prev-ctags))
                 (not (set-empty? curr-ctags))
                 (not (for/or ([t (in-set curr-ctags)])
                        (set-member? prev-ctags t)))))
          (define zero-worker-only-overlap?
            (and (set-empty? prev-ctags)
                 (set-empty? curr-ctags)
                 (not (set-empty? prev-wtags))
                 (not (set-empty? curr-wtags))
                 (not (for/or ([t (in-set curr-wtags)])
                        (set-member? prev-wtags t)))))
          (define do-reset?
            (or frame-rewind? batch-pause? zero-combat-overlap? zero-worker-only-overlap?))
          (when do-reset?
            (reset-tactics-arena-runtime-state! rt))
          (vector-set! tr 0 curr-f)
          ;; Preserve prior tags across empty inter-scenario clearing frames so tag-replacement
          ;; still detects Scenario k -> Scenario k+1 cleanly on spawn.
          (when (or do-reset? (not (set-empty? curr-ctags)))
            (vector-set! tr 1 curr-ctags))
          (when (or do-reset? (not (set-empty? curr-wtags)))
            (vector-set! tr 2 curr-wtags))
          do-reset?)
        #f))

  (set-live-bot-runtime-step-count! rt (add1 (live-bot-runtime-step-count rt)))
  (set-box! (rt-wall-aabbs-box rt) '())
  (vector-set! (rt-valid-tags-cache rt) 0 #f) ; physics: 0 cache slot cleared

  ;; Layer 1 (bypass disconnected legacy perception-grid, Layer 1b Mastermind & Layer 1c Mirror-Mind on v2)
  (define use-v2? (mothman-engine-v2-mode? raw-obs))
  (step-layer1-perception! rt obs #:sanitized? #t #:skip-legacy-grid? use-v2?)
  (define step-fp (rt-build-frame-perception! rt obs))
  ;; Sync cheese mode state after L1 perception/OWM so bilateral attrition is same-frame fresh
  (cheese-sync-state! rt obs)
  (define-values (posture-acts fap-score)
    (if use-v2?
        (values '()
                (let ([explicit-fap (hash-ref obs 'fap-score RUNTIME-MISSING)])
                  (if (eq? explicit-fap RUNTIME-MISSING)
                      (fl- (fp-ally-army-val step-fp) (fp-enemy-visible-army-val step-fp))
                      (safe-finite-real explicit-fap 0.0)))) ; physics: 0.0 neutral FAP score default
        (step-layer1b-mastermind! rt obs #:sanitized? #t)))
  (define door-st-cache (rt-door-state rt))
  (define mirror-acts
    (if use-v2?
        (let ([mm-v2 (live-bot-runtime-mirror-mind rt)])
          (when mm-v2
            (define eus-v2 (hash-ref obs 'enemy-units '()))
            (define ebs-v2 (hash-ref obs 'enemy-buildings '()))
            (define req-det?
              (or (for/or ([eu (in-list eus-v2)]
                           #:when (and (hash? eu)
                                       (not (memq (unit-type-sym eu)
                                                  '(creep-tumor creep-tumor-burrowed creep-tumor-queen)))))
                    (or (memv (hash-ref eu 'cloak 0) '(1 2)) ; physics: 1/2 SC2 CloakState
                        (eq? (hash-ref eu 'is-cloaked #f) #t)
                        (eq? (hash-ref eu 'burrowed #f) #t)
                        (eq? (hash-ref eu 'is-burrowed #f) #t)
                        (memq (unit-type-sym eu)
                              '(dark-templar banshee lurker lurker-mp lurker-burrowed lurker-mp-burrowed
                                widow-mine widow-mine-burrowed ghost mothership observer roach-burrowed))))
                  (for/or ([eb (in-list ebs-v2)] #:when (hash? eb))
                    (memq (fast-canonical-structure-sym (unit-type-sym eb))
                          '(dark-shrine ghost-academy lurker-den)))))
            (define req-aa?
              (or (for/or ([eu (in-list eus-v2)] #:when (hash? eu))
                    (define es (fast-canonical-unit-sym (unit-type-sym eu)))
                    (or (memq es '(tempest oracle void-ray carrier phoenix mothership
                                   mutalisk corruptor brood-lord viper
                                   banshee battlecruiser liberator liberator-ag viking-fighter raven))
                        (and (or (eq? (hash-ref eu 'flying? #f) #t) (eq? (hash-ref eu 'is-flying #f) #t))
                             (combat-unit-record? eu #t))))
                  (for/or ([eb (in-list ebs-v2)] #:when (hash? eb))
                    (memq (fast-canonical-structure-sym (unit-type-sym eb))
                          '(stargate fleet-beacon spire greater-spire starport fusion-core)))))
            (set-mirror-mind-state-last-tech-observation!
             mm-v2
             (enemy-tech-observation (hash-ref obs 'enemy-upgrades '())
                                     '() '() 0 0 0 0 req-det? req-aa? 0 0 '() '())))
          '())
        (let* ([step-frame-early (safe-nonneg-int (hash-ref obs 'frame 0) 0)]
               [mirror-cache (hash-ref door-st-cache 'mirror-cache #f)]
               [mirror-sig (list (length (hash-ref obs 'enemy-units '()))
                                 (length (hash-ref obs 'enemy-buildings '()))
                                 (length (hash-ref obs 'ally-buildings '()))
                                 (not (not (hash-ref obs 'under-attack #f))))]
               [has-mh? (not (eq? (hash-ref raw-obs 'mineral-harvesters RUNTIME-MISSING) RUNTIME-MISSING))]
               [run-mirror-now?
                (or (not has-mh?)
                    (not (vector? mirror-cache))
                    (<= step-frame-early 16) ; governor-param: 16f bootstrap window
                    (< step-frame-early (vector-ref mirror-cache 0))
                    (and (>= (- step-frame-early (vector-ref mirror-cache 0)) 16) ; governor-param: 16f cache TTL
                         (= (modulo step-frame-early 16) 8)) ; governor-param: phase offset 8
                    (not (equal? mirror-sig (vector-ref mirror-cache 1))))])
          (if run-mirror-now?
              (let ([ma (step-layer1c-mirror-mind! rt obs)])
                (hash-set! door-st-cache 'mirror-cache (vector step-frame-early mirror-sig ma))
                ma)
              '()))))
  (define obs-with-mirror
    (if use-v2?
        obs
        (let* ([mmstate-now (live-bot-runtime-mirror-mind rt)]
               [mmtech-now (and mmstate-now (mirror-mind-state-last-tech-observation mmstate-now))])
          (if mmstate-now
              (hash-set* obs
                         'frame-perception step-fp
                         'mirror-strategy (mirror-mind-state-strategic-hypothesis mmstate-now)
                         'mirror-tactical-target (mirror-mind-state-tactical-target mmstate-now)
                         'mirror-preemptive-unit (mirror-mind-state-preemptive-counter-unit mmstate-now)
                         'mirror-predicted-enemy-unit (mirror-mind-state-predicted-enemy-unit mmstate-now)
                         'mirror-recommended-min-bases (mirror-mind-state-recommended-min-bases mmstate-now)
                         'mirror-macro-verdict (mirror-mind-state-mirror-macro-verdict mmstate-now)
                         'mirror-trust-mode (mirror-mind-state-trust-mode mmstate-now)
                         'mirror-requires-detection? (and mmtech-now (enemy-tech-observation-requires-detection? mmtech-now))
                         'mirror-requires-anti-air? (and mmtech-now (enemy-tech-observation-requires-anti-air? mmtech-now))
                         'mirror-enemy-upgrade-advantage (if mmtech-now (enemy-tech-observation-enemy-upgrade-advantage mmtech-now) 0))
              (hash-set obs 'frame-perception step-fp)))))
  (void posture-acts obs-with-mirror)
  (define-values (econ-acts tactic-acts vanguard-cnt reserve-cnt accepted dropped spell-throttled pro-apm-acts step-fp-res v2-tel-overrides)
    (step-v2-macro-tactics-fairplay! rt obs raw-obs step-fp arena-reset-triggered? skip-sexp?))

  (define cortex (live-bot-runtime-cortex rt))
  (define mstate (live-bot-runtime-mastermind rt))
  (define mmstate (live-bot-runtime-mirror-mind rt))
  (define tbrain (live-bot-runtime-tactical-brain rt))
  (define oledger (live-bot-runtime-order-ledger rt))
  (define mmledger (mirror-mind-state-last-shadow-ledger mmstate))
  (define mmalloc (mirror-mind-state-toolbox-allocation mmstate))
  (define mmtech (mirror-mind-state-last-tech-observation mmstate))
  (define mmzs (mirror-mind-state-last-zero-sum-reading mmstate))
  (define scouted-sec-cnt
    (max 1 (length (hash-ref obs 'visible-sectors '(0 1 2 3)))))
  (define hist (live-bot-runtime-posture-history rt))
  (define recent-switches
    (max 1 (min 7 (sub1 (max 1 (length hist))))))
  (define emitted-cmd-cnt
    (if (and skip-sexp? step-fp-res)
        (length (fp2:fairplay-step-result-wire-unit-commands step-fp-res))
        (length accepted)))
  (define pda
    (make-pda-trace #:scouted-sectors scouted-sec-cnt
                    #:posture-switches recent-switches
                    #:actions-emitted (+ emitted-cmd-cnt dropped spell-throttled)
                    #:actions-dropped (+ dropped spell-throttled)))
  (define rplan
    (evaluate-random-stealth-harass-plan
     (live-bot-runtime-configured-race rt)
     (live-bot-runtime-actual-race rt)
     (hash-ref obs 'frame 0)))

  (define last-tel-ht
    (let ([t (live-bot-runtime-last-telemetry rt)])
      (if (hash? t) t (hash))))
  (define step-wall-aabbs (unbox (rt-wall-aabbs-box rt)))
  (define b-obs-frame (safe-nonneg-int (hash-ref obs 'frame 0) 0))
  (define b-enemy-race (hash-ref last-tel-ht 'effective-enemy-race (hash-ref obs 'enemy-race 'Unknown)))
  (define b-base-x (hash-ref obs 'base-x SC2-DEFAULT-HOME-BASE-X))
  (define b-base-y (hash-ref obs 'base-y SC2-DEFAULT-HOME-BASE-Y))
  (define b-nat-x (hash-ref obs 'natural-x (hash-ref obs 'expand-x (+ b-base-x 16.0))))
  (define b-nat-y (hash-ref obs 'natural-y (hash-ref obs 'expand-y (+ b-base-y 16.0))))
  (define b-enemy-x (hash-ref obs 'enemy-x SC2-DEFAULT-ENEMY-BASE-X))
  (define b-enemy-y (hash-ref obs 'enemy-y SC2-DEFAULT-ENEMY-BASE-Y))
  (define b-enemy-nat-x (hash-ref obs 'enemy-natural-x (hash-ref obs 'enemy-expand-x SC2-DEFAULT-ENEMY-EXPAND-X)))
  (define b-enemy-nat-y (hash-ref obs 'enemy-natural-y (hash-ref obs 'enemy-expand-y SC2-DEFAULT-ENEMY-EXPAND-Y)))
  (define b-base-fx (if (flonum? b-base-x) b-base-x (exact->inexact b-base-x)))
  (define b-base-fy (if (flonum? b-base-y) b-base-y (exact->inexact b-base-y)))
  (define b-nat-fx (if (flonum? b-nat-x) b-nat-x (exact->inexact b-nat-x)))
  (define b-nat-fy (if (flonum? b-nat-y) b-nat-y (exact->inexact b-nat-y)))
  (define b-enemy-fx (if (flonum? b-enemy-x) b-enemy-x (exact->inexact b-enemy-x)))
  (define b-enemy-fy (if (flonum? b-enemy-y) b-enemy-y (exact->inexact b-enemy-y)))
  (define b-enemy-nat-fx (if (flonum? b-enemy-nat-x) b-enemy-nat-x (exact->inexact b-enemy-nat-x)))
  (define b-enemy-nat-fy (if (flonum? b-enemy-nat-y) b-enemy-nat-y (exact->inexact b-enemy-nat-y)))
  (define b-wall-cnt 0)
  (define b-lowered-cnt 0)
  (define b-static-def-cnt 0)
  (define b-home-prod-cnt 0)
  (define b-gas-cnt 0)
  (define b-nat-taken? #f)
  (define b-proxy? #f)
  (define b-non-natblock-proxy-cnt 0)
  (define b-natblock-pylon-cnt 0)
  (for ([eb (in-list (hash-ref obs 'enemy-buildings '()))]
        #:when (hash? eb))
    (define bt (unit-type-sym eb))
    (define bf (fast-bayes-eb-flags bt))
    (unless (zero? bf)
      (when (not (zero? (bitwise-and bf 15)))
        (define need-wall? (bitwise-bit-set? bf 0))
        (define need-prod? (bitwise-bit-set? bf 1))
        (define need-th? (and (not b-nat-taken?) (bitwise-bit-set? bf 2)))
        (define need-proxy? (and (> b-obs-frame 0) (bitwise-bit-set? bf 3)))
        (when (or need-wall? need-prod? need-th? need-proxy?)
          (define ex-raw (hash-ref eb 'x b-enemy-fx))
          (define ey-raw (hash-ref eb 'y b-enemy-fy))
          (define ex (if (flonum? ex-raw) ex-raw (exact->inexact ex-raw)))
          (define ey (if (flonum? ey-raw) ey-raw (exact->inexact ey-raw)))
          (when need-wall?
            (define dx (fl- ex b-enemy-nat-fx))
            (define dy (fl- ey b-enemy-nat-fy))
            (when (fl<= (fl+ (fl* dx dx) (fl* dy dy)) 256.0)
              (set! b-wall-cnt (add1 b-wall-cnt))))
          (when need-prod?
            ;; Loop 85C (`#2716`): Match OWM 44t main radius OR 16t enemy-natural radius so
            ;; natural-choke wall Gateways are NEVER miscounted as missing main production!
            (define dx (fl- ex b-enemy-fx))
            (define dy (fl- ey b-enemy-fy))
            (define ndx (fl- ex b-enemy-nat-fx))
            (define ndy (fl- ey b-enemy-nat-fy))
            (when (or (fl<= (fl+ (fl* dx dx) (fl* dy dy)) 1936.0)
                      (fl<= (fl+ (fl* ndx ndx) (fl* ndy ndy)) 256.0))
              (set! b-home-prod-cnt (add1 b-home-prod-cnt))))
          (when need-th?
            (define dx (fl- ex b-enemy-nat-fx))
            (define dy (fl- ey b-enemy-nat-fy))
            (when (fl<= (fl+ (fl* dx dx) (fl* dy dy)) 100.0)
              (set! b-nat-taken? #t)))
          (when need-proxy?
            (define dx (fl- ex b-base-fx))
            (define dy (fl- ey b-base-fy))
            (define d2-main (fl+ (fl* dx dx) (fl* dy dy)))
            (when (fl<= d2-main 2025.0)
              (define ndx (fl- ex b-nat-fx))
              (define ndy (fl- ey b-nat-fy))
              (define d2-nat (fl+ (fl* ndx ndx) (fl* ndy ndy)))
              ;; Loop 85B (nat-pad expansion block): A lone enemy Pylon/EBay sitting
              ;; directly on our natural pad (`dNat <= 7.5`, `dMain > 16.0`) is an expansion
              ;; block, not a proxy rush - escalate immediately if a 2nd Pylon or any other
              ;; proxy building appears within 45t of our main!
              (if (and (memq bt '(pylon engineering-bay))
                       (fl> d2-main 256.0)
                       (fl<= d2-nat 56.25))
                  (set! b-natblock-pylon-cnt (add1 b-natblock-pylon-cnt))
                  (set! b-non-natblock-proxy-cnt (add1 b-non-natblock-proxy-cnt)))))))
      (when (bitwise-bit-set? bf 4)
        (set! b-lowered-cnt (add1 b-lowered-cnt)))
      (when (bitwise-bit-set? bf 5)
        (set! b-static-def-cnt (add1 b-static-def-cnt)))
      (when (bitwise-bit-set? bf 6)
        (set! b-gas-cnt (add1 b-gas-cnt)))))
  (set! b-proxy?
        (or (> b-non-natblock-proxy-cnt 0)
            (>= b-natblock-pylon-cnt 2)))
  (define b-combat-cnt 0)
  (define b-air-harass? #f)
  (define b-near-home-cnt 0)
  (define b-min-home-d2 998001.0)
  (for ([eu (in-list (hash-ref obs 'enemy-units '()))]
        #:when (hash? eu))
    (define ut (unit-type-sym eu))
    (define ef (hash-ref BAYES-EU-FLAGS-HT ut 0))
    (when (and (not b-air-harass?) (bitwise-bit-set? ef 0))
      (set! b-air-harass? #t))
    (when (zero? (bitwise-and ef 2))
      (define ex-raw (hash-ref eu 'x b-enemy-fx))
      (define ey-raw (hash-ref eu 'y b-enemy-fy))
      (define ex (if (flonum? ex-raw) ex-raw (exact->inexact ex-raw)))
      (define ey (if (flonum? ey-raw) ey-raw (exact->inexact ey-raw)))
      (define dx (fl- ex b-base-fx))
      (define dy (fl- ey b-base-fy))
      (define d2 (fl+ (fl* dx dx) (fl* dy dy)))
      (set! b-combat-cnt (add1 b-combat-cnt))
      (when (fl<= d2 576.0)
        (set! b-near-home-cnt (add1 b-near-home-cnt)))
      (when (fl< d2 b-min-home-d2)
        (set! b-min-home-d2 d2))))
  (define b-min-home-dist (flsqrt b-min-home-d2))
  (define bc (rt-bayes-cache rt))
  (define u-scouted?
    (and (or (> b-wall-cnt 0)
             (> (hash-ref last-tel-ht 'last-seen-natural-frame 0) 0))
         #t))
  (define u-frame-ge? (>= b-obs-frame 1568))
  (define b-unwalled-post
    (if (and (vector-ref bc 6)
             (= (vector-ref bc 0) b-wall-cnt)
             (= (vector-ref bc 1) b-lowered-cnt)
             (eq? (vector-ref bc 2) u-scouted?)
             (eq? (vector-ref bc 3) b-enemy-race)
             (eq? (vector-ref bc 4) u-frame-ge?)
             (= (vector-ref bc 5) b-static-def-cnt))
        (vector-ref bc 6)
        (let ([res (compute-bayesian-unwalled-opponent-posterior
                    #:prior 0.35
                    #:wall-structure-count b-wall-cnt
                    #:lowered-depot-count b-lowered-cnt
                    #:door-gap-units (if (= b-wall-cnt 0) 2.5 0.0)
                    #:scouted-choke? u-scouted?
                    #:enemy-race b-enemy-race
                    #:frame (if u-frame-ge? 1568 0)
                    #:static-defense-count b-static-def-cnt)])
          (vector-set! bc 0 b-wall-cnt)
          (vector-set! bc 1 b-lowered-cnt)
          (vector-set! bc 2 u-scouted?)
          (vector-set! bc 3 b-enemy-race)
          (vector-set! bc 4 u-frame-ge?)
          (vector-set! bc 5 b-static-def-cnt)
          (vector-set! bc 6 res)
          res)))
  ;; Loop 85 (Gap B): Feed remembered OWM enemy main production/tech/gas/early-pool counts
  ;; into `compute-bayesian-proxy-all-in-posterior` so fog never resets proxy inference!
  (define b-owm (and rt (rt-opponent-world-model rt)))
  (define b-owm-sum (and b-owm (opponent-world-model-last-summary b-owm)))
  (define b-eff-home-prod
    (max b-home-prod-cnt (if b-owm (owm-home-prod-count b-owm) 0)))
  (define b-eff-home-tech
    (if b-owm-sum (owm-home-tech-count b-owm) #f))
  (define b-eff-gas-cnt
    (max b-gas-cnt (if b-owm-sum (opponent-world-summary-confirmed-geysers b-owm-sum) 0)))
  (define p-nat?
    (and (or b-nat-taken?
             (and b-owm-sum (>= (opponent-world-summary-confirmed-bases b-owm-sum) 2)))
         #t))
  (define b-eff-early-pool?
    (and b-owm
         (<= b-obs-frame 5824)
         (not (and (> b-obs-frame 4368) p-nat? (< b-near-home-cnt 4)))
         (owm-early-pool-latched? b-owm)
         #t))
  (define p-exp
    (cond [(eq? b-enemy-race 'Zerg) 0]
          [(< b-obs-frame 1500) 0]
          [(< b-obs-frame 3000) 1]
          [else 2]))
  (define p-main?
    (and (if b-owm-sum
             (owm-scouted-enemy-main? b-owm)
             (or (eq? (hash-ref obs 'scouted-enemy-main? #f) #t)
                 (> (hash-ref last-tel-ht 'last-seen-main-frame 0) 0)))
         #t))
  (define p-fbucket
    (cond [(< b-obs-frame 1904) 0]
          [(< b-obs-frame 2000) 1904]
          [(< b-obs-frame 2240) 2000]
          [(< b-obs-frame 2688) 2240]
          [(< b-obs-frame 3248) 2688]
          [(< b-obs-frame 3584) 3248]
          [(<= b-obs-frame 3600) 3584]
          [(<= b-obs-frame 4500) 3601]
          [(<= b-obs-frame 6384) 4501]
          [else 6385]))
  (define p-proxy? (and b-proxy? #t))
  (define p-early-combat (if (< b-obs-frame 3600) b-combat-cnt 0))
  (define b-proxy-post
    (if (and (vector-ref bc 18)
             (= (vector-ref bc 10) b-eff-home-prod)
             (= (vector-ref bc 11) p-exp)
             (eq? (vector-ref bc 12) p-nat?)
             (eq? (vector-ref bc 13) p-main?)
             (= (vector-ref bc 14) b-eff-gas-cnt)
             (= (vector-ref bc 15) p-fbucket)
             (eq? (vector-ref bc 16) p-proxy?)
             (= (vector-ref bc 17) p-early-combat)
             (equal? (vector-ref bc 19) b-eff-home-tech)
             (eq? (vector-ref bc 30) b-eff-early-pool?)
             (eq? (vector-ref bc 31) b-enemy-race))
        (vector-ref bc 18)
        (let ([res (compute-bayesian-proxy-all-in-posterior
                    #:prior 0.12
                    #:home-production-count b-eff-home-prod
                    #:expected-home-production p-exp
                    #:enemy-natural-taken? p-nat?
                    #:scouted-enemy-main? p-main?
                    #:enemy-gas-count b-eff-gas-cnt
                    #:frame p-fbucket
                    #:proxy-bldg-spotted? p-proxy?
                    #:early-enemy-combat-count p-early-combat
                    #:enemy-worker-deficit? #f
                    #:home-tech-count b-eff-home-tech
                    #:early-pool-spotted? b-eff-early-pool?
                    #:enemy-race b-enemy-race)])
          (vector-set! bc 10 b-eff-home-prod)
          (vector-set! bc 11 p-exp)
          (vector-set! bc 12 p-nat?)
          (vector-set! bc 13 p-main?)
          (vector-set! bc 14 b-eff-gas-cnt)
          (vector-set! bc 15 p-fbucket)
          (vector-set! bc 16 p-proxy?)
          (vector-set! bc 17 p-early-combat)
          (vector-set! bc 19 b-eff-home-tech)
          (vector-set! bc 30 b-eff-early-pool?)
          (vector-set! bc 31 b-enemy-race)
          (vector-set! bc 18 res)
          res)))
  (define m-dist-bucket (cond [(fl>= b-min-home-dist 22.0) 22.0] [(fl< b-min-home-dist 14.0) 0.0] [else 15.0]))
  (define m-unwalled? (fl>= b-unwalled-post 0.55))
  (define m-air? (and b-air-harass? #t))
  (define m-unprot (if (>= b-obs-frame 4000) 1 0))
  (define m-harass-ready? (and (or (pair? tactic-acts) (>= (hash-ref obs 'army-supply 0) 12)) #t))
  (define m-under-atk? (>= b-near-home-cnt 4))
  (define m-attn (if (or b-air-harass? (> b-near-home-cnt 0)) 0.65 0.25))
  (define b-multi-prong-post
    (if (and (vector-ref bc 28)
             (eqv? (vector-ref bc 20) m-dist-bucket)
             (eq? (vector-ref bc 21) m-unwalled?)
             (eq? (vector-ref bc 22) m-air?)
             (= (vector-ref bc 23) m-unprot)
             (eq? (vector-ref bc 24) m-harass-ready?)
             (eq? (vector-ref bc 25) m-under-atk?)
             (= (vector-ref bc 26) b-static-def-cnt)
             (eqv? (vector-ref bc 27) m-attn))
        (vector-ref bc 28)
        (let ([res (compute-bayesian-multi-prong-window-posterior
                    #:prior 0.25
                    #:enemy-army-dist-from-home m-dist-bucket
                    #:enemy-unwalled? m-unwalled?
                    #:active-air-harass? m-air?
                    #:unprotected-mineral-lines m-unprot
                    #:unused-harass-supply-ready? m-harass-ready?
                    #:under-heavy-home-attack? m-under-atk?
                    #:enemy-static-defense-count b-static-def-cnt
                    #:opponent-attention-load m-attn)])
          (vector-set! bc 20 m-dist-bucket)
          (vector-set! bc 21 m-unwalled?)
          (vector-set! bc 22 m-air?)
          (vector-set! bc 23 m-unprot)
          (vector-set! bc 24 m-harass-ready?)
          (vector-set! bc 25 m-under-atk?)
          (vector-set! bc 26 b-static-def-cnt)
          (vector-set! bc 27 m-attn)
          (vector-set! bc 28 res)
          res)))
  (define-syntax-rule (tel-keep th k def)
    (if (eq? (hash-ref th k RUNTIME-MISSING) RUNTIME-MISSING)
        (hash-set th k def)
        th))
  (define telemetry0
    (let ([th last-tel-ht]
          [tel-chgs '()])
      (define (tel-push! k v)
        (define cur (hash-ref th k RUNTIME-MISSING))
        (unless (or (eqv? cur v)
                    (and (not (eq? cur RUNTIME-MISSING))
                         (equal? cur v)))
          (set! tel-chgs (cons k (cons v tel-chgs)))))
      (define (tel-keep-push! k def)
        (when (eq? (hash-ref th k RUNTIME-MISSING) RUNTIME-MISSING)
          (set! tel-chgs (cons k (cons def tel-chgs)))))
      (tel-push! 'posture (live-bot-runtime-posture rt))
      (tel-push! 'actual-race (live-bot-runtime-actual-race rt))
      (tel-push! 'bo-tactical-plan (hash-ref door-st-cache 'bo-tactical-plan #f))
      (tel-push! 'bo-tactical-disposition (hash-ref door-st-cache 'bo-tactical-disposition #f))
      (tel-push! 'bo-tactical-phase (hash-ref door-st-cache 'bo-tactical-phase #f))
      (tel-push! 'bo-micro-directives (hash-ref door-st-cache 'bo-micro-directives '()))
      (tel-push! 'bo-active-tactics (hash-ref door-st-cache 'bo-active-tactics '()))
      (tel-push! 'random-stealth-active? (random-stealth-harass-plan-active? rplan))
      (tel-push! 'random-stealth-doctrine (random-stealth-harass-plan-doctrine-name rplan))
      (tel-push! 'random-stealth-phase (random-stealth-harass-plan-stealth-phase rplan))
      (tel-push! 'random-deny-scout-choke? (random-stealth-harass-plan-deny-scout-choke? rplan))
      (tel-push! 'random-perimeter-flight? (random-stealth-harass-plan-perimeter-flight-path? rplan))
      (tel-push! 'random-fake-normal-front? (random-stealth-harass-plan-fake-normal-front? rplan))
      (tel-push! 'epm 0)
      (tel-push! 'accepted emitted-cmd-cnt)
      (tel-push! 'dropped dropped)
      (tel-push! 'spell-throttled spell-throttled)
      (tel-push! 'cam-x (if (and (vector? cortex) (= (vector-length cortex) 4)) (vector-ref cortex 1) SC2-DEFAULT-HOME-BASE-X))
      (tel-push! 'cam-y (if (and (vector? cortex) (= (vector-length cortex) 4)) (vector-ref cortex 2) SC2-DEFAULT-HOME-BASE-Y))
      (tel-push! 'fixation 4) ; physics: 4-loop visual fixation gate
      (tel-push! 'fap-score fap-score)
      (define eff-fap-posture
        (or (and (hash? v2-tel-overrides) (hash-ref v2-tel-overrides 'fap-posture #f))
            (fap-posture-with-hysteresis fap-score 'hold)))
      (tel-push! 'fap-posture eff-fap-posture)
      (tel-push! 'enemy-archetype (mastermind-state-enemy-archetype mstate))
      (tel-push! 'mastermind-unit (mastermind-state-selected-unit mstate))
      (tel-push! 'mastermind-directive (mastermind-state-directive mstate))
      (tel-push! 'double-reactions (mastermind-state-double-reactions mstate))
      (tel-push! 'flank-angle-idx (mastermind-state-flank-angle-idx mstate))
      (tel-push! 'compounding-dominant (mastermind-state-compounding-dominant mstate))
      (tel-push! 'mirror-active-depth (mirror-mind-state-active-depth mmstate))
      (tel-push! 'mirror-inferred-opponent-depth (mirror-mind-state-inferred-opponent-depth mmstate))
      (tel-push! 'mirror-last-probe-response (mirror-mind-state-last-probe-response mmstate))
      (tel-push! 'mirror-toolbox-weight (mirror-toolbox-allocation-toolbox-weight mmalloc))
      (tel-push! 'mirror-primary-macro-weight (mirror-toolbox-allocation-primary-macro-weight mmalloc))
      (tel-push! 'mirror-toolbox-role (mirror-toolbox-allocation-toolbox-role mmalloc))
      (tel-push! 'mirror-allow-unit-hedge? (mirror-toolbox-allocation-allow-unit-hedge? mmalloc))
      (tel-push! 'mirror-allow-posture-override? (mirror-toolbox-allocation-allow-posture-override? mmalloc))
      (tel-push! 'mirror-opp-belief-about-us (mirror-mind-state-opp-belief-about-us mmstate))
      (tel-push! 'mirror-strategic-hypothesis (mirror-mind-state-strategic-hypothesis mmstate))
      (tel-push! 'mirror-tactical-target (mirror-mind-state-tactical-target mmstate))
      (tel-push! 'mirror-predicted-enemy-unit (mirror-mind-state-predicted-enemy-unit mmstate))
      (tel-push! 'mirror-preemptive-unit (mirror-mind-state-preemptive-counter-unit mmstate))
      (tel-push! 'mirror-strategic-accuracy (mirror-mind-state-strategic-accuracy mmstate))
      (tel-push! 'mirror-tactical-accuracy (mirror-mind-state-tactical-accuracy mmstate))
      (tel-push! 'mirror-overall-accuracy (mirror-mind-state-overall-accuracy mmstate))
      (tel-push! 'mirror-trust-mode (mirror-mind-state-trust-mode mmstate))
      (tel-push! 'mirror-unaccounted-minerals (shadow-ledger-unaccounted-minerals mmledger))
      (tel-push! 'mirror-unaccounted-gas (shadow-ledger-unaccounted-gas mmledger))
      (tel-push! 'mirror-predicted-enemy-bases (mirror-mind-state-predicted-enemy-bases mmstate))
      (tel-push! 'mirror-predicted-enemy-workers (mirror-mind-state-predicted-enemy-workers mmstate))
      (tel-push! 'mirror-macro-verdict (mirror-mind-state-mirror-macro-verdict mmstate))
      (tel-push! 'mirror-recommended-min-bases (mirror-mind-state-recommended-min-bases mmstate))
      (tel-push! 'mirror-disruption-priority (mirror-mind-state-disruption-priority mmstate))
      (tel-push! 'mirror-observed-upgrades (enemy-tech-observation-observed-upgrades mmtech))
      (tel-push! 'mirror-implied-tech-buildings (enemy-tech-observation-implied-tech-buildings mmtech))
      (tel-push! 'mirror-enemy-upgrade-advantage (enemy-tech-observation-enemy-upgrade-advantage mmtech))
      (tel-push! 'mirror-requires-detection? (enemy-tech-observation-requires-detection? mmtech))
      (tel-push! 'mirror-requires-anti-air? (enemy-tech-observation-requires-anti-air? mmtech))
      (tel-push! 'mirror-observed-spells (enemy-tech-observation-observed-spells mmtech))
      (tel-push! 'mirror-crippled-tech-buildings (enemy-tech-observation-crippled-tech-buildings mmtech))
      (tel-push! 'mirror-committed-branch (zero-sum-exclusion-reading-committed-primary-branch mmzs))
      (tel-push! 'mirror-excluded-branches (zero-sum-exclusion-reading-excluded-tech-branches mmzs))
      (tel-push! 'mirror-bluff-suspected? (zero-sum-exclusion-reading-bluff-or-feint-suspected? mmzs))
      (void tbrain)
      (tel-push! 'tactical-arenas 0) ; physics: 0 legacy arenas in v2 engine
      (tel-push! 'tactical-decisions '())
      (tel-push! 'active-orders-tracked (hash-count (in-progress-order-ledger-unit-orders oledger)))
      (when (or (zero? (hash-count th))
                (eq? (hash-ref th 'experiment-id RUNTIME-MISSING) RUNTIME-MISSING))
        (tel-keep-push! 'priority-summary (hash))
        (tel-keep-push! 'priority-log-line "")
        (tel-keep-push! 'bank-target #f)
        (tel-keep-push! 'goal-stream-allocation #f)
        (tel-keep-push! 'decoupled-stream-spendable (hash))
        (tel-keep-push! 'goal-streams '())
        (tel-keep-push! 'max-supply-plan #f)
        (tel-keep-push! 'dynamic-plan #f)
        (tel-keep-push! 'dynamic-plan-next-actions '())
        (tel-keep-push! 'dynamic-plan-in-progress '())
        (tel-keep-push! 'peak-supply-reached 0)
        (tel-keep-push! 'priority-repaired-prereqs '())
        (tel-keep-push! 'scout-worker-id #f)
        (tel-keep-push! 'last-enemy-seen-frame 0)
        (tel-keep-push! 'last-seen-main-frame 0)
        (tel-keep-push! 'last-seen-natural-frame 0)
        (tel-keep-push! 'last-seen-third-frame 0)
        (tel-keep-push! 'last-seen-army-frame 0)
        (tel-keep-push! 'intel-staleness-frames 0)
        (tel-keep-push! 'intel-freshness 1.0)
        (tel-keep-push! 'intel-coverage 1.0)
        (tel-keep-push! 'intel-confidence 1.0)
        (tel-keep-push! 'intel-deficit 0.0)
        (tel-keep-push! 'intel-priority-sector 'enemy-natural)
        (tel-keep-push! 'intel-target-goal 'maintain-vision)
        (tel-keep-push! 'intel-pressure 0.0)
        (tel-keep-push! 'intel-gathering-method 'scouting)
        (tel-keep-push! 'remembered-enemy-threat-supply 0)
        (tel-keep-push! 'remembered-enemy-threat-frame -9999)
        (tel-keep-push! 'escrow-goal-sym #f)
        (tel-keep-push! 'escrow-had-reserve? #f)
        (tel-keep-push! 'escrow-age-frames 0)
        (tel-keep-push! 'escrow-peak-min 0)
        (tel-keep-push! 'escrow-prev-min 0)
        (tel-keep-push! 'escrow-start-frame 0)
        (tel-keep-push! 'escrow-last-frame 0)
        (tel-keep-push! 'escrow-suppressed-goal #f)
        (tel-keep-push! 'experiment-id #f)
        (tel-keep-push! 'experiment-spot-idx 0)
        (tel-keep-push! 'spot-label #f)
        (tel-keep-push! 'experiment-spot-label #f)
        (tel-keep-push! 'experiment-tag #f)
        (tel-keep-push! 'experiment-spot-x #f)
        (tel-keep-push! 'experiment-spot-y #f)
        (tel-keep-push! 'experiment #f)
        (tel-keep-push! 'situational-plan #f)
        (tel-keep-push! 'primary-situation #f)
        (tel-keep-push! 'escrow-suppressed-until-frame 0))
      (tel-push! 'repaired-prereqs (hash-ref last-tel-ht 'priority-repaired-prereqs '()))
      (tel-push! 'unwalled-opponent-posterior b-unwalled-post)
      (tel-push! 'proxy-all-in-posterior b-proxy-post)
      (tel-push! 'multi-prong-window-posterior b-multi-prong-post)
      (tel-push! 'enemy-turtle-posterior
                 (if (and b-owm b-owm-sum)
                     (let* ([tbd (owm-enemy-turtle-breakdown b-owm)]
                            [vis-pf-cnt
                             (count (lambda (eb)
                                      (and (hash? eb)
                                           (eq? (fast-canonical-structure-sym (unit-type-sym eb)) 'planetary-fortress)))
                                    (hash-ref obs 'enemy-buildings '()))])
                       (compute-bayesian-enemy-turtle-posterior
                        #:static-ground-count (hash-ref tbd 'static-ground-count 0)
                        #:pf-count (max (hash-ref tbd 'pf-count 0) vis-pf-cnt)
                        #:static-aa-count (hash-ref tbd 'static-aa-count 0)
                        #:burrow-mine-count (hash-ref tbd 'burrow-mine-count 0)
                        #:siege-zone-count (hash-ref tbd 'siege-zone-count 0)
                        #:enemy-bases (max 1 (opponent-world-summary-confirmed-bases b-owm-sum))
                        #:frame b-obs-frame
                        #:rush-posterior (max b-proxy-post
                                              (exact->inexact (safe-finite-real (owm-inferred-proxy-rush-floor b-owm) 0.0)))))
                     (exact->inexact (safe-finite-real (hash-ref (rt-wall-state rt) 'l86-enemy-turtle-posterior 0.0) 0.0))))
      (tel-push! 'vanguard-count vanguard-cnt)
      (tel-push! 'reserve-count reserve-cnt)
      (tel-push! 'role-leases (rt-role-leases rt))
      (tel-push! 'wall-reserved-aabbs step-wall-aabbs)
      (tel-push! 'personality (let ([p (mastermind-state-personality mstate)])
                                (cond
                                  [(bot-personality? p) (bot-personality-name p)]
                                  [(symbol? p) p]
                                  [else 'UNKNOWN])))
      (tel-push! 'pda-bucket (diagnose-bot-anomaly pda))
      (define th-merged
        (if (null? tel-chgs)
            th
            (apply hash-set* th tel-chgs)))
      (if (hash? v2-tel-overrides)
          (for/fold ([acc th-merged]) ([(k v) (in-hash v2-tel-overrides)])
            (hash-set acc k v))
          th-merged)))

  (define-values (final-actions final-mirror-actions)
    (if (and skip-sexp? use-v2?)
        (values '() '())
        (let ([rt-pos-cache (rt-enemy-pos-cache rt)]
              [rt-valid-tags (ensure-rt-valid-enemy-tags! rt obs)])
          (values (sanitize-stale-target-actions
                   (append accepted pro-apm-acts)
                   obs
                   #:pos-cache rt-pos-cache
                   #:precomputed-valid-tags rt-valid-tags)
                  (sanitize-stale-target-actions
                   mirror-acts
                   obs
                   #:pos-cache rt-pos-cache
                   #:precomputed-valid-tags rt-valid-tags)))))

  ;; Structured step state log (`lib/sc2-logging.rkt`) - defer heavy Bayesian posteriors & snapshot allocation
  ;; until `should-emit-step-log?` fires (every 22 frames or on posture / build-goal transitions).
  (define step-frame (safe-nonneg-int (hash-ref obs 'frame 0) 0))
  (define prev-state-log (hash-ref last-tel-ht 'state-log #f))
  (define prev-mind-posture
    (and (hash? prev-state-log)
         (let ([m (hash-ref prev-state-log 'mind #f)])
           (and (hash? m) (hash-ref m 'posture #f)))))
  (define prev-goal-sym
    (and (hash? prev-state-log)
         (let ([g (hash-ref prev-state-log 'goals #f)])
           (and (hash? g) (hash-ref g 'active-bo-goal-sym #f)))))
  (define cur-mind-posture (live-bot-runtime-posture rt))
  (define cur-goal-sym
    (let* ([raw-ag (hash-ref telemetry0 'bo-active-goal #f)]
           [def-sym (if (pro-bo-goal? raw-ag) (pro-bo-goal-target-sym raw-ag) 'none)]
           [ps (hash-ref telemetry0 'priority-summary #f)]
           [sf (if (hash? ps) (hash-ref ps 'saving-for 'none) 'none)])
      (cond
        [(symbol? sf) sf]
        [(and (string? sf) (> (string-length sf) 0)) (string->symbol sf)]
        [else def-sym])))
  ;; Accumulate shimmer alerts & addon swaps across frames between 22-frame state-log emissions.
  (define frame-shimmer-cnt
    (for/sum ([a (in-list tactic-acts)])
      (if (and (pair? a)
               (memq (car a) '(blind-skillshot-shimmer emergency-detector-response shimmer-alert)))
          1
          0)))
  (define frame-addon-cnt
    (for/sum ([a (in-list econ-acts)])
      (if (and (pair? a) (memq (car a) '(terran-addon-swap swap-addon))) 1 0)))
  (when (> frame-shimmer-cnt 0)
    (hash-set! door-st-cache 'win-shimmer-alerts
               (+ (hash-ref door-st-cache 'win-shimmer-alerts 0) frame-shimmer-cnt)))
  (when (> frame-addon-cnt 0)
    (hash-set! door-st-cache 'win-swapped-addons
               (+ (hash-ref door-st-cache 'win-swapped-addons 0) frame-addon-cnt)))
  (define cheese-stage-changed?
    (and (rt-cheese-mode? rt)
         (let* ([cst-log (rt-cheese-state rt)]
                [cur-cstage (or (rt-cheese-phase rt) 'build)]
                [prev-cstage (hash-ref cst-log 'last-logged-cheese-stage #f)])
           (and (not (eq? prev-cstage cur-cstage))
                (begin (hash-set! cst-log 'last-logged-cheese-stage cur-cstage) #t)))))
  (define state-changed?
    (or (not (hash? prev-state-log))
        (not (eq? prev-mind-posture cur-mind-posture))
        (not (eq? prev-goal-sym cur-goal-sym))
        cheese-stage-changed?))
  (define emit-state-log?
    (should-emit-step-log? step-frame 22 state-changed?))
  (define-values (state-log-hash state-log-line)
    (cond
      [(or emit-state-log? (not (hash? prev-state-log)))
       (define step-our-race (live-bot-runtime-actual-race rt))
       (define step-enemy-race
         (let ([tel-er (hash-ref telemetry0 'effective-enemy-race #f)]
               [box-er (unbox (rt-enemy-race-box rt))])
           (cond
             [(memq tel-er '(Zerg Terran Protoss)) tel-er]
             [(memq box-er '(Zerg Terran Protoss)) box-er]
             [else (hash-ref obs 'enemy-race (hash-ref obs 'opponent-requested-race 'Random))])))
       (define step-matchup (resolve-matchup-symbol step-our-race step-enemy-race))
       (define mmact (mirror-mind-state-last-action-reading mmstate))
       (define enemy-units-obs (hash-ref obs 'enemy-units '()))
       (define enemy-bldgs-obs (hash-ref obs 'enemy-buildings '()))
       (define ally-units-obs (hash-ref obs 'ally-units '()))
       (define combat-enemy-cnt
         (for/sum ([e (in-list enemy-units-obs)])
           (if (and (hash? e) (combat-unit-record? e)) 1 0)))
       (define bluff-post
         (compute-bayesian-bluff-posterior
          enemy-units-obs
          enemy-bldgs-obs
          mmtech
          mmledger
          #:prior 0.08
          #:opponent-scouted-us? (or (mirror-mind-state-ever-scouted-by-enemy? mmstate)
                                     (and mmact (action-lens-reading-opponent-scouted-us? mmact) #t))))
       (define log-base-x (exact->inexact (hash-ref obs 'base-x 32.0)))
       (define log-base-y (exact->inexact (hash-ref obs 'base-y 32.0)))
       (define owned-th-recs
         (for/list ([b (in-list (frame-perception-ally-ths step-fp))]
                    #:when (and (not (eq? (hash-ref b 'flying? #f) #t))
                                (not (eq? (hash-ref b 'flying #f) #t))
                                (not (eq? (hash-ref b 'is-flying #f) #t))))
           b))
       (define log-own-th-pts
         (if (pair? owned-th-recs)
             (for/list ([th (in-list owned-th-recs)])
               (cons (exact->inexact (hash-ref th 'x log-base-x))
                     (exact->inexact (hash-ref th 'y log-base-y))))
             (list (cons log-base-x log-base-y))))
       (define log-own-base-cnt (max 1 (length owned-th-recs)))
       (define log-vis-enemy-th-cnt (length (frame-perception-enemy-ths step-fp)))
       (define log-conf-enemy-bases
         (max (if b-owm-sum (opponent-world-summary-confirmed-bases b-owm-sum) 0)
              log-vis-enemy-th-cnt))
       (define log-est-enemy-bases
         (max log-conf-enemy-bases
              (if b-owm-sum (owm-estimated-enemy-bases b-owm-sum) 1)))
       (define log-vis-enemy-gas-cnt
         (+ (fp-enemy-count step-fp 'extractor) (fp-enemy-count step-fp 'extractor-rich)
            (fp-enemy-count step-fp 'assimilator) (fp-enemy-count step-fp 'assimilator-rich)
            (fp-enemy-count step-fp 'refinery) (fp-enemy-count step-fp 'refinery-rich)))
       (define log-conf-enemy-gases
         (max (if b-owm-sum (opponent-world-summary-confirmed-geysers b-owm-sum) 0)
              log-vis-enemy-gas-cnt))
       (define log-est-enemy-gases
         (max log-conf-enemy-gases
              (if b-owm-sum (owm-estimated-enemy-gases b-owm-sum) 0)))
       (define log-stale-ring-pads
         (if b-owm
             (owm-stale-ring-pad-count b-owm step-frame
                                       #:own-base-pts log-own-th-pts
                                       #:min-stale-frames 1344)
             0))
       (define log-unscouted-amb?
         (and (>= step-frame 8064)
              (>= log-stale-ring-pads 3)
              (<= log-conf-enemy-bases log-own-base-cnt)))
       (define bayes-priors
         (evaluate-strategic-posteriors-from-signals
          #:bluff-prior 0.08
          #:bluff-posterior bluff-post
          #:frame step-frame
          #:combat-count combat-enemy-cnt
          #:unaccounted-minerals (if (shadow-ledger? mmledger) (safe-finite-real (shadow-ledger-unaccounted-minerals mmledger) 0.0) 0.0)
          #:unaccounted-gas (if (shadow-ledger? mmledger) (safe-finite-real (shadow-ledger-unaccounted-gas mmledger) 0.0) 0.0)
          #:dark-matter-hypothesis (if (shadow-ledger? mmledger) (shadow-ledger-dark-matter-hypothesis mmledger) 'accounted-visible-macro)
          #:predicted-enemy-bases (if (shadow-ledger? mmledger) (safe-nonneg-int (shadow-ledger-predicted-enemy-bases mmledger) 1) 1)
          #:feint-or-poke-detected? (and mmact (action-lens-reading-feint-or-poke-detected? mmact) #t)
          #:proxy-or-rush-detected? (or (and mmact (action-lens-reading-proxy-or-rush-detected? mmact) #t)
                                        (fl>= b-proxy-post 0.55)
                                        b-eff-early-pool?)
          #:proxy-all-in-posterior b-proxy-post
          #:confirmed-enemy-bases log-conf-enemy-bases
          #:own-bases log-own-base-cnt
          #:stale-ring-pads log-stale-ring-pads
          #:unscouted-exp-ambiguity? log-unscouted-amb?
          #:branch-posteriors (hash)))
       (hash-set! (rt-wall-state rt) 'l86-hidden-expand-posterior
                  (bayesian-strategic-priors-hidden-expand-posterior bayes-priors))
       (define self-army-val
         (max 0.0 (safe-finite-real (hash-ref obs 'army-supply
                                              (lambda ()
                                                (for/sum ([u (in-list ally-units-obs)])
                                                  (if (and (hash? u) (combat-unit-record? u)) 1 0))))
                                    0.0)))
       (define enemy-army-val
         (max 0.0 (safe-finite-real (hash-ref obs 'enemy-threat-supply combat-enemy-cnt) 0.0)))
       (define owm-en-workers-log
         (and b-owm-sum (opponent-world-summary-estimated-workers b-owm-sum)))
       (define owm-en-val-log
         (and b-owm-sum (opponent-world-summary-believed-total-army-value b-owm-sum)))
       (define owm-en-sup-log
         (and b-owm-sum (opponent-world-summary-believed-total-army-supply b-owm-sum)))
       (define hexp-post-log
         (bayesian-strategic-priors-hidden-expand-posterior bayes-priors))
       (define win-prob-est
         (let ([wp (compute-calibrated-win-prob
                    obs
                    #:own-bases log-own-base-cnt
                    #:enemy-bases log-est-enemy-bases
                    #:owm-enemy-workers owm-en-workers-log
                    #:owm-enemy-army-val owm-en-val-log
                    #:owm-enemy-army-sup owm-en-sup-log
                    #:owm-enemy-bases log-est-enemy-bases
                    #:hidden-expand-posterior hexp-post-log
                    #:mstate mmstate)])
           (if (and (real? wp) (rational? wp))
               (max 0.0 (min 1.0 (exact->inexact wp))) ; physics: [0.0, 1.0] probability bounds
               (max 0.0 (min 1.0 (/ 1.0 (+ 1.0 (exp (* -0.025 (safe-finite-real fap-score 0.0)))))))))) ; governor-param: logistic FAP fallback
       (define snowball-adv
         (let ([sb (compute-calibrated-snowball-adv
                    obs
                    #:own-bases log-own-base-cnt
                    #:enemy-bases log-est-enemy-bases
                    #:owm-enemy-workers owm-en-workers-log
                    #:owm-enemy-army-val owm-en-val-log
                    #:owm-enemy-army-sup owm-en-sup-log
                    #:owm-enemy-bases log-est-enemy-bases
                    #:hidden-expand-posterior hexp-post-log
                    #:mstate mmstate)])
           (if (and (real? sb) (rational? sb))
               (exact->inexact sb)
               (/ (lanchester-snowball-advantage self-army-val enemy-army-val) 20.0)))) ; physics: normalized Lanchester snowball fallback
       (define prio-sum (hash-ref telemetry0 'priority-summary (hash)))
       (define escrow-blocked-ids
         (for/list ([d (in-list (hash-ref prio-sum 'decisions '()))]
                    #:when (and (hash? d)
                                (memq (hash-ref d 'outcome 'none) '(blocked-by-escrow escrowed-saving))
                                (hash-ref d 'id #f)))
           (hash-ref d 'id #f)))
       (define burrowed-cnt
         (for/sum ([u (in-list ally-units-obs)])
           (if (and (hash? u)
                    (or (eq? (hash-ref u 'burrowed #f) #t)
                        (eq? (hash-ref u 'is-burrowed #f) #t)
                        (hash-ref ZERG-SHALLOW-BURROW-SET (unit-type-sym u) #f)))
               1 ; physics: 1 burrowed unit
               0))) ; physics: 0 unburrowed unit
       (define shimmer-cnt (hash-ref door-st-cache 'win-shimmer-alerts 0)) ; physics: 0 initial shimmer count
       (define addon-cnt (hash-ref door-st-cache 'win-swapped-addons 0)) ; physics: 0 initial addon swap count
       (hash-set! door-st-cache 'win-shimmer-alerts 0) ; physics: reset window counter
       (hash-set! door-st-cache 'win-swapped-addons 0) ; physics: reset window counter
       ;; Map safest owned landed Town Hall and natural ramp into 8x8 sectors (0..63) for dynamic retreat-sector.
       (define log-mgrids (hash-ref obs 'map-grids #f))
       (define map-w-sec
         (max 64.0 ; physics: 64t minimum SC2 map dimension
              (safe-finite-real
               (or (hash-ref obs 'map-width #f)
                   (and (hash? log-mgrids) (hash-ref log-mgrids 'width #f))
                   200.0) ; physics: 200t standard SC2 map canvas fallback
               200.0))) ; physics: 200t fallback
       (define map-h-sec
         (max 64.0 ; physics: 64t minimum SC2 map dimension
              (safe-finite-real
               (or (hash-ref obs 'map-height #f)
                   (and (hash? log-mgrids) (hash-ref log-mgrids 'height #f))
                   200.0) ; physics: 200t standard SC2 map canvas fallback
               200.0))) ; physics: 200t fallback
       (define (coord->sector8 px py)
         (define col (min 7 (max 0 (inexact->exact (floor (* 8.0 (/ (exact->inexact px) map-w-sec))))))) ; physics: 8x8 sector grid column 0..7
         (define row (min 7 (max 0 (inexact->exact (floor (* 8.0 (/ (exact->inexact py) map-h-sec))))))) ; physics: 8x8 sector grid row 0..7
         (+ (* row 8) col)) ; physics: 8x8 row-major sector index
       (define log-enemy-x (exact->inexact (hash-ref obs 'enemy-x (- map-w-sec log-base-x))))
       (define log-enemy-y (exact->inexact (hash-ref obs 'enemy-y (- map-h-sec log-base-y))))
       (define log-nat-x
         (exact->inexact
          (or (hash-ref obs 'natural-x #f)
              (hash-ref obs 'nat-x #f)
              (+ log-base-x (* 0.18 (- log-enemy-x log-base-x)))))) ; physics: 18% natural ramp interpolation fallback
       (define log-nat-y
         (exact->inexact
          (or (hash-ref obs 'natural-y #f)
              (hash-ref obs 'nat-y #f)
              (+ log-base-y (* 0.18 (- log-enemy-y log-base-y)))))) ; physics: 18% natural ramp interpolation fallback
       (define-values (safest-th-sec safe-th-secs)
         (if (null? owned-th-recs)
             (let ([bs (coord->sector8 log-base-x log-base-y)]
                   [ns (coord->sector8 log-nat-x log-nat-y)])
               (values bs (remove-duplicates (list bs ns))))
             (let* ([scored
                     (for/list ([th (in-list owned-th-recs)])
                       (define tx (exact->inexact (hash-ref th 'x log-base-x)))
                       (define ty (exact->inexact (hash-ref th 'y log-base-y)))
                       (define e-thr
                         (for/sum ([e (in-list enemy-units-obs)]
                                   #:when (and (hash? e) (combat-unit-record? e)))
                           (if (<= (fast-dist2d tx ty (hash-ref e 'x 9999.0) (hash-ref e 'y 9999.0)) 16.0)
                               1.0 0.0)))
                       (define a-def
                         (for/sum ([u (in-list ally-units-obs)]
                                   #:when (and (hash? u) (combat-unit-record? u)))
                           (if (<= (fast-dist2d tx ty (hash-ref u 'x 9999.0) (hash-ref u 'y 9999.0)) 14.0)
                               1.0 0.0)))
                       (cons (- a-def (* 2.5 e-thr)) (coord->sector8 tx ty)))]
                    [best-pair (argmax car scored)]
                    [nat-sec (coord->sector8 log-nat-x log-nat-y)]
                    [nat-safe?
                     (zero? (for/sum ([e (in-list enemy-units-obs)]
                                      #:when (and (hash? e) (combat-unit-record? e)))
                              (if (<= (fast-dist2d log-nat-x log-nat-y (hash-ref e 'x 9999.0) (hash-ref e 'y 9999.0)) 14.0)
                                  1 0)))])
               (values (if (and (>= (length owned-th-recs) 2) nat-safe?)
                           nat-sec
                           (cdr best-pair))
                       (remove-duplicates (append (map cdr scored) (if nat-safe? (list nat-sec) '())))))))
       (define dyn-retreat-sector
         (if use-v2?
             safest-th-sec
             (best-retreat-sector (live-bot-runtime-perception rt) safest-th-sec safe-th-secs)))
       (define raw-log-fap-posture (hash-ref telemetry0 'fap-posture 'hold))
       (define log-prio-line (hash-ref telemetry0 'priority-log-line ""))
       (define log-gn-push
         (and (string? log-prio-line)
              (let ([mp (regexp-match #rx"push=([0-9]+\\.[0-9]+)" log-prio-line)])
                (and mp (string->number (cadr mp))))))
       (define log-gn-hold
         (and (string? log-prio-line)
              (let ([mh (regexp-match #rx"hold=([0-9]+\\.[0-9]+)" log-prio-line)])
                (and mh (string->number (cadr mh))))))
       (define log-defensive-clamp?
         (and (not (hash-ref telemetry0 'zero-econ-last-stand? #f))
              (or (memq cur-mind-posture '(defend-rush defend-worker-rush))
                  (and (real? log-gn-push)
                       (real? log-gn-hold)
                       (< log-gn-push 0.18) ; governor-param: < 0.18 neural push activation suppresses attack log
                       (> log-gn-hold 0.70) ; governor-param: > 0.70 neural hold activation enforces defensive hold
                       (< snowball-adv 0.0))))) ; physics: < 0.0 negative snowball advantage
       (define eff-log-fap-posture
         (if (and log-defensive-clamp? (eq? raw-log-fap-posture 'attack))
             'defend
             raw-log-fap-posture))
       (define state-rec
         (extract-bot-step-log-record
          (hash 'frame step-frame
                'race step-our-race
                'enemy-race step-enemy-race
                'matchup step-matchup
                'posture cur-mind-posture
                'personality (hash-ref telemetry0 'personality 'default)
                'experiment-id (hash-ref telemetry0 'experiment-id #f)
                'experiment-tag (hash-ref telemetry0 'experiment-tag #f)
                'enemy-archetype (mastermind-state-enemy-archetype mstate)
                'win-prob win-prob-est
                'confidence (mirror-mind-state-overall-accuracy mmstate)
                'bluff-posterior (bayesian-strategic-priors-bluff-posterior bayes-priors)
                'rush-posterior (max (apply-worker-rush-posterior-floor
                                      (bayesian-strategic-priors-rush-posterior bayes-priors)
                                      b-owm-sum)
                                     (if b-owm
                                         (exact->inexact (safe-finite-real (owm-inferred-proxy-rush-floor b-owm) 0.0))
                                         0.0)
                                     b-proxy-post)
                'hidden-expand-posterior (bayesian-strategic-priors-hidden-expand-posterior bayes-priors)
                'tech-switch-posterior (bayesian-strategic-priors-tech-switch-posterior bayes-priors)
                'pad-camped-posterior
                (max (exact->inexact (safe-finite-real (hash-ref telemetry0 'pad-camped-posterior 0.0) 0.0))
                     (exact->inexact (safe-finite-real (hash-ref telemetry0 'enemy-turtle-posterior 0.0) 0.0)))
                'enemy-confirmed-bases log-conf-enemy-bases
                'enemy-estimated-bases log-est-enemy-bases
                'enemy-confirmed-gases log-conf-enemy-gases
                'enemy-estimated-gases log-est-enemy-gases)
          (hash 'active-bo-goal (hash-ref telemetry0 'bo-active-goal #f)
                'saving-for (hash-ref prio-sum 'saving-for 'none)
                'reserved-min-floor (hash-ref prio-sum 'reserved-min-floor 0)
                'reserved-gas-floor (hash-ref prio-sum 'reserved-gas-floor 0)
                'target-workers (hash-ref telemetry0 'target-workers 0)
                'target-army-supply (hash-ref telemetry0 'target-army-supply 0)
                'scheduled-ids (hash-ref prio-sum 'scheduled-ids '())
                'escrow-blocked-ids escrow-blocked-ids)
          (hash 'combat-posture eff-log-fap-posture
                'snowball-adv snowball-adv
                'retreat-sector dyn-retreat-sector
                'burrowed-count burrowed-cnt
                'shimmer-alerts shimmer-cnt
                'swapped-addons addon-cnt
                'issued-orders (if (and skip-sexp? use-v2?) emitted-cmd-cnt (length final-actions)))))
       (define raw-state-log-line
         (if emit-state-log? (format-bot-step-log-line state-rec) ""))
       (define final-state-log-line
         (if (and (not (string=? raw-state-log-line ""))
                  (rt-cheese-mode? rt))
             (let* ([cspec-log (rt-cheese-active-spec rt)]
                    [cid-log (if cspec-log (cheese-build-spec-id cspec-log) (rt-cheese-profile rt))]
                    [cphase-log (or (rt-cheese-phase rt) 'build)]
                    [cstage-log (symbol->string cphase-log)]
                    [fplan-log (and (eq? cphase-log 'follow-up) cspec-log
                                    (cheese-followup-plan (cheese-build-spec-id cspec-log) step-enemy-race))]
                    [cwcap-log (cond
                                 [(hash? fplan-log) (hash-ref fplan-log 'worker-cap (cheese-build-spec-worker-cap cspec-log))]
                                 [cspec-log (cheese-build-spec-worker-cap cspec-log)]
                                 [else 0])]
                    [crand-sfx (if (rt-cheese-started-as-random? rt) ":R" "")])
               (format "~a cheese=~a:~a:~a~a" raw-state-log-line cid-log cstage-log cwcap-log crand-sfx))
             raw-state-log-line))
       (values (bot-step-log-record->hash state-rec)
               final-state-log-line)]
      [else (values prev-state-log "")]))
  (define step-elapsed-us
    (max 0.0 (* 1000.0 (- (current-inexact-monotonic-milliseconds) t0-step-ms))))
  ;; Loop 87 (Track 4/5): Emit full 7-dimension OWM belief-vs-reality telemetry (`[SCBOT_OWM]`)
  ;; every 448 frames (20s) in live matches once OWM is active (zero step-time overhead otherwise).
  (define live-owm-log-obs?
    (and b-owm
         b-owm-sum
         (>= (opponent-world-model-last-frame b-owm) 0)
         (not (rt-skip-build-order? rt))
         (or (> (safe-nonneg-int (hash-ref obs 'mineral-harvesters 0) 0) 0) ; physics: >0 mineral harvesters
             (> (safe-nonneg-int (or (hash-ref obs 'gas-harvesters #f)
                                     (hash-ref obs 'vespene-harvesters 0)) ; physics: fallback gas harvesters
                                 0) ; physics: 0 floor
                0) ; physics: >0 gas harvesters
             (pair? (hash-ref obs 'ally-buildings '())))))
  (define last-owm-log-f (hash-ref door-st-cache 'l87-last-owm-log-frame #f))
  (define emit-owm-log?
    (and live-owm-log-obs?
         (or (not (exact-integer? last-owm-log-f))
             (< step-frame last-owm-log-f)
             (>= (- step-frame last-owm-log-f) 448))))
  (define owm-belief-log-line
    (if emit-owm-log?
        (let ([line (format-owm-belief-log-line
                     (owm-belief-telemetry-snapshot b-owm mmstate step-frame))])
          (hash-set! door-st-cache 'l87-last-owm-log-frame step-frame)
          (when (and (string? line) (> (string-length line) 0))
            (fprintf (current-error-port) "~a\n" line)
            (flush-output (current-error-port)))
          line)
        ""))
  ;; Loop 66 Phase C1: Compact arbiter telemetry & cross-step feedback flags for wire codec
  (define arb-ledger-step (rt-arbiter-ledger rt))
  (define arb-sum-step (arbiter-telemetry-summary arb-ledger-step))
  (define arb-ov-total (hash-ref arb-sum-step 'total-overrides 0))
  (define arb-top-pairs (hash-ref arb-sum-step 'top-pairs '()))
  (define arb-top-reason
    (if (pair? arb-top-pairs) (second (first arb-top-pairs)) 'none))
  (define step-gas-starvation-boost?
    (>= (arbiter-recent-override-count arb-ledger-step 'l2-macro-runtime 'budget-gas step-frame #:window-frames 224) 3))
  (define step-obs-min (safe-nonneg-int (hash-ref obs 'minerals 0) 0))
  (define step-obs-gas (safe-nonneg-int (hash-ref obs 'gas 0) 0))
  (define step-min-override-pressure?
    (and (>= (arbiter-recent-override-count arb-ledger-step 'l2-macro-runtime 'budget-mineral step-frame #:window-frames 224) 6)
         (>= step-obs-gas 200)
         (< step-obs-min 150)))
  (define step-apm-pressure-backoff?
    (>= (arbiter-recent-override-count arb-ledger-step 'l2-macro-runtime 'apm-cap-deferred step-frame #:window-frames 112) 3))
  (define step-rush-posterior
    (max (if (hash? state-log-hash)
             (exact->inexact (safe-finite-real (hash-ref state-log-hash 'rush-posterior 0.0) 0.0))
             0.0)
         (if b-owm
             (exact->inexact (safe-finite-real (owm-inferred-proxy-rush-floor b-owm) 0.0))
             0.0)
         b-proxy-post))
  (define telemetry-bilateral-attrition
    (if (and b-owm (>= (opponent-world-model-last-frame b-owm) 0)) ; physics: >=0 active OWM frame
        (owm-bilateral-attrition b-owm #:frame step-frame)
        (owm-bilateral-attrition #f)))
  (define telemetry
    (hash-set* telemetry0
               'step-elapsed-us step-elapsed-us
               'rush-posterior step-rush-posterior
               'bilateral-attrition telemetry-bilateral-attrition
               'state-log state-log-hash
               'state-log-line state-log-line
               'owm-belief-log-line owm-belief-log-line
               'arbiter-overrides arb-ov-total
               'arbiter-top-reason arb-top-reason))
  (set-live-bot-runtime-last-telemetry! rt telemetry)
  (define demand-st (rt-macro-demand-state rt))
  (define step-m-dem (hash-ref demand-st 'mineral-demand-rate #f))
  (define step-g-dem (hash-ref demand-st 'gas-demand-rate #f))
  (define step-des-gas-w (hash-ref demand-st 'desired-gas-workers #f))
  (define base-step-res
    (hash 'actions final-actions
          'mirror-actions final-mirror-actions
          'telemetry telemetry
          'posture (live-bot-runtime-posture rt)
          'actual-race (live-bot-runtime-actual-race rt)
          'role-leases (rt-role-leases rt)
          'wall-reserved-aabbs step-wall-aabbs
          'watchdog-expand-ring-syms (hash-ref door-st-cache 'watchdog-expand-ring-syms '())
          'gas-starvation-boost? step-gas-starvation-boost?
          'mineral-override-pressure? step-min-override-pressure?
          'apm-pressure-backoff? step-apm-pressure-backoff?
          'mineral-demand-rate step-m-dem
          'gas-demand-rate step-g-dem
          'desired-gas-workers step-des-gas-w
          'arbiter-ledger arb-ledger-step
          'arena-reset? arena-reset-triggered?))
  (if step-fp-res
      (hash-set base-step-res 'fairplay-step-result step-fp-res)
      base-step-res))

;; =============================================================================
;; S-Expression Wire Parser for `sim/racket_sc2_ipc_bot.rkt`
;; =============================================================================

(define (parse-unit-tuple tup)
  (match tup
    [(list id type x y hp energy)
     (sanitize-unit-record
      (hash 'id id 'type type 'x x 'y y 'hp hp 'energy energy)
      32.5 32.5)]
    [(list id type x y hp)
     (sanitize-unit-record
      (hash 'id id 'type type 'x x 'y y 'hp hp)
      32.5 32.5)]
    [(? hash? h) (sanitize-unit-record h 32.5 32.5)]
    [_ (hash 'id 101 'type 'zergling 'x 32.5 'y 32.5 'hp 35)]))

(define (parse-bldg-tuple tup)
  (match tup
    [(list id type x y hp-pct build-prog halted-flag)
     (define spct (max 0.0 (min 1.0 (safe-finite-real hp-pct 1.0))))
     (sanitize-bldg-record
      (hash 'id id
            'type type
            'x x
            'y y
            'hp (max 1 (safe-exact-int (* 500.0 spct) 500))
            'hp-pct spct
            'build-progress (max 0.0 (min 1.0 (safe-finite-real build-prog 1.0)))
            'halted (eq? halted-flag #t))
      32.5 32.5)]
    [(list id type x y hp)
     (sanitize-bldg-record
      (hash 'id id 'type type 'x x 'y y 'hp hp)
      32.5 32.5)]
    [(? hash? h) (sanitize-bldg-record h 32.5 32.5)]
    [_ (hash 'id 201 'type 'hatchery 'x 32.5 'y 32.5 'hp 1500)]))

(define (parse-effect-tuple tup)
  (match tup
    [(list type x y)
     (sanitize-effect-record (hash 'type type 'x x 'y y))]
    [(? hash? h) (sanitize-effect-record h)]
    [_ (hash 'type 'none 'x 0.0 'y 0.0)]))

(define (parse-order-tuple tup)
  (match tup
    [(list uid ab-id tx ty)
     (hash 'unit-id uid 'ability-id ab-id 'target-x tx 'target-y ty)]
    [(list uid ab-id)
     (hash 'unit-id uid 'ability-id ab-id)]
    [(? hash? h) h]
    [_ (hash)]))

(define (parse-frame-state-sexp sexp)
  (match sexp
    [(cons 'frame-state kvs)
     (define h (make-hash))
     (let loop ([rem (if (list? kvs) kvs '())])
       (match rem
         [(list* k v rest)
          (define key-str (if (keyword? k) (keyword->string k) (format "~a" k)))
          (case (string->symbol key-str)
            [(frame)          (hash-set! h 'frame (safe-nonneg-int v 0))]
            [(race)           (hash-set! h 'race v)]
            [(minerals)       (hash-set! h 'minerals (safe-nonneg-int v 0))]
            [(gas)            (hash-set! h 'gas (safe-nonneg-int v 0))]
            [(supply-used)    (hash-set! h 'supply-used (safe-nonneg-int v 12))]
            [(supply-cap)     (hash-set! h 'supply-cap (min 200 (safe-nonneg-int v 15)))]
            [(supply-left)    (hash-set! h 'supply-left (safe-nonneg-int v 0))]
            [(pending-supply) (hash-set! h 'pending-supply (safe-nonneg-int v 0))] ; physics: 0 pending supply count floor
            [(pending-supply-points)
             (hash-set! h 'pending-supply-points (safe-nonneg-int v 0))] ; physics: 0 pending supply points floor
            [(map-width)      (hash-set! h 'map-width (safe-coord v 200.0))] ; physics: 200t default map width
            [(map-height)     (hash-set! h 'map-height (safe-coord v 200.0))] ; physics: 200t default map height
            [(start-pos)
             (when (and (list? v) (>= (length v) 2))
               (hash-set! h 'base-x (safe-coord (first v) 32.5))
               (hash-set! h 'base-y (safe-coord (second v) 32.5)))]
            [(natural-pos)
             (when (and (list? v) (>= (length v) 2))
               (hash-set! h 'natural-x (safe-coord (first v) 45.0))
               (hash-set! h 'natural-y (safe-coord (second v) 45.0)))]
            [(third-pos)
             (when (and (list? v) (>= (length v) 2))
               (hash-set! h 'third-x (safe-coord (first v) 60.5))
               (hash-set! h 'third-y (safe-coord (second v) 40.5)))]
            [(enemy-base)
             (when (and (list? v) (>= (length v) 2))
               (hash-set! h 'enemy-x (safe-coord (first v) 160.5))
               (hash-set! h 'enemy-y (safe-coord (second v) 160.5)))]
            [(enemy-expand-pos)
             (when (and (list? v) (>= (length v) 2))
               (hash-set! h 'enemy-expand-x (safe-coord (first v) 148.0))
               (hash-set! h 'enemy-expand-y (safe-coord (second v) 148.0)))]
            [(researched-upgrades)
             (hash-set! h 'researched-upgrades (if (list? v) (filter symbol? v) '()))]
            [(pending-upgrades)
             (hash-set! h 'pending-upgrades (if (list? v) (filter symbol? v) '()))]
            [(depleting-bases)
             (hash-set! h 'depleting-bases (safe-nonneg-int v 0))]
            [(mineral-harvesters)
             (hash-set! h 'mineral-harvesters (safe-nonneg-int v 0))]
            [(ideal-mineral-harvesters)
             (hash-set! h 'ideal-mineral-harvesters (safe-nonneg-int v 0))]
            [(gas-harvesters vespene-harvesters)
             (define ghv (safe-nonneg-int v 0)) ; physics: 0 gas harvesters floor
             (hash-set! h 'gas-harvesters ghv)
             (hash-set! h 'vespene-harvesters ghv)]
            [(ideal-gas-harvesters)
             (hash-set! h 'ideal-gas-harvesters (safe-nonneg-int v 0))] ; physics: 0 ideal gas harvesters floor
            [(busy-facilities)
             (hash-set! h 'busy-facilities (safe-nonneg-int v 0))]
            [(busy-townhalls)
             (hash-set! h 'busy-townhalls (safe-nonneg-int v 0))]
            [(army-supply)
             (hash-set! h 'army-supply (safe-nonneg-int v 0))]
            [(in-progress-orders)
             (hash-set! h 'in-progress-orders (if (list? v) (map parse-order-tuple v) '()))]
            [(enemy-race)             (hash-set! h 'enemy-race v)]
            [(opponent-requested-race)(hash-set! h 'opponent-requested-race v)]
            [(map-grids)              (when (hash? v) (hash-set! h 'map-grids v))]
            [(expansion-candidates)   (when (list? v) (hash-set! h 'expansion-candidates v))]
            [(mineral-patches)
             (when (list? v)
               (hash-set! h 'mineral-patches
                          (for/list ([mp (in-list v)])
                            (match mp
                              [(list id x y mins)
                               (hash 'id id 'type 'mineral-field 'x x 'y y
                                     'minerals mins 'mineral-contents mins)]
                              [(? hash? mh) mh]
                              [_ (hash 'id 0 'x 0.0 'y 0.0 'minerals 0 'mineral-contents 0)]))))] ; physics: 0 empty mineral fallback
            [(geysers)
             (when (list? v)
               (hash-set! h 'geysers
                          (for/list ([gy (in-list v)])
                            (match gy
                              [(list id x y vesp)
                               (hash 'id id 'type 'vespene-geyser 'x x 'y y
                                     'vespene vesp 'vespene-contents vesp)]
                              [(? hash? gh) gh]
                              [_ (hash 'id 0 'x 0.0 'y 0.0 'vespene 0 'vespene-contents 0)]))))] ; physics: 0 empty geyser fallback
            [(my-units)       (hash-set! h 'ally-units (if (list? v) (map parse-unit-tuple v) '()))]
            [(my-buildings)   (hash-set! h 'ally-buildings (if (list? v) (map parse-bldg-tuple v) '()))]
            [(enemy-units)    (hash-set! h 'enemy-units (if (list? v) (map parse-unit-tuple v) '()))]
            [(enemy-buildings)(hash-set! h 'enemy-buildings (if (list? v) (map parse-bldg-tuple v) '()))]
            [(effects)        (hash-set! h 'effects (if (list? v) (map parse-effect-tuple v) '()))])
          (loop rest)]
         [_ (void)]))
     (sanitize-obs-hash h)]
    [_ (sanitize-obs-hash (hash))]))

(define (runtime-step-sexp! rt sexp)
  (define res (step-live-bot-runtime! rt sexp))
  (append (hash-ref res 'mirror-actions '())
          (hash-ref res 'actions '())))
