#lang racket/base

;; Loop 96B Regression Suite: Canonical Expansion Base & Town Hall Counting
;; Verifies across `tools/score-replay-batch.rkt`, `lib/opponent-world-model.rkt`,
;; and `lib/bot-runtime.rkt` that only canonically placed, grounded Town Halls on
;; distinct resource/expansion clusters count as active or confirmed bases.

(require rackunit
         rackunit/text-ui
         racket/list
         "../tools/score-replay-batch.rkt"
         "../lib/opponent-world-model.rkt"
         "../lib/bot-runtime.rkt")

(define (make-mineral-arc cx cy)
  ;; 8 mineral fields in a realistic ~6.5t arc around canonical pad center (cx, cy)
  (list (cons (- cx 6.5) (- cy 2.0))
        (cons (- cx 6.5) (- cy 0.5))
        (cons (- cx 6.5) (+ cy 1.0))
        (cons (- cx 6.5) (+ cy 2.5))
        (cons (- cx 5.0) (+ cy 4.5))
        (cons (- cx 3.5) (+ cy 5.5))
        (cons (- cx 2.0) (+ cy 6.0))
        (cons (- cx 0.5) (+ cy 6.5))))

(define main-minerals (make-mineral-arc 32.5 32.5))
(define nat-minerals (make-mineral-arc 56.5 36.5))
(define third-minerals (make-mineral-arc 36.5 64.5))
;; 2-patch mineral wall (must NOT form a canonical base cluster)
(define wall-minerals (list (cons 48.0 48.0) (cons 49.5 48.0)))

(define all-minerals (append main-minerals nat-minerals third-minerals wall-minerals))

(define l96b-suite
  (test-suite
   "Loop 96B Canonical Base Counting"
   (test-case "Scorer clusters >=4-patch mineral arcs and rejects off-pad Town Halls"
  (define clusters (cluster-mineral-fields all-minerals))
  (check-equal? (length clusters) 3 "8-patch arcs form 3 clusters; 2-patch wall is excluded")

  (define c-main (match-th-canonical-cluster 32.5 32.5 clusters))
  (define c-nat (match-th-canonical-cluster 56.5 36.5 clusters))
  (define c-third (match-th-canonical-cluster 36.5 64.5 clusters))
  (check-not-false c-main)
  (check-not-false c-nat)
  (check-not-false c-third)
  (check-equal? (length (remove-duplicates (list c-main c-nat c-third))) 3)

  ;; Mid-map creep/Nydus forward Hatcheries far from minerals -> #f
  (check-false (match-th-canonical-cluster 96.0 106.0 clusters))
  (check-false (match-th-canonical-cluster 88.0 94.0 clusters))
     ;; Back-corner in-base macro Hatchery >8t from minerals -> #f
     (check-false (match-th-canonical-cluster 41.5 23.5 clusters))
     ;; Non-canonically placed Hatchery right beside unoccupied 3rd mineral arc
     ;; (within 4.0t of nearest patch & <=9.5t of centroid, but >9.2t from far end of arc!) -> #f
     (check-false (match-th-canonical-cluster 30.5 58.5 clusters))
     ;; Mineral wall -> #f
     (check-false (match-th-canonical-cluster 48.5 51.0 clusters)))

;; 2. Opponent World Model (`confirmed-bases`) ignores macro/mid-map/flying Town Halls
(test-case "OWM confirmed-bases counts distinct canonical pads and ignores macro/mid-map Hatcheries"
  (define owm (make-opponent-world-model 'Zerg))
  (define pads
    (list (cons 32.5 32.5)
          (cons 56.5 36.5)
          (cons 36.5 64.5)
          (cons 160.0 160.0)
          (cons 136.0 156.0)
          (cons 156.0 128.0)
          (cons 128.0 128.0)))
  (define enemy-bldgs-flood
    (list
     ;; 2 genuine canonical bases: Main (160, 160) + Natural (136, 156)
     (hash 'id 1001 'type 'hive 'x 160.0 'y 160.0 'hp 2500 'build-progress 1.0)
     (hash 'id 1002 'type 'hatchery 'x 136.0 'y 156.0 'hp 1500 'build-progress 1.0)
     ;; 5 in-base macro Hatcheries around Main & Natural
     (hash 'id 1003 'type 'hatchery 'x 153.0 'y 160.0 'hp 1500 'build-progress 1.0)
     (hash 'id 1004 'type 'hatchery 'x 160.0 'y 152.0 'hp 1500 'build-progress 1.0)
     (hash 'id 1005 'type 'hatchery 'x 151.0 'y 153.0 'hp 1500 'build-progress 1.0)
     (hash 'id 1006 'type 'hatchery 'x 141.0 'y 156.0 'hp 1500 'build-progress 1.0)
     (hash 'id 1007 'type 'hatchery 'x 131.0 'y 151.0 'hp 1500 'build-progress 1.0)
     ;; 5 mid-map non-canonical Hatcheries
     (hash 'id 1008 'type 'hatchery 'x 96.0 'y 106.0 'hp 1500 'build-progress 1.0)
     (hash 'id 1009 'type 'hatchery 'x 88.0 'y 94.0 'hp 1500 'build-progress 1.0)
     (hash 'id 1010 'type 'hatchery 'x 104.0 'y 107.0 'hp 1500 'build-progress 1.0)
     (hash 'id 1011 'type 'hatchery 'x 93.0 'y 66.0 'hp 1500 'build-progress 1.0)
     (hash 'id 1012 'type 'hatchery 'x 112.0 'y 90.0 'hp 1500 'build-progress 1.0)))
  (define sum2
    (step-opponent-world-model!
     owm
     (hash 'frame 9000
           'base-x 32.5 'base-y 32.5
           'natural-x 56.5 'natural-y 36.5
           'enemy-x 160.0 'enemy-y 160.0
           'enemy-exp-x 136.0 'enemy-exp-y 156.0
           'enemy-third-x 156.0 'enemy-third-y 128.0
           'enemy-fourth-x 128.0 'enemy-fourth-y 128.0
           'expansion-pads pads
           'ally-units '()
           'enemy-units '()
           'enemy-buildings enemy-bldgs-flood)))
  (check-equal? (opponent-world-summary-confirmed-bases sum2) 2
                "12 enemy Hatcheries across 2 canonical pads + mid-map must count as 2 bases")

  ;; Adding a genuine 3rd canonical expansion at (156, 128) increments confirmed-bases to 3
  (define sum3
    (step-opponent-world-model!
     owm
     (hash 'frame 9200
           'base-x 32.5 'base-y 32.5
           'natural-x 56.5 'natural-y 36.5
           'enemy-x 160.0 'enemy-y 160.0
           'enemy-exp-x 136.0 'enemy-exp-y 156.0
           'enemy-third-x 156.0 'enemy-third-y 128.0
           'enemy-fourth-x 128.0 'enemy-fourth-y 128.0
           'expansion-pads pads
           'ally-units '()
           'enemy-units '()
           'enemy-buildings (cons (hash 'id 1013 'type 'hatchery 'x 156.0 'y 128.0 'hp 1500 'build-progress 1.0)
                                  enemy-bldgs-flood))))
  (check-equal? (opponent-world-summary-confirmed-bases sum3) 3
                "Genuine 3rd pad Hatchery increments confirmed-bases to 3"))

;; 3. Bot Runtime enemy TH estimation + Terran in-main CC#2 / flying CC / landed CC lifecycle
(test-case "Bot runtime vis-enemy-ths and Terran in-main -> flying -> landed CC active-bases"
  (define pads
    (list (cons 56.5 36.5)
          (cons 36.5 64.5)
          (cons 160.0 160.0)
          (cons 136.0 156.0)))
  (define rt (make-live-bot-runtime #:race 'Terran))

  ;; 3a. Enemy force/worker estimator does not hallucinate 120 workers from 10 macro/mid-map Hatcheries
  (define obs-enemy-macro
    (hash 'frame 6000
          'base-x 32.5 'base-y 32.5
          'natural-x 56.5 'natural-y 36.5
          'enemy-x 160.0 'enemy-y 160.0
          'enemy-natural-x 136.0 'enemy-natural-y 156.0
          'expansion-pads pads
          'enemy-units '()
          'enemy-buildings
          (list (hash 'id 201 'type 'hatchery 'x 160.0 'y 160.0)
                (hash 'id 202 'type 'hatchery 'x 136.0 'y 156.0)
                (hash 'id 203 'type 'hatchery 'x 154.0 'y 158.0)
                (hash 'id 204 'type 'hatchery 'x 158.0 'y 151.0)
                (hash 'id 205 'type 'hatchery 'x 96.0 'y 106.0)
                (hash 'id 206 'type 'hatchery 'x 88.0 'y 94.0)
                (hash 'id 207 'type 'command-center-flying 'x 136.0 'y 128.0))))
  (define-values (_vsup _esup est-eworkers vis-eths)
    (l1b-enemy-army-supply-and-workers obs-enemy-macro rt 6000))
  (check-equal? vis-eths 2 "Only the 2 canonically placed grounded enemy THs count")
  (check-equal? est-eworkers 24 "Estimated enemy workers stays 2*12=24, not 7*12=84")

  ;; 3b. Terran with Orbital in Main + high-ground CC#2 in Main (while Natural is Cannon-camped)
  (define obs-inmain-cc2
    (hash 'frame 3200
          'race 'Terran
          'minerals 200 'gas 100
          'supply-used 28 'supply-cap 39 'supply-left 11
          'mineral-harvesters 18 'vespene-harvesters 3
          'base-x 32.5 'base-y 32.5
          'natural-x 56.5 'natural-y 36.5
          'third-x 36.5 'third-y 64.5
          'enemy-x 160.0 'enemy-y 160.0
          'expansion-pads pads
          'ally-units '()
          'ally-buildings
          (list (hash 'id 1 'type 'orbital-command 'x 32.5 'y 32.5 'hp 1500 'build-progress 1.0)
                (hash 'id 2 'type 'command-center 'x 39.5 'y 35.5 'hp 1500 'build-progress 1.0)
                (hash 'id 3 'type 'barracks 'x 37.0 'y 29.0 'hp 1000 'build-progress 1.0))
          'enemy-units '()
          'enemy-buildings
          (list (hash 'id 901 'type 'photon-cannon 'x 55.0 'y 36.0 'hp 300 'build-progress 1.0))))
  (check-equal? (count-canonical-townhalls obs-inmain-cc2 (hash-ref obs-inmain-cc2 'ally-buildings)) 1)
  (check-equal? (obs-canonical-townhall-coords obs-inmain-cc2 (hash-ref obs-inmain-cc2 'ally-buildings))
                (list (cons 32.5 32.5)))
  (step-live-bot-runtime! rt obs-inmain-cc2)
  (check-equal? (hash-ref (live-bot-runtime-last-telemetry rt) 'active-bases #f) 1
                "In-main CC#2 must keep active-bases = 1 until landed on an expansion pad")

  ;; 3c. Flying CC#2 en route to Natural still keeps active-bases = 1
  (define obs-flying-cc2
    (hash-set obs-inmain-cc2 'ally-buildings
              (list (hash 'id 1 'type 'orbital-command 'x 32.5 'y 32.5 'hp 1500 'build-progress 1.0)
                    (hash 'id 2 'type 'command-center-flying 'x 48.0 'y 36.0 'hp 1500 'build-progress 1.0 'flying? #t)
                    (hash 'id 3 'type 'barracks 'x 37.0 'y 29.0 'hp 1000 'build-progress 1.0))))
  (check-equal? (count-canonical-townhalls obs-flying-cc2 (hash-ref obs-flying-cc2 'ally-buildings)) 1)

  ;; 3d. Once CC#2 lands on Natural (56.5, 36.5), active-bases becomes 2
  (define obs-landed-cc2
    (hash-set (hash-set obs-inmain-cc2 'frame 3600) 'ally-buildings
              (list (hash 'id 1 'type 'orbital-command 'x 32.5 'y 32.5 'hp 1500 'build-progress 1.0)
                    (hash 'id 2 'type 'command-center 'x 56.5 'y 36.5 'hp 1500 'build-progress 1.0)
                    (hash 'id 3 'type 'barracks 'x 37.0 'y 29.0 'hp 1000 'build-progress 1.0))))
  (check-equal? (count-canonical-townhalls obs-landed-cc2 (hash-ref obs-landed-cc2 'ally-buildings)) 2)
  (step-live-bot-runtime! rt obs-landed-cc2)
  (check-equal? (hash-ref (live-bot-runtime-last-telemetry rt) 'active-bases #f) 2
                "Landed Natural CC#2 increments active-bases to 2")

  ;; 3e. Synthetic coordless unit-test hashes remain backward-compatible
  (check-equal? (count-canonical-townhalls (hash) (list (hash 'type 'nexus) (hash 'type 'nexus))) 2))))

(unless (zero? (run-tests l96b-suite))
  (error 'l96b-canonical-base-counting-test "test suite failed"))
(printf "l96b-canonical-base-counting-test: ALL ASSERTIONS PASSED\n")
