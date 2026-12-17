#lang racket/base
(require rackunit
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt")

;; The defenders win the first exchange, but the remaining attackers are still
;; striking the mineral line. Their orders are hidden from our player.
(define (cleanup race side rush? remaining)
  (define rt (make-live-bot-runtime #:race race))
  (define-values (worker hall hp shield)
    (case race
      [(Protoss) (values 'probe 'nexus 20 20)]
      [(Zerg) (values 'drone 'hatchery 40 0)]
      [(Terran) (values 'scv 'command-center 45 0)]))
  (define (x dx) (+ 40.0 (* side dx)))
  (define patches
    (for/list ([i (in-range 8)])
      (hash 'id (+ 8000 i) 'type 'mineral-field 'x (x -6.0) 'y (+ 36.5 i)
            'minerals 1500 'mineral-contents 1500)))
  (define engaged '())
  (define recalled '())
  (define opening? #f)
  (for ([f (in-range 300 504 4)])
    (define wave? (and rush? (< f 360)))
    (define contact? (and rush? (<= 360 f 432)))
    (define leaving? (and rush? (> f 432)))
    (define miners
      (for/list ([i (in-range (if wave? 16 6))])
        (define hits (if (and rush? (< i 2) (>= f 360))
                         (min 4 (add1 (quotient (- f 360) 24))) 0))
        (define lost (* 5 hits))
        (define chasing? (and leaving? (memv (+ 100 i) engaged)))
        (hash 'id (+ 100 i) 'type worker 'x (x (if chasing? 6.0 -3.5)) 'y (+ 38.5 (* i 0.5))
              'hp (- (+ hp shield) lost) 'max-hp (+ hp shield)
              'hull-hp (- hp (max 0 (- lost shield))) 'shield (max 0 (- shield lost))
              'order-ability-id (cond [(= f 300) 3666] [(or wave? chasing?) 23] [else 0]))))
    (define attackers
      (for/list ([i (in-range (if wave? 15 remaining))])
        (hash 'id (+ 300 i) 'type 'probe 'x (x (if leaving? 15.0 -4.2))
              'y (+ 38.5 (* i 0.5)) 'hp 40 'hull-hp 20 'max-hp 40 'shield 20)))
    (define obs
      (hash 'frame f 'race race 'enemy-race 'Protoss
            'base-x 40.0 'base-y 40.0 'enemy-x (x 35.0) 'enemy-y 140.0
            'natural-x (x 20.0) 'natural-y 40.0
            'minerals 40 'gas 0 'supply-used (length miners) 'supply-cap 23
            'mineral-patches patches
            'ally-buildings (list (hash 'id 200 'type hall 'x 40.0 'y 40.0 'build-progress 1.0))
            'ally-units miners 'enemy-units attackers))
    (define step (hash-ref (step-live-bot-runtime! rt obs) 'fairplay-step-result))
    (define tags (hash-ref (rt-l2-scratch rt) 'v2-sticky-def-worker-tags '()))
    (when (and wave? (>= (length tags) 8)) (set! opening? #t))
    (when contact?
      (check-true (< 0 (length tags) (length miners)) "Fight while keeping miners available"))
    (unless (or wave? contact?)
      (check-equal? tags '() "No pursuit or pull for idle visitors"))
    (for ([cmd (in-list (fairplay-step-result-wire-unit-commands step))])
      (define ids (fairplay-unit-cmd-unit-tags cmd))
      (case (fairplay-unit-cmd-ability-id cmd)
        [(23)
         (when (ormap (lambda (id) (<= 100 id 115)) ids)
           (check-true (or wave? contact?))
           (when contact?
             (check-true (<= (length ids) (* 2 remaining)))
             (set! engaged ids)))]
        [(3666)
         (when leaving? (set! recalled (append ids recalled)))])))
  (check-equal? opening? rush?)
  (check-equal? (pair? engaged) rush?)
  (for ([id (in-list engaged)])
    (check-not-false (memv id recalled) "Cancel pursuit with a gather order")))

(for* ([race '(Terran Protoss Zerg)] [side '(1 -1)] [rush? '(#t #f)] [remaining '(1 2)])
  (test-case (format "~a workers at the mineral line, side ~a, rush ~a, remaining ~a"
                     race side rush? remaining)
    (cleanup race side rush? remaining)))
