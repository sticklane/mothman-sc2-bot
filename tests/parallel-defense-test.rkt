#lang racket/base
(require rackunit racket/list
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/tactics/tactics-engine.rkt"
         "../lib/tactics/squad-registry.rkt")

;; Two simultaneous attacks. The natural gets the camera and the registry
;; assigns the main. Keep both guards in the same squad and inspect the wire.
(define (defend race mode)
  (define rt (make-live-bot-runtime #:race race))
  (define-values (worker hall guard)
    (case race [(Zerg) (values 'drone 'hatchery 'queen)]
          [(Protoss) (values 'probe 'nexus 'stalker)]
          [(Terran) (values 'scv 'command-center 'marine)]))
  (define (at id type x y)
    (hash 'id id 'type type 'x x 'y y 'hp 40 'max-hp 40 'build-progress 1.0))
  (define (both fn)
    (append (fn 0 40.0 -1) (fn 1000 70.0 1)))
  (define miners
    (both (lambda (base x side)
            (for/list ([i (in-range 12)])
              (hash-set* (at (+ base 100 i) worker (+ x (* side 4.0)) (+ 37.25 (* i 0.5)))
                         'order-ability-id 3666 'order-target-id (+ base 800 (modulo i 8)))))))
  (define minerals
    (both (lambda (base x side)
            (for/list ([i (in-range 8)])
              (hash-set (at (+ base 800 i) 'mineral-field (+ x (* side 6.0)) (+ 36.5 i))
                        'mineral-contents 1500)))))
  (define buildings (list (at 1 hall 40.0 40.0) (at 1001 hall 70.0 40.0)))
  (define raiders
    (both (lambda (base x side)
            (for/list ([i (in-range 3)])
              (at (+ base 300 i) 'zergling (+ x (* side 4.9)) (+ 38.25 (* i 0.75)))))))
  (define main-clicks '())
  (define local? #f)
  (for ([frame (in-range 4480 4612 4)])
    (define guard-unit (at 10 guard 40.0 40.0))
    (define main
      (if (or (eq? mode 'busy) (and (eq? mode 'accepted) (pair? main-clicks)))
          (hash-set* guard-unit 'order-ability-id 23 'order-target-tag 300)
          guard-unit))
    (define step
      (step-live-bot-runtime! #:free-camera? #f
       rt (hash 'frame frame 'race race 'enemy-race 'Zerg
                'base-x 40.0 'base-y 40.0 'enemy-x 140.0 'enemy-y 140.0
                'natural-x 70.0 'natural-y 40.0
                'minerals 30 'gas 0 'supply-used 26 'supply-cap 40
                'ally-buildings buildings 'mineral-patches minerals
                'ally-units (list* main (at 1010 guard 70.0 40.0) miners)
                'enemy-units (if (< frame 4536) '() raiders))))
    (when (>= frame 4536)
      (define reg (tactics-engine-state-registry (rt-tactics-engine-state rt)))
      (define result (hash-ref step 'fairplay-step-result))
      (define feedback (fairplay-step-result-feedback result))
      (check-eq? (squad-registry-owner-of reg 10) 'home-defense)
      (check-eq? (squad-registry-owner-of reg 1010) 'home-defense)
      (define cam-x (attention-feedback-cam-x feedback))
      (define half-width (/ (attention-feedback-viewport-w feedback) 2.0))
      (check-true (<= (abs (- cam-x 70.0)) half-width))
      (check-true (> (abs (- cam-x 40.0)) half-width))
      (for ([c (in-list (fairplay-step-result-wire-unit-commands result))]
            #:when (memv (fairplay-unit-cmd-ability-id c) '(16 23 3674)))
        (define tags (fairplay-unit-cmd-unit-tags c))
        (when (memv 10 tags)
          (check-equal? tags '(10))
          (check-equal? (fairplay-unit-cmd-ability-id c) 23)
          (check-= (fairplay-unit-cmd-target-x c) 35.1 1.5)
          (set! main-clicks (cons frame main-clicks)))
        (when (memv 1010 tags)
          (check-true (or (<= 1300 (fairplay-unit-cmd-target-unit-tag c) 1302)
                          (> (fairplay-unit-cmd-target-x c) 65.0)))
          (set! local? #t)))))
  (check-true local?)
  (case mode
    [(busy) (check-equal? main-clicks '())]
    [(accepted) (check-equal? main-clicks '(4536))]
    [(idle)
     (check-equal? (last main-clicks) 4536)
     (define cd (fairplay-profile-minimap-cmd-cd-loops (make-pro-fairplay-profile race)))
     (for ([later (in-list main-clicks)] [earlier (in-list (cdr main-clicks))])
       (check-true (>= (- later earlier) cd)))]))

(for* ([race '(Protoss Terran Zerg)] [mode '(idle busy accepted)])
  (test-case (format "~a guard at the other base is ~a" race mode)
    (defend race mode)))
