#lang racket/base

;; =============================================================================
;; `tests/squad-micro-test.rkt`
;; Wave 63 Phase 2 Lane `W63-P1-3` Unit Tests for `lib/tactics/squad-micro.rkt`:
;;   1. `#5188634` 45m Winning-Tie Convoy-Pace & `bio-tank-sync-vec` Bypass
;;      (43-unit Terran Bio+Tank at f=54000 vs 0 enemy mobile army + 2 OCs + 3 Turrets)
;;   2. Explicit `zero-army-endgame-cleanup?` bypass and midgame/intact-army guards
;; =============================================================================

(require rackunit
         rackunit/text-ui
         racket/flonum
         racket/list
         racket/math
         "../lib/perception/frame-perception.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/tactics/combat-sim.rkt"
         "../lib/tactics/squad-registry.rkt"
         "../lib/tactics/squad-abilities.rkt"
         "../lib/tactics/squad-micro.rkt"
         "../lib/tactics/order-ledger.rkt")

(define (mk-unit id sym x y
                 #:hp [hp #f]
                 #:shield [sh #f]
                 #:energy [en 0.0]
                 #:z [z 8.0]
                 #:cd [cd 0.0]
                 #:flying? [fly? #f])
  (define p (lookup-sim-unit-profile sym))
  (define mhp (sim-unit-profile-max-hp p))
  (define msh (sim-unit-profile-max-shield p))
  (hasheq 'id id
          'tag id
          'type sym
          'unit-type sym
          'x (exact->inexact x)
          'y (exact->inexact y)
          'z (exact->inexact z)
          'hp (exact->inexact (or hp mhp))
          'health (exact->inexact (or hp mhp))
          'max-hp (exact->inexact mhp)
          'shield (exact->inexact (or sh msh))
          'max-shield (exact->inexact msh)
          'energy (exact->inexact en)
          'weapon-cooldown-frames (exact->inexact cd)
          'flying? (or fly? (sim-unit-profile-flying? p))
          'display-type 1
          'build-progress 1.0))

(define (mk-bldg id sym x y #:hp [hp 1500.0] #:sh [sh 0.0] #:z [z 8.0])
  (hasheq 'id id
          'tag id
          'type sym
          'unit-type sym
          'x (exact->inexact x)
          'y (exact->inexact y)
          'z (exact->inexact z)
          'hp (exact->inexact hp)
          'health (exact->inexact hp)
          'max-hp (exact->inexact hp)
          'shield (exact->inexact sh)
          'max-shield (exact->inexact sh)
          'display-type 1
          'build-progress 1.0
          'assigned-harvesters 16
          'ideal-harvesters 16))

(define (d2 x1 y1 x2 y2)
  (sqrt (+ (sqr (- x1 x2)) (sqr (- y1 y2)))))

(define w63-squad-micro-suite
  (test-suite
   "Wave 63 Lane W63-P1-3 Squad Micro Convoy-Pace & Closeout Suite"

   (test-case "W63-P1-3 (#5188634): 43-unit Terran Bio+Tank at f=54000 vs 0 mobile army + 2 OCs + 3 Turrets bypasses bio-tank-sync-vec with 0 back-moves"
     ;; 43-unit ground army: 6 Sieged Tanks @(86, 65) + 25 Marines + 12 Marauders @(94, 70) -> 67 supply >= 60.0
     (define tanks-6
       (for/list ([i (in-range 6)])
         (mk-unit (+ 63001 i) 'siege-tank-sieged (+ 85.0 (* 0.4 i)) (+ 64.5 (* 0.2 i)))))
     (define marines-25
       (for/list ([i (in-range 25)])
         (mk-unit (+ 63101 i) 'marine (+ 92.0 (* 0.25 (modulo i 5))) (+ 68.0 (* 0.35 (quotient i 5))))))
     (define marauders-12
       (for/list ([i (in-range 12)])
         (mk-unit (+ 63201 i) 'marauder (+ 93.5 (* 0.3 (modulo i 4))) (+ 69.0 (* 0.4 (quotient i 4))))))
     (define army-43 (append tanks-6 marines-25 marauders-12))
     (define tags-43 (map (lambda (u) (hash-ref u 'id)) army-43))
     (check-equal? (length army-43) 43)

     (define ally-ths
       (list (mk-bldg 63000 'orbital-command 32.0 32.0)
             (mk-bldg 63999 'orbital-command 54.0 32.0)))
     ;; 0 enemy mobile army, 0 SCVs, only 2 OCs + 3 Missile Turrets alive!
     (define enemy-bldgs
       (list (mk-bldg 63901 'orbital-command 132.0 118.0 #:hp 1500.0)
             (mk-bldg 63902 'orbital-command 148.0 134.0 #:hp 1500.0)
             (mk-bldg 63903 'missile-turret 128.0 116.0 #:hp 250.0)
             (mk-bldg 63904 'missile-turret 134.0 114.0 #:hp 250.0)
             (mk-bldg 63905 'missile-turret 146.0 130.0 #:hp 250.0)))
     (define fp-54k
       (build-frame-perception 54000 army-43 ally-ths '() enemy-bldgs
                               #:supply-used 196 #:supply-cap 200 #:race 'Terran))

     ;; 1. Direct compute-convoy-anchor-paced-target check (even WITHOUT nav-meta!)
     (check-false
      (compute-convoy-anchor-paced-target fp-54k 'main-army 'commit tags-43 132.0 118.0 32.0 32.0)
      "W63-P1-3 (#5188634): f=54000 >=60-sup Bio+Tank vs 0 mobile army + 2 OCs + 3 Turrets bypasses convoy-pace & bio-tank-sync-vec")

     ;; 2. Explicit zero-army-endgame-cleanup? nav-meta bypass (even with stale believed-enemy-army-supply!)
     (check-false
      (compute-convoy-anchor-paced-target
       fp-54k 'main-army 'commit tags-43 132.0 118.0 32.0 32.0
       #:nav-meta (hasheq 'zero-army-endgame-cleanup? #t
                          'believed-enemy-army-supply 18.0))
      "W63-P1-3: Explicit zero-army-endgame-cleanup?=#t bypasses convoy-pace regardless of stale OWM belief")

     ;; 3. Off-screen step-squad-micro! check: direct attack onto OC @(132, 118), ZERO back-moves toward Tanks @(86, 65)!
     (define reg-off (make-squad-registry))
     (for ([t (in-list tags-43)])
       (hash-set! (squad-registry-tag-owner reg-off) t 'main-army))
     (define sq-off (hash-ref (squad-registry-squads reg-off) 'main-army))
     (set-squad-record-state! sq-off 'commit)
     (set-squad-record-state-entered-frame! sq-off 53900)
     (set-squad-record-objective-x! sq-off 132.0)
     (set-squad-record-objective-y! sq-off 118.0)
     (define sv-off (squad-view 'main-army 'commit tags-43 #f 92.0 68.5 67.0 #f))
     (define bs-off
       (step-squad-micro! reg-off (make-squad-ability-state) fp-54k (list sv-off)
                          (make-default-fairplay-tactical-budget
                           #:frame 54000 #:cam-x 32.0 #:cam-y 32.0 #:camera-fixated? #t
                           #:focused-squad-id 'home-defense #:max-onscreen-batches 2 #:max-offscreen-batches 2)
                          (make-order-ledger)))
     (define back-moves-off
       (filter (lambda (b)
                 (and (eq? (tactical-command-batch-kind b) 'batch-move)
                      (< (d2 (tactical-command-batch-target-x b) (tactical-command-batch-target-y b) 86.0 65.0) 15.0)))
               bs-off))
     (check-equal? (length back-moves-off) 0
                   "W63-P1-3 (#5188634): Off-screen closeout emits ZERO back-moves toward sieged Tanks @(86, 65)")
     (define atk-oc-off
       (findf (lambda (b)
                (and (eq? (tactical-command-batch-kind b) 'batch-attack-pos)
                     (< (d2 (tactical-command-batch-target-x b) (tactical-command-batch-target-y b) 132.0 118.0) 5.0)))
              bs-off))
     (check-not-false atk-oc-off
                      "W63-P1-3 (#5188634): Off-screen closeout emits direct batch-attack-pos onto enemy OC @(132, 118)")

     ;; 4. On-screen step-squad-micro! check: Bio advances onto enemy OC @(132, 118), ZERO back-moves toward Tanks @(86, 65)!
     (define reg-on (make-squad-registry))
     (for ([t (in-list tags-43)])
       (hash-set! (squad-registry-tag-owner reg-on) t 'main-army))
     (define sq-on (hash-ref (squad-registry-squads reg-on) 'main-army))
     (set-squad-record-state! sq-on 'commit)
     (set-squad-record-state-entered-frame! sq-on 53900)
     (set-squad-record-objective-x! sq-on 132.0)
     (set-squad-record-objective-y! sq-on 118.0)
     (define bs-on
       (step-squad-micro! reg-on (make-squad-ability-state) fp-54k (list sv-off)
                          (make-default-fairplay-tactical-budget
                           #:frame 54000 #:cam-x 93.0 #:cam-y 69.0 #:camera-fixated? #t
                           #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 1)
                          (make-order-ledger)))
     (define back-moves-on
       (filter (lambda (b)
                 (and (eq? (tactical-command-batch-kind b) 'batch-move)
                      (< (d2 (tactical-command-batch-target-x b) (tactical-command-batch-target-y b) 86.0 65.0) 15.0)))
               bs-on))
     (check-equal? (length back-moves-on) 0
                   "W63-P1-3 (#5188634): On-screen closeout emits ZERO back-moves toward sieged Tanks @(86, 65)"))

   (test-case "W63-P1-3 negative guard: Late-game Bio+Tank vs intact mobile enemy army (>=8 mobile sup) preserves bio-tank-sync-vec"
     (define tanks-6
       (for/list ([i (in-range 6)])
         (mk-unit (+ 63501 i) 'siege-tank 75.0 (+ 78.5 (* 0.5 i)))))
     (define bio-24
       (append (for/list ([i (in-range 16)]) (mk-unit (+ 63511 i) 'marine 93.0 (+ 78.0 (* 0.35 i))))
               (for/list ([i (in-range 8)])  (mk-unit (+ 63541 i) 'marauder 93.5 (+ 78.5 (* 0.4 i))))))
     (define all-u (append tanks-6 bio-24))
     (define all-tags (map (lambda (u) (hash-ref u 'id)) all-u))
     (define ally-ths (list (mk-bldg 63500 'orbital-command 32.0 32.0)))
     ;; Intact enemy mobile army (6 Sieged Tanks + 12 Marines = 30 mobile supply >= 8.0)
     (define enemy-intact
       (append (for/list ([i (in-range 6)]) (mk-unit (+ 63951 i) 'siege-tank-sieged 108.0 (+ 78.5 (* 0.5 i))))
               (for/list ([i (in-range 12)]) (mk-unit (+ 63961 i) 'marine 106.0 (+ 78.0 (* 0.4 i))))))
     (define fp-intact
       (build-frame-perception 54000 all-u ally-ths enemy-intact '()
                               #:supply-used 120 #:supply-cap 200 #:race 'Terran))
     (define pace-vec
       (compute-convoy-anchor-paced-target fp-intact 'main-army 'commit all-tags 108.0 80.0 32.0 32.0))
     (check-not-false pace-vec
                      "W63-P1-3 negative guard: Intact mobile enemy army (>=8 mobile sup) keeps bio-tank-sync-vec active")
     (check-true (<= (abs (- (vector-ref pace-vec 0) 75.0)) 10.5)
                 "W63-P1-3 negative guard: Bio stays tethered <=10.5t of friendly Tank centroid vs intact enemy army"))))

(define fails (run-tests w63-squad-micro-suite))
(if (= fails 0)
    (displayln "squad-micro-test: ALL PASSED")
    (exit 1))
