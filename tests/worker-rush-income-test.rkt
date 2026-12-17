#lang racket/base
(require rackunit racket/list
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
