#lang racket/base

(require rackunit rackunit/text-ui racket/set racket/list
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/mineral-line-defense.rkt")

;; One damaged miner, eleven healthy miners and an optional second mineral line.
(define (breach #:offset-y [offset-y 0.0] #:enemy [enemy 'zergling] #:count [count 6] #:distance [distance 0.8]
                #:other-front? [other-front? #f] #:hall-hit? [hall-hit? #f] #:prior-offset [prior-offset #f]
                #:flank? [flank? #f] #:both-ends? [both-ends? #f]
                #:scratch [scratch (make-hasheq)]
                #:patch [patch #f] #:gathering [gathering 0]
                #:defenses [defenses '()] #:army [army '()] #:cloak [cloak 3]
                #:target [target 0] #:cooldown [cd 0.0] #:energy [energy 50] #:buffs [buffs '()]
                #:worker [worker 'probe] #:damage [damage 10] #:hit-age [age 0]
                #:second? [second? #f] #:visible? [visible? #t] #:illusion? [illusion? #f]
                #:runtime? [runtime? #f] #:hit? [hit? #t] #:leased? [leased? #f] #:frame [now 2688])
  (define-values (race base hp shield)
    (case worker
      [(probe) (values 'Protoss 'nexus 20 20)]
      [(scv) (values 'Terran 'command-center 45 0)]
      [(drone) (values 'Zerg 'hatchery 40 0)]))
  (define halls
    (for/list ([i (in-range (if second? 2 1))])
      (hash 'id (+ 200 i) 'type base 'x (+ 40.0 (* 28.0 i)) 'y 40.0 'build-progress 1.0)))
  (define bases (append halls defenses))
  (define workers
    (for/list ([i (in-range 12)])
      (define loss (if (or (zero? i) (and both-ends? (= i 10))) damage 0))
      (hash 'id (+ 100 i) 'type worker 'x 35.0 'y (+ 40.0 (* 0.4 i))
            'hp (- hp (max 0 (- loss shield))) 'max-hp hp
            'shield (max 0 (- shield loss)) 'max-shield shield
            'order-ability-id 3666 'order-target-id gathering)))
  (define pack
    (for/list ([i (in-range count)])
      (define enemy-hp (case enemy [(reaper) 60] [(zealot) 100] [else 35]))
      (define enemy-shield (if (eq? enemy 'zealot) 50 0))
      (define side? (and flank? (zero? i)))
      (hash 'id (+ 300 i) 'type enemy
            'x (+ 35.0 (if side? 0.0 distance))
            'y (if side? (- 40.0 distance) (+ 40.0 offset-y (* 0.75 i)))
            'shield enemy-shield 'max-shield enemy-shield
            'engaged-target-tag target 'buffs buffs
            'cloak cloak 'energy energy 'weapon-cooldown cd 'hallucination? illusion? 'hp enemy-hp 'max-hp enemy-hp)))
  ;; Mirror the mineral line at the far base. Only the first base is on camera.
  (define (mirror u)
    (hash-set* u 'id (+ 1000 (hash-ref u 'id)) 'x (- 108.0 (hash-ref u 'x))))
  (define enemies (if other-front? (append pack (map mirror pack)) pack))
  (define miners (if other-front? (append workers (map mirror workers)) workers))
  (define allies (append miners army))
  (when runtime? (check-wire miners bases enemies now race enemy army other-front?))
  (define prior
    (and prior-offset
         (build-frame-perception
          (- now 4) allies bases
          (for/list ([e (in-list enemies)])
            (hash-update e 'x (lambda (x) (+ x (if (< x 54.0) prior-offset (- prior-offset))))))
          '() #:race race)))
  (define fp (build-frame-perception now allies bases enemies '() #:race race #:previous prior))
  (define result
    (step-mineral-line-defense!
     #:frame now #:race race #:enemy-race 'Unknown #:base-x 40.0 #:base-y 40.0
     #:perception fp #:l2s scratch #:cold-init-or-rewind? #f #:synth-snapshot-jump? #f
     #:dead-tags (seteqv) #:ally-dmg-frame-ht
     (cond [(and hall-hit? (not hit?)) (hasheqv 200 now 201 now)]
           [(not hit?) (hasheqv)]
           [(and other-front? hall-hit?) (hasheqv 100 (- now age) 1100 (- now age) 200 now 201 now)]
           [other-front? (hasheqv 100 (- now age) 1100 (- now age))]
           [both-ends? (hasheqv 100 (- now age) 110 (- now age))]
           [else (hasheqv 100 (- now age))])
     #:workers miners #:workers-by-id (frame-perception-ally-by-tag fp)
     #:non-tumor-ally-bldgs bases #:ally-units allies #:enemy-units enemies #:enemy-bldgs '()
     #:step-mps (list (or patch (hash 'id 400 'x 34.0 'y 40.0 'minerals 1500)))
     #:legal-mineral? (and patch (lambda (x y minerals) (positive? minerals)))
     #:claimed-builders (seteqv) #:leased-def-set (if leased? (seteqv 100) (seteqv))
     #:proxy-wset-all (seteqv) #:ret-wht (make-hasheqv) #:rel-def-ht (make-hasheqv)
     #:active-scout-wid-now #f #:pending-scout-wid #f #:pre-combat-worker-rush? #f
     #:active-worker-rush-hold? #f #:zerg-prepool-kite-preserve? #f
     #:prepool-pure-wr-surround-override? #f #:zero-econ-last-stand? #f
     #:eff-home-def-sup 2.0 #:active-nuke-pts '() #:map-grids #f
     #:vp-fix-raid? visible? #:eff-cam-x (if visible? 40.0 80.0) #:eff-cam-y 40.0
     #:combat-unit-record? (lambda (u enemy?) (memq (hash-ref u 'type) '(zergling zealot reaper marine banshee mutalisk oracle phoenix stalker queen marauder roach hydralisk adept)))))
  result)

(define (moved r)
  (sort (apply append
               (for/list ([i (in-list (mineral-line-defense-result-intents r))]
                          #:when (= 16 (mld-intent-spec-ability-id i)))
                 (mld-intent-spec-unit-tags i))) <))

;; Exercise the actual attention scheduler and emitted action, including the
;; health delta between consecutive observations. No simulated worker deaths.
(define (check-wire workers bases enemies now race enemy support other-front?)
  (define rt (make-live-bot-runtime #:race race))
  (define reaper? (eq? enemy 'reaper))
  (define air? (eq? enemy 'banshee))
  (define guards
    (cond [(or reaper? air? (eq? enemy 'marine)) '()]
          [(and other-front? (eq? race 'Terran)) '(marauder marauder marauder)]
          [(and other-front? (eq? race 'Zerg)) '(roach roach roach)]
          [else '(stalker stalker adept)]))
  (define army
    (if (pair? support)
        support
        (for/list ([t (in-list guards)] [i (in-naturals)])
          (define hp (case t [(marauder) 125] [(roach) 145] [(adept) 70] [else 80]))
          (define shield (case t [(stalker) 80] [(adept) 70] [else 0]))
          (hash 'id (+ 500 i) 'type t 'x 42.0 'y (+ 42.0 i)
                'hp hp 'max-hp hp 'shield shield 'max-shield shield))))
  (define minerals
    (for/list ([i (in-range 8)])
      (hash 'id (+ 8000 i) 'type 'mineral-field 'x 34.0 'y (+ 36.5 i)
            'minerals 1500 'mineral-contents 1500)))
  (define healthy
    (for/list ([w workers])
      (hash-set* w 'hp (hash-ref w 'max-hp) 'shield (hash-ref w 'max-shield))))
  (define patches
    (if other-front?
        (append minerals (for/list ([m minerals]) (hash-set* m 'id (+ 1000 (hash-ref m 'id)) 'x 74.0)))
        minerals))
  (define expect-walk? (and (eq? enemy 'zergling) (null? (cdr bases))))
  (define sent? #f)
  (define sent-far? #f)
  (for ([f (in-range (- now 48) (+ now 20) 4)])
    (define obs
      (hash 'frame f 'race race 'enemy-race (cond [(or reaper? air? (eq? enemy 'marine)) 'Terran]
                                                 [(eq? enemy 'zealot) 'Protoss] [else 'Zerg])
            'base-x 40.0 'base-y 40.0 'enemy-x 140.0 'enemy-y 140.0
            'natural-x 68.0 'natural-y 40.0 'minerals 80 'gas 0
            'supply-used (cond [other-front? 30] [(null? army) 12] [else 18]) 'supply-cap (if other-front? 40 23)
            'mineral-patches patches 'ally-buildings bases
            'ally-units (append (if (< f now) healthy workers) army)
            'enemy-units (if (< f (if (pair? support) (- now 4) now)) '() enemies)))
    (define step (hash-ref (step-live-bot-runtime! rt obs) 'fairplay-step-result))
    (when other-front?
      (for* ([cmd (in-list (fairplay-step-result-wire-unit-commands step))]
             #:when (and (>= f now) (= (fairplay-unit-cmd-ability-id cmd) 16))
             [tag (in-list (fairplay-unit-cmd-unit-tags cmd))]
             #:when (or (<= 100 tag 111) (<= 1100 tag 1111)))
        (check-not-false (memv tag '(100 1100)) "Healthy miners must stay on both lines")
        (when (= tag 1100)
          (check-true (> (fairplay-unit-cmd-target-x cmd) 73.0))
          (set! sent-far? #t))))
    (when (and (memq enemy '(reaper marine roach)) (>= f (- now 4)))
      (when (and reaper? (pair? support) (= f (- now 4)))
        (check-not-false
         (for/or ([cmd (in-list (fairplay-step-result-wire-unit-commands step))])
           (and (= (fairplay-unit-cmd-ability-id cmd) 23)
                (memv 500 (fairplay-unit-cmd-unit-tags cmd))))
         "The covering defender should engage before any worker takes damage"))
      (check-equal? (hash-ref (rt-l2-scratch rt) 'v2-sticky-def-worker-tags '()) '())
      (for* ([cmd (in-list (fairplay-step-result-wire-unit-commands step))]
             [tag (in-list (fairplay-unit-cmd-unit-tags cmd))]
             #:when (<= 100 tag 111))
        (check-not-equal? (fairplay-unit-cmd-ability-id cmd) 23
                          "Miners should not chase the ranged attackers")
        (when (= (fairplay-unit-cmd-ability-id cmd) 16)
          (check-equal? tag 100 "Healthy workers should keep mining"))))
    (for ([cmd (in-list (fairplay-step-result-wire-unit-commands step))]
          #:when (and (= (fairplay-unit-cmd-ability-id cmd) (if expect-walk? 3666 16))
                      (memv 100 (fairplay-unit-cmd-unit-tags cmd))))
      (check-true (>= f now))
      (cond
        [expect-walk?
         (check-equal? (fairplay-unit-cmd-unit-tags cmd) '(100))
         (check-eq? (fairplay-unit-cmd-target-kind cmd) 'unit)
         (check-true (<= 8000 (fairplay-unit-cmd-target-unit-tag cmd) 8007))]
        [air?
         (check-true (>= (length (fairplay-unit-cmd-unit-tags cmd)) 4))
         (check-true (> (fairplay-unit-cmd-target-x cmd) 40.0))]
        [else
         (check-equal? (fairplay-unit-cmd-unit-tags cmd) '(100))
         (check-true (< (fairplay-unit-cmd-target-x cmd) 35.0))])
      (set! sent? #t)))
  (check-true sent? (format "~a needs an emitted escape before the next volley" race))
  (when other-front? (check-true sent-far? "The camera must reach the second mineral line")))

;; Mirror the same incoming wave across the Nexus. Inspect what survives
;; the camera, order ledger and action budget, including the initial pull.
(define (first-defense-order side enemy count [spacing 0.5] #:expanded? [expanded? #f])
  (define rt (make-live-bot-runtime #:race 'Protoss))
  (define (x dx) (+ 40.0 (* side dx)))
  (define workers
    (for/list ([i (in-range 14)])
      (hash 'id (+ 100 i) 'type 'probe 'x (x -3.5) 'y (+ 36.75 (* 0.5 i))
            'hp 20 'max-hp 20 'shield 20 'max-shield 20 'order-ability-id 3666)))
  (define minerals
    (for/list ([i (in-range 8)])
      (hash 'id (+ 8000 i) 'type 'mineral-field 'x (x -6.0) 'y (+ 36.5 i)
            'minerals 1500 'mineral-contents 1500)))
  (define attackers
    (for/list ([i (in-range count)])
      (hash 'id (+ 300 i) 'type enemy 'x (x 5.0) 'y (+ 39.0 (* spacing i))
            'hp (if (eq? enemy 'reaper) 60 35) 'max-hp (if (eq? enemy 'reaper) 60 35))))
  (define arrival (if expanded? 4476 1800))
  (define main (hash 'id 200 'type 'nexus 'x 40.0 'y 40.0 'build-progress 1.0))
  (define (commands f)
    (define obs
      (hash 'frame f 'race 'Protoss 'enemy-race (case enemy [(reaper) 'Terran] [(zealot) 'Protoss] [else 'Zerg])
            'base-x 40.0 'base-y 40.0 'enemy-x (x 35.0) 'enemy-y 140.0
            'natural-x (x 20.0) 'natural-y 40.0
            'minerals 80 'gas 0 'supply-used 16 'supply-cap 23
            'mineral-patches minerals
            'ally-buildings (if expanded?
                                (list main (hash-set* main 'id 201 'x (x 20.0)))
                                (list main))
            'ally-units (cons (hash 'id 500 'type 'zealot 'x 40.0 'y 43.0
                                    'hp 100 'max-hp 100 'shield 50 'max-shield 50)
                              workers)
            'enemy-units (if (< f arrival) '() attackers)))
    (fairplay-step-result-wire-unit-commands
     (hash-ref (step-live-bot-runtime! rt obs) 'fairplay-step-result)))
  (for*/first ([f (in-range (- arrival 48) (+ arrival 60) 4)]
               [cmd (in-list (commands f))]
               #:when (and (>= f arrival) (= 23 (fairplay-unit-cmd-ability-id cmd))
                           (ormap (lambda (tag) (<= 100 tag 113)) (fairplay-unit-cmd-unit-tags cmd))))
    cmd))

(define guard (hash 'id 500 'type 'queen 'x 42.0 'y 42.0 'hp 175 'max-hp 175))
(define (raid n #:guard [unit guard] #:scratch [scratch (make-hasheq)]
              #:frame [frame 3600] #:hit? [hit? #t] #:visible? [visible? #t])
  (breach #:scratch scratch #:worker 'drone #:frame frame #:second? #t
          #:enemy 'reaper #:count n #:distance 5.0 #:damage (if hit? 8 0)
          #:hit? hit? #:visible? visible? #:army (if unit (list unit) '())))

(define (check-withdrawal mode)
  (define rt (make-live-bot-runtime #:race 'Zerg))
  (define (unit id type x y)
    (hash 'id id 'type type 'x x 'y y 'hp 40 'max-hp 40 'build-progress 1.0))
  (define (line id x)
    (for/list ([i (in-range 8)])
      (hash-set (unit (+ id i) 'mineral-field x (+ 36.5 i)) 'mineral-contents 1500)))
  (define (miners id x)
    (for/list ([i (in-range 10)])
      (unit (+ id i) 'drone x (+ 38.0 (* i 0.4)))))
  (define obs
    (hash 'race 'Zerg 'enemy-race 'Terran 'base-x 40.0 'base-y 40.0
          'natural-x 70.0 'natural-y 40.0 'enemy-x 140.0 'enemy-y 140.0
          'minerals 0 'gas 0 'supply-used 20 'supply-cap 28
          'ally-buildings (list (unit 1 'hatchery 40.0 40.0) (unit 2 'hatchery 70.0 40.0))
          'mineral-patches (append (line 8000 34.0) (line 9000 76.0))
          'ally-units (append (miners 100 35.0) (miners 200 75.0))))
  (define gathered (mutable-seteqv))
  (define (position f) (+ 44.0 (* (- f 4400) 0.18)))
  (for ([f (in-range 4400 4488 4)])
    (define y (position f))
    (define attackers
      (append (for/list ([i (in-range 4)]
                         #:unless (and (eq? mode 'lost) (= i 0) (>= y 55.0)))
                (unit (+ i 300) 'marine (+ 36.0 i)
                      (if (and (zero? i) (>= f 4472))
                          (case mode
                            [(turned) (position (- 4468 (- f 4468)))]
                            [(still) (position 4468)]
                            [else y])
                          y)))
              (if (and (eq? mode 'new) (> y 56.0))
                  (for/list ([i (in-range 3)])
                    (unit (+ 306 i) 'marine (+ 36.0 i) 45.0))
                  '())))
    (define step (step-live-bot-runtime! rt (hash-set* obs 'frame f 'enemy-units attackers)))
    (define table (hash-ref (rt-l2-scratch rt) 'v2-raid-evac-state-ht))
    (when (= f 4468) (check-true (hash-has-key? table 1)))
    (when (>= f 4472)
      (check-equal? (hash-has-key? table 1) (not (eq? mode 'clear)))
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands
                           (hash-ref step 'fairplay-step-result)))]
            #:when (and (= 3666 (fairplay-unit-cmd-ability-id cmd))
                        (<= 8000 (fairplay-unit-cmd-target-unit-tag cmd) 8007)))
        (for ([tag (in-list (fairplay-unit-cmd-unit-tags cmd))] #:when (<= 100 tag 109))
          (set-add! gathered tag)))))
  (check-equal? (set-count gathered) (if (eq? mode 'clear) 10 0)))

(define suite
  (test-suite
   "Mineral line melee contact"
   (test-case "A last mining line can fight through supply parity while Zerglings stay in contact"
     (define main (hash 'id 100 'type 'nexus 'x 40.0 'y 40.0 'build-progress 1.0))
     (define miner (hash 'id 10 'type 'probe 'x 35.0 'y 40.0 'hp 20.0 'shield 5.0))
     (define (overrun? #:n [n 14] #:previous [previous '()] #:hits [hits (hasheqv 10 296)]
                       #:extra [extra #hasheq()] #:other? [other? #f] #:x [x 34.0])
       (define enemies
         (for/list ([i (in-range n)])
           (for/fold ([e (hash 'id (+ 200 i) 'type 'zergling 'x x 'y (+ 40.0 i) 'hp 35.0)])
                     ([(k v) (in-hash extra)])
             (hash-set e k v))))
       (define bases
         (if other? (list main (hash-set* main 'id 101 'x 80.0)) (list main)))
       (define fp (build-frame-perception 300 (list miner) bases enemies '() #:race 'Protoss))
       (last-line-overrun? fp enemies 6.0 hits previous))
     (check-true (overrun?))
     (check-false (overrun? #:n 12))
     (check-true (overrun? #:n 12 #:previous '(10)))
     (check-true (overrun? #:n 12 #:previous '(10) #:hits #hasheqv()))
     (check-false (overrun? #:n 12 #:previous '(11) #:hits #hasheqv()))
     (check-false (overrun? #:n 12 #:previous '(10) #:x 30.0))
     (check-false (overrun? #:hits (hasheqv 10 100)))
     (check-false (overrun? #:other? #t))
     (check-false (overrun? #:extra (hash 'type 'baneling)))
     (check-false (overrun? #:extra (hash 'hallucination? #t)))
     (check-false (overrun? #:extra (hash 'display-type 2))))

   (test-case "Intercept a pack before damage only if its path crosses a miner under cover"
     (define halls (list (hash 'id 100 'type 'nexus 'x 40.0 'y 40.0 'build-progress 1.0)))
     (define miner (hash 'id 10 'type 'probe 'x 35.0 'y 40.0 'hp 20.0 'shield 20.0))
     (define shooter (hash 'id 11 'type 'stalker 'x 32.0 'y 43.0 'hp 80.0 'shield 80.0))
     (define (pull? dx dy #:guard [guard shooter] #:face [face 0.0] #:age [age 4]
                    #:seen? [seen? #t] #:power [power 200.0] #:hits [hits (hasheqv)]
                    #:blocked? [blocked? #f])
       (define base (cons (hash 'id 12 'type 'pylon 'x 30.0 'y 38.0 'hp power 'max-hp 200.0
                                'build-progress 1.0) halls))
       (define units (list miner guard))
       (define (wave x y)
         (for/list ([i (in-range 14)])
           (if (and blocked? (= i 1))
               (hash 'id 201 'type 'zergling 'x 32.0 'y 40.0 'facing face 'hp 35.0)
               (hash 'id (+ 200 i) 'type 'zergling 'x x 'y (+ y i) 'facing face 'hp 35.0))))
       (define now (wave 30.0 40.0))
       (define prev
         (and seen? (build-frame-perception (- 300 age) units base
                                            (wave (- 30.0 dx) (- 40.0 dy)) '() #:race 'Protoss)))
       (define fp (build-frame-perception 300 units base now '() #:race 'Protoss #:previous prev))
       (last-line-overrun? fp now 6.0 hits '()))
     (check-true (pull? 1.0 0.0))
     (check-false (pull? 1.0 0.0 #:blocked? #t))
     (check-false (pull? 1.0 0.0 #:power 100.0))
     (check-false (pull? 1.0 0.0 #:hits (hasheqv 11 296)))
     (check-true (pull? 1.0 0.0 #:hits (hasheqv 11 124)))
     (check-false (pull? 1.0 0.0 #:guard (hash-set shooter 'hallucination? #t)))
     (check-false (pull? 1.0 0.0 #:guard (hash-set shooter 'x 45.0)))
     (check-false (pull? 1.0 0.0 #:seen? #f))
     (check-false (pull? 1.0 0.0 #:age 64))
     (check-false (pull? 1.0 0.0 #:face 1.57))
     (check-false (pull? -1.0 0.0))
     (check-false (pull? 1.0 1.0))
     (check-false (pull? 0.0 0.0))
     (check-false (pull? 0.2 0.0)))

   (test-case "A visible withdrawal releases the mineral line before the fog timeout"
     (for ([mode '(clear turned still lost new)])
       (with-check-info (['motion mode]) (check-withdrawal mode))))
   (test-case "A second base does not make a fast ranged pack catchable"
     (for ([side '(1 -1)])
       (check-false (first-defense-order side 'reaper 3 #:expanded? #t))
       (check-not-false (first-defense-order side 'zergling 6 #:expanded? #t))))
   (test-case "Reapers can cut across an evacuation before the next move"
     (for* ([worker '(probe drone scv)] [dx '(3.0 -3.0)])
       ;; The closest Reaper is 6.5 tiles off the route to the other base.
       (define r (breach #:worker worker #:frame 4476 #:second? #t #:count 3
                         #:enemy 'reaper #:distance dx #:offset-y 8.7))
       (check-equal? (length (moved r)) 12)
       (define order (car (mineral-line-defense-result-intents r)))
       (define x (mld-intent-spec-target-x order))
       (define y (mld-intent-spec-target-y order))
       (if (positive? dx)
           (check-true (negative? (+ (* dx (- x 35.0)) (* 6.5 (- y 42.2)))))
           (check-equal? (cons x y) '(68.0 . 40.0)))))
   (test-case "A fast pack can cut across the way to a second base"
     ;; The workers are at (35,42.2). The pack is off the straight line
     ;; to (68,40), but can reach the crossing before the next move.
     ;; Shift the eight attackers from their default mean y of 42.625.
     (for* ([worker '(scv probe drone)] [side '(1.0 -1.0)])
       (for ([distance '(4.0 -4.0)])
         (define result
           (breach #:worker worker #:frame 11040 #:second? #t #:count 8
                   #:distance distance #:offset-y (- (* side 5.5) 0.425) #:hit? #f))
         (check-equal? (length (moved result)) 12)
         (define order (car (mineral-line-defense-result-intents result)))
         (define dx (- (mld-intent-spec-target-x order) 35.0))
         (define dy (- (mld-intent-spec-target-y order) 42.2))
         (if (positive? distance)
             (check-true (negative? (+ (* dx distance) (* dy side 5.5))))
             (check-equal? (cons dx dy) (cons 33.0 (- 40.0 42.2)))))))
   (test-case "A slow isolated shooter rotates the injured miner and leaves the line working"
     ;; At 13:33, sixteen Drones left a staffed Hatchery and two followed.
     ;; The next observation showed one Marine and no injured workers.
     (define scratch (make-hasheq))
     (define (orders f #:count [n 1] #:hit? [hit? #f] #:unit [unit 'marine]
                     #:buffs [buffs '()] #:wire? [wire? #f])
       (moved (breach #:worker 'drone #:frame f #:second? #t #:scratch scratch
                      #:enemy unit #:count n #:distance 5.0 #:hit? hit?
                      #:damage (if hit? 6 0) #:buffs buffs #:runtime? wire?)))
     (check-equal? (orders 18204) '())
     (check-equal? (orders 18208 #:hit? #t #:wire? #t) '(100))
     (check-equal? (length (orders 18212 #:count 2)) 12)
     (check-equal? (orders 18216) '())
     (check-true (hash-empty? (hash-ref scratch 'v2-raid-evac-state-ht)))
     (check-equal? (length (orders 18220 #:buffs '(stimpack))) 12)
     (check-equal? (orders 18224) '())
     (check-equal? (length (orders 18228 #:unit 'hellion)) 12)
     (check-equal? (orders 18232) '())
     ;; A slow Adept can still kill a Drone in two shots.
     (check-equal? (length (orders 18236 #:unit 'adept)) 12)
     (check-equal? (orders 18240) '())
     (hash-set! scratch 'v2-recent-worker-death-sites (list (vector 35.0 40.0 18240)))
     (check-equal? (length (orders 18244)) 12))
   (test-case "A defender in range keeps a lone raider from pulling healthy miners"
     (for* ([now '(3600 5280)] [worker '(drone scv probe)] [side '(1.0 -1.0)])
       (define defender
         (hash-set* guard 'type (case worker [(drone) 'queen] [(probe) 'stalker] [else 'marauder])
                    'x (+ 35.0 (* side 7.0))))
       (define r
         (breach #:worker worker #:second? #t #:army (list defender)
                 #:frame now #:enemy 'reaper #:damage 8 #:count 1 #:distance (* side 5.0)
                 #:runtime? (and (eq? worker 'drone) (positive? side))))
       (check-equal? (moved r) '(100))
       (define target (mld-intent-spec-target-x (car (mineral-line-defense-result-intents r))))
       (check-true (< 0.0 (* side (- 35.0 target)) 10.0)))
     (check-equal? (moved (raid 1 #:hit? #f)) '())
     (define off (raid 1 #:visible? #f))
     (check-equal? (moved off) '())
     (check-true (ormap mld-camera-spec-urgent-crisis? (mineral-line-defense-result-cam-bids off))))
   (test-case "Distant, retreating, incomplete and fake cover cannot protect the line"
     (for ([u (list #f (hash-set guard 'x 49.0) (hash-set guard 'type 'zergling)
                    (hash-set guard 'hallucination? #t) (hash-set guard 'build-progress 0.5))])
       (check-equal? (length (moved (raid 1 #:guard u))) 12))
     (define scratch (make-hasheq))
     (hash-set! scratch 'v2-prev-retreating-frame 3596)
     (hash-set! scratch 'v2-prev-retreating-combat-tag-set (seteqv 500))
     (check-equal? (length (moved (raid 1 #:scratch scratch))) 12))
   (test-case "A cleared raid does not send the natural miners to the main"
     (define rt (make-live-bot-runtime #:race 'Zerg))
     (define (site tag type x y)
       (hash 'id tag 'type type 'x x 'y y 'hp 40 'max-hp 40 'build-progress 1.0))
     (define (line id x)
       (for/list ([i (in-range 8)])
         (hash-set* (site (+ id i) 'mineral-field x (+ 36.5 i))
                    'minerals 1500 'mineral-contents 1500)))
     (define (miners tag n x targets)
       (for/list ([i (in-range n)])
         (hash-set* (site (+ tag i) 'drone x (+ 37.0 (* i 0.4)))
                    'order-ability-id 3666 'order-target-unit-tag (+ targets (modulo i 8)))))
     (define obs
       (hash 'race 'Zerg 'enemy-race 'Terran 'base-x 40.0 'base-y 40.0
             'natural-x 68.0 'natural-y 40.0 'enemy-x 140.0 'enemy-y 140.0
             'minerals 80 'gas 0 'supply-used 20 'supply-cap 28
             'ally-buildings (list (site 1 'hatchery 40.0 40.0) (site 2 'hatchery 68.0 40.0))
             'mineral-patches (append (line 8000 34.0) (line 9000 74.0))
             'ally-units (append (miners 100 15 35.0 8000) (miners 200 5 73.0 9000))))
     (for ([f (in-range 2880 3128 8)])
       (define enemies (if (<= 2952 f 2984) (list (site 400 'reaper 71.0 41.0)) '()))
       (define res (step-live-bot-runtime! rt (hash-set* obs 'frame f 'enemy-units enemies)))
       (define sc (rt-l2-scratch rt))
       (when (>= f 2952)
         ;; First clear observation at 2992, followed by 48 frames without pressure.
         (check-equal? (hash-has-key? (hash-ref sc 'v2-raid-evac-state-ht) 2) (< f 3040))
         (check-equal? (hash-has-key? (hash-ref sc 'v2-th-threat-schmitt-ht) 2) (< f 3040)))
       (when (>= f 3040)
         (define step (hash-ref res 'fairplay-step-result))
         (for ([cmd (in-list (fairplay-step-result-wire-unit-commands step))]
               #:when (ormap (lambda (t) (<= 200 t 204)) (fairplay-unit-cmd-unit-tags cmd)))
           (check-false (<= 8000 (fairplay-unit-cmd-target-unit-tag cmd) 8007))))))
   (test-case "Escalate on a second attacker and release stale reservations as pressure clears"
     (define scratch (make-hasheq))
     (define (step f n) (moved (raid n #:frame f #:scratch scratch)))
     (check-equal? (step 3600 1) '(100))
     (check-equal? (length (step 3604 2)) 12)
     (check-equal? (step 3608 1) '(100))
     (check-equal? (step 3612 0) '())
     (check-true (hash-empty? (hash-ref scratch 'v2-raid-evac-worker-ht)))
     (check-true (hash-empty? (hash-ref scratch 'v2-raid-evac-state-ht))))
   (test-case "Pulled Probes intercept a melee pack from either side without chasing a single tag"
     (for* ([side '(1 -1)] [wave '((zergling 6) (zealot 2))])
       (define cmd (apply first-defense-order side wave))
       (check-eq? (fairplay-unit-cmd-target-kind cmd) 'point)
       (check-equal? (fairplay-unit-cmd-target-unit-tag cmd) 0)
       (check-equal? (fairplay-unit-cmd-target-x cmd) (+ 40.0 (* side 5.0)))
       (check-true (<= 39.0 (fairplay-unit-cmd-target-y cmd) 41.5))
       (when (eq? (car wave) 'zergling)
         (check-equal? (length (filter (lambda (tag) (<= 100 tag 113))
                                       (fairplay-unit-cmd-unit-tags cmd))) 8))))
   (test-case "Separate raiders, workers and ranged attackers keep directed focus"
     (for ([wave '((zergling 1) (zergling 2 6.0) (drone 6) (marine 3))])
       (define cmd (apply first-defense-order 1 wave))
       (check-eq? (fairplay-unit-cmd-target-kind cmd) 'unit)
       (check-true (<= 300 (fairplay-unit-cmd-target-unit-tag cmd) 305))))
   (test-case "The full runtime sends the retreat order for the wounded Probe"
     (void (breach #:runtime? #t)))
   (test-case "One Reaper volley rotates the exposed miner on all three races"
     (for* ([worker '(probe scv drone)] [distance '(-5.5 5.5)] [now '(3500 4800)])
       (define r (breach #:worker worker #:damage 8 #:enemy 'reaper #:distance distance
                         #:count 1 #:frame now))
       (check-equal? (moved r) '(100))
       (define order (car (mineral-line-defense-result-intents r)))
       (check-true (< (* distance (- (mld-intent-spec-target-x order) 35.0)) 0.0))))
   (test-case "Only recent, in-range damage allows an early ranged pull"
     (for ([r (in-list (list (breach #:enemy 'reaper #:damage 8 #:distance 6.0)
                             (breach #:enemy 'reaper #:damage 8 #:hit? #f)
                             (breach #:enemy 'reaper #:damage 8 #:hit-age 60)
                             (breach #:enemy 'reaper #:damage 8 #:hit-age -4)
                             (breach #:enemy 'reaper #:damage 8 #:illusion? #t)
                             (breach #:enemy 'reaper #:damage 8 #:leased? #t)
                             (breach #:enemy 'reaper #:damage 0)))])
       (check-equal? (moved r) '())
       (check-equal? (mineral-line-defense-result-cam-bids r) '())))
   (test-case "The live scheduler sends the lone miner away before defenders arrive"
     (for ([worker '(probe scv drone)])
       (void (breach #:worker worker #:runtime? #t #:frame 3500
                     #:enemy 'reaper #:count 1 #:distance 5.0 #:damage 8))))
   (test-case "Do not charge through concentrated fire at the last base"
     (for ([worker '(probe scv drone)])
       (check-equal? (moved (breach #:worker worker #:runtime? #t #:frame 9800
                                     #:enemy 'marine #:count 12 #:distance 5.0 #:damage 6))
                     '(100))))
   (test-case "After a casualty, rotate only a miner facing lethal melee focus"
     (define (orders #:count [count 2] #:age [age 0] #:target [target 0]
                     #:cooldown [cd 0.0] #:offset [y -0.75] #:distance [d 0.9] #:guard [guard #f])
       (define state (make-hasheq))
       (hash-set! state 'v2-recent-worker-death-sites (list (vector 35.0 40.0 (- 9800 age))))
       (define r
         (breach #:worker 'drone #:enemy 'zealot #:frame 9800 #:scratch state
                 #:damage 0 #:hit? #f #:count count #:distance d #:offset-y y
                 #:target target #:cooldown cd #:flank? #t #:army (if guard (list guard) '())))
       (check-true (hash-empty? (hash-ref state 'v2-raid-evac-state-ht)))
       (moved r))
     (check-equal? (orders) '(100))
     (check-equal? (orders #:target 100) '(100))
     (check-equal? (orders #:target 500) '())
     (define closer (hash 'id 500 'type 'zergling 'x 35.0 'y 38.3 'hp 35 'max-hp 35))
     (check-equal? (orders #:guard closer) '() "A closer defender splits the inferred focus")
     (check-equal? (orders #:guard closer #:target 100) '(100) "Observed targets take priority")
     (check-equal? (orders #:count 1) '())
     (check-equal? (orders #:offset 0.0) '() "Different nearest workers")
     (check-equal? (orders #:distance 2.0) '())
     (check-equal? (orders #:age 60) '())
     (check-equal? (orders #:cooldown 0.8) '() "Only one volley each before retry"))
   (test-case "Rotate a light miner before two ready Adepts can fire again"
     (define (orders #:count [n 2] #:cooldown [cd 0.0] #:worker [worker 'drone] #:lost? [loss? #t]
                     #:offset [offset -0.75] #:target [target 0])
       (define state (make-hasheq))
       (when loss?
         (hash-set! state 'v2-recent-worker-death-sites (list (vector 35.0 40.0 9800))))
       (moved (breach #:worker worker #:enemy 'adept #:count n #:distance 3.8 #:offset-y offset #:target target
                      #:damage 0 #:hit? #f #:frame 9800 #:scratch state #:cooldown cd)))
     (check-equal? (orders) '(100))
     (check-equal? (orders #:offset 0.0) '() "Split targets")
     (check-equal? (orders #:target 102) '(102) "Observed focus overrides proximity")
     (check-equal? (orders #:target 500) '())
     (check-equal? (orders #:count 1) '())
     (check-equal? (orders #:worker 'scv) '() "A healthy SCV survives the volley")
     (check-equal? (orders #:cooldown 1.2) '())
     (check-equal? (orders #:lost? #f) '()))
   (test-case "A casualty at the last base exposes only miners under concentrated ranged fire"
     (define (after-loss worker count distance #:age [age 0] #:y [y 40.0]
                         #:illusion? [illusion? #f] #:visible? [visible? #t])
       (define state (make-hasheq))
       (hash-set! state 'v2-recent-worker-death-sites (list (vector 35.0 y (- 9800 age))))
       (define r
         (breach #:worker worker #:enemy 'marine #:count count #:distance distance
                 #:damage 0 #:hit? #f #:frame 9800 #:scratch state
                 #:illusion? illusion? #:visible? visible?))
       (check-true (hash-empty? (hash-ref state 'v2-raid-evac-state-ht)))
       r)
     (for ([worker '(probe scv drone)])
       (define r (after-loss worker 6 5.5))
       (check-not-false (memv 104 (moved r)))
       (check-false (memv 100 (moved r)) "Only three Marines can reach the end of the line")
       (for ([i (in-list (mineral-line-defense-result-intents r))])
         (check-true (< (mld-intent-spec-target-x i) 35.0))))
     (for ([r (list (after-loss 'probe 3 4.0)
                    (after-loss 'probe 8 6.0)
                    (after-loss 'probe 8 4.0 #:age 60)
                    (after-loss 'probe 8 4.0 #:y 80.0)
                    (after-loss 'probe 8 4.0 #:illusion? #t))])
       (check-equal? (moved r) '()))
     (define hidden (after-loss 'scv 8 4.0 #:visible? #f))
     (check-equal? (moved hidden) '())
     (check-true (ormap mld-camera-spec-urgent-crisis? (mineral-line-defense-result-cam-bids hidden))))
   (test-case "A casualty under static air cover does not send every healthy worker away"
     (define (orders worker tower x #:damage [damage 0] #:progress [bp 1.0] #:powered? [powered? #t]
                     #:distance [distance -4.0] #:enemy [enemy 'oracle])
       (define state (make-hasheq))
       (hash-set! state 'v2-recent-worker-death-sites (list (vector 35.0 40.0 9800)))
       (moved (breach #:worker worker #:enemy enemy #:count 2 #:distance distance
                      #:damage damage #:hit? (positive? damage) #:frame 9800 #:scratch state
                      #:defenses (list (hash 'id 600 'type tower 'x x 'y 40.0
                                             'build-progress bp 'powered? powered?)))))
     (for ([worker '(drone probe scv)] [tower '(spore-crawler photon-cannon missile-turret)])
       (check-equal? (orders worker tower 33.0) '())
       (check-equal? (orders worker tower 33.0 #:damage 22) '(100))
       (check-not-false (memv 100 (orders worker tower 33.0 #:progress 0.7)))
       ;; Worker is under the tower, aircraft is beyond its range.
       (check-not-false (memv 100 (orders worker tower 42.0)))
       ;; Tower can shoot the aircraft but the workers are outside its range.
       (check-not-false (memv 100 (orders worker tower 24.0))))
     (check-not-false (memv 100 (orders 'probe 'photon-cannon 33.0 #:powered? #f)))
     (check-not-false (memv 100 (orders 'drone 'spore-crawler-uprooted 33.0)))
     (check-equal? (orders 'drone 'spore-crawler 33.0 #:enemy 'banshee) '()))
   (test-case "At the last mineral line rotate only workers in reach of lethal air fire"
     (define (after-loss worker enemy n distance #:loss? [loss? #t] #:cd [cd 0.0] #:energy [energy 50]
                         #:illusion? [illusion? #f] #:visible? [visible? #t])
       (define state (make-hasheq))
       (when loss? (hash-set! state 'v2-recent-worker-death-sites (list (vector 35.0 40.0 9800))))
       (define r
         (breach #:worker worker #:enemy enemy #:count n #:distance distance #:cooldown cd #:energy energy
                 #:damage 0 #:hit? #f #:frame 9800 #:scratch state
                 #:illusion? illusion? #:visible? visible?))
       (check-true (hash-empty? (hash-ref state 'v2-raid-evac-state-ht)))
       r)
     (for* ([worker '(probe drone scv)] [d '(-4.5 4.5)])
       (define r (after-loss worker 'oracle 2 d))
       (check-not-false (memv 100 (moved r)))
       (check-false (memv 111 (moved r)))
       (for ([i (in-list (mineral-line-defense-result-intents r))])
         (check-true (< (* d (- (mld-intent-spec-target-x i) 35.0)) 0.0))))
     (check-not-false (memv 100 (moved (after-loss 'scv 'banshee 2 5.5))))
     ;; A single Oracle can hit a light worker twice before the next move retry.
     (for ([worker '(probe drone)])
       (check-not-false (memv 100 (moved (after-loss worker 'oracle 1 4.0)))))
     (check-not-false (memv 100 (moved (after-loss 'scv 'banshee 1 5.5))))
     (for ([r (list (after-loss 'scv 'oracle 1 4.0)
                    (after-loss 'probe 'oracle 1 4.0 #:cd 0.6)
                    (after-loss 'scv 'banshee 1 5.5 #:cd 0.7)
                    (after-loss 'probe 'oracle 2 4.0 #:loss? #f)
                    (after-loss 'probe 'oracle 2 4.0 #:illusion? #t)
                    (after-loss 'probe 'oracle 2 4.0 #:energy 0.0)
                    (after-loss 'probe 'oracle 2 5.25)
                    (after-loss 'probe 'phoenix 3 4.0))])
       (check-equal? (moved r) '()))
     (define hidden (after-loss 'drone 'oracle 2 4.0 #:visible? #f))
     (check-equal? (moved hidden) '())
     (check-true (ormap mld-camera-spec-urgent-crisis? (mineral-line-defense-result-cam-bids hidden))))
   (test-case "A single aircraft only threatens a few healthy workers per casualty"
     (for ([worker '(drone probe scv)] [air '(oracle oracle banshee)])
       (define state (make-hasheq))
       (define (loss frame)
         (hash-set! state 'v2-recent-worker-death-sites (list (vector 35.0 40.0 frame))))
       (define (escape frame y #:target [target 0] #:damage [d 0] #:count [n 1])
         (define r (breach #:worker worker #:scratch state #:frame frame #:enemy air
                           #:offset-y y #:distance 3.0 #:count n #:target target
                           #:damage d #:hit? (positive? d)))
         (when (and (= frame 9800) (pair? (moved r)))
           ;; Step beyond the attacker's reach, not to a distant rally point.
           (define x (mld-intent-spec-target-x (car (mineral-line-defense-result-intents r))))
           (check-true (< 26.0 x 33.0)))
         (moved r))
       (loss 9800)
       (check-equal? (escape 9800 0.0) '(100 101))
       ;; A new nearest pair on the next frame is not a new attack.
       (check-equal? (escape 9804 3.0) '(100 101))
       (check-equal? (escape 9808 3.0 #:target 107) '(107))
       (check-equal? (escape 9812 3.0 #:target 107 #:damage 14) '(100 107))
       (loss 9816)
       (check-equal? (escape 9816 2.2 #:target 999) '(105 106))
       (check-true (> (length (escape 9820 2.0 #:count 2)) 2))
       (check-equal? (escape 9900 2.0) '())
       (check-false (hash-has-key? state 'air-rotation))))
   (test-case "Successive losses under an unanswered aircraft clear only its firing area"
     (define (respond #:cover [cover '()] #:guards [guards '()] #:age [age 28]
                      #:x [x 4.0] #:energy [energy 50] #:illusion? [illusion? #f]
                      #:older-x [old-x 35.0] #:enemy [enemy 'oracle] #:worker [worker 'probe])
       (define state (make-hasheq))
       (hash-set! state 'v2-recent-worker-death-sites
                  (list (vector 35.0 40.0 9800) (vector old-x 40.0 (- 9800 age))))
       (breach #:scratch state #:frame 9800 #:worker worker #:defenses cover #:army guards
               #:enemy enemy #:count 1 #:energy energy #:illusion? illusion?
               #:distance x #:hit? #f #:damage 0 #:target 100))
     (check-true (> (length (moved (respond))) 2))
     (check-false (memv 111 (moved (respond))))
     (check-true (> (length (moved (respond #:worker 'drone))) 2))
     (check-true (> (length (moved (respond #:worker 'scv #:enemy 'banshee))) 2))
     (define tower (hash 'id 501 'type 'photon-cannon 'x 37.0 'y 40.0 'build-progress 1.0))
     (define guard (hash 'id 502 'type 'stalker 'x 40.0 'y 40.0 'hp 80))
     (check-equal? (moved (respond #:cover (list tower))) '())
     (check-true (> (length (moved (respond #:cover (list (hash-set tower 'powered? #f))))) 2))
     (for ([r (list (respond #:age 0) (respond #:age 88) (respond #:older-x 62.0)
                    (respond #:guards (list guard)))])
       (check-equal? (moved r) '(100)))
     (for ([r (list (respond #:energy 0.0) (respond #:illusion? #t) (respond #:x 6.0))])
       (check-equal? (moved r) '())))
   (test-case "A single pursuer cannot cover both exits on the same side of a mineral line"
     (for ([worker '(probe drone scv)] [air '(oracle oracle banshee)])
       (define state (make-hasheq))
       (hash-set! state 'v2-recent-worker-death-sites
                  (list (vector 35.0 42.0 9800) (vector 35.0 42.4 9772)))
       (define r (breach #:scratch state #:frame 9800 #:worker worker #:enemy air
                         #:count 1 #:offset-y 2.2 #:distance 3.0 #:damage 0 #:hit? #f))
       (define exits
         (for/list ([order (in-list (mineral-line-defense-result-intents r))]
                    #:when (= 16 (mld-intent-spec-ability-id order)))
           (define y (mld-intent-spec-target-y order))
           (check-true (< (mld-intent-spec-target-x order) 35.0))
           (for ([tag (in-list (mld-intent-spec-unit-tags order))])
             (check-true (> (* (- y 42.2) (- (* 0.4 (- tag 100)) 2.2)) 0)))
           y))
       (check-equal? (moved r) '(100 101 102 103 104 105 106 107 108 109 110 111))
       (check-equal? (length exits) 2)
       (check-true (> (abs (- (car exits) (cadr exits)))
                      (* 2 (+ (if (eq? air 'oracle) 4.0 6.0) 0.75 0.375))))))
   (test-case "Workers on opposite sides of the aircraft move apart"
     (define state (make-hasheq))
     (hash-set! state 'v2-recent-worker-death-sites
                (list (vector 35.0 40.0 9800) (vector 35.0 40.0 9772)))
     (define r (breach #:scratch state #:frame 9800 #:worker 'probe #:enemy 'oracle
                       #:count 1 #:offset-y 2.2 #:distance 0.0 #:damage 0 #:hit? #f))
     (check-equal? (moved r) '(100 101 102 103 104 105 106 107 108 109 110 111))
     (for* ([i (in-list (mineral-line-defense-result-intents r))]
            [tag (in-list (mld-intent-spec-unit-tags i))])
       (define dy (- (mld-intent-spec-target-y i) 42.2))
       (check-true (> (* dy (- (* 0.4 (- tag 100)) 2.2)) 0))
       ;; Stay beyond the beam even if the Oracle flies for one retry.
       (check-true (> (abs dy) (+ 4.0 0.75 0.375 (* 5.6 1.07) -0.01)))))
   (test-case "The wire keeps separate escape orders after the second kill"
     (for ([side? '(#f #t)])
       (define rt (make-live-bot-runtime #:race 'Protoss))
       (define sent (make-hasheqv))
       ;; From outside beam range, one Probe is walking back through the
       ;; attack. Its neighbor is gathering on the safe side of the line.
       (define returning
         (for/list ([tag '(114 115)] [patch '(8004 8000)])
           (hash 'id tag 'type 'probe 'x 35.0 'y 36.3
                 'hp 20 'max-hp 20 'shield 20 'max-shield 20
                 'order-ability-id 3666 'order-target-id patch)))
       (for ([f (in-range 9752 9856 4)])
         (define n (cond [(< f 9772) 14] [(< f 9800) 13] [else 12]))
         (define obs
           (hash 'frame f 'race 'Protoss 'enemy-race 'Protoss
                 'base-x 40.0 'base-y 40.0 'enemy-x 140.0 'enemy-y 140.0
                 'natural-x 68.0 'natural-y 40.0 'minerals 80 'gas 0 'supply-used n 'supply-cap 23
                 'ally-buildings (list (hash 'id 200 'type 'nexus 'x 40.0 'y 40.0 'build-progress 1.0))
                 'mineral-patches (for/list ([i (in-range 8)])
                                    (hash 'id (+ 8000 i) 'type 'mineral-field 'x 34.0 'y (if (zero? i) 34.5 (+ 38.5 i))
                                          'minerals 1500 'mineral-contents 1500))
                 'ally-units (append (if side? '() returning) (for/list ([i (in-range n)])
                               (hash 'id (+ 100 i) 'type 'probe 'x 35.0
                                     'y (if (>= i 12) 42.2 (+ 40.0 (* 0.4 i)))
                                     'hp 20 'max-hp 20 'shield 20 'max-shield 20 'order-ability-id 3666)))
                 'dead-unit-tags (case f [(9772) '(113)] [(9800) '(112)] [else '()])
                 'enemy-units (if (<= 9768 f 9820)
                                  (list (hash 'id 300 'type 'oracle 'flying? #t 'x (if side? 38.0 35.0) 'y 42.2
                                              'hp 100 'max-hp 100 'energy 50))
                                  '())))
         (define step (hash-ref (step-live-bot-runtime! rt obs) 'fairplay-step-result))
         (when (>= f 9800)
           (for* ([cmd (in-list (fairplay-step-result-wire-unit-commands step))]
                  #:when (= 16 (fairplay-unit-cmd-ability-id cmd))
                  [tag (in-list (fairplay-unit-cmd-unit-tags cmd))]
                  #:when (or (<= 100 tag 111) (memv tag '(114 115))))
             (check-true (<= f 9820))
             (when side? (check-true (< (fairplay-unit-cmd-target-x cmd) 35.0)))
             (define y (if (>= tag 114) 36.3 (+ 40.0 (* 0.4 (- tag 100)))))
             (check-true (> (* (- (fairplay-unit-cmd-target-y cmd) y) (- y 42.2)) 0))
             (hash-set! sent tag (fairplay-unit-cmd-target-y cmd)))))
       (check-equal? (sort (hash-keys sent) <)
                     (append '(100 101 102 103 104 105 106 107 108 109 110 111) (if side? '() '(114))))
       (check-true (> (- (hash-ref sent 111) (hash-ref sent 100)) 10.25))
       (check-true (hash-empty? (hash-ref (rt-l2-scratch rt) 'v2-raid-evac-worker-ht)))))
   (test-case "The wire moves exposed miners after a death and releases them once safe"
     (for* ([attack '(marine oracle covered-oracle)]
            [(race worker hall hp shield)
             (in-parallel '(Zerg Protoss Terran) '(drone probe scv)
                          '(hatchery nexus command-center) '(40 20 45) '(0 20 0))])
       (define air? (not (eq? attack 'marine)))
       (define covered? (eq? attack 'covered-oracle))
       (define tower (case race [(Zerg) 'spore-crawler] [(Protoss) 'photon-cannon] [else 'missile-turret]))
       (define rt (make-live-bot-runtime #:race race))
       (define miners
         (for/list ([i (in-range 13)])
           (hash 'id (+ 100 i) 'type worker 'x 35.0 'y (+ 36.0 (* i 0.7))
                 'hp hp 'max-hp hp 'shield shield 'max-shield shield 'order-ability-id 3666)))
       (define pack
         (for/list ([i (in-range (cond [(not air?) 8] [(or covered? (eq? race 'Terran)) 2] [else 1]))])
           (hash 'id (+ 300 i) 'type (if air? 'oracle 'marine) 'flying? air?
                 'x (+ 39.5 (quotient i 4)) 'y (+ 36.0 (modulo i 4))
                 'hp 45 'max-hp 45 'energy 50)))
       (define sent? #f)
       (for ([f (in-range 9752 9880 4)])
         (define obs
           (hash 'frame f 'race race 'enemy-race (if air? 'Protoss 'Terran)
                 'base-x 40.0 'base-y 40.0 'enemy-x 140.0 'enemy-y 140.0
                 'natural-x 68.0 'natural-y 40.0 'minerals 80 'gas 0
                 'supply-used (if (< f 9800) 13 12) 'supply-cap 23
                 'ally-buildings
                 (cons (hash 'id 200 'type hall 'x 40.0 'y 40.0 'build-progress 1.0)
                       (if covered?
                           (list (hash 'id 201 'type tower 'x 37.0 'y 36.0 'build-progress 1.0))
                           '()))
                 'mineral-patches (for/list ([i (in-range 8)])
                                    (hash 'id (+ 8000 i) 'type 'mineral-field 'x 34.0 'y (+ 36.5 i)
                                          'minerals 1500 'mineral-contents 1500))
                 'ally-units (if (< f 9800) miners (cdr miners))
                 'dead-unit-tags (if (= f 9800) '(100) '())
                 'enemy-units (if (<= 9796 f 9820) pack '())))
         (define step (hash-ref (step-live-bot-runtime! rt obs) 'fairplay-step-result))
         (for ([cmd (in-list (fairplay-step-result-wire-unit-commands step))]
               #:when (= 16 (fairplay-unit-cmd-ability-id cmd)))
           (define tags (fairplay-unit-cmd-unit-tags cmd))
           (when covered?
             (for ([id (in-list tags)])
               (check-false (<= 101 id 112) "Healthy miners stay under cover")))
           (check-false (memv 112 tags) "Keep the far miner at work")
           (when (memv 102 tags)
             (check-true (<= 9800 f 9820))
             (check-true (< (fairplay-unit-cmd-target-x cmd) 35.0))
             (set! sent? #t))))
       (check-equal? sent? (not covered?) (format "~a response to ~a after the first death" race attack))
       (check-true (hash-empty? (hash-ref (rt-l2-scratch rt) 'v2-raid-evac-worker-ht)))))
   (test-case "Rotate a miner under ranged fire even when the expansion has defenders"
     (define army
       (for/list ([i (in-range 4)])
         (hash 'id (+ 500 i) 'type 'stalker 'x 41.0 'y (+ 40.0 i)
               'hp 80 'max-hp 80 'shield 80 'max-shield 80)))
     (for* ([worker '(probe scv drone)] [unit '(roach hydralisk marauder)])
       (define (line d #:hit [hit #t] #:leased [lease #f] #:live [live #f])
         (breach #:worker worker #:army army #:enemy unit #:count 2 #:damage 12
                 #:second? #t #:frame 9800 #:distance d #:hit? hit #:leased? lease #:runtime? live))
       (check-equal? (moved (line 4.0 #:live (eq? unit 'roach))) '(100))
       (check-equal? (moved (line 4.0 #:hit #f)) '())
       (check-equal? (moved (line 4.0 #:leased #t)) '())
       (check-equal? (moved (line 8.0)) '())))
   (test-case "Melee behind a ranged army cannot draw miners into a lethal approach"
     (define rt (make-live-bot-runtime #:race 'Protoss))
     (define miners
       (for/list ([i (in-range 24)])
         (hash 'id (+ 100 i) 'type 'probe 'x 35.0 'y (+ 37.0 (* i 0.25))
               'hp 20 'max-hp 20 'shield 20 'max-shield 20 'order-ability-id 3666)))
     (define screen
       (for/list ([i (in-range 16)])
         (hash 'id (+ i 300) 'type (if (< i 3) 'immortal 'stalker)
               'x (+ 41.5 (quotient i 8)) 'y (+ 36.0 (modulo i 8)) 'hp 80 'max-hp 80)))
     (define (push x)
       (cons (hash 'id 400 'type 'zealot 'x x 'y 40.0 'hp 100 'max-hp 100) screen))
     (define attacks
       (for*/list ([f (in-range 13000 13160 4)]
                   #:do [(define obs
                           (hash 'frame f 'race 'Protoss 'enemy-race 'Protoss
                                 'base-x 40.0 'base-y 40.0 'enemy-x 140.0 'enemy-y 140.0
                                 'natural-x 68.0 'natural-y 40.0 'minerals 80 'gas 0
                                 'supply-used 24 'supply-cap 31 'ally-units miners
                                 'ally-buildings (list (hash 'id 200 'type 'nexus 'x 40.0 'y 40.0
                                                             'build-progress 1.0))
                                 'enemy-units (push (if (< f 13080) 49.0 35.9))))
                         (define step (hash-ref (step-live-bot-runtime! rt obs) 'fairplay-step-result))]
                   [cmd (in-list (fairplay-step-result-wire-unit-commands step))]
                   #:when (= (fairplay-unit-cmd-ability-id cmd) 23)
                   #:when (for/or ([id (in-list (fairplay-unit-cmd-unit-tags cmd))]) (<= 100 id 123)))
         f))
     (check-true (pair? attacks))
     (check-true (andmap (lambda (f) (>= f 13080)) attacks)))
   (test-case "A forward defender cannot commit the mineral line into reinforcing fire"
     (define rt (make-live-bot-runtime #:race 'Zerg #:cheese-mode? #f))
     (define (roach id x)
       (hash 'id id 'type 'roach 'x x 'y 40.0 'hp 145 'max-hp 145))
     (define committed (mutable-seteqv))
     (define recalled (mutable-seteqv))
     (for ([f (in-range 6500 6692 4)])
       (define reinforced? (>= f 6564))
       (define miners
         (for/list ([i (in-range 18)])
           (define id (+ 100 i))
           (define in-contact? (and (= i 0) (>= f 6600)))
           (hash 'id id 'type 'drone 'x (if in-contact? 46.0 35.0)
                 'y (if in-contact? 40.0 (+ 37.0 (* i 0.35)))
                 'hp 40 'max-hp 40
                 'order-ability-id (if (and (set-member? committed id)
                                             (not (set-member? recalled id))) 23 1183))))
       (define obs
         (hash 'frame f 'race 'Zerg 'enemy-race 'Zerg
               'base-x 40.0 'base-y 40.0 'enemy-x 140.0 'enemy-y 140.0
               'natural-x 68.0 'natural-y 40.0 'minerals 80 'gas 0
               'supply-used 18 'supply-cap 30 'ally-units miners
               'ally-buildings (list (hash 'id 200 'type 'hatchery 'x 40.0 'y 40.0
                                           'build-progress 1.0))
               'mineral-patches (for/list ([i (in-range 8)])
                                  (hash 'id (+ 8000 i) 'type 'mineral-field 'x 34.0 'y (+ 36.5 i)
                                        'minerals 1500 'mineral-contents 1500))
               'enemy-units (cons (roach 300 47.0)
                                  (if reinforced?
                                      (cons (hash 'id 304 'type 'zergling 'x 47.0 'y 40.5 'hp 35)
                                            (list (roach 301 54.0) (roach 302 55.0) (roach 303 56.5)
                                                  ;; A support unit without a ground weapon used to
                                                  ;; let the whole group renew its attack leases.
                                                  (hash 'id 305 'type 'infestor 'x 53.0 'y 40.0
                                                        'hp 90 'energy 0.0)))
                                      '()))))
       (define step (hash-ref (step-live-bot-runtime! rt obs) 'fairplay-step-result))
       (for* ([cmd (in-list (fairplay-step-result-wire-unit-commands step))]
              [id (in-list (fairplay-unit-cmd-unit-tags cmd))]
              #:when (<= 101 id 117))
         (case (fairplay-unit-cmd-ability-id cmd)
           [(23)
            (check-false reinforced? (format "Miner ~a committed at ~a" id f))
            (set-add! committed id)]
           [(1183 3666)
            (when (and reinforced? (set-member? committed id))
              (set-add! recalled id))])))
     (check-false (set-empty? committed))
     (check-false (set-empty? recalled)))
   (test-case "A fresh mine keeps the mining line out of the first splash"
     (define front (hash 'id 300 'type 'widow-mine-burrowed 'hp 90 'x 45.0 'y 40.0))
     (define rear (hash-set* front 'id 301 'x 48.0))
     (define miner (hash 'id 100 'type 'probe 'hp 20 'shield 20 'x 44.0 'y 40.0
                         'order-ability-id 23 'order-target-id 300 'weapon-cooldown 0.5))
     (define scratch (make-hasheq))
     (define (pull f worker units [available 10])
       (worker-defense-count!
        (build-frame-perception f (list worker) '() units '() #:race 'Protoss)
        scratch units available 0 (length units)))
     (check-equal? (pull 6500 miner (list front)) 1)
     (check-equal? (pull 6512 miner (list front)) 1)
     (check-equal? (pull 6528 miner (list front)) 3)
     (check-equal? (pull 6532 miner (list front rear)) 1)
     (check-equal? (pull 6544 miner (list rear front)) 1)
     (check-equal? (pull 6560 miner (list front rear)) 4)
     (define relief (hash-set* miner 'x 45.5 'id 101))
     (check-equal?
      (worker-defense-count!
       (build-frame-perception 6562 (list relief miner) '() (list front rear) '() #:race 'Protoss)
       scratch (list front rear) 10 0 2) 4)
     (check-equal? (pull 6564 (hash-set miner 'id 101) (list front rear)) 1)
     (check-equal? (pull 6568 (hash-set miner 'order-target-id 302) (list front)) 1)
     (check-equal? (pull 6572 (hash-set miner 'x 35.0) (list front)) 1)
     (check-equal? (pull 6580 miner (list front rear) 0) 0)
     (check-equal? (pull 6584 miner (list front (hash-set rear 'type 'marine))) 4)
     (check-equal? (pull 6800 miner (list front)) 1)
     (reset-mineral-line-defense-scratch! scratch)
     (check-false (hash-has-key? scratch 'mine-approaches))
     (define rt (make-live-bot-runtime #:race 'Protoss #:cheese-mode? #f))
     (define sent (mutable-seteqv))
     (for ([f (in-range 6500 6600 4)])
       (define miners
         (for/list ([i (in-range 16)])
           (define id (+ 100 i))
           (hash-set* miner 'id id 'x 35.0 'y (+ 37.0 (* 0.35 i)) 'max-hp 20 'max-shield 20
                      'weapon-cooldown 0.0 'order-ability-id (if (set-member? sent id) 23 298))))
       (define obs
         (hash 'frame f 'race 'Protoss 'enemy-race 'Terran
               'base-x 40.0 'base-y 40.0 'enemy-x 140.0 'enemy-y 140.0
               'natural-x 68.0 'natural-y 40.0 'minerals 80 'gas 0
               'supply-used 16 'supply-cap 30 'ally-units miners
               'ally-buildings (list (hash 'id 200 'type 'nexus 'x 40.0 'y 40.0 'build-progress 1.0))
               'mineral-patches (for/list ([i (in-range 8)])
                                  (hash 'id (+ 8000 i) 'type 'mineral-field 'x 34.0 'y (+ 36.5 i)
                                        'minerals 1500 'mineral-contents 1500))
               'enemy-units (list front rear)))
       (define step (hash-ref (step-live-bot-runtime! rt obs) 'fairplay-step-result))
       (for* ([cmd (in-list (fairplay-step-result-wire-unit-commands step))]
              #:when (= (fairplay-unit-cmd-ability-id cmd) 23)
              [id (in-list (fairplay-unit-cmd-unit-tags cmd))]
              #:when (<= 100 id 115))
         (set-add! sent id)))
     (check-equal? (set-count sent) 1))
   (test-case "Do not chase a faster ranged group or one with a lethal approach"
     (define workers (list (hash 'id 100 'type 'scv 'x 35.0 'y 40.0 'hp 45)))
     (define reaper (hash 'id 300 'type 'reaper 'x 40.0 'y 40.0 'hp 60))
     (define marine (hash-set* reaper 'id 301 'type 'marine))
     (define (skip? units [bases '(main)] [emergency? #f])
       (define fp (build-frame-perception 3500 workers '() units '() #:race 'Terran))
       ((make-worker-charge-check fp units bases emergency?) (car workers)))
     (define (wave sym n x)
       (for/list ([i (in-range n)])
         (hash-set* marine 'id (+ 400 i) 'type sym 'x x 'y (+ 38.5 (* 0.5 i)))))
     (for ([unit '(marine marauder roach hydralisk)])
       (for ([x '(40.0 30.0)])
         (define force (wave unit 10 x))
         (check-true (skip? force))
         (check-false (skip? force '(main) #t))
         ;; Another hall does not make a lethal walk safe.
         (check-true (skip? force '(main natural)))
         (check-false (skip? (wave unit 2 35.8) '(main natural)))
         (define front (hash-set* marine 'type 'zergling 'x x))
         (check-true (skip? (cons front force)))
         (check-false (skip? (cons (hash-set front 'x 35.8) force)))
         (check-false (skip? (map (lambda (u) (hash-set u 'hallucination? #t)) force))))
       (check-false (skip? (wave unit 10 35.8))))
     ;; Both trailing Roaches can fire during the first worker attack cycle.
     (define lead (hash-set marine 'type 'roach))
     (define support (wave 'roach 2 49.5))
     (check-false (skip? (list lead (car support))))
     (check-true (skip? (cons lead support)))
     (check-false (skip? (cons lead (wave 'roach 2 55.0))))
     (check-false (skip? (wave 'marine 2 40.0)))
     (check-false (skip? (append (wave 'marine 2 40.0) (wave 'marine 8 52.0))))
     (define caster (hash-set* marine 'type 'disruptor 'x 49.0))
     (define front (hash-set* marine 'type 'zealot 'id 302))
     (define mixed (list* caster front (wave 'stalker 6 41.0)))
     (check-true (skip? mixed))
     (check-true (skip? (reverse mixed)))
     (check-false (skip? (cons (hash-set* front 'x 35.9 'id 303) mixed)))
     (check-false (skip? (list caster front)))
     (check-false (skip? mixed '(main) #t))
     (define contact (hash-set* (car workers) 'id 101 'x 39.0))
     (define adjacent (hash-set* (car workers) 'id 102 'x 37.8))
     (define group (list contact adjacent (car workers)))
     (define nearby (build-frame-perception 3500 group '() (list reaper) '() #:race 'Terran))
     (check-equal? (map (make-worker-charge-check nearby (list reaper) '(main) #f) group)
                   '(#f #f #t))
     (check-true (skip? (list reaper)))
     (check-false (skip? (list (hash-set reaper 'x 35.8))))
     (check-false (skip? (list reaper marine)))
     (check-false (skip? (list (hash-set reaper 'type 'scv))))
     (check-false (skip? (list reaper) '(main natural)))
     (check-false (skip? (list reaper) '(main) #t)))
   (test-case "Only defenses that can hit the aircraft protect the workers"
     (for ([w '(probe scv drone)] [tower '(photon-cannon missile-turret spore-crawler)])
       (define (line x [powered? #t] [visible? #t] #:runtime? [runtime? #f])
         (breach #:worker w #:frame 12000 #:enemy 'banshee #:count 1 #:distance -5.0
                 #:damage 0 #:hit? #f #:second? #t #:visible? visible? #:runtime? runtime?
                 #:defenses (list (hash 'id 600 'type tower 'x x 'y 40.0
                                        'build-progress 1.0 'powered? powered?))))
       (check-equal? (length (moved (line 44.0 #:runtime? #t))) 12)
       (check-equal? (moved (line 32.0)) '())
       (when (eq? w 'probe)
         (check-equal? (length (moved (line 32.0 #f))) 12))
       (define offscreen (line 44.0 #t #f))
       (check-equal? (moved offscreen) '())
       (check-true (ormap mld-camera-spec-urgent-crisis? (mineral-line-defense-result-cam-bids offscreen)))))
   (test-case "Stalkers cannot protect miners from an undetected Banshee"
     (define (line cloak x)
       (moved
        (breach #:frame 12000 #:enemy 'banshee #:count 1 #:distance -5.0 #:cloak cloak
                #:damage 0 #:hit? #f #:second? #t
                #:army (for/list ([i (in-range 3)])
                         (hash 'id (+ 600 i) 'type 'stalker 'x x 'y (+ 40.0 i) 'hp 80)))))
     (check-equal? (length (line 1 32.0)) 12)
     (check-equal? (line 2 32.0) '())
     (check-equal? (line 3 32.0) '())
     (check-equal? (length (line 3 44.0)) 12))
   (test-case "An offscreen miner requests attention before moving"
     (define r (breach #:visible? #f #:enemy 'reaper #:count 1 #:distance 5.0 #:damage 8))
     (check-equal? (moved r) '())
     (check-true (ormap mld-camera-spec-urgent-crisis? (mineral-line-defense-result-cam-bids r))))
   (test-case "A single base rotates only the worker being hit, before a death"
     (check-equal? (moved (breach)) '(100))
     (check-equal? (moved (breach #:enemy 'zealot #:count 1)) '(100)))
   (test-case "Two wounded miners can leave on opposite sides of a raider"
     (define (orders y #:scratch [scratch (make-hasheq)])
       (breach #:enemy 'marine #:distance -1.0 #:offset-y y #:count 1
               #:scratch scratch #:both-ends? #t))
     (for ([y '(1.0 3.0)])
       (define state (make-hasheq))
       (define r (orders y #:scratch state))
       (check-equal? (moved r) '(100 110))
       (define moves
         (filter (lambda (i) (= 16 (mld-intent-spec-ability-id i)))
                 (mineral-line-defense-result-intents r)))
       (check-equal? (length (remove-duplicates (map mld-intent-spec-squad-or-group-id moves))) 2)
       (for ([v (in-list (mineral-line-defense-result-pending-raid-commits r))])
         (define wid (vector-ref v 0))
         (check-true (if (= wid 100) (< (vector-ref v 3) 40.0) (> (vector-ref v 3) 44.0)))
         (check-true (negative? (vector-ref (hash-ref (hash-ref state 'v2-raid-evac-worker-ht) wid) 1)))))
     ;; Both paths clear the Marine when it stands directly between them.
     (define shared (orders 2.0))
     (check-equal? (moved shared) '(100 110))
     (check-equal? (length (mineral-line-defense-result-intents shared)) 1))
   (test-case "A trapped miner can gather through allies toward a clear patch"
     (define mp (hash 'id 401 'x 32.5 'y 40.5 'minerals 1500))
     (define (walk r)
       (filter (lambda (i) (= 3666 (mld-intent-spec-ability-id i)))
               (mineral-line-defense-result-intents r)))
     (define scratch (make-hasheq))
     (define r (breach #:patch mp #:scratch scratch))
     (check-equal? (moved r) '())
     (check-equal? (map mld-intent-spec-unit-tags (walk r)) '((100)))
     (check-equal? (map mld-intent-spec-target-unit-tag (walk r)) '(401))
     (check-equal? (mineral-line-defense-result-pending-raid-commits r) '())
     (check-equal? (mineral-line-defense-result-intents
                    (breach #:patch mp #:gathering 401 #:scratch scratch #:frame 2692)) '())
     (check-equal? (moved (breach #:patch (hash-set mp 'y 40.0))) '(100))
     (for ([other (list (breach #:patch mp #:count 1)
                        (breach #:patch mp #:visible? #f)
                        (breach #:patch mp #:leased? #t)
                        (breach #:patch mp #:hit? #f #:damage 0)
                        (breach #:patch (hash-set mp 'minerals 0))
                        (breach #:patch (hash-set mp 'x 39.0)))])
       (check-equal? (walk other) '())))
   (test-case "Preserve the evacuation for pursued workers while their peers mine"
     (for ([worker '(probe scv drone)])
       (define (step st frame #:target [target 0] #:loss [loss 9] #:hit? [hit? #t] #:count [count 1] #:enemy [enemy 'mutalisk])
         (define r (breach #:worker worker #:second? #t #:other-front? #t
                           #:enemy enemy #:target target #:count count #:distance 3.0 #:frame frame
                           #:scratch st #:hit? hit? #:damage (if hit? loss 0)))
         (sort (set->list (mineral-line-defense-result-active-evac-wset r)) <))
       (define active (make-hasheq))
       (check-equal? (length (step active 3500 #:hit? #f)) 24)
       (check-equal? (length (step active 3544)) 24)
       (check-equal? (step active 3548 #:loss 18) '(100 1100))
       (check-equal? (hash-count (hash-ref active 'v2-raid-evac-state-ht)) 2)
       (check-equal? (length (step active 3552 #:count 2)) 24)
       (check-equal? (length (step active 3556)) 24)
       (define quiet (make-hasheq))
       (void (step quiet 3500 #:hit? #f))
       (check-equal? (step quiet 3548 #:hit? #f) '() "No hit required after escape")
       (check-equal? (step quiet 3552 #:loss 3) '() "Survive a glancing hit")
       (check-equal? (step quiet 3556 #:loss 9) '() "Survive one volley plus the response interval")
       (check-equal? (step quiet 3560 #:target 100 #:hit? #f) '(100) "Identified target stays out")
       (check-equal? (step quiet 3564 #:loss (if (eq? worker 'scv) 18 13))
                     '(100 1100) "Exact lethal damage is unsafe")
       (define fatal (make-hasheq))
       (void (step fatal 3600 #:enemy 'oracle))
       (check-equal? (length (step fatal 3648 #:enemy 'oracle)) 24)))
   (test-case "Distant aircraft at both halls do not shut down healthy mineral lines"
     (for ([worker '(probe scv drone)])
       (define (reserved #:other? [other? #t] #:hit? [hit? #f] #:count [count 1]
                         #:hall-hit? [hall-hit? #t] #:loss [loss 9] #:prior-offset [prior #f]
                         #:state [state (make-hasheq)] #:frame [now 3500]
                         #:target [target 0] #:enemy [enemy 'mutalisk])
         (define response
           (breach #:worker worker #:second? #t #:other-front? other?
                   #:enemy enemy #:count count #:distance 9.0 #:frame now #:prior-offset prior #:scratch state
                   #:target target #:hit? hit? #:hall-hit? hall-hit? #:damage (if hit? loss 0)))
         (set-count (mineral-line-defense-result-active-evac-wset response)))
       (define active (make-hasheq))
       (check-true (positive? (reserved #:state active #:hall-hit? #f)) "Protect an unknown target")
       (check-equal? (reserved #:state active #:frame 3516) 0 "Release after a hit on the hall")
       (check-true (positive? (reserved #:state active #:frame 3520 #:prior-offset 1.0))
                   "Evacuate again if the attacker dives")
       (define group (make-hasheq))
       (check-true (positive? (reserved #:state group #:count 2)))
       (check-true (positive? (reserved #:state group #:frame 3516))
                   "One missing attacker is still unresolved")
       (check-equal? (reserved) 0)
       (check-equal? (reserved #:prior-offset -1.0) 0 "An aircraft leaving the line")
       (check-true (positive? (reserved #:prior-offset 1.0)) "Diving into range before retry")
       (check-equal? (reserved #:hit? #t #:hall-hit? #t #:loss 3) 0 "Bounce while the hall is hit")
       (check-true (positive? (reserved #:hit? #t #:hall-hit? #t #:loss 29))
                   "Do not wait through a lethal volley")
       (check-true (positive? (reserved #:other? #f)) "Transfer to a safe base")
       (check-true (positive? (reserved #:hit? #t #:hall-hit? #f)) "React to worker damage")
       (check-true (positive? (reserved #:target 100)) "Known worker target")
       (check-true (positive? (reserved #:count 2)) "Several aircraft can focus a miner")
       (check-true (positive? (reserved #:enemy 'oracle)) "Lethal volleys")))
   (test-case "Open ground escape points away from the pack on either side"
     (for ([d '(0.8 -0.8)])
       (define order (car (mineral-line-defense-result-intents (breach #:distance d))))
       (check-true (< (* d (- (mld-intent-spec-target-x order) 35.0)) 0.0))))
   (test-case "When off camera, request attention without issuing a blind order"
     (define r (breach #:visible? #f))
     (check-equal? (moved r) '())
     (check-true (ormap mld-camera-spec-urgent-crisis? (mineral-line-defense-result-cam-bids r))))
   (test-case "Early contact uses the same evacuation test as a late runby"
     (define late (moved (breach #:second? #t #:frame 8000)))
     (check-equal? (length late) 12)
     (check-equal? (moved (breach #:second? #t)) late))
   (test-case "A small melee raid moves only the injured miner in reach"
     (for* ([n '(1 3 5)] [worker '(probe drone scv)])
       (check-equal? (moved (breach #:second? #t #:worker worker #:damage 5 #:count n)) '(100)))
     (check-equal? (moved (breach #:second? #t #:count 1 #:distance 1.4)) '(100))
     (for ([r (list (breach #:second? #t #:count 1 #:damage 0)
                    (breach #:second? #t #:count 1 #:hit-age 60)
                    (breach #:second? #t #:count 1 #:distance 2.0)
                    (breach #:second? #t #:count 1 #:leased? #t)
                    (breach #:second? #t #:count 1 #:illusion? #t))])
       (check-equal? (moved r) '())))
   (test-case "When neither base is safe, protect wounded miners at both"
     (for* ([worker '(probe drone scv)] [now '(2688 8000)] [enemy '(zergling zealot)])
       (define r (breach #:worker worker #:enemy enemy #:frame now #:second? #t #:other-front? #t
                         #:runtime? (= now 8000)))
       (check-equal? (moved r) '(100))
       (check-equal? (sort (set->list (mineral-line-defense-result-active-evac-wset r)) <) '(100 1100))
       (check-true (ormap mld-camera-spec-urgent-crisis? (mineral-line-defense-result-cam-bids r)))
       (define order (car (mineral-line-defense-result-intents r)))
       (check-true (< (mld-intent-spec-target-x order) 35.0))))
   (test-case "No breach on a feint, a distant pack, an illusion or a leased fighter"
     (for ([r (in-list (list (breach #:hit? #f) (breach #:distance 6.0)
                             (breach #:illusion? #t) (breach #:leased? #t)
                             (breach #:hit? #f #:second? #t)))])
       (check-equal? (moved r) '())
       (check-equal? (mineral-line-defense-result-cam-bids r) '())))))

(unless (zero? (run-tests suite)) (error 'mineral-melee-breach "failed"))
