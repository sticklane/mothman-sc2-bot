#lang racket/base

(require rackunit
         rackunit/text-ui
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/combat-sim.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/tactics/order-ledger.rkt"
         "../lib/tactics/tactics-engine.rkt")

(define (group kind n base x)
  (define profile (lookup-sim-unit-profile kind))
  (define hp (sim-unit-profile-max-hp profile))
  (define shield (sim-unit-profile-max-shield profile))
  (for/list ([i (in-range n)])
    (hasheq 'id (+ base i) 'tag (+ base i) 'type kind 'unit-type kind
            'hp hp 'max-hp hp 'shield shield 'max-shields shield
            'x x 'y (+ 85.0 (* 0.6 i)) 'z 8.0
            'flying? (sim-unit-profile-flying? profile) 'build-progress 1.0)))

;; Close engagement from the armored air drill, including the ground screen.
(define rays (group 'void-ray 5 10 80.0))
(define (aligned n)
  (for/list ([ray (in-list rays)] [i (in-naturals)])
    (if (< i n) (hash-set ray 'buffs '(void-ray-prismatic-alignment)) ray)))
(define screen (append (group 'corruptor 7 40 85.0) (group 'roach 6 60 85.0)))
(define (trade ours theirs)
  (sim-verdict-trade-ratio (simulate-squad-engagement ours theirs)))

(define alignment-suite
  (test-suite
   "Prismatic Alignment"
   (test-case "Observed Prismatic Alignment scales with active beams and expires cleanly"
     (define before (simulate-squad-engagement rays screen))
     (define partial (trade (aligned 2) screen))
     (define active (simulate-squad-engagement (aligned 5) screen))
     (check-equal? (sim-verdict-recommended-action before) 'retreat)
     (check-true (< (sim-verdict-trade-ratio before) partial (sim-verdict-trade-ratio active)))
     (check-equal? (sim-verdict-recommended-action active) 'commit)
     (check-equal? (simulate-squad-engagement rays screen) before))

   (test-case "Only Armored targets take extra damage, including ground units and our own army"
     (define stalkers (group 'stalker 9 40 85.0))
     (define marines (group 'marine 18 40 85.0))
     (define mutalisks (group 'mutalisk 9 40 85.0))
     (define boosted (aligned 5))
     (check-true (> (trade boosted stalkers) (trade rays stalkers)))
     (check-true (< (trade stalkers boosted) (trade stalkers rays)))
     (for ([light (in-list (list marines mutalisks))])
       (check-equal? (trade boosted light) (trade rays light))))

   (test-case "Both sides contribute observed tags to the tactical cache key"
     (define fp
       (build-frame-perception 100 (aligned 1) '()
                               (list (hasheq 'id 90 'type 'void-ray 'hp 100.0
                                            'x 85.0 'y 85.0 'buff-ids #(122))) '()))
     (check-equal? (sort (frame-perception-prismatic-alignment-tags fp) <) '(10 90))
     (check-true (fp-prismatic-aligned? (hasheq 'buffs '(122))))
     (check-false (fp-prismatic-aligned? (hasheq 'buffs '(stasis)))))

   (test-case "Stationary squad refreshes its verdict on activation and expiry within eight loops"
     (define engine (make-tactics-engine-state))
     (define intent (make-default-macro-tactical-intent #:primary-objective-xy '(85.0 . 86.0)))
     (define ledger (make-order-ledger))
     (define (step frame fleet)
       (define fp (build-frame-perception frame fleet '() screen '()
                                          #:race 'Protoss #:supply-used 20 #:supply-cap 30))
       (define budget (make-default-fairplay-tactical-budget
                       #:frame frame #:cam-x 80.0 #:cam-y 86.0 #:focused-squad-id 'main-army))
       ;; The engine may return an earlier matching view without rewriting the registry.
       ;; Verify the verdict micro actually consumes.
       (define result (step-tactics-engine! engine fp #f intent budget ledger))
       (for/first ([view (in-list (tactics-step-result-squad-views result))]
                   #:when (eq? (squad-view-id view) 'main-army))
         (sim-verdict-trade-ratio (squad-view-verdict view))))
     (define before (step 100 rays))
     (define active (step 104 (aligned 5)))
     (define expired (step 108 rays))
     (check-true (> active before))
     (check-equal? expired before))))

(unless (zero? (run-tests alignment-suite))
  (error 'prismatic-alignment-test "Prismatic Alignment regression"))
