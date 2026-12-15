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
