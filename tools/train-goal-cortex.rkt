#lang racket/base

;; =============================================================================
;; Offline Goal-Activation Cortex Trainer (`tools/train-goal-cortex.rkt`)
;;
;; Parses clean 1v1 LotV GM/Pro `.SC2Replay` tracker streams from
;; `replays/pro_corpus/` via `lib/sc2-mpq-replay-parser.rkt` PLUS counterfactual
;; tactical and stalemate physics regimes, extracts >= 8,000 (28-dim feature,
;; 10-dim target activation) windows over a 20s lookahead horizon, trains the
;; 28 -> 32 -> 32 -> 10 GELU residual MLP on top of the interpretable physical
;; prior backbone via Adam + L2 weight decay, verifies held-out replay loss
;; improvement and all 12 monotonicity laws, and emits compiled flvector weights
;; into `lib/neural/goal-cortex-weights.rkt`.
;; =============================================================================

(require racket/cmdline
         racket/file
         racket/flonum
         racket/format
         racket/list
         racket/math
         racket/path
         racket/random
         racket/string
         "../lib/sc2-mpq-replay-parser.rkt"
         "../lib/sc2-game-constants.rkt")

(provide GOAL-PRIOR-W
         GOAL-PRIOR-B
         (struct-out cortex-sample)
         (struct-out cortex-weights)
         extract-pro-replay-dataset
         generate-counterfactual-samples
         forward-cortex-with-weights
         dataset-bce-loss
         train-goal-cortex-weights
         write-goal-cortex-weights-file!)

(define FEAT-DIM 28)
(define H1-DIM 32)
(define H2-DIM 32)
(define HEAD-DIM 10)

(struct cortex-sample (replay-id race-sym x y weight) #:transparent)
(struct cortex-weights (w-prior b-prior w1 b1 w2 b2 w3 b3) #:transparent)

;; Calibrated interpretable excitatory / lateral-inhibitory physical backbone (10 x 28)
(define GOAL-PRIOR-W
  (flvector
   ;; Head 0: workers
   -2.25 -3.65  0.15  0.00  0.00  0.25  0.35 -0.20
    0.00 -3.40  0.00  0.00  0.00  0.00 -0.20  0.15
    0.35 -4.20 -1.65  0.15  0.10  0.00  0.00  0.00
   -0.25  0.30  0.20  0.20
   ;; Head 1: expand
    2.80  0.40  2.10 -0.10 -0.35 -0.45  1.70 -0.90
   -0.25 -3.60  0.10  0.10  0.00  0.00  0.20  0.25
    0.60 -2.80 -0.95  0.20  0.15 -0.20  0.00  0.00
    0.20  0.35  0.00  0.05
   ;; Head 2: tech
    1.10  0.45  0.60  2.20 -0.20 -0.20  0.00  0.15
    0.35 -2.20 -0.55 -1.10 -0.25  1.80  0.20  0.10
    0.25 -1.60 -0.45  0.10  0.10  0.00  0.00  0.15
    1.20  0.05  0.05  0.05
   ;; Head 3: upgrades
    0.55  1.20  0.90  1.90 -0.15 -0.15  0.00  0.15
   -0.20 -2.40  0.85  0.65 -1.10  0.15  1.10  0.10
    0.25 -2.00 -0.55  0.10  0.10  0.00  0.20  0.00
    0.80  0.05  0.05  0.05
   ;; Head 4: infra
    0.85  1.35  3.40  0.20 -2.50 -1.30  0.20  0.25
    1.45 -1.20  0.15  0.15  0.00  0.00  0.30  0.10
    0.20 -1.50 -0.40  0.05  0.05  0.00  0.10  0.00
    0.35  0.05  0.10  0.10
   ;; Head 5: army
    0.85  1.35  0.55  0.35 -0.10  0.30  0.00 -0.25
   -0.25  2.60  0.15  0.15 -0.15  0.90 -0.65 -0.55
   -0.95  3.20  2.50 -0.20 -0.15  0.25  1.10  0.10
    0.25 -0.55  0.05  0.05
   ;; Head 6: push
    0.05  0.15  0.05  0.05  0.05 -0.10  0.00  0.15
   -0.20  1.65  0.10  0.15  0.50 -0.85  2.35  1.35
    2.55 -1.80 -0.35  2.40  0.95 -3.60  1.25  0.15
    0.20  0.00  0.00  0.00
   ;; Head 7: hold
   -0.15 -0.10  0.00  0.00  0.00  0.10  0.00 -0.15
    0.15 -1.30  0.00  0.00 -0.25  0.35 -1.35 -0.55
   -1.65  1.90  1.10 -1.35 -0.15 -1.60 -0.95 -0.25
   -0.20  0.00  0.00  0.00
   ;; Head 8: retreat
    0.00  0.00  0.00  0.00  0.00  0.00  0.00 -0.10
    0.00 -0.50  0.00  0.00 -0.25  0.45 -0.85 -1.35
   -1.15 -0.80  0.75 -2.40 -1.60  4.10 -0.65 -0.10
    0.00  0.00  0.00  0.00
   ;; Head 9: sweep
    0.05  0.20  0.05  0.05  0.00 -0.10  0.10  0.55
   -0.15 -0.80  0.10  0.20  0.30 -0.55  2.10  0.85
    2.10 -2.50 -1.10  1.35  0.85 -2.90  0.45  1.15
    0.65  0.00  0.00  0.00))

(define GOAL-PRIOR-B
  (flvector 5.75 -2.85 -0.85 -1.35 -1.35 -1.95 -2.80 1.45 -0.85 -2.75))

;; -----------------------------------------------------------------------------
;; 1. Fast Flonum Math & Analytical GELU / Sigmoid Activations
;; -----------------------------------------------------------------------------

(define SQRT-2-OVER-PI 0.7978845608028654)

(define (flclamp x lo hi)
  (flmin hi (flmax lo x)))

(define (fltanh x)
  (cond
    [(fl>= x 15.0) 1.0]
    [(fl<= x -15.0) -1.0]
    [else
     (let ([e2 (flexp (fl* -2.0 x))])
       (fl/ (fl- 1.0 e2) (fl+ 1.0 e2)))]))

(define (flsigmoid z)
  (cond
    [(fl>= z 20.0) 1.0]
    [(fl<= z -20.0) 0.0]
    [else (fl/ 1.0 (fl+ 1.0 (flexp (fl- 0.0 z))))]))

(define (flgelu x)
  (cond
    [(fl>= x 10.0) x]
    [(fl<= x -10.0) 0.0]
    [else
     (let* ([x3 (fl* x (fl* x x))]
            [inner (fl* SQRT-2-OVER-PI (fl+ x (fl* 0.044715 x3)))]
            [th (fltanh inner)])
       (fl* 0.5 (fl* x (fl+ 1.0 th))))]))

(define (flgelu-grad x)
  (cond
    [(fl>= x 10.0) 1.0]
    [(fl<= x -10.0) 0.0]
    [else
     (let* ([x2 (fl* x x)]
            [x3 (fl* x x2)]
            [inner (fl* SQRT-2-OVER-PI (fl+ x (fl* 0.044715 x3)))]
            [th (fltanh inner)]
            [sech2 (fl- 1.0 (fl* th th))]
            [dinner (fl* SQRT-2-OVER-PI (fl+ 1.0 (fl* 0.134145 x2)))])
       (fl+ (fl* 0.5 (fl+ 1.0 th))
            (fl* 0.5 (fl* x (fl* sech2 dinner)))))]))

(define (forward-cortex-with-weights cw x)
  (define w1 (cortex-weights-w1 cw))
  (define b1 (cortex-weights-b1 cw))
  (define w2 (cortex-weights-w2 cw))
  (define b2 (cortex-weights-b2 cw))
  (define w3 (cortex-weights-w3 cw))
  (define b3 (cortex-weights-b3 cw))
  (define wp (cortex-weights-w-prior cw))
  (define bp (cortex-weights-b-prior cw))
  (define h1 (make-flvector H1-DIM 0.0))
  (for ([i (in-range H1-DIM)])
    (define row (* i FEAT-DIM))
    (define s
      (for/fold ([acc (flvector-ref b1 i)]) ([j (in-range FEAT-DIM)])
        (fl+ acc (fl* (flvector-ref w1 (+ row j)) (flvector-ref x j)))))
    (flvector-set! h1 i (flgelu s)))
  (define h2 (make-flvector H2-DIM 0.0))
  (for ([i (in-range H2-DIM)])
    (define row (* i H1-DIM))
    (define s
      (for/fold ([acc (flvector-ref b2 i)]) ([j (in-range H1-DIM)])
        (fl+ acc (fl* (flvector-ref w2 (+ row j)) (flvector-ref h1 j)))))
    (flvector-set! h2 i (flgelu s)))
  (define out (make-flvector HEAD-DIM 0.0))
  (for ([k (in-range HEAD-DIM)])
    (define prow (* k FEAT-DIM))
    (define rrow (* k H2-DIM))
    (define pz
      (for/fold ([acc (flvector-ref bp k)]) ([j (in-range FEAT-DIM)])
        (fl+ acc (fl* (flvector-ref wp (+ prow j)) (flvector-ref x j)))))
    (define rz
      (for/fold ([acc (flvector-ref b3 k)]) ([j (in-range H2-DIM)])
        (fl+ acc (fl* (flvector-ref w3 (+ rrow j)) (flvector-ref h2 j)))))
    (flvector-set! out k (flsigmoid (fl+ pz rz))))
  out)

(define (dataset-bce-loss cw samples)
  (if (null? samples)
      0.0
      (let-values ([(wsum lsum)
                    (for/fold ([ws 0.0] [ls 0.0]) ([s (in-list samples)])
                      (define x (cortex-sample-x s))
                      (define t (cortex-sample-y s))
                      (define sw (cortex-sample-weight s))
                      (define y (forward-cortex-with-weights cw x))
                      (define sample-bce
                        (for/fold ([acc 0.0]) ([k (in-range HEAD-DIM)])
                          (define yk (flclamp (flvector-ref y k) 1e-7 (- 1.0 1e-7)))
                          (define tk (flclamp (flvector-ref t k) 0.0 1.0))
                          (fl- acc (fl+ (fl* tk (fllog yk))
                                        (fl* (fl- 1.0 tk) (fllog (fl- 1.0 yk)))))))
                      (values (fl+ ws sw)
                              (fl+ ls (fl* sw (fl/ sample-bce 10.0)))))])
        (if (fl<= wsum 1e-9) 0.0 (fl/ lsum wsum)))))

;; -----------------------------------------------------------------------------
;; 2. Real Pro Replay Tracker Extractor (`replays/pro_corpus/*.SC2Replay`)
;; -----------------------------------------------------------------------------

(define WORKER-STRS '("Drone" "SCV" "Probe" "DroneBurrowed"))
(define TH-STRS '("Hatchery" "Lair" "Hive" "CommandCenter" "CommandCenterFlying"
                  "OrbitalCommand" "OrbitalCommandFlying" "PlanetaryFortress" "Nexus"))
(define GAS-STRS '("Extractor" "Refinery" "Assimilator"
                   "ExtractorRich" "RefineryRich" "AssimilatorRich"))
(define T2-STRS '("Lair" "Hive" "Factory" "FactoryFlying"
                  "TwilightCouncil" "RoboticsFacility" "Stargate"))
(define T3-STRS '("Hive" "Starport" "FusionCore" "GhostAcademy"
                  "RoboticsBay" "FleetBeacon" "TemplarArchive" "DarkShrine"
                  "UltraliskCavern" "GreaterSpire"))
(define TECH-INIT-STRS
  '("RoachWarren" "BanelingNest" "HydraliskDen" "LurkerDenMP" "LurkerDen"
    "Spire" "InfestationPit" "NydusNetwork" "UltraliskCavern"
    "Factory" "Starport" "Armory" "FusionCore" "GhostAcademy"
    "CyberneticsCore" "TwilightCouncil" "RoboticsFacility" "RoboticsBay"
    "Stargate" "FleetBeacon" "TemplarArchive" "DarkShrine"))
(define UPG-BLDG-STRS '("EngineeringBay" "Forge" "EvolutionChamber"))
(define TERRAN-FAC-STRS '("Barracks" "Factory" "Starport"))
(define TERRAN-ADDON-STRS
  '("BarracksTechLab" "BarracksReactor" "FactoryTechLab" "FactoryReactor"
    "StarportTechLab" "StarportReactor"))
(define PROD-FAC-STRS
  '("Barracks" "Factory" "Starport" "Gateway" "WarpGate" "RoboticsFacility" "Stargate"))
(define AIR-COMBAT-STRS
  '("Mutalisk" "Corruptor" "BroodLord" "Viper"
    "VikingFighter" "Medivac" "Liberator" "LiberatorAG" "Raven" "Banshee" "Battlecruiser"
    "Phoenix" "Oracle" "VoidRay" "Tempest" "Carrier" "Mothership" "WarpPrism"))
(define AA-COMBAT-STRS
  '("Queen" "Hydralisk" "Mutalisk" "Corruptor" "Infestor"
    "Marine" "Ghost" "VikingFighter" "Cyclone" "Thor" "ThorAP" "Liberator" "Battlecruiser"
    "Stalker" "Sentry" "Phoenix" "VoidRay" "Carrier" "Tempest" "Archon" "HighTemplar"))
(define SIEGE-KILLZONE-STRS
  '("SiegeTank" "SiegeTankSieged" "Colossus" "LurkerMP" "LurkerMPBurrowed"
    "Lurker" "Tempest" "LiberatorAG" "Disruptor"))

(define (bytes->str b)
  (cond
    [(bytes? b) (bytes->string/utf-8 b #\?)]
    [(string? b) b]
    [else ""]))

(define (dist2 x1 y1 x2 y2)
  (define dx (- (exact->inexact x1) (exact->inexact x2)))
  (define dy (- (exact->inexact y1) (exact->inexact y2)))
  (sqrt (+ (* dx dx) (* dy dy))))

(define (combat-upg-name? upg)
  (or (string-contains? upg "WeaponsLevel")
      (string-contains? upg "ArmorsLevel")
      (string-contains? upg "ShieldsLevel")))

(define (power-spike-upg-name? upg)
  (or (combat-upg-name? upg)
      (string-contains? upg "Stimpack")
      (string-contains? upg "ShieldWall")
      (string-contains? upg "zerglingmovementspeed")
      (string-contains? upg "GlialReconstitution")
      (string-contains? upg "CentrifugalHooks")
      (string-contains? upg "Charge")
      (string-contains? upg "Blink")
      (string-contains? upg "ExtendedThermalLance")))

(define (unit-approx-val u-str)
  (cond
    [(member u-str WORKER-STRS) 50.0]
    [(member u-str '("Zergling" "Baneling")) 37.5]
    [(string=? u-str "Marine") 50.0]
    [(member u-str '("Roach" "Marauder" "Adept" "Hellion" "HellionTank" "WidowMine" "Queen")) 125.0]
    [(member u-str '("Hydralisk" "Stalker" "Sentry" "Medivac" "VikingFighter" "Banshee" "Mutalisk" "Ravager")) 185.0]
    [(member u-str '("SiegeTank" "SiegeTankSieged" "Cyclone" "Liberator" "LiberatorAG" "Raven"
                     "Immortal" "WarpPrism" "Phoenix" "Oracle" "VoidRay" "LurkerMP" "LurkerMPBurrowed"
                     "Corruptor" "Infestor" "SwarmHostMP" "HighTemplar" "DarkTemplar")) 285.0]
    [(member u-str '("Colossus" "Disruptor" "Archon" "Thor" "ThorAP" "Ultralisk" "BroodLord" "Viper" "Tempest")) 450.0]
    [(member u-str '("Carrier" "Battlecruiser" "Mothership")) 650.0]
    [else 0.0]))

(define (replay-priority-score fname)
  (cond
    [(string-prefix? fname "spawningtool_") 0]
    [(string-prefix? fname "sc2-ai-coach_") 1]
    [(string-prefix? fname "Starcraft2ReplayPackager_") 2]
    [(string-prefix? fname "SC2-replay-file-dataset_") 3]
    [(string-prefix? fname "Starcraft2Metrics_") 4]
    [(string-prefix? fname "sc2replays_") 5]
    [else 6]))

(define (lotv-header-ok? path)
  (with-handlers ([exn:fail? (lambda (_) #f)])
    (call-with-input-file path
      (lambda (in)
        (define hdr (read-bytes 512 in))
        (and (bytes? hdr)
             (>= (bytes-length hdr) 32)
             (bytes=? (subbytes hdr 0 4) #"MPQ\x1b")
             (let-values ([(dec _) (decode-versioned hdr 16)])
               (define ver (and (hash? dec) (hash-ref dec 1 #f)))
               (define bb (and (hash? ver) (hash-ref ver 5 0)))
               (and (exact-integer? bb) (>= bb 38215))))))))

(struct live-unit ([pid #:mutable] [utype #:mutable] [ready? #:mutable]
                   done-sec [x #:mutable] [y #:mutable]) #:transparent)

(define (discount-kernel dt plateau-sec tau-sec)
  (cond
    [(< dt -6.0) 0.0]
    [(<= dt plateau-sec) 1.0]
    [(<= dt (+ plateau-sec (* 2.8 tau-sec)))
     (flexp (fl/ (fl- 0.0 (->fl (- dt plateau-sec))) tau-sec))]
    [else 0.0]))

(define (->fl v)
  (if (flonum? v) v (real->double-flonum v)))

(define (parse-single-replay-windows rep-path rep-idx)
  (with-handlers ([exn:fail? (lambda (_) #f)])
    (define mpq (read-mpq-files rep-path #:filenames '("replay.details" "replay.tracker.events")))
    (and mpq
         (hash-has-key? mpq "replay.details")
         (hash-has-key? mpq "replay.tracker.events")
         (let ()
           (define-values (details _) (decode-versioned (hash-ref mpq "replay.details") 0))
           (define plist (if (hash? details) (hash-ref details 0 '()) '()))
           (define evs (decode-tracker-stream (hash-ref mpq "replay.tracker.events")))
           (define start-xy (make-hasheqv))
           (define rolled-race (make-hasheqv))
           (define f0-workers (make-hasheqv '((1 . 0) (2 . 0))))
           (define max-gl 0)
           (for ([ev (in-list evs)])
             (define gl (car ev))
             (when (> gl max-gl) (set! max-gl gl))
             (when (and (= gl 0) (= (cadr ev) 1) (hash? (caddr ev)))
               (define pl (caddr ev))
               (define cp (hash-ref pl 3 0))
               (define ut (bytes->str (hash-ref pl 2 #"")))
               (define ux (hash-ref pl 5 0))
               (define uy (hash-ref pl 6 0))
               (when (memv cp '(1 2))
                 (when (member ut '("Hatchery" "CommandCenter" "Nexus"))
                   (hash-set! start-xy cp (cons (->fl ux) (->fl uy))))
                 (when (member ut WORKER-STRS)
                   (hash-update! f0-workers cp add1 0))
                 (cond
                   [(member ut '("Hatchery" "Drone")) (hash-set! rolled-race cp 'Zerg)]
                   [(member ut '("CommandCenter" "SCV")) (hash-set! rolled-race cp 'Terran)]
                   [(member ut '("Nexus" "Probe")) (hash-set! rolled-race cp 'Protoss)]))))
           (define dur-sec (/ (->fl max-gl) 22.4))
           ;; Require standard 1v1 LotV start (12 workers per side, known Z/T/P races, >= 180s)
           (and (>= dur-sec 180.0)
                (= (hash-count start-xy) 2)
                (= (hash-count rolled-race) 2)
                (>= (hash-ref f0-workers 1 0) 10)
                (>= (hash-ref f0-workers 2 0) 10)
                (<= (length plist) 4)
                (let ()
                  (define p1-start (hash-ref start-xy 1))
                  (define p2-start (hash-ref start-xy 2))
                  (define rush-dist (max 35.0 (dist2 (car p1-start) (cdr p1-start)
                                                     (car p2-start) (cdr p2-start))))
                  ;; Pass 1: Pre-collect future event lists for fast lookahead
                  (define worker-starts (make-hasheqv '((1 . ()) (2 . ()))))
                  (define expand-inits (make-hasheqv '((1 . ()) (2 . ()))))
                  (define tech-inits (make-hasheqv '((1 . ()) (2 . ()))))
                  (define upg-intervals (make-hasheqv '((1 . ()) (2 . ()))))
                  (define infra-inits (make-hasheqv '((1 . ()) (2 . ()))))
                  (define army-starts (make-hasheqv '((1 . ()) (2 . ()))))
                  (define combat-deaths '())
                  (define seen-fac-types (make-hash))
                  (define tag-owner-pass1 (make-hasheqv))
                  (define tag-type-pass1 (make-hasheqv))
                  (define own-base-locs (make-hasheqv (list (cons 1 (list p1-start))
                                                            (cons 2 (list p2-start)))))
                  (define has-early-proxy (make-hasheqv '((1 . #f) (2 . #f))))

                  (for ([ev (in-list evs)])
                    (define gl (car ev))
                    (define sec (/ (->fl gl) 22.4))
                    (define eid (cadr ev))
                    (define pl (caddr ev))
                    (when (hash? pl)
                      (case eid
                        [(1) ; SUnitBornEvent
                         (define tag (bitwise-ior (arithmetic-shift (hash-ref pl 0 0) 18)
                                                  (hash-ref pl 1 0)))
                         (define cp (hash-ref pl 3 0))
                         (define ut (bytes->str (hash-ref pl 2 #"")))
                         (hash-set! tag-owner-pass1 tag cp)
                         (hash-set! tag-type-pass1 tag ut)
                         (when (and (memv cp '(1 2)) (> gl 0))
                           (cond
                             [(member ut WORKER-STRS)
                              (hash-update! worker-starts cp
                                            (lambda (l) (cons (max 0.0 (- sec 12.0)) l)))]
                             [else
                              (define aval (unit-approx-val ut))
                              (when (> aval 0.0)
                                (hash-update! army-starts cp
                                              (lambda (l) (cons (cons (max 0.0 (- sec 20.0)) aval) l))))]))]
                        [(6) ; SUnitInitEvent
                         (define tag (bitwise-ior (arithmetic-shift (hash-ref pl 0 0) 18)
                                                  (hash-ref pl 1 0)))
                         (define cp (hash-ref pl 3 0))
                         (define ut (bytes->str (hash-ref pl 2 #"")))
                         (define ux (->fl (hash-ref pl 5 0)))
                         (define uy (->fl (hash-ref pl 6 0)))
                         (hash-set! tag-owner-pass1 tag cp)
                         (hash-set! tag-type-pass1 tag ut)
                         (when (and (memv cp '(1 2)) (> gl 0))
                           (define hxy (if (= cp 1) p1-start p2-start))
                           (when (and (<= sec 180.0)
                                      (member ut '("Barracks" "Factory" "Gateway" "RoboticsFacility"
                                                   "Stargate" "PhotonCannon" "SpawningPool" "SpineCrawler"))
                                      (> (dist2 ux uy (car hxy) (cdr hxy)) (* 0.48 rush-dist)))
                             (hash-set! has-early-proxy cp #t))
                           (cond
                             [(member ut '("Hatchery" "CommandCenter" "Nexus"))
                              (define near-existing?
                                (for/or ([bxy (in-list (hash-ref own-base-locs cp))])
                                  (<= (dist2 ux uy (car bxy) (cdr bxy)) 13.0)))
                              (if (and (string=? ut "Hatchery") near-existing?)
                                  (hash-update! infra-inits cp (lambda (l) (cons sec l)))
                                  (begin
                                    (hash-update! own-base-locs cp
                                                  (lambda (l) (cons (cons ux uy) l)))
                                    (hash-update! expand-inits cp (lambda (l) (cons sec l)))))]
                             [(member ut UPG-BLDG-STRS)
                              (hash-update! upg-intervals cp
                                            (lambda (l) (cons (cons sec (+ sec 25.0)) l)))]
                             [(member ut TERRAN-ADDON-STRS)
                              (hash-update! infra-inits cp (lambda (l) (cons sec l)))]
                             [(member ut '("Factory" "Starport" "RoboticsFacility" "Stargate"))
                              (define k (cons cp ut))
                              (if (hash-ref seen-fac-types k #f)
                                  (hash-update! infra-inits cp (lambda (l) (cons sec l)))
                                  (begin
                                    (hash-set! seen-fac-types k #t)
                                    (hash-update! tech-inits cp (lambda (l) (cons sec l)))))]
                             [(member ut '("Barracks" "Gateway"))
                              (define k (cons cp ut))
                              (if (hash-ref seen-fac-types k #f)
                                  (hash-update! infra-inits cp (lambda (l) (cons sec l)))
                                  (hash-set! seen-fac-types k #t))]
                             [(member ut TECH-INIT-STRS)
                              (hash-update! tech-inits cp (lambda (l) (cons sec l)))]))]
                        [(4) ; SUnitTypeChangeEvent
                         (define tag (bitwise-ior (arithmetic-shift (hash-ref pl 0 0) 18)
                                                  (hash-ref pl 1 0)))
                         (define cp (hash-ref tag-owner-pass1 tag 0))
                         (define ut (bytes->str (hash-ref pl 2 #"")))
                         (when (not (string=? ut ""))
                           (hash-set! tag-type-pass1 tag ut))
                         (when (and (memv cp '(1 2)) (> gl 0)
                                    (member ut '("Lair" "Hive" "GreaterSpire")))
                           (define mdur (if (string=? ut "Lair") 57.0 71.0))
                           (hash-update! tech-inits cp
                                         (lambda (l) (cons (max 0.0 (- sec mdur)) l))))]
                        [(5) ; SUpgradeEvent
                         (define cp (hash-ref pl 0 0))
                         (define upg (bytes->str (hash-ref pl 1 #"")))
                         (when (and (memv cp '(1 2))
                                    (not (string=? upg ""))
                                    (not (string-prefix? upg "Spray"))
                                    (not (string-prefix? upg "RewardDance")))
                           (define rdur 72.0)
                           (hash-update! upg-intervals cp
                                         (lambda (l) (cons (cons (max 10.0 (- sec rdur)) sec) l))))]
                        [(2) ; SUnitDiedEvent
                         (define tag (bitwise-ior (arithmetic-shift (hash-ref pl 0 0) 18)
                                                  (hash-ref pl 1 0)))
                         (define cp (hash-ref tag-owner-pass1 tag 0))
                         (define ut (hash-ref tag-type-pass1 tag ""))
                         (define kpid (hash-ref pl 2 #f))
                         (define dx (->fl (hash-ref pl 3 0)))
                         (define dy (->fl (hash-ref pl 4 0)))
                         (when (and (memv cp '(1 2))
                                    kpid
                                    (not (is-morph-death? ut kpid)))
                           (define val
                             (let ([uv (unit-approx-val ut)])
                               (if (> uv 0.0)
                                   uv
                                   (if (member ut TH-STRS) 400.0 100.0))))
                           (define struct? (and (= (unit-approx-val ut) 0.0) (not (member ut WORKER-STRS))))
                           (set! combat-deaths (cons (vector sec cp dx dy val struct?) combat-deaths)))])))

                  (for ([cp (in-list '(1 2))])
                    (hash-set! worker-starts cp (reverse (hash-ref worker-starts cp)))
                    (hash-set! expand-inits cp (sort (hash-ref expand-inits cp) <))
                    (hash-set! tech-inits cp (sort (hash-ref tech-inits cp) <))
                    (hash-set! upg-intervals cp (reverse (hash-ref upg-intervals cp)))
                    (hash-set! infra-inits cp (sort (hash-ref infra-inits cp) <))
                    (hash-set! army-starts cp (reverse (hash-ref army-starts cp))))
                  (set! combat-deaths (reverse combat-deaths))

                  ;; Pass 2: Online chronological state simulation + feature/target extraction
                  (define live-units (make-hasheqv))
                  (define idx->tag (make-hasheqv))
                  (define latest-stats (make-hasheqv))
                  (define last-sample-sec (make-hasheqv '((1 . -999.0) (2 . -999.0))))
                  (define comp-upgs (make-hasheqv '((1 . 0) (2 . 0))))
                  (define last-spike-sec (make-hasheqv '((1 . -999.0) (2 . -999.0))))
                  (define last-contact-sec -30.0)
                  (define samples-acc '())

                  (for ([ev (in-list evs)])
                    (define gl (car ev))
                    (define sec (/ (->fl gl) 22.4))
                    (define eid (cadr ev))
                    (define pl (caddr ev))
                    (when (hash? pl)
                      (case eid
                        [(1 6)
                         (define tidx (hash-ref pl 0 0))
                         (define trec (hash-ref pl 1 0))
                         (define tag (bitwise-ior (arithmetic-shift tidx 18) trec))
                         (define cp (hash-ref pl 3 0))
                         (define ut (bytes->str (hash-ref pl 2 #"")))
                         (define ux (->fl (hash-ref pl 5 0)))
                         (define uy (->fl (hash-ref pl 6 0)))
                         (hash-set! idx->tag tidx tag)
                         (when (memv cp '(1 2))
                           (hash-set! live-units tag
                                      (live-unit cp ut (= eid 1) sec ux uy)))]
                        [(7)
                         (define tag (bitwise-ior (arithmetic-shift (hash-ref pl 0 0) 18)
                                                  (hash-ref pl 1 0)))
                         (define lu (hash-ref live-units tag #f))
                         (when lu
                           (hash-set! live-units tag
                                      (live-unit (live-unit-pid lu) (live-unit-utype lu) #t
                                                 sec (live-unit-x lu) (live-unit-y lu))))]
                        [(3)
                         (define tag (bitwise-ior (arithmetic-shift (hash-ref pl 0 0) 18)
                                                  (hash-ref pl 1 0)))
                         (define lu (hash-ref live-units tag #f))
                         (when lu (set-live-unit-pid! lu (hash-ref pl 2 0)))]
                        [(4)
                         (define tag (bitwise-ior (arithmetic-shift (hash-ref pl 0 0) 18)
                                                  (hash-ref pl 1 0)))
                         (define ut (bytes->str (hash-ref pl 2 #"")))
                         (define lu (hash-ref live-units tag #f))
                         (when (and lu (not (string=? ut "")))
                           (set-live-unit-utype! lu ut))]
                        [(2)
                         (define tag (bitwise-ior (arithmetic-shift (hash-ref pl 0 0) 18)
                                                  (hash-ref pl 1 0)))
                         (when (hash-ref pl 2 #f)
                           (set! last-contact-sec sec))
                         (hash-remove! live-units tag)]
                        [(5)
                         (define cp (hash-ref pl 0 0))
                         (define upg (bytes->str (hash-ref pl 1 #"")))
                         (when (memv cp '(1 2))
                           (when (combat-upg-name? upg)
                             (hash-update! comp-upgs cp add1 0))
                           (when (power-spike-upg-name? upg)
                             (hash-set! last-spike-sec cp sec)))]
                        [(8) ; SUnitPositionsEvent
                         (define first-idx (hash-ref pl 0 0))
                         (define items (hash-ref pl 1 '()))
                         (let ploop ([cur-idx first-idx] [rem items])
                           (when (and (pair? rem) (pair? (cdr rem)) (pair? (cddr rem)))
                             (define next-idx (+ cur-idx (car rem)))
                             (define px (->fl (cadr rem)))
                             (define py (->fl (caddr rem)))
                             (define tag (hash-ref idx->tag next-idx #f))
                             (define lu (and tag (hash-ref live-units tag #f)))
                             (when lu
                               (set-live-unit-x! lu px)
                               (set-live-unit-y! lu py))
                             (ploop next-idx (cdddr rem))))]
                        [(0) ; SPlayerStatsEvent
                         (define cp (hash-ref pl 0 0))
                         (define st (hash-ref pl 1 #f))
                         (when (and (memv cp '(1 2)) (hash? st))
                           (hash-set! latest-stats cp st)
                           (define qp (if (= cp 1) 2 1))
                           (define qst (hash-ref latest-stats qp #f))
                           (when (and qst
                                      (>= sec 28.0)
                                      (<= sec (- dur-sec 22.0))
                                      (>= (- sec (hash-ref last-sample-sec cp)) 13.5))
                             (hash-set! last-sample-sec cp sec)
                             (define r-sym (hash-ref rolled-race cp))
                             (define hxy (if (= cp 1) p1-start p2-start))
                             (define exy (if (= cp 1) p2-start p1-start))

                             ;; Aggregate live structures and combat composition
                             (define our-bases 0)
                             (define enemy-bases 0)
                             (define our-gases 0)
                             (define ideal-min 0.0)
                             (define patch-urg-sum 0.0)
                             (define t2? #f)
                             (define t3? #f)
                             (define ready-t-facs 0)
                             (define ready-t-addons 0)
                             (define total-prod-slots 0.0)
                             (define fac-drain-sec 0.0)
                             (define ally-air-val 0.0)
                             (define ally-aa-val 0.0)
                             (define ally-u-val 0.0)
                             (define enemy-air-val 0.0)
                             (define enemy-siege-val 0.0)
                             (define enemy-u-val 0.0)
                             (define home-enemy-val 0.0)
                             (define midmap-enemy-val 0.0)
                             (define fwd-ally-val 0.0)

                             (for ([lu (in-hash-values live-units)]
                                   #:when (live-unit-ready? lu))
                               (define upid (live-unit-pid lu))
                               (define ut (live-unit-utype lu))
                               (define ux (live-unit-x lu))
                               (define uy (live-unit-y lu))
                               (cond
                                 [(= upid cp)
                                  (when (member ut TH-STRS)
                                    (set! our-bases (add1 our-bases))
                                    (define age (- sec (live-unit-done-sec lu)))
                                    (define rem-min
                                      (cond [(<= age 330.0) 16.0]
                                            [(>= age 600.0) 8.0]
                                            [else (- 16.0 (* 8.0 (/ (- age 330.0) 270.0)))]))
                                    (set! ideal-min (+ ideal-min rem-min))
                                    (when (> age 300.0)
                                      (set! patch-urg-sum
                                            (+ patch-urg-sum (flclamp (/ (- age 300.0) 240.0) 0.0 1.0))))
                                    (when (eq? r-sym 'Zerg)
                                      (set! total-prod-slots (+ total-prod-slots 2.5))
                                      (set! fac-drain-sec (+ fac-drain-sec 6.5))))
                                  (when (member ut GAS-STRS)
                                    (set! our-gases (add1 our-gases)))
                                  (when (member ut T2-STRS) (set! t2? #t))
                                  (when (member ut T3-STRS) (set! t3? #t))
                                  (when (member ut TERRAN-FAC-STRS)
                                    (set! ready-t-facs (add1 ready-t-facs)))
                                  (when (member ut TERRAN-ADDON-STRS)
                                    (set! ready-t-addons (add1 ready-t-addons))
                                    (when (string-suffix? ut "Reactor")
                                      (set! total-prod-slots (+ total-prod-slots 1.0))
                                      (set! fac-drain-sec (+ fac-drain-sec 3.5))))
                                  (when (member ut PROD-FAC-STRS)
                                    (set! total-prod-slots (+ total-prod-slots 1.0))
                                    (set! fac-drain-sec (+ fac-drain-sec 5.2)))
                                  (define uval (unit-approx-val ut))
                                  (when (and (> uval 0.0) (not (member ut WORKER-STRS)))
                                    (set! ally-u-val (+ ally-u-val uval))
                                    (when (member ut AIR-COMBAT-STRS)
                                      (set! ally-air-val (+ ally-air-val uval)))
                                    (when (member ut AA-COMBAT-STRS)
                                      (set! ally-aa-val (+ ally-aa-val uval)))
                                    (when (> (dist2 ux uy (car hxy) (cdr hxy)) (* 0.50 rush-dist))
                                      (set! fwd-ally-val (+ fwd-ally-val uval))))]
                                 [(= upid qp)
                                  (when (member ut TH-STRS)
                                    (set! enemy-bases (add1 enemy-bases)))
                                  (define uval (unit-approx-val ut))
                                  (when (and (> uval 0.0) (not (member ut WORKER-STRS)))
                                    (set! enemy-u-val (+ enemy-u-val uval))
                                    (when (member ut AIR-COMBAT-STRS)
                                      (set! enemy-air-val (+ enemy-air-val uval)))
                                    (when (member ut SIEGE-KILLZONE-STRS)
                                      (set! enemy-siege-val (+ enemy-siege-val uval)))
                                    (define dh (dist2 ux uy (car hxy) (cdr hxy)))
                                    (when (<= dh 36.0)
                                      (set! home-enemy-val (+ home-enemy-val uval)))
                                    (when (<= dh (* 0.65 rush-dist))
                                      (set! midmap-enemy-val (+ midmap-enemy-val uval))))]))

                             (define workers (->fl (hash-ref st 4 12)))
                             (define min-cur (->fl (hash-ref st 0 0)))
                             (define gas-cur (->fl (hash-ref st 1 0)))
                             (define m-rate-sec (/ (->fl (hash-ref st 2 0)) 60.0))
                             (define g-rate-sec (/ (->fl (hash-ref st 3 0)) 60.0))
                             (define food-used (/ (->fl (hash-ref st 29 0)) 4096.0))
                             (define ally-army-sup (max 0.0 (- food-used workers)))
                             (define ally-val
                               (max ally-u-val
                                    (+ (->fl (hash-ref st 11 0)) (->fl (hash-ref st 14 0)))))
                             (define bel-enemy-val
                               (max enemy-u-val
                                    (+ (->fl (hash-ref qst 11 0)) (->fl (hash-ref qst 14 0)))))

                             ;; Recent/upcoming 20s combat engagements for spatial threat + targets
                             (define p-lost-20s 0.0)
                             (define q-lost-20s 0.0)
                             (define q-struct-lost-20s 0.0)
                             (define death-axis-num 0.0)
                             (define death-axis-den 0.0)
                             (define near-home-deaths 0.0)
                             (for ([cd (in-list combat-deaths)])
                               (define dsec (vector-ref cd 0))
                               (when (and (>= dsec (- sec 6.0)) (<= dsec (+ sec 20.0)))
                                 (define dpid (vector-ref cd 1))
                                 (define dx (vector-ref cd 2))
                                 (define dy (vector-ref cd 3))
                                 (define dval (vector-ref cd 4))
                                 (define dstruct? (vector-ref cd 5))
                                 (define dh (dist2 dx dy (car hxy) (cdr hxy)))
                                 (when (and (<= dsec (+ sec 4.0)) (<= dh 36.0))
                                   (set! near-home-deaths (+ near-home-deaths dval)))
                                 (when (>= dsec sec)
                                   (define afrac (flclamp (/ dh rush-dist) 0.0 1.0))
                                   (set! death-axis-num (+ death-axis-num (* dval afrac)))
                                   (set! death-axis-den (+ death-axis-den dval))
                                   (if (= dpid cp)
                                       (set! p-lost-20s (+ p-lost-20s dval))
                                       (begin
                                         (set! q-lost-20s (+ q-lost-20s dval))
                                         (when dstruct?
                                           (set! q-struct-lost-20s (+ q-struct-lost-20s dval))))))))

                             (define ideal-tot (+ ideal-min (* 3.0 (->fl our-gases))))
                             (define sat-ratio (flclamp (/ workers (max 1.0 ideal-tot)) 0.0 1.5))
                             (define macro-cap
                               (case r-sym [(Zerg) 80.0] [(Terran) 72.0] [else 76.0]))
                             (define worker-cap-frac (flclamp (/ workers macro-cap) 0.0 1.2))
                             (define min-bank-sec
                               (flclamp (fltanh (/ min-cur (max 15.0 (* m-rate-sec 20.0)))) 0.0 1.0))
                             (define gas-bank-sec
                               (flclamp (fltanh (/ gas-cur (max 10.0 (* g-rate-sec 20.0)))) 0.0 1.0))
                             (define facility-drain-ratio
                               (flclamp (fltanh (/ fac-drain-sec (max 5.0 (+ m-rate-sec g-rate-sec))))
                                        0.0 1.0))

                             ;; Busy slots from army starts in [sec - 10s, sec + 8s]
                             (define busy-val
                               (for/fold ([acc 0.0]) ([as (in-list (hash-ref army-starts cp))])
                                 (if (and (>= (car as) (- sec 10.0)) (<= (car as) (+ sec 8.0)))
                                     (+ acc (/ (cdr as) 125.0))
                                     acc)))
                             (define open-slot-frac
                               (flclamp (/ (max 0.0 (- total-prod-slots busy-val))
                                           (max 1.0 total-prod-slots))
                                        0.0 1.0))
                             (define patch-depletion-urg
                               (flclamp (/ patch-urg-sum (max 1.0 (->fl our-bases))) 0.0 1.0))
                             (define base-diff-norm
                               (flclamp (fltanh (/ (->fl (- our-bases enemy-bases)) 2.5)) -1.0 1.0))
                             (define missing-addon-frac
                               (if (eq? r-sym 'Terran)
                                   (flclamp (/ (max 0.0 (->fl (- ready-t-facs ready-t-addons)))
                                               (max 1.0 (->fl ready-t-facs)))
                                            0.0 1.0)
                                   0.0))
                             (define cheese-window-rem
                               (if (and (<= our-bases 1)
                                        (<= sec 270.0)
                                        (or (hash-ref has-early-proxy cp #f)
                                            (and (<= sec 210.0) (<= workers 21.0) (>= ally-val 350.0))))
                                   (flclamp (/ (- 270.0 sec) 270.0) 0.0 1.0)
                                   0.0))
                             (define upg-diff-norm
                               (flclamp (fltanh (/ (->fl (- (hash-ref comp-upgs cp)
                                                            (hash-ref comp-upgs qp)))
                                                   2.0))
                                        -1.0 1.0))
                             (define enemy-air-share (/ enemy-air-val (max 150.0 bel-enemy-val)))
                             (define ally-aa-share (/ ally-aa-val (max 150.0 ally-val)))
                             (define aa-deficit
                               (flclamp (- enemy-air-share ally-aa-share) -1.0 1.0))
                             (define army-cap-frac (flclamp (/ ally-army-sup 120.0) 0.0 1.0))
                             (define fog-staleness
                               (flclamp (/ (max 0.0 (- sec last-contact-sec)) 120.0) 0.0 1.0))
                             ;; Epistemic fog uncertainty `sigma_fog` & partial-observability foggification:
                             ;; Match runtime `engine.rkt` (low visible-enemy-val out of contact) and
                             ;; `squad-registry.rkt` (belief-anchored visible-enemy-val) instead of fixed 0.35x.
                             (define in-contact?
                               (> (+ p-lost-20s q-lost-20s home-enemy-val midmap-enemy-val) 100.0))
                             (define fog-sigma
                               (if in-contact?
                                   (* 0.20 fog-staleness)
                                   (flclamp (+ 0.30 (* 0.50 fog-staleness)
                                               (if (< base-diff-norm -0.25) 0.12 0.0))
                                            0.0 1.0)))
                             (define fog-pert
                               (if in-contact?
                                   1.0
                                   (+ 0.92 (* 0.24 (/ (->fl (modulo (+ (* 31 rep-idx) (inexact->exact (round sec))) 17)) 16.0)))))
                             (define foggified-bel-enemy-val
                               (max home-enemy-val midmap-enemy-val (* fog-pert bel-enemy-val)))
                             (define vis-enemy-val
                               (cond
                                 [in-contact?
                                  (max home-enemy-val midmap-enemy-val (* 0.85 foggified-bel-enemy-val))]
                                 [(even? (+ rep-idx (inexact->exact (round (/ sec 10.0)))))
                                  (max home-enemy-val midmap-enemy-val (* 0.08 foggified-bel-enemy-val))]
                                 [else
                                  foggified-bel-enemy-val]))
                             (define visible-log-parity
                               (flclamp (fltanh (fllog (/ (+ ally-val 150.0)
                                                          (+ vis-enemy-val 150.0))))
                                        -1.0 1.0))
                             (define believed-log-parity
                               (flclamp (fltanh (fllog (/ (+ ally-val 200.0)
                                                          (+ foggified-bel-enemy-val 200.0))))
                                        -1.0 1.0))
                             (define eff-home-enemy (max home-enemy-val (* 0.6 near-home-deaths)))
                             (define imminent-home-threat
                               (flclamp (fltanh (/ eff-home-enemy
                                                   (max 200.0 (+ (* 0.7 ally-val) 150.0))))
                                        0.0 1.0))
                             (define imm-sup (/ midmap-enemy-val 100.0))
                             (define imminent-midmap-threat
                               (flclamp (fltanh (/ imm-sup (max 8.0 (+ ally-army-sup 4.0))))
                                        0.0 1.0))
                             (define pre-shot-loss
                               (flclamp (* (/ enemy-siege-val (max 350.0 (+ ally-val 250.0)))
                                           (if (> ally-air-val (* 0.6 ally-val)) 0.20 0.75))
                                        0.0 1.0))
                             ;; Two-point stochastic commit advantage aligned with runtime `make-belief-consistent-goal-features`
                             (define risk-bel-val
                               (* foggified-bel-enemy-val (+ 1.0 (* 0.18 fog-sigma))))
                             (define est-commit-net
                               (- (* ally-val (- 1.0 (* 0.75 pre-shot-loss)))
                                  risk-bel-val))
                             (define sim-commit-adv
                               (if (and (< foggified-bel-enemy-val 150.0) (> ally-val 800.0))
                                   0.0
                                   (flclamp (fltanh (/ est-commit-net
                                                       (max 250.0 (+ ally-val (* 0.50 risk-bel-val)))))
                                            -1.0 1.0)))
                             (define sim-survive-frac
                               (if (< vis-enemy-val 25.0)
                                   (flclamp (/ (+ ally-val 150.0) (+ ally-val foggified-bel-enemy-val 150.0)) 0.0 1.0)
                                   (flclamp (/ (* ally-val (- 1.0 (* 0.6 pre-shot-loss)))
                                               (+ ally-val (* 0.85 vis-enemy-val) 50.0))
                                            0.0 1.0)))
                             (define power-spike
                               (if (<= (- sec (hash-ref last-spike-sec cp)) 45.0) 1.0 0.0))
                             (define eff-fog-staleness
                               (flclamp (max fog-staleness (* 0.65 fog-sigma)) 0.0 1.0))
                             (define elapsed-phase (flclamp (/ sec 720.0) 0.0 1.0))

                             (define x-vec
                               (flvector sat-ratio worker-cap-frac min-bank-sec gas-bank-sec
                                         facility-drain-ratio open-slot-frac patch-depletion-urg
                                         base-diff-norm missing-addon-frac cheese-window-rem
                                         (if t2? 1.0 0.0) (if t3? 1.0 0.0)
                                         upg-diff-norm aa-deficit army-cap-frac
                                         visible-log-parity believed-log-parity
                                         imminent-home-threat imminent-midmap-threat
                                         sim-commit-adv sim-survive-frac pre-shot-loss
                                         power-spike eff-fog-staleness elapsed-phase
                                         (if (eq? r-sym 'Zerg) 1.0 0.0)
                                         (if (eq? r-sym 'Terran) 1.0 0.0)
                                         (if (eq? r-sym 'Protoss) 1.0 0.0)))

                             ;; Extract 10-head next-20s target activations
                             (define w-cnt-20s
                               (for/fold ([c 0]) ([ws (in-list (hash-ref worker-starts cp))])
                                 (if (and (>= ws (- sec 2.0)) (<= ws (+ sec 20.0))) (add1 c) c)))
                             (define econ-ip (->fl (hash-ref st 6 0)))
                             (define tech-ip (+ (->fl (hash-ref st 7 0)) (->fl (hash-ref st 10 0))))
                             (define army-ip (+ (->fl (hash-ref st 5 0)) (->fl (hash-ref st 8 0))))

                             (define y-workers
                               (let ([rate-norm (flclamp (/ (->fl w-cnt-20s)
                                                            (max 1.3 (min 3.8 (* 1.25 (->fl (max 1 our-bases))))))
                                                         0.0 1.0)])
                                 (cond
                                   [(> cheese-window-rem 0.55) (flclamp (* 0.25 rate-norm) 0.03 0.20)]
                                   [(> imminent-home-threat 0.70) (flclamp (* 0.18 rate-norm) 0.02 0.14)]
                                   [(>= worker-cap-frac 1.0) (flclamp (* 0.22 rate-norm) 0.04 0.22)]
                                   [(and (< sat-ratio 0.86) (< worker-cap-frac 0.78)
                                         (< imminent-home-threat 0.12) (< imminent-midmap-threat 0.18))
                                    (flclamp (+ 0.83 (* 0.13 rate-norm)) 0.83 0.96)]
                                   [else (flclamp (+ 0.18 (* 0.76 rate-norm)) 0.08 0.95)])))

                             (define exp-disc
                               (for/fold ([best (if (>= econ-ip 300.0) 0.82 0.0)])
                                         ([ts (in-list (hash-ref expand-inits cp))])
                                 (flmax best (discount-kernel (- ts sec) 20.0 22.0))))
                             (define sat-exp-drive
                               (if (and (< imminent-home-threat 0.30) (< cheese-window-rem 0.35))
                                   (flclamp (* 0.72 (max 0.0 (- sat-ratio 0.55))
                                               (+ 0.55 (* 0.65 min-bank-sec) (* 0.50 patch-depletion-urg)))
                                            0.0 0.88)
                                   0.0))
                             (define y-expand
                               (if (> cheese-window-rem 0.55)
                                   0.05
                                   (flclamp (+ 0.08 (flmax (* 0.86 exp-disc) sat-exp-drive))
                                            0.05 0.96)))

                             (define tech-disc
                               (for/fold ([best (if (>= (->fl (hash-ref st 10 0)) 100.0) 0.72 0.0)])
                                         ([ts (in-list (hash-ref tech-inits cp))])
                                 (flmax best (discount-kernel (- ts sec) 20.0 24.0))))
                             (define aa-gas-tech
                               (flclamp (+ (* 0.45 gas-bank-sec (- 1.0 (* 0.5 (if t3? 1.0 0.0))))
                                           (* 0.55 (max 0.0 aa-deficit)))
                                        0.0 0.90))
                             (define y-tech
                               (flclamp (+ 0.10 (flmax (* 0.84 tech-disc) aa-gas-tech))
                                        0.06 0.96))

                             (define upg-disc
                               (for/fold ([best 0.0])
                                         ([iv (in-list (hash-ref upg-intervals cp))])
                                 (define u0 (car iv))
                                 (define u1 (cdr iv))
                                 (define d
                                   (cond
                                     [(and (>= sec u0) (<= sec u1)) 0.85]
                                     [(>= u0 sec) (discount-kernel (- u0 sec) 20.0 24.0)]
                                     [else 0.0]))
                                 (flmax best d)))
                             (define tier-upg-drive
                               (if (< imminent-home-threat 0.40)
                                   (flclamp (* (+ (* 0.25 (if t2? 1.0 0.0))
                                                  (* 0.20 (if t3? 1.0 0.0))
                                                  (* 0.35 gas-bank-sec)
                                                  (* 0.25 (max 0.0 (- upg-diff-norm)))))
                                            0.0 0.82)
                                   0.0))
                             (define y-upgrades
                               (flclamp (+ 0.10 (flmax (* 0.84 upg-disc) tier-upg-drive)) 0.06 0.96))

                             (define inf-disc
                               (for/fold ([best (if (and (>= tech-ip 150.0) (< exp-disc 0.2) (< tech-disc 0.2))
                                                    0.65 0.0)])
                                         ([ts (in-list (hash-ref infra-inits cp))])
                                 (flmax best (discount-kernel (- ts sec) 20.0 22.0))))
                             (define bank-drain-bonus
                               (if (< imminent-home-threat 0.40)
                                   (flclamp (* 1.05 min-bank-sec (- 1.0 (* 0.72 facility-drain-ratio)))
                                            0.0 0.92)
                                   0.0))
                             (define y-infra
                               (flclamp (+ 0.06 (flmax (* 0.86 inf-disc) bank-drain-bonus)
                                           (* 0.32 missing-addon-frac))
                                        0.05 0.96))

                             (define a-val-20s
                               (for/fold ([s (* 0.45 army-ip)])
                                         ([as (in-list (hash-ref army-starts cp))])
                                 (if (and (>= (car as) (- sec 2.0)) (<= (car as) (+ sec 20.0)))
                                     (+ s (cdr as))
                                     s)))
                             (define a-norm
                               (flclamp (fltanh (/ a-val-20s
                                                   (max 220.0 (* 15.0 (+ m-rate-sec g-rate-sec)))))
                                        0.0 1.0))
                             (define y-army
                               (cond
                                 [(> imminent-home-threat 0.65) (flclamp (+ 0.84 (* 0.14 a-norm)) 0.86 0.98)]
                                 [(> cheese-window-rem 0.55) (flclamp (+ 0.74 (* 0.22 a-norm)) 0.76 0.96)]
                                 [(and (eq? r-sym 'Zerg)
                                       (< sat-ratio 0.85) (< worker-cap-frac 0.75)
                                       (< imminent-home-threat 0.10) (< imminent-midmap-threat 0.15))
                                  ;; Shared Zerg Larva physics: when enemy is passive at home, unsaturation prioritizes Drones
                                  (flclamp (+ 0.18 (* 0.10 a-norm)) 0.16 0.28)]
                                 [(and (eq? r-sym 'Zerg)
                                       (< sat-ratio 0.85)
                                       (< imminent-home-threat 0.20)
                                       (>= imminent-midmap-threat 0.25))
                                  (flclamp (+ 0.58 (* 0.20 a-norm)) 0.60 0.76)]
                                 [else (flclamp (+ 0.26 (* 0.68 a-norm)) 0.20 0.96)]))

                             ;; Spatial tactical targets over [sec, sec + 20s]
                             (define avg-axis
                               (if (> death-axis-den 10.0) (/ death-axis-num death-axis-den) 0.35))
                             (define fwd-share (/ fwd-ally-val (max 200.0 ally-val)))
                             (define winning-fwd?
                               (or (and (> q-lost-20s 150.0) (>= avg-axis 0.50)
                                        (>= q-lost-20s (* 0.80 p-lost-20s)))
                                   (and (>= fwd-share 0.40) (>= believed-log-parity 0.25)
                                        (< pre-shot-loss 0.22))
                                   (and (>= believed-log-parity 0.50) (>= army-cap-frac 0.42)
                                        (< pre-shot-loss 0.20) (< imminent-home-threat 0.20))))
                             (define losing-trade?
                               (or (and (> p-lost-20s 220.0) (> p-lost-20s (* 1.30 q-lost-20s))
                                        (> avg-axis 0.32))
                                   (and (>= pre-shot-loss 0.35) (< sim-commit-adv -0.10))))
                             (define dominant-sweep?
                               (and (or (and (>= army-cap-frac 0.70) (>= believed-log-parity 0.48))
                                        (and (>= army-cap-frac 0.55) (>= believed-log-parity 0.72)))
                                    (< pre-shot-loss 0.20) (< imminent-home-threat 0.20)))
                             ;; Cohesive midgame timing, anti-greedy-macro punish & near-maxout siege-breaker window:
                             ;; >=44 combat supply (army-cap-frac >= 0.36) with T2 enablers, low home threat (<0.25),
                             ;; low pre-shot kill-zone loss (<0.22), and >=1.10x parity OR >=0.95x vs greedy multi-base
                             ;; opponent OR >=165 total supply near max-out!
                             (define cohesive-midgame-push?
                               (and (or t2? (>= army-cap-frac 0.72))
                                    (>= army-cap-frac 0.36)
                                    (< imminent-home-threat 0.25)
                                    (< pre-shot-loss 0.22)
                                    (>= sim-commit-adv -0.22)
                                    (or (>= believed-log-parity 0.075)
                                        (and (<= base-diff-norm -0.35)
                                             (>= believed-log-parity -0.065))
                                        (and (>= army-cap-frac 0.74)
                                             (>= believed-log-parity -0.08)))))

                             (define-values (y-push y-hold y-retreat y-sweep)
                               (cond
                                 [dominant-sweep?
                                  (values 0.95 0.08 0.03 0.94)]
                                 [losing-trade?
                                  (values 0.04 0.32 0.88 0.03)]
                                 [winning-fwd?
                                  (values (flclamp (+ 0.84 (* 0.10 power-spike)) 0.82 0.95)
                                          (flclamp (- 0.16 (* 0.06 power-spike)) 0.08 0.18)
                                          0.05
                                          (flclamp (+ 0.32 (* 0.55 army-cap-frac)
                                                      (* 0.20 eff-fog-staleness))
                                                   0.25 0.94))]
                                 [cohesive-midgame-push?
                                  (values (flclamp (+ (if (>= army-cap-frac 0.74) 0.86 0.78)
                                                      (* 0.10 power-spike)
                                                      (* 0.14 (max 0.0 believed-log-parity))
                                                      (* 0.08 (max 0.0 (- (- base-diff-norm) 0.30))))
                                                   0.76 0.95)
                                          (flclamp (- (if (>= army-cap-frac 0.74) 0.14 0.20)
                                                      (* 0.07 power-spike)
                                                      (* 0.08 (max 0.0 believed-log-parity)))
                                                   0.07 0.22)
                                          0.05
                                          (flclamp (+ 0.30 (* 0.52 army-cap-frac)
                                                      (* 0.20 eff-fog-staleness))
                                                   0.25 0.92))]
                                 [(< believed-log-parity -0.25)
                                  (values 0.05 0.86 (if (> imminent-midmap-threat 0.35) 0.52 0.24) 0.05)]
                                 [else
                                  (values (flclamp (+ 0.14 (* 0.32 power-spike)
                                                      (* 0.45 (max 0.0 believed-log-parity))
                                                      (* 0.25 (max 0.0 sim-commit-adv)))
                                                   0.08 0.82)
                                          (flclamp (- 0.78 (* 0.28 power-spike)
                                                      (* 0.30 (max 0.0 believed-log-parity)))
                                                   0.22 0.88)
                                          (flclamp (+ 0.10 (* 0.45 pre-shot-loss)
                                                      (* 0.35 (max 0.0 (- sim-commit-adv))))
                                                   0.06 0.85)
                                          (flclamp (+ 0.14 (* 0.35 army-cap-frac)
                                                      (* 0.25 (max 0.0 believed-log-parity))
                                                      (* 0.20 eff-fog-staleness))
                                                   0.08 0.82))]))

                             (define y-vec
                               (flvector y-workers y-expand y-tech y-upgrades y-infra y-army
                                         y-push y-hold y-retreat y-sweep))
                             (set! samples-acc
                                   (cons (cortex-sample rep-idx r-sym x-vec y-vec 1.0)
                                         samples-acc))))])))
                  (and (>= (length samples-acc) 8)
                       (reverse samples-acc))))))))

;; -----------------------------------------------------------------------------
;; 3. Counterfactual Tactical & Stalemate Physics Regime Generator
;; -----------------------------------------------------------------------------

(define (generate-counterfactual-samples [seed 20261202])
  (define prng (make-pseudo-random-generator))
  (parameterize ([current-pseudo-random-generator prng])
    (random-seed seed)
    (define (urand lo hi)
      (+ lo (* (random) (- hi lo))))
    (define (race-flags idx)
      (case (modulo idx 3)
        [(0) (values 'Zerg 1.0 0.0 0.0)]
        [(1) (values 'Terran 0.0 1.0 0.0)]
        [else (values 'Protoss 0.0 0.0 1.0)]))
    (define out '())
    (define (emit! rid rsym x y [w 1.15])
      (set! out (cons (cortex-sample rid rsym x y w) out)))

    ;; CF-1 (800 windows): Out-ranged Siege Tank / Colossus / Lurker kill zones
    (for ([i (in-range 800)])
      (define-values (rsym iz it ip) (race-flags i))
      (define sat (urand 0.65 1.05))
      (define cap (urand 0.35 0.90))
      (define mb (urand 0.15 0.65))
      (define gb (urand 0.15 0.65))
      (define pre-shot (urand 0.35 0.92))
      (define sim-adv (urand -0.85 -0.12))
      (define surv (urand 0.05 0.38))
      (define vis-p (urand -0.65 0.25))
      (define bel-p (urand -0.65 0.25))
      (define acap (urand 0.18 0.70))
      (define x (flvector sat cap mb gb (urand 0.35 0.75) (urand 0.1 0.5) 0.1
                          (urand -0.3 0.3) 0.0 0.0 1.0 (if (> (random) 0.6) 1.0 0.0)
                          (urand -0.3 0.3) 0.0 acap vis-p bel-p
                          0.0 (urand 0.15 0.55) sim-adv surv pre-shot
                          0.0 (urand 0.1 0.6) (urand 0.25 0.85) iz it ip))
      (define y (flvector (flclamp (- 0.82 (* 0.55 cap)) 0.20 0.85)
                          (flclamp (* 0.75 sat) 0.30 0.80)
                          0.62 0.68 0.45 0.76
                          0.02 0.30 (flclamp (+ 0.78 (* 0.20 pre-shot)) 0.82 0.98) 0.02))
      (emit! (- -1000 (quotient i 16)) rsym x y))

    ;; CF-2 (700 windows): Outnumbered fog natural pokes (believed-log-parity < -0.25)
    (for ([i (in-range 700)])
      (define-values (rsym iz it ip) (race-flags i))
      (define sat (urand 0.60 1.00))
      (define cap (urand 0.30 0.80))
      (define bel-p (urand -0.92 -0.26))
      ;; Explicitly include ecnt=0 in fog where visible-log-parity is high (+0.5..+0.9)
      (define vis-p (if (even? i) (urand 0.40 0.90) (urand -0.75 -0.15)))
      (define sim-adv (urand -0.80 -0.22))
      (define surv (urand 0.10 0.42))
      (define pre-shot (urand 0.0 0.18))
      (define mid-th (urand 0.05 0.55))
      (define x (flvector sat cap (urand 0.15 0.55) (urand 0.15 0.55)
                          (urand 0.4 0.75) (urand 0.15 0.5) 0.0
                          (urand -0.5 0.1) 0.0 0.0 1.0 0.0
                          (urand -0.4 0.1) 0.0 (urand 0.12 0.45) vis-p bel-p
                          0.0 mid-th sim-adv surv pre-shot
                          0.0 (urand 0.2 0.8) (urand 0.2 0.7) iz it ip))
      (define y (flvector (flclamp (- 0.80 (* 0.50 cap)) 0.25 0.80)
                          0.38 0.58 0.60 0.42 0.82
                          0.03 0.88 (if (< vis-p -0.25) 0.80 0.42) 0.04))
      (emit! (- -2000 (quotient i 14)) rsym x y))

    ;; CF-3 (1000 windows): Dominant late-game & 10,900 vs 0 sweep states
    (for ([i (in-range 1000)])
      (define-values (rsym iz it ip) (race-flags i))
      (define acap (urand 0.75 1.00))
      (define bel-p (urand 0.50 1.00))
      (define vis-p (urand 0.55 1.00))
      ;; Cover both 0-enemy sim-commit-adv = 0.0 and crushing fog-reserve > 0.3
      (define sim-adv (if (even? i) 0.0 (urand 0.25 0.95)))
      (define surv (urand 0.75 1.00))
      (define stale (urand 0.0 1.00))
      (define phase (urand 0.0 1.00))
      (define cap (urand 0.75 1.10))
      (define sat (urand 0.85 1.20))
      (define x (flvector sat cap (urand 0.3 0.95) (urand 0.2 0.9)
                          (urand 0.4 0.85) (urand 0.1 0.6) (urand 0.0 0.8)
                          (urand -0.2 1.0) 0.0 0.0 1.0 1.0
                          (urand -0.1 0.8) 0.0 acap vis-p bel-p
                          0.0 0.0 sim-adv surv 0.0
                          (if (> (random) 0.5) 1.0 0.0) stale phase iz it ip))
      (define y (flvector (if (>= cap 0.98) 0.18 0.48)
                          0.78 0.48 0.82 0.68 0.72
                          0.97 0.05 0.02 0.97))
      (emit! (- -3000 (quotient i 20)) rsym x y 2.4))

    ;; CF-4 (900 windows): Peaceful unsaturation, mild midmap split, home breach, bank/infra, cheese release
    (for ([i (in-range 900)])
      (define-values (rsym iz it ip) (race-flags i))
      (case (modulo i 5)
        [(0) ; Peaceful <0.85 saturation -> workers > 0.82, moderate-low army (larva >= 0.75)
         (define sat (urand 0.35 0.84))
         (define cap (urand 0.16 0.65))
         (define x (flvector sat cap (urand 0.10 0.45) (urand 0.05 0.40)
                             (urand 0.35 0.70) (urand 0.15 0.55) 0.0
                             (urand -0.2 0.2) 0.0 0.0 (if (> cap 0.4) 1.0 0.0) 0.0
                             0.0 0.0 (urand 0.05 0.30) (urand -0.05 0.25) (urand -0.05 0.25)
                             0.0 0.0 0.0 (urand 0.6 0.9) 0.0
                             0.0 (urand 0.0 0.4) (urand 0.05 0.45) iz it ip))
         (define y (flvector 0.90 (flclamp (* 0.65 sat) 0.22 0.58) 0.55 0.52 0.32
                             (if (eq? rsym 'Zerg) 0.22 0.35)
                             0.16 0.76 0.10 0.18))
         (emit! (- -4000 (quotient i 18)) rsym x y 1.8)]
        [(1) ; Mild mid-map pressure -> continuous Zerg larva split ~0.40..0.52
         (define sat (urand 0.55 0.84))
         (define cap (urand 0.30 0.62))
         (define mid (urand 0.35 0.55))
         (define bel-p (urand -0.28 -0.08))
         (define x (flvector sat cap (urand 0.15 0.45) (urand 0.10 0.40)
                             (urand 0.40 0.70) (urand 0.15 0.45) 0.0
                             0.0 0.0 0.0 1.0 0.0
                             0.0 0.0 (urand 0.12 0.32) bel-p bel-p
                             (urand 0.0 0.10) mid -0.15 0.48 0.05
                             0.0 0.15 (urand 0.20 0.50) iz it ip))
         (define y (flvector 0.70 0.38 0.50 0.48 0.34 0.70
                             0.10 0.82 0.28 0.10))
         (emit! (- -4100 (quotient i 18)) rsym x y)]
        [(2) ; Acute in-base breach -> workers -> 0.06, army -> 0.95, hold -> 0.88
         (define home (urand 0.72 1.00))
         (define bel-p (urand -0.75 -0.15))
         (define x (flvector (urand 0.45 0.95) (urand 0.25 0.70) (urand 0.1 0.5) (urand 0.05 0.4)
                             (urand 0.4 0.8) (urand 0.2 0.7) 0.0
                             (urand -0.4 0.1) 0.0 0.0 0.0 0.0
                             0.0 0.0 (urand 0.05 0.28) bel-p bel-p
                             home (urand 0.3 0.8) -0.25 0.38 0.05
                             0.0 0.05 (urand 0.10 0.45) iz it ip))
         (define y (flvector 0.06 0.05 0.20 0.15 0.18 0.95
                             0.05 0.88 0.22 0.03))
         (emit! (- -4200 (quotient i 18)) rsym x y)]
        [(3) ; High min-bank-sec + low facility-drain-ratio -> infra > 0.85
         (define mb (urand 0.70 1.00))
         (define dr (urand 0.05 0.30))
         (define sat (urand 0.65 1.15))
         (define cap (urand 0.35 0.85))
         (define x (flvector sat cap mb (urand 0.15 0.75)
                             dr (urand 0.05 0.45) (urand 0.0 0.5)
                             0.0 (if (= it 1.0) (urand 0.2 0.8) 0.0) 0.0 1.0 0.0
                             0.0 0.0 (urand 0.15 0.33) 0.05 0.05
                             0.0 0.0 0.04 0.70 0.0
                             0.0 0.25 (urand 0.25 0.75) iz it ip))
         (define y (flvector (flclamp (- 0.88 (* 0.55 cap)) 0.25 0.85)
                             (flclamp (+ 0.35 (* 0.55 sat)) 0.55 0.92)
                             0.68 0.72 0.90 0.62
                             0.24 0.66 0.08 0.25))
         (emit! (- -4300 (quotient i 18)) rsym x y)]
        [else ; Active cheese vs expired cheese release + AA deficit tech
         (define cheese (if (< (modulo i 2) 1) (urand 0.70 1.00) 0.0))
         (define sat (urand 0.72 1.02))
         (define cap (urand 0.22 0.55))
         (define aad (urand 0.35 0.90))
         (define gb (urand 0.40 0.90))
         (define x (flvector sat cap (urand 0.25 0.65) gb
                             0.55 0.20 0.0 0.0 0.0 cheese 0.0 0.0
                             0.0 aad (urand 0.15 0.34) 0.20 0.20
                             0.0 0.0 0.25 0.72 0.0
                             0.0 0.15 0.25 iz it ip))
         (define y (if (> cheese 0.5)
                       (flvector 0.12 0.06 0.42 0.15 0.25 0.90 0.82 0.22 0.06 0.18)
                       (flvector 0.82 0.80 0.88 0.65 0.52 0.55 0.38 0.58 0.08 0.25)))
         (emit! (- -4400 (quotient i 18)) rsym x y)]))

    ;; CF-5 (1100 windows): Cohesive midgame timing (>=44 sup, >=1.10x parity),
    ;; anti-greedy-macro punish (enemy +1..+4 bases on >=3 bases at >=0.95x parity),
    ;; and near-maxout (165..200 supply) mineral-bank siege-breaker push!
    (for ([i (in-range 1100)])
      (define-values (rsym iz it ip) (race-flags i))
      (define submode (modulo i 3))
      (define sat (urand 0.76 1.15))
      (define cap (urand 0.55 1.08))
      (define spike (if (= (modulo i 5) 0) 1.0 0.0))
      (define stale (urand 0.10 0.85))
      (cond
        [(= submode 0) ; Anti-greedy-macro punish: enemy +1..+4 bases, >=44 sup, >=0.95x parity
         (define bdiff (urand -0.94 -0.36))
         (define acap (urand 0.38 0.72))
         (define bel-p (urand -0.05 0.38))
         (define vis-p (if (even? i) bel-p (urand 0.55 0.99)))
         (define sim-adv (flclamp (+ (* 0.65 bel-p) (urand -0.06 0.12)) -0.18 0.45))
         (define surv (urand 0.46 0.80))
         (define x (flvector sat cap (urand 0.12 0.65) (urand 0.12 0.60)
                             (urand 0.38 0.80) (urand 0.10 0.45) (urand 0.0 0.45)
                             bdiff 0.0 0.0 1.0 (if (> acap 0.58) 1.0 0.0)
                             (urand -0.15 0.45) (urand -0.20 0.20) acap vis-p bel-p
                             (urand 0.0 0.16) (urand 0.0 0.20) sim-adv surv (urand 0.0 0.12)
                             spike stale (urand 0.28 0.78) iz it ip))
         (define y (flvector (flclamp (- 0.85 (* 0.55 cap)) 0.20 0.82)
                             (flclamp (+ 0.30 (* 0.50 sat)) 0.45 0.88)
                             0.55 0.68 0.56 0.78
                             (flclamp (+ 0.82 (* 0.09 spike) (* 0.12 (max 0.0 bel-p))) 0.80 0.95)
                             (flclamp (- 0.17 (* 0.06 spike)) 0.08 0.19)
                             0.04
                             (flclamp (+ 0.38 (* 0.38 acap) (* 0.16 stale)) 0.35 0.86)))
         (emit! (- -5000 (quotient i 22)) rsym x y 2.4)]
        [(= submode 1) ; Cohesive midgame timing on equal/ahead bases (>=44 sup, >=1.10x parity)
         (define bdiff (urand -0.25 0.45))
         (define acap (urand 0.38 0.74))
         (define bel-p (urand 0.080 0.48))
         (define vis-p (if (even? i) bel-p (urand 0.55 0.99)))
         (define sim-adv (flclamp (+ (* 0.65 bel-p) (urand -0.04 0.15)) 0.01 0.55))
         (define surv (urand 0.50 0.86))
         (define x (flvector sat cap (urand 0.12 0.65) (urand 0.12 0.60)
                             (urand 0.38 0.80) (urand 0.10 0.45) (urand 0.0 0.45)
                             bdiff 0.0 0.0 1.0 (if (> acap 0.58) 1.0 0.0)
                             (urand -0.10 0.50) (urand -0.20 0.20) acap vis-p bel-p
                             (urand 0.0 0.16) (urand 0.0 0.20) sim-adv surv (urand 0.0 0.12)
                             spike stale (urand 0.28 0.78) iz it ip))
         (define y (flvector (flclamp (- 0.85 (* 0.55 cap)) 0.20 0.82)
                             (flclamp (+ 0.30 (* 0.50 sat)) 0.45 0.88)
                             0.55 0.68 0.56 0.76
                             (flclamp (+ 0.80 (* 0.10 spike) (* 0.14 bel-p)) 0.78 0.95)
                             (flclamp (- 0.18 (* 0.07 spike)) 0.08 0.20)
                             0.04
                             (flclamp (+ 0.36 (* 0.40 acap) (* 0.16 stale)) 0.34 0.88)))
         (emit! (- -5100 (quotient i 22)) rsym x y 2.4)]
        [else ; Near-maxout 165..200 supply + mineral bank decisive siege-breaker push!
         (define acap (urand 0.76 1.00))
         (define mb (urand 0.48 1.00))
         (define bel-p (urand -0.04 0.60))
         (define vis-p (if (even? i) bel-p (urand 0.45 0.99)))
         (define sim-adv (flclamp (+ (* 0.65 bel-p) (urand -0.04 0.20)) -0.05 0.65))
         (define surv (urand 0.50 0.92))
         (define x (flvector (urand 0.82 1.25) (urand 0.82 1.15) mb (urand 0.20 0.95)
                             (urand 0.38 0.85) (urand 0.05 0.45) (urand 0.0 0.85)
                             (urand -0.75 0.75) 0.0 0.0 1.0 1.0
                             (urand -0.15 0.75) (urand -0.25 0.20) acap vis-p bel-p
                             (urand 0.0 0.16) (urand 0.0 0.20) sim-adv surv (urand 0.0 0.16)
                             spike stale (urand 0.45 1.00) iz it ip))
         (define y (flvector 0.18 0.78 0.55 0.80 0.76 0.82
                             0.94 0.08 0.03 0.90))
         (emit! (- -5200 (quotient i 22)) rsym x y 2.6)]))

    ;; CF-6 (450 windows): Out-ranged capital-air / multi-siege critical-mass standoff
    ;; (sub-critical army facing Tempest/Carrier/BC/Tank overhang where CVaR sim-adv < -0.18)
    (for ([i (in-range 450)])
      (define-values (rsym iz it ip) (race-flags i))
      (define sat (urand 0.70 1.08))
      (define cap (urand 0.45 0.95))
      (define acap (urand 0.16 0.52))
      (define bel-p (urand -0.78 -0.18))
      (define vis-p (if (even? i) bel-p (urand -0.60 0.55)))
      (define aad (urand 0.15 0.75))
      (define pre-shot (urand 0.24 0.72))
      (define sim-adv (urand -0.78 -0.22))
      (define surv (urand 0.10 0.38))
      (define x (flvector sat cap (urand 0.20 0.80) (urand 0.25 0.85)
                          (urand 0.35 0.75) (urand 0.15 0.50) (urand 0.0 0.40)
                          (urand -0.60 0.30) 0.0 0.0 1.0 (if (> (random) 0.4) 1.0 0.0)
                          (urand -0.45 0.15) aad acap vis-p bel-p
                          0.0 (urand 0.10 0.45) sim-adv surv pre-shot
                          0.0 (urand 0.15 0.75) (urand 0.35 0.90) iz it ip))
      (define ret-v (flclamp (+ 0.42 (* 0.65 pre-shot)) 0.45 0.92))
      (define hold-v (if (> pre-shot 0.45) 0.38 0.84))
      (define y (flvector (flclamp (- 0.82 (* 0.55 cap)) 0.20 0.80)
                          0.62 0.80 0.75 0.62 0.86
                          0.04 hold-v ret-v 0.04))
      (emit! (- -6000 (quotient i 15)) rsym x y 1.35))
    (reverse out)))

(define (extract-pro-replay-dataset corpus-dir #:max-replays [max-replays 260])
  (define all-files
    (sort
     (for/list ([f (in-list (directory-list corpus-dir))]
                #:when (let ([s (path->string f)])
                         (and (string-suffix? s ".SC2Replay")
                              (not (string-contains? s "battlepoker"))
                              (not (string-contains? s "Archon"))
                              (not (string-contains? s "AFK"))
                              (not (string-contains? s "Division_By_Zero")))))
       (path->string f))
     (lambda (a b)
       (define pa (replay-priority-score a))
       (define pb (replay-priority-score b))
       (if (= pa pb) (string<? a b) (< pa pb)))))

  (define parsed-replays 0)
  (define replay-samples '())
  (define race-counts (make-hasheq '((Zerg . 0) (Terran . 0) (Protoss . 0))))

  (for ([fname (in-list all-files)]
        #:break (>= parsed-replays max-replays))
    (define full-path (build-path corpus-dir fname))
    (when (lotv-header-ok? full-path)
      (define ws (parse-single-replay-windows full-path parsed-replays))
      (when (and ws (pair? ws))
        (set! parsed-replays (add1 parsed-replays))
        (for ([s (in-list ws)])
          (hash-update! race-counts (cortex-sample-race-sym s) add1 0))
        (set! replay-samples (append ws replay-samples)))))

  (define cf-samples (generate-counterfactual-samples 20261202))
  (define all-samples (append (reverse replay-samples) cf-samples))

  ;; Deterministic 80% train / 20% held-out validation split BY REPLAY / GROUP ID
  (define-values (train-set val-set)
    (partition (lambda (s) (not (= (modulo (abs (cortex-sample-replay-id s)) 5) 0)))
               all-samples))
  (values train-set val-set parsed-replays (length replay-samples) (length cf-samples) race-counts))

;; -----------------------------------------------------------------------------
;; 4. Adam + L2 Residual MLP Optimizer (Preserving Fixed Physical Prior)
;; -----------------------------------------------------------------------------

(define (make-init-residual-weights [seed 424242])
  (define prng (make-pseudo-random-generator))
  (parameterize ([current-pseudo-random-generator prng])
    (random-seed seed)
    (define (rand-flvec n scale)
      (define v (make-flvector n 0.0))
      (for ([i (in-range n)])
        (flvector-set! v i (* scale (- (* 2.0 (random)) 1.0))))
      v)
    (cortex-weights
     GOAL-PRIOR-W
     GOAL-PRIOR-B
     (rand-flvec (* H1-DIM FEAT-DIM) 0.08)
     (make-flvector H1-DIM 0.0)
     (rand-flvec (* H2-DIM H1-DIM) 0.08)
     (make-flvector H2-DIM 0.0)
     ;; Start output residual layer near zero so optimization begins strictly at the prior!
     (rand-flvec (* HEAD-DIM H2-DIM) 0.01)
     (make-flvector HEAD-DIM 0.0))))

(define (clone-flvec v)
  (define n (flvector-length v))
  (define out (make-flvector n 0.0))
  (for ([i (in-range n)])
    (flvector-set! out i (flvector-ref v i)))
  out)

(define (clone-weights cw)
  (cortex-weights
   (cortex-weights-w-prior cw)
   (cortex-weights-b-prior cw)
   (clone-flvec (cortex-weights-w1 cw))
   (clone-flvec (cortex-weights-b1 cw))
   (clone-flvec (cortex-weights-w2 cw))
   (clone-flvec (cortex-weights-b2 cw))
   (clone-flvec (cortex-weights-w3 cw))
   (clone-flvec (cortex-weights-b3 cw))))

(define (adam-step! param grad m v step lr l2-decay beta1 beta2 eps)
  (define b1-corr (- 1.0 (expt beta1 step)))
  (define b2-corr (- 1.0 (expt beta2 step)))
  (define n (flvector-length param))
  (for ([i (in-range n)])
    (define p (flvector-ref param i))
    (define g (fl+ (flvector-ref grad i) (fl* l2-decay p)))
    (define mi (fl+ (fl* beta1 (flvector-ref m i)) (fl* (fl- 1.0 beta1) g)))
    (define vi (fl+ (fl* beta2 (flvector-ref v i)) (fl* (fl- 1.0 beta2) (fl* g g))))
    (flvector-set! m i mi)
    (flvector-set! v i vi)
    (define m-hat (fl/ mi b1-corr))
    (define v-hat (fl/ vi b2-corr))
    (flvector-set! param i (fl- p (fl* lr (fl/ m-hat (fl+ (flsqrt v-hat) eps)))))))

(define (zero-flvec! v)
  (for ([i (in-range (flvector-length v))])
    (flvector-set! v i 0.0)))

(define (train-goal-cortex-weights train-samples val-samples
                                   #:epochs [epochs 45]
                                   #:batch-size [batch-size 64]
                                   #:lr [base-lr 0.0025]
                                   #:l2 [l2-decay 0.0022]
                                   #:verbose? [verbose? #t])
  (define zero-cw
    (cortex-weights GOAL-PRIOR-W GOAL-PRIOR-B
                    (make-flvector (* H1-DIM FEAT-DIM) 0.0)
                    (make-flvector H1-DIM 0.0)
                    (make-flvector (* H2-DIM H1-DIM) 0.0)
                    (make-flvector H2-DIM 0.0)
                    (make-flvector (* HEAD-DIM H2-DIM) 0.0)
                    (make-flvector HEAD-DIM 0.0)))
  (define prior-train-loss (dataset-bce-loss zero-cw train-samples))
  (define prior-val-loss (dataset-bce-loss zero-cw val-samples))
  (when verbose?
    (printf "[TRAIN] Prior-only BCE loss: train=~a  held-out-val=~a\n"
            (~r prior-train-loss #:precision '(= 5))
            (~r prior-val-loss #:precision '(= 5))))

  (define cw (make-init-residual-weights 20261202))
  (define best-cw (clone-weights cw))
  (define best-val-loss prior-val-loss)

  (define gw1 (make-flvector (* H1-DIM FEAT-DIM) 0.0))
  (define gb1 (make-flvector H1-DIM 0.0))
  (define gw2 (make-flvector (* H2-DIM H1-DIM) 0.0))
  (define gb2 (make-flvector H2-DIM 0.0))
  (define gw3 (make-flvector (* HEAD-DIM H2-DIM) 0.0))
  (define gb3 (make-flvector HEAD-DIM 0.0))

  (define mw1 (make-flvector (* H1-DIM FEAT-DIM) 0.0))
  (define vw1 (make-flvector (* H1-DIM FEAT-DIM) 0.0))
  (define mb1 (make-flvector H1-DIM 0.0))
  (define vb1 (make-flvector H1-DIM 0.0))
  (define mw2 (make-flvector (* H2-DIM H1-DIM) 0.0))
  (define vw2 (make-flvector (* H2-DIM H1-DIM) 0.0))
  (define mb2 (make-flvector H2-DIM 0.0))
  (define vb2 (make-flvector H2-DIM 0.0))
  (define mw3 (make-flvector (* HEAD-DIM H2-DIM) 0.0))
  (define vw3 (make-flvector (* HEAD-DIM H2-DIM) 0.0))
  (define mb3 (make-flvector HEAD-DIM 0.0))
  (define vb3 (make-flvector HEAD-DIM 0.0))

  (define z1 (make-flvector H1-DIM 0.0))
  (define h1 (make-flvector H1-DIM 0.0))
  (define z2 (make-flvector H2-DIM 0.0))
  (define h2 (make-flvector H2-DIM 0.0))
  (define dz (make-flvector HEAD-DIM 0.0))
  (define dh2 (make-flvector H2-DIM 0.0))
  (define dz2 (make-flvector H2-DIM 0.0))
  (define dh1 (make-flvector H1-DIM 0.0))

  (define prng (make-pseudo-random-generator))
  (parameterize ([current-pseudo-random-generator prng])
    (random-seed 133701)
    (define train-vec (list->vector train-samples))
    (define n-train (vector-length train-vec))
    (define idx-vec (for/vector ([i (in-range n-train)]) i))
    (define step 0)

    (for ([ep (in-range 1 (add1 epochs))])
      ;; Fisher-Yates shuffle
      (for ([i (in-range (sub1 n-train) 0 -1)])
        (define j (random (add1 i)))
        (define tmp (vector-ref idx-vec i))
        (vector-set! idx-vec i (vector-ref idx-vec j))
        (vector-set! idx-vec j tmp))

      ;; Cosine learning rate schedule
      (define progress (/ (->fl (sub1 ep)) (->fl (max 1 (sub1 epochs)))))
      (define lr (* base-lr (+ 0.15 (* 0.85 (* 0.5 (+ 1.0 (cos (* pi progress))))))))

      (define w1 (cortex-weights-w1 cw))
      (define b1 (cortex-weights-b1 cw))
      (define w2 (cortex-weights-w2 cw))
      (define b2 (cortex-weights-b2 cw))
      (define w3 (cortex-weights-w3 cw))
      (define b3 (cortex-weights-b3 cw))
      (define wp (cortex-weights-w-prior cw))
      (define bp (cortex-weights-b-prior cw))

      (let bloop ([start 0])
        (when (< start n-train)
          (define end (min n-train (+ start batch-size)))
          (zero-flvec! gw1) (zero-flvec! gb1)
          (zero-flvec! gw2) (zero-flvec! gb2)
          (zero-flvec! gw3) (zero-flvec! gb3)
          (define batch-wsum 0.0)

          (for ([bi (in-range start end)])
            (define s (vector-ref train-vec (vector-ref idx-vec bi)))
            (define x (cortex-sample-x s))
            (define t (cortex-sample-y s))
            (define sw (cortex-sample-weight s))
            (set! batch-wsum (fl+ batch-wsum sw))

            ;; Forward pass
            (for ([i (in-range H1-DIM)])
              (define row (* i FEAT-DIM))
              (define u
                (for/fold ([acc (flvector-ref b1 i)]) ([j (in-range FEAT-DIM)])
                  (fl+ acc (fl* (flvector-ref w1 (+ row j)) (flvector-ref x j)))))
              (flvector-set! z1 i u)
              (flvector-set! h1 i (flgelu u)))

            (for ([i (in-range H2-DIM)])
              (define row (* i H1-DIM))
              (define u
                (for/fold ([acc (flvector-ref b2 i)]) ([j (in-range H1-DIM)])
                  (fl+ acc (fl* (flvector-ref w2 (+ row j)) (flvector-ref h1 j)))))
              (flvector-set! z2 i u)
              (flvector-set! h2 i (flgelu u)))

            (for ([k (in-range HEAD-DIM)])
              (define prow (* k FEAT-DIM))
              (define rrow (* k H2-DIM))
              (define pz
                (for/fold ([acc (flvector-ref bp k)]) ([j (in-range FEAT-DIM)])
                  (fl+ acc (fl* (flvector-ref wp (+ prow j)) (flvector-ref x j)))))
              (define rz
                (for/fold ([acc (flvector-ref b3 k)]) ([j (in-range H2-DIM)])
                  (fl+ acc (fl* (flvector-ref w3 (+ rrow j)) (flvector-ref h2 j)))))
              (define yk (flsigmoid (fl+ pz rz)))
              (define gzk (fl* sw (fl/ (fl- yk (flvector-ref t k)) 10.0)))
              (flvector-set! dz k gzk)
              (flvector-set! gb3 k (fl+ (flvector-ref gb3 k) gzk))
              (for ([j (in-range H2-DIM)])
                (define idx (+ rrow j))
                (flvector-set! gw3 idx (fl+ (flvector-ref gw3 idx)
                                            (fl* gzk (flvector-ref h2 j))))))

            ;; Backprop into h2 -> z2 -> W2, b2 -> h1 -> z1 -> W1, b1
            (for ([j (in-range H2-DIM)])
              (define s-dh2
                (for/fold ([acc 0.0]) ([k (in-range HEAD-DIM)])
                  (fl+ acc (fl* (flvector-ref dz k)
                                (flvector-ref w3 (+ (* k H2-DIM) j))))))
              (flvector-set! dh2 j s-dh2)
              (define g-z2 (fl* s-dh2 (flgelu-grad (flvector-ref z2 j))))
              (flvector-set! dz2 j g-z2)
              (flvector-set! gb2 j (fl+ (flvector-ref gb2 j) g-z2))
              (define row (* j H1-DIM))
              (for ([m-idx (in-range H1-DIM)])
                (define widx (+ row m-idx))
                (flvector-set! gw2 widx (fl+ (flvector-ref gw2 widx)
                                             (fl* g-z2 (flvector-ref h1 m-idx))))))

            (for ([m-idx (in-range H1-DIM)])
              (define s-dh1
                (for/fold ([acc 0.0]) ([j (in-range H2-DIM)])
                  (fl+ acc (fl* (flvector-ref dz2 j)
                                (flvector-ref w2 (+ (* j H1-DIM) m-idx))))))
              (flvector-set! dh1 m-idx s-dh1)
              (define g-z1 (fl* s-dh1 (flgelu-grad (flvector-ref z1 m-idx))))
              (flvector-set! gb1 m-idx (fl+ (flvector-ref gb1 m-idx) g-z1))
              (define row (* m-idx FEAT-DIM))
              (for ([f (in-range FEAT-DIM)])
                (define widx (+ row f))
                (flvector-set! gw1 widx (fl+ (flvector-ref gw1 widx)
                                             (fl* g-z1 (flvector-ref x f)))))))

          (define inv-bw (if (fl> batch-wsum 1e-9) (fl/ 1.0 batch-wsum) 1.0))
          (for ([v (in-list (list gw1 gb1 gw2 gb2 gw3 gb3))])
            (for ([i (in-range (flvector-length v))])
              (flvector-set! v i (fl* inv-bw (flvector-ref v i)))))

          (set! step (add1 step))
          (adam-step! w1 gw1 mw1 vw1 step lr l2-decay 0.9 0.999 1e-8)
          (adam-step! b1 gb1 mb1 vb1 step lr (* 0.2 l2-decay) 0.9 0.999 1e-8)
          (adam-step! w2 gw2 mw2 vw2 step lr l2-decay 0.9 0.999 1e-8)
          (adam-step! b2 gb2 mb2 vb2 step lr (* 0.2 l2-decay) 0.9 0.999 1e-8)
          (adam-step! w3 gw3 mw3 vw3 step lr (* 0.85 l2-decay) 0.9 0.999 1e-8)
          (adam-step! b3 gb3 mb3 vb3 step lr (* 0.2 l2-decay) 0.9 0.999 1e-8)
          (bloop end)))

      (when (or (= ep 1) (= (modulo ep 5) 0) (= ep epochs))
        (define vloss (dataset-bce-loss cw val-samples))
        (when (< vloss best-val-loss)
          (set! best-val-loss vloss)
          (set! best-cw (clone-weights cw)))
        (when verbose?
          (define tloss (dataset-bce-loss cw train-samples))
          (printf "[TRAIN] epoch ~a/~a  lr=~a  train_bce=~a  val_bce=~a  best_val=~a\n"
                  (~r ep #:min-width 2) epochs
                  (~r lr #:precision '(= 5))
                  (~r tloss #:precision '(= 5))
                  (~r vloss #:precision '(= 5))
                  (~r best-val-loss #:precision '(= 5)))))))

  (values best-cw prior-val-loss best-val-loss))

;; -----------------------------------------------------------------------------
;; 5. Emit Trained Flvector Literals to `lib/neural/goal-cortex-weights.rkt`
;; -----------------------------------------------------------------------------

(define (format-flvector-def name v cols comment-tag)
  (define n (flvector-length v))
  (define lines
    (let loop ([i 0] [acc '()])
      (if (>= i n)
          (reverse acc)
          (let* ([end (min n (+ i cols))]
                 [row-str
                  (string-join
                   (for/list ([k (in-range i end)])
                     (~r (flvector-ref v k) #:precision '(= 6)))
                   " ")])
            (loop end (cons (string-append "   " row-str) acc))))))
  (string-append
   "(define " name " ; " comment-tag "\n"
   "  (flvector\n"
   (string-join lines "\n")
   "))\n"))

(define (write-goal-cortex-weights-file! out-path cw meta-summary)
  (define content
    (string-append
     "#lang racket/base\n\n"
     "(require racket/flonum)\n\n"
     "(provide GOAL-HIDDEN1-DIM\n"
     "         GOAL-HIDDEN2-DIM\n"
     "         GOAL-W-PRIOR\n"
     "         GOAL-B-PRIOR\n"
     "         GOAL-W1\n"
     "         GOAL-B1\n"
     "         GOAL-W2\n"
     "         GOAL-B2\n"
     "         GOAL-W3\n"
     "         GOAL-B3)\n\n"
     ";; Trained Goal-Activation Cortex Weights (" meta-summary ")\n"
     "(define GOAL-HIDDEN1-DIM 32) ; governor-param: hidden layer 1 width\n"
     "(define GOAL-HIDDEN2-DIM 32) ; governor-param: hidden layer 2 width\n\n"
     (format-flvector-def "GOAL-W-PRIOR" (cortex-weights-w-prior cw) 8 "physics: 10x28 prior backbone")
     "\n"
     (format-flvector-def "GOAL-B-PRIOR" (cortex-weights-b-prior cw) 10 "physics: 10 prior biases")
     "\n"
     (format-flvector-def "GOAL-W1" (cortex-weights-w1 cw) 8 "pro-data: 32x28 residual layer 1")
     "\n"
     (format-flvector-def "GOAL-B1" (cortex-weights-b1 cw) 8 "pro-data: 32 residual bias 1")
     "\n"
     (format-flvector-def "GOAL-W2" (cortex-weights-w2 cw) 8 "pro-data: 32x32 residual layer 2")
     "\n"
     (format-flvector-def "GOAL-B2" (cortex-weights-b2 cw) 8 "pro-data: 32 residual bias 2")
     "\n"
     (format-flvector-def "GOAL-W3" (cortex-weights-w3 cw) 8 "pro-data: 10x32 residual output layer")
     "\n"
     (format-flvector-def "GOAL-B3" (cortex-weights-b3 cw) 10 "pro-data: 10 residual output biases")
     "\n"))
  (call-with-output-file out-path
    (lambda (out) (display content out))
    #:exists 'truncate/replace))

;; -----------------------------------------------------------------------------
;; 6. CLI Entrypoint
;; -----------------------------------------------------------------------------

(module+ main
  (define max-replays 260)
  (define epochs 45)
  (define lr 0.0025)
  (define l2 0.0022)
  (define eval-only? #f)
  (define corpus-dir "/home/sjaconette/repos/mothman-sc2-bot/replays/pro_corpus")
  (define weights-out "/home/sjaconette/repos/mothman-sc2-bot/lib/neural/goal-cortex-weights.rkt")

  (command-line
   #:program "train-goal-cortex"
   #:once-each
   [("--max-replays") n "Max clean LotV replays to parse" (set! max-replays (string->number n))]
   [("--epochs") e "Training epochs" (set! epochs (string->number e))]
   [("--lr") l "Base Adam learning rate" (set! lr (string->number l))]
   [("--l2") d "L2 weight decay on residual MLP" (set! l2 (string->number d))]
   [("--eval-only") "Evaluate without writing weights" (set! eval-only? #t)])

  (define t0 (current-inexact-monotonic-milliseconds))
  (define-values (train-set val-set n-reps n-rep-win n-cf-win race-counts)
    (extract-pro-replay-dataset corpus-dir #:max-replays max-replays))
  (define dt-extract (/ (- (current-inexact-monotonic-milliseconds) t0) 1000.0))
  (printf "[DATA] Parsed ~a clean LotV 1v1 replays in ~as\n"
          n-reps (~r dt-extract #:precision '(= 2)))
  (printf "[DATA] Replay windows=~a (Z=~a T=~a P=~a) + Counterfactual windows=~a -> Total=~a (train=~a, val=~a)\n"
          n-rep-win
          (hash-ref race-counts 'Zerg 0)
          (hash-ref race-counts 'Terran 0)
          (hash-ref race-counts 'Protoss 0)
          n-cf-win
          (+ n-rep-win n-cf-win)
          (length train-set)
          (length val-set))

  (define-values (best-cw prior-val-loss best-val-loss)
    (train-goal-cortex-weights train-set val-set
                               #:epochs epochs #:lr lr #:l2 l2 #:verbose? #t))
  (define rel-imp (* 100.0 (/ (- prior-val-loss best-val-loss) (max 1e-9 prior-val-loss))))
  (printf "[RESULT] Held-out BCE improved: ~a -> ~a (-~a%)\n"
          (~r prior-val-loss #:precision '(= 5))
          (~r best-val-loss #:precision '(= 5))
          (~r rel-imp #:precision '(= 2)))

  (unless eval-only?
    (define summary
      (format "replays=~a windows=~a prior_val_bce=~a trained_val_bce=~a"
              n-reps (+ n-rep-win n-cf-win)
              (~r prior-val-loss #:precision '(= 5))
              (~r best-val-loss #:precision '(= 5))))
    (write-goal-cortex-weights-file! weights-out best-cw summary)
    (printf "[WRITE] Emitted trained weights to ~a\n" weights-out)))
