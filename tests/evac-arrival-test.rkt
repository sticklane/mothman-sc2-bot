#lang racket/base
(require rackunit racket/set "../lib/plan/worker-saturation-policy.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/bot-runtime.rkt" "../lib/fairplay/fairplay-types.rkt")

;; The raid persists at the main. Some workers finish the move to the
;; natural, one remains in transit and the others have yet to leave.
(define (exercise mode #:flight [flight #f])
  (define rt (make-live-bot-runtime #:race 'Protoss))
  (define bases
    (for/list ([x '(40.0 70.0)] [id '(200 201)])
      (hash 'id id 'type 'nexus 'x x 'y 40.0 'hp 1000 'build-progress 1.0)))
  (define minerals
    (for*/list ([x (if (eq? mode 'empty) '(34.0) '(34.0 76.0))] [i (in-range 8)])
      (define contents (if (and (eq? mode 'depleted-edge) (> x 70) (< i 3)) 0 1500))
      (hash 'id (+ (if (< x 40) 8000 9000) i) 'type 'mineral-field
            'x x 'y (+ 36.5 i) 'minerals contents 'mineral-contents contents)))
  (define (oracle tag x)
    (hash 'id tag 'type 'oracle 'x x 'y 40.0 'hp 100 'flying? #t))
  (define aircraft
    (if flight
        (for/list ([i (in-range 6)])
          (hash-set (oracle (+ 400 i) (+ (if (eq? mode 'flyover) 34.0 71.0) i)) 'type flight))
        '()))
  (define (step frame arrived?)
    (define workers
      (for/list ([i (in-range 12)])
        ;; A packed group spills past the first patch, outside both the
        ;; Nexus and the centroid arrival circles. One Probe is still moving.
        (define edge? (and arrived? (<= i 5) (memq mode '(edge depleted-edge second-raid))))
        (hash 'id (+ 100 i) 'type 'probe 'hp 40 'max-hp 40 'shield 20
              'x (cond [(and arrived? (<= i 5) (memq mode '(crowd crowd-danger other unconfirmed))) 64.0]
                       [edge? (+ 74.0 (* 0.6 i))]
                       [(or (not arrived?) (> i 6)) 36.0] [(= i 6) 55.0] [(= i 4) 75.0] [else 68.0])
              'y (if edge? 35.0 (+ 37.25 (* 0.5 i)))
              'order-ability-id (cond [(not arrived?) 3666] [(= i 5) 16]
                                      [(and edge? (= i 4)) 298] [else 0])
              'order-target-id (if (and edge? (= i 4)) 9000 0))))
    (define attackers
      (cond [(or (= frame 9000) (and (eq? mode 'resume) (>= frame 9200))) '()]
            [(and arrived? (memq mode '(second-raid crowd-danger))) (list (oracle 300 34.0) (oracle 301 75.0))]
            [(eq? mode 'flyover) aircraft]
            [else (cons (oracle 300 34.0) aircraft)]))
    (define obs
      (hash 'race 'Protoss 'enemy-race 'Protoss 'frame frame
            'base-x 40.0 'base-y 40.0 'enemy-x 140.0 'enemy-y 140.0
            'natural-x 70.0 'natural-y 40.0 'minerals (if (and (eq? mode 'resume) (>= frame 9040)) 800 80) 'gas 0
            'supply-used (if (eq? mode 'resume) 24 12) 'supply-cap (if (eq? mode 'resume) 30 40)
            'expansion-pads '((40.0 . 40.0) (70.0 . 40.0))
            'ally-buildings bases 'mineral-patches minerals 'ally-units workers 'enemy-units attackers))
    (fairplay-step-result-wire-unit-commands
     (hash-ref (step-live-bot-runtime! rt obs) 'fairplay-step-result)))
  (void (step 9000 #f))
  (define first-orders (step 9004 #f))
  (define evac (hash-ref (rt-l2-scratch rt) 'v2-raid-evac-worker-ht))
  (unless (eq? mode 'flyover) (check-true (hash-has-key? evac 100)))
  (cond
    [(eq? mode 'flyover)
     (define moved
       (for*/set ([frame (in-range 9004 9120 4)]
                  [cmd (in-list (if (= frame 9004) first-orders (step frame #f)))]
                  #:when (= (fairplay-unit-cmd-ability-id cmd) 16)
                  [tag (in-list (fairplay-unit-cmd-unit-tags cmd))]
                  #:when (<= 100 tag 111))
         tag))
     (list (hash-count evac) (set-count moved))]
    [(eq? mode 'resume)
     ;; Keep the workers in place and fund a Pylon during the raid.
     ;; Once the attackers leave, construction should resume.
     (define (pylon-order? first last)
       (for*/or ([f (in-range first last 4)]
                 [cmd (in-list (step f #f))])
         (= (fairplay-unit-cmd-ability-id cmd) 881)))
     (check-equal? (hash-count evac) 12)
     (check-false (pylon-order? 9008 9200))
     (check-true (pylon-order? 9200 9600))
     (check-true (hash-empty? evac))]
    [else
     ;; Simulate admission of a hall MOVE and two withheld or unrelated orders.
     (when (memq mode '(crowd crowd-danger other unconfirmed))
       (for ([wid (in-range 100 106)])
         (hash-set! evac wid
                    (case mode
                      [(unconfirmed) (vector 200 -1000 #f #f)]
                      [(other) (vector 200 9004 112.0 40.0)]
                      [else (vector 200 9004 69.0 40.0)]))))
     (define orders (step 9200 #t))
     (check-true (hash-has-key? evac 105))
     (check-true (hash-has-key? evac 106))
     (check-true (hash-has-key? evac 109))
     (case mode
       [(clear edge crowd)
        (for ([wid (in-range 100 105)]) (check-false (hash-has-key? evac wid)))
        (check-not-false
         (for*/or ([f (in-range 9200 9424 4)]
                   [cmd (in-list (if (= f 9200) orders (step f #t)))])
           (and (= (fairplay-unit-cmd-ability-id cmd) 3666)
                (>= (fairplay-unit-cmd-target-unit-tag cmd) 9000)
                (for/or ([wid (in-list (fairplay-unit-cmd-unit-tags cmd))]) (<= 100 wid 104)))))]
       [else
        (check-true (hash-has-key? evac 100) (symbol->string mode))
        (check-true (hash-has-key? evac 104))])]))
(for-each exercise '(clear edge depleted-edge second-raid empty resume crowd crowd-danger other unconfirmed))

(test-case "Air-only weapons neither displace miners nor close an escape destination"
  (for ([unit '(corruptor viking-fighter phoenix)])
    (check-equal? (exercise 'flyover #:flight unit) '(0 0) (symbol->string unit))
    (exercise 'clear #:flight unit)))

(test-case "Ground fire and possible drops still cause a full evacuation"
  (for ([unit '(mutalisk brood-lord medivac)])
    (check-equal? (exercise 'flyover #:flight unit) '(12 12) (symbol->string unit))))

(test-case "The siege perimeter counts nearby grounded Vikings without counting the escort"
  (define (pressure types distance)
    (define units
      (for/list ([sym types] [i (in-naturals 300)])
        (hash 'id i 'type sym 'x (+ 50.0 distance) 'y 50.0 'hp 80)))
    (define fp (build-frame-perception 9000 '() '() units '() #:race 'Terran))
    (define-values (near outer workers)
      (mineral-line-pressure fp 50.0 50.0 (lambda (u enemy?) #t)))
    (list near outer workers))
  (define mixed '(corruptor phoenix viking-fighter viking-assault))
  (check-equal? (pressure mixed 8.0) (pressure '(viking-assault) 8.0))
  (check-true (positive? (car (pressure mixed 8.0))))
  (check-equal? (car (pressure mixed 15.0)) 0.0)
  (check-true (positive? (cadr (pressure mixed 15.0))))
  (check-equal? (pressure mixed 17.0) '(0.0 0.0 0))
  (check-equal? (pressure '(scv scv) 8.0) '(0.0 0.0 2))
  (check-equal? (pressure '(scv scv scv) 8.0) '(120.0 0.0 3)))

;; Keep the group at the exit after an accepted MOVE, as happens when
;; workers pile up against each other. The destination is off screen.
(test-case "Mineral walk out of a melee crowd after the first evacuation move"
  (define (exercise-retry mode)
    (define rt (make-live-bot-runtime #:race 'Protoss))
    (define bases
      (for/list ([x '(40.0 70.0)] [id '(200 201)])
        (hash 'id id 'type 'nexus 'x x 'y 40.0 'hp 1000 'build-progress 1.0)))
    (define minerals
      (for*/list ([x '(34.0 76.0)] [i (in-range 8)])
        (define contents (if (and (> x 70) (eq? mode 'depleted)) 0 1500))
        (hash 'id (+ (if (< x 40) 8000 9000) i) 'type 'mineral-field
              'x x 'y (+ 36.5 i) 'minerals contents 'mineral-contents contents)))
    (define pack
      (for/list ([id (in-range 300 310)])
        (hash 'id id 'type 'zergling 'x 33.0 'y (+ 37.5 (* 0.5 (- id 300))) 'hp 35)))
    (define walking (make-hasheqv))
    (define departed (make-hasheqv))
    (define saved (make-hasheqv))
    (for ([f (in-range 7000 7316 4)])
      (define workers
        (for/list ([id (in-range 100 112)])
          (define dest (hash-ref walking id #f))
          (define patch (hash-ref saved id #f))
          (hash 'id id 'type 'probe 'hp 20 'shield 20 'max-hp 20 'max-shield 20
                'x (cond [(and patch (= f 7312)) 75.0]
                         [(and dest (or (eq? mode 'jam) (and (eq? mode 'partial) (even? id))))
                          ;; Move about one worker speed, then jam at the ramp or keep going.
                          (min (if (eq? mode 'jam) 42.0 70.0)
                               (+ 36.0 (* 0.15 (- f (hash-ref departed id)))))]
                         [else 36.0])
                'y (+ 37.25 (* 0.5 (- id 100)))
                'order-ability-id (cond [patch 298] [dest 16] [else 3666])
                'order-target-x (and dest (car dest)) 'order-target-y (and dest (cdr dest))
                'order-target-id (or patch (if dest 0 8000)))))
      (define enemies
        (cond [(< f 7020) '()]
              [(and (eq? mode 'blocked) (positive? (hash-count walking)))
               (cons (hash 'id 500 'type 'stalker 'x 55.0 'y 40.0 'hp 80) pack)]
              [else pack]))
      (define obs
        (hash 'race 'Protoss 'enemy-race 'Zerg 'frame f 'base-x 40.0 'base-y 40.0
              'enemy-x 140.0 'enemy-y 140.0 'natural-x 70.0 'natural-y 40.0
              'minerals 80 'gas 0 'supply-used 12 'supply-cap 40
              'expansion-pads '((40.0 . 40.0) (70.0 . 40.0))
              'ally-buildings bases
              ;; Live observations can reorder the same patches after a click.
              'mineral-patches (if (and (eq? mode 'jam) (positive? (hash-count saved)))
                                   (reverse minerals) minerals)
              'ally-units workers 'enemy-units enemies))
      (define result (step-live-bot-runtime! rt obs))
      (for* ([cmd (in-list (fairplay-step-result-wire-unit-commands (hash-ref result 'fairplay-step-result)))]
             [id (in-list (fairplay-unit-cmd-unit-tags cmd))]
             #:when (and (>= f 7020) (<= 100 id 111)))
        (case (fairplay-unit-cmd-ability-id cmd)
          [(16)
           (check-false (hash-has-key? saved id) "Do not interrupt the mineral walk")
           (define x (fairplay-unit-cmd-target-x cmd))
           (when (< (abs (- x 70)) 3)
             (hash-ref! departed id f)
             (hash-set! walking id (cons x (fairplay-unit-cmd-target-y cmd))))]
          [(3666)
           (define patch (fairplay-unit-cmd-target-unit-tag cmd))
           (when (<= 9000 patch 9007)
             (check-true (hash-has-key? walking id))
             (when (eq? mode 'partial) (check-true (odd? id)))
             (when (eq? mode 'jam)
               (check-true (> (- f (hash-ref departed id)) 48) "Wait for the moving group to stall"))
             (check-false (hash-has-key? saved id))
             (check-true (< f 7312))
             (hash-set! saved id patch))])))
    (define evac (hash-ref (rt-l2-scratch rt) 'v2-raid-evac-worker-ht))
    (for ([id (in-hash-keys saved)])
      (check-false (hash-has-key? evac id) "Resume saturation at the safe mineral line"))
    (check-true (positive? (hash-count walking)))
    (hash-count saved))
  (check-equal? (exercise-retry 'clear) 12)
  (check-equal? (exercise-retry 'partial) 6)
  (check-equal? (exercise-retry 'jam) 12)
  (check-equal? (exercise-retry 'blocked) 0)
  (check-equal? (exercise-retry 'depleted) 0))

;; Exclusions must hold even when the returning-worker fallback is used.
(test-case "Builder selection honors evacuation until defense releases a worker"
  (define team (for/list ([i (in-range 1 7)]) (hash 'id i)))
  (define evacuating (make-hasheqv '((1 . #t) (2 . #t))))
  (define (picks proxy?)
    (map (lambda (w) (hash-ref w 'id))
         (builder-candidates team 100 (seteqv 3) evacuating 4 5 (seteqv 2)
                             proxy? (hasheqv 6 90) #hasheqv())))
  (check-equal? (picks #f) '(6))
  (check-equal? (picks #t) '(6))
  (hash-set! evacuating 6 #t)
  (check-equal? (picks #f) '())
  (check-equal? (picks #t) '())
  (hash-remove! evacuating 1)
  (check-equal? (picks #f) '(1))
  (hash-remove! evacuating 2)
  (check-equal? (picks #t) '(2)))

;; Hold a second line under fire after the main clears. Inject arrivals
;; and feed each emitted Gather back into the next observation. Leave
;; defenders at the attacked base so the large pull is local to the raid.
(test-case "A large defense pull leaves local mining open for free arrivals"
  (define rt (make-live-bot-runtime #:race 'Protoss))
  (define (unit tag type x y hp)
    (hash 'id tag 'type type 'x x 'y y 'hp hp 'max-hp hp 'build-progress 1.0))
  (define patches
    (for*/list ([x '(34.0 72.0)] [i (in-range 8)])
      (hash-set* (unit (+ (if (< x 40) 8000 9000) i) 'mineral-field x (+ 36.5 i) 1500)
                 'minerals 1500 'mineral-contents 1500)))
  (define gathers (make-hasheqv))
  (define scratch (rt-l2-scratch rt))
  (for ([dt (in-range 0 636 4)])
    (define arrived? (>= dt 244))
    (define workers
      (for/list ([i (in-range 40)])
        (define tag (+ 100 i))
        (define home? (< i 16))
        (define stays? (>= i 32))
        (define mining? (or stays? home? (zero? dt) (hash-has-key? gathers tag)))
        (hash-set* (unit tag 'probe (cond [home? 36.0] [stays? 71.0] [arrived? 42.5] [else 69.0])
                         (+ 36.5 (* 0.45 (modulo i 16))) 40)
                   'shield 20 'order-ability-id (cond [mining? 3666] [arrived? 0] [else 16])
                   'order-target-id (if mining?
                                        (hash-ref gathers tag (+ (if home? 8000 9000) (modulo i 8)))
                                        0))))
    (define obs
      (hash 'race 'Protoss 'enemy-race 'Terran 'frame (+ 3332 dt)
            'base-x 40.0 'base-y 40.0 'enemy-x 140.0 'enemy-y 140.0 'natural-x 66.0 'natural-y 40.0
            'minerals 0 'gas 0 'supply-used 40 'supply-cap 48 'worker-supply 40
            'expansion-pads '((40.0 . 40.0) (66.0 . 40.0))
            'ally-buildings (list (unit 200 'nexus 40.0 40.0 1000) (unit 201 'nexus 66.0 40.0 1000))
            'mineral-patches patches 'ally-units workers 'enemy-units
            (append (if (< dt 172) (list (unit 400 'reaper 38.0 40.0 60)) '())
                    (for/list ([i (in-range 6)]) (unit (+ 300 i) 'marine 72.0 (+ 37.0 i) 45))
                    (list (unit 500 'cyclone 72.0 40.0 120)))))
    (define result (step-live-bot-runtime! rt obs #:skip-sexp-roundtrip? #t))
    (define commands (fairplay-step-result-wire-unit-commands (hash-ref result 'fairplay-step-result)))
    (define leases (hash-ref scratch 'v2-sticky-def-worker-tags '()))
    (when arrived? (check-true (andmap (lambda (id) (>= id 132)) leases)))
    (for* ([cmd (in-list commands)]
           #:when (and arrived? (= (fairplay-unit-cmd-ability-id cmd) 3666))
           [tag (in-list (fairplay-unit-cmd-unit-tags cmd))] #:when (<= 116 tag 131))
      (check-false (memv tag leases))
      (define target (fairplay-unit-cmd-target-unit-tag cmd))
      (check-true (<= 8000 target 8007))
      (when (>= (length leases) 6) (hash-set! gathers tag target))))
  (check-true (positive? (hash-count gathers))))

;; The first line is temporarily unsafe. An unseen raider could return,
;; but once all deaths are observed the other line can escape to it.
(test-case "Two simultaneous raids reopen a crossing only after confirmed kills"
  (define (exercise mode)
    (define rt (make-live-bot-runtime #:race 'Protoss))
    (define (u tag kind x y hp)
      (hash 'id tag 'type kind 'x x 'y y 'hp hp 'max-hp hp 'build-progress 1.0))
    (define minerals
      (for*/list ([x '(34.0 72.0)] [i (in-range 8)])
        (hash-set* (u (+ (if (< x 40) 8000 9000) i) 'mineral-field x (+ 36.5 i) 1500)
                   'minerals 1500 'mineral-contents 1500)))
    (define workers
      (for/list ([i (in-range 32)])
        (hash-set* (u (+ 100 i) 'probe (if (< i 16) 36.0 69.0) (+ 36.5 (* 0.45 (modulo i 16))) 40)
                   'shield 20 'order-ability-id 3666
                   'order-target-id (+ (if (< i 16) 8000 9000) (modulo i 8)))))
    (define departures '())
    (define cleared #f)
    (for ([dt (in-range 0 236 4)])
      (define attacks
        (append (if (< dt 160) (list (u 400 'marine 34.0 40.0 45)) '())
                (if (< dt 164) (list (u 401 'marine 34.0 41.0 45) (u 403 'marine 35.0 41.0 45)) '())
                (if (and (eq? mode 'relief) (>= dt 164)) (list (u 402 'marine 34.0 40.0 45) (u 404 'marine 34.0 41.0 45)) '())
                (for/list ([i (in-range 6)]) (u (+ 300 i) 'marine 74.0 (+ 37.0 i) 45))
                (list (u 500 'cyclone 74.0 40.0 120))))
      (define deaths
        (cond [(and (= dt 160) (not (memq mode '(missing late)))) '(400)]
              [(= dt 164) '(401 403)]
              [(and (= dt 176) (eq? mode 'late)) '(400)]
              [else '()]))
      (define obs
        (hash 'race 'Protoss 'enemy-race 'Terran 'frame (+ 9000 dt)
              'base-x 40.0 'base-y 40.0 'enemy-x 140.0 'enemy-y 140.0
              'natural-x 66.0 'natural-y 40.0 'dead-unit-tags deaths
              'minerals 0 'gas 0 'supply-used 32 'supply-cap 40 'worker-supply 32
              'expansion-pads '((40.0 . 40.0) (66.0 . 40.0))
              'ally-buildings (list (u 200 'nexus 40.0 40.0 1000) (u 201 'nexus 66.0 40.0 1000))
              'mineral-patches minerals 'ally-units workers 'enemy-units attacks))
      (define result (step-live-bot-runtime! rt obs #:skip-sexp-roundtrip? #t))
      (define active (hash-ref (rt-l2-scratch rt) 'v2-raid-evac-state-ht))
      (when (= dt 156)
        (check-true (and (hash-has-key? active 200) (hash-has-key? active 201))))
      (when (and (>= dt 160) (not cleared) (not (hash-has-key? active 200)))
        (set! cleared dt))
      (for* ([cmd (in-list (fairplay-step-result-wire-unit-commands (hash-ref result 'fairplay-step-result)))]
             #:when (and (= (fairplay-unit-cmd-ability-id cmd) 16)
                         (< (abs (- (fairplay-unit-cmd-target-x cmd) 40.0)) 3.0))
             [tag (in-list (fairplay-unit-cmd-unit-tags cmd))] #:when (<= 116 tag 131))
        (set! departures (cons dt departures))))
    (list cleared (and (pair? departures) (apply min departures))))
  (define confirmed (exercise 'killed))
  (define missing (exercise 'missing))
  (check-equal? (car confirmed) 164)
  (check-equal? (car missing) 212)
  (check-true (and (cadr confirmed) (< (cadr confirmed) (car missing))))
  (check-equal? (exercise 'relief) '(#f #f))
  (check-equal? (car (exercise 'late)) 176))

(test-case "A guarded crossing leaves a full local line available to an idle worker"
  (define (target guarded?)
    (define rt (make-live-bot-runtime #:race 'Zerg))
    (define bases
      (for/list ([x '(40.0 90.0)] [id '(200 201)])
        (hash 'id id 'type 'hatchery 'x x 'y 40.0 'hp 1500 'build-progress 1.0
              'assigned-harvesters (if (= id 200) 0 16) 'ideal-harvesters 16)))
    (define patches
      (for*/list ([x '(34.0 96.0)] [i (in-range 8)])
        (hash 'id (+ (if (< x 40) 8000 9000) i) 'type 'mineral-field
              'x x 'y (+ 36.5 i) 'minerals 1500 'mineral-contents 1500)))
    (define workers
      (for/list ([i (in-range 17)])
        (hash 'id (+ i 100) 'type 'drone 'hp 40 'max-hp 40 'x 94.0 'y (+ 36.0 (* i 0.5))
              'order-ability-id (if (= i 16) 0 1183)
              'order-target-id (if (= i 16) 0 (+ 9000 (modulo i 8))))))
    (define obs
      (hash 'race 'Zerg 'enemy-race 'Terran 'base-x 40.0 'base-y 40.0
            'natural-x 90.0 'natural-y 40.0 'enemy-x 140.0 'enemy-y 140.0
            'minerals 0 'gas 0 'supply-used 17 'supply-cap 24 'worker-supply 17
            'expansion-pads '((40.0 . 40.0) (90.0 . 40.0))
            'ally-buildings bases 'mineral-patches patches 'ally-units workers
            'enemy-units (if guarded? (list (hash 'id 500 'type 'marine 'x 65.0 'y 40.0 'hp 45)) '())))
    (for*/first ([frame (in-range 440 664 4)]
                 [cmd (in-list (fairplay-step-result-wire-unit-commands
                                (hash-ref (step-live-bot-runtime! rt (hash-set obs 'frame frame))
                                          'fairplay-step-result)))]
                 #:when (and (= 3666 (fairplay-unit-cmd-ability-id cmd))
                             (memv 116 (fairplay-unit-cmd-unit-tags cmd))))
      (fairplay-unit-cmd-target-unit-tag cmd)))
  (define open (target #f))
  (define guarded (target #t))
  (check-true (and open (<= 8000 open 8007)))
  (check-true (and guarded (<= 9000 guarded 9007))))
