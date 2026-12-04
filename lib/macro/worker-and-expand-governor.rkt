#lang racket/base

;; =============================================================================
;; Stage 3 Controller: Worker, Expansion & TownHall Governor
;; (`lib/macro/worker-and-expand-governor.rkt`)
;;
;;   1. Computes posture and OWM arrival safety floor (`army-safety-floor`).
;;   2. Computes `W* = min(bo_cap, endgame_cap, ceil(pro_curve), W_phys + W_buf)`,
;;      eliminating 1-base/2-base worker overproduction under pressure.
;;   3. Enforces Zerg shared-larva safety yielding vs P/T disjoint-townhall training.
;;   4. Runs the 4-trigger expansion controller (pro/OWM curve, exact patch-halving
;;      horizon `fp-base-half-depletion-horizon-sec`, `owm-offensive-map-pin?`
;;      saturation, and >= 1000M bank surge), bare-CC Orbital/PF morphs, and
;;      demand-driven Vespene geyser construction (`pro-target-geysers-at`).
;; =============================================================================

(require racket/list
         racket/math
         "../../builds/schema.rkt"
         "../sc2-game-constants.rkt"
         "../perception/frame-perception.rkt"
         "../opponent-world-model.rkt"
         "../plan/pro-curves.rkt"
         "../plan/endgame-supply-cycling.rkt"
         "../neural/goal-cortex.rkt"
         "macro-types.rkt"
         "tech-dag.rkt"
         "resource-ledger.rkt"
         (only-in "bo-executor.rkt"
                  BO-HOME-THREAT-VAL-34
                  fp-home-threat-values
                  verified-proxy-or-missing-prod?
                  verified-enemy-stopped-expanding?))

(provide (struct-out worker-expand-plan)
         plan-worker-and-expand!
         run-worker-training!)

(define WE-SAFETY-PARITY-FACTOR       0.90)   ; governor-param: 0.90 Lanchester defender advantage parity
(define WE-PASSIVE-FOG-ARMY-WEIGHT    0.35)   ; governor-param: 0.35 passive fog-army discount vs imminent arrival threat
(define WE-ACTIVE-ARMY-WEIGHT         0.85)   ; governor-param: 0.85 active pressure army weight
(define WE-PINNED-SAT-THRESH          0.68)   ; pro-data: 0.68 mineral saturation expand trigger when pinning enemy
(define WE-STANDARD-SAT-THRESH        0.85)   ; pro-data: 0.85 mineral saturation expand trigger
(define WE-BANK-SURGE-EXPAND-MIN      1000)   ; physics: >= 1000M on >= 2 bases triggers surge expansion
(define WE-DUAL-EXPAND-BANK-MIN       1800)   ; physics: >= 1800M bank allows 2 concurrent expansions
(define WE-OVERSAT-BUFFER-PER-BASE    4)      ; physics: 4 pre-trained workers/base ready to transfer on expand finish
(define WE-PENDING-BASE-PRETRAIN-MAX  8)      ; physics: up to 8 pre-trained workers for nearly-done expansion
(define WE-PT-SURVIVAL-MIN-CUTOFF     100)    ; physics: < 100M under acute home breach pauses Probe/SCV for defender
(define WE-GOAL-WORKER-FLOOR          0.35)   ; governor-param: >= 0.35 neural worker activation enables continuous TownHall training
(define WE-GEYSER-MIN-STARVED-CUTOFF  135)    ; physics: < 135M with surplus gas suppresses new geyser builds
(define WE-GEYSER-SURPLUS-GAS-CUTOFF  260)    ; physics: >= 260G surplus gas while mineral-poor pauses geysers
(define WE-ORBITAL-MAX-BASES          3)      ; pro-data: bases 1..3 morph to Orbital Command; 4th+ frontier -> PF

(struct worker-expand-plan
  (posture               ;; Symbol
   worker-target         ;; Exact-Nonnegative-Integer
   target-bases          ;; Exact-Positive-Integer
   army-safety-floor     ;; Flonum
   ally-army-supply      ;; Flonum
   zerg-worker-frac      ;; Flonum in [0.0, 1.0]
   pt-workers-committed? ;; Boolean
   imminent-home-threat  ;; Flonum in [0.0, 1.0]
   goals)                ;; #f or goal-activations
  #:transparent)

(define (ht-int ht k [d 0])
  (if (hash? ht)
      (let ([v (hash-ref ht k d)])
        (if (real? v) (max 0 (inexact->exact (floor v))) d))
      d))

(define (ht-fl ht k [d 0.0])
  (if (hash? ht)
      (let ([v (hash-ref ht k d)])
        (if (and (real? v) (< v +inf.0) (> v -inf.0))
            (max 0.0 (exact->inexact v))
            d))
      d))

(define (clamp-fl v lo hi)
  (max lo (min hi (exact->inexact v))))

(define (resolve-owm-summary owm)
  (cond
    [(opponent-world-summary? owm) owm]
    [(opponent-world-model? owm) (opponent-world-model-last-summary owm)]
    [else #f]))

(define (estimate-ally-army-supply input)
  (define fp (macro-step-input-perception input))
  (cond
    [(and (frame-perception? fp) (> (fp-ally-army-supply fp) 0.0))
     (exact->inexact (fp-ally-army-supply fp))]
    [else
     (define workers (+ (macro-step-input-mineral-harvesters input)
                        (macro-step-input-gas-harvesters input)))
     (max 0.0 (exact->inexact (- (macro-step-input-supply-used input) workers)))]))

(define (reservation-has-expand? ledger)
  (for/or ([r (in-list (resource-ledger-reservations ledger))])
    (eq? (ledger-request-action-kind (ledger-reservation-req r)) 'expand)))

(define (plan-worker-and-expand! st ledger input bo-front #:goals [goals #f])
  (define race (macro-step-input-race input))
  (define enemy-race (macro-step-input-enemy-race input))
  (define frame (macro-step-input-frame input))
  (define sec (/ (exact->inexact frame) SC2-FASTER-FPS))
  (define rdy (macro-step-input-ready-bldg-counts input))
  (define tot (macro-step-input-total-bldg-counts input))
  (define etas (macro-step-input-in-progress-etas-sec input))
  (define fp (macro-step-input-perception input))
  (define owm (macro-step-input-owm input))
  (define sum (resolve-owm-summary owm))
  (define sig (owm-build-control-signals owm))

  (define mw (max 0 (macro-step-input-mineral-harvesters input)))
  (define gw (max 0 (macro-step-input-gas-harvesters input)))
  (define workers
    (max (+ mw gw)
         (count-equivalent-units (macro-step-input-unit-counts input)
                                 (race-worker-sym race))))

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
  (define pend-bases (max 0 (- t-bases r-bases)))

  (define geyser-sym (race-geyser-sym race))
  (define-values (r-geysers pend-geysers occ-geyser-vents)
    (active-geyser-counts-for-input input))
  (define active-t-geysers (+ r-geysers pend-geysers))
  (define rich-geysers
    (min r-geysers
         (+ (if (frame-perception? fp) (fp-ally-rich-geyser-count fp) 0)
            (ht-int rdy (string->symbol (string-append (symbol->string geyser-sym) "-rich"))))))

  ;; 1. OWM Arrival Safety Floor (`S_safe`) across Dim 1..6 signals
  (define ally-army-sup (estimate-ally-army-supply input))
  (define bel-enemy-val-raw
    (exact->inexact
     (max (owm-control-signals-believed-army-value sig)
          (if sum (opponent-world-summary-believed-total-army-value sum) 0))))
  (define bel-enemy-sup
    (max (/ bel-enemy-val-raw 75.0) ; physics: 100-val/1-sup raiders (Reapers/Banelings) weighted at true resource threat
         (exact->inexact
          (max (owm-control-signals-believed-army-supply sig)
               (if sum (opponent-world-summary-believed-total-army-supply sum) 0)))))
  (define imm-enemy-sup
    (exact->inexact
     (max (owm-control-signals-imminent-reachable-supply sig)
          (if sum (opponent-world-summary-imminent-reachable-supply sum) 0))))
  (define-values (home-val-34 home-val-18 home-sup-34 real-home-threat?)
    (fp-home-threat-values fp))
  (define vis-near-sup
    (if real-home-threat?
        (max home-sup-34 (/ home-val-34 75.0)) ; physics: ~75 val/supply visible perimeter threat
        0.0))
  (define under-attack? real-home-threat?)
  (define nat-pro-sec
    (/ (exact->inexact (pro-natural-frame enemy-race race)) SC2-FASTER-FPS))
  (define enemy-stopped-exp?
    (and (>= sec nat-pro-sec)
         (or (owm-control-signals-stopped-expanding? sig)
             (and sum (opponent-world-summary-stopped-expanding? sum)))
         (verified-enemy-stopped-expanding? owm fp race enemy-race frame)))
  (define proxy-p
    (if (verified-proxy-or-missing-prod? owm fp enemy-race frame)
        (max 0.70 ; pro-data: >= 0.70 arrival probability on verified physical/scouted proxy
             (owm-inferred-proxy-rush-floor owm)
             (owm-control-signals-inferred-proxy-rush-floor sig))
        0.0))
  (define owm-known-units
    (if sum (opponent-world-summary-known-unit-counts sum) (hasheq)))
  (define owm-raider-val
    (+ (* 100.0 (exact->inexact (ht-int owm-known-units 'reaper 0)))   ; physics: 50M/50G cliff-jumping Reaper raider value
       (* 200.0 (exact->inexact (ht-int owm-known-units 'mutalisk 0))) ; physics: 100M/100G flying Mutalisk pack value
       (* 75.0  (exact->inexact (ht-int owm-known-units 'baneling 0))) ; physics: 50M/25G volatile Baneling bust value
       (* 100.0 (exact->inexact (ht-int owm-known-units 'hellion 0)))  ; physics: 100M 4.25-speed Hellion runby value
       (* 80.0  (exact->inexact (ht-int owm-known-units 'adept 0)))))  ; physics: shade-transfer Adept harass weight
  (define raider-arrival-p
    (clamp-fl (/ owm-raider-val 700.0) 0.0 0.90)) ; physics: >= 700 mobile-raider value reaches any base with ~0.90 certainty
  (define sat-ramp (clamp-fl (/ (exact->inexact (- workers 20)) 40.0) 0.15 0.85)) ; pro-data: 20->60 worker safety ramp
  (define enemy-active-pressure?
    (or under-attack? (> proxy-p 0.0) enemy-stopped-exp? (>= owm-raider-val 450.0))) ; physics: >= 450 raider pack = active pressure
  (define p-arrival
    (max (if under-attack? 1.0 0.0)
         proxy-p
         raider-arrival-p
         (if enemy-stopped-exp? 0.95 0.0) ; pro-data: stopped-expanding opponent funnels resources to army
         sat-ramp))
  (define s-enemy-eff
    (if enemy-active-pressure?
        (max vis-near-sup imm-enemy-sup (* WE-ACTIVE-ARMY-WEIGHT bel-enemy-sup))
        (max vis-near-sup imm-enemy-sup (* WE-PASSIVE-FOG-ARMY-WEIGHT bel-enemy-sup))))
  (define s-safe (* WE-SAFETY-PARITY-FACTOR s-enemy-eff p-arrival))
  (define ally-val-est
    (if (frame-perception? fp)
        (exact->inexact (fp-ally-army-val fp))
        (* 75.0 ally-army-sup))) ; physics: ~75 resource value per army supply
  (define imm-home-thr
    (if real-home-threat?
        (tanh (/ home-val-34 (max 200.0 (+ (* 0.70 ally-val-est) 150.0)))) ; physics: normalized perimeter threat ratio
        0.0))

  ;; 2. Strategic Posture & Bounded Playbook Lifecycle Resolution
  (define pb (and (bo-front-result? bo-front) (bo-front-result-active-playbook bo-front)))
  (define cheese-meta (and (bo-playbook? pb) (bo-playbook-cheese-meta pb)))
  (define handoff (and (bo-front-result? bo-front) (bo-front-result-handoff bo-front)))
  (define handoff-cap-expired?
    (or (and handoff
             (> (bo-handoff-spec-worker-cap-release-sec handoff) 0.0)
             (>= sec (bo-handoff-spec-worker-cap-release-sec handoff)))
        (and cheese-meta
             (> (bo-cheese-meta-fallback-macro-sec cheese-meta) 0.0)
             (>= sec (bo-cheese-meta-fallback-macro-sec cheese-meta)))))
  (define forced-p (and (bo-front-result? bo-front) (bo-front-result-forced-posture bo-front)))
  (define turtle-cnt
    (max (owm-control-signals-enemy-siege-or-turtle-count sig)
         (if sum (opponent-world-summary-enemy-siege-or-turtle-count sum) 0)))
  (define enemy-est-bases
    (max 1
         (owm-estimated-enemy-bases owm)
         (if sum (opponent-world-summary-confirmed-bases sum) 1)))
  (define enemy-happy-bases
    (max 1 (if sum (opponent-world-summary-happy-expected-bases sum) enemy-est-bases)))
  (define enemy-est-workers
    (max 0 (if sum (opponent-world-summary-estimated-workers sum) 0)))
  (define enemy-workers-killed
    (max 0 (if sum (opponent-world-summary-workers-killed sum) 0)))
  (void enemy-happy-bases enemy-est-workers)

  (define posture
    (cond
      [(eq? forced-p 'defend-worker-rush) 'defend-worker-rush]
      [(or (eq? forced-p 'defend-rush)
           (and under-attack?
                (>= home-val-34 BO-HOME-THREAT-VAL-34)
                (< ally-army-sup (max 4.0 s-safe)))) ; physics: >= 175 val rush outnumbering local defenders
       'defend-rush]
      [(and cheese-meta
            (not handoff-cap-expired?)
            (< sec (bo-cheese-meta-fallback-macro-sec cheese-meta)))
       'cheese-commit]
      [(and (>= turtle-cnt 3) (>= t-bases enemy-est-bases) (not under-attack?)) ; pro-data: >= 3 static/siege = turtle
       'anti-turtle]
      [(or (and (goal-activations? goals)
                (> bel-enemy-sup 0.0)
                (>= (goal-activations-push goals) 0.56) ; governor-param: >= 0.56 neural push activation timing
                (>= ally-army-sup (max 24.0 (* 1.20 bel-enemy-sup)))) ; pro-data: >= 24 supply & >= 1.20x army lead
           (and (>= workers 40)                         ; pro-data: >= 40 workers mature 2-3 base timing
                (> bel-enemy-sup 0.0)
                (>= ally-army-sup (max 36.0 (* 1.35 (max 16.0 bel-enemy-sup))))) ; pro-data: >= 36 supply & >= 1.35x army lead
           (and (>= enemy-workers-killed 8) (>= ally-army-sup s-safe)) ; pro-data: >= 8 worker kills punish window
           (owm-control-signals-swarm-host-cooldown-window? sig))
       'counter-timing]
      [else 'macro-expand]))
  (set-macro-engine-state-last-posture! st posture)

  ;; 3. Target Bases (`B*`) & Physical + Pro-Curve Worker Target (`W*`)
  (define handoff-active?
    (or (not (bo-front-result? bo-front))
        (bo-front-result-handoff-active? bo-front)))
  (define max-bases-cap
    (cond
      [(and (eq? posture 'cheese-commit) cheese-meta (not handoff-cap-expired?))
       (bo-cheese-meta-max-bases cheese-meta)]
      [(and handoff (bo-handoff-spec-max-bases handoff) (not handoff-cap-expired?))
       (bo-handoff-spec-max-bases handoff)]
      [else 8])) ; sc2-constant: max practical expansion pads per side

  (define scen-weights (owm-scenario-weights owm race))
  (define threat-covered? (>= ally-army-sup (* 0.85 s-safe)))
  (define pro-bases
    (pro-target-bases-at race enemy-race frame
                         #:scenario-weights (and (pair? scen-weights) scen-weights)
                         #:threat-covered? threat-covered?))
  (define pro-w-now (pro-target-workers-at race enemy-race frame))
  (define zerg-fourth-min-w
    (min 44 (max 38 (inexact->exact (floor (- pro-w-now 2.0)))))) ; pro-data: 38..44w before 4th Hatch (respects 41w ZvZ curve)
  (define zerg-ahead-bonus
    (if (and (eq? race 'Zerg)
             (or (< t-bases 3)
                 (>= workers (if (= t-bases 3) zerg-fourth-min-w 48)))) ; pro-data: 48w before 5th+ Hatch
        1
        0))
  (define owm-match-bases
    (+ enemy-est-bases
       zerg-ahead-bonus
       (if (eq? posture 'anti-turtle) 1 0)))

  (define-values (min-half-deplete-sec expiring-bases tot-rem-min)
    (if (frame-perception? fp)
        (fp-base-half-depletion-horizon-sec fp)
        (values +inf.0 0 +inf.0)))
  (define th-lead-sec (race-townhall-half-deplete-lead-sec race))
  (define raw-halving?
    (or (<= min-half-deplete-sec th-lead-sec) (> expiring-bases 0)))
  (define post-halving-slots
    (+ (* 16.0 (max 0.5 (- (exact->inexact t-bases)
                           (* 0.5 (exact->inexact (max 1 expiring-bases)))))) ; physics: -8 mineral slots per halving base
       (* 3.0 (exact->inexact r-geysers)))) ; physics: 3 Vespene harvesters per ready geyser
  (define patch-halving-due?
    (and raw-halving?
         (>= (exact->inexact workers) (* 0.90 post-halving-slots)))) ; physics: expand when workers fill >=90% of post-halving slots

  (define map-pinned? (owm-offensive-map-pin? fp owm))
  (define sat-ratio
    (/ (exact->inexact workers)
       (exact->inexact (max 1 (* SC2-IDEAL-WORKERS-PER-MINERAL-LINE (max 1 r-bases))))))
  (define eff-sat-thresh
    (if map-pinned? WE-PINNED-SAT-THRESH WE-STANDARD-SAT-THRESH))
  (define sat-expand-due?
    (and (>= r-bases 1)
         (= pend-bases 0)
         (cond
           [(< r-bases 3) #t]
           [(= r-bases 3) (or (>= sec 365.0) (>= workers 48))] ; pro-data: saturate 3 bases (>=48w or >=6:05) before 4th base
           [else          (or (>= sec 510.0) (>= workers 64))]) ; pro-data: saturate 4 bases (>=64w or >8:30) before 5th base
         (>= sat-ratio eff-sat-thresh)))
  ;; Zerg open Larvae represent ~60M/Larva of immediate production capacity, not idle float!
  (define larva-spend-headroom
    (if (eq? race 'Zerg)
        (* 60 (ledger-open-slot-count ledger 'larva)) ; physics: ~60M/larva immediate morph capacity
        0))
  (define bank-surge-due?
    (and (>= r-bases 2)
         (>= (- (resource-ledger-avail-min ledger) larva-spend-headroom)
             (if (and enemy-active-pressure? (not threat-covered?))
                 WE-DUAL-EXPAND-BANK-MIN ; physics: under active enemy pressure without parity, expand only on >= 1800M surge
                 WE-BANK-SURGE-EXPAND-MIN))))

  (define desired-bases-unclamped
    (max 1
         pro-bases
         (if threat-covered? owm-match-bases 1)
         (if (or patch-halving-due? sat-expand-due? bank-surge-due?)
             (add1 t-bases)
             t-bases)))

  ;; Law D: Gate `B* >= 4` (unless mining patches depleting `< 1.5 * r_bases` or `avail_min >= 900`)
  ;; on `fac_drain_sec >= 0.75 * (m_rate + g_rate)` AND backbone facility floor (`>= 2 * min(r_bases, 3)`).
  (define-values (b4-fac-drain-sec b4-backbone-ok?)
    (case race
      [(Terran)
       (define n-rax (count-equivalent-structures tot 'barracks))
       (define n-fac (count-equivalent-structures tot 'factory))
       (define n-sp  (count-equivalent-structures tot 'starport))
       (define n-addons
         (+ (count-equivalent-structures tot 'barracks-techlab)
            (count-equivalent-structures tot 'barracks-reactor)
            (count-equivalent-structures tot 'factory-techlab)
            (count-equivalent-structures tot 'factory-reactor)
            (count-equivalent-structures tot 'starport-techlab)
            (count-equivalent-structures tot 'starport-reactor)))
       (values (+ (* 4.2 (exact->inexact n-rax))    ; physics: base Barracks cycle burn
                  (* 6.2 (exact->inexact n-fac))    ; physics: base Factory cycle burn
                  (* 6.8 (exact->inexact n-sp))     ; physics: base Starport cycle burn
                  (* 3.2 (exact->inexact n-addons))); physics: Reactor/TechLab extra throughput
               (>= (+ n-rax n-fac n-sp) (* 2 (min (max 1 r-bases) 3))))] ; pro-data: >= 6 total combat facilities on 3 bases
      [(Protoss)
       (define n-gw   (count-equivalent-structures tot 'gateway))
       (define n-robo (count-equivalent-structures tot 'robotics-facility))
       (define n-sg   (count-equivalent-structures tot 'stargate))
       (values (+ (* 5.8 (exact->inexact n-gw))     ; physics: ~5.8 M+G/sec per Gateway/WarpGate
                  (* 10.0 (exact->inexact n-robo))  ; physics: ~10.0 M+G/sec per Robotics Facility
                  (* 9.7 (exact->inexact n-sg)))    ; physics: ~9.7 M+G/sec per Stargate
               (>= (+ n-gw n-robo n-sg) (* 2 (min (max 1 r-bases) 3))))] ; pro-data: >= 6 total combat facilities on 3 bases
      [else
       ;; Zerg Hatcheries ARE Larva production facilities; verify Spawning Pool + Queens before 4th+ Hatchery
       (define n-h (max 1 (count-equivalent-structures tot 'hatchery)))
       (define queens (count-equivalent-units (macro-step-input-unit-counts input) 'queen))
       (values (+ (* 16.0 (exact->inexact n-h))     ; physics: natural Larva Roach/Hydra M+G spend capacity
                  (* 18.0 (exact->inexact (min n-h queens)))) ; physics: Queen-injected Larva M+G spend capacity
               (and (>= n-h (min (max 1 r-bases) 3))
                    (> (count-equivalent-structures rdy 'spawning-pool) 0)))]))
  (define b4-patches-low?
    (or (and patch-halving-due?
             (or (eq? race 'Zerg) (>= sec 365.0) (>= workers 50))) ; pro-data: P/T 4th TH waits past 6m spike unless <1.5 patches/base
        (< tot-rem-min (* 1350.0 (exact->inexact (max 1 r-bases)))))) ; physics: < 1.5 * 900M patches per base
  (define b4-drain-ok?
    (>= b4-fac-drain-sec
        (* 0.75 (+ (resource-ledger-m-rate-sec ledger)
                   (resource-ledger-g-rate-sec ledger))))) ; governor-param: >= 0.75x income-matched facility drain
  (define b4-unlocked?
    (or b4-patches-low?
        (>= (resource-ledger-avail-min ledger) 900) ; physics: >= 900M high bank surge escape hatch
        (and b4-backbone-ok?
             b4-drain-ok?
             (or (eq? race 'Zerg)
                 (>= sec 365.0) ; pro-data: >= 6:05 P/T 4th Nexus/CC after 6m 3-base standing-army spike
                 (>= workers 50))))) ; pro-data: >= 50w 3-base saturation unlocks P/T 4th base
  (define desired-bases-raw
    (if (and (>= desired-bases-unclamped 4) (not b4-unlocked?))
        (max 3 t-bases)
        desired-bases-unclamped))
  (define target-bases (min max-bases-cap desired-bases-raw))

  (define max-pend-exp
    (if (>= (resource-ledger-avail-min ledger) WE-DUAL-EXPAND-BANK-MIN) 2 1))
  (define br-reason (and (bo-front-result? bo-front) (bo-front-result-branched-reason bo-front)))
  (define cheese-followup?
    (not (not (memq br-reason '(cheese-fallback-followup cheese-deflected-followup)))))
  (define root-tech-ready-for-expand?
    (case race
      [(Zerg)    (> (count-equivalent-structures tot 'spawning-pool) 0)]
      [(Protoss) (> (count-equivalent-structures tot 'cybernetics-core) 0)]
      [else      (> (count-equivalent-structures tot 'barracks) 0)]))
  (define high-bank-expand-override?
    (and (>= t-bases 2) ; pro-data: >= 2 established bases before high-bank expansion under perimeter pressure
         (< (macro-step-input-supply-used input) SC2-MAX-SUPPLY) ; sc2-constant: < 200 max supply
         (>= (- (resource-ledger-avail-min ledger) larva-spend-headroom)
             WE-DUAL-EXPAND-BANK-MIN)
         (< home-val-18 BO-HOME-THREAT-VAL-34))) ; physics: no active enemy army inside 18t inner mineral line
  (define expand-safe?
    (and (or (not (memq posture '(defend-worker-rush defend-rush cheese-commit)))
             (and (eq? posture 'defend-rush) high-bank-expand-override?))
         (or (not cheese-followup?) root-tech-ready-for-expand?)
         (or (= t-bases 0)
             (and (= t-bases 1) (not under-attack?)) ; pro-data: never lock peaceful 1-base macro out of natural
             threat-covered?
             (and (not under-attack?)
                  (< owm-raider-val 450.0) ; physics: hold 3rd+ expand vs >= 450 raider pack until threat-covered?
                  (>= ally-army-sup (* 0.50 s-safe))) ; governor-param: peaceful map allows >= 0.50x s-safe expand
             map-pinned?
             bank-surge-due?
             high-bank-expand-override?)))
  (define want-expand-now?
    (or (= t-bases 0)
        (and (or handoff-active? cheese-followup?)
             expand-safe?
             (< t-bases target-bases)
             (< pend-bases max-pend-exp))))

  ;; Compute `W*` with per-TH `pend-prog` (giving `0` pretrain while `eta > th_build_sec` on
  ;; walking builders and never multiplying `pend-prog` by `pend-bases >= 2`!)
  (define exp-active? (or (> pend-bases 0) want-expand-now? (reservation-has-expand? ledger)))
  (define exp-sym (race-expand-sym race))
  (define th-build-sec
    (/ (exact->inexact (sc2-tech-node-build-frames (lookup-sc2-tech-node exp-sym)))
       SC2-FASTER-FPS))
  (define (prog->pretrain prog)
    (inexact->exact
     (round (* (exact->inexact WE-PENDING-BASE-PRETRAIN-MAX)
               (clamp-fl (/ (- prog 0.35) 0.65) 0.0 1.0))))) ; physics: ramp worker pre-train over final 65% of TH build
  (define fp-inprog-th-progs
    (if (frame-perception? fp)
        (filter-map
         (lambda (th)
           (and (hash? th)
                (let ([bp (exact->inexact (hash-ref th 'build-progress 1.0))])
                  (and (< bp SC2-BUILD-COMPLETE-PROGRESS) bp))))
         (frame-perception-ally-ths fp))
        '()))
  (define pretrain-pend
    (cond
      [(<= pend-bases 0) 0]
      [(pair? fp-inprog-th-progs)
       (for/sum ([bp (in-list fp-inprog-th-progs)])
         (prog->pretrain bp))]
      [(and (hash? etas) (hash-has-key? etas exp-sym))
       (define pend-eta (ht-fl etas exp-sym th-build-sec))
       (if (> pend-eta th-build-sec)
           0 ; physics: walking builder (eta > th_build_sec) gets 0 pretrain
           (prog->pretrain (clamp-fl (- 1.0 (/ pend-eta (max 1.0 th-build-sec))) 0.0 1.0)))]
      [else
       (prog->pretrain 0.50)])) ; physics: 50% progress fallback for 1 completing TH (never multiplied by pend-bases)
  (define std-g (max 0 (- r-geysers rich-geysers)))
  (define w-phys
    (+ (* SC2-IDEAL-WORKERS-PER-MINERAL-LINE (max 1 r-bases))
       (* SC2-IDEAL-WORKERS-PER-GEYSER std-g)
       (* 2 rich-geysers) ; physics: rich geyser saturates efficiently with ~2 harvesters
       pretrain-pend))
  ;; Opening pre-natural 1-base grace: allow up to 21 workers before 2:45 while ramping to natural
  (define opening-nat-grace
    (if (and (= r-bases 1) (< frame 3696) (not (eq? posture 'defend-rush))) ; pro-data: <= 2:45 1-base FE ramp
        (max 0 (- 21 w-phys)) ; pro-data: 20-21 worker 1-base FE natural timing
        0))
  (define w-buf
    (if exp-active?
        (max opening-nat-grace (* 3 (max 1 r-bases))) ; physics: 3-worker transfer buffer per ready base while expanding
        opening-nat-grace))

  ;; Only blend defensive/cheese `scen-weights` into worker target when actively defending
  ;; a rush or executing a cheese; in standard macro, track the clean pro macro worker curve!
  (define pro-w0
    (pro-target-workers-at race enemy-race frame
                           #:scenario-weights
                           (and (memq posture '(defend-worker-rush defend-rush cheese-commit))
                                (pair? scen-weights)
                                scen-weights)))
  ;; Avoid 0s->120s linear-interpolation worker pause before 2:10 during opening BO ramp
  (define pro-w
    (if (and (not handoff-active?)
             (not cheese-meta)
             (not (eq? posture 'defend-rush))
             (< frame 2912)) ; pro-data: < 2:10 opening continuous worker ramp
        (max pro-w0 (+ 2.0 (pro-target-workers-at race enemy-race 2688))) ; pro-data: 2:00 knot + morph margin
        pro-w0))
  (define bo-w-cap
    (cond
      [(and (eq? posture 'cheese-commit) cheese-meta (not handoff-cap-expired?))
       (bo-cheese-meta-worker-cap cheese-meta)]
      [(and handoff
            (bo-handoff-spec-worker-cap handoff)
            (not handoff-cap-expired?))
       (bo-handoff-spec-worker-cap handoff)]
      [else #f]))
  (define race-macro-cap
    (case race
      [(Zerg)    76] ; pro-data: Zerg macro worker cap (<= 78 ceiling)
      [(Protoss) 70] ; pro-data: Protoss macro worker cap (<= 72 ceiling)
      [else      66])) ; pro-data: Terran macro worker cap (<= 68 ceiling, MULE-adjusted)
  (define raw-end-w-cap
    (compute-endgame-worker-cap
     race
     #:active-bases (max 1 r-bases)
     #:pending-bases pend-bases
     #:active-gases r-geysers
     #:pro-worker-target pro-w
     #:supply-used (macro-step-input-supply-used input)
     #:minerals (macro-step-input-minerals input)
     #:gas (macro-step-input-gas input)
     #:orbital-count (ht-int rdy 'orbital-command)
     #:rich-geyser-count rich-geysers
     #:live-workers workers
     #:cheese-worker-cap bo-w-cap))
  (define end-w-cap
    (if (or (>= frame 14784) ; pro-data: >= 11:00 endgame worker shedding window
            (>= (macro-step-input-supply-used input) 192)) ; physics: >= 192 maxout supply pinch
        (min race-macro-cap raw-end-w-cap)
        race-macro-cap))

  ;; Zerg structures consume a live Drone when morphed; keep +2 Drone morph-replacement lead
  ;; post-handoff (strictly bounded by `race-macro-cap` and physical slots).
  ;; When neural `g_workers >= 0.50` in `macro-expand` post-handoff, allow physical saturation
  ;; of already-completed bases up to `pro_w + 6` so 1-base-skewed mirror curves (e.g. TvT 39w@6m)
  ;; never cap a 3-Orbital economy below `>= 43` workers!
  (define zerg-morph-lead
    (if (and (eq? race 'Zerg) handoff-active?) 3.0 0.0)) ; physics: 3-Drone structure-morph replacement buffer
  (define g-workers-prelim
    (if (goal-activations? goals) (goal-activations-workers goals) 0.80)) ; governor-param: default 0.80 worker activation
  (define base-pro-ceil
    (inexact->exact (ceiling (+ pro-w zerg-morph-lead))))
  (define eff-pro-ceil
    (if (and (eq? race 'Terran)
             handoff-active?
             (memq posture '(macro-expand counter-timing anti-turtle))
             (>= r-bases 3)     ; pro-data: >= 3 ready bases unlocks 46-worker mirror floor
             (>= sec 330.0)     ; pro-data: >= 5:30 3-base saturation window
             (>= g-workers-prelim 0.50)) ; governor-param: >= 0.50 neural worker activation
        (max base-pro-ceil (min w-phys 46)) ; pro-data: >= 46w floor on 3+ bases fixes 1-base-skewed TvT curve
        base-pro-ceil))
  (define w-star
    (max SC2-STARTING-WORKERS
         (min (or bo-w-cap race-macro-cap)
              end-w-cap
              eff-pro-ceil
              (+ w-phys w-buf))))

  ;; Continuous Neural Larva Split (`zerg-worker-frac` in [0.0, 1.0])
  (define zerg-acute-breach?
    (or (eq? posture 'defend-worker-rush)
        (and under-attack? (< ally-army-sup 6.0)) ; physics: < 6 army supply during active in-base attack
        (> imm-home-thr 0.70))) ; governor-param: > 0.70 imminent home threat yields 100% Larvae to defenders
  (define zerg-peaceful-droning?
    (and (not under-attack?)
         (< imm-enemy-sup 4.0) ; physics: < 4 reachable enemy supply = passive opening/natural posture
         (>= ally-army-sup (max 6.0 s-safe)))) ; pro-data: >= 6 standing army supply & safety floor covered
  (define zerg-worker-frac
    (cond
      [(not (eq? race 'Zerg)) 1.0]
      [zerg-acute-breach? 0.0]
      [(or (and (not handoff-active?) (not under-attack?) (< imm-enemy-sup 4.0)) ; physics: < 4 supply peaceful opening
           zerg-peaceful-droning?)
       1.0]
      [(goal-activations? goals)
       (goal-larva-worker-fraction goals)]
      [else 0.75])) ; governor-param: default 0.75 Drone Larva share when goals omitted

  ;; 4 & 5. Paced Expansion Escrow vs Disjoint TownHall Worker Continuity (Law B):
  ;;   - When `workers >= 16 * r_bases` (existing mineral lines saturated!), evaluate expansion
  ;;     commit/save BEFORE top-off workers so `50..150M` worker waves never nibble a nearly-ready
  ;;     expansion save into a 40-80s freeze!
  ;;   - Only place `'T1-core` `sav=nexus/cc/hatchery` when `missing_min / max(4.0, m_rate) <= 12.0s`
  ;;     and `avail_min >= 0.50 * exp_cost` (unless <= 1 base or patch halving!).
  (define (try-commit-or-reserve-expansion!)
    (when want-expand-now?
      (define exp-node (lookup-sc2-tech-node exp-sym))
      (define exp-cost (sc2-tech-node-min-cost exp-node))
      (define anchors (macro-step-input-anchors-xy input))
      (define exp-xy
        (and (hash? anchors)
             (cond
               [(= t-bases 1) (hash-ref anchors 'natural #f)]
               [(= t-bases 2) (hash-ref anchors 'third #f)]
               [else #f])))
      (define exp-req
        (ledger-request exp-sym
                        'worker-expand
                        'T1-core
                        'expand
                        exp-cost
                        0
                        0
                        'worker
                        0.0
                        1
                        exp-xy
                        (cond
                          [patch-halving-due? 'expand-patch-depletion]
                          [bank-surge-due?    'expand-bank-surge]
                          [sat-expand-due?    'expand-saturation]
                          [else               'expand-pro-curve])))
      (unless (ledger-try-commit! ledger exp-req)
        (define avail-m (resource-ledger-avail-min ledger))
        (define missing-sec
          (/ (max 0.0 (- (exact->inexact exp-cost) (exact->inexact avail-m)))
             (max 4.0 (resource-ledger-m-rate-sec ledger)))) ; physics: 4.0 M/s harvest floor
        (when (or (<= r-bases 1)
                  patch-halving-due?
                  (<= missing-sec 12.0)) ; governor-param: <= 12.0s bounded midgame expansion save window
          (ledger-reserve! ledger exp-req)))))

  (define g-workers
    (if (goal-activations? goals) (goal-activations-workers goals) 0.80)) ; governor-param: default 0.80 worker activation
  (define pt-acute-survival-deficit?
    (or (eq? posture 'defend-worker-rush)
        (and under-attack?
             (< (resource-ledger-avail-min ledger) WE-PT-SURVIVAL-MIN-CUTOFF)
             (< ally-army-sup s-safe))))
  (define pre-plan
    (worker-expand-plan posture w-star target-bases s-safe ally-army-sup
                        zerg-worker-frac #f imm-home-thr goals))
  (define expand-before-topoff?
    (and want-expand-now?
         (>= workers (* SC2-IDEAL-WORKERS-PER-MINERAL-LINE (max 1 r-bases))))) ; physics: >= 16*r_bases full mineral saturation

  (when expand-before-topoff?
    (try-commit-or-reserve-expansion!))

  (define pt-ran-early?
    (if (and (memq race '(Terran Protoss))
             (>= g-workers WE-GOAL-WORKER-FLOOR)
             (not pt-acute-survival-deficit?))
        (begin
          (run-worker-training! ledger input pre-plan #:tier 'T1-core #:preserve-bare-for-oc? #t)
          #t)
        #f))

  (unless expand-before-topoff?
    (try-commit-or-reserve-expansion!))

  ;; 6. Terran Bare Command Center Morphs (`orbital-command` on 1..3, `planetary-fortress` on 4+)
  ;; Pause greedy 150M Orbital morphs during active rush defense unless bank >= 350M (`econ-20..22`).
  (when (and (eq? race 'Terran)
             (> (ledger-open-slot-count ledger 'townhall-bare) 0)
             (or (not (memq posture '(defend-worker-rush defend-rush)))
                 (>= (resource-ledger-avail-min ledger) 350))) ; physics: >= 350M covers defenders + Bunker + OC
    (define morph-sym
      (if (and (>= r-bases (add1 WE-ORBITAL-MAX-BASES))
               (> (count-equivalent-structures rdy 'engineering-bay) 0))
          'planetary-fortress
          (and (> (count-equivalent-structures rdy 'barracks) 0)
               'orbital-command)))
    (when morph-sym
      (define mnode (lookup-sc2-tech-node morph-sym))
      (define mreq
        (ledger-request morph-sym
                        'worker-expand
                        'T1-core
                        'morph-bldg
                        (sc2-tech-node-min-cost mnode)
                        (sc2-tech-node-gas-cost mnode)
                        0
                        'townhall-bare
                        (tech-node-slot-duration-sec mnode)
                        1
                        #f
                        'morph-bare-townhall))
      (unless (ledger-try-commit! ledger mreq)
        (ledger-reserve! ledger mreq))))

  ;; 7. Post-Handoff Demand-Driven Vespene Geysers (Scaled Against Active Non-Depleted Geysers!)
  (define gas-pull-active?
    (and (bo-front-result? bo-front)
         (> (bo-front-result-active-gas-pull-count bo-front) 0)))
  (define prev-flow (macro-engine-state-last-flow-report st))
  (define max-rdy-gas-rate-min (* 54.0 3.0 (exact->inexact r-geysers))) ; physics: 162 G/min per active saturated geyser
  (define flow-wants-geyser?
    (or (and (>= r-bases 2) (= active-t-geysers 0) (< (macro-step-input-gas input) 300)) ; physics: 0 active geysers on >=2b needs replacement
        (and (flow-stoichiometry-report? prev-flow)
             (> (flow-stoichiometry-report-gas-demand-rate prev-flow)
                (* 1.12 (max 50.0 max-rdy-gas-rate-min))))))
  (define pro-geysers (pro-target-geysers-at race enemy-race frame workers t-bases))
  (define min-starved-surplus-gas?
    (and (< (macro-step-input-minerals input) WE-GEYSER-MIN-STARVED-CUTOFF)
         (>= (macro-step-input-gas input) WE-GEYSER-SURPLUS-GAS-CUTOFF)))
  (define max-geysers-by-workers
    (cond
      [(>= workers 66) 8] ; pro-data: >= 66 workers unlocks 7th-8th late-game geysers
      [(and (>= workers 50) (>= r-bases 4) (< (macro-step-input-gas input) 200)) ; pro-data: >= 50w on 4+ bases with <200G replaces depleted vents
       8]
      [(>= workers 50) 6] ; pro-data: >= 50 workers unlocks 5th-6th geysers (preserving 32+ mineral workers)
      [(>= workers 37) 4] ; pro-data: >= 37 workers unlocks 3rd-4th geysers
      [(>= workers 20) 2] ; pro-data: >= 20 workers unlocks 2nd geyser
      [else            1]))
  (define free-geyser-vents-on-ready-bases?
    (< occ-geyser-vents (* SC2-GEYSERS-PER-BASE (max 1 r-bases))))
  (define posture-allows-geyser?
    (and (not (eq? posture 'defend-worker-rush))
         (or (not (eq? posture 'defend-rush))
             (and (>= r-bases 2) ; pro-data: >= 2 bases midgame rush-hold replaces depleted/missing geysers
                  (>= (resource-ledger-avail-min ledger)
                      (if (= active-t-geysers 0) 150 350)))))) ; physics: 150M emergency 0-gas replacement; 350M preserves Tank+Medivac liquidity

  (when (and handoff-active?
             (not gas-pull-active?)
             (not min-starved-surplus-gas?)
             posture-allows-geyser?
             free-geyser-vents-on-ready-bases?
             (< active-t-geysers max-geysers-by-workers)
             (< pend-geysers 2)
             (or (< active-t-geysers pro-geysers)
                 (and flow-wants-geyser? (< (macro-step-input-gas input) 300)))) ; physics: avoid extra geysers when floating >= 300G
    (define gnode (lookup-sc2-tech-node geyser-sym))
    (define g-tier (if (= active-t-geysers 0) 'T1-core 'T2-macro))
    (define greq
      (ledger-request geyser-sym
                      'worker-expand
                      g-tier
                      'build
                      (sc2-tech-node-min-cost gnode)
                      0
                      0
                      'worker
                      0.0
                      1
                      #f
                      'geyser-stoichiometry))
    (ledger-try-commit! ledger greq))

  (worker-expand-plan
   posture
   w-star
   target-bases
   s-safe
   ally-army-sup
   zerg-worker-frac
   pt-ran-early?
   imm-home-thr
   goals))

;; Commits batched worker training up to `worker-target` subject to safety, Larva quota, & ledger slack.
(define (run-worker-training! ledger input plan
                              #:max-larva-quota [max-larva-quota #f]
                              #:tier [tier 'T2-macro]
                              #:preserve-bare-for-oc? [preserve-bare-for-oc? #f])
  (define race (macro-step-input-race input))
  (define rdy (macro-step-input-ready-bldg-counts input))
  (define posture (worker-expand-plan-posture plan))
  (define w-star (worker-expand-plan-worker-target plan))
  (define s-safe (worker-expand-plan-army-safety-floor plan))
  (define ally-sup (worker-expand-plan-ally-army-supply plan))
  (define fp (macro-step-input-perception input))
  (define w-sym (race-worker-sym race))
  (define workers
    (max (+ (macro-step-input-mineral-harvesters input)
            (macro-step-input-gas-harvesters input))
         (count-equivalent-units (macro-step-input-unit-counts input) w-sym)))
  (define committed-this-step
    (for/sum ([r (in-list (ledger-committed-requests ledger))]
              #:when (eq? (ledger-request-id r) w-sym))
      (ledger-request-count r)))
  (define deficit (- w-star (+ workers committed-this-step)))

  (define-values (_hv34 _hv18 _hs34 home-under-attack?)
    (fp-home-threat-values fp))
  ;; P/T disjoint-TownHall pause ONLY during acute in-base survival deficit (< 100M & ally-sup < s-safe)
  (define pt-acute-pause?
    (and (not (eq? race 'Zerg))
         (or (eq? posture 'defend-worker-rush)
             (and home-under-attack?
                  (< (resource-ledger-avail-min ledger) WE-PT-SURVIVAL-MIN-CUTOFF)
                  (< ally-sup s-safe)))))

  (cond
    [(or (<= deficit 0)
         (eq? posture 'defend-worker-rush)
         pt-acute-pause?
         (and max-larva-quota (<= max-larva-quota 0)))
     0]
    [else
     (define w-node (lookup-sc2-tech-node w-sym))
     (define slot (resolve-producer-slot-for-node ledger w-sym))
     (define open-cnt0 (ledger-open-slot-count ledger slot))
     (define open-bare (ledger-open-slot-count ledger 'townhall-bare))
     (define r-bases (count-equivalent-structures rdy 'command-center))
     (define hold-bare-oc-slot?
       (and preserve-bare-for-oc?
            (eq? race 'Terran)
            (> open-bare 0)
            (> (- open-cnt0 open-bare) 0) ; physics: >= 1 Orbital already open to train SCV simultaneously
            (> (count-equivalent-structures rdy 'barracks) 0)
            (<= r-bases WE-ORBITAL-MAX-BASES)
            (>= (resource-ledger-avail-min ledger) 200))) ; physics: 200M funds 1 SCV + 150M Orbital morph simultaneously
     (define open-cnt (if hold-bare-oc-slot? (max 1 (sub1 open-cnt0)) open-cnt0))
     (define capped-open
       (if (and max-larva-quota (eq? slot 'larva))
           (min open-cnt max-larva-quota)
           open-cnt))
     (define batch (min deficit (max 0 capped-open)))
     (cond
       [(<= batch 0) 0]
       [else
        (define req
          (ledger-request w-sym
                          'worker-expand
                          tier
                          'train
                          (* batch (sc2-tech-node-min-cost w-node))
                          0
                          (* batch (sc2-tech-node-supply-cost w-node))
                          slot
                          (tech-node-slot-duration-sec w-node)
                          batch
                          #f
                          'worker-saturation))
        (define committed (ledger-try-commit! ledger req))
        (if committed (ledger-request-count committed) 0)])]))
