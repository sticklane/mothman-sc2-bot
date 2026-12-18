#lang racket/base

(require rackunit racket/list racket/set
         "../lib/bot-runtime.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/tactics/worker-intercept.rkt")

;; The two players' bases and the first visible SCV position follow the
;; blocked expansion in the X2 trial. Move the workers only after a wire order.
(define (unit id type x y)
  (hash 'id id 'type type 'x x 'y y 'hp 40 'max-hp 40 'display-type 1))
(define hall (hash-set (unit 1 'hatchery 142.5 33.5) 'build-progress 1.0))
(define site (hash-set (unit 2 'command-center 144.5 58.5) 'build-progress 0.13375))
(define builder (unit 3 'scv 146.625 60.625))
(define drone (unit 4 'drone 143.0 32.0))

(test-case "Require a visible SCV inside an unfinished foundation at the natural"
  (define (plan scv building [halls (list hall)])
    (define fp (build-frame-perception 1104 (list drone) halls (list scv) (list building)))
    (natural-builder-plan fp 144.5 58.5))
  (check-equal? (plan builder site) (list (cons builder 2)))
  (define bunker (hash-set site 'type 'bunker))
  (check-equal? (plan builder bunker) '())
  (check-equal? (length (plan (hash-set* builder 'x 145.5 'y 57.5) bunker)) 1)
  (check-equal? (plan (hash-set builder 'type 'probe) site) '())
  (check-equal? (plan (hash-set builder 'display-type 2) site) '())
  (check-equal? (plan builder (hash-set site 'display-type 2)) '())
  (check-equal? (plan builder (hash-set site 'build-progress 1.0)) '())
  (check-equal? (plan (hash-set builder 'x 92.0) (hash-set site 'x 93.5)) '())
  (check-equal? (plan builder site (list hall (unit 6 'hatchery 97.5 63.5))) '()))

(test-case "Respect a covered route and evacuation ownership"
  (define (blocked? enemies evacuating)
    (define fp (build-frame-perception 1104 (list drone) (list hall) (cons builder enemies) (list site)))
    ((builder-charge-check fp #f '() builder evacuating) drone))
  (check-false (blocked? '() (hash)))
  (check-not-false (blocked? (list (unit 7 'marine 144.0 46.0)) (hash)))
  (check-not-false (blocked? '() (hash 4 #t))))

(test-case "Walk into range, focus the SCV, hold observed attacks and release on completion"
  (define rt (make-live-bot-runtime #:race 'Zerg))
  (define orders (make-hasheqv))
  (define (step f completed?)
    (step-live-bot-runtime!
     rt (hash 'frame f 'race 'Zerg 'enemy-race 'Terran 'minerals 25 'gas 0
              'supply-used 16 'supply-cap 22 'base-x 142.5 'base-y 33.5
              'enemy-x 33.5 'enemy-y 138.5 'natural-x 144.5 'natural-y 58.5
              'mineral-patches
              (for/list ([i (in-range 8)])
                (hash-set (unit (+ i 8000) 'mineral-field (+ i 139.0) 27.0) 'mineral-contents 1500))
              'ally-buildings (list hall)
              'ally-units
              (for/list ([i (in-range 16)])
                (define id (+ i 100))
                (define order (hash-ref orders id 0))
                (hash-set* (unit id 'drone (+ 142.0 (* 0.2 i)) (if (zero? order) 31.0 55.0))
                           'order-ability-id order 'order-target-id (if (= order 23) 3 0)
                           'order-target-x 146.625 'order-target-y 60.625))
              'enemy-units (list builder)
              'enemy-buildings (list (if completed? (hash-set site 'build-progress 1.0) site)))))
  (define (leases res) (hash-ref (hash-ref res 'telemetry) 'leased-def-worker-tags))
  (for ([f (in-range 1104 1432 4)])
    (define res (step f #f))
    (define tags (leases res))
    (check-true (<= (length tags) 2))
    (for ([cmd (fairplay-step-result-wire-unit-commands (hash-ref res 'fairplay-step-result))]
          #:when (ormap (lambda (id) (member id tags)) (fairplay-unit-cmd-unit-tags cmd)))
      (define aid (fairplay-unit-cmd-ability-id cmd))
      (when (memv aid '(16 23))
        (for ([id (fairplay-unit-cmd-unit-tags cmd)])
          (check-not-equal? (hash-ref orders id 0) 23)
          (when (= aid 23)
            (check-equal? (hash-ref orders id 0) 16)
            (check-equal? (fairplay-unit-cmd-target-unit-tag cmd) 3))
          (hash-set! orders id aid)))))
  (check-equal? (count (lambda (v) (= v 23)) (hash-values orders)) 2)
  (check-equal? (leases (step 1432 #t)) '()))

(test-case "When scout vision drops, continue only a confirmed, safe approach"
  (define moving (hash-set* drone 'order-ability-id 16 'order-target-x 147.0 'order-target-y 60.0))
  (define (retained w #:enemies [enemies '()] #:active? [active? #t] #:frame [frame 1136])
    (define state (make-hasheq))
    (define (update tick target foes)
      (define fp (build-frame-perception tick (list w) (list hall) foes '()))
      (continue-builder-approach! state fp tick target '(4) active? (lambda (_) #t)
                                  (seteqv) #f '() (hash)))
    (update 1104 builder (list builder))
    (update frame #f enemies))
  (check-equal? (retained moving) '(4))
  (check-equal? (retained drone) '())
  (check-equal? (retained (hash-set moving 'order-target-x 114.0)) '())
  (check-equal? (retained (hash-set moving 'order-ability-id 23)) '())
  ;; Both replays lost scout vision on the ramp before melee contact.
  (define near (hash-set* moving 'x 143.0 'y 57.0))
  (define pursuing (hash-set* drone 'order-ability-id 23 'order-target-id 3))
  (check-equal? (retained near) '(4))
  (check-equal? (retained pursuing) '(4))
  (check-equal? (retained (hash-set pursuing 'order-target-id 8)) '())
  (check-equal? (retained pursuing #:enemies (list (unit 7 'marine 144.0 46.0))) '())
  (check-equal? (retained (hash-set* moving 'x 146.0 'y 60.0)) '())
  (check-equal? (retained moving #:enemies (list builder)) '())
  (check-equal? (retained moving #:enemies (list (unit 7 'marine 144.0 46.0))) '())
  (check-equal? (retained moving #:active? #f) '())
  (check-equal? (retained moving #:frame 1800) '()))
