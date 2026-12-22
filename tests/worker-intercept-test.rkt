#lang racket/base
(require rackunit racket/math racket/port
         (only-in "../sim/racket-sc2-ladder-main.rkt" log-worker-crossing)
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/worker-intercept.rkt"
         (only-in "../lib/tactics/mineral-line-defense.rkt" worker-rush-melee)
         "../lib/bot-runtime.rkt" "../lib/fairplay/fairplay-types.rkt")

;; The six contact points and base offsets come from the tracker at loop
;; 2640. The health, build progress and worker positions are test inputs.
(define (defense mode side race)
  (define rt (make-live-bot-runtime #:race race))
  (define-values (worker hall hp)
    (case race
      [(Zerg) (values 'drone 'hatchery 40)]
      [(Terran) (values 'scv 'command-center 45)]
      [(Protoss) (values 'probe 'nexus 40)]))
  (define (x dx) (+ 141.0 (* dx side)))
  (define (point id type dx dy hp)
    (hash 'id id 'type type 'x (x dx) 'y (+ 137.0 dy) 'hp hp 'max-hp hp))
  (define patches
    (for/list ([i (in-range 8)])
      (hash-set* (point (+ 8000 i) 'mineral-field -6.0 (- i 3.5) 900)
                 'minerals 1500 'mineral-contents 1500)))
  (define first-batch #f)
  (define ready-at-contact? #f)
  (for ([f (in-range 2580 2692 4)])
    (define miners
      (for/list ([i (in-range 16)])
        (hash-set (point (+ 100 i) worker -3.5 (- (* i 0.5) 3.5) hp)
                  'order-ability-id 3666)))
    (define attackers
      (for/list ([i (in-range (if (>= f 2640) 6 0))])
        (define near? (and (eq? mode 'split) (< i 2)))
        (point (+ i 300) 'zergling
               (if near? 4.0 (list-ref '(25.0 27.0 27.0 26.0 25.0 24.0) i))
               (if near? (* 0.5 i) (if (= i 5) 2.0 1.0)) 35)))
    (define obs
      (hash 'frame f 'race race 'enemy-race 'Zerg
            'base-x 141.0 'base-y 137.0 'enemy-x (x 65.0) 'enemy-y 40.0
            'natural-x (x 26.0) 'natural-y 141.0 'map-width 260 'map-height 196
            'minerals 80 'gas 0 'supply-used 16 'supply-cap 22
            'mineral-patches patches
            'ally-buildings (list (hash-set (point 200 hall 0.0 0.0 1500) 'build-progress 1.0)
                                  (hash-set (point 201 hall 26.0 4.0 1250)
                                            'build-progress (if (eq? mode 'complete) 1.0 0.90)))
            'ally-units miners 'enemy-units attackers))
    (define step (hash-ref (step-live-bot-runtime! rt obs) 'fairplay-step-result))
    (define tags (hash-ref (rt-l2-scratch rt) 'v2-sticky-def-worker-tags '()))
    (define cmds (fairplay-step-result-wire-unit-commands step))
    (when (>= f 2640)
      (when (= f 2640)
        (define fb (fairplay-step-result-feedback step))
        (set! ready-at-contact?
              (and (attention-feedback-fixation-ready? fb)
                   (in-fairplay-viewport? (attention-feedback-cam-x fb)
                                          (attention-feedback-cam-y fb)
                                          (x -3.5) 137.0))))
      (define split? (eq? mode 'split))
      (check-equal? (length tags) (if split? 4 8))
      (for ([c (in-list cmds)]
            #:when (and (= 23 (fairplay-unit-cmd-ability-id c))
                        (ormap (lambda (id) (memv id tags)) (fairplay-unit-cmd-unit-tags c))))
        (define dx (- (fairplay-unit-cmd-target-x c) (x (if split? 0.0 26.0))))
        (define dy (- (fairplay-unit-cmd-target-y c) (if split? 137.0 141.0)))
        (check-true (< (+ (sqr dx) (sqr dy)) (if split? 36 9)) (format "~a ~a ~a" f dx dy))
        (when (and (not first-batch)
                   (equal? (sort (fairplay-unit-cmd-unit-tags c) <) (sort tags <)))
          (set! first-batch f)))))
  ;; An unbound group needs the camera. A failed proposal must not spend
  ;; the minimap cooldown while waiting for the four-loop fixation.
  (check-true (and first-batch (<= first-batch (if ready-at-contact? 2640 2644)))))

(for* ([race '(Zerg Terran Protoss)] [side '(-1 1)] [mode '(finishing complete split)])
  (test-case (format "~a worker defense on side ~a, ~a" race side mode)
    (defense mode side race)))

;; Hatch-first defense with a melee pack at the unfinished natural. The
;; miners can time the crossing from the first Zergling eggs.
(define (hatch-defense side #:observe [observe void] #:staffed? [staffed? #f] #:split? [split? #f]
                       #:wave [reinforce? #f] #:urgent? [urgent? #f]
                       #:loss [loss #f] #:early-hatch? [early? #f])
  (define rt (make-live-bot-runtime #:race 'Zerg))
  (define (point id type dx dy)
    (hash 'id id 'type type 'x (+ 141.0 (* dx side)) 'y (+ 137.0 dy)
          'hp 40 'max-hp 40))
  (define minerals
    (for/list ([i (in-range 8)])
      (hash-set (point (+ 800 i) 'mineral-field -6.0 (- i 3.5)) 'mineral-contents 1500)))
  (define attack-frames '())
  (for ([f (in-range 2540 (if reinforce? 3136 2812) 4)])
    (define ready? (>= f 2744))
    (define batch
      (append
       (if (and early? (<= 2668 f 3068))
           (list (hash-set* (point 751 'egg 1.0 -3.0)
                            'order-ability-id 1344 'order-progress (/ (- f 2668) 400.0)))
           '())
       (cond
        [(not reinforce?) '()]
        [(< f 2764) (list (point 750 'larva 1.0 1.0))]
        [else
         (list (hash-set* (point 750 'egg 1.0 1.0)
                          'order-ability-id 1343 'order-progress (/ (- f 2764) 380.0)))])))
    (define defenders
      (for/list ([i (in-range 19)])
        (hash-set (point (+ 100 i) 'drone (if (and staffed? (= i 0)) 25.0 -3.5)
                         (- (* i 0.3) 2.0)) 'order-ability-id 3666)))
    (define wave
      (for/list ([i (in-range (if (>= f 2572) 6 0))])
        (point (+ 300 i) 'zergling (if (and split? (< i 2)) 4.0 26.0) (+ 0.5 (* i 0.2)))))
    (define obs
      (hash 'frame f 'race 'Zerg 'enemy-race 'Zerg 'opponent-requested-race 'Zerg
            'base-x 141.0 'base-y 137.0 'natural-x (+ 141.0 (* 26 side)) 'natural-y 141.0
            'enemy-x (+ 141.0 (* 65 side)) 'enemy-y 40.0 'map-width 260 'map-height 196
            'minerals 430 'gas 95 'worker-supply 19 'mineral-harvesters 16 'gas-harvesters 3
            'supply-used 19 'supply-cap 22 'supply-left 3 'army-supply 0
            'ally-buildings
            (list (point 1 'hatchery 0.0 0.0)
                  (hash-set* (point 2 'hatchery 26.0 4.0)
                             'hp (cond [loss (max 1.0 (* 60.0 (/ (- loss f) 22.4)))]
                                       [(and urgent? (>= f 2852)) 300]
                                       [else 1250])
                             'max-hp 1500
                             'build-progress (if (and reinforce? (>= f (if early? 2668 2812))) 1.0 0.93))
                  (hash-set (point 3 'spawning-pool 0.0 5.0) 'build-progress (if ready? 1.0 0.90))
                  (point 4 'extractor -4.0 -5.0))
            'mineral-patches minerals 'ally-units (append batch defenders) 'enemy-units wave))
    (define out (step-live-bot-runtime! rt obs #:skip-sexp-roundtrip? #t))
    (observe f (hash-ref out 'telemetry) (hash-ref out 'fairplay-step-result))
    (for ([c (in-list (fairplay-step-result-wire-unit-commands (hash-ref out 'fairplay-step-result)))]
          #:when (and (= (fairplay-unit-cmd-ability-id c) 23)
                      (ormap (lambda (id) (<= 100 id 118)) (fairplay-unit-cmd-unit-tags c))))
      (set! attack-frames (cons (list f (fairplay-unit-cmd-target-x c)) attack-frames))))
  (reverse attack-frames))

(define (check-departure side urgent? decision)
  ;; The expansion can own the camera at the decision. Give the scheduler
  ;; one step to move and one to fixate. Require the command as soon as
  ;; the miners are selectable, with no extra cooldown for a denied click.
  (define first-ready #f)
  (define (watch f telemetry result)
    (when (= f decision)
      (define plan (hash-ref telemetry 'worker-crossing))
      (check-false (crossing-wait? plan))
      (check-equal? (length (hash-ref telemetry 'leased-def-worker-tags)) 8))
    (when (and (>= f decision) (not first-ready))
      (define fb (fairplay-step-result-feedback result))
      (when (and (attention-feedback-fixation-ready? fb)
                 (in-fairplay-viewport? (attention-feedback-cam-x fb)
                                        (attention-feedback-cam-y fb)
                                        (- 141.0 (* side 3.5)) 137.0))
        (set! first-ready f))))
  (define attacks (hatch-defense side #:wave urgent? #:urgent? urgent? #:observe watch))
  (check-true (and (pair? attacks) (<= decision (caar attacks) (+ decision 8))))
  (when first-ready (check-true (<= (caar attacks) first-ready)))
  (check-true (< (abs (- (cadar attacks) (+ 141.0 (* 26 side)))) 3.0)))

(for ([side '(-1 1)])
  (test-case (format "Wait for the Pool before crossing to an empty expansion, side ~a" side)
    (check-departure side #f 2744)
    (define staffed (hatch-defense side #:staffed? #t))
    (check-equal? (caar staffed) 2572)
    (check-true (< (abs (- (cadar staffed) (+ 141.0 (* 26 side)))) 3.0))
    (define split (hatch-defense side #:split? #t))
    (check-equal? (caar split) 2572)
    (check-true (< (abs (- (cadar split) 141.0)) 6.0))))

(for ([side '(-1 1)])
  (test-case (format "Cover the first eggs across natural completion, side ~a" side)
    ;; First batch starts at 2764. A 26.3 tile crossing at 3.94 tiles/s
    ;; takes about 150 loops. The worker group should leave near 2994.
    (define crossing (hatch-defense side #:wave #t))
    (check-true (<= 2992 (caar crossing) 3000))
    (check-true (< (abs (- (cadar crossing) (+ 141.0 (* 26 side)))) 3.0))
    (check-departure side #t 2852)
    ;; Synthetic continuous damage ending at the earliest observed
    ;; control loss. Leave time for the miners behind the Hatchery.
    (define under-fire (hatch-defense side #:wave #t #:loss 3076))
    (check-true (< 2764 (caar under-fire) (- 3076 169)))
    (check-equal? (caar (hatch-defense side #:wave #t #:staffed? #t)) 2572)
    (check-equal? (caar (hatch-defense side #:wave #t #:split? #t)) 2572)))

(test-case "The ladder log distinguishes the reason for a pull from the wire command"
  (define (trace #:urgent? [urgent? #f] #:staffed? [staffed? #f] #:split? [split? #f])
    (define last #f)
    (define log (open-output-string))
    (define (observe f telemetry result)
      (parameterize ([current-error-port log])
        (set! last (log-worker-crossing last f telemetry result))))
    (define pulls
      (hatch-defense 1 #:observe observe #:wave #t #:early-hatch? #t
                     #:urgent? urgent? #:staffed? staffed? #:split? split?))
    (define lines (get-output-string log))
    (check-regexp-match (regexp (format "f=~a [^\n]* attacks=[1-9]" (caar pulls))) lines)
    lines)
  (define timed (trace))
  (check-equal? (length (regexp-match* #rx"reason=hatching " timed)) 1)
  (check-regexp-match #rx"decision=wait reason=larva-available .*leased=0 attacks=0" timed)
  (check-regexp-match #rx"decision=allow reason=time-to-cross " timed)
  (check-regexp-match #rx"decision=allow reason=health-margin hall=2 lings=6 hp=300.00" (trace #:urgent? #t))
  (check-regexp-match #rx"reason=occupied " (trace #:staffed? #t))
  (check-regexp-match #rx"reason=no-isolated-front " (trace #:split? #t))
  (check-false (log-worker-crossing 'previous 3300 #hasheq() #f)))

;; In b46858e6 the natural finished before the Pool. An Overlord
;; was already morphing when the first Zerglings were ordered.
(for ([side '(-1 1)])
  (test-case (format "A completed natural and an Overlord egg do not trigger an early pull, side ~a" side)
    (define (first-pull #:staffed? [staffed? #f] #:split? [split? #f] #:loss [loss #f])
      (caar (hatch-defense side #:early-hatch? #t #:wave #t
                           #:staffed? staffed? #:split? split? #:loss loss)))
    (check-true (<= 2992 (first-pull) 3000))
    (check-equal? (first-pull #:staffed? #t) 2572)
    (check-equal? (first-pull #:split? #t) 2572)
    (check-equal? (first-pull #:loss 2800) 2668)))

(test-case "Honor the first Zergling hatch at either base without delaying an active defense"
  (define (at id type x)
    (hash 'id id 'type type 'x x 'y 42.0 'hp 1200 'build-progress 1.0))
  (define buildings (list (at 1 'hatchery 30.0) (at 2 'hatchery 56.0) (at 3 'spawning-pool 34.0)))
  (define (egg id x progress [aid 1343])
    (hash-set* (at id 'egg x) 'order-ability-id aid 'order-progress progress))
  (define miners (list (at 4 'drone 29.0) (at 5 'larva 30.0)))
  (define wave (list (at 6 'zergling 53.0) (at 7 'zergling 54.0)))
  (define (pull extra #:foes [foes wave] #:engaged? [active? #f] #:larva? [free? #t])
    (define group (if free? miners (list (car miners))))
    (define fp (build-frame-perception 2904 (append group extra) buildings foes '() #:race 'Zerg))
    (worker-defense-enemies fp foes '() (lambda (_) #t) (lambda (_x _y) #f) #:engaged? active?))
  (define training (list (egg 8 30.0 0.3)))
  (check-equal? (pull training) '())
  (check-equal? (pull (list (egg 8 56.0 0.3))) '())
  (check-equal? (pull (cons (egg 9 56.0 0.8) training)) wave)
  (define supply (list (egg 8 30.0 0.3 1344)))
  (check-equal? (pull supply) '())
  (check-equal? (pull supply #:larva? #f) wave)
  (check-equal? (pull (list (egg 8 30.0 0.3 1342))) wave)
  (define trailing (cons (at 10 'zergling 66.0) wave))
  (check-equal? (pull training #:foes trailing) '())
  (check-equal? (pull (cons (at 11 'drone 67.0) training) #:foes trailing) trailing)
  (define split (cons (at 10 'zergling 45.0) wave))
  (check-equal? (pull training #:foes split) split)
  (check-equal? (pull (list (egg 8 30.0 #f))) wave)
  (check-equal? (pull training #:engaged? #t) wave)
  (check-equal? (pull (cons (at 9 'zergling 30.0) training)) wave)
  (check-equal? (pull (cons (at 9 'roach 30.0) training)) wave)
  (define mixed (cons (at 10 'roach 54.0) wave))
  (check-equal? (pull training #:foes mixed) mixed))

(test-case "An unfinished base needs real melee contact before pulling distant miners"
  (define main (hash 'id 1 'type 'hatchery 'x 42.0 'y 42.0 'build-progress 1.0))
  (define nat (hash-set* main 'id 2 'x 68.0 'build-progress 0.92))
  (define ling (hash 'id 3 'type 'zergling 'x 71.0 'y 42.0 'hp 35))
  (define other (hash-set* ling 'id 4 'y 43.0))
  (define (pull a b #:base [base nat] #:danger? [danger? #f])
    (define es (list a b))
    (define fp (build-frame-perception 2640 '() (list main base) es '()))
    (worker-defense-enemies fp es '() (lambda (u) #f) (lambda (x y) danger?)))
  (check-equal? (length (pull ling other)) 2)
  (for ([unfit (in-list (list (hash-set other 'x 76.0)
                               (hash-set other 'type 'reaper)
                               (hash-set other 'type 'drone)
                               (hash-set other 'is-hallucination #t)
                               (hash-set other 'display-type 2)))])
    (check-equal? (pull ling unfit) '()))
  (check-equal? (pull ling other #:danger? #t) '())
  (check-equal? (pull ling other #:base (hash-set nat 'build-progress 0.40)) '())
  (check-equal? (pull ling other #:base (hash-set nat 'flying? #t)) '()))

(test-case "A worker wave must clear the hall, the mineral line and exposed structures"
  (define (at id type x)
    (hash 'id id 'type type 'x x 'y 40.0 'hp 40))
  (define hall (at 1 'nexus 40.0))
  (define patch (at 2 'mineral-field 34.0))
  (define (clear? x #:extra [extra '()] #:patches [patches (list patch)] #:count [n 3])
    (define enemies (for/list ([i (in-range n)]) (at (+ 100 i) 'scv x)))
    (define fp (build-frame-perception 480 '() (cons hall extra) enemies '() #:race 'Protoss))
    (worker-rush-clear? fp enemies patches))
  (check-true (clear? 50.0))
  (check-false (clear? 48.0))
  (check-false (clear? 31.0))
  (check-false (clear? 50.0 #:extra (list (at 3 'gateway 48.0))))
  (check-false (clear? 50.0 #:extra (list (at 4 'nexus 59.0))))
  (check-false (clear? 50.0 #:patches '()))
  (check-false (clear? 50.0 #:count 2)))

;; In the worker rush replays a pursuing group crossed the mineral line
;; perimeter before or just as the first combat unit joined the defense.
;; Use synthetic observations to test the orders that reach the wire.
(for* ([race '(Terran Zerg Protoss)] [reinforce? '(#f #t)] [split? '(#f #t)])
  (test-case (format "~a recalls pursuers, reinforcement ~a, split ~a" race reinforce? split?)
    (define-values (worker hall guard)
      (case race
        [(Terran) (values 'scv 'command-center 'marine)]
        [(Zerg) (values 'drone 'hatchery 'zergling)]
        [(Protoss) (values 'probe 'nexus 'zealot)]))
    (define rt (make-live-bot-runtime #:race race))
    (define (at id type x y)
      (hash 'id id 'type type 'x x 'y (+ 40.0 y) 'hp 40 'max-hp 40))
    (define minerals
      (for/list ([i (in-range 8)])
        (hash-set (at (+ 800 i) 'mineral-field 34.0 (- i 3.5)) 'mineral-contents 1500)))
    (define structures
      (cons (at 1 hall 40.0 0.0)
            (if (eq? race 'Zerg) (list (at 2 'spawning-pool 46.0 0.0)) '())))
    (define recalled (make-hasheqv))
    (define engaged (make-hasheqv))
    (define reengaged? #f)
    (define held? #f)
    (define guard-held? #f)
    (define (pursuer? id) (or (not split?) (< id 106)))
    (for ([f (in-range 400 580 4)])
      (define outside? (<= 444 f 516))
      (define army? (and reinforce? (>= f 444)))
      (define defenders
        (for/list ([i (in-range 16)])
          (define chasing? (and outside? (pursuer? (+ 100 i))))
          (hash-set (at (+ 100 i) worker (if chasing? 48.8 44.0) (- (* i 0.28) 2.0))
                    'order-ability-id (if (and outside? (hash-has-key? recalled (+ i 100))) 3666 23))))
      (define attackers
        (for/list ([i (in-range 15)])
          (define peeling? (and outside? (or (not split?) (< i 9))))
          (hash-set (at (+ 300 i) 'probe (if peeling? 50.3 45.0) (- (* i 0.25) 2.0))
                    'hp (if peeling? 5 40))))
      (define obs
        (hash 'frame f 'race race 'opponent-requested-race 'Protoss
              'base-x 40.0 'base-y 40.0 'natural-x 64.0 'natural-y 40.0
              'enemy-x 126.0 'enemy-y 140.0 'minerals 100 'gas 0
              'worker-supply 16 'supply-used 16 'supply-cap 23 'supply-left 7
              'army-supply (if army? 2 0)
              'ally-buildings structures 'mineral-patches minerals 'neutral-units minerals
              'enemy-units attackers
              'ally-units (if army? (cons (at 3 guard 43.0 3.0) defenders) defenders)))
      (define out (step-live-bot-runtime! rt obs #:skip-sexp-roundtrip? #t))
      (when (and outside? split?)
        (define leases (hash-ref (rt-l2-scratch rt) 'v2-sticky-def-worker-tags '()))
        (check-true (pair? leases))
        (check-false (ormap pursuer? leases)))
      (define cmds (fairplay-step-result-wire-unit-commands (hash-ref out 'fairplay-step-result)))
      (define builders
        (for*/list ([c (in-list cmds)] #:when (memv (fairplay-unit-cmd-ability-id c) '(319 881))
                    [id (in-list (fairplay-unit-cmd-unit-tags c))])
          id))
      (when (and split? outside? army?)
        (for ([c (in-list cmds)]
              #:when (and (memv 3 (fairplay-unit-cmd-unit-tags c))
                          (= 23 (fairplay-unit-cmd-ability-id c))))
          (check-false (<= 300 (fairplay-unit-cmd-target-unit-tag c) 308))
          (check-true (< (fairplay-unit-cmd-target-x c) 48.5))
          (set! guard-held? #t)))
      (for* ([c (in-list cmds)]
             [id (in-list (fairplay-unit-cmd-unit-tags c))] #:when (<= 100 id 115))
        (case (fairplay-unit-cmd-ability-id c)
          [(319 881) ; Supply Depot or Pylon builder now belongs to construction
           (when (< f 444) (hash-remove! engaged id))]
          [(23)
           (cond
             [outside?
              (check-false (pursuer? id) "Do not renew an attack outside the base")
              (check-true (< (fairplay-unit-cmd-target-x c) 48.5))
              (check-false (<= 300 (fairplay-unit-cmd-target-unit-tag c) 308))
              (set! held? #t)]
             [(< f 444) (hash-set! engaged id #t)]
             [(hash-has-key? recalled id) (set! reengaged? #t)])]
          [(3666)
           (when (and outside? (not (memv id builders)))
             (check-true (<= 800 (fairplay-unit-cmd-target-unit-tag c) 807))
             (hash-set! recalled id #t))])))
    (check-true (>= (hash-count engaged) 15))
    (when split? (check-true held? "Keep defending the mineral line"))
    (when (and split? reinforce?) (check-true guard-held?))
    (for ([id (in-list (hash-keys engaged))] #:unless (pursuer? id))
      (hash-remove! engaged id))
    (check-equal? recalled engaged "Recall only pursuing defenders, leaving any builder alone")
    (check-true reengaged?)))

(test-case "Local melee requires a visible worker group touching multiple defenders"
  (define (at id x) (hash 'id id 'type 'probe 'x x 'y 42.0 'hp 20))
  (define us (list (at 1 41.0) (at 2 41.5)))
  (define near (list (at 11 42.0) (at 12 43.0) (at 13 44.0)))
  (define far (list (at 14 48.0) (at 15 49.0) (at 16 50.0)))
  (define (target attackers #:pull [pull us] #:visible [visible attackers])
    (worker-rush-melee (build-frame-perception 420 us '() attackers '())
                       visible pull 41.25 42.0))
  (define wave (append near far))
  (check-equal? (target wave) (car near))
  ;; One miner is still crossing the base, pulling the mean out of reach.
  (define staggered (append us (list (at 3 35.25))))
  (define (staggered-target enemies)
    (worker-rush-melee (build-frame-perception 420 staggered '() enemies '())
                       enemies staggered 39.25 42.0))
  (check-equal? (staggered-target wave) (car near))
  (check-false (staggered-target (cons (car near) far)))
  (check-false (target wave #:pull (cdr us)))
  (check-false (target wave #:visible (cdr wave)))
  (check-false (target (cons (car near) far)))
  (check-false (target (cons (hash-set (car near) 'display-type 2) (cdr wave))))
  (check-false (target (cons (hash-set (car near) 'type 'zealot) (cdr wave)))))

;; A wounded Probe leaves a pack just as the first defender arrives.
;; In the split case seven attackers stay beside the workers and eight
;; pull away. Keep fighting the close group before and after reinforcement.
;; Follow the issued commands through the transition on both spawn sides.
(for* ([race '(Terran Protoss Zerg)] [side '(-1 1)]
       [mode (if (eq? race 'Zerg) '(packed split staggered pool) '(packed split staggered))])
  (test-case (format "~a worker rush stays on the group, side ~a, ~a" race side mode)
    (define split? (not (eq? mode 'packed)))
    (define rt (make-live-bot-runtime #:race race))
    (define-values (worker hall guard hp)
      (case race
        [(Zerg) (values 'drone 'hatchery 'zergling 40)]
        [(Terran) (values 'scv 'command-center 'marine 45)]
        [(Protoss) (values 'probe 'nexus 'zealot 40)]))
    (define (x dx) (+ 141.0 (* dx side)))
    (define (point id type dx dy health)
      (hash 'id id 'type type 'x (x dx) 'y (+ 137.0 dy) 'hp health 'max-hp health))
    (define miners
      (for/list ([i (in-range 16)])
        (define late? (and (eq? mode 'staggered) (< i 4)))
        (hash-set (point (+ 100 i) worker (if late? -3.0 4.0) (- (* i 0.28) 2.0) hp)
                  'order-ability-id 23)))
    (define patches
      (for/list ([i (in-range 8)])
        (hash-set* (point (+ 8000 i) 'mineral-field -6.0 (- i 3.5) 900)
                   'minerals 1500 'mineral-contents 1500)))
    (define before-guard? #f)
    (define workers-ordered? #f)
    (define guard-ordered? #f)
    (define recalled? #f)
    (define reengaged? #f)
    (for ([f (in-range 400 816 4)])
      ;; First the whole wave peels off, then it returns to the miners.
      (define outside? (<= 560 f 700))
      (define chasing? (<= 560 f 608))
      (define joined? (>= f 444))
      (define attackers
        (for/list ([i (in-range 15)])
          (point (+ i 300) 'probe (cond [outside? 12.8]
                                       [(and split? (> i 6)) 8.2]
                                       [(and (<= 444 f 516) (zero? i)) 10.3]
                                       [else 5.0])
                 (if split? (- (* 0.5 (modulo i 8)) 1.75) (- (* 0.25 i) 2.0))
                 (if (= i (if split? 7 0)) 5 40))))
      (define obs
        (hash 'frame f 'race race 'actual-race race 'opponent-requested-race 'Protoss
              'army-supply (if joined? 2 0) 'worker-supply 16 'ideal-mineral-harvesters 16
              'supply-used 16 'supply-cap 23 'supply-left 7 'minerals 100 'gas 0
              'base-x 141.0 'base-y 137.0 'enemy-x (x 65.0) 'enemy-y 40.0
              'natural-x (x 26.0) 'natural-y 141.0 'map-width 260 'map-height 196
              'mineral-patches patches 'neutral-units patches
              'ally-buildings
              (cons (hash-set (point 200 hall 0.0 0.0 1500) 'build-progress 1.0)
                    (if (eq? mode 'pool)
                        (list (hash-set (point 201 'spawning-pool 3.5 4.0 1000) 'build-progress 1.0))
                        '()))
              'ally-units (if joined? (cons (hash-set (point 400 guard (if chasing? 11.4 3.0) 0.0 40)
                                                'order-ability-id (if (and outside? recalled?) 16 23))
                                      miners) miners)
              'enemy-units attackers))
      (define out (step-live-bot-runtime! rt obs #:skip-sexp-roundtrip? #t))
      (define cmds (fairplay-step-result-wire-unit-commands (hash-ref out 'fairplay-step-result)))
      (for ([c (in-list cmds)] #:when (or joined? split?))
        (define tags (fairplay-unit-cmd-unit-tags c))
        (define miners? (ormap (lambda (t) (<= 100 t 115)) tags))
        (when (member 400 tags)
          (cond
            [outside?
             (check-false (= 23 (fairplay-unit-cmd-ability-id c)) "Do not renew pursuit")
             (when (and chasing? (= 16 (fairplay-unit-cmd-ability-id c)))
               (check-true (< (abs (- (fairplay-unit-cmd-target-x c) (x 0.0))) 5.0))
               (set! recalled? #t))]
            [(< f 560) (check-false miners?) (set! guard-ordered? #t)]
            [(= 23 (fairplay-unit-cmd-ability-id c)) (set! reengaged? #t)]))
        (when (and (< f 560) miners? (= 23 (fairplay-unit-cmd-ability-id c)))
          (when (or joined? (>= (length tags) 3))
            (check-equal? (fairplay-unit-cmd-target-unit-tag c) 0 (format "frame ~a" f))
            (check-= (fairplay-unit-cmd-target-x c) (x 5.0) 1.5 (format "frame ~a" f))
            (cond [(not joined?) (set! before-guard? #t)]
                  [(< f 520) (set! workers-ordered? #t)])))))
    (when split? (check-true before-guard?))
    (check-true workers-ordered?)
    (check-true guard-ordered?)
    (check-true recalled?)
    (check-true reengaged?)))

(test-case "A split worker rush draws displaced guards home without abandoning exposed buildings"
  (define (at id type x) (hash 'id id 'type type 'x x 'y 40.0 'hp 40))
  (define (post #:x [x 53.0] #:extra [extra '()] #:guards [n 2] #:attackers [more '()])
    (define us (cons (at 1 'drone 35.0)
                     (for/list ([i (in-range n)]) (at (+ 10 i) 'zergling 51.0))))
    (define enemies (append more (for/list ([i (in-range 4)]) (at (+ 100 i) 'scv x))))
    (define fp (build-frame-perception 640 us (cons (at 3 'hatchery 40.0) extra)
                                       enemies '() #:race 'Zerg))
    (worker-rush-guard-post
     fp (fp-grid-query-radius (frame-perception-enemy-ground-grid fp) 40.0 40.0 22.0)
     (list (hash-set (at 4 'mineral-field 34.0) 'mineral-contents 1500))))
  (check-true (guard-post-clear? (post)))
  (check-false (guard-post-clear? (post #:attackers (list (at 300 'scv 35.0)))))
  (check-false (post #:x 31.0))
  (check-false (post #:extra (list (at 7 'spawning-pool 51.0))))
  (check-false (post #:extra (list (at 8 'hatchery 62.0))))
  (check-false (post #:guards 4))
  (check-false (post #:attackers (list (at 300 'marine 46.0)))))

;; A single-base defense should retain the mineral line while the pack
;; circles outside, then react immediately to a breach from either side.
(for* ([race '(Zerg Protoss Terran)] [side '(-1 1)])
  (test-case (format "~a defends the line without following retreating Lings, side ~a" race side)
    (define rt (make-live-bot-runtime #:race race))
    (define-values (worker hall)
      (case race [(Zerg) (values 'drone 'hatchery)] [(Protoss) (values 'probe 'nexus)]
            [else (values 'scv 'command-center)]))
    (define (at id type dx dy)
      (hash 'id id 'type type 'x (+ 40.0 (* dx side)) 'y (+ 40.0 dy) 'hp 40 'max-hp 40))
    (define miners
      (for/list ([i (in-range 15)])
        (hash-set* (at (+ 100 i) worker -4.0 (- (* i 0.5) 3.5))
                   'order-ability-id 3666 'order-target-id (+ 800 (modulo i 8)))))
    (define minerals
      (for/list ([i (in-range 8)])
        (hash-set (at (+ 800 i) 'mineral-field -6.0 (- i 3.5)) 'mineral-contents 1500)))
    (define buildings
      (cons (at 1 hall 0.0 0.0)
            (if (eq? race 'Zerg) (list (at 2 'spawning-pool 0.0 6.0)) '())))
    (for ([frame '(4480 4508 4536 4564 4592 4620)]
          [x '(12.0 8.0 9.0 13.0 9.0 -8.0)]
          [fight? '(#f #t #t #f #f #t)])
      (define step
        (step-live-bot-runtime!
         rt (hash 'frame frame 'race race 'enemy-race 'Zerg
                  'base-x 40.0 'base-y 40.0 'enemy-x 140.0 'enemy-y 140.0
                  'minerals 85 'gas 0 'supply-used 15 'supply-cap 30
                  'ally-buildings buildings 'mineral-patches minerals
                  'ally-units
                  (if (= frame 4564)
                      (for/list ([m (in-list miners)])
                        (hash-set* m 'x (+ 40.0 (* 7.0 side)) 'order-ability-id 23 'order-target-id 400))
                      miners)
                  'enemy-units (for/list ([i (in-range 12)])
                                 (at (+ 400 i) 'zergling x (* 0.5 (- i 6)))))))
      (define leases (hash-ref (rt-l2-scratch rt) 'v2-sticky-def-worker-tags '()))
      (check-equal? (pair? leases) fight? (format "worker leases at ~a" frame))
      (define orders (hash-ref step 'actions))
      (define (issued? kind)
        (for/or ([a (in-list orders)])
          (and (eq? kind (car a)) (<= 100 (cadr a) 114))))
      (when (= frame 4564) (check-true (issued? 'harvest-mineral)))
      (when (or (not fight?) (= frame 4508) (= frame 4620))
        (check-equal? (issued? 'attack-pos) fight? (format "attack at ~a" frame))))))

(test-case "Only stand down when the whole pack is clear of the base and friendly units"
  (define (at id type x) (hash 'id id 'type type 'x x 'y 40.0 'hp 40))
  (define pack (for/list ([id '(10 11 12)]) (at id 'zergling 53.0)))
  (define patch (at 4 'mineral-field 34.0))
  (define (defend enemies #:extra [extra '()] #:units [units '()] #:patches [patches (list patch)])
    (define fp (build-frame-perception 4480 units (cons (at 1 'nexus 40.0) extra) enemies '()
                                       #:race 'Protoss))
    (worker-defense-enemies fp enemies '() (lambda (_) #t) (lambda (_x _y) #f)
                            #:patches patches))
  (for ([lings (list pack (cdr pack) (cddr pack))])
    (check-equal? (defend lings) '()))
  (define flank (list (at 13 'roach 54.0) (at 14 'roach 55.0)))
  (check-equal? (defend flank) '())
  (check-equal? (defend (append flank pack)) '())
  (check-equal? (defend flank #:extra (list (at 2 'pylon 49.0))) flank)
  (define miner (at 3 'probe 49.5))
  (check-equal? (defend flank #:units (list miner)) flank)
  (check-equal? (defend flank #:units (list (hash-set miner 'order-ability-id 23))) '())
  (check-equal? (defend flank #:patches (list (at 4 'mineral-field 49.0))) flank)
  (check-equal? (defend pack #:patches '()) pack)
  (check-equal? (defend pack #:extra (list (at 2 'pylon 51.0))) pack)
  (check-equal? (defend pack #:extra (list (at 2 'nexus 69.0))) pack)
  (check-equal? (defend pack #:units (list (at 3 'probe 52.0))) pack)
  (check-equal? (defend pack #:units (list (at 3 'zealot 52.0))) pack)
  (for ([other (list (at 5 'zergling 43.0) (at 5 'zergling 31.0) (at 5 'zealot 53.0))])
    (define incoming (cons other pack))
    (check-equal? (defend incoming) incoming)))

;; Two Probes converge on one miner. Neither reveals an attack order.
;; A second scout outside the fight should not draw another defender.
(for* ([race '(Protoss Terran Zerg)] [side '(-1 1)] [mode '(passive lone separate pair)])
  (test-case (format "~a mineral line contact, side ~a, ~a" race side mode)
    (define rt (make-live-bot-runtime #:race race))
    (define-values (worker hall hp)
      (case race
        [(Protoss) (values 'probe 'nexus 40)]
        [(Terran) (values 'scv 'command-center 45)]
        [(Zerg) (values 'drone 'hatchery 40)]))
    (define (at id kind dx dy health)
      (hash 'id id 'type kind 'x (+ 40.0 (* side dx)) 'y (+ 40.0 dy)
            'hp health 'max-hp hp 'build-progress 1.0))
    (define n (case mode [(passive) 0] [(pair) 2] [else 1]))
    (define sent? #f)
    (for ([f (in-range 140 204 4)])
      (define hit? (and (>= f 156) (positive? n)))
      (define miners
        (for/list ([i (in-range 12)])
          (define hurt? (and hit? (or (zero? i) (and (eq? mode 'separate) (= i 8)))))
          (at (+ 100 i) worker 3.5 (* i 0.5) (if hurt? (- hp 5) hp))))
      (define obs
        (hash 'frame f 'race race 'enemy-race 'Protoss
              'base-x 40.0 'base-y 40.0 'enemy-x 140.0 'enemy-y 140.0
              'minerals 40 'gas 0 'supply-used 12 'supply-cap 23
              'mineral-patches
              (for/list ([i (in-range 8)])
                (hash-set (at (+ 800 i) 'mineral-field 6.0 (- i 3.5) 1500) 'mineral-contents 1500))
              'ally-buildings (list (at 200 hall 0.0 0.0 1500))
              'ally-units miners
              'enemy-units (list (at 300 'probe 4.25 0.0 40)
                                 (at 301 'probe (if (eq? mode 'lone) 10.0 4.25)
                                     (if (eq? mode 'separate) 4.0 0.75) 40))))
      (define step (hash-ref (step-live-bot-runtime! rt obs) 'fairplay-step-result))
      (define tags (hash-ref (rt-l2-scratch rt) 'v2-sticky-def-worker-tags '()))
      (when (<= f 176)
        (check-equal? (length tags) (if hit? n 0) (format "frame ~a" f)))
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands step))]
            #:when (= (fairplay-unit-cmd-ability-id cmd) 23))
        (check-true hit?)
        (when (and (= (length tags) n) (equal? (sort (fairplay-unit-cmd-unit-tags cmd) <) (sort tags <)))
          (set! sent? #t))))
    (check-equal? sent? (positive? n))))
