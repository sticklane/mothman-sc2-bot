#lang racket/base
(require racket/list rackunit
         "../lib/bot-runtime.rkt"
         (only-in "../lib/macro/proxy-dispatch.rkt" proxy-spine-site resume-builder-pool)
         (only-in "../lib/perception/frame-perception.rkt" build-frame-perception)
         "../lib/fairplay/fairplay-types.rkt")

(define (record tag type x y hp [bp 1.0])
  (hash 'id tag 'type type 'x x 'y y 'hp hp 'max-hp hp 'build-progress bp))

;; Four units are forward. Two Stalkers are still at home when the
;; Immortal spawns at the proxy. Observe both squad and wire decisions.
(define (sample-pvp threat #:proxy? [proxy? #t])
  (define rt (make-live-bot-runtime #:race 'Protoss #:bot-name 'Mothman-PC
                                    #:cheese-mode? proxy? #:cheese-profile (and proxy? 'pvp-proxy-robo-immortal)))
  (define probes
    (for/list ([i (in-range 22)])
      (hash-set (record (+ 500 i) 'probe 31.0 (+ 134.0 (* 0.4 i)) 20) 'order-ability-id 295)))
  (define rallies '())
  (define moves '())
  (define staging #f)
  (for ([f (in-range 4360 5640 4)])
    (define army
      (append
       (for/list ([i (in-range (if (< f 4950) 4 6))])
         (define forward? (and proxy? (< i 4)))
         (record (+ 200 i) (if (< i 2) 'zealot 'stalker)
                 (+ (if forward? 81.0 40.0) i) (if forward? 66.0 125.0) 80))
       (if (>= f 5400) (list (record 220 'immortal 86.0 54.0 200)) '())))
    (define obs
      (hash 'race 'Protoss 'enemy-race 'Protoss 'frame f
            'base-x 33.5 'base-y 138.5 'natural-x 31.5 'natural-y 113.5
            'enemy-x 142.5 'enemy-y 33.5 'enemy-natural-x 144.5 'enemy-natural-y 58.5
            'minerals 80 'gas 55 'supply-used (+ 22 (* 2 (length army)) (if (>= f 5400) 2 0)) 'supply-cap 47 'army-count (length army)
            'ally-buildings
            (list (record 100 'nexus 33.5 138.5 1000)
                  (record 101 'pylon 45.0 128.0 200)
                  (record 102 'gateway 41.5 125.5 500)
                  (record 103 'gateway 43.5 122.5 500)
                  (record 104 'cybernetics-core 43.5 133.5 550)
                  (record 105 'pylon 83.0 54.0 200)
                  (record 106 'robotics-facility 87.5 52.5 450 (if (< f 4512) 0.9 1.0)))
            'ally-units (append probes army)
            'enemy-buildings (list (record 655 'nexus 142.5 33.5 1000))
            'enemy-units (if (or (< f (if (eq? threat 'route) 5392 5560)) (eq? threat 'quiet)) '()
                             (for/list ([i (in-range (if (eq? threat 'home) 13 4))])
                               (record (+ 600 i) 'zealot (+ (case threat [(home) 30.0] [else 86.0]) i)
                                       (case threat [(home) 130.0] [else 58.0]) 100)))))
    (define out (step-live-bot-runtime! rt obs))
    (when (= f 5412)
      (set! staging (hash-ref (hash-ref out 'telemetry) 'reinforce-staging-tags)))
    (define cmds (fairplay-step-result-wire-unit-commands (hash-ref out 'fairplay-step-result)))
    (for ([c (in-list cmds)])
      (define tags (fairplay-unit-cmd-unit-tags c))
      (define ability (fairplay-unit-cmd-ability-id c))
      (cond
        [(= ability 3673)
         (for ([t (in-list tags)])
           (set! rallies (cons (cons t (rt-cheese-phase rt)) rallies)))]
        [(and (memv ability '(16 23)) (memv 220 tags))
         (set! moves (cons (list f tags (fairplay-unit-cmd-target-x c)) moves))])))
  (values rallies moves staging))

(test-case "Forward Robo joins its escort, then falls back on a breach"
  (define-values (rallies moves staging) (sample-pvp 'home))
  (check-not-false (member '(102 . build) rallies))
  (check-not-false (member '(103 . build) rallies))
  (check-false (member '(106 . build) rallies))
  (check-false (member '(106 . commit) rallies))
  (check-equal? (sort staging <) '(204 205))
  (define escort-orders (filter (lambda (m) (< (first m) 5560)) moves))
  (check-true (pair? escort-orders))
  (for ([m (in-list escort-orders)])
    (check-true (> (third m) 75.0))
    (check-not-false (memv 200 (second m)))
    (check-false (memv 204 (second m))))
  (check-true (for/or ([m (in-list moves)])
                (and (>= (first m) 5560) (< (third m) 50.0))))
  (check-not-false (member '(106 . fallback) rallies)))

(test-case "Enemies at the rendezvous prevent the small wave merging early"
  (define-values (_r _m staging) (sample-pvp 'route))
  (check-not-false (memv 220 staging)))

(test-case "A distant Robotics Facility outside a proxy opening still rallies"
  (define-values (rallies _m _s) (sample-pvp 'quiet #:proxy? #f))
  (check-not-false (assv 106 rallies)))

(test-case "Proxy Spines wait for forward creep while the escort keeps training"
  (define (run race reveal)
    (define rt (make-live-bot-runtime #:race race #:cheese-mode? #t
                                      #:cheese-profile 'zvz-12pool-proxy-spine))
    (define workers
      (for/list ([i (in-range 15)])
        (hash-set (record (+ i 100) 'drone (if (< i 2) 127.0 46.5)
                          (if (< i 2) (+ 134.0 i) (+ 44.0 (* 0.4 i))) 40)
                  'order-ability-id (if (< i 2) 16 3666))))
    (define army
      (append workers
              (for/list ([i (in-range 10)]) (record (+ i 4000) 'zergling 41.0 47.0 35))
              (for/list ([i (in-range 3)]) (record (+ i 3000) 'larva 41.0 44.0 25))
              (list (record 200 'overlord 49.0 55.0 200) (record 201 'overlord 44.0 51.0 200))))
    (define (tick f)
      (define (creep x y)
        (if (or (< (+ (expt (- x 42) 2) (expt (- y 46) 2)) 135)
                (and (>= f reveal) (< (+ (expt (- x 141) 2) (expt (- y 137) 2)) 135))) 1 0))
      (define grids
        (hash 'width 192 'height 192 'pathing-ref (lambda (x y) 1)
              'placement-ref (lambda (x y) 1) 'height-ref (lambda (x y) 125) 'creep-ref creep))
      (define obs
        (hash 'race 'Zerg 'enemy-race 'Zerg 'frame f 'map-grids grids
              'base-x 42.5 'base-y 46.5 'natural-x 60.5 'natural-y 51.5
              'enemy-x 141.5 'enemy-y 137.5 'enemy-expand-x 115.5 'enemy-expand-y 138.5
              'minerals (if (>= f 1440) 150 0) 'gas 0 'supply-used 20 'supply-cap 30
              'mineral-harvesters 13 'gas-harvesters 0
              'ally-buildings (list (record 1 'hatchery 42.5 46.5 1500)
                                    (record 2 'spawning-pool 40.5 50.5 1000 (if (< f 1440) 0.95 1.0)))
              'ally-units army 'enemy-units '()
              'enemy-buildings (if (>= f reveal) (list (record 300 'hatchery 141.5 137.5 1500)) '())))
      (fairplay-step-result-wire-unit-commands
       (hash-ref (step-live-bot-runtime! rt obs) 'fairplay-step-result)))
    (define opening (append-map tick '(1060 1168 1172 1420)))
    (check-true
     (for/or ([c opening])
       (and (= 16 (fairplay-unit-cmd-ability-id c))
            (memv 100 (fairplay-unit-cmd-unit-tags c))
            (> (fairplay-unit-cmd-target-x c) 120.0))))
    (define orders (append-map tick '(1440 1444 1448 1452 1456)))
    ;; Each trained Larva gets one command, even with a shared selection.
    (define training (filter (lambda (c) (= 1343 (fairplay-unit-cmd-ability-id c))) orders))
    (define tags (append-map fairplay-unit-cmd-unit-tags training))
    (check-equal? (length training) (if (> reveal 1440) 3 1))
    (for ([c (in-list training)])
      (check-equal? (length (fairplay-unit-cmd-unit-tags c)) 1))
    (check-false (check-duplicates tags))
    (for ([tag (in-list tags)]) (check-true (<= 3000 tag 3002)))
    (define spines (filter (lambda (c) (= 1166 (fairplay-unit-cmd-ability-id c))) orders))
    (check-equal? (pair? spines) (<= reveal 1440))
    (for ([c spines])
      (check-true (> (fairplay-unit-cmd-target-x c) 125.0))
      (check-true (> (fairplay-unit-cmd-target-y c) 120.0))))
  (for ([race '(Zerg Random)])
    (run race +inf.0)
    (run race 1440)))

(test-case "A cliff cannot displace a shot at the Hatchery and the mineral line"
  (define grids
    (hash 'width 192 'height 192
          'pathing-ref (lambda (x y) (if (>= x 114) 0 1))
          'placement-ref (lambda (x y) (if (>= x 114) 0 1))
          'creep-ref (lambda (x y) (if (and (<= 85 x 115) (<= 85 y 115)) 1 0))))
  (define (choose patches allowed)
    (proxy-spine-site grids '(100 . 100) '(70 . 80) '(22 . 22) patches
                      (lambda (x y) (member (cons x y) allowed))))
  (define cliff '(113.0 . 100.0))
  (define hall '(92.0 . 100.0))
  (define both '(107.0 . 105.0))
  (define patches (list (hash 'x 108.0 'y 100.5)))
  (check-equal? (choose patches (list cliff hall both)) both)
  ;; Keep the protected mining-line shot when the shared site is reserved.
  (check-equal? (choose patches (list cliff hall)) cliff)
  (check-equal? (choose '() (list cliff hall)) hall)
  (check-equal? (choose '() (list cliff)) cliff)
  ;; An unrelated expansion's minerals must not influence this base.
  (check-equal? (choose '((118 . 100)) (list cliff hall)) hall))

(test-case "Three Spine foundations fit separately on the enemy natural"
  (define natural '(115.5 . 138.5))
  (define (on-creep? x y)
    (< (+ (expt (- x (car natural)) 2) (expt (- y (cdr natural)) 2)) 64))
  (define grids
    (hash 'width 192 'height 192 'pathing-ref (lambda (x y) 1)
          'placement-ref (lambda (x y) 1)
          'creep-ref (lambda (x y) (if (on-creep? x y) 1 0))))
  (define (find-site allow?)
    (proxy-spine-site grids '(141.5 . 137.5) natural '(42.5 . 46.5) '() allow?))
  (check-false (find-site (lambda (x y) #f)))
  (for/fold ([placed '()]) ([_ (in-range 3)])
    (define (free? x y)
      (for/and ([p placed])
        (or (>= (abs (- (car p) x)) 2) (>= (abs (- (cdr p) y)) 2))))
    (define pt (find-site free?))
    (check-true (pair? pt))
    (check-true (free? (car pt) (cdr pt)))
    (for* ([dx '(-1 0)] [dy '(-1 0)])
      (check-true (on-creep? (+ (car pt) dx) (+ (cdr pt) dy))))
    (cons pt placed)))

(test-case "A lost forward builder with no staging crew redirects the Bunker home"
  (define rt (make-live-bot-runtime #:race 'Terran #:cheese-mode? #t
                                   #:cheese-profile 'tvt-1base-111-tank-bunker))
  (define state (rt-cheese-state rt))
  (define scvs
    (for/list ([i (in-range 22)])
      (hash-set (record (+ 100 i) 'scv (+ 29.0 (* 0.25 i)) 32.0 45) 'order-ability-id 3666)))
  (define marines
    (for/list ([i (in-range 5)]) (record (+ 200 i) 'marine (+ 45.0 (* 0.3 i)) 34.0 45)))
  (define obs
    (hash 'race 'Terran 'enemy-race 'Terran 'minerals 500 'gas 200 'supply-used 27 'supply-cap 47
          'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0
          'enemy-x 160.0 'enemy-y 160.0 'enemy-exp-x 135.0 'enemy-exp-y 150.0
          'ally-buildings
          (list (record 1 'orbital-command 32.0 32.0 1500)
                (record 2 'supply-depot 38.0 36.0 400)
                (record 3 'supply-depot 40.0 36.0 400)
                (record 4 'supply-depot 42.0 38.0 400)
                (record 5 'barracks 42.0 34.0 1000)
                (record 6 'barracks-reactor 44.5 33.5 400)
                (record 7 'refinery 28.0 28.0 500)
                (record 8 'refinery 28.0 36.0 500)
                (record 9 'factory 36.0 40.0 1250)
                (record 10 'factory-techlab 38.5 39.5 400)
                (record 11 'starport 36.0 44.0 1300))
          'mineral-patches (for/list ([i (in-range 8)])
                             (hash 'id (+ 300 i) 'type 'mineral-field 'x (+ 26.0 (* 0.8 i))
                                   'y 32.0 'minerals 1500))))

  (define (observe f crew)
    (define result
      (step-live-bot-runtime!
       rt (hash-set* obs 'frame f 'ally-units (append marines crew))))
    (fairplay-step-result-wire-unit-commands (hash-ref result 'fairplay-step-result)))
  (define (builds f crew)
    (for*/list ([t (in-range f (+ f 80) 4)] [c (in-list (observe t crew))]
                #:when (= (fairplay-unit-cmd-ability-id c) 324))
      c))
  (define first-wave (builds 3584 scvs))
  (check-true (pair? first-wave))
  (define builder (car (fairplay-unit-cmd-unit-tags (car first-wave))))
  (check-true (> (fairplay-unit-cmd-target-x (car first-wave)) 100.0))
  (check-equal? (hash-ref state 'dispatched-proxy-builder-tags) (list builder))
  (check-false (hash-ref state 'proxy-in-base-redirect? #f))
  (define survivors (filter (lambda (s) (not (= builder (hash-ref s 'id)))) scvs))
  (define recovery (builds 4120 survivors))
  (check-equal? (hash-ref state 'proxy-builder-deaths) 1)
  (check-true (hash-ref state 'proxy-in-base-redirect? #f))
  (check-true (pair? recovery))
  (for ([c (in-list recovery)])
    (check-true (< (fairplay-unit-cmd-target-x c) 60.0)))
  (check-equal? (hash-ref state 'dispatched-proxy-builder-tags) (list builder)))

(test-case "A halted forward Bunker can still use its local crew after a failed approach"
  (define home (record 11 'scv 32.0 32.0 45))
  (define local (record 12 'scv 132.0 140.0 45))
  (define workers (list home local))
  (define fp
    (build-frame-perception 4120 (cons (record 10 'marine 130.0 140.0 45) workers)
                            '() '() '() #:race 'Terran))
  (define (crew redirected? sym distance [by-id (hasheqv 11 home 12 local)])
    (resume-builder-pool redirected? sym 130.0 140.0 distance fp workers by-id))
  (check-equal? (crew #t 'bunker 140.0) (list local))
  (check-equal? (crew #t 'bunker 140.0 (hasheqv 11 home)) '())
  (check-equal? (crew #t 'command-center 140.0) workers)
  (check-equal? (crew #t 'bunker 12.0) workers)
  (check-equal? (crew #f 'bunker 140.0) workers))
