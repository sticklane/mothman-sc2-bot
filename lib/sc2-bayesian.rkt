#lang typed/racket/base

;; =============================================================================
;; `lib/sc2-bayesian.rkt`
;; Layer 0b Dedicated Typed Bayesian Inference, Log-Odds, Distribution Divergence,
;; & Fog-of-War Markov Diffusion Library.
;;
;; Single source of truth for all Bayesian inference in Mothman:
;;   - Prior <-> Odds <-> Log-Odds <-> Posterior transformations
;;   - Likelihood-ratio sequential Bayesian updating (`bayesian-posterior-from-likelihoods`)
;;   - Categorical / Dirichlet-smoothed branch normalization (`bayesian-categorical-posterior`)
;;   - Hellinger distribution distance (`hellinger-distance`)
;;   - Fog-of-War Markov-Bayesian sector diffusion (`fow-ghost-step-diffusion!`)
;;   - Signal-level bluff, feint, rush, hidden-expand, tech-switch & pad-camped evaluators
;; =============================================================================

(require racket/list
         racket/math
         "sc2-types.rkt")

(provide
 (struct-out bayesian-strategic-priors)
 DEFAULT-BAYESIAN-STRATEGIC-PRIORS
 prob->odds
 odds->prob
 prob->log-odds
 log-odds->prob
 bayesian-posterior-from-likelihoods
 bayesian-categorical-posterior
 hellinger-distance
 fow-ghost-step-diffusion!
 compute-bayesian-pad-camped-posterior
 compute-bayesian-enemy-turtle-posterior
 compute-bayesian-unwalled-opponent-posterior
 compute-bayesian-proxy-all-in-posterior
 compute-bayesian-multi-prong-window-posterior
 evaluate-bluff-posterior-from-signals
 evaluate-strategic-posteriors-from-signals)

;; -----------------------------------------------------------------------------
;; 1. Canonical Default Priors & Scalar Odds / Sigmoid Conversions
;; -----------------------------------------------------------------------------

(: DEFAULT-BAYESIAN-STRATEGIC-PRIORS bayesian-strategic-priors)
(define DEFAULT-BAYESIAN-STRATEGIC-PRIORS
  (bayesian-strategic-priors
   0.08
   0.08
   0.10
   0.12
   0.14
   0.15
   (ann (hasheq) (HashTable Symbol Float))))

(: prob->odds (->* (Real) (Real) Float))
(define (prob->odds p [eps 1e-4])
  (define cp (clamp-prob p eps))
  (/ cp (- 1.0 cp)))

(: odds->prob (->* (Real) (Real Real) Float))
(define (odds->prob o [min-p 0.0] [max-p 1.0])
  (define fo (->float o))
  (cond
    [(or (nan? fo) (<= fo 0.0)) (clamp-real min-p 0.0 1.0)]
    [(infinite? fo) (clamp-real max-p 0.0 1.0)]
    [else (clamp-real (/ fo (+ 1.0 fo)) min-p max-p)]))

(: prob->log-odds (->* (Real) (Real) Float))
(define (prob->log-odds p [eps 1e-4])
  (define o (prob->odds p eps))
  (define l (log o))
  (if (real? l) (->float l) 0.0))

(: log-odds->prob (->* (Real) (Real Real) Float))
(define (log-odds->prob lo [min-p 0.0] [max-p 1.0])
  (define clamped-lo (clamp-real lo -30.0 30.0))
  (define sig (/ 1.0 (+ 1.0 (exp (- clamped-lo)))))
  (clamp-real sig min-p max-p))

;; -----------------------------------------------------------------------------
;; 2. Likelihood-Ratio Updating & Categorical Normalization
;; -----------------------------------------------------------------------------

;; General Bayesian odds-ratio update over a list of `(cons evidence-active? likelihood-ratio)` pairs.
;; Takes a prior probability P(H) in (0, 1) and multiplies the prior odds P(H)/(1 - P(H))
;; by each active positive/negative likelihood ratio, returning the calibrated posterior in [0.01, 0.99].
(: bayesian-posterior-from-likelihoods
   (->* (Any (Listof Any))
        (#:any-evidence? Any #:max-prior Real)
        Float))
(define (bayesian-posterior-from-likelihoods raw-prior evidence-likelihood-pairs
                                             #:any-evidence? [any-evidence-override 'auto]
                                             #:max-prior [raw-max-prior 0.99])
  (define max-p (clamp-real raw-max-prior 0.01 0.99))
  (define prior (clamp-real (safe-real raw-prior 0.10) 0.01 max-p))
  (define active-lrs : (Listof Float)
    (for/fold ([acc : (Listof Float) '()])
              ([p (in-list evidence-likelihood-pairs)])
      (if (and (pair? p)
               (car p)
               (let ([lr (cdr p)])
                 (and (real? lr) (not (nan? lr)) (not (infinite? lr)) (> lr 0.0))))
          (let ([lr (cdr p)])
            (if (real? lr) (cons (->float lr) acc) acc))
          acc)))
  (define has-ev? : Boolean
    (if (eq? any-evidence-override 'auto)
        (not (null? active-lrs))
        (and any-evidence-override #t)))
  (if (not has-ev?)
      prior
      (let ([odds (for/fold ([o : Float (prob->odds prior 0.01)])
                            ([lr (in-list active-lrs)])
                    (* o lr))])
        (odds->prob odds 0.01 0.99))))

;; Normalizes a hash table or association list of `Symbol -> weight` into a proper
;; categorical posterior distribution whose weights sum to 1.0.
(: bayesian-categorical-posterior
   (->* (Any)
        (#:min-weight Real #:dirichlet-alpha Real)
        (HashTable Symbol Float)))
(define (bayesian-categorical-posterior raw-weights
                                        #:min-weight [raw-min-w 1e-6]
                                        #:dirichlet-alpha [raw-alpha 0.0])
  (define min-w (max 1e-9 (->float raw-min-w)))
  (define alpha (max 0.0 (->float raw-alpha)))
  (define entries : (Listof (Pair Symbol Float))
    (cond
      [(hash? raw-weights)
       (for/fold ([acc : (Listof (Pair Symbol Float)) '()])
                 ([(k v) (in-hash raw-weights)])
         (if (symbol? k)
             (let ([w (max min-w (+ alpha (safe-finite-real v 0.0)))])
               (cons (cons k w) acc))
             acc))]
      [(list? raw-weights)
       (for/fold ([acc : (Listof (Pair Symbol Float)) '()])
                 ([p (in-list raw-weights)])
         (if (and (pair? p) (symbol? (car p)))
             (let ([k (car p)]
                   [w (max min-w (+ alpha (safe-finite-real (cdr p) 0.0)))])
               (cons (cons k w) acc))
             acc))]
      [else '()]))
  (define total-w : Float
    (max 1e-9
         (for/fold ([s : Float 0.0]) ([e (in-list entries)])
           (+ s (cdr e)))))
  (for/hasheq : (Immutable-HashTable Symbol Float) ([e (in-list entries)])
    (values (car e) (/ (cdr e) total-w))))

;; -----------------------------------------------------------------------------
;; 3. Distribution Divergence & Fog-of-War Markov Diffusion
;; -----------------------------------------------------------------------------

;; Hellinger distance between two discrete probability distributions P and Q in [0.0, 1.0].
(: hellinger-distance (-> (Listof Real) (Listof Real) Float))
(define (hellinger-distance dist-p dist-q)
  (define sum-sq : Float
    (for/fold ([s : Float 0.0])
              ([p (in-list dist-p)]
               [q (in-list dist-q)])
      (define sp (sqrt (max 0.0 (->float p))))
      (define sq (sqrt (max 0.0 (->float q))))
      (define d (- (if (real? sp) (->float sp) 0.0)
                   (if (real? sq) (->float sq) 0.0)))
      (+ s (* d d))))
  (define root-s (sqrt (max 0.0 sum-sq)))
  (define root-2 (sqrt 2.0))
  (clamp-real (/ (if (real? root-s) (->float root-s) 0.0)
                 (if (real? root-2) (->float root-2) 1.4142135623730951))
              0.0
              1.0))

;; Fog-of-War Markov Ghost Diffusion over coarse sector grid (e.g. 8x8 = 64 cells).
;; Conserves probability mass = 1.0, collapsing observed visible empty sectors to 0.
(: fow-ghost-step-diffusion! (->* ((Vectorof Float) (Listof Any)) (Real) (Vectorof Float)))
(define (fow-ghost-step-diffusion! belief-vec visible-cells [raw-alpha 0.20])
  (define n (vector-length belief-vec))
  (define alpha (clamp-real raw-alpha 0.0 1.0))
  (when (> n 0)
    (define next-vec : (Vectorof Float) (make-vector n 0.0))
    (for ([i (in-range n)])
      (define cur (vector-ref belief-vec i))
      (define left (vector-ref belief-vec (modulo (sub1 i) n)))
      (define right (vector-ref belief-vec (modulo (add1 i) n)))
      (define diffused (+ (* (- 1.0 alpha) cur)
                          (* (* 0.5 alpha) (+ left right))))
      (vector-set! next-vec i diffused))
    ;; Zero out sectors currently visible with no enemies
    (for ([vis-idx (in-list visible-cells)])
      (when (and (exact-integer? vis-idx) (>= vis-idx 0) (< vis-idx n))
        (vector-set! next-vec vis-idx 0.0)))
    ;; Re-normalize to sum = 1.0
    (define total : Float
      (for/fold ([s : Float 0.0]) ([v (in-vector next-vec)]) (+ s v)))
    (if (> total 1e-9)
        (for ([i (in-range n)])
          (vector-set! belief-vec i (/ (vector-ref next-vec i) total)))
        (let ([unif (/ 1.0 (->float n))])
          (for ([i (in-range n)])
            (vector-set! belief-vec i unif)))))
  belief-vec)

;; -----------------------------------------------------------------------------
;; 4. Strategic Signal Posterior Evaluators
;; -----------------------------------------------------------------------------

;; Computes calibrated Bayesian posterior P(pad-camped | observations, rush-posterior) in [0.01, 0.99].
(: compute-bayesian-pad-camped-posterior
   (->* ()
        (#:camp-building-observed? Any
         #:enemy-combat-count Any
         #:ally-defender-count Any
         #:total-ally-combat-count Any
         #:live-obs? Any
         #:dist-to-our-base Any
         #:dist-to-enemy-base Any
         #:rush-posterior Any
         #:prior Any)
        Float))
(define (compute-bayesian-pad-camped-posterior
         #:camp-building-observed? [camp-bldg? #f]
         #:enemy-combat-count [raw-enemy-cnt 0]
         #:ally-defender-count [raw-ally-near-cnt 0]
         #:total-ally-combat-count [raw-total-ally-cnt 0]
         #:live-obs? [live-obs? #f]
         #:dist-to-our-base [raw-dist-base 30.0]
         #:dist-to-enemy-base [raw-dist-enemy 90.0]
         #:rush-posterior [raw-rush-post 0.12]
         #:prior [raw-prior 0.12])
  (define enemy-cnt (max 0 (safe-exact-int raw-enemy-cnt 0)))
  (define ally-near-cnt (max 0 (safe-exact-int raw-ally-near-cnt 0)))
  (define total-ally-cnt (max 0 (safe-exact-int raw-total-ally-cnt 0)))
  (define dist-base (max 1.0 (safe-real raw-dist-base 30.0)))
  (define dist-enemy (max 1.0 (safe-real raw-dist-enemy 90.0)))
  (define rush-post (clamp-real (safe-real raw-rush-post 0.12) 0.01 0.99))
  (define multi-enemy-lr : Float
    (if (>= enemy-cnt 2)
        (* 14.0 (->float (expt 1.5 (min 4 (- enemy-cnt 2)))))
        1.0))
  (bayesian-posterior-from-likelihoods
   raw-prior
   (list
    ;; 1. Hard observation: enemy static defense or townhall structure on pad
    (cons (and camp-bldg? #t) 25.0)
    ;; 2. Hard observation: >= 2 enemy combat units camping the pad radius
    (cons (>= enemy-cnt 2) multi-enemy-lr)
    ;; 3. Hard observation: 1 enemy combat unit on pad in live game with no local escort
    (cons (and live-obs?
               (= enemy-cnt 1)
               (< ally-near-cnt enemy-cnt)
               (<= total-ally-cnt 2))
          11.0)
    ;; 4. Hard observation: 1 enemy combat unit on pad when defenders ARE available (contested/transient)
    (cons (and (= enemy-cnt 1)
               (not (and live-obs?
                         (< ally-near-cnt enemy-cnt)
                         (<= total-ally-cnt 2))))
          2.0)
    ;; 5. Strategic & spatial coupling: pad is on enemy side of map while opponent rush posterior is high
    (cons (and live-obs? (< dist-enemy dist-base) (>= rush-post 0.55) (>= enemy-cnt 1))
          1.8)
    ;; 6. Negative evidence: no enemy building or combat unit observed and friendly defenders control the area
    (cons (and (not camp-bldg?) (= enemy-cnt 0) (>= ally-near-cnt 1))
          0.20))))

;; L86 Track 1: Computes calibrated Bayesian posterior P(enemy-turtle-fortress | E) in [0.01, 0.99]
;; from static ground defense, Planetary Fortresses, AA turret/spore walls, burrowed mines/lurkers,
;; and siege-zone units. Strictly separate from `compute-bayesian-pad-camped-posterior`.
(: compute-bayesian-enemy-turtle-posterior
   (->* ()
        (#:static-ground-count Any
         #:pf-count Any
         #:static-aa-count Any
         #:burrow-mine-count Any
         #:siege-zone-count Any
         #:enemy-bases Any
         #:frame Any
         #:rush-posterior Any
         #:prior Any)
        Float))
(define (compute-bayesian-enemy-turtle-posterior
         #:static-ground-count [raw-static-ground 0]
         #:pf-count [raw-pf-cnt 0]
         #:static-aa-count [raw-static-aa 0]
         #:burrow-mine-count [raw-burrow-mine 0]
         #:siege-zone-count [raw-siege-zone 0]
         #:enemy-bases [raw-enemy-bases 1]
         #:frame [raw-frame 0]
         #:rush-posterior [raw-rush-post 0.12]
         #:prior [raw-prior 0.06])
  (define static-ground (max 0 (safe-exact-int raw-static-ground 0)))
  (define pf-cnt (max 0 (safe-exact-int raw-pf-cnt 0)))
  (define static-aa (max 0 (safe-exact-int raw-static-aa 0)))
  (define burrow-mine (max 0 (safe-exact-int raw-burrow-mine 0)))
  (define siege-zone (max 0 (safe-exact-int raw-siege-zone 0)))
  (define enemy-bases (max 1 (safe-exact-int raw-enemy-bases 1)))
  (define frame (max 0 (safe-exact-int raw-frame 0)))
  (define rush-post (clamp-real (safe-real raw-rush-post 0.12) 0.01 0.99))
  ;; L86B: Gate turtle posterior on `frame >= 6720` (`5:00`) so early defensive Spines/Bunkers
  ;; before 5:00 never prematurely trigger midgame turtle/siege macro.
  (if (< frame 6720)
      (clamp-real (* 0.45 (clamp-real (safe-real raw-prior 0.06) 0.01 0.45)) 0.01 0.06)
      ;; L86C: De-sensitized static-ground & siege-zone LRs so normal 2-3 Spines/Bunkers/Batteries
      ;; or 3-4 Bio-Tank Tanks stay < 0.25, while genuine fortresses (>= 4 static-ground, >= 1 PF,
      ;; >= 6 AA static, >= 6 siege-zone, >= 4 burrow-mine, or >= 2 static + >= 4 siege-zone) hit >= 0.45!
      (bayesian-posterior-from-likelihoods
       raw-prior
       (list
        (cons (and (>= static-ground 2) (< static-ground 4) (= pf-cnt 0)) 2.0)
        (cons (or (>= static-ground 4) (>= pf-cnt 1)) 13.0)
        (cons (or (>= static-ground 6) (>= pf-cnt 2)) 4.2)
        (cons (and (>= static-aa 4) (< static-aa 6)) 9.0)
        (cons (>= static-aa 6) 15.0)
        (cons (or (>= siege-zone 6)
                  (and (>= siege-zone 4)
                       (or (>= static-ground 2)
                           (>= pf-cnt 1)
                           (>= burrow-mine 4))))
              14.0)
        (cons (>= siege-zone 8) 4.5)
        (cons (>= burrow-mine 4) 2.8)
        (cons (and (>= enemy-bases 4)
                   (>= frame 8064)
                   (or (>= static-ground 2) (>= siege-zone 4) (>= pf-cnt 1)))
              2.4)
        ;; Negative evidence: zero false turtle during active early rushes with no static defense
        (cons (and (>= rush-post 0.65)
                   (= static-ground 0)
                   (= pf-cnt 0)
                   (< siege-zone 2))
              0.25)
        ;; Zero evidence: stays cleanly ~0.03 in non-turtle games
        (cons (and (= static-ground 0)
                   (= pf-cnt 0)
                   (< static-aa 3)
                   (< siege-zone 2))
              0.45)))))

;; Signal-level Bayesian bluff posterior P(bluff | E), decoupled from perception struct types.
(: evaluate-bluff-posterior-from-signals
   (->* ()
        (#:prior Real
         #:fake-build-count Integer
         #:res-cancel-status Symbol
         #:research-under-attack? Boolean
         #:combat-hallucination-bait? Boolean
         #:explicit-idle-bluff-count Integer
         #:active-research-count Integer
         #:preview-count Integer
         #:has-confirming-evidence? Boolean
         #:has-candidate-tech-branch? Boolean
         #:remaining-gas Real
         #:enemy-scouted-us? Boolean)
        Float))
(define (evaluate-bluff-posterior-from-signals
         #:prior [raw-prior 0.08]
         #:fake-build-count [fake-build-cnt 0]
         #:res-cancel-status [res-cancel-status 'none]
         #:research-under-attack? [res-under-atk? #f]
         #:combat-hallucination-bait? [combat-hallucination-bait? #f]
         #:explicit-idle-bluff-count [idle-bluff-cnt 0]
         #:active-research-count [active-res-cnt 0]
         #:preview-count [preview-cnt 0]
         #:has-confirming-evidence? [has-confirming-evidence? #f]
         #:has-candidate-tech-branch? [has-candidate-tech-branch? #f]
         #:remaining-gas [raw-rem-gas 0.0]
         #:enemy-scouted-us? [eff-scouted-us? #f])
  (define prior (clamp-real raw-prior 0.01 0.45))
  (define rem-gas (->float raw-rem-gas))
  (define any-evidence? : Boolean
    (or (> fake-build-cnt 0)
        (not (eq? res-cancel-status 'none))
        combat-hallucination-bait?
        (> idle-bluff-cnt 0)
        has-candidate-tech-branch?
        has-confirming-evidence?
        (> rem-gas 0.0)
        res-under-atk?))
  (define idle-or-branch-lr : (Option Float)
    (cond
      [(and (> idle-bluff-cnt 0)
            (not has-confirming-evidence?)
            (>= rem-gas 225.0))
       (if eff-scouted-us? 16.5 15.2)]
      [(and has-candidate-tech-branch?
            (not has-confirming-evidence?)
            (>= rem-gas 320.0))
       14.8]
      [(and has-candidate-tech-branch?
            (not has-confirming-evidence?)
            (>= rem-gas 225.0))
       2.5]
      [else #f]))
  (bayesian-posterior-from-likelihoods
   prior
   #:any-evidence? any-evidence?
   #:max-prior 0.45
   (list
    ;; Positive likelihood ratios (bluff / feint indicators)
    (cons (and any-evidence? (not res-under-atk?) (> fake-build-cnt 0))
          18.0)
    (cons (and any-evidence? (not res-under-atk?) (eq? res-cancel-status 'fake-research-bluff-canceled))
          15.0)
    (cons (and any-evidence? (not res-under-atk?) combat-hallucination-bait? (not has-confirming-evidence?))
          15.0)
    (cons (and any-evidence? (not res-under-atk?) idle-or-branch-lr)
          (or idle-or-branch-lr 1.0))
    ;; Negative likelihood ratios (confirming real commitment)
    (cons (and any-evidence? (> active-res-cnt 0))
          0.08)
    (cons (and any-evidence?
               (or (> preview-cnt 0)
                   (and has-confirming-evidence?
                        (= fake-build-cnt 0)
                        (not (eq? res-cancel-status 'fake-research-bluff-canceled)))))
          0.10)
    (cons (and any-evidence?
               (or res-under-atk?
                   (eq? res-cancel-status 'emergency-research-canceled-under-attack)
                   (eq? res-cancel-status 'research-forced-cancel-under-attack)))
          0.12))))

;; Signal-level Bayesian Strategic Priors & Posteriors evaluator across
;; bluff, feint, rush, hidden expansion, tech switch, and branch posteriors.
(: evaluate-strategic-posteriors-from-signals
   (->* (#:bluff-prior Real
         #:bluff-posterior Real
         #:frame Integer
         #:combat-count Integer
         #:unaccounted-minerals Real
         #:unaccounted-gas Real
         #:dark-matter-hypothesis Symbol
         #:predicted-enemy-bases Integer
         #:feint-or-poke-detected? Boolean
         #:proxy-or-rush-detected? Boolean
         #:branch-posteriors (HashTable Symbol Float))
        (#:proxy-all-in-posterior (Option Real)
         #:confirmed-enemy-bases Any
         #:own-bases Any
         #:stale-ring-pads Any
         #:unscouted-exp-ambiguity? Any)
        bayesian-strategic-priors))
(define (evaluate-strategic-posteriors-from-signals
         #:bluff-prior raw-bluff-prior
         #:bluff-posterior raw-bluff-post
         #:frame frame
         #:combat-count combat-cnt
         #:unaccounted-minerals rem-min
         #:unaccounted-gas rem-gas
         #:dark-matter-hypothesis dm-hyp
         #:predicted-enemy-bases pred-bases
         #:feint-or-poke-detected? feint-detected?
         #:proxy-or-rush-detected? proxy-rush?
         #:branch-posteriors branch-posteriors
         #:proxy-all-in-posterior [raw-proxy-post #f]
         #:confirmed-enemy-bases [raw-conf-eb 0]
         #:own-bases [raw-own-b 1]
         #:stale-ring-pads [raw-stale-pads 0]
         #:unscouted-exp-ambiguity? [raw-unscouted-amb? #f])
  (define bluff-prior (clamp-real raw-bluff-prior 0.01 0.45))
  (define bluff-post (clamp-real raw-bluff-post 0.01 0.99))
  (define proxy-post-val : (Option Float)
    (and (real? raw-proxy-post) (clamp-real raw-proxy-post 0.0 0.99)))
  (define conf-eb (max 0 (safe-exact-int raw-conf-eb 0)))
  (define own-b (max 1 (safe-exact-int raw-own-b 1)))
  (define stale-pads (max 0 (safe-exact-int raw-stale-pads 0)))
  (define unscouted-amb? (and raw-unscouted-amb? #t))
  (define feint-post
    (bayesian-posterior-from-likelihoods
     0.10
     #:any-evidence? #t
     (list
      (cons feint-detected? 8.5)
      (cons (and (>= combat-cnt 1) (<= combat-cnt 3) (>= rem-gas 180.0)) 3.2)
      (cons (>= bluff-post 0.55) 2.5))))
  (define rush-post-base
    (bayesian-posterior-from-likelihoods
     0.12
     #:any-evidence? #t
     (list
      (cons proxy-rush? 12.0)
      (cons (eq? dm-hyp 'proxy-production-or-all-in) 6.0)
      (cons (and (<= frame 2688) (>= combat-cnt 4)) 4.0)
      (cons (and proxy-post-val (>= proxy-post-val 0.55)) 6.5)
      (cons (and proxy-post-val (>= proxy-post-val 0.75)) 2.5)
      (cons (>= pred-bases 3) 0.15))))
  (define rush-post : Float
    (if (and proxy-post-val (>= proxy-post-val 0.50) (<= frame 7392))
        (max rush-post-base (min 0.95 proxy-post-val))
        rush-post-base))
  (define hidden-expand-post
    (bayesian-posterior-from-likelihoods
     0.14
     #:any-evidence? #t
     (list
      (cons (eq? dm-hyp 'hidden-expansion-or-macro-boom) 7.5)
      (cons (and (>= rem-min 400.0) (<= combat-cnt 3)) 3.5)
      ;; L86B Track 1: Keep strong `5.5x`/`2.8x` strictly on confirmed enemy base leads,
      ;; and apply only a single mild `1.8x` stale-pad ambiguity LR at `8:30+` (`11424f`)
      ;; when <= 2 bases confirmed, >= 6 pads stale, >= 400 unaccounted minerals, <= 4 combat,
      ;; and rush < 0.45 (eliminating 6:00 early false-positive hexp over-triggers).
      (cons (and (>= frame 7392) (>= conf-eb 3) (>= conf-eb (+ own-b 1)) (< rush-post 0.50)) 5.5)
      (cons (and (>= frame 7392) (>= conf-eb (+ own-b 2)) (< rush-post 0.50)) 2.8)
      (cons (and (>= frame 11424)
                 (<= conf-eb 2)
                 (>= stale-pads 6)
                 (>= rem-min 400.0)
                 (<= combat-cnt 4)
                 (< rush-post 0.45))
            1.8)
      (cons (>= rush-post 0.60) 0.20))))
  (define tech-switch-post
    (bayesian-posterior-from-likelihoods
     0.15
     #:any-evidence? #t
     (list
      (cons (eq? dm-hyp 'hidden-air-or-cloak-tech-switch) 6.5)
      (cons (>= rem-gas 200.0) 2.8)
      (cons (>= bluff-post 0.55) 3.5))))
  (bayesian-strategic-priors
   bluff-prior
   bluff-post
   feint-post
   rush-post
   hidden-expand-post
   tech-switch-post
   branch-posteriors))

;; Computes P(opponent front ramp/natural is unwalled or open | E) in [0.01, 0.99],
;; enabling probabilistic punish/flood gates without brittle hard-coded thresholds.
(: compute-bayesian-unwalled-opponent-posterior
   (->* ()
        (#:prior Any
         #:wall-structure-count Any
         #:lowered-depot-count Any
         #:door-gap-units Any
         #:scouted-choke? Any
         #:enemy-race Any
         #:frame Any
         #:static-defense-count Any)
        Float))
(define (compute-bayesian-unwalled-opponent-posterior
         #:prior [raw-prior 0.25]
         #:wall-structure-count [raw-wall-cnt 0]
         #:lowered-depot-count [raw-lowered-cnt 0]
         #:door-gap-units [raw-gap 0]
         #:scouted-choke? [scouted-choke? #f]
         #:enemy-race [enemy-race 'Unknown]
         #:frame [raw-frame 0]
         #:static-defense-count [raw-static-cnt 0])
  (define wall-cnt (max 0 (safe-exact-int raw-wall-cnt 0)))
  (define lowered-cnt (max 0 (safe-exact-int raw-lowered-cnt 0)))
  (define gap-units (max 0 (safe-exact-int raw-gap 0)))
  (define frame (max 0 (safe-exact-int raw-frame 0)))
  (define static-cnt (max 0 (safe-exact-int raw-static-cnt 0)))
  (define scouted? (and scouted-choke? #t))
  (define zerg-race? (memq enemy-race '(Zerg zerg ZERG)))
  (bayesian-posterior-from-likelihoods
   raw-prior
   (list
    (cons (and scouted? (= wall-cnt 0) (>= frame 1568)) (if zerg-race? 4.0 12.0))
    (cons (and scouted? (= wall-cnt 1) (= lowered-cnt 0) (>= frame 1568)) 5.5)
    (cons (> lowered-cnt 0) 9.0)
    (cons (> gap-units 0) 4.0)
    (cons (and (not scouted?) (< frame 1568)) 0.45)
    (cons (and (>= wall-cnt 2) (= lowered-cnt 0) (= gap-units 0)) 0.06)
    (cons (>= static-cnt 1) 0.35))))

;; Computes P(enemy is executing an off-path proxy all-in or 1-base tech rush | E) in [0.01, 0.99].
(: compute-bayesian-proxy-all-in-posterior
   (->* ()
        (#:prior Any
         #:home-production-count Any
         #:expected-home-production Any
         #:enemy-natural-taken? Any
         #:enemy-natural-verified-empty? Any
         #:scouted-enemy-main? Any
         #:enemy-gas-count Any
         #:frame Any
         #:proxy-bldg-spotted? Any
         #:early-enemy-combat-count Any
         #:enemy-worker-deficit? Any
         #:home-tech-count Any
         #:early-pool-spotted? Any
         #:enemy-race Any)
        Float))
(define (compute-bayesian-proxy-all-in-posterior
         #:prior [raw-prior 0.10]
         #:home-production-count [raw-home-prod 1]
         #:expected-home-production [raw-exp-prod 1]
         #:enemy-natural-taken? [nat-taken? #f]
         #:enemy-natural-verified-empty? [nat-empty? #f]
         #:scouted-enemy-main? [scouted-main? #f]
         #:enemy-gas-count [raw-gas-cnt 1]
         #:frame [raw-frame 2400]
         #:proxy-bldg-spotted? [proxy-spotted? #f]
         #:early-enemy-combat-count [raw-early-combat 0]
         #:enemy-worker-deficit? [worker-deficit? #f]
         #:home-tech-count [raw-home-tech #f]
         #:early-pool-spotted? [early-pool-spotted? #f]
         #:enemy-race [raw-enemy-race 'Unknown])
  (void raw-enemy-race)
  (define home-prod (max 0 (safe-exact-int raw-home-prod 1)))
  (define exp-prod (max 0 (safe-exact-int raw-exp-prod 1)))
  (define gas-cnt (max 0 (safe-exact-int raw-gas-cnt 1)))
  (define frame (max 0 (safe-exact-int raw-frame 2400)))
  (define early-combat (max 0 (safe-exact-int raw-early-combat 0)))
  (define scouted? (and scouted-main? #t))
  (define nat? (and nat-taken? #t))
  (define has-home-tech? (real? raw-home-tech))
  (define home-tech (if has-home-tech? (max 0 (safe-exact-int raw-home-tech 0)) 0))
  (define early-pool? (and early-pool-spotted? #t))
  (define enemy-is-terran? (not (not (memq raw-enemy-race '(Terran terran TERRAN)))))
  (define enemy-is-protoss? (not (not (memq raw-enemy-race '(Protoss protoss PROTOSS)))))
  (define enemy-is-zerg? (not (not (memq raw-enemy-race '(Zerg zerg ZERG)))))
  ;; L85C: Tightened 1-base double-gas & missing-main-prod gates:
  ;; - Terran: `>= 145s` (`3248f`) for 1-base 2-gas so normal 1-Rax FE never false-fires `< 145s`.
  ;; - Protoss: `>= 2:40` (`3584f`), OR `>= 2:00` (`2688f`) ONLY when `scouted-enemy-main?` AND
  ;;   `home-tech-count == 0` AND `home-prod-count <= 1` (catches Proxy Stargate @ 2:15 while
  ;;   normal 2-Gate 2-Gas PvP macro openings never false-fire!).
  ;; - Missing main production (`home-prod == 0`, non-Zerg): `>= 100s` (`2240f`).
  (define one-base-double-gas?
    (and (not nat?)
         (>= gas-cnt 2)
         (<= frame 6384)
         (cond
           [enemy-is-terran? (>= frame 3248)]
           [enemy-is-protoss?
            (or (>= frame 3584)
                (and (>= frame 2688)
                     scouted?
                     has-home-tech?
                     (= home-tech 0)
                     (<= home-prod 1)))]
           [else (>= frame 2688)])))
  ;; pro-data: 171 of 180 one-Gate, two-gas PvT openings already had
  ;; a second Nexus started by 2:00. Without a fresh look at the natural,
  ;; count the gas and missing tech together once, using the stronger cue.
  (define gas-only?
    (and one-base-double-gas? scouted?
         ;; pro-data: 98/99 matched 2024 TvT training sides with one home
         ;; Barracks, two gas and no expansion at 2:00 started a CC by 4:00.
         ;; A remembered Barracks alone cannot confirm a missing Factory.
         (or (and enemy-is-protoss? (<= 1 home-prod 2))
             (and enemy-is-terran? (= home-prod 1) has-home-tech? (= home-tech 0)))
         (not nat-empty?) (not proxy-spotted?) (not worker-deficit?)
         (< early-combat 2))) ; pro-data: same early combat threshold as below
  (define missing-tech? (and scouted? one-base-double-gas? has-home-tech? (= home-tech 0)))
  (define missing-all-main-prod?
    (and scouted?
         (= home-prod 0)
         (not nat?)
         (not enemy-is-zerg?)
         (>= frame 2240)
         (<= frame 6384)))
  (bayesian-posterior-from-likelihoods
   raw-prior
   (list
    (cons (and proxy-spotted? #t) 25.0)
    ;; L85C: Missing main production ONLY when literally 0 main prod at >= 100s (`2240f`)
    ;; (never fires `9.5x` on normal 1-Rax FE / 1-Gate FE with `home-prod = 1` & `gas <= 1`!).
    (cons missing-all-main-prod? 9.5)
    (cons (and missing-all-main-prod? (>= frame 2240)) 6.5)
    (cons (and scouted? (< home-prod exp-prod) (not nat?) (not enemy-is-zerg?)
               (or (= home-prod 0) (and one-base-double-gas? (not gas-only?)))
               (>= frame 2240)) ; pro-data: check missing production from 1:40
          2.2)
    (cons (and scouted? (>= gas-cnt 2) (= home-prod 0) (>= frame 2240)) 3.2)
    ;; L85 Gap B: 1-base 2-gas missing main tech (off-path Proxy Stargate/Robo/Factory)
    (cons missing-tech? 8.5)
    ;; L85 Gap B/C: 1-base 2-gas heavy tech push (e.g., 1-base Cyclone / 2-gas all-in)
    (cons (and scouted? one-base-double-gas? (not (and gas-only? missing-tech?))) 6.5)
    (cons (and scouted? one-base-double-gas? (not gas-only?)) 2.4)
    ;; L85B Gap A/B: Early Spawning Pool (12-pool / 13-12 / 19d / 26d bust) stays elevated
    ;; through `<= 4500f` even after Zerg drops a late `91s` follow-up natural Hatchery!
    (cons (and early-pool? (<= frame 4500)) 8.0)
    (cons (and early-pool? (not nat?) (<= frame 3600)) 2.2)
    (cons (and early-pool? nat? (<= frame 4500)) 1.8)
    (cons (and worker-deficit? #t) 2.4)
    (cons (and (>= early-combat 2) (<= frame 3600)) 3.5)
    (cons (and nat? (not (and early-pool? (<= frame 4500)))) 0.15)
    ;; L85 Gap B: Disable `0.18x` multi-production macro discount when enemy is 1-base 2-gas
    (cons (and scouted? (not one-base-double-gas?) (>= home-prod (+ exp-prod 1))) 0.18))))

;; Computes P(multi-prong harass / runby / drop window is favorable | E) in [0.01, 0.99].
(: compute-bayesian-multi-prong-window-posterior
   (->* ()
        (#:prior Any
         #:enemy-army-dist-from-home Any
         #:enemy-unwalled? Any
         #:active-air-harass? Any
         #:unprotected-mineral-lines Any
         #:unused-harass-supply-ready? Any
         #:under-heavy-home-attack? Any
         #:enemy-static-defense-count Any
         #:opponent-attention-load Any)
        Float))
(define (compute-bayesian-multi-prong-window-posterior
         #:prior [raw-prior 0.18]
         #:enemy-army-dist-from-home [raw-enemy-dist 10.0]
         #:enemy-unwalled? [enemy-unwalled? #f]
         #:active-air-harass? [active-air-harass? #f]
         #:unprotected-mineral-lines [raw-unprot-bases 0]
         #:unused-harass-supply-ready? [harass-ready? #f]
         #:under-heavy-home-attack? [under-home-atk? #f]
         #:enemy-static-defense-count [raw-enemy-static 0]
         #:opponent-attention-load [raw-attn-load 0.0])
  (define enemy-dist (max 0.0 (safe-real raw-enemy-dist 10.0)))
  (define unprot-bases (max 0 (safe-exact-int raw-unprot-bases 0)))
  (define enemy-static (max 0 (safe-exact-int raw-enemy-static 0)))
  (define attn-load (clamp-real (safe-real raw-attn-load 0.0) 0.0 1.0))
  (define unwalled? (and enemy-unwalled? #t))
  (define air-harass? (and active-air-harass? #t))
  (bayesian-posterior-from-likelihoods
   raw-prior
   (list
    (cons (>= enemy-dist 22.0) 6.0)
    (cons unwalled? 4.5)
    (cons air-harass? 3.8)
    (cons (>= unprot-bases 1) (* 2.5 (->float (min 3 unprot-bases))))
    (cons (>= attn-load 0.5) 2.2)
    (cons (and harass-ready? #t) 1.6)
    (cons (and under-home-atk? #t) 0.25)
    (cons (>= enemy-static 3) 0.30)
    (cons (and (< enemy-dist 14.0) (not unwalled?) (not air-harass?)) 0.35))))
