#lang racket/base

(require rackunit racket/list
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt")

;; Reproduce staggered arrivals in the 13/12 opening. Inject observations
;; independently of commands so a proposed morph cannot count as a Baneling.
(define (unit id type x y)
  (hasheq 'id id 'type type 'x x 'y y 'hp 100 'max-hp 100 'build-progress 1.0))

(define (opening frame #:split? [split? #f] #:breach? [breach? #f])
  (define size (cond [(< frame 3141) 8] [(< frame 3381) 10] [(< frame 3621) 12] [else 14]))
  (define (fighter i)
    (unit (+ 80 i)
          (if (and (>= frame 3824) (< i 4)) 'baneling 'zergling)
          (+ 124.0 (* 0.3 i)) (if (and split? (>= i 6)) 81.0 48.0)))
  (define buildings
    (list (unit 1 'hatchery 124.0 48.0) (unit 2 'spawning-pool 127.0 52.0)
          (unit 3 'baneling-nest 120.0 45.0)
          (hash-set (unit 4 'extractor 131.0 51.0) 'assigned-harvesters 3)))
  (hasheq 'frame frame 'race 'Zerg 'enemy-race 'Zerg
          'minerals (if (< frame 3450) 80 150) 'gas 160 'supply-used 22 'supply-cap 30
          'base-x 124.0 'base-y 48.0 'natural-x 95.0 'natural-y 50.0
          'enemy-x 124.0 'enemy-y 159.0 'enemy-natural-x 95.0 'enemy-natural-y 157.0
          'researched-upgrades (if (> frame 3493) '(metabolic-boost) '())
          'ally-buildings
          (if (< frame 3450) buildings
              (cons (hash-set (unit 7 'hatchery 95.0 50.0) 'build-progress 0.11) buildings))
          'ally-units
          (append (list (unit 5 'overlord 100.0 148.0) (unit 6 'overlord 120.0 45.0))
                  ;; Replaying idle workers every step would spend the command
                  ;; budget reassigning all 15 Drones before the wave can leave.
                  (for/list ([i (in-range 15)])
                    (hash-set* (unit (+ 50 i) 'drone (+ 120.0 (* 0.3 i)) 47.0)
                               'order-ability-id 3666
                               'order-target-tag (if (< i 12) (+ 20 (modulo i 8)) 4)))
                  (build-list size fighter))
          'enemy-buildings (list (unit 11 'hatchery 124.0 159.0) (unit 12 'hatchery 95.0 157.0))
          'enemy-units
          (if breach?
              (for/list ([i (in-range 6)]) (unit (+ 200 i) 'zergling (+ 124.0 (* 0.2 i)) 48.0))
              (list (unit 13 'queen 93.0 152.0) (unit 14 'queen 93.0 151.0)))
          'mineral-patches
          (for/list ([i (in-range 8)])
            (hasheq 'id (+ 20 i) 'type 'mineral-field 'x (+ 120.0 (* 0.8 i)) 'y 43.0 'minerals 1500))))

(define (new-game)
  (make-live-bot-runtime #:race 'Zerg #:cheese-mode? #t #:cheese-profile 'zvz-13-12-ling-bane))

(define (orders rt obs)
  (define result (step-live-bot-runtime! rt obs #:skip-sexp-roundtrip? #t))
  (for/list ([cmd (in-list (fairplay-step-result-wire-unit-commands
                            (hash-ref result 'fairplay-step-result)))]
             #:when (ormap (lambda (tag) (<= 80 tag 93)) (fairplay-unit-cmd-unit-tags cmd)))
    cmd))

(define (forward? cmd)
  (and (memv (fairplay-unit-cmd-ability-id cmd) '(16 23))
       (real? (fairplay-unit-cmd-target-y cmd))
       (> (fairplay-unit-cmd-target-y cmd) 90.0)))

(test-case "Stage the main wave, morph four Banelings, then launch the assembled group"
  (define rt (new-game))
  (define before
    (append* (for/list ([f (in-range 3032 3824 8)]) (orders rt (opening f)))))
  (check-eq? (rt-cheese-phase rt) 'build)
  (check-false (ormap forward? before))
  (check-true (for/or ([cmd (in-list before)])
                (and (= 4121 (fairplay-unit-cmd-ability-id cmd))
                     (= 4 (length (remove-duplicates (fairplay-unit-cmd-unit-tags cmd)))))))
  (define after
    (append* (for/list ([f (in-range 3824 4000 8)]) (orders rt (opening f)))))
  (check-eq? (rt-cheese-phase rt) 'commit)
  (check-true (ormap forward? after))
  ;; A scout or an isolated escort cannot stand in for the whole attack.
  (check-equal?
   (sort (remove-duplicates
          (append-map fairplay-unit-cmd-unit-tags (filter forward? after))) <)
   (range 80 94)))

(test-case "A distant escort cannot release the attack"
  (define rt (new-game))
  (void (orders rt (opening 3840 #:split? #t)))
  (check-eq? (rt-cheese-phase rt) 'build)
  (void (orders rt (opening 3848)))
  (check-eq? (rt-cheese-phase rt) 'commit))

(test-case "A breach still gets a fighting response before any morph"
  (define rt (new-game))
  (define commands
    (append* (for/list ([f (in-range 3504 3640 8)]) (orders rt (opening f #:breach? #t)))))
  (check-true (for/or ([cmd (in-list commands)]) (= 23 (fairplay-unit-cmd-ability-id cmd))))
  (check-false (ormap forward? commands))
  (check-false (for/or ([cmd (in-list commands)]) (= 4121 (fairplay-unit-cmd-ability-id cmd)))))

(test-case "Roaches stay available for a required Ravager, then leave with it"
  (define rt (make-live-bot-runtime #:race 'Zerg #:cheese-mode? #t
                                    #:cheese-profile 'zvt-26d-roach-ravager-bust))
  (define (observe frame)
    (define obs (opening frame))
    (hash-set*
     obs 'enemy-race 'Terran 'supply-used 50 'supply-cap 66
     'enemy-buildings (list (unit 11 'command-center 124.0 159.0))
     'enemy-units '()
     'ally-buildings
     (list (unit 1 'hatchery 124.0 48.0) (unit 2 'spawning-pool 127.0 52.0)
           (unit 3 'roach-warren 120.0 45.0) (unit 4 'extractor 131.0 51.0)
           (unit 7 'hatchery 95.0 50.0))
     'ally-units
     (append (for/list ([i (in-range 26)]) (unit (+ 50 i) 'drone (+ 120.0 (* 0.3 i)) 47.0))
             (for/list ([i (in-range 11)])
               (unit (+ 80 i) (if (and (zero? i) (>= frame 5544)) 'ravager 'roach)
                     (+ 124.0 (* 0.3 i)) 48.0)))))
  (define (run start end)
    (append* (for/list ([f (in-range start end 8)]) (orders rt (observe f)))))
  (check-false (ormap forward? (run 5440 5544)))
  (check-eq? (rt-cheese-phase rt) 'build)
  (check-true (ormap forward? (run 5544 5704)))
  (check-eq? (rt-cheese-phase rt) 'commit))
