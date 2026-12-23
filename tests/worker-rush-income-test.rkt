#lang racket/base
(require rackunit racket/list
         (only-in "../lib/plan/worker-saturation-policy.rkt" worker-rush-defender-cost prepool-worker-budget)
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt")

;; The bank change at frame 260 is injected. Check both the defense leases
;; and the actual group orders before and after funding the first unit.
(define (rush race side #:ready? [ready? #t] #:cap [cap 23] #:workers [workers 16])
  (define income workers)
  (define trained? #f)
  (define rt (make-live-bot-runtime #:race race #:bot-name (if (eq? race 'Protoss) 'Mothman-P 'Mothman-T)))
  (define-values (worker hall hp)
    (case race
      [(Terran) (values 'scv 'command-center 45)]
      [(Protoss) (values 'probe 'nexus 40)]))
  (define (x dx) (+ 141.0 (* dx side)))
  (define (point id type dx dy hp)
    (hash 'id id 'type type 'x (x dx) 'y (+ 137.0 dy) 'hp hp 'max-hp hp))
  (define patches
    (for/list ([i (in-range 8)])
      (hash-set* (point (+ 8000 i) 'mineral-field -6.0 (- i 3.5) 900)
                 'minerals 1500 'mineral-contents 1500)))
  (for ([f (in-range 224 268 4)])
    (define miners
      (for/list ([i (in-range workers)])
        (hash-set (point (+ 100 i) worker -3.5 (- (* i 0.5) 3.5) hp)
                  'order-ability-id 3666)))
    (define attackers
      (for/list ([i (in-range 15)]) (point (+ i 300) 'probe 5.0 (- (* 0.25 i) 5.0) 40)))
    (define obs
      (hash 'frame f 'race race 'opponent-requested-race 'Protoss
            'army-supply 0 'worker-supply workers 'mineral-harvesters income 'ideal-mineral-harvesters 16
            'raw-mineral-harvesters income 'supply-left (- cap workers)
            'base-x 141.0 'base-y 137.0 'enemy-x (x 65.0) 'enemy-y 40.0
            'natural-x (x 26.0) 'natural-y 141.0 'map-width 260 'map-height 196
            'minerals (if (< f 260) (if (eq? race 'Protoss) 75 25) 100) 'gas 0 'supply-used workers 'supply-cap cap
            'mineral-patches patches
            'ally-buildings (list (hash-set (point 200 hall 0.0 0.0 1500) 'build-progress 1.0)
                                  (hash-set (point 201 (if (eq? race 'Protoss) 'pylon 'supply-depot) 5.0 5.0 500) 'build-progress 1.0)
                                  (hash-set* (point 202 (if (eq? race 'Protoss) 'gateway 'barracks) 6.0 0.0 1000) 'powered? #t 'build-progress (if ready? 1.0 0.25)))
            'ally-units miners 'enemy-units attackers))
    (define out (step-live-bot-runtime! rt obs #:skip-sexp-roundtrip? #t))
    (define cmds (fairplay-step-result-wire-unit-commands (hash-ref out 'fairplay-step-result)))
    (define leases (hash-ref (rt-l2-scratch rt) 'v2-sticky-def-worker-tags '()))
    (define attacks
      (remove-duplicates
       (append* (for/list ([c (in-list cmds)] #:when (= 23 (fairplay-unit-cmd-ability-id c)))
                  (fairplay-unit-cmd-unit-tags c)))))
    (define reserve? (and ready? (> cap workers) (< f 260) (= workers 16)))
    (define allowed (if reserve? 14 workers))
    (when (and (= f 264) ready? (> cap workers)) (check-equal? (length leases) workers))
    (when (= f 224)
      (check-equal? (length leases) allowed)
      (check-equal? (length attacks) allowed))
    (when reserve?
      (check-true (<= (length leases) allowed))
      (check-true (<= (length attacks) allowed)))
    (when (for/or ([c (in-list cmds)])
            (= (fairplay-unit-cmd-ability-id c) (if (eq? race 'Protoss) 916 560)))
      (check-true (>= f 260))
      (set! trained? #t)))
  (when (and ready? (> cap workers) (= workers 16)) (check-true trained?)))

(for ([race '(Terran Protoss)])
  (for ([side '(-1 1)])
    (test-case (format "~a keeps income until it can train on side ~a" race side)
      (rush race side)))
  (test-case (format "~a can pull everyone with an unfinished producer" race)
    (rush race 1 #:ready? #f))
  (test-case (format "~a can pull everyone at the supply cap" race)
    (rush race 1 #:cap 16))
  (test-case (format "~a keeps its last six defenders together" race)
    (rush race 1 #:workers 6)))

;; After fleeing the line, a worker can have an empty order queue and a
;; mineral cargo. Exercise the full path through fairplay command selection.
(define (recovery-orders race start)
  (define-values (worker hall)
    (case race
      [(Terran) (values 'scv 'command-center)]
      [(Protoss) (values 'probe 'nexus)]
      [else (values 'drone 'hatchery)]))
  (define rt (make-live-bot-runtime #:race race))
  (define (unit id type x y)
    (hash 'id id 'type type 'x x 'y y 'hp 40 'max-hp 40))
  (define patches
    (for/list ([i (in-range 8)])
      (hash-set* (unit (+ 8000 i) 'mineral-field 38.0 (+ 36.5 i))
                 'minerals 1500 'mineral-contents 1500)))
  (define base (hash-set* (unit 200 hall 44.0 40.0)
                          'hp 1500 'max-hp 1500 'build-progress 1.0))
  (define recovered (make-hasheqv))
  (for ([f (in-range start (+ start 100) 4)])
    (define workers
      (for/list ([i (in-range 13)])
        (define id (+ i 100))
        (define u (unit id worker 43.0 (+ 36.5 (* i 0.5))))
        (cond
          [(and (< i 4) (not (hash-has-key? recovered id)))
           (hash-set* u 'y 54.0 'buffs '(271)
                      'order-ability-id (if (= f start) 16 0))]
          [(= i 4) (hash-set* u 'buffs '(271) 'order-ability-id 3667 'order-target-id 200)]
          [else (hash-set* u 'order-ability-id 3666
                           'order-target-id (hash-ref recovered id (+ 8000 (modulo i 8))))])))
    (define obs
      (hash 'frame f 'race race 'enemy-race 'Zerg
            'base-x 44.0 'base-y 40.0 'enemy-x 144.0 'enemy-y 144.0
            'natural-x 65.0 'natural-y 48.0 'minerals 0 'gas 0
            'supply-used 13 'supply-cap 23 'worker-supply 13
            'mineral-patches patches 'ally-buildings (list base)
            'ally-units workers 'enemy-units '()))
    (define result (hash-ref (step-live-bot-runtime! rt obs) 'fairplay-step-result))
    (for ([cmd (in-list (fairplay-step-result-wire-unit-commands result))]
          #:when (= (fairplay-unit-cmd-ability-id cmd) 3666))
      (for ([id (in-list (fairplay-unit-cmd-unit-tags cmd))])
        (check-true (> f start))
        (define target (fairplay-unit-cmd-target-unit-tag cmd))
        (check-true (<= 8000 target 8007))
        (hash-set! recovered id target))))
  (sort (hash-keys recovered) <))

(for ([race '(Terran Protoss Zerg)])
  (test-case (format "~a resumes idle carriers while preserving active returns" race)
    (for ([start '(560 2688 4000)])
      (check-equal? (recovery-orders race start) '(100 101 102 103)))))

;; Inject the bank and the observed Eggs independently of the orders.
;; A ready Pool and two free Larvae can turn 100 minerals into four Lings.
(define (pool-defense side #:cap [cap 22] #:larvae [larvae 3] #:bank [bank 75])
  (define rt (make-live-bot-runtime #:race 'Zerg #:bot-name 'Mothman-Z))
  (define (u tag type dx dy hp)
    (hash 'id tag 'type type 'x (+ 40.0 (* side dx)) 'y (+ 40.0 dy) 'hp hp 'max-hp hp))
  (define patches
    (for/list ([i (in-range 8)])
      (hash-set* (u (+ i 8000) 'mineral-field -6.0 (- i 3.5) 900)
                 'minerals 1500 'mineral-contents 1500)))
  (define miners
    (for/list ([i (in-range 16)])
      (hash-set* (u (+ 100 i) 'drone -3.5 (- (* i 0.5) 3.5) 40)
                 'order-ability-id 3666 'order-target-id (+ 8000 (modulo i 8)))))
  (define rushers
    (for/list ([i (in-range 15)]) (u (+ i 300) 'probe 5.0 (- (* 0.25 i) 3.5) 40)))
  (define bases (list (hash-set (u 200 'hatchery 0.0 0.0 1500) 'build-progress 1.0)
                      (hash-set (u 201 'spawning-pool 3.5 4.0 1000) 'build-progress 1.0)))
  (define single? (or (= larvae 1) (= cap 17) (= bank 100)))
  (for/list ([f (in-range 216 (if single? 220 284) 4)])
    (define eggs (cond [(< f 220) 0] [(< f 264) 1] [else 2]))
    (define morphs
      (for/list ([i (in-range larvae)])
        (if (< i eggs)
            (hash-set* (u (+ 400 i) 'egg 1.0 i 200) 'order-ability-id 1343 'orders '(1343))
            (u (+ 400 i) 'larva 1.0 i 25))))
    (define obs
      (hash 'frame f 'race 'Zerg 'enemy-race 'Protoss 'opponent-requested-race 'Protoss
            'base-x 40.0 'base-y 40.0 'enemy-x (+ 40.0 (* side 35.0)) 'enemy-y 140.0
            'natural-x (+ 40.0 (* side 20.0)) 'natural-y 40.0
            'minerals (cond [(zero? eggs) bank] [(< f 260) (- bank 50)] [(= f 260) 50] [else 0])
            'gas 0 'supply-used (+ 16 eggs) 'supply-cap cap 'worker-supply 16 'army-supply 0
            'mineral-patches patches 'ally-buildings bases 'ally-units (append miners morphs)
            'enemy-units rushers))
    (define result (step-live-bot-runtime! rt obs #:skip-sexp-roundtrip? #t))
    (define cmds (fairplay-step-result-wire-unit-commands (hash-ref result 'fairplay-step-result)))
    (define leased (hash-ref (rt-l2-scratch rt) 'v2-sticky-def-worker-tags '()))
    (define (tags ab)
      (remove-duplicates
       (append* (for/list ([cmd (in-list cmds)] #:when (= (fairplay-unit-cmd-ability-id cmd) ab))
                  (fairplay-unit-cmd-unit-tags cmd)))))
    (list f leased (tags 23) (tags 1343))))

(for ([side '(1.0 -1.0)])
  (test-case (format "Keep mining for a second Ling pair under a worker rush, side ~a" side)
    (define rows (pool-defense side))
    (define first-pull (second (first rows)))
    (check-equal? (length first-pull) 14)
    (check-equal? (sort (third (first rows)) <) (sort first-pull <))
    (check-equal? (fourth (first rows)) '(400))
    (for ([row rows] #:when (< (first row) 260))
      (check-equal? (sort (second row) <) (sort first-pull <))
      (for ([id (third row)]) (check-not-false (member id first-pull))))
    (define funded (assoc 260 rows))
    (check-equal? (fourth funded) '(401))
    (check-equal? (length (second funded)) 16)
    (check-equal? (length (second (last rows))) 16)
    (check-equal? (length (third (last rows))) 16)))

(test-case "One available Larva, one free supply, or a funded wave needs no additional miners"
  (for ([rows (list (pool-defense 1.0 #:larvae 1) (pool-defense 1.0 #:cap 17)
                    (pool-defense 1.0 #:bank 100))])
    (check-equal? (length (second (first rows))) 16)
    (check-equal? (length (third (first rows))) 16)))


(test-case "Only price trainable pairs after observed Zerglings and Eggs"
  (define (cost n #:pool [pool 1] #:supply [supply 6] #:larvae [larvae 3] #:mode [mode 'defend-worker-rush])
    (worker-rush-defender-cost 'Zerg mode (hasheq) supply
                               #:ready (hasheq 'spawning-pool pool) #:larvae larvae
                               #:units (hasheq 'zergling n)))
  (check-equal? (map cost '(0 1 2 3 4 5)) '(100 100 50 50 0 0))
  (check-equal? (cost 0 #:pool 0) 0)
  (check-equal? (cost 0 #:supply 0) 0)
  (check-equal? (cost 0 #:larvae 0) 0)
  (check-equal? (cost 0 #:mode 'standard-macro) 0))

(test-case "The last patch yields defenders only during an active breach"
  (define (budget workers #:nearby [nearby 7] #:engaged? [engaged? #t]
                  #:pool? [pool? #f] #:bank [bank 70])
    (call-with-values
     (lambda () (prepool-worker-budget pool? bank workers 4 #:engaged? engaged? #:nearby nearby))
     list))
  (check-equal? (budget 5 #:engaged? #f) '(0 2))
  (check-equal? (budget 5 #:nearby 2) '(0 2))
  (check-equal? (budget 5 #:pool? #t) '(4 0))
  (check-equal? (budget 5 #:bank 200) '(4 0))
  (check-equal? (map budget '(4 5 6)) '((4 0) (4 1) (4 2))))

;; Losing a member of a four-Drone surround should bring a replacement
;; from the mineral line before a general recall can cancel the attack.
(for ([side '(1.0 -1.0)])
  (test-case (format "Drones replace lost defenders during a rush, side ~a" side)
    (define rt (make-live-bot-runtime #:race 'Zerg))
    (define (unit tag type dx dy)
      (hash 'id tag 'type type 'x (+ 40.0 (* side dx)) 'y (+ 40.0 dy)
            'hp 40 'max-hp 40 'z 12.0))
    (define patches
      (for/list ([i (in-range 8)])
        (hash-set (unit (+ i 8000) 'mineral-field -6.0 (- i 3.5)) 'mineral-contents 1500)))
    (define (step frame ids rushers)
      (define obs
        (hash 'frame frame 'race 'Zerg 'enemy-race 'Protoss
              'base-x 40.0 'base-y 40.0 'natural-x 64.0 'natural-y 70.0
              'enemy-x 152.0 'enemy-y 152.0 'minerals 70 'gas 0
              'supply-used (length ids) 'supply-cap 22 'mineral-patches patches
              'ally-buildings (list (hash-set* (unit 200 'hatchery 0.0 0.0)
                                               'hp 1500 'max-hp 1500 'build-progress 1.0))
              'ally-units
              (for/list ([id (in-list ids)])
                (hash-set (unit id 'drone 3.5 (* (- id 100) 0.3))
                          'order-ability-id (if (and (>= id 104) (>= (length ids) 6)) 1183 23)))
              'enemy-units
              (for/list ([i (in-range rushers)])
                (unit (+ 300 i) 'probe 4.0 (* i 0.3)))))
      (define result (step-live-bot-runtime! rt obs #:skip-sexp-roundtrip? #t))
      (define cmds (fairplay-step-result-wire-unit-commands (hash-ref result 'fairplay-step-result)))
      (define leased (hash-ref (rt-l2-scratch rt) 'v2-sticky-def-worker-tags '()))
      (define (tags ab)
        (append* (for/list ([cmd (in-list cmds)] #:when (= (fairplay-unit-cmd-ability-id cmd) ab))
                   (fairplay-unit-cmd-unit-tags cmd))))
      (check-false (for/or ([tag (in-list (tags 3666))]) (memv tag leased)))
      (check-equal? (sort (tags 23) <) (sort leased <))
      (sort leased <))
    (check-equal? (length (step 400 (range 100 116) 15)) 14)
    ;; Drones 104 and 105 mine while the first four fight. Remove
    ;; defenders 103 then 102 so the group needs new members.
    (check-equal? (step 432 (range 100 106) 7) '(100 101 102 103))
    (check-equal? (length (step 464 '(100 101 102 104 105) 7)) 4)
    (check-equal? (step 496 '(100 101 104 105) 7) '(100 101 104 105))
    (check-equal? (step 528 '(100 101 104 105) 0) '())))
