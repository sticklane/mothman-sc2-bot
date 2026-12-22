#lang racket/base
(require rackunit racket/set racket/promise (only-in racket/list index-of take drop)
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/worker-retreat.rkt"
         "../lib/tactics/mineral-line-defense.rkt"
         (only-in "../lib/plan/worker-saturation-policy.rkt" worker-defense-miner-reserve)
         "../lib/bot-runtime.rkt" "../lib/fairplay/fairplay-types.rkt")

;; Exercise the handoff between attack assignments and evacuation through
;; the action governor. The injected health and position changes are inputs.
(define (run race side damage #:crowded? [crowded? #t])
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
              'y (if (or crowded? (= i 7)) (+ 36.5 (* i 0.5))
                     (+ 36.5 (* i 0.5) (if (< i 7) -1.5 1.5)))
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
        (define walks
          (for/list ([cmd (in-list cmds)]
                     #:when (and (= 3666 (fairplay-unit-cmd-ability-id cmd))
                                 (memv 107 (fairplay-unit-cmd-unit-tags cmd))))
            cmd))
        (define moves
          (for/list ([cmd (in-list cmds)]
                     #:when (and (= 16 (fairplay-unit-cmd-ability-id cmd))
                                 (memv 107 (fairplay-unit-cmd-unit-tags cmd))))
            cmd))
        (cond
          [(and injured? crowded?)
           (check-equal? moves '())
           (check-equal? (map fairplay-unit-cmd-unit-tags walks) '((107)))
           (check-eq? (fairplay-unit-cmd-target-kind (car walks)) 'unit)
           (check-true (<= 8000 (fairplay-unit-cmd-target-unit-tag (car walks)) 8007))]
          [injured?
           (check-equal? walks '())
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

(for ([side '(1 -1)])
  (test-case (format "Use Move through an open exit, side ~a" side)
    (run 'Protoss side 15 #:crowded? #f)))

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
  (check-equal? (reserve 6 2 6) 2)
  (check-equal? (reserve 6 2 6 #:floor 4) 4)
  (check-equal? (reserve 6 2 0) 6)
  (check-equal? (reserve 6 2 6 #:melee? #f) 6)
  (check-equal? (reserve 6 1 4) 4)
  (check-equal? (reserve 6 0 4) 6)
  (check-equal? (reserve 3 2 3) 1)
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

;; Losing a unit elsewhere drops combat supply below the worker pull
;; threshold while miners are escaping a melee breach at the natural.
(define (evacuation-defense race side kind)
  (define rt (make-live-bot-runtime #:race race))
  (define-values (worker hall hp)
    (case race
      [(Zerg) (values 'drone 'hatchery 40)]
      [(Terran) (values 'scv 'command-center 45)]
      [(Protoss) (values 'probe 'nexus 40)]))
  (define (x a) (+ 75.0 (* a side)))
  (define (unit id type dx y health)
    (hash 'id id 'type type 'x (x dx) 'y y 'hp health 'max-hp health 'build-progress 1.0))
  (define bases (list (unit 1 hall 0.0 40.0 1500) (unit 2 hall 26.0 40.0 1100)))
  (define minerals
    (for*/list ([b '(0 1)] [i (in-range 8)])
      (hash-set (unit (+ 800 (* b 20) i) 'mineral-field
                      (if (zero? b) -6.0 32.0) (+ 36.5 i) 1000)
                'mineral-contents 1500)))
  (define lings
    (for/list ([i (in-range 8)])
      (unit (+ 300 i) 'zergling 24.9 (+ 37.5 (* i 0.6)) 35)))
  (define threats
    (if (eq? kind 'split)
        (append lings (for/list ([i (in-range 4)])
                        (unit (+ 400 i) 'zergling -3.0 (+ 39.0 (* i 0.6)) 35)))
        lings))
  (define-values (guard count)
    (case race
      [(Zerg) (values 'zergling 8)]
      [(Protoss) (values 'zealot 2)]
      [(Terran) (values 'marine 4)]))
  ;; Feed the last wire order back for each surviving guard. The army
  ;; can already be on its way when the second group reaches the main.
  ;; A direct attack names a visible unit and has no point coordinates.
  (define (attack-x cmd)
    (if (eq? (fairplay-unit-cmd-target-kind cmd) 'unit)
        (hash-ref (findf (lambda (u) (= (hash-ref u 'id) (fairplay-unit-cmd-target-unit-tag cmd))) threats) 'x)
        (fairplay-unit-cmd-target-x cmd)))
  (define sent-army (make-hasheqv))
  (define (army f)
    (for/list ([i (in-range (if (< f 3300) count (sub1 count)))])
      (define u (unit (+ 500 i) guard 49.0 (+ 85.0 i) 35))
      (define c (hash-ref sent-army (+ 500 i) #f))
      (if c
          (hash-set* u 'order-ability-id (fairplay-unit-cmd-ability-id c)
                     'order-target-tag (fairplay-unit-cmd-target-unit-tag c)
                     'order-target-x (fairplay-unit-cmd-target-x c)
                     'order-target-y (fairplay-unit-cmd-target-y c))
          u)))
  (define route (make-hasheqv))
  (define (step f)
    (define workers
      (for/list ([i (in-range 19)])
        (define away? (< i 8))
        (define dest (hash-ref route (+ i 100) #f))
        (define rerouted?
          (and (>= f 3300)
               (or (eq? kind 'interrupted)
                   (and (eq? kind 'partial) (even? i)))))
        (hash-set* (unit (+ 100 i) worker (if away? 24.0 -4.0)
                         (+ 37.5 (* 0.45 (modulo i 10))) hp)
                   'hp (if (and (= i 0) (>= f 3280)) (- hp 5) hp)
                   'order-ability-id (if dest 16 3666)
                   'order-target-x (cond [rerouted? (x 18.0)] [dest (car dest)] [else 0.0])
                   'order-target-y (if dest (cdr dest) 0.0))))
    (define obs
      (hash 'race race 'enemy-race 'Zerg 'frame f 'base-x (x 0.0) 'base-y 40.0
            'natural-x (x 26.0) 'natural-y 40.0 'enemy-x (x 60.0) 'enemy-y 120.0
            'minerals 35 'gas 0 'supply-used 19 'supply-cap 30 'mineral-patches minerals
            'ally-buildings bases 'ally-units (append workers (army f))
            'enemy-units (cond [(< f 3280) '()] [(< f 3300) lings] [else threats])))
    (define commands
      (fairplay-step-result-wire-unit-commands
       (hash-ref (step-live-bot-runtime! rt obs) 'fairplay-step-result)))
    (for* ([c (in-list commands)] [id (in-list (fairplay-unit-cmd-unit-tags c))]
           #:when (and (>= f 3280) (>= id 500)))
      (hash-set! sent-army id c))
    commands)

  ;; Feed back only the targets of emitted MOVEs. All eight miners must
  ;; have received an escape order before the army loses its first unit.
  (for ([f (in-range 3260 3300 4)])
    (for* ([c (in-list (step f))]
           #:when (= 16 (fairplay-unit-cmd-ability-id c))
           [id (in-list (fairplay-unit-cmd-unit-tags c))]
           #:when (<= 100 id 118))
      (hash-set! route id (cons (fairplay-unit-cmd-target-x c) (fairplay-unit-cmd-target-y c)))))
  (check-equal? (sort (hash-keys route) <) '(100 101 102 103 104 105 106 107))
  (define combat
    (for*/list ([f (in-range 3300 3324 4)]
                [c (in-list (step f))]
                #:when (= 23 (fairplay-unit-cmd-ability-id c))
                [id (in-list (fairplay-unit-cmd-unit-tags c))])
      (cons id (attack-x c))))
  (define attacks (filter (lambda (a) (<= 100 (car a) 118)) combat))
  (define defenders (hash-ref (rt-l2-scratch rt) 'v2-sticky-def-worker-tags '()))
  (case kind
    [(split)
     ;; Require every survivor to cover the natural. Do not require
     ;; a duplicate click when the first order is still active.
     (for ([id (in-range 500 (+ 500 (sub1 count)))])
       (define c (hash-ref sent-army id))
       (check-equal? (fairplay-unit-cmd-ability-id c) 23)
       (check-true (> (* side (- (attack-x c) (x 0.0))) 8.5)))
     (check-not-equal? attacks '())
     (for ([a (in-list attacks)])
       (check-true (>= (car a) 108))
       (check-true (< (abs (- (cdr a) (x 0.0))) 8.5)))]
    [(interrupted)
     (check-true (for/or ([a (in-list attacks)]) (< (car a) 108)))]
    [else
     (check-equal? attacks '())
     (check-equal? defenders '())]))

(for* ([race '(Zerg Protoss Terran)] [side '(1 -1)] [kind '(move partial interrupted split)])
  (test-case (format "~a evacuation ~a on side ~a" race kind side)
    (evacuation-defense race side kind)))

(test-case "A reservation alone cannot block defense or release an attacker"
  (define (miner id)
    (hash 'id id 'type 'drone 'x 42.0 'y 40.0 'hp 40 'max-hp 40
          'order-ability-id 16 'order-target-x 70.0 'order-target-y 40.0))
  (define halls
    (for/list ([id '(1 2)] [x '(40.0 70.0)])
      (hash 'id id 'type 'hatchery 'x x 'y 40.0 'build-progress 1.0)))
  (define (enemy id x kind) (hash 'id id 'type kind 'x x 'y 40.0))
  (define local (enemy 10 43.0 'zergling))
  (define shared (enemy 11 55.0 'zealot))
  (define ranged (enemy 12 44.0 'roach))
  (define threats (list local shared ranged))
  (define fp (build-frame-perception 3300 (list (miner 3) (miner 4)) halls threats '() #:race 'Zerg))
  (define states (hasheqv 1 (vector 3296 #f 40.0 40.0)))
  (define pending (hasheqv 3 (vector 1 -1000 #f #f)))
  (define active (hash-set pending 4 (vector 1 3296 70.0 40.0)))
  (define scratch (hasheq 'v2-raid-evac-worker-ht active))
  (check-false (rotating-defender? fp (miner 3) 3300 #hasheqv() scratch))
  (check-true (rotating-defender? fp (miner 4) 3300 #hasheqv() scratch))
  (check-equal? (worker-defense-targets fp threats halls 3300 states pending) threats)
  (check-equal? (worker-defense-targets fp threats halls 3300 #hasheqv() active) threats)
  (check-equal? (worker-defense-targets fp threats halls 3300 states active) (list shared ranged)))

;; External 66 and 70 both recalled eight Drones after two withdrew.
;; Recreate the crossing with synthetic positions and damage. Feed back
;; only issued orders. The other miners remain at the starting base.
(define (crossing-melee race side mode)
  (define rt (make-live-bot-runtime #:race race))
  (define-values (worker hall hp)
    (case race
      [(Zerg) (values 'drone 'hatchery 40)]
      [(Terran) (values 'scv 'command-center 45)]
      [else (values 'probe 'nexus 40)]))
  (define (x dx) (+ 141.0 (* side dx)))
  (define (unit id type dx dy hp)
    (hash 'id id 'type type 'x (x dx) 'y (+ 137.0 dy)
          'hp hp 'max-hp hp 'build-progress 1.0))
  (define bases
    (list (unit 1 hall 0.0 0.0 1500) (unit 2 hall 26.0 4.0 695)))
  (define patches
    (for*/list ([b '(0 1)] [i (in-range 8)])
      (hash-set (unit (+ 800 (* 10 b) i) 'mineral-field (if (zero? b) -6.0 32.0)
                      (+ (* b 4) (- i 3.5)) 1500)
                'mineral-contents 1500)))
  (define orders (make-hasheqv))
  (define sent '())
  (define moved (mutable-seteqv))
  (define (miner i f)
    (define id (+ 100 i))
    (define cmd (hash-ref orders id #f))
    (define rank (index-of sent id))
    (define back? (and rank (>= rank 2) (>= f 3028)))
    (define dx
      (cond [(not rank) -3.0]
            [(and back? (eq? mode 'distant)) 11.0]
            [(and back? (eq? mode 'approaching)) 20.0]
            [else (min (- 22.0 (* 0.7 (quotient rank 5))) (+ -3.0 (* 0.17 (- f 2872))))]))
    (define dy (if rank (+ 2.5 (* 0.65 (modulo rank 5))) (- (* i 0.35) 3.0)))
    (define hurt? (and rank (< rank 2) (>= f (+ 3028 (* 4 rank)))))
    (hash-set* (unit id worker dx dy hp)
               'hp (if hurt? (- hp 15) hp)
               'order-ability-id (cond [(and back? (eq? mode 'idle)) 0]
                                       [cmd (fairplay-unit-cmd-ability-id cmd)]
                                       [else 3666])
               'order-target-x (if cmd (fairplay-unit-cmd-target-x cmd) 0.0)
               'order-target-y (if cmd (fairplay-unit-cmd-target-y cmd) 0.0)))
  ;; Keep the encounter fixed until the attack is actually emitted.
  ;; Allow one four-loop fixation to acquire the group.
  ;; Then advance the synthetic crossing relative to that order.
  (define issued #f)
  (for ([frame (in-range 2848 (+ 3092 4) 4)]
        #:break (and issued (>= (- frame issued) (- 3092 2872))))
    (define f (if issued (+ 2872 (- frame issued)) (min frame 2872)))
    (define n (cond [(< f 2872) 0] [(< f 2956) 8]
                    [(and (eq? mode 'reinforce) (>= f 3048)) 14] [else 10]))
    (define foes
      (for/list ([i (in-range n)])
        (unit (+ 300 i) (if (and (eq? mode 'mixed) (>= f 3028) (= i 9)) 'roach 'zergling)
              (+ 22.8 (* 0.65 (quotient i 5))) (+ 2.5 (* 0.65 (modulo i 5))) 35)))
    (define workers
      (for/list ([i (in-range 19)]
                 #:unless (and (eq? mode 'death) (>= f 3048) (= (+ i 100) (caddr sent))))
        (miner i f)))
    (define obs
      (hash 'frame frame 'race race 'enemy-race 'Zerg 'base-x (x 0) 'base-y 137.0
            'natural-x (x 26) 'natural-y 141.0 'enemy-x (x 65) 'enemy-y 40.0
            'map-width 280 'map-height 196 'minerals 50 'gas 30 'supply-used 19 'supply-cap 28
            'mineral-patches patches 'ally-buildings bases 'ally-units workers 'enemy-units foes))
    (define cmds
      (fairplay-step-result-wire-unit-commands
       (hash-ref (step-live-bot-runtime! rt obs #:skip-sexp-roundtrip? #t) 'fairplay-step-result)))
    (for* ([c (in-list cmds)]
           #:when (memv (fairplay-unit-cmd-ability-id c) '(16 23 3666))
           [id (in-list (fairplay-unit-cmd-unit-tags c))] #:when (<= 100 id 118))
      (define ability (fairplay-unit-cmd-ability-id c))
      (when (and (= f 2872) (= ability 23))
        (check-true (> (* side (- (fairplay-unit-cmd-target-x c) (x 0))) 16.0))
        (set! sent (cons id sent)))
      (when (and (>= f 3028) (memv id sent) (memv ability '(16 3666))) (set-add! moved id))
      (hash-set! orders id c))
    (when (and (not issued) (pair? sent))
      (check-equal? (length sent) 10)
      (check-equal? (set-count (list->seteqv sent)) 10)
      (set! issued frame))
    (when (= frame (+ 2872 4)) (check-not-false issued "No attack after fixation"))
    (when (and (= f 3044) (memq mode '(hold death reinforce)))
      (check-equal? (sort (set->list moved) <) (sort (take sent 2) <))))
  (cond
    [(eq? mode 'hold)
     (check-equal? (sort (set->list moved) <) (sort (take sent 2) <))
     (define defenders (hash-ref (rt-l2-scratch rt) 'v2-sticky-def-worker-tags '()))
     (for ([id (in-list (drop sent 2))]) (check-not-false (memv id defenders)))]
    [else (check-true (> (set-count moved) 2))]))

(for ([race '(Zerg Terran Protoss)] [side '(-1 1 -1)])
  (test-case (format "~a rotates wounded defenders without recalling the whole group" race)
    (crossing-melee race side 'hold)))
(for ([mode '(distant approaching idle reinforce mixed death)])
  (test-case (format "Recheck the Zergling fight before holding the line, ~a" mode)
    (crossing-melee 'Zerg 1 mode)))

;; A local fight ends while the other hall is still under attack.
;; The remote force must neither retain these miners nor draft replacements.
(test-case "Workers return to mining after the local ranged threat leaves"
  (define (exercise race hall miner)
    (define rt (make-live-bot-runtime #:race race))
    (define (unit id type x y)
      (hash 'id id 'type type 'x x 'y y 'hp 40 'max-hp 40 'build-progress 1.0))
    (define workers
      (for/list ([i (in-range 16)])
        (hash-set* (unit (+ i 100) miner 36.0 (+ 36.5 (* i 0.45)))
                   'order-ability-id 3666 'order-target-id (+ 8000 (modulo i 8)))))
    (define minerals
      (for/list ([i (in-range 8)])
        (hash-set* (unit (+ 8000 i) 'mineral-field 34.0 (+ 36.5 i))
                   'minerals 1500 'mineral-contents 1500)))
    (define remote
      (for/list ([i (in-range 6)]) (unit (+ i 300) 'marine 70.0 (+ 37.0 i))))
    (define local (unit 400 'marine 37.0 40.0))
    (define (step f attackers)
      (define obs
        (hash 'race race 'enemy-race 'Terran 'frame f 'base-x 40.0 'base-y 40.0
              'natural-x 66.0 'natural-y 40.0 'enemy-x 140.0 'enemy-y 140.0
              'supply-used 16 'supply-cap 40 'minerals 0 'gas 0
              'expansion-pads '((40.0 . 40.0) (66.0 . 40.0))
              'ally-buildings (list (unit 200 hall 40.0 40.0) (unit 201 hall 66.0 40.0))
              'mineral-patches minerals 'ally-units workers 'enemy-units attackers))
      (step-live-bot-runtime! rt obs #:skip-sexp-roundtrip? #t)
      (hash-ref (rt-l2-scratch rt) 'v2-sticky-def-worker-tags '()))
    (step 3000 '())
    (check-equal? (step 3004 remote) '())
    (check-true (pair? (step 3008 (cons local remote))))
    (check-equal? (step 3012 remote) '())
    (check-equal? (step 3016 remote) '()))
  (for ([race '(Protoss Zerg Terran)] [hall '(nexus hatchery command-center)]
        [miner '(probe drone scv)])
    (exercise race hall miner)))
