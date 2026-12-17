#lang racket/base
(require racket/list rackunit
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/fairplay/human-attention-controller.rkt")

;; Synthetic observations in the low-health jump drill. Only an observed
;; Yamato order distinguishes the channel from a dropped request.
(define (simulate confirmed?)
  (define rt (make-live-bot-runtime #:race 'Terran))
  (define (unit tag type x y hp)
    (hash 'id tag 'tag tag 'type type 'x (exact->inexact x) 'y (exact->inexact y)
          'hp hp 'max-hp hp 'build-progress 1.0 'buffs '()))
  (define obs
    (hash 'race 'Terran 'enemy-race 'Protoss 'minerals 0 'gas 0
          'supply-used 24 'supply-cap 50 'mineral-harvesters 0
          'base-x 142.5 'base-y 33.5 'natural-x 115.0 'natural-y 40.0
          'enemy-x 32.0 'enemy-y 139.0 'upgrades '(76)
          'ally-buildings (list (unit 1 'command-center 142 33 1500)
                                (unit 2 'fusion-core 135 32 750))
          'expansion-pads '((142.5 . 33.5) (115.0 . 40.0))))
  (define wave (for/list ([i (in-range 8)]) (unit (+ 400 i) 'stalker 82 (+ 84 i) 80)))
  (define (step t allies enemies)
    (define result
      (step-live-bot-runtime! rt (hash-set* obs 'frame t 'ally-units allies 'enemy-units enemies)))
    (for/list ([cmd (in-list (fairplay-step-result-wire-unit-commands
                              (hash-ref result 'fairplay-step-result)))]
               #:when (member 245 (fairplay-unit-cmd-unit-tags cmd)))
      (list t (fairplay-unit-cmd-ability-id cmd))))
  (step 5500 '() '())
  ;; Hold the simulated camera over the fight to isolate cooldown handling.
  (append*
   (for/list ([t (in-range 5520 5584 4)])
     (reset-human-attention-controller! (rt-attention-controller rt) #:initial-cam-x 80.0 #:initial-cam-y 88.0)
     (define active? (and confirmed? (< 5520 t 5568)))
     (define bc (hash-set* (unit 245 'battlecruiser 75 88 550)
                           'hp (if (>= t 5580) 100 550) 'flying? #t
                           'order-ability-id (if active? 401 0)
                           'orders (if active? (list (hash 'ability-id 401)) '())))
     (step t (list bc) wave))))

(test-case "Observed Yamato prevents repeat casts that block an emergency jump"
  (define commands (simulate #t))
  (check-equal? (filter (lambda (cmd) (= 401 (cadr cmd))) commands) '((5520 401)))
  (check-not-false (member '(5580 2358) commands)))
(test-case "A dropped request may retry after the channel guard"
  (define commands (simulate #f))
  (check-not-false (member '(5572 401) commands)))
