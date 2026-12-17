#lang racket/base
(require rackunit racket/list
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         (only-in "../lib/tactics/mineral-line-defense.rkt" harass-defender-count))

;; Exercise the selection, camera and wire path on either side of the base.
;; The defenders stand still so this tests the issued orders, not combat results.
(define (wall dx dy side scenario)
  (define rt (make-live-bot-runtime #:race 'Terran))
  (define (point id type x y hp)
    (hash 'id id 'type type 'x (+ 65.0 (* side x)) 'y (+ 65.0 y)
          'hp hp 'max-hp hp 'z 12.0))
  (define base (hash-set (point 188 'command-center 0.0 0.0 1500) 'build-progress 1.0))
  (define patches
    (for/list ([i (in-range 8)])
      (hash-set* (point (+ 8000 i) 'mineral-field -6.0 (- i 3.5) 900)
                 'minerals 1500 'mineral-contents 1500)))
  (define miners
    (for/list ([i (in-range 15)])
      (hash-set* (point (+ 100 i) 'scv -3.5 (- (* i 0.5) 3.5) 45)
                 'order-ability-id 3666 'order-target-id (+ 8000 (quotient i 2)))))
  (define scout
    (hash-set* (point 213 'probe (- dx 0.9) (+ dy 1.0) 20)
               'shield 20 'display-type (if (eq? scenario 'hidden) 2 1)))
  (define first-attack #f)
  (define peak 0)
  (for ([f (in-range 960 1060 4)])
    (define hit? (and (not (eq? scenario 'scouting)) (>= f (if (eq? scenario 'stale) 964 1000))))
    (define barracks
      (hash-set* (point 222 'barracks dx dy 1000)
                 'build-progress (if (eq? scenario 'complete) 1.0 (/ (- f 937) 1040.0))
                 'in-transit? (eq? scenario 'planned) 'hp (- f 875)))
    (define scv
      (hash-set (point 193 'scv dx (+ dy 1.0) 45) 'hp (if hit? 40 45)))
    (define builder
      (case scenario
        [(bystander) (hash-set scv 'order-ability-id 16)]
        [(other-site) (hash-set* scv 'order-ability-id 319 'build-target 'supply-depot)]
        [else (hash-set* scv 'order-ability-id 321 'build-target 'barracks 'order-target-id 222)]))
    (define obs
      (hash 'frame f 'race 'Terran 'enemy-race 'Protoss
            'base-x 65.0 'base-y 65.0 'enemy-x (+ 65.0 (* side 60.0)) 'enemy-y 130.0
            'natural-x (+ 65.0 (* side 26.0)) 'natural-y 61.0 'map-width 160 'map-height 160
            'minerals 10 'gas 0 'supply-used 16 'supply-cap 23
            'mineral-patches patches
            'ally-buildings (list base barracks) 'ally-units (cons builder miners)
            'enemy-units (if (<= 992 f 1040) (list scout) '())))
    (define step (hash-ref (step-live-bot-runtime! rt obs) 'fairplay-step-result))
    (define tags (hash-ref (rt-l2-scratch rt) 'v2-sticky-def-worker-tags '()))
    (set! peak (max peak (length tags)))
    (when (and (eq? scenario 'contact) (< f 1000)) (check-equal? tags '()))
    (for ([c (in-list (fairplay-step-result-wire-unit-commands step))]
          #:when (= 23 (fairplay-unit-cmd-ability-id c)))
      (define ids (fairplay-unit-cmd-unit-tags c))
      (when (eq? scenario 'contact)
        (check-false (member 193 ids))
        (when (and (not first-attack) (ormap (lambda (i) (<= 100 i 114)) ids))
          (set! first-attack f)
          (check-equal? (length (remove-duplicates ids)) 2)
          (check-equal? (fairplay-unit-cmd-target-unit-tag c) 0)
          (check-= (fairplay-unit-cmd-target-x c) (hash-ref scout 'x) 0.5)
          (check-= (fairplay-unit-cmd-target-y c) (hash-ref scout 'y) 0.5)))))
  (define state (rt-l2-scratch rt))
  (check-equal? (hash-ref state 'v2-sticky-def-worker-tags '()) '())
  (cond
    [(eq? scenario 'contact)
     (check-equal? peak 2)
     (check-true (and first-attack (<= 1000 first-attack 1024)))
     (check-false (hash-has-key? state 'v2-prepool-sur-chase-atk-frame))]
    [else
     (check-true (<= peak 1))
     (check-false (hash-has-key? state 'v2-builder-guard-atk-frame))]))

(for* ([side '(1 -1)] [offset '((16 7) (19 1) (7 16) (10 4))])
  (test-case (format "protect SCV near ~a on side ~a" offset side)
    (wall (car offset) (cadr offset) side 'contact)))
(for ([scenario '(scouting stale hidden complete planned bystander other-site)])
  (test-case (format "no extra worker for ~a" scenario)
    (wall 16 7 1 scenario)))
(test-case "preserve four miners and respect existing reservations"
  (for ([available '(4 5 6 10 10)] [spare '(2 2 2 1 0)] [expected '(0 1 2 1 0)])
    (check-equal? (harass-defender-count #f '() available spare #:builder-contact? #t)
                  expected)))
