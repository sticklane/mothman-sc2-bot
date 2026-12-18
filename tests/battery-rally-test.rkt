#lang racket/base
(require rackunit racket/list racket/math
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/battery-rally.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/tactics/tactics-engine.rkt"
         "../lib/tactics/squad-registry.rkt")

(define (unit id sym x y)
  (hasheq 'id id 'tag id 'type sym 'unit-type sym 'x x 'y y 'z 12.0
          'hp 100.0 'max-hp 100.0 'shield 50.0 'energy 0.0
          'weapon-cooldown 0.0 'build-progress 1.0))
(define natural '(68.5 . 42.5))
(define main (unit 1 'nexus 42.5 46.5))
(define nat (unit 2 'nexus (car natural) (cdr natural)))
(define battery (hash-set* (unit 3 'shield-battery 66.0 49.0) 'powered? #t 'energy 100))
(define core (for/list ([i (in-range 3)]) (unit (+ 10 i) 'immortal (+ 69.0 i) 51.0)))
(define escorts (for/list ([i (in-range 5)]) (unit (+ 20 i) 'stalker (+ 66.0 i) 53.0)))
(define (marines n x y)
  (for/list ([i (in-range n)])
    (unit (+ 100 i) 'marine (+ x (modulo i 6)) (+ y (quotient i 6)))))
(define wave (marines 36 81.0 55.0))
(define (scene #:bat [bat battery] #:natural [base nat] #:foes [foes wave]
               #:friends [friends (append core escorts)] #:frame [frame 11000] #:walk [walk #f])
  (build-frame-perception frame friends (list main base bat) foes '()
                          #:map-grids (hasheq 'pathing-ref walk)
                          #:supply-used 90 #:supply-cap 120 #:race 'Protoss))
(define (post fp)
  (battery-rally fp natural (fp-grid-query-radius (frame-perception-ally-all-grid fp) 68.5 42.5 18.0)))
(define (under-cover? x y)
  (and x y (<= (+ (sqr (- x 66.0)) (sqr (- y 49.0))) (sqr 5.0))))

(test-case "A rally needs a working battery, a completed base, a clear approach and an accessible landing"
  (define p (post (scene)))
  (check-true (under-cover? (car p) (cdr p)))
  (for ([bat (list (hash-set battery 'energy 0) (hash-set battery 'powered? #f)
                   (hash-set battery 'build-progress 0.95))])
    (check-false (post (scene #:bat bat))))
  (check-false (post (scene #:natural (hash-set nat 'build-progress 0.4))))
  (check-false (post (scene #:walk (lambda (_x _y) 0))))
  (check-false (post (scene #:foes (cons (unit 500 'marine 44.0 45.0) wave))))
  (check-false (post (scene #:foes (marines 36 69.0 51.0))))
  (check-false (post (scene #:friends escorts)))
  (check-false (battery-line-outnumbered? (scene #:foes (marines 6 81.0 55.0)) natural))
  (check-true (battery-line-outnumbered? (scene) natural)))

(define (step eng fp focus?)
  (define reg (tactics-engine-state-registry eng))
  (for ([u (in-list (append core escorts))])
    (hash-set! (squad-registry-tag-owner reg) (hash-ref u 'id) 'home-defense))
  (define budget
    (make-default-fairplay-tactical-budget
     #:frame (frame-perception-frame fp) #:cam-x (if focus? 68.0 1.0) #:cam-y 50.0
     #:camera-fixated? focus? #:focused-squad-id 'home-defense
     #:max-onscreen-batches 4 #:max-offscreen-batches 2))
  (define intent
    (make-default-macro-tactical-intent #:posture 'macro #:harass-enabled? #f
                                        #:defend-bases-xy (list '(42.5 . 46.5) natural)
                                        #:primary-objective-xy '(141.5 . 137.5)))
  (define out (step-tactics-engine! eng fp #f intent budget #f))
  (for/list ([b (in-list (tactics-step-result-command-batches out))]
             #:when (member 10 (tactical-command-batch-unit-tags b)))
    (list (tactical-command-batch-kind b) (tactical-command-batch-target-x b)
          (tactical-command-batch-target-y b))))

(for ([focus? '(#t #f)])
  (test-case (format "Hold the battery line without chasing individual targets, focused ~a" focus?)
    (define eng (make-tactics-engine-state))
    (define orders (step eng (scene) focus?))
    (check-true (pair? orders))
    (for ([o orders])
      (check-equal? (car o) 'batch-move)
      (check-true (under-cover? (cadr o) (caddr o))))
    (define contact (step eng (scene #:foes (marines 5 71.0 51.0) #:frame 11048) focus?))
    (check-not-false (for/or ([o contact]) (memq (car o) '(batch-attack-unit batch-attack-pos))))))

(test-case "A second wave displaces a cached rally without extending the hold"
  (define eng (make-tactics-engine-state))
  (define reg (tactics-engine-state-registry eng))
  (define memo (squad-registry-visited-sweep-pads reg))
  (define key '(inner-regroup-parity-hold . home-defense))
  (define old (cons 85.0 55.0))
  (hash-set! memo key (vector 10900 11100 old))
  (define fp (scene #:foes (marines 65 85.0 55.0)))
  (step eng fp #f)
  (define latch (hash-ref memo key))
  (check-equal? (vector-ref latch 0) 10900)
  (check-equal? (vector-ref latch 1) 11100)
  (define new (vector-ref latch 2))
  (check-false (fp-active-enemy-combat-within? fp (car new) (cdr new) 14.0)))

(test-case "An Immortal at the battery stops pursuing and can still shoot"
  (define p (post (scene)))
  (define ready (unit 10 'immortal (car p) (cdr p)))
  (define orders (step (make-tactics-engine-state)
                       (scene #:friends (cons ready (append (cdr core) escorts))) #t))
  (check-equal? (map car orders) '(batch-hold)))

(test-case "A battery step respects blocked ground and flankers"
  (define wave (marines 6 76.0 43.0))
  (define (step fp)
    (define enemies (fp-grid-query-radius (frame-perception-enemy-all-grid fp) 76.0 49.0 12.0))
    (battery-kite-waypoint fp enemies 76.0 49.0 76.0 51.2 2.2))
  (check-not-false (step (scene #:foes wave)))
  (check-false (step (scene #:foes wave #:walk (lambda (_x _y) 0))))
  (check-false (step (scene #:foes (cons (unit 555 'marine 72.0 49.0) wave))))
  (check-false (step (scene #:foes (take wave 2)))))
