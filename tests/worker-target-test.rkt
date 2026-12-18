#lang racket/base

(require rackunit
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt")

;; In a mineral-line raid the grenade landed closer to the defenders
;; than the Reaper. Keep the pull size, dodge, then resume fighting.
(define (defend race hazard first? contact?)
  (define rt (make-live-bot-runtime #:race race))
  (define-values (worker hall)
    (case race
      [(Protoss) (values 'probe 'nexus)]
      [(Terran) (values 'scv 'command-center)]
      [(Zerg) (values 'drone 'hatchery)]))
  (define (at id type x y hp)
    (hash 'id id 'type type 'x x 'y y 'hp hp 'max-hp hp 'build-progress 1.0))
  (define miners
    (for/list ([i (in-range 14)])
      (hash-set* (at (+ i 100) worker 36.5 (+ 38.0 (* i 0.3)) 40)
                 'order-ability-id 3666 'order-target-id (+ 800 (modulo i 8)))))
  (define patches
    (for/list ([i (in-range 8)])
      (hash-set (at (+ 800 i) 'mineral-field 34.0 (+ i 36.5) 1500)
                'mineral-contents 1500)))
  (define decoy (if hazard (list (at 301 hazard 35.8 39.5 1)) '()))
  (define raider (at 300 'reaper (if contact? 35.2 33.5) 38.0 60))
  (define attacked? #f)
  (define dodged? #f)
  (for ([frame (in-range 3324 3420 4)])
    (define live? (< frame 3380))
    ;; Replay 5210072 shows 32 loops from KD8 appearance to detonation.
    (define grenade? (and (eq? hazard 'kd8-charge) (< (- frame 3324) 32)))
    (define hazards (if (and (eq? hazard 'kd8-charge) live? (not grenade?)) null decoy))
    (define targets (if live? (cons raider hazards) hazards))
    (define obs
      (hash 'frame frame 'race race 'enemy-race 'Terran
            'base-x 40.0 'base-y 40.0 'enemy-x 130.0 'enemy-y 140.0
            'minerals 40 'gas 0 'supply-used 14 'supply-cap 23
            'mineral-patches patches 'ally-buildings (list (at 200 hall 40.0 40.0 1500))
            'ally-units miners 'enemy-units (if first? (reverse targets) targets)))
    (define step (hash-ref (step-live-bot-runtime! rt obs #:skip-sexp-roundtrip? #t)
                           'fairplay-step-result))
    (define leased (hash-ref (rt-l2-scratch rt) 'v2-sticky-def-worker-tags '()))
    (define commands (fairplay-step-result-wire-unit-commands step))
    (when (and live? (or grenade? (eq? hazard 'disruptor-phased))
               (for/or ([cmd (in-list commands)])
                       (and (= (fairplay-unit-cmd-ability-id cmd) 16)
                            (ormap (lambda (id) (member id leased)) (fairplay-unit-cmd-unit-tags cmd)))))
      (set! dodged? #t))
    (for ([cmd (in-list commands)]
          #:when (= (fairplay-unit-cmd-ability-id cmd) 23))
      (check-true (and live? contact? (not grenade?)) "Only fight after the grenade clears")
      (check-equal? (fairplay-unit-cmd-target-unit-tag cmd) 300)
      (check-true (andmap (lambda (id) (<= 100 id 113)) (fairplay-unit-cmd-unit-tags cmd)))
      (set! attacked? #t))
    (check-equal? (length leased) (if (and live? contact?) 3 0)
                  "Count only the Reaper and release the workers when it leaves"))
  (when (and contact? hazard)
    (check-true dodged? "Dodge a projectile even when it is not a target"))
  (unless (and contact? (eq? hazard 'disruptor-phased))
    (check-equal? attacked? contact? "Only fight a Reaper within melee reach")))

(for* ([race '(Protoss Terran Zerg)] [hazard '(#f kd8-charge disruptor-phased)]
       [first? '(#t #f)] [contact? '(#t #f)])
  (test-case (format "~a mineral line with ~a first ~a, contact ~a" race hazard first? contact?)
    (defend race hazard first? contact?)))
