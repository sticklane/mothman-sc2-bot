#lang racket/base
(require rackunit racket/set racket/promise
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/worker-retreat.rkt"
         "../lib/tactics/mineral-line-defense.rkt"
         (only-in "../lib/plan/worker-saturation-policy.rkt" worker-defense-miner-reserve)
         "../lib/bot-runtime.rkt" "../lib/fairplay/fairplay-types.rkt")

;; Exercise the handoff between attack assignments and evacuation through
;; the action governor. The injected health and position changes are inputs.
(define (run race side damage)
  (define injured? (= damage 15))
  (define replaced? #f)
  (define returned? #f)
  (define rt (make-live-bot-runtime #:race race))
  (define-values (worker hall hp shield guard)
    (case race
      [(Protoss) (values 'probe 'nexus 20 20 'zealot)]
      [(Zerg) (values 'drone 'hatchery 40 0 'queen)]
      [(Terran) (values 'scv 'command-center 45 0 'marine)]))
  (define (x dx) (+ 40.0 (* dx side)))
  (define patches
    (for/list ([i (in-range 8)])
      (hash 'id (+ 8000 i) 'type 'mineral-field 'x (x -6.0) 'y (+ 36.5 i)
            'minerals 1500 'mineral-contents 1500)))
  (define (frame! f)
    ;; The center worker takes a hit at contact, then steps out of reach.
    (define miners
      (for/list ([i (in-range 14)])
        (define lost (if (and (= i 7) (>= f 1840)) damage 0))
        (hash 'id (+ 100 i) 'type worker
              'x (x (if (and injured? (= i 7) (>= f 1852)) -6.5 -3.5))
              'y (+ 36.5 (* i 0.5))
              'hp (- (+ hp shield) lost) 'max-hp (+ hp shield)
              'hull-hp (- hp (max 0 (- lost shield))) 'shield (max 0 (- shield lost))
              'order-ability-id (if (< f 1808) 3666 23))))
    (define attackers
      (for/list ([i (in-range (if (<= 1800 f 1900) 6 0))])
        (hash 'id (+ 300 i) 'type 'zergling 'x (x (if (< f 1836) 5.0 -2.6))
              'y (+ 39.0 (* 0.5 i)) 'hp 35 'max-hp 35)))
    (define obs
      (hash 'frame f 'race race 'enemy-race 'Zerg
            'base-x 40.0 'base-y 40.0 'enemy-x (x 35.0) 'enemy-y 140.0
            'natural-x (x 20.0) 'natural-y 40.0
            'minerals 80 'gas 0 'supply-used 16 'supply-cap 23
            'mineral-patches patches
            'ally-buildings (list (hash 'id 200 'type hall 'x 40.0 'y 40.0 'build-progress 1.0))
            'ally-units (cons (hash 'id 500 'type guard 'x 40.0 'y 43.0
                                    'hp 100 'max-hp 100)
                              miners)
            'enemy-units attackers))
    (define step (hash-ref (step-live-bot-runtime! rt obs) 'fairplay-step-result))
    (define tags (hash-ref (rt-l2-scratch rt) 'v2-sticky-def-worker-tags '()))
    (define cmds (fairplay-step-result-wire-unit-commands step))
    (when (= f 1836)
      (check-not-false (memv 107 tags))
      (check-equal? (length tags) 8))
    (when (<= 1840 f 1888)
      (cond
        [injured?
         (check-false (memv 107 tags))
         (when (= (length tags) 8) (set! replaced? #t))]
        [else (check-not-false (memv 107 tags))])
      (when (= f 1840)
        (define moves
          (for/list ([cmd (in-list cmds)]
                     #:when (and (= 16 (fairplay-unit-cmd-ability-id cmd))
                                 (memv 107 (fairplay-unit-cmd-unit-tags cmd))))
            cmd))
        (cond
          [injured?
           (check-equal? (length moves) 1)
           (check-equal? (fairplay-unit-cmd-unit-tags (car moves)) '(107))
           ;; One retry interval of travel plus minimap snapping should
           ;; keep the defender close enough to rejoin the mineral line.
           (check-true (< (abs (- (fairplay-unit-cmd-target-x (car moves)) (x -3.5))) 7.0)
                       "Stay within reach of the mineral line")
           (check-true (negative? (* side (- (fairplay-unit-cmd-target-x (car moves)) (x -3.5)))))]
          [else (check-equal? moves '())]))
      (when injured?
        (for ([cmd (in-list cmds)] #:when (memv 107 (fairplay-unit-cmd-unit-tags cmd)))
          (check-not-equal? (fairplay-unit-cmd-ability-id cmd) 23)
          (when (>= f 1852)
            (check-not-equal? (fairplay-unit-cmd-ability-id cmd) 16
                              "Do not renew the escape after breaking contact"))
          (when (= (fairplay-unit-cmd-ability-id cmd) 3666) (set! returned? #t))))))
  (for ([f (in-range 1752 1892 4)]) (frame! f))
  (when injured?
    (check-true replaced? "A healthy miner can replace the wounded defender")
    (check-true returned? "A worker out of reach gets a gather order")))

(for* ([race '(Protoss Terran Zerg)] [side '(1 -1)] [damage '(15 5)])
  (test-case (format "~a worker rotation, side ~a, damage ~a" race side damage)
    (run race side damage)))

;; Start in contact, then cross the eight-attacker threshold with only
;; six healthy defenders left. The last two workers are badly wounded.
(define (worker-melee race [layout 'contact])
  (define front? (eq? layout 'front))
  (define contact? (eq? layout 'contact))
  (define flank? (eq? layout 'flank))
  (define rt (make-live-bot-runtime #:race race))
  (define-values (worker hall hp shield)
    (case race
      [(Protoss) (values 'probe 'nexus 20 20)]
      [(Zerg) (values 'drone 'hatchery 40 0)]
      [(Terran) (values 'scv 'command-center 45 0)]))
  (define patches
    (for/list ([i (in-range 8)])
      (hash 'id (+ 8000 i) 'type 'mineral-field 'x (if front? 46.0 34.0) 'y (+ 36.5 i)
            'minerals 1500 'mineral-contents 1500)))
  (define expected
    (cond [(not (eq? race 'Zerg)) '(100 101 102 103 104 105)]
          [flank? '(101 102 103 104)]
          [else '(100 101 102 103)]))
  (define resumed? #f)
  (define peeled? #f)
  (define retreat-ability #f)
  (for ([f (in-range 300 448 4)])
    (define opening? (< f 340))
    (define miners
      (for/list ([i (in-range (if opening? 12 8))])
        (define hurt? (and (not opening?) (>= i 6)))
        (hash 'id (+ 100 i) 'type worker 'x (if contact? 36.5 44.0) 'y (+ 38.5 (* i 0.3))
              'hp (if hurt? 5 (+ hp shield)) 'max-hp (+ hp shield)
              'hull-hp (if hurt? 5 hp) 'shield (if hurt? 0 shield)
              'order-ability-id (cond [(= f 300) 3666] [(<= 348 f 376) 0] [else 23]))))
    (define wave
      (for/list ([i (in-range (cond [opening? 10] [(< f 404) 6] [else 0]))])
        (hash 'id (+ 300 i) 'type 'probe 'x (if contact? 35.9 44.6) 'y (+ 38.5 (* i 0.3))
              'hp 40 'max-hp 40 'shield 20 'hull-hp 20)))
    (define attackers
      (if (and flank? (pair? wave))
          (cons (hash-set* (car wave) 'x 37.2 'y 40.5) (cdr wave))
          wave))
    (define obs
      (hash 'frame f 'race race 'enemy-race 'Protoss
            'base-x 40.0 'base-y 40.0 'enemy-x 75.0 'enemy-y 140.0
            'natural-x 60.0 'natural-y 40.0
            'minerals 40 'gas 0 'supply-used (length miners) 'supply-cap 23
            'mineral-patches patches
            'ally-buildings (list (hash 'id 200 'type hall 'x 40.0 'y 40.0 'build-progress 1.0))
            'ally-units miners 'enemy-units attackers))
    (define step (hash-ref (step-live-bot-runtime! rt obs) 'fairplay-step-result))
    (define tags (hash-ref (rt-l2-scratch rt) 'v2-sticky-def-worker-tags '()))
    (define cmds (fairplay-step-result-wire-unit-commands step))
    (when (= f 336) (check-true (>= (length tags) 8)))
    (when (<= 340 f 400)
      (check-equal? (sort tags <) expected)
      (for ([cmd (in-list cmds)])
        (define ids (fairplay-unit-cmd-unit-tags cmd))
        (case (fairplay-unit-cmd-ability-id cmd)
          [(23)
           (check-false (memv 106 ids))
           (check-false (memv 107 ids))
           (when (and (>= f 348) (equal? (sort ids <) expected))
             (set! resumed? #t))]
          [(16 3666)
           (for ([id (in-list expected)]) (check-false (memv id ids)))
           (when (and (memv 106 ids) (memv 107 ids))
             (set! peeled? #t)
             (unless retreat-ability
               (set! retreat-ability (fairplay-unit-cmd-ability-id cmd))
               (when (= retreat-ability 3666)
                 (define patch-id (fairplay-unit-cmd-target-unit-tag cmd))
                 (check-true (<= 8000 patch-id 8007))
                 (when flank?
                   (check-false (<= 8003 patch-id 8005)
                                "Both wounded workers skirt the flanking Probe")))))])))
    (when (= f 444) (check-equal? tags '())))
  (check-true resumed? "Healthy defenders get a new attack order after going idle")
  (check-true peeled? "Wounded workers withdraw together")
  (unless contact?
    (check-equal? retreat-ability (if front? 16 3666)
                  "Mineral walk to a clear patch, retain MOVE if the line is occupied")))

(for ([race '(Terran Zerg Protoss)])
  (test-case (format "~a holds contact as the worker rush thins" race)
    (worker-melee race))
  (test-case (format "~a avoids patches held by attacking workers" race)
    (worker-melee race 'front))
  (test-case (format "~a avoids a worker between defenders and their patches" race)
    (worker-melee race 'flank))
  (test-case (format "~a mineral walks wounded defenders to a clear patch" race)
    (worker-melee race 'back)))

(test-case "Reserve relaxes only for an existing worker melee"
  (define (reserve available enemies previous #:melee? [melee? #t]
                   #:cannon? [cannon? #f] #:evac? [evac? #f] #:floor [floor 0])
    (worker-defense-miner-reserve available enemies previous
                                  #:funding-floor floor #:cannon? cannon?
                                  #:evacuating? evac? #:worker-melee? melee?))
  (check-equal? (reserve 6 8 6) 0)
  (check-equal? (reserve 6 7 6) 0)
  (check-equal? (reserve 6 7 6 #:floor 2) 2)
  (check-equal? (reserve 6 7 0) 6)
  (check-equal? (reserve 6 7 6 #:melee? #f) 6)
  (check-equal? (reserve 6 7 6 #:cannon? #t) 4)
  (check-equal? (reserve 6 2 6 #:evac? #t) 0)
  (check-equal? (reserve 6 2 6) 6)
  (check-equal? (reserve 9 3 9) 4)
  (check-equal? (reserve 16 3 16) 6))

(test-case "Wounded workers can only use a free, co-visible patch at home"
  (define (patch id x y [amount 500])
    (hash 'id id 'x x 'y y 'mineral-contents amount))
  (define nearby (patch 10 34.0 40.0))
  (define (targets #:nukes [nukes '()] #:effects [effects '()] #:mines [mines '()])
    (visible-return-patches
     (list (patch 0 35.0 39.0) (patch 11 34.0 41.0 0) (patch 12 34.0 66.0)
           (patch 13 34.0 39.0) nearby)
     (lambda (x y n) (and (positive? n) (>= y 40.0)))
     nukes effects mines 40.0 40.0 in-fairplay-viewport?))
  (check-equal? (force (targets)) (list nearby))
  (check-equal? (force (targets #:nukes '((34.0 . 40.0)))) '())
  (check-equal? (force (targets #:effects '(#(34.0 40.0 2.0)))) '())
  (check-equal? (force (targets #:mines '((33.0 . 40.0)))) '())
  (define move (mld-intent-spec 'macro-scout 1 'home-defense '(1) 16 'point 33.0 40.0 0))
  (define attack (mld-intent-spec 'tactical-viewport 1 'home-defense '(2) 23 'unit 45.0 40.0 3))
  (define (orders threats melee? injured [patches (targets)])
    (define (unit id kind x y) (hash 'id id 'type kind 'x x 'y y 'hp 10))
    (define fp
      (build-frame-perception
       320 (list (unit 1 'scv 44.0 40.0) (unit 2 'scv 44.0 41.0))
       (list (unit 9 'command-center 40.0 40.0))
       (cons (unit 3 'probe 44.5 40.0) threats) '() #:race 'Terran))
    (worker-surround-orders
     (worker-rush-surround-result injured #t (list move attack) '())
     fp melee? patches 40.0 40.0))
  (define hurt (seteqv 1))
  (define retreat (orders '() #t hurt))
  (check-equal? (mld-intent-spec-target-unit-tag (car retreat)) 10)
  (check-equal? (mld-intent-spec-ability-id (car retreat)) 3666)
  (check-equal? (cadr retreat) attack)
  (check-equal? (orders '() #f hurt) (list move attack))
  (check-equal? (orders '() #t (seteqv 2)) (list move attack))
  ;; Both patches are free. A rusher between the miner and the nearer
  ;; patch can still hit the miner during the mineral walk.
  (define flank (patch 14 34.0 44.0))
  (define (escape-tag threats)
    (define choice (orders threats #t hurt (delay (list nearby flank))))
    (check-equal? (cdr choice) (list attack))
    (mld-intent-spec-target-unit-tag (car choice)))
  (for ([kind '(probe scv drone)])
    (define blocker (hash 'id 5 'type kind 'x 38.0 'y 40.0 'hp 40))
    (check-equal? (escape-tag (list blocker)) 14)
    (check-equal? (escape-tag (list (hash-set blocker 'is-hallucination #t))) 10)
    (check-equal? (escape-tag (list (hash-set blocker 'display-type 2))) 10)
    ;; Surrounded miners still need to walk through the crowd.
    (define second (hash-set* blocker 'id 6 'y 42.4))
    (check-equal? (escape-tag (list blocker second)) 10)
    (check-equal? (escape-tag (list (hash-set blocker 'type 'zergling) second)) 14))
  (for ([kind '(probe scv drone marine)])
    (define threat (hash 'id 4 'type kind 'x 35.0 'y 40.0 'hp 40))
    (check-equal? (orders (list threat) #t hurt) (list move attack))))
