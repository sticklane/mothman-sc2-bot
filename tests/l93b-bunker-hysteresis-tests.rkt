#lang racket/base

(require racket/list
         (only-in "../lib/plan/situational-counter.rkt"
                  evaluate-situational-counter-plan
                  situational-counter-plan-primary-situation
                  situational-counter-plan-ability-actions)
         (only-in "../lib/plan/static-defense.rkt"
                  plan-bunker-tactics
                  reset-bunker-hysteresis-state!))

(define pass-cnt 0)
(define fail-cnt 0)

(define (check! name pred [detail ""])
  (if pred
      (set! pass-cnt (add1 pass-cnt))
      (begin
        (set! fail-cnt (add1 fail-cnt))
        (eprintf "FAIL [~a] ~a\n" name detail))))

(define (has-act? acts head [bid #f])
  (and (ormap (lambda (a)
                (and (pair? a)
                     (eq? (car a) head)
                     (or (not bid) (and (pair? (cdr a)) (= (cadr a) bid)))))
              acts)
       #t))

(define (mk-u id type x y
              #:hp [hp 100.0]
              #:max-hp [max-hp hp]
              #:bp [bp 1.0]
              #:cargo [cargo 0]
              #:cap [cap 4])
  (hash 'id id 'type type 'x x 'y y 'hp hp 'max-hp max-hp
        'build-progress bp 'cargo-space-taken cargo 'cargo-space-max cap))

;; ---------------------------------------------------------------------------
;; 1. situational-counter.rkt: bunker-load gated on enemy <= 9.5t of Bunker
;; ---------------------------------------------------------------------------

;; 1a. Cannon contain at 12.0t (> 9.5t) must NOT emit bunker-load
(let ()
  (define obs-far
    (hash 'race 'Terran 'enemy-race 'Protoss 'frame 4200
          'live-obs? #t 'base-x 32.0 'base-y 32.0 'enemy-x 150.0 'enemy-y 150.0
          'ally-units (list (mk-u 201 'marine 44.0 32.0 #:hp 45.0))
          'ally-buildings (list (mk-u 100 'command-center 32.0 32.0 #:hp 1500.0)
                                (mk-u 101 'bunker 45.0 32.0 #:hp 400.0 #:cargo 0))
          'enemy-units (list (mk-u 301 'probe 57.0 32.0 #:hp 20.0))
          'enemy-buildings (list (mk-u 401 'photon-cannon 57.0 32.0 #:hp 150.0)
                                 (mk-u 402 'pylon 58.0 33.0 #:hp 200.0))))
  (define plan-far (evaluate-situational-counter-plan obs-far 'Terran 'Protoss 4200))
  (check! "1a-sit-cannon-contain-primary"
          (eq? (situational-counter-plan-primary-situation plan-far)
               'enemy-cannon-or-bunker-contain)
          (format "sit=~a" (situational-counter-plan-primary-situation plan-far)))
  (check! "1a-sit-no-bunker-load-beyond-9.5t"
          (not (has-act? (situational-counter-plan-ability-actions plan-far) 'bunker-load))
          (format "acts=~a" (situational-counter-plan-ability-actions plan-far))))

;; 1b. Enemy unit within 9.0t (<= 9.5t) of completed non-full Bunker emits bunker-load
(let ()
  (define obs-near-u
    (hash 'race 'Terran 'enemy-race 'Protoss 'frame 4200
          'live-obs? #t 'base-x 32.0 'base-y 32.0 'enemy-x 150.0 'enemy-y 150.0
          'ally-units (list (mk-u 201 'marine 44.0 32.0 #:hp 45.0))
          'ally-buildings (list (mk-u 100 'command-center 32.0 32.0 #:hp 1500.0)
                                (mk-u 101 'bunker 45.0 32.0 #:hp 400.0 #:cargo 0))
          'enemy-units (list (mk-u 301 'zealot 54.0 32.0 #:hp 100.0))
          'enemy-buildings (list (mk-u 401 'photon-cannon 57.0 32.0 #:hp 150.0))))
  (define plan-near-u (evaluate-situational-counter-plan obs-near-u 'Terran 'Protoss 4200))
  (check! "1b-sit-bunker-load-enemy-unit-within-9.5t"
          (has-act? (situational-counter-plan-ability-actions plan-near-u) 'bunker-load 101)
          (format "acts=~a" (situational-counter-plan-ability-actions plan-near-u))))

;; 1c. Enemy cannon within 8.5t (<= 9.5t) of Bunker emits bunker-load
(let ()
  (define obs-near-b
    (hash 'race 'Terran 'enemy-race 'Protoss 'frame 4200
          'live-obs? #t 'base-x 32.0 'base-y 32.0 'enemy-x 150.0 'enemy-y 150.0
          'ally-units (list (mk-u 201 'marine 44.0 32.0 #:hp 45.0))
          'ally-buildings (list (mk-u 100 'command-center 32.0 32.0 #:hp 1500.0)
                                (mk-u 101 'bunker 45.0 32.0 #:hp 400.0 #:cargo 0))
          'enemy-units '()
          'enemy-buildings (list (mk-u 401 'photon-cannon 53.5 32.0 #:hp 150.0))))
  (define plan-near-b (evaluate-situational-counter-plan obs-near-b 'Terran 'Protoss 4200))
  (check! "1c-sit-bunker-load-enemy-bldg-within-9.5t"
          (has-act? (situational-counter-plan-ability-actions plan-near-b) 'bunker-load 101)
          (format "acts=~a" (situational-counter-plan-ability-actions plan-near-b))))

;; 1d. Incomplete or already-full Bunker does NOT emit bunker-load even with enemy at 5.0t
(let ()
  (define obs-incomp
    (hash 'race 'Terran 'enemy-race 'Protoss 'frame 4200
          'live-obs? #t 'base-x 32.0 'base-y 32.0 'enemy-x 150.0 'enemy-y 150.0
          'ally-units (list (mk-u 201 'marine 44.0 32.0 #:hp 45.0))
          'ally-buildings (list (mk-u 101 'bunker 45.0 32.0 #:hp 250.0 #:bp 0.6 #:cargo 0))
          'enemy-units (list (mk-u 301 'zealot 50.0 32.0 #:hp 100.0))
          'enemy-buildings (list (mk-u 401 'photon-cannon 50.0 32.0 #:hp 150.0))))
  (define obs-full
    (hash-set obs-incomp 'ally-buildings
              (list (mk-u 101 'bunker 45.0 32.0 #:hp 400.0 #:bp 1.0 #:cargo 4 #:cap 4))))
  (check! "1d-sit-no-load-incomplete-bunker"
          (not (has-act? (situational-counter-plan-ability-actions
                          (evaluate-situational-counter-plan obs-incomp 'Terran 'Protoss 4200))
                         'bunker-load)))
  (check! "1d-sit-no-load-full-bunker"
          (not (has-act? (situational-counter-plan-ability-actions
                          (evaluate-situational-counter-plan obs-full 'Terran 'Protoss 4200))
                         'bunker-load))))

;; 1e. Multi-bunker: skips safe bunker #101 and loads threatened bunker #102
(let ()
  (define obs-multi
    (hash 'race 'Terran 'enemy-race 'Protoss 'frame 4200
          'live-obs? #t 'base-x 32.0 'base-y 32.0 'enemy-x 150.0 'enemy-y 150.0
          'ally-units (list (mk-u 201 'marine 54.0 32.0 #:hp 45.0))
          'ally-buildings (list (mk-u 101 'bunker 34.0 32.0 #:hp 400.0 #:cargo 0)
                                (mk-u 102 'bunker 55.0 32.0 #:hp 400.0 #:cargo 0))
          'enemy-units (list (mk-u 301 'zealot 61.0 32.0 #:hp 100.0))
          'enemy-buildings (list (mk-u 401 'photon-cannon 62.0 32.0 #:hp 150.0))))
  (define acts (situational-counter-plan-ability-actions
                (evaluate-situational-counter-plan obs-multi 'Terran 'Protoss 4200)))
  (check! "1e-sit-multi-bunker-loads-threatened-bunker-102"
          (and (not (has-act? acts 'bunker-load 101))
               (has-act? acts 'bunker-load 102))
          (format "acts=~a" acts)))

;; 1f. opponent-proxy-all-in-defense also enforces <= 9.5t gate
(let ()
  (define obs-proxy-far
    (hash 'race 'Terran 'enemy-race 'Protoss 'frame 3000
          'live-obs? #t 'proxy-detected? #t 'base-x 32.0 'base-y 32.0
          'ally-units (list (mk-u 201 'marine 44.0 32.0 #:hp 45.0))
          'ally-buildings (list (mk-u 101 'bunker 45.0 32.0 #:hp 400.0 #:cargo 0))
          'enemy-units (list (mk-u 301 'zealot 59.0 32.0 #:hp 100.0))
          'enemy-buildings '()))
  (define obs-proxy-near
    (hash-set obs-proxy-far 'enemy-units (list (mk-u 301 'zealot 52.0 32.0 #:hp 100.0))))
  (check! "1f-sit-proxy-far-no-load"
          (not (has-act? (situational-counter-plan-ability-actions
                          (evaluate-situational-counter-plan obs-proxy-far 'Terran 'Protoss 3000))
                         'bunker-load)))
  (check! "1f-sit-proxy-near-loads"
          (has-act? (situational-counter-plan-ability-actions
                     (evaluate-situational-counter-plan obs-proxy-near 'Terran 'Protoss 3000))
                    'bunker-load 101)))

;; ---------------------------------------------------------------------------
;; 2. static-defense.rkt: 9.5t load alignment + >= 48f unload hysteresis
;; ---------------------------------------------------------------------------

(define (mk-sd-obs frame cargo enemy-dist #:effects [effects '()] #:enemy-bldgs [eb '()])
  (hash 'race 'Terran 'frame frame 'base-x 32.0 'base-y 32.0
        'ally-units (list (mk-u 201 'marine 44.0 32.0 #:hp 45.0)
                          (mk-u 202 'scv 43.0 32.0 #:hp 45.0))
        'ally-buildings (list (mk-u 101 'bunker 45.0 32.0 #:hp 400.0 #:cargo cargo #:cap 4))
        'enemy-units (if enemy-dist
                         (list (mk-u 301 'zealot (+ 45.0 enemy-dist) 32.0 #:hp 100.0))
                         '())
        'enemy-buildings eb
        'effects effects))

;; 2a. Aligned 9.5t load range: enemy at 8.8t loads cleanly (never unloads)
(let ()
  (reset-bunker-hysteresis-state!)
  (define acts-88 (plan-bunker-tactics (mk-sd-obs 3000 0 8.8)))
  (check! "2a-sd-loads-at-8.8t-within-9.5t"
          (and (has-act? acts-88 'bunker-load 101)
               (not (has-act? acts-88 'bunker-unload 101)))
          (format "acts=~a" acts-88)))

;; 2b. >= 48f unload hysteresis: holds through +44f and unloads at +48f
(let ()
  (reset-bunker-hysteresis-state!)
  ;; Active threat at f=3000 (7.0t) refreshes last-active frame
  (define a0 (plan-bunker-tactics (mk-sd-obs 3000 1 7.0)))
  (check! "2b-active-at-3000-no-unload" (not (has-act? a0 'bunker-unload 101)))
  ;; Enemy steps out to 12.0t (9.5..20t): MUST hold at +4f, +24f, +44f
  (define a4  (plan-bunker-tactics (mk-sd-obs 3004 1 12.0)))
  (define a24 (plan-bunker-tactics (mk-sd-obs 3024 1 12.0)))
  (define a44 (plan-bunker-tactics (mk-sd-obs 3044 1 12.0)))
  ;; At +48f (3048): MUST unload cleanly
  (define a48 (plan-bunker-tactics (mk-sd-obs 3048 1 12.0)))
  (check! "2b-holds-through-44f"
          (and (not (has-act? a4  'bunker-unload 101))
               (not (has-act? a24 'bunker-unload 101))
               (not (has-act? a44 'bunker-unload 101)))
          (format "a4=~a a24=~a a44=~a" a4 a24 a44))
  (check! "2b-unloads-at-48f"
          (has-act? a48 'bunker-unload 101)
          (format "a48=~a" a48)))

;; 2c. Boundary kiting (9.0t <-> 10.5t every 16f over 200f): ZERO unloads!
(let ()
  (reset-bunker-hysteresis-state!)
  (define unloads
    (for/sum ([k (in-range 25)])
      (define f (+ 3500 (* k 8)))
      (define dist (if (even? (quotient k 2)) 9.0 10.5))
      (define acts (plan-bunker-tactics (mk-sd-obs f 2 dist)))
      (if (has-act? acts 'bunker-unload 101) 1 0)))
  (check! "2c-boundary-kiting-zero-unloads"
          (= unloads 0)
          (format "unloads=~a" unloads)))

;; 2d. AoE dodge (Corrosive Bile on Bunker) ALWAYS unloads immediately (< 48f)
(let ()
  (reset-bunker-hysteresis-state!)
  (void (plan-bunker-tactics (mk-sd-obs 3000 2 6.0)))
  (define a-bile
    (plan-bunker-tactics
     (mk-sd-obs 3008 2 6.0 #:effects (list (hash 'type 'corrosive-bile 'x 45.5 'y 32.0)))))
  (check! "2d-aoe-dodge-bypasses-hysteresis"
          (has-act? a-bile 'bunker-unload 101)
          (format "a-bile=~a" a-bile)))

;; 2e. Non-monotonic frame drop (new game) cleanly resets stale hysteresis state
(let ()
  (reset-bunker-hysteresis-state!)
  (void (plan-bunker-tactics (mk-sd-obs 5000 1 6.0)))
  ;; New game starts at frame 200 with cargo=1 & enemy at 12.0t: seeds at 200, holds at 240, unloads at 248
  (define ng0 (plan-bunker-tactics (mk-sd-obs 200 1 12.0)))
  (define ng40 (plan-bunker-tactics (mk-sd-obs 240 1 12.0)))
  (define ng48 (plan-bunker-tactics (mk-sd-obs 248 1 12.0)))
  (check! "2e-new-game-frame-reset-holds-then-unloads"
          (and (not (has-act? ng0 'bunker-unload 101))
               (not (has-act? ng40 'bunker-unload 101))
               (has-act? ng48 'bunker-unload 101))
          (format "ng0=~a ng40=~a ng48=~a" ng0 ng40 ng48)))

;; ---------------------------------------------------------------------------
;; 3. Combined 40-step Cannon-Contain simulation at 12.0t: ZERO oscillation!
;; ---------------------------------------------------------------------------
(let ()
  (reset-bunker-hysteresis-state!)
  (define cargo 1)
  (define total-loads 0)
  (define total-unloads 0)
  (for ([step (in-range 40)])
    (define f (+ 4000 (* step 4)))
    (define obs
      (hash 'race 'Terran 'enemy-race 'Protoss 'frame f
            'live-obs? #t 'base-x 32.0 'base-y 32.0 'enemy-x 150.0 'enemy-y 150.0
            'ally-units (if (= cargo 0)
                            (list (mk-u 201 'marine 44.0 32.0 #:hp 45.0))
                            '())
            'ally-buildings (list (mk-u 100 'command-center 32.0 32.0 #:hp 1500.0)
                                  (mk-u 101 'bunker 45.0 32.0 #:hp 400.0 #:cargo cargo #:cap 4))
            'enemy-units (list (mk-u 301 'probe 57.0 32.0 #:hp 20.0))
            'enemy-buildings (list (mk-u 401 'photon-cannon 57.0 32.0 #:hp 150.0)
                                   (mk-u 402 'pylon 58.0 33.0 #:hp 200.0))))
    (define sit-acts (situational-counter-plan-ability-actions
                      (evaluate-situational-counter-plan obs 'Terran 'Protoss f)))
    (define sd-acts (plan-bunker-tactics obs))
    (define all-acts (append sit-acts sd-acts))
    (when (has-act? all-acts 'bunker-load 101)
      (set! total-loads (add1 total-loads))
      (set! cargo 1))
    (when (has-act? all-acts 'bunker-unload 101)
      (set! total-unloads (add1 total-unloads))
      (set! cargo 0)))
  (check! "3-combined-40step-cannon-contain-zero-thrash"
          (and (= total-loads 0) (= total-unloads 1) (= cargo 0))
          (format "loads=~a unloads=~a cargo=~a" total-loads total-unloads cargo)))

(printf "l93b-bunker-hysteresis-tests: ~a passed, ~a failed\n" pass-cnt fail-cnt)
(when (> fail-cnt 0)
  (exit 1))
