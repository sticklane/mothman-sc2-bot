#lang racket/base

(require rackunit
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/combat-sim.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/tactics/order-ledger.rkt"
         "../lib/tactics/tactics-engine.rkt")

;; In replay 5207997 the Lurker kept CloakState 3 throughout the hostile
;; scan. Use a mixed squad close enough to the fight to change its verdict.
(define lurker (hasheq 'type 'lurker-mp-burrowed 'id 10 'x 81.0 'y 99.0
                       'hp 190.0 'max-hp 190.0 'burrowed #t 'cloak 3))
(define escorts
  (for/list ([i (in-range 6)])
    (hasheq 'type 'hydralisk 'id (+ i 1) 'x (+ i 81.0) 'y 100.0 'hp 90.0 'max-hp 90.0)))
(define bio
  (for/list ([i (in-range 22)])
    (hasheq 'type 'marine 'id (+ 100 i) 'x (+ 80.0 (modulo i 4))
            'y (+ 90.0 (quotient i 4)) 'hp 45.0 'max-hp 45.0)))
(define sweep (hasheq 'effect-id 6 'alliance 4 'x 81.0 'y 99.0 'radius 13.0))
(define friendly (hash-set sweep 'alliance 1))
(define (snapshot frame unit effects)
  (build-frame-perception frame (cons unit escorts) '() bio '() #:race 'Zerg #:effects effects))
(define (fight unit . effects)
  (evaluate-perception-engagement (snapshot 15765 unit effects)
                                  '(10 1 2 3 4 5 6) 81.0 95.0
                                  #:ally-upgrades '(seismic-spines) #:enemy-race 'Terran))

(test-case "An active hostile scan exposes a burrowed unit without changing its cloak field"
  (define hidden (fight lurker))
  (define exposed (fight lurker sweep))
  (check-equal? (sim-verdict-recommended-action hidden) 'standoff)
  (check-equal? (sim-verdict-recommended-action exposed) 'retreat)
  (check-equal? exposed (fight (hash-set lurker 'detected? #t)))
  (check-equal? exposed (fight (hash-set lurker 'cloak 2)))
  (check-equal? hidden (fight (hash-set lurker 'cloak 4)))
  (check-equal? hidden (fight lurker friendly))
  (check-equal? hidden (fight lurker (hash-remove sweep 'alliance)))
  (check-equal? hidden (fight lurker (hash-set sweep 'x 67.9)))
  (check-equal? exposed (fight lurker (hash-set* sweep 'x 68.0 'radius 0.0))))

(test-case "A scan affects only the covered targets on the opposite side"
  (define (tags effect x)
    (define fp
      (build-frame-perception 12 (list lurker (hash-set* lurker 'id 11 'x x)) '()
                              (list (hash-set lurker 'id 20)) '() #:effects (list effect)))
    (frame-perception-revealed-tags fp))
  (check-equal? (tags sweep 94.1) #hasheqv((10 . #t)))
  (check-equal? (tags sweep 94.0) #hasheqv((10 . #t) (11 . #t)))
  (check-equal? (tags (hash-set sweep 'radius 4.0) 90.0) #hasheqv((10 . #t)))
  (check-equal? (tags friendly 94.1) #hasheqv((20 . #t)))
  (define (counter unit effects)
    (define fp (build-frame-perception 14 bio '() (list unit) '() #:effects effects))
    (evaluate-perception-engagement fp (map (lambda (m) (hash-ref m 'id)) bio) 81.0 95.0))
  (check-equal? (counter lurker (list friendly)) (counter (hash-set lurker 'cloak 2) '()))
  (check-not-equal? (counter lurker (list friendly)) (counter lurker (list sweep))))

(test-case "A stationary squad sees scan activation and expiry inside its reuse window"
  (define engine (make-tactics-engine-state))
  (define intent (make-default-macro-tactical-intent #:primary-objective-xy '(81.0 . 95.0)))
  (define ledger (make-order-ledger))
  (define (step frame unit effects)
    (define budget (make-default-fairplay-tactical-budget
                    #:frame frame #:cam-x 81.0 #:cam-y 95.0 #:focused-squad-id 'main-army))
    (define result (step-tactics-engine! engine (snapshot frame unit effects) #f intent budget ledger
                                         #:effects effects))
    (for/first ([view (in-list (tactics-step-result-squad-views result))]
                #:when (eq? (squad-view-id view) 'main-army))
      (sim-verdict-trade-ratio (squad-view-verdict view))))
  (define hidden (step 15760 lurker '()))
  (define covered (step 15764 lurker (list sweep)))
  (check-true (< covered hidden))
  (check-equal? (step 15768 lurker '()) hidden)
  (check-equal? (step 15772 (hash-set lurker 'cloak 2) '()) covered))
