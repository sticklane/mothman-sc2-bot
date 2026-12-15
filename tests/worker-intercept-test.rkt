#lang racket/base
(require rackunit racket/math
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/worker-intercept.rkt"
         "../lib/bot-runtime.rkt" "../lib/fairplay/fairplay-types.rkt")

;; The six contact points and base offsets come from the tracker at loop
;; 2640. The health, build progress and worker positions are test inputs.
(define (defense mode side race)
  (define rt (make-live-bot-runtime #:race race))
  (define-values (worker hall hp)
    (case race
      [(Zerg) (values 'drone 'hatchery 40)]
      [(Terran) (values 'scv 'command-center 45)]
      [(Protoss) (values 'probe 'nexus 40)]))
  (define (x dx) (+ 141.0 (* dx side)))
  (define (point id type dx dy hp)
    (hash 'id id 'type type 'x (x dx) 'y (+ 137.0 dy) 'hp hp 'max-hp hp))
  (define patches
    (for/list ([i (in-range 8)])
      (hash-set* (point (+ 8000 i) 'mineral-field -6.0 (- i 3.5) 900)
                 'minerals 1500 'mineral-contents 1500)))
  (define issued? #f)
  (for ([f (in-range 2580 2692 4)])
    (define miners
      (for/list ([i (in-range 16)])
        (hash-set (point (+ 100 i) worker -3.5 (- (* i 0.5) 3.5) hp)
                  'order-ability-id 3666)))
    (define attackers
      (for/list ([i (in-range (if (>= f 2640) 6 0))])
        (define near? (and (eq? mode 'split) (< i 2)))
        (point (+ i 300) 'zergling
               (if near? 4.0 (list-ref '(25.0 27.0 27.0 26.0 25.0 24.0) i))
               (if near? (* 0.5 i) (if (= i 5) 2.0 1.0)) 35)))
    (define obs
      (hash 'frame f 'race race 'enemy-race 'Zerg
            'base-x 141.0 'base-y 137.0 'enemy-x (x 65.0) 'enemy-y 40.0
            'natural-x (x 26.0) 'natural-y 141.0 'map-width 260 'map-height 196
            'minerals 80 'gas 0 'supply-used 16 'supply-cap 22
            'mineral-patches patches
            'ally-buildings (list (hash-set (point 200 hall 0.0 0.0 1500) 'build-progress 1.0)
                                  (hash-set (point 201 hall 26.0 4.0 1250)
                                            'build-progress (if (eq? mode 'complete) 1.0 0.90)))
            'ally-units miners 'enemy-units attackers))
    (define step (hash-ref (step-live-bot-runtime! rt obs) 'fairplay-step-result))
    (define tags (hash-ref (rt-l2-scratch rt) 'v2-sticky-def-worker-tags '()))
    (define cmds (fairplay-step-result-wire-unit-commands step))
    (when (>= f 2640)
      (define split? (eq? mode 'split))
      (check-equal? (length tags) (if split? 4 8))
      (for ([c (in-list cmds)]
            #:when (and (= 23 (fairplay-unit-cmd-ability-id c))
                        (ormap (lambda (id) (memv id tags)) (fairplay-unit-cmd-unit-tags c))))
        (define dx (- (fairplay-unit-cmd-target-x c) (x (if split? 0.0 26.0))))
        (define dy (- (fairplay-unit-cmd-target-y c) (if split? 137.0 141.0)))
        (check-true (< (+ (sqr dx) (sqr dy)) (if split? 36 9)) (format "~a ~a ~a" f dx dy))
        (when (and (= f 2640)
                   (equal? (sort (fairplay-unit-cmd-unit-tags c) <) (sort tags <)))
          (set! issued? #t)))))
  (check-true issued? "Send the worker group on the first observed contact"))

(for* ([race '(Zerg Terran Protoss)] [side '(-1 1)] [mode '(finishing complete split)])
  (test-case (format "~a worker defense on side ~a, ~a" race side mode)
    (defense mode side race)))

(test-case "An unfinished base needs real melee contact before pulling distant miners"
  (define main (hash 'id 1 'type 'hatchery 'x 42.0 'y 42.0 'build-progress 1.0))
  (define nat (hash-set* main 'id 2 'x 68.0 'build-progress 0.92))
  (define ling (hash 'id 3 'type 'zergling 'x 71.0 'y 42.0 'hp 35))
  (define other (hash-set* ling 'id 4 'y 43.0))
  (define (pull a b #:base [base nat] #:danger? [danger? #f])
    (define es (list a b))
    (define fp (build-frame-perception 2640 '() (list main base) es '()))
    (worker-defense-enemies fp es '() (lambda (u) #f) (lambda (x y) danger?)))
  (check-equal? (length (pull ling other)) 2)
  (for ([unfit (in-list (list (hash-set other 'x 76.0)
                               (hash-set other 'type 'reaper)
                               (hash-set other 'type 'drone)
                               (hash-set other 'is-hallucination #t)
                               (hash-set other 'display-type 2)))])
    (check-equal? (pull ling unfit) '()))
  (check-equal? (pull ling other #:danger? #t) '())
  (check-equal? (pull ling other #:base (hash-set nat 'build-progress 0.40)) '())
  (check-equal? (pull ling other #:base (hash-set nat 'flying? #t)) '()))
