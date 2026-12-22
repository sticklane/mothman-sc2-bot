#lang racket/base

;; =============================================================================
;; `tests/pro-spellcaster-micro-test.rkt`
;; Wave 41 Lane 4 (`w41-tactics-det-nuke`) Verification Suite:
;;   1. W41-P0-4: Viper >= 125e excludes weaponless Medivac/WarpPrism under
;;      entrenched siege or <= 11.0t enemy AA screen, prioritizing 14.5t
;;      perimeter SiegeTank Abduct and solo spread SiegeTank BlindingCloud.
;;   2. W41-P0-2: Mobile detector escort state/deadband separation from
;;      WarpPrism/Medivac, cloak-risk detector priority, >= 14.0t stranded
;;      detector target-delta deadband bypass, and home-defense stealth escort.
;;   3. W41-P0-1: SCV PF/Bunker auto-repair & pre-stage <= 12.0t Nuke keep-out
;;      and Orbital ScannerSweep (399) 5.0..6.0t approach-offset Ghost cancel
;;      with 160f per-nuke-point cooldown.
;;   4. W41 Max-Supply Staging Ceiling: 60+ workers vs >= 100-supply enemy
;;      deathball holds 84-supply waves and stages to 0.82x (up to 116 army sup).
;; =============================================================================

(require rackunit
         rackunit/text-ui
         racket/flonum
         racket/list
         racket/math
         "../lib/sc2-game-constants.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/opponent-world-model.rkt"
         "../lib/macro/macro-types.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/tactics/order-ledger.rkt"
         "../lib/tactics/combat-sim.rkt"
         "../lib/tactics/unit-mode-micro.rkt"
         "../lib/tactics/pro-spellcaster-micro.rkt"
         "../lib/tactics/squad-abilities.rkt"
         "../lib/tactics/squad-registry.rkt"
         "../lib/tactics/squad-micro.rkt")

(define next-id 710000)
(define (fresh-id!)
  (set! next-id (add1 next-id))
  next-id)

(define (dist2d x1 y1 x2 y2)
  (sqrt (+ (sqr (- x1 x2)) (sqr (- y1 y2)))))

(define (mk-unit sym x y
                 #:id [id #f]
                 #:hp [hp #f]
                 #:shield [sh #f]
                 #:energy [en 0.0]
                 #:flying? [fly? #f]
                 #:cloak [cloak 0])
  (define p (lookup-sim-unit-profile sym))
  (define mhp (max 1.0 (sim-unit-profile-max-hp p)))
  (define msh (sim-unit-profile-max-shield p))
  (hasheq 'id (or id (fresh-id!))
          'tag (or id next-id)
          'type sym
          'unit-type sym
          'x (exact->inexact x)
          'y (exact->inexact y)
          'hp (exact->inexact (or hp mhp))
          'health (exact->inexact (or hp mhp))
          'max-hp (exact->inexact mhp)
          'max-health (exact->inexact mhp)
          'shield (exact->inexact (or sh msh))
          'max-shield (exact->inexact msh)
          'energy (exact->inexact en)
          'build-progress 1.0
          'flying? (or fly? (sim-unit-profile-flying? p))
          'is-flying (or fly? (sim-unit-profile-flying? p))
          'is-burrowed (not (not (memq sym '(lurker-burrowed lurker-mp-burrowed widow-mine-burrowed))))
          'cloak cloak
          'cloaked (or (= cloak 1) (= cloak 2))
          'cargo-space-taken 0
          'weapon-cooldown 0.0
          'orders '()
          'buffs '()))

(define (mk-bldg sym x y
                 #:id [id #f]
                 #:hp [hp 1500.0]
                 #:max-hp [max-hp 1500.0]
                 #:sh [sh 0.0]
                 #:energy [en 0.0])
  (define bid (or id (fresh-id!)))
  (hasheq 'id bid
          'tag bid
          'type sym
          'unit-type sym
          'x (exact->inexact x)
          'y (exact->inexact y)
          'hp (exact->inexact hp)
          'health (exact->inexact hp)
          'max-hp (exact->inexact max-hp)
          'max-health (exact->inexact max-hp)
          'shield (exact->inexact sh)
          'max-shield (exact->inexact sh)
          'energy (exact->inexact en)
          'build-progress 1.0
          'is-building #t
          'building? #t
          'flying? #f
          'is-burrowed #f
          'assigned-harvesters 16
          'ideal-harvesters 16
          'orders '()
          'buffs '()))

(define (mk-many sym n cx cy [spread 1.6])
  (for/list ([i (in-range n)])
    (define ang (* i 0.75))
    (define r (* spread (sqrt (/ (exact->inexact (add1 i)) (exact->inexact (max 1 n))))))
    (mk-unit sym (+ cx (* r (cos ang))) (+ cy (* r (sin ang))))))

(define (mk-owm-summary frame erace bel-sup bel-val [bldg-counts (hasheq)] [siege-cnt 0])
  (opponent-world-summary
   frame erace 6 12 6 68 0 #f #f #f #f
   36000 18000 4200 2800 1200 0 0
   (exact->inexact bel-sup) (exact->inexact bel-val)
   400.0 200.0
   (exact->inexact bel-sup) (exact->inexact bel-val)
   (exact->inexact (* 0.5 bel-sup))
   12 #f #f #f #f #f 0 siege-cnt
   (hasheq) bldg-counts))

(define w41-pro-spellcaster-and-det-nuke-suite
  (test-suite
   "Wave 41 Lane 4 Viper PBomb/Abduct/BCloud, Detector Tether, Nuke Scan/Keep-Out & 200/200 Staging"

   (test-case "Afterburners accelerate an escape only when the whole flight clears fire"
     (define ship (hash-set* (mk-unit 'medivac 80 80 #:energy 80 #:hp 130)
                             'order-ability-id 16 'order-target-x 60.0 'order-target-y 80.0))
     (define gun (mk-unit 'stalker 86 80))
     (define (boost? u enemies [claims (make-spell-claims)] [frame 400] #:allies [allies '()])
       (for/or ([d (in-list (step-pro-spellcaster-micro!
                             (cons u allies) enemies #:claims claims #:current-frame frame))])
         (eq? (spell-directive-ability d) 'medivac-boost)))
     (define fresh (hash-set* ship 'hp 150.0 'health 150.0))
     (define back (mk-unit 'marine 61 80 #:hp 28))
     (check-false (boost? fresh (list gun)))
     (check-true (boost? fresh (list gun) #:allies (list back)))
     (check-false (boost? fresh (list gun) #:allies (list back (mk-unit 'marine 79 80 #:hp 27))))
     (define claims (make-spell-claims))
     (check-true (boost? ship (list gun) claims))
     (check-false (boost? ship (list gun) claims 404))
     (check-false (boost? (hash-set ship 'buffs '(89)) (list gun)))
     (check-false (boost? (hash-set ship 'boost-ready? #f) (list gun)))
     (check-false (boost? (hash-set ship 'order-ability-id 386) (list gun)))
     (check-false (boost? (hash-set ship 'order-target-x 100.0) (list gun)))
     (check-false (boost? (hash-set ship 'order-target-x 79.9) (list gun)))
     (check-false (boost? ship (list (mk-unit 'stalker 89 80))))
     (check-false (boost? ship (list (mk-unit 'immortal 85 80))))
     (check-false (boost? ship (list (hash-set gun 'display-type 2))))
     (check-false (boost? ship (list (hash-set gun 'hallucination? #t))))
     (check-false (boost? ship (list (hash-set gun 'is-hallucination #t))))
     (define cannon (mk-bldg 'photon-cannon 86 80))
     (check-true (boost? ship (list cannon)))
     (check-false (boost? ship (list (hash-set cannon 'powered? #f))))
     (check-false (boost? ship (list (hash-set cannon 'build-progress 0.5))))
     (check-false (boost? ship (list gun (mk-unit 'stalker 70 80))))
     (check-true (boost? ship (list gun (mk-unit 'stalker 70 90)))))

   (test-case "A Stalker can retry after the observed cast loop and the full Blink cooldown"
     (define injured (mk-unit 'stalker 80 80 #:shield 0))
     (define fresh (mk-unit 'stalker 81 80 #:shield 0))
     (define foe (mk-unit 'marine 84 80))
     (define claims (make-spell-claims))
     (define (jump frame group)
       (map spell-directive-caster-tag
            (plan-stalker-blink-micro group (list foe) claims frame
                                      #:researched-upgrades '(blink))))
     (define tag (hash-ref injured 'tag))
     (check-equal? (jump 212 (list injured)) (list tag))
     (check-equal? (jump 369 (list injured)) '())
     (check-equal? (jump 372 (list injured fresh)) (list (hash-ref fresh 'tag)))
     (check-equal? (jump 373 (list injured fresh)) (list tag))
     (check-equal? (jump 376 (list injured fresh)) '()))

   (test-case "A retreat order on level ground leaves Blink available for injured Stalkers"
     (define (ground u z) (hash-set u 'z z))
     (define line
       (for/list ([i (in-range 12)])
         (ground (mk-unit 'stalker 75 (+ 86 (* i 0.4)) #:id (add1 i)) 12.0)))
     (define foes
       (for/list ([i (in-range 16)])
         (ground (mk-unit 'roach 82 (+ 86 (* i 0.25))) 12.0)))
     (define claims (make-spell-claims))
     (define (orders units spotters posture frame)
       (plan-stalker-blink-micro units foes claims frame
                                 #:spotter-units spotters #:posture posture
                                 #:trade-ratio 0.5 #:allow-forward? #f
                                 #:retreat-anchor-xy '(45.0 . 88.0)
                                 #:researched-upgrades '(blink)))
     (check-equal? (orders line '() 'retreat 180) '())
     (check-equal? (orders (reverse line) '() 'stage 184) '())
     (check-equal? (orders line (list (ground (mk-unit 'observer 70 88 #:flying? #t) 9.0))
                           'retreat 188) '())
     (check-equal? (orders line (list (ground (mk-unit 'zealot 80 88) 10.0))
                           'retreat 192) '())
     (check-equal? (orders line (list (ground (mk-unit 'zealot 58 88) 10.0))
                           'retreat 196) '())
     (define injured (hash-set (car line) 'shield 0.0))
     (define back (orders (cons injured (cdr line)) '() 'retreat 200))
     (check-equal? (map spell-directive-caster-tag back) '(1))
     (check-equal? (map spell-directive-pattern-name back) '(stalker-blink-back))
     (define drop (orders line (list (ground (mk-unit 'zealot 70 88) 10.0))
                          'retreat 204))
     (check-equal? (sort (map spell-directive-caster-tag drop) <) (range 2 13))
     (check-true (andmap (lambda (d) (eq? (spell-directive-pattern-name d)
                                           'stalker-blink-downhill-escape)) drop)))

   (test-case "A melee line warrants a group escape even on a low plateau"
     (define (at kind x y z) (hash-set (mk-unit kind x y) 'z z))
     (define line (for/list ([i (in-range 6)]) (at 'stalker 75 (+ 86 i) 8.0)))
     (define (escape foes)
       (plan-stalker-blink-micro line foes (make-spell-claims) 180
                                  #:posture 'retreat #:allow-forward? #f
                                  #:researched-upgrades '(blink)))
     (define front (at 'zealot 81 86 8.0))
     (check-equal? (escape (list front)) '())
     (check-equal? (escape (list front (at 'zealot 84 88 8.0))) '())
     (check-equal? (escape (list front (at 'zealot 81 88 10.0))) '())
     (define orders (escape (list front (at 'zergling 81 88 8.0))))
     (check-equal? (length orders) 6)
     (for ([d (in-list orders)])
       (check-equal? (spell-directive-pattern-name d) 'stalker-blink-melee-escape)
       (check-true (< (spell-directive-target-x d) 75.0))))

   (test-case "A retreat across a cliff and an offensive Blink share one cooldown per Stalker"
     (define squad
       (for/list ([i (in-range 8)])
         (hash-set (mk-unit 'stalker 75 (+ 86 (* i 0.5))) 'z 10.0)))
     (define tank (hash-set (mk-unit 'siege-tank-sieged 84 88) 'z 10.0))
     (define claims (make-spell-claims))
     (define below (hash-set (mk-unit 'zealot 70 88) 'z 8.0))
     (define (cast frame state)
       (plan-stalker-blink-micro squad (list tank) claims frame #:posture state
                                 #:retreat-anchor-xy '(45.0 . 88.0)
                                 #:spotter-units (list below)
                                 #:researched-upgrades '(blink)))
     (define away (cast 220 'retreat))
     (check-equal? (length away) 8)
     (check-true (andmap (lambda (d) (< (spell-directive-target-x d) 75)) away))
     (check-equal? (cast 380 'commit) '())
     (define toward (cast 384 'commit))
     (check-equal? (length toward) 8)
     (check-true (andmap (lambda (d) (> (spell-directive-target-x d) 75)) toward))
     (check-equal? (cast 544 'retreat) '())
     (check-equal? (length (cast 548 'retreat)) 8))

   (test-case "Only ready Stalkers join a partial uphill Blink order"
     (define st (make-squad-ability-state))
     (define ready (spell-claims-stalker-blink-ready-frame (squad-ability-state-claims st)))
     (define squad
       (for/list ([i (in-range 1 9)])
         (hash-set (mk-unit 'stalker 75 (+ 86 (* i 0.5)) #:id i) 'z 8.0)))
     (define marine (hash-set (mk-unit 'marine 81 88 #:id 20) 'z 10.0))
     (define (jump frame)
       (define-values (bs acted)
         (step-squad-abilities!
          st (build-frame-perception frame squad '() (list marine) '() #:race 'Protoss)
          (squad-view 'main-army 'commit (range 1 9) #f 75.0 88.0 16.0 #f)
          (make-default-fairplay-tactical-budget
           #:frame frame #:cam-x 78.0 #:cam-y 88.0 #:camera-fixated? #t
           #:max-onscreen-batches 2)
          (make-order-ledger) #:ally-upgrades '(blink)))
       (sort (append-map tactical-command-batch-unit-tags
                         (filter (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'blink))
                                 bs)) <))
     (for ([tag (in-range 4 9)]) (hash-set! ready tag 380))
     (check-equal? (jump 372) '(1 2 3))
     (check-equal? (jump 376) '())
     (check-equal? (jump 380) '(4 5 6 7 8)))

   (test-case "Vipers leave a covered firing arc while waiting to bomb the same flock again"
     (define vip (mk-unit 'viper 75.0 88.0 #:energy 150.0))
     (define front (mk-unit 'viking-fighter 82.5 88.0))
     (define wing (mk-unit 'viking-fighter 82.5 89.0))
     (define flock (list front wing))
     (define rear (list (mk-unit 'banshee 85.0 92.5) (mk-unit 'banshee 85.0 93.5)))
     (define claims (make-spell-claims))
     (define (plan frame targets [casters (list vip)] [reservations claims])
       (define fp (build-frame-perception frame casters '() targets '() #:race 'Zerg))
       (plan-zerg-spellcaster-micro casters targets #:claims reservations
                                    #:perception fp #:current-frame frame
                                    #:home-x 135.0 #:home-y 34.0))
     (define (check-peel d)
       (check-equal? (spell-directive-ability d) 'move)
       (check-true (< (spell-directive-target-x d) 75.0)
                   "The reserve Viper must not fly through Vikings to reach the rear Banshees"))
     (define first-wave
       (plan 48 (append flock rear) (list vip (mk-unit 'viper 75.0 88.0 #:energy 150.0))))
     (check-equal? (map spell-directive-ability first-wave) '(parasitic-bomb move))
     (check-peel (second first-wave))
     ;; The observed buff remains after the point reservation expires.
     (define bombed (list (hash-set front 'buffs '(132)) wing))
     (check-peel (first (plan 124 (append bombed rear))))
     ;; Once clear, a new approach to the Banshees would cross the arc again.
     (define waiting (list (mk-unit 'viper 71.5 88.0 #:energy 150.0)))
     (define beyond (list (mk-unit 'banshee 83.0 92.5) (mk-unit 'banshee 83.0 93.5)))
     (check-equal? (spell-directive-target-x (first (plan 125 (append bombed beyond) waiting))) 71.5)
     (check-true (> (spell-directive-target-x (first (plan 126 (append flock beyond) waiting))) 71.5))
     (check-equal? (spell-directive-ability (first (plan 128 flock))) 'parasitic-bomb)
     ;; An independent target already in range does not require a dive.
     (define flank (list (mk-unit 'viking-fighter 75.0 81.0)
                         (mk-unit 'viking-fighter 75.0 80.0)))
     (check-equal? (spell-directive-ability (first (plan 132 (append bombed flank))))
                   'parasitic-bomb)
     ;; Ground-only fliers cannot threaten the waiting caster.
     (define harmless (list (hash-set (mk-unit 'banshee 82.5 88.0) 'buffs '(132))))
     (check-true (> (spell-directive-target-x
                     (first (plan 140 (append harmless rear) (list vip) (make-spell-claims))))
                    75.0)))

   ;; --------------------------------------------------------------------------
   ;; 1. W41-P0-4: Viper >= 125e Skips AA-Screened Medivacs/WarpPrisms & Casts
   ;;              Abduct / Solo BlindingCloud on Sieged Tank
   ;; --------------------------------------------------------------------------
   (test-case "W41-P0-4a: >= 125e Viper skips AA-screened Medivacs/WarpPrisms under entrenched siege and casts Abduct on perimeter Sieged Tank"
     (define vip-150 (mk-unit 'viper 50.0 50.0 #:id 710101 #:energy 150.0 #:flying? #t))
     (define roaches-2 (list (mk-unit 'roach 52.0 49.5 #:id 710102)
                             (mk-unit 'roach 52.0 50.5 #:id 710103)))
     ;; Rear Medivac cluster at 11.2t (inside old 8.51..13.0t branch 2b!) screened by Viking + Marines,
     ;; with perimeter Sieged Tank at 12.8t (<= 14.5t standoff Abduct range).
     (define med-1 (mk-unit 'medivac 61.2 49.2 #:id 710901 #:flying? #t))
     (define med-2 (mk-unit 'medivac 61.2 50.8 #:id 710902 #:flying? #t))
     (define vik-1 (mk-unit 'viking-fighter 65.5 50.0 #:id 710903 #:flying? #t))
     (define mar-1 (mk-unit 'marine 62.0 50.0 #:id 710904))
     (define perim-tank (mk-unit 'siege-tank-sieged 62.8 50.0 #:id 710905))

     (define dirs-med
       (plan-zerg-spellcaster-micro (cons vip-150 roaches-2)
                                    (list med-1 med-2 vik-1 mar-1 perim-tank)
                                    #:current-frame 9000))
     (check-equal? (length dirs-med) 1 "150e Viper must emit 1 offensive siege-breaker directive")
     (check-equal? (spell-directive-ability (first dirs-med)) 'abduct
                   "150e Viper must NOT dive rear Medivacs for PBomb; must Abduct 12.8t perimeter SiegeTank")
     (check-equal? (spell-directive-target-tag (first dirs-med)) 710905)

     ;; Same guard for weaponless WarpPrism pair screened by Stalkers + Colossus/Tank
     (define prism-1 (mk-unit 'warp-prism 60.8 49.4 #:id 710911 #:flying? #t))
     (define prism-2 (mk-unit 'warp-prism 60.8 50.6 #:id 710912 #:flying? #t))
     (define stalk-1 (mk-unit 'stalker 62.0 50.0 #:id 710913))
     (define dirs-prism
       (plan-zerg-spellcaster-micro (cons vip-150 roaches-2)
                                    (list prism-1 prism-2 stalk-1 perim-tank)
                                    #:current-frame 9050))
     (check-equal? (length dirs-prism) 1)
     (check-equal? (spell-directive-ability (first dirs-prism)) 'abduct
                   "150e Viper must skip AA-screened WarpPrisms and Abduct perimeter SiegeTank")

     ;; Even without entrenched siege, AA-screened Medivacs (Marines/Turret within 11.0t) must NOT trigger 2b PBomb dive
     (define dirs-aa-only
       (plan-zerg-spellcaster-micro (cons vip-150 roaches-2)
                                    (list med-1 med-2 mar-1)
                                    #:current-frame 9100))
     (check-false (ormap (lambda (d)
                           (memq (spell-directive-pattern-name d)
                                 '(viper-approach-parasitic-bomb viper-parasitic-bomb)))
                         dirs-aa-only)
                  "150e Viper must never dive AA-screened Medivacs"))

   (test-case "W41-P0-4b: Viper casts BlindingCloud on solo spread SiegeTank (> 4.2t spacing) when >= 4 ground allies engage <= 13.0t and Abduct is 100..124e or out-of-range/AA-blocked"
     (define roaches-4
       (list (mk-unit 'roach 54.0 48.8 #:id 710201)
             (mk-unit 'roach 54.0 49.6 #:id 710202)
             (mk-unit 'roach 54.0 50.4 #:id 710203)
             (mk-unit 'roach 54.0 51.2 #:id 710204)))
     ;; Solo spread Sieged Tank at (60.8, 50.0) (10.8t from Viper > 9.0t Abduct range, 6.8t <= 13.0t from 4 Roaches),
     ;; plus a second spread Tank 8.0t away (> 4.2t spacing) at (60.8, 58.0).
     (define solo-tank-a (mk-unit 'siege-tank-sieged 60.8 50.0 #:id 710921))
     (define solo-tank-b (mk-unit 'siege-tank-sieged 60.8 58.0 #:id 710922))

     ;; Case 1: 110e Viper (100..124e) casts BlindingCloud on solo spread Sieged Tank
     (define vip-110 (mk-unit 'viper 50.0 50.0 #:id 710210 #:energy 110.0 #:flying? #t))
     (define dirs-110
       (plan-zerg-spellcaster-micro (cons vip-110 roaches-4)
                                    (list solo-tank-a solo-tank-b)
                                    #:current-frame 9200))
     (check-equal? (length dirs-110) 1)
     (check-equal? (spell-directive-ability (first dirs-110)) 'blinding-cloud)
     (check-true (<= (dist2d (spell-directive-target-x (first dirs-110))
                             (spell-directive-target-y (first dirs-110))
                             60.8 50.0)
                     0.5))

     ;; Case 2: 150e Viper (>= 125e) facing AA-screened Medivacs + Vikings + solo Tank at 10.8t (> 9.0t & AA-blocked)
     ;; skips Medivacs AND casts 11.0t BlindingCloud on the engaged solo Sieged Tank!
     (define vip-150b (mk-unit 'viper 50.0 50.0 #:id 710211 #:energy 150.0 #:flying? #t))
     (define meds-rear (list (mk-unit 'medivac 61.5 49.5 #:id 710923 #:flying? #t)
                             (mk-unit 'medivac 61.5 50.5 #:id 710924 #:flying? #t)
                             (mk-unit 'viking-fighter 64.0 50.0 #:id 710925 #:flying? #t)))
     (define dirs-150-bc
       (plan-zerg-spellcaster-micro (cons vip-150b roaches-4)
                                    (cons solo-tank-a meds-rear)
                                    #:current-frame 9250))
     (check-equal? (length dirs-150-bc) 1)
     (check-equal? (spell-directive-ability (first dirs-150-bc)) 'blinding-cloud
                   "150e Viper with >= 4 engaged ground allies & AA-screened 10.8t solo Tank casts BlindingCloud instead of diving Medivacs")

     ;; Case 3: When Abduct IS immediately castable at <= 9.0t (8.5t) with 0 AA block and >= 125e, Viper casts Abduct!
     (define tank-85 (mk-unit 'siege-tank-sieged 58.5 50.0 #:id 710926))
     (define dirs-150-abd
       (plan-zerg-spellcaster-micro (cons vip-150b roaches-4)
                                    (list tank-85)
                                    #:current-frame 9300))
     (check-equal? (length dirs-150-abd) 1)
     (check-equal? (spell-directive-ability (first dirs-150-abd)) 'abduct))

   ;; --------------------------------------------------------------------------
   ;; 2. W41-P0-2: Detector Escort Deadband Separation, Cloak Priority & >= 14t Bypass
   ;; --------------------------------------------------------------------------
   (test-case "W41-P0-2: Stranded >= 14.0t Observer bypasses shared WarpPrism deadband, takes off-screen priority under cloak risk, and peels to home-defense vs undetected stealth"
     (define st-det (make-squad-ability-state))
     (define nex-home (mk-bldg 'nexus 80.0 160.0 #:id 710300))
     (define e-cc (mk-bldg 'command-center 170.0 70.0 #:id 710399))
     (define stalkers-main
       (for/list ([i (in-range 6)])
         (mk-unit 'stalker 140.0 (+ 88.0 (* 0.5 i)) #:id (+ 710310 i))))
     (define main-tags (map (lambda (u) (hash-ref u 'id)) stalkers-main))
     (define main-sv (squad-view 'main-army 'commit main-tags #f 140.0 89.25 12.0 #f))

     ;; Step 1: WarpPrism alone moves off-screen to escort main-army at f=3000 (populates transport escort state)
     (define prism (mk-unit 'warp-prism 100.0 130.0 #:id 710350 #:flying? #t))
     (define fp-step1
       (build-frame-perception 3000 (cons prism stalkers-main) (list nex-home) '() (list e-cc)
                               #:race 'Protoss))
     (define bud-off1
       (make-default-fairplay-tactical-budget
        #:frame 3000 #:cam-x 40.0 #:cam-y 40.0 #:camera-fixated? #t
        #:max-onscreen-batches 2 #:max-offscreen-batches 1))
     (define bs-step1
       (step-detector-support-tether! st-det fp-step1
                                      (squad-view 'detectors-support 'stage '(710350) 'main-army 100.0 130.0 2.0 #f)
                                      (list main-sv) (make-hasheqv) bud-off1 (make-order-ledger)))
     (check-equal? (length bs-step1) 1 "WarpPrism initially emits 1 off-screen escort move")
     (check-equal? (tactical-command-batch-unit-tags (first bs-step1)) '(710350))

     ;; Step 2 (+10f, f=3010 < 45f transport cd, main-army stationary at (140, 89.25), rem-off=1):
     ;; Home-spawned Observer (82, 150) enters detectors-support while enemy Ghost is present!
     ;; Must NOT be blocked by WarpPrism's 45f cd, deadband, or rem-off=1 slot!
     (define obs-home1 (mk-unit 'observer 82.0 150.0 #:id 710351 #:flying? #t))
     (define prism-lag (mk-unit 'warp-prism 105.0 125.0 #:id 710350 #:flying? #t))
     (define e-ghost (mk-unit 'ghost 154.0 82.0 #:id 710390 #:cloak 1))
     (define fp-step2
       (build-frame-perception 3010 (append (list obs-home1 prism-lag) stalkers-main)
                               (list nex-home) (list e-ghost) (list e-cc) #:race 'Protoss))
     (define bud-off2 (struct-copy fairplay-tactical-budget bud-off1 [frame 3010]))
     (define bs-step2
       (step-detector-support-tether! st-det fp-step2
                                      (squad-view 'detectors-support 'stage '(710350 710351) 'main-army 93.5 137.5 3.0 #f)
                                      (list main-sv) (make-hasheqv) bud-off2 (make-order-ledger)))
     (check-equal? (length bs-step2) 1 "Home Observer must emit off-screen Move immediately despite prior Prism move & rem-off=1")
     (check-equal? (tactical-command-batch-unit-tags (first bs-step2)) '(710351)
                   "True detector (Observer) must take priority ahead of WarpPrism when cloak risk is active")

     ;; Step 3 (+50f, f=3060, main-army STILL stationary -> target-delta = 0.0 < 3.0t!):
     ;; Second home-spawned Observer (80, 170) (>= 14.0t from target) MUST bypass target-delta deadband!
     ;; First Observer (710351) is already parked in the Wave 57 4.5t rear escort pocket behind main-army.
     (define obs-front (mk-unit 'observer 136.2 91.2 #:id 710351 #:flying? #t))
     (define obs-home2 (mk-unit 'observer 80.0 170.0 #:id 710352 #:flying? #t))
     (define fp-step3
       (build-frame-perception 3060 (append (list obs-front obs-home2) stalkers-main)
                               (list nex-home) (list e-ghost) (list e-cc) #:race 'Protoss))
     (define bud-off3 (struct-copy fairplay-tactical-budget bud-off1 [frame 3060]))
     (define bs-step3
       (step-detector-support-tether! st-det fp-step3
                                      (squad-view 'detectors-support 'stage '(710351 710352) 'main-army 109.0 129.0 2.0 #f)
                                      (list main-sv) (make-hasheqv) bud-off3 (make-order-ledger)))
     (check-equal? (length bs-step3) 1
                   "Stranded >= 14.0t Observer must bypass target-delta deadband even when main-army is stationary")
     (check-equal? (tactical-command-batch-unit-tags (first bs-step3)) '(710352))

     ;; Step 4: Undetected cloaked Dark Templar attacks home (82, 158) with 0 static detection:
     ;; peels nearest Observer (710352 at (95, 165)) to escort home-defense!
     (define home-stalk (mk-unit 'stalker 81.0 159.0 #:id 710360))
     (define home-sv (squad-view 'home-defense 'commit '(710360) #f 81.0 159.0 2.0 #f))
     (define obs-near-home (mk-unit 'observer 95.0 165.0 #:id 710352 #:flying? #t))
     (define dt-home (mk-unit 'dark-templar 84.0 156.0 #:id 710395 #:cloak 1))
     (define fp-step4
       (build-frame-perception 3120 (append (list obs-front obs-near-home home-stalk) stalkers-main)
                               (list nex-home) (list e-ghost dt-home) (list e-cc) #:race 'Protoss))
     (define bud-off4 (struct-copy fairplay-tactical-budget bud-off1 [frame 3120]))
     (define bs-step4
       (step-detector-support-tether! st-det fp-step4
                                      (squad-view 'detectors-support 'stage '(710351 710352) 'main-army 116.5 126.5 2.0 #f)
                                      (list main-sv home-sv) (make-hasheqv) bud-off4 (make-order-ledger)))
     (define home-det-b
       (findf (lambda (b) (equal? (tactical-command-batch-unit-tags b) '(710352))) bs-step4))
     (check-not-false home-det-b "Nearest Observer must peel to home-defense when cloaked threat attacks home without static detection")
     (check-true (<= (dist2d (tactical-command-batch-target-x home-det-b)
                             (tactical-command-batch-target-y home-det-b)
                             81.0 159.0)
                     12.0)))

   ;; --------------------------------------------------------------------------
   ;; 3. W41-P0-1: Nuke Ghost-Cancel ScannerSweep (399) & SCV PF Auto-Repair Keep-Out
   ;; --------------------------------------------------------------------------
   (test-case "W41-P0-1: SCV PF auto-repair/pre-stage stays clear of <= 12.0t Nuke dot & Orbital fires 1 approach-offset ScannerSweep (399) per 160f"
     (define st-nuke (make-squad-ability-state))
     (define oc-main (mk-bldg 'orbital-command 80.0 155.0 #:id 710401 #:hp 1500.0 #:energy 62.0))
     (define pf-nat (mk-bldg 'planetary-fortress 84.5 145.5 #:id 710402 #:hp 1100.0 #:max-hp 1500.0))
     (define scvs-5
       (for/list ([i (in-range 5)])
         (mk-unit 'scv (+ 81.0 (* 0.6 i)) 152.0 #:id (+ 710410 i))))
     (define marines-4
       (for/list ([i (in-range 4)])
         (mk-unit 'marine (+ 83.0 (* 0.5 i)) 147.0 #:id (+ 710420 i))))
     (define e-cc-south (mk-bldg 'command-center 88.0 40.0 #:id 710499))
     ;; Active Nuke red dot at (88.3, 144.3) -> 4.0t from damaged PF (84.5, 145.5)!
     (define nuke-eff
       (list (hasheq 'type 'nuke-persistent 'effect-id 7 'x 88.3 'y 144.3 'radius 8.0)))
     (define fp-nuke
       (build-frame-perception 5000 (append scvs-5 marines-4) (list oc-main pf-nat)
                               '() (list e-cc-south) #:race 'Terran))
     (define sv-def (squad-view 'home-defense 'commit '(710420 710421 710422 710423) #f 84.0 147.0 4.0 #f))
     (define bud-nuke
       (make-default-fairplay-tactical-budget
        #:frame 5000 #:cam-x 86.0 #:cam-y 144.0 #:camera-fixated? #t
        #:focused-squad-id 'home-defense #:max-onscreen-batches 4 #:max-offscreen-batches 2))

     (define-values (bs-nuke1 _act1)
       (step-squad-abilities! st-nuke fp-nuke sv-def bud-nuke (make-order-ledger)
                              #:effects nuke-eff #:max-batches 4 #:max-offscreen-batches 2))
     ;; (a) ZERO SCV repair or pre-stage Move toward PF within <= 12.0t of active Nuke!
     (check-false (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'repair)) bs-nuke1)
                  "Must NOT send SCVs to repair Planetary Fortress within <= 12.0t of active Nuke red dot")
     (check-false (ormap (lambda (b)
                           (and (eq? (tactical-command-batch-kind b) 'batch-move)
                                (ormap (lambda (t) (<= 710410 t 710414)) (tactical-command-batch-unit-tags b))))
                         bs-nuke1)
                  "Must NOT pre-stage SCVs toward Planetary Fortress within <= 12.0t of active Nuke red dot")

     ;; (b) Orbital Command immediately fires 1 ScannerSweep (399) offset 5.0..6.0t from (88.3, 144.3) toward enemy (88.0, 40.0)
     (define scan-b1
       (findf (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'scanner-sweep)) bs-nuke1))
     (check-not-false scan-b1 "Orbital Command must fire Ghost-cancel ScannerSweep (399) on threatened Nuke red dot")
     (define scan-offset-d
       (dist2d 88.3 144.3
               (tactical-command-batch-target-x scan-b1)
               (tactical-command-batch-target-y scan-b1)))
     (check-true (and (>= scan-offset-d 5.0) (<= scan-offset-d 6.0))
                 (format "Nuke Ghost-cancel scan offset must be 5.0..6.0t, got ~a" scan-offset-d))
     (check-true (< (tactical-command-batch-target-y scan-b1) 144.3)
                 "Nuke Ghost-cancel scan must step toward enemy approach vector (south)")

     ;; (c) 160f per-nuke-point cooldown: +40f later (f=5040) does NOT spend a 2nd scan on the same Nuke
     (define oc-120 (mk-bldg 'orbital-command 80.0 155.0 #:id 710401 #:hp 1500.0 #:energy 120.0))
     (define fp-nuke2
       (build-frame-perception 5040 (append scvs-5 marines-4) (list oc-120 pf-nat)
                               '() (list e-cc-south) #:race 'Terran))
     (define-values (bs-nuke2 _act2)
       (step-squad-abilities! st-nuke fp-nuke2 sv-def
                              (struct-copy fairplay-tactical-budget bud-nuke [frame 5040])
                              (make-order-ledger) #:effects nuke-eff #:max-batches 4))
     (check-false (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'scanner-sweep)) bs-nuke2)
                  "160f per-nuke-point cooldown must prevent spending a 2nd scan on the same Nuke")

     ;; (d) Revealed enemy Ghost within 12.5t skips ScannerSweep; clearing Nuke resumes SCV PF repair!
     (define rev-ghost (mk-unit 'ghost 88.3 134.5 #:id 710490 #:cloak 2))
     (define-values (bs-rev _act3)
       (step-squad-abilities! (make-squad-ability-state)
                              (build-frame-perception 5200 (append scvs-5 marines-4) (list oc-120 pf-nat)
                                                      (list rev-ghost) (list e-cc-south) #:race 'Terran)
                              sv-def (struct-copy fairplay-tactical-budget bud-nuke [frame 5200])
                              (make-order-ledger) #:effects nuke-eff #:max-batches 4))
     (check-false (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'scanner-sweep)) bs-rev)
                  "Must skip Nuke scan when enemy Ghost is already revealed within 12.5t")

     (define-values (bs-clear _act4)
       (step-squad-abilities! st-nuke
                              (build-frame-perception 5210 (append scvs-5 marines-4) (list oc-120 pf-nat)
                                                      '() (list e-cc-south) #:race 'Terran)
                              sv-def (struct-copy fairplay-tactical-budget bud-nuke [frame 5210] [cam-x 83.0] [cam-y 149.0])
                              (make-order-ledger) #:effects '() #:max-batches 4))
     (check-not-false (findf (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'repair)) bs-clear)
                      "SCV PF auto-repair must resume once active Nuke red dot clears"))

   ;; --------------------------------------------------------------------------
   ;; 4. W41 Max-Supply Deathball Staging Ceiling (squad-registry.rkt:2649-2666)
   ;; --------------------------------------------------------------------------
   (test-case "W41-4: 60+ workers vs >= 100-sup enemy deathball raises macro-regroup-cap & 0.82x parity floor above 84 sup"
     (define nexuses-6
       (for/list ([bidx (in-range 6)])
         (mk-bldg 'nexus (+ 34.0 (* bidx 10.0)) (+ 34.0 (* bidx 8.0)))))
     (define probes-72
       (apply append
              (for/list ([bidx (in-range 6)])
                (mk-many 'probe 12 (+ 34.0 (* bidx 10.0)) (+ 34.0 (* bidx 8.0)) 1.5))))
     (define base-pts
       (for/list ([bidx (in-range 6)])
         (cons (+ 34.0 (* bidx 10.0)) (+ 34.0 (* bidx 8.0)))))
     (define intent
       (make-default-macro-tactical-intent
        #:posture 'macro-expand
        #:harass-enabled? #f
        #:primary-objective-xy '(156.0 . 156.0)
        #:defend-bases-xy base-pts))
     ;; 132 enemy army supply = 9,240 army val (>= 100.0 supply) -> 0.82 * 132 = 108.24 floor (cap = min(116, 188-72) = 116)
     (define owm-200 (mk-owm-summary 24000 'Protoss 132.0 9240.0 (hasheq 'nexus 6 'gateway 14) 4))

     (define reg (make-squad-registry))
     ;; 84 army supply (16 Stalkers = 32, 8 Zealots = 16, 5 Immortals = 20, 4 Archons = 16 -> 84 army sup, 156/200 total)
     (define wave-84
       (append (mk-many 'stalker 16 58.0 54.0 1.6)
               (mk-many 'zealot 8 59.0 54.5 1.6)
               (mk-many 'immortal 5 57.5 54.0 1.5)
               (mk-many 'archon 4 58.0 53.5 1.5)))
     (define fp-84
       (build-frame-perception 24000 (append probes-72 wave-84) nexuses-6 '() '()
                               #:minerals 800 #:vespene 500 #:supply-used 156 #:supply-cap 200 #:race 'Protoss))
     (step-squad-registry! reg fp-84 owm-200 intent)
     (check-equal? (length (squad-registry-tags-for reg 'main-army)) 0
                   "84-army-supply (156/200) wave on 72 Probes must HOLD in reinforce-staging vs 132-sup (200/200) deathball")

     ;; Adding +28 army supply (7 Archons = 28 -> 112 army supply >= 108.24, 184/200 total) promotes full maxed deathball!
     (define wave-112 (append wave-84 (mk-many 'archon 7 58.5 54.0 1.6)))
     (define fp-112
       (build-frame-perception 24040 (append probes-72 wave-112) nexuses-6 '() '()
                               #:minerals 600 #:vespene 200 #:supply-used 184 #:supply-cap 200 #:race 'Protoss))
     (step-squad-registry! reg fp-112 owm-200 intent)
     (check-equal? (length (squad-registry-tags-for reg 'main-army)) (length wave-112)
                   "112-army-supply (184/200) maxed deathball promotes cohesively into main-army"))

   ;; --------------------------------------------------------------------------
   ;; 5. W42-U-06: Opening < 100e Chrono Oracle Skips Home/Empty-Air Stasis Ward
   ;;              & Preserves >= 50e for Mineral-Line PulsarBeam Worker Kills
   ;; --------------------------------------------------------------------------
   (test-case "W42-U-06: < 100e opening Oracle skips peacetime home & empty-air mid-map Stasis Ward, then activates PulsarBeam at mineral line"
     (define nex-2
       (list (mk-bldg 'nexus 32.0 32.0 #:id 720001)
             (mk-bldg 'nexus 58.0 32.0 #:id 720002)))
     (define ora-home-62 (mk-unit 'oracle 56.0 34.0 #:id 720010 #:energy 62.0 #:flying? #t))
     (define dirs-home-62
       (plan-protoss-spellcaster-micro (list ora-home-62) '()
                                       #:claims (make-spell-claims) #:current-frame 4200
                                       #:ally-buildings nex-2 #:home-x 32.0 #:home-y 32.0
                                       #:natural-x 58.0 #:natural-y 32.0 #:enemy-base-x 160.0 #:enemy-base-y 160.0))
     (check-equal? dirs-home-62 '()
                   "< 100e pre-6:00 Oracle must NOT burn 50e on peacetime home Stasis Ward or proactive routing")
     (define ora-mid-70 (mk-unit 'oracle 98.0 82.0 #:id 720010 #:energy 70.0 #:flying? #t))
     (define dirs-mid-empty
       (plan-protoss-spellcaster-micro (list ora-mid-70) '()
                                       #:claims (make-spell-claims) #:current-frame 4800
                                       #:ally-buildings nex-2 #:home-x 32.0 #:home-y 32.0
                                       #:natural-x 58.0 #:natural-y 32.0 #:enemy-base-x 160.0 #:enemy-base-y 160.0))
     (check-equal? dirs-mid-empty '()
                   "Oracle in empty mid-map air with 0 nearby ground enemies must NEVER drop default-pt Stasis Ward")
     (define ora-raid (mk-unit 'oracle 156.0 156.0 #:id 720010 #:energy 70.0 #:flying? #t))
     (define drones-6 (mk-many 'drone 6 158.0 156.5 1.2))
     (define dirs-raid
       (plan-protoss-spellcaster-micro (list ora-raid) drones-6
                                       #:claims (make-spell-claims) #:current-frame 5400
                                       #:ally-buildings nex-2 #:enemy-buildings (list (mk-bldg 'hatchery 160.0 160.0 #:id 720099))
                                       #:home-x 32.0 #:home-y 32.0 #:natural-x 58.0 #:natural-y 32.0
                                       #:enemy-base-x 160.0 #:enemy-base-y 160.0))
     (check-equal? (length dirs-raid) 1)
     (check-equal? (spell-directive-ability (first dirs-raid)) 'pulsar-beam-on)
     (define roaches-push (mk-many 'roach 4 68.0 34.0 1.0))
     (define dirs-def-ward
       (plan-protoss-spellcaster-micro (list ora-home-62) roaches-push
                                       #:claims (make-spell-claims) #:current-frame 4500
                                       #:ally-buildings nex-2 #:home-x 32.0 #:home-y 32.0
                                       #:natural-x 58.0 #:natural-y 32.0 #:enemy-base-x 160.0 #:enemy-base-y 160.0))
     (check-true (ormap (lambda (d) (eq? (spell-directive-ability d) 'stasis-ward)) dirs-def-ward)
                 "Defensive ramp Stasis Ward still fires when approaching ground enemies sit within <= 18t"))

   ;; --------------------------------------------------------------------------
   ;; 6. W42-BUG-9 + W68-P0-3: Raven CG 3 Rear-of-Centroid Standoff (3.5..5.0t Behind Centroid,
   ;;    NEVER 1.5t Behind Forward Vanguard!) & Healthy >=12 AA Supply Commit Exemption
   ;; --------------------------------------------------------------------------
   (test-case "W42-BUG-9 + W68-P0-3: Raven anchors 3.5..5.0t behind centroid (never 1.5t ahead) & skips AA retreat only when healthy >=75e with >=12 AA supply and <3 AA"
     (define st-rv (make-squad-ability-state))
     (define rear-mars (for/list ([i (in-range 4)]) (mk-unit 'marine 72.0 (+ 79.0 (* 0.5 i)) #:id (+ 720101 i))))
     (define fwd-viks (for/list ([i (in-range 8)]) (mk-unit 'viking-fighter 92.0 (+ 78.5 (* 0.4 i)) #:id (+ 720110 i) #:flying? #t)))
     ;; Forward-drifted 200e Raven at x=86.0 (ahead of x=80.0 centroid toward Tempest at x=101.0)
     ;; must pull BACK to 3.5..5.0t behind centroid (x=76.0), NEVER jump forward to x=90.5!
     (define rav-fwd-200 (mk-unit 'raven 86.0 80.0 #:id 720150 #:energy 200.0 #:flying? #t))
     (define e-tempest (mk-unit 'tempest 101.0 80.0 #:id 720190 #:flying? #t))
     (define main-tags-rv (map (lambda (u) (hash-ref u 'id)) (append rear-mars fwd-viks)))
     (define sv-commit-rv (squad-view 'main-army 'commit main-tags-rv #f 80.0 80.0 20.0 #f))
     (define sv-det-rv (squad-view 'detectors-support 'stage '(720150) 'main-army 86.0 80.0 2.0 #f))
     (define fp-rv
       (build-frame-perception 12000 (cons rav-fwd-200 (append rear-mars fwd-viks))
                               (list (mk-bldg 'command-center 32.0 32.0 #:id 720100))
                               (list e-tempest) '() #:race 'Terran))
     (define bud-rv
       (make-default-fairplay-tactical-budget
        #:frame 12000 #:cam-x 82.0 #:cam-y 80.0 #:camera-fixated? #t
        #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 2))
     (define bs-rv
       (step-detector-support-tether! st-rv fp-rv sv-det-rv (list sv-commit-rv sv-det-rv) (make-hasheqv) bud-rv (make-order-ledger)))
     (define rav-mv (findf (lambda (b) (memv 720150 (tactical-command-batch-unit-tags b))) bs-rv))
     (check-not-false rav-mv "Forward-drifted 200e Raven must pull back behind main-army centroid")
     (check-true (and (>= (tactical-command-batch-target-x rav-mv) 75.0)
                      (<= (tactical-command-batch-target-x rav-mv) 76.5))
                 (format "200e Raven in commit must anchor 3.5..5.0t behind x=80 centroid (75.0..76.5), NEVER 90.5! got ~a"
                         (tactical-command-batch-target-x rav-mv)))
     (define rav-at-front-200 (mk-unit 'raven 90.5 80.0 #:id 720150 #:energy 200.0 #:flying? #t))
     (define rav-at-front-30  (mk-unit 'raven 90.5 80.0 #:id 720150 #:energy 30.0 #:flying? #t))
     (define fp-rv-front
       (build-frame-perception 12020 (cons rav-at-front-200 (append rear-mars fwd-viks))
                               (list (mk-bldg 'command-center 32.0 32.0 #:id 720100))
                               (list e-tempest) '() #:race 'Terran))
     (check-false (fragile-flyer-aa-retreat-target st-rv fp-rv-front rav-at-front-200 32.0 32.0 12020 #:parent-view sv-commit-rv)
                  "Healthy >= 75e Raven in commit backed by >= 12 AA supply vs 1 Tempest keeps Matrix window")
     (check-not-false (fragile-flyer-aa-retreat-target st-rv fp-rv-front rav-at-front-30 32.0 32.0 12020 #:parent-view sv-commit-rv)
                      "Spent < 75e Raven within <= 11.0t of Tempest must retreat cleanly to recharge"))

   ;; --------------------------------------------------------------------------
   ;; 7. W42-BUG-2, W42-BUG-3A & W42-BUG-6C: Uphill Fog-Snapshot Scan, 160f Blind
   ;;    SiegeTankSieged Unsiege (0 Bio Pullback), & < 50e EMP'd HT Archon Merge
   ;; --------------------------------------------------------------------------
   (test-case "W42-BUG-2/3A & 6C: Uphill fog-snapshot ScannerSweep (112f/240f cd), 160f blind SiegeTank unsiege, & < 50e HT Archon merge"
     (define st-up (make-squad-ability-state))
     (define tks-low (list (mk-unit 'siege-tank-sieged 162.5 68.0 #:id 720201)
                           (mk-unit 'siege-tank-sieged 162.5 69.5 #:id 720202)))
     (define bio-low (for/list ([i (in-range 6)]) (mk-unit 'marine 163.0 (+ 67.5 (* 0.5 i)) #:id (+ 720210 i))))
     (define fog-ext (hash-set (mk-bldg 'extractor 171.0 69.0 #:id 720299) 'display-type 2))
     (define oc-ready (mk-bldg 'orbital-command 80.0 150.0 #:id 720200 #:energy 60.0))
     (define oc-dry   (mk-bldg 'orbital-command 80.0 150.0 #:id 720200 #:energy 20.0))
     (define sv-up (squad-view 'main-army 'commit (map (lambda (u) (hash-ref u 'id)) (append tks-low bio-low)) #f 162.8 68.8 12.0 #f))
     (define bud-up (make-default-fairplay-tactical-budget
                     #:frame 18000 #:cam-x 165.0 #:cam-y 69.0 #:camera-fixated? #t
                     #:focused-squad-id 'main-army #:max-onscreen-batches 4))
     (define-values (bs-u0 _a0)
       (step-squad-abilities! st-up (build-frame-perception 18000 (append tks-low bio-low) (list oc-ready) '() (list fog-ext) #:race 'Terran)
                              sv-up bud-up (make-order-ledger) #:max-batches 4))
     (check-false (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'scanner-sweep)) bs-u0))
     (define-values (bs-u116 _a1)
       (step-squad-abilities! st-up (build-frame-perception 18116 (append tks-low bio-low) (list oc-ready) '() (list fog-ext) #:race 'Terran)
                              sv-up (struct-copy fairplay-tactical-budget bud-up [frame 18116]) (make-order-ledger) #:max-batches 4))
     (define up-scan (findf (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'scanner-sweep)) bs-u116))
     (check-not-false up-scan "Pass 0 must scan <= 14.5t fog-snapshot cliff structure after >= 112f blind stall")
     (check-true (<= (dist2d (tactical-command-batch-target-x up-scan) (tactical-command-batch-target-y up-scan) 171.0 69.0) 0.5))
     (define-values (bs-u165 _a2)
       (step-squad-abilities! st-up (build-frame-perception 18165 (append tks-low bio-low) (list oc-dry) '() (list fog-ext) #:race 'Terran)
                              sv-up (struct-copy fairplay-tactical-budget bud-up [frame 18165]) (make-order-ledger) #:max-batches 4))
     (define up-uns (findf (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'unsiege)) bs-u165))
     (check-not-false up-uns "Blind low-ground Sieged Tanks with 0 live targets for >= 160f must emit UNSIEGE (390)")
     (check-equal? (sort (tactical-command-batch-unit-tags up-uns) <) '(720201 720202))
     (check-false (ormap (lambda (b)
                           (and (eq? (tactical-command-batch-kind b) 'batch-move)
                                (ormap (lambda (t) (<= 720210 t 720215)) (tactical-command-batch-unit-tags b))))
                         bs-u165)
                  "Must NEVER pull non-Tank Bio backward when 0 live visible enemies exist")

     (define ht-emp1 (mk-unit 'high-templar 88.0 54.0 #:id 720301 #:energy 0.0 #:shield 0.0))
     (define ht-emp2 (mk-unit 'high-templar 99.5 54.0 #:id 720302 #:energy 12.0 #:shield 5.0))
     (define nx-55   (mk-bldg 'nexus 91.0 52.0 #:id 720300 #:energy 55.0))
     (define e-gh    (mk-unit 'ghost 95.0 60.0 #:id 720390 #:energy 80.0))
     (define dirs-emp
       (plan-protoss-spellcaster-micro (list ht-emp1 ht-emp2) (list e-gh)
                                       #:claims (make-spell-claims) #:current-frame 15000
                                       #:ally-buildings (list nx-55) #:psi-storm-researched? #t))
     (check-true (ormap (lambda (d)
                          (and (eq? (spell-directive-ability d) 'morph-archon)
                               (= (spell-directive-caster-tag d) 720301)
                               (= (spell-directive-target-tag d) 720302)))
                        dirs-emp)
                 "EMP'd < 50e HighTemplar pair (<= 14.0t apart) must promptly merge into Archon (1766) instead of lingering"))

   ;; --------------------------------------------------------------------------
   ;; 8. Wave 44 Lane 5 Target 1 (W44-P1-3): Pre-Impact Sentry GuardianShield
   ;; --------------------------------------------------------------------------
   (test-case "W44-P1-3: >= 75e rear-leashed Sentry + >= 1 combat ally <= 5.0t triggers pre-impact GuardianShield <= 11.5t"
     (define sen-80 (mk-unit 'sentry 50.0 50.0 #:id 740101 #:energy 80.0))
     (define stalk-48 (mk-unit 'stalker 54.8 50.0 #:id 740102)) ; 4.8t <= 5.0t
     (define stalk-62 (mk-unit 'stalker 56.2 50.0 #:id 740103)) ; 6.2t > 5.0t
     (define mar-a (mk-unit 'marine 61.2 49.6 #:id 740901))     ; 11.21t <= 11.5t (> old 10.0t!)
     (define mar-b (mk-unit 'marine 61.2 50.4 #:id 740902))     ; 11.21t <= 11.5t
     (define cyc-1 (mk-unit 'cyclone 61.3 50.0 #:id 740903))    ; 11.3t high-burst solo threat
     (define tank-1 (mk-unit 'siege-tank-sieged 61.4 50.0 #:id 740904))
     (define bunk-manned (mk-bldg 'bunker 61.2 50.0 #:id 740905 #:hp 400.0 #:max-hp 400.0))
     (define bunk-empty (hash-set bunk-manned 'empty? #t))
     (define hyd-front (mk-unit 'hydralisk 61.3 50.0 #:id 740906))
     (define hyd-rear (mk-unit 'hydralisk 63.5 50.0 #:id 740907))

     ;; (a) 1 combat ally at 4.8t + 2 Marines at 11.21t -> fires guardian-shield pre-impact!
     (define d-gs-bio
       (plan-protoss-spellcaster-micro (list sen-80 stalk-48) (list mar-a mar-b) #:current-frame 4000))
     (check-equal? (map spell-directive-ability d-gs-bio) '(guardian-shield))
     ;; (b) Solo high-burst threats (Cyclone, SiegeTank, manned Bunker) and lead Hydralisk pack at 11.3t trigger GS
     (check-equal? (map spell-directive-ability
                        (plan-protoss-spellcaster-micro (list sen-80 stalk-48) (list cyc-1) #:current-frame 4000))
                   '(guardian-shield))
     (check-equal? (map spell-directive-ability
                        (plan-protoss-spellcaster-micro (list sen-80 stalk-48) (list tank-1) #:current-frame 4000))
                   '(guardian-shield))
     (check-equal? (map spell-directive-ability
                        (plan-protoss-spellcaster-micro (list sen-80 stalk-48) '()
                                                        #:enemy-buildings (list bunk-manned) #:current-frame 4000))
                   '(guardian-shield))
     (check-equal? (map spell-directive-ability
                        (plan-protoss-spellcaster-micro (list sen-80 stalk-48) (list hyd-front hyd-rear) #:current-frame 4000))
                   '(guardian-shield))
     ;; (c) Negative guards: 0 other combat allies <= 5.0t, empty Bunker, 1 lone Marine scout, or already shielded
     (check-false (ormap (lambda (d) (eq? (spell-directive-ability d) 'guardian-shield))
                         (plan-protoss-spellcaster-micro (list sen-80 stalk-62) (list mar-a mar-b) #:current-frame 4000)))
     (check-false (ormap (lambda (d) (eq? (spell-directive-ability d) 'guardian-shield))
                         (plan-protoss-spellcaster-micro (list sen-80 stalk-48) '()
                                                         #:enemy-buildings (list bunk-empty) #:current-frame 4000)))
     (check-false (ormap (lambda (d) (eq? (spell-directive-ability d) 'guardian-shield))
                         (plan-protoss-spellcaster-micro (list sen-80 stalk-48) (list mar-a) #:current-frame 4000)))
     (check-false (ormap (lambda (d) (eq? (spell-directive-ability d) 'guardian-shield))
                         (plan-protoss-spellcaster-micro (list (hash-set sen-80 'buffs '(guardian-shield)) stalk-48)
                                                         (list mar-a mar-b) #:current-frame 4000)))
     ;; (d) On-screen Sentry in home-defense still wins 1-batch GuardianShield when main-army is stepped on camera
     (define fp-gs-on
       (build-frame-perception 4000 (list sen-80 stalk-48) '() (list mar-a mar-b) '() #:race 'Protoss))
     (define bud-gs1
       (make-default-fairplay-tactical-budget
        #:frame 4000 #:cam-x 55.0 #:cam-y 50.0 #:camera-fixated? #t #:max-onscreen-batches 1))
     (define-values (bs-gs1 _act-gs1)
       (step-squad-abilities! (make-squad-ability-state) fp-gs-on
                              (squad-view 'main-army 'commit '(740102) #f 54.8 50.0 3.0 #f)
                              bud-gs1 (make-order-ledger)
                              #:owner-lookup (lambda (uid) (if (= uid 740101) 'home-defense 'main-army))
                              #:max-batches 1))
     (check-equal? (map tactical-command-batch-ability-sym bs-gs1) '(guardian-shield)))

   ;; --------------------------------------------------------------------------
   ;; 9. Wave 44 Lane 5 Target 2 (W44-P0-3): Active Home/Rear < 75e Viper Consume
   ;; --------------------------------------------------------------------------
   (test-case "W44-P0-3: < 75e & < 110e lull Vipers Consume healthy >= 400 HP / >= 60% Zerg structures without starving buildings or interrupting >= 75e combat Vipers"
     (define vip-50a (mk-unit 'viper 50.0 50.0 #:id 740201 #:energy 50.0 #:flying? #t))
     (define vip-50b (mk-unit 'viper 50.5 50.0 #:id 740202 #:energy 50.0 #:flying? #t))
     (define vip-90  (mk-unit 'viper 50.0 50.0 #:id 740203 #:energy 90.0 #:flying? #t))
     (define ext-500 (mk-bldg 'extractor 53.0 50.0 #:id 740210 #:hp 500.0 #:max-hp 500.0))      ; 500 >= 400 & 1.00 >= 0.60, max-casters=1
     (define spire-850 (mk-bldg 'spire 53.0 51.0 #:id 740211 #:hp 850.0 #:max-hp 850.0))        ; secondary tech fallback
     (define hatch-low (mk-bldg 'hatchery 51.0 50.0 #:id 740212 #:hp 850.0 #:max-hp 1500.0))    ; 850/1500 = 0.567 < 0.60 -> skipped!
     (define evo-low   (mk-bldg 'evolution-chamber 51.5 50.0 #:id 740213 #:hp 380.0 #:max-hp 750.0)) ; < 400 HP -> skipped!

     ;; (a) 2x 50e Vipers skip <60% Hatchery & <400 HP Evo, preferring healthy Extractor first and spreading 2nd Viper to Spire
     (define d-2vip
       (plan-zerg-spellcaster-micro (list vip-50a vip-50b) '()
                                    #:ally-buildings (list hatch-low evo-low ext-500 spire-850)
                                    #:current-frame 7000))
     (check-equal? (length d-2vip) 2)
     (check-equal? (map spell-directive-ability d-2vip) '(viper-consume viper-consume))
     (check-equal? (spell-directive-target-tag (first d-2vip)) 740210 "First Viper must prefer healthy Extractor over Spire & skip <60% Hatchery")
     (check-equal? (spell-directive-target-tag (second d-2vip)) 740211 "Second Viper must spread to Spire without starving 500-HP Extractor")

     ;; (b) 90e Viper Consumes during safe lull, NEVER interrupts live Abduct target in range, and s2protocol 290 protects Consume channel
     (check-equal? (map spell-directive-ability
                        (plan-zerg-spellcaster-micro (list vip-90) '() #:ally-buildings (list ext-500) #:current-frame 7100))
                   '(viper-consume))
     (define roach-pair (list (mk-unit 'roach 54.0 49.5 #:id 740220) (mk-unit 'roach 54.0 50.5 #:id 740221)))
     (define live-tank (mk-unit 'siege-tank-sieged 58.5 50.0 #:id 740290))
     (check-equal? (map spell-directive-ability
                        (plan-zerg-spellcaster-micro (cons vip-90 roach-pair) (list live-tank)
                                                     #:ally-buildings (list ext-500) #:current-frame 7100))
                   '(abduct))
     (check-true (spellcaster-channel-protected? (hash-set vip-50a 'order-ability-id 290)))

     ;; (c) step-squad-abilities! & step-detector-support-tether! retarget onto on-screen healthy Zerg structure in 1 step
     (define lair-off (mk-bldg 'lair 34.0 50.0 #:id 740214 #:hp 1800.0 #:max-hp 1800.0)) ; off-screen outside [42, 66]
     (define fp-vip-on
       (build-frame-perception 7200 (list vip-50a (first roach-pair)) (list lair-off ext-500) '() '() #:race 'Zerg))
     (define bud-vip-on
       (make-default-fairplay-tactical-budget
        #:frame 7200 #:cam-x 54.0 #:cam-y 50.0 #:camera-fixated? #t #:max-onscreen-batches 3 #:max-offscreen-batches 1))
     (define-values (bs-vip-on _act-vip-on)
       (step-squad-abilities! (make-squad-ability-state) fp-vip-on
                              (squad-view 'main-army 'stage '(740220) #f 54.0 49.5 3.0 #f)
                              bud-vip-on (make-order-ledger) #:max-batches 3))
     (define cons-b1 (findf (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'viper-consume)) bs-vip-on))
     (check-not-false cons-b1 "Held <75e Viper on camera must immediately cast viper-consume on on-screen healthy Extractor")
     (check-equal? (tactical-command-batch-target-tag cons-b1) 740210)
     (define bs-det-cons
       (step-detector-support-tether! (make-squad-ability-state) fp-vip-on
                                      (squad-view 'detectors-support 'stage '(740201) 'main-army 50.0 50.0 2.0 #f)
                                      '() (make-hasheqv) bud-vip-on (make-order-ledger)))
     (check-not-false (findf (lambda (b) (and (eq? (tactical-command-batch-ability-sym b) 'viper-consume)
                                              (= (tactical-command-batch-target-tag b) 740210)))
                             bs-det-cons)))

   ;; --------------------------------------------------------------------------
   ;; 10. Wave 44 Lane 5 Target 3 (W44-P1-2): Peacetime Sentry Hallucination Recon
   ;; --------------------------------------------------------------------------
   (test-case "W44-P1-2: Peacetime Sentry (>= 155s, 0 armed enemies <= 20.0t) casts Hallucination air scout on 1680f cooldown & > 75.0s OWM staleness"
     (define sen-105 (mk-unit 'sentry 50.0 50.0 #:id 740301 #:energy 105.0))
     (define sen-80a (mk-unit 'sentry 50.0 50.0 #:id 740302 #:energy 80.0))
     (define sen-80b (mk-unit 'sentry 51.0 50.0 #:id 740303 #:energy 80.0))
     (define mar-19  (mk-unit 'marine 69.0 50.0 #:id 740390)) ; 19.0t <= 20.0t armed enemy
     ;; Pre-155s (< 3472f), armed enemy <= 20.0t, solo < 100e, or OWM staleness <= 75.0s -> suppressed
     (check-equal? (plan-protoss-spellcaster-micro (list sen-105) '() #:current-frame 3400) '())
     (check-equal? (plan-protoss-spellcaster-micro (list sen-105) (list mar-19) #:current-frame 4000) '())
     (check-equal? (plan-protoss-spellcaster-micro (list sen-80a) '() #:current-frame 4000) '())
     (check-equal? (plan-protoss-spellcaster-micro (list sen-105) '() #:current-frame 4000 #:owm-enemy-staleness-sec 45.0) '())
     ;; >= 155s (3500f & 9500f > 7200f), staleness > 75.0s -> fires hallucination-oracle (2114) and enforces 2016f (90s Pro) global cooldown
     (define cl-recon (make-spell-claims))
     (define d-r1
       (plan-protoss-spellcaster-micro (list sen-105) '() #:claims cl-recon #:current-frame 3500 #:owm-enemy-staleness-sec 80.0))
     (check-equal? (map spell-directive-ability d-r1) '(hallucination-oracle))
     (check-equal? (plan-protoss-spellcaster-micro (list sen-105) '() #:claims cl-recon #:current-frame 5515 #:owm-enemy-staleness-sec 90.0) '())
     (define d-r2
       (plan-protoss-spellcaster-micro (list sen-80a sen-80b) '() #:claims cl-recon #:current-frame 5516 #:owm-enemy-staleness-sec 90.0))
     (check-equal? (map spell-directive-ability d-r2) '(hallucination-oracle)
                   "At +2016f (90s Pro cadence) with 2x >=75e Sentries, exactly 1 Sentry casts recon Hallucination while 2nd Sentry stays >=75e ready"))

   ;; --------------------------------------------------------------------------
   ;; 11. Wave 45 Lane 5 Pro Spellcasting Parity (GS Reserve, Solo Oracle Rev, Ravager Volley, Ghost Snipe, Viper Abduct/Consume)
   ;; --------------------------------------------------------------------------
   (test-case "W45-L5: Sentry 75e GS reserve vs known ranged, Solo-Oracle Revelation, Ravager 1.2t volley, Ghost Snipe > EMP, Viper Abduct/Consume"
     ;; (a) Sentry strict 1-Sentry 75e GS reserve when enemy ranged units are known
     (define sen-105 (mk-unit 'sentry 50.0 50.0 #:id 750101 #:energy 105.0))
     (define sen-155 (mk-unit 'sentry 50.0 50.0 #:id 750102 #:energy 155.0))
     (check-equal? (plan-protoss-spellcaster-micro (list sen-105) '() #:current-frame 5000 #:owm-enemy-staleness-sec 90.0 #:enemy-ranged-known? #t)
                   '() "Solo 105e Sentry must preserve 75e GuardianShield reserve when enemy ranged units are known")
     (check-equal? (map spell-directive-ability
                        (plan-protoss-spellcaster-micro (list sen-155) '() #:current-frame 5000 #:owm-enemy-staleness-sec 90.0 #:enemy-ranged-known? #t))
                   '(hallucination-oracle) "Solo 155e Sentry can cast Hallucination: Oracle (2114) while retaining 75e GS reserve")
     ;; (b) Solo scouting Oracle spotting >= 3 enemy combat units casts Revelation without nearby allies
     (define solo-ora (hash-set* (mk-unit 'oracle 80.0 80.0 #:id 750201 #:energy 60.0) 'flying? #t 'shields 60.0))
     (define e-pack-3 (list (mk-unit 'roach 87.0 80.0 #:id 750211)
                            (mk-unit 'roach 87.5 80.5 #:id 750212)
                            (mk-unit 'roach 88.0 80.0 #:id 750213)))
     (check-equal? (map spell-directive-ability (plan-protoss-spellcaster-micro (list solo-ora) e-pack-3 #:current-frame 5000))
                   '(oracle-revelation) "Solo scouting Oracle spotting >=3 unrevealed combat units casts Revelation")
     ;; (c) Ravager cooldown-driven volley <= 9.0t with 1.2t ally clearance (3 Ravagers fire 3 Biles; blocked if ally at 1.0t)
     (define ravs-3 (list (mk-unit 'ravager 50.0 50.0 #:id 750301)
                          (mk-unit 'ravager 50.0 51.0 #:id 750302)
                          (mk-unit 'ravager 50.0 52.0 #:id 750303)))
     (define e-bunk (hash 'id 750311 'type 'bunker 'x 57.0 'y 51.0 'hp 400.0 'max-hp 400.0))
     (define d-rav3 (plan-zerg-spellcaster-micro ravs-3 (list e-bunk) #:current-frame 5000))
     (check-equal? (length (filter (lambda (d) (eq? (spell-directive-ability d) 'corrosive-bile)) d-rav3)) 3
                   "3 ready Ravagers <= 9.0t must emit 3 rapid Corrosive Bile volley directives")
     (define e-hydra1 (hash 'id 750312 'type 'hydralisk 'x 57.0 'y 51.0 'hp 90.0 'max-hp 90.0))
     (define ally-close-10 (mk-unit 'roach 56.0 51.0 #:id 750320))
     (check-equal? (plan-zerg-spellcaster-micro (list (first ravs-3) ally-close-10) (list e-hydra1) #:current-frame 5000)
                   '() "Cooldown-driven single-unit Bile volley must hold when ally sits within 1.2t of impact")
     ;; (d) Ghost prioritizes Snipe over non-shield EMP against 0-shield Viper/Infestor/Ravager/Corruptor
     (define gh-100 (mk-unit 'ghost 60.0 60.0 #:id 750401 #:energy 100.0))
     (define e-viper-0sh (hash 'id 750411 'type 'viper 'x 68.0 'y 60.0 'hp 150.0 'max-hp 150.0 'shields 0.0 'energy 150.0 'flying? #t))
     (check-equal? (map spell-directive-ability (plan-terran-spellcaster-micro (list gh-100) (list e-viper-0sh) #:current-frame 5000))
                   '(steady-targeting) "Ghost must prioritize Snipe over EMP against 0-shield Viper")
     ;; (e) Viper immediate <= 9.0t priority Abduct on Thor & 64t / <185e reliable Consume recharge
     (define vip-130 (hash-set (mk-unit 'viper 70.0 70.0 #:id 750501 #:energy 130.0) 'flying? #t))
     (define hyds-3 (list (mk-unit 'hydralisk 66.0 70.0 #:id 750502)
                          (mk-unit 'hydralisk 66.0 71.0 #:id 750503)
                          (mk-unit 'hydralisk 66.0 69.0 #:id 750504)))
     (define e-thor-2m (list (hash 'id 750511 'type 'thor 'x 78.0 'y 70.0 'hp 400.0 'max-hp 400.0)
                             (mk-unit 'marine 78.5 70.5 #:id 750512)
                             (mk-unit 'marine 78.5 69.5 #:id 750513)))
     (check-equal? (map spell-directive-ability (plan-zerg-spellcaster-micro (cons vip-130 hyds-3) e-thor-2m #:current-frame 5000))
                   '(abduct) "Viper at 130e must immediately Abduct Thor in <= 9.0t ahead of generic Blinding Cloud")
     (define vip-165 (hash-set (mk-unit 'viper 90.0 90.0 #:id 750520 #:energy 165.0) 'flying? #t))
     (define far-hatch (hash 'id 750521 'type 'hatchery 'x 40.0 'y 90.0 'hp 1500.0 'max-hp 1500.0 'build-progress 1.0))
     (check-equal? (map spell-directive-ability
                        (plan-zerg-spellcaster-micro (list vip-165) '() #:ally-buildings (list far-hatch) #:current-frame 5000))
                   '(viper-consume) "Peacetime Viper <185e must Consume friendly Hatchery within 64t"))

   ;; --------------------------------------------------------------------------
   ;; 13. Wave 46 Lane 2: Velocity-Led Ravager Bile + Ling Ignore, Oracle 16t/45s
   ;;     Stasis Cap, Raven 14t AAM Proximity, & On-Screen 13.5t GuardianShield
   ;; --------------------------------------------------------------------------
   (test-case "A single real worker in Bile splash is protected even during a Ling surround"
     (for ([sym '(drone drone-burrowed scv probe mule)])
       (define worker (mk-unit sym 50.86 50.0))
       (for ([ignore? '(#f #t)])
         (check-false (corrosive-bile-target-safe? 50.0 50.0 (list worker)
                                                    #:ignore-expendable-lings? ignore?))
         (check-true (corrosive-bile-target-safe? 51.8 50.0 (list worker)
                                                   #:ignore-expendable-lings? ignore?))))
     (for ([ally (list (mk-unit 'drone 50.0 50.0 #:hp 0)
                       (hash-set (mk-unit 'drone 50.0 50.0) 'is-hallucination #t)
                       (mk-unit 'zergling 50.0 50.0))])
       (check-true (corrosive-bile-target-safe? 50.0 50.0 (list ally))))
     (check-false (corrosive-bile-target-safe? 50.0 50.0 (list (mk-unit 'roach 50.0 50.0)
                                                                (mk-unit 'roach 50.5 50.0)))))

   (test-case "A mining Drone outside the squad blocks Bile without consuming the next safe cast"
     (define rav (mk-unit 'ravager 50.0 50.0))
     (define workers (list (mk-unit 'drone 55.0 50.8)))
     (define nearby (mk-unit 'roach 55.0 50.0))
     (define alternate (mk-unit 'roach 50.0 58.0))
     (define claims (make-spell-claims))
     (define (shots frame targets)
       (define fp (build-frame-perception frame (cons rav workers) '() targets '() #:race 'Zerg))
       (filter (lambda (d) (eq? (spell-directive-ability d) 'corrosive-bile))
               (step-pro-spellcaster-micro! (list rav) targets #:claims claims
                                             #:perception fp #:current-frame frame)))
     (check-equal? (shots 6000 (list nearby)) '())
     (define dirs (shots 6004 (list nearby alternate)))
     (check-equal? (length dirs) 1)
     (check-equal? (spell-directive-target-y (car dirs)) 58.0))

   (test-case "A melee wave chasing a unit can reach Bile before it lands"
     (define rav (mk-unit 'ravager 50.0 50.0))
     (define target (mk-unit 'roach 57.5 50.0))
     (define alternate (mk-unit 'roach 50.0 58.0))
     (define pack
       (for/list ([y '(49.8 50.2)])
         (hash-set* (mk-unit 'zergling 44.0 y)
                    'order-ability-id 23 'order-target-id (hash-ref target 'id))))
     (define (shots units targets [claims (make-spell-claims)] [f 6000])
       (define fp (build-frame-perception f (cons rav units) '() targets '() #:race 'Zerg))
       (for/list ([d (in-list (step-pro-spellcaster-micro! (list rav) targets
                                   #:claims claims #:current-frame f #:perception fp))]
                  #:when (eq? (spell-directive-ability d) 'corrosive-bile))
         (spell-directive-target-y d)))
     (define claims (make-spell-claims))
     (check-equal? (shots pack (list target) claims) '())
     (check-equal? (shots pack (list target alternate) claims 6004) '(58.0))
     (check-equal? (shots (reverse pack) (list alternate target)) '(58.0))
     (check-equal? (shots (cdr pack) (list target)) '(50.0))
     (for ([change (list (cons 'x 30.0) (cons 'order-target-id 0)
                         (cons 'is-hallucination #t) (cons 'order-ability-id 0))])
       (check-equal? (shots (cons (hash-set (car pack) (car change) (cdr change)) (cdr pack))
                            (list target))
                     '(50.0))))

   (test-case "Protect an approaching melee group on the final viewport click"
     (define rav (mk-unit 'ravager 50.0 50.0 #:id 760097))
     (define target (mk-unit 'roach 57.5 50.0))
     (define state (make-squad-ability-state))
     (define (shot frame x y)
       (define approaching
         (for/list ([py '(49.9 50.1)])
           (hash-set* (mk-unit 'baneling 49.0 py)
                      'order-ability-id 16 'order-target-x x 'order-target-y y)))
       (define fp (build-frame-perception frame (cons rav approaching) '() (list target) '() #:race 'Zerg))
       (define budget
         (make-default-fairplay-tactical-budget
          #:frame frame #:cam-x 45.0 #:cam-y 50.0 #:viewport-w 24.0 #:camera-fixated? #t))
       (define-values (batches _acted)
         (step-squad-abilities! state fp (squad-view 'main-army 'commit '(760097) #f 50.0 50.0 3.0 #f)
                                budget (make-order-ledger) #:max-batches 1))
       (for/list ([b (in-list batches)]
                  #:when (eq? (tactical-command-batch-ability-sym b) 'corrosive-bile))
         (tactical-command-batch-target-x b)))
     (check-equal? (shot 6000 57.5 50.0) '())
     (check-equal? (shot 6004 55.8 50.0) '())
     (check-equal? (shot 6008 45.0 50.0) '(56.75)))

   (test-case "Moving a cast inside the camera must not move it onto a miner"
     (define rav (mk-unit 'ravager 50.0 50.0 #:id 760099))
     (define tgt (mk-unit 'roach 57.5 50.0))
     (define (shot worker-x camera-x)
       (define fp (build-frame-perception 6000 (list rav (mk-unit 'drone worker-x 50.0)) '()
                                          (list tgt) '() #:race 'Zerg))
       (define budget
         (make-default-fairplay-tactical-budget
          #:frame 6000 #:cam-x camera-x #:cam-y 50.0 #:viewport-w 24.0 #:camera-fixated? #t))
       (define-values (batches _acted)
         (step-squad-abilities! (make-squad-ability-state) fp
                                (squad-view 'main-army 'commit '(760099) #f 50.0 50.0 3.0 #f)
                                budget (make-order-ledger) #:max-batches 1))
       (for/list ([b (in-list batches)]
                  #:when (eq? (tactical-command-batch-ability-sym b) 'corrosive-bile))
         (tactical-command-batch-target-x b)))
     (check-equal? (shot 56.3 50.0) '(57.5))
     (check-equal? (shot 55.0 45.0) '(56.75))
     (check-equal? (shot 56.3 45.0) '()))

   (test-case "Wave 46 Lane 2 (1): W46-OPEN-5a/O8c Velocity-led Ravager Bile with expendable Lings & multi-Ravager stagger"
     (define rav-a (mk-unit 'ravager 50.0 50.0 #:id 760101))
     (define rav-b (mk-unit 'ravager 50.0 51.0 #:id 760102))
     (define lings-wrap (list (mk-unit 'zergling 56.5 50.0 #:id 760111)
                              (mk-unit 'zergling 57.2 50.3 #:id 760112)
                              (mk-unit 'zergling 57.0 49.7 #:id 760113)))
     ;; Fast moving Stalker (vx=4.0 > 1.5 t/s) wrapped by 3 expendable allied Zerglings:
     ;; must NOT be vetoed by Lings and must lead impact by min(1.0, 0.25*4.0) = 1.0t!
     (define e-stalk-fast (hash 'id 760121 'type 'stalker 'x 57.0 'y 50.0 'vx 4.0 'vy 0.0
                                'hp 80.0 'max-hp 80.0 'shields 80.0 'max-shields 80.0))
     (define d-stalk (plan-zerg-spellcaster-micro (cons rav-a lings-wrap) (list e-stalk-fast) #:current-frame 6000))
     (check-equal? (map spell-directive-ability d-stalk) '(corrosive-bile)
                   "Moving Stalker wrapped by expendable Zerglings must trigger velocity-led CorrosiveBile")
     (check-true (> (spell-directive-target-x (first d-stalk)) 57.5)
                 "Velocity-led CorrosiveBile must lead moving Stalker forward along vx")
     ;; 2 moving Marines (vx=3.15 > 1.5 t/s, 1.0t apart <= 1.8t neighbor) wrapped by Lings:
     ;; 2 Ravagers stagger 2 Biles cleanly in one step!
     (define e-mars-fast (list (hash 'id 760131 'type 'marine 'x 56.5 'y 50.0 'vx 3.15 'vy 0.0 'hp 45.0 'max-hp 45.0)
                               (hash 'id 760132 'type 'marine 'x 56.5 'y 51.0 'vx 3.15 'vy 0.0 'hp 45.0 'max-hp 45.0)))
     (define d-mar2 (plan-zerg-spellcaster-micro (append (list rav-a rav-b) lings-wrap) e-mars-fast #:current-frame 6000))
     (check-equal? (length (filter (lambda (d) (eq? (spell-directive-ability d) 'corrosive-bile)) d-mar2)) 2
                   "2 Ravagers must stagger 2 velocity-led Biles onto moving Marines wrapped by expendable Lings"))

   (test-case "Wave 46 Lane 2 (2): W46-OPEN-5e Oracle 16t/45s Stasis cap + O8d Raven 14t AAM + O8e 13.5t Sentry GS"
     ;; (a) Oracle Stasis Ward: <=1 live trap in 16.0t, >=1008f (45s) global cd across Oracles, >=50e reserve
     (define cl-st (make-spell-claims))
     (define nex-st (list (mk-bldg 'nexus 32.0 32.0 #:id 760201) (mk-bldg 'nexus 58.0 32.0 #:id 760202)))
     (define ora-1-80 (mk-unit 'oracle 60.0 32.0 #:id 760211 #:energy 80.0 #:flying? #t))
     (define ora-1-110 (mk-unit 'oracle 60.0 32.0 #:id 760211 #:energy 110.0 #:flying? #t))
     (define ora-2-110 (mk-unit 'oracle 95.0 95.0 #:id 760212 #:energy 110.0 #:flying? #t))
     (define trap-12t (hash 'id 760219 'type 'oracle-stasis-trap 'x 72.0 'y 32.0 'hp 30.0 'max-hp 30.0))
     ;; 80e non-emergency Oracle skips Stasis to reserve >=50e for Revelation/PulsarBeam
     (check-equal? (plan-protoss-spellcaster-micro (list ora-1-80) '()
                                                   #:claims (make-spell-claims) #:current-frame 5000
                                                   #:ally-buildings nex-st #:choke-points '((63.0 . 32.0))
                                                   #:home-x 32.0 #:home-y 32.0 #:natural-x 58.0 #:natural-y 32.0)
                   '() "80e Oracle must reserve >=50e for Revelation/PulsarBeam and skip non-emergency Stasis")
     ;; Live OracleStasisTrap within 16.0t blocks new Stasis Ward even at 110e
     (check-false (ormap (lambda (d) (eq? (spell-directive-ability d) 'stasis-ward))
                         (plan-protoss-spellcaster-micro (list ora-1-110 trap-12t) '()
                                                         #:claims (make-spell-claims) #:current-frame 5000
                                                         #:ally-buildings nex-st #:choke-points '((63.0 . 32.0))
                                                         #:home-x 32.0 #:home-y 32.0 #:natural-x 58.0 #:natural-y 32.0))
                  "Live OracleStasisTrap within 16.0t must block duplicate regional Stasis Ward")
     ;; Oracle #1 casts at f=5000 -> Oracle #2 globally blocked at f=5500 (<1008f), allowed at f=6010 (>=1008f)
     (define d-st1 (plan-protoss-spellcaster-micro (list ora-1-110) '()
                                                   #:claims cl-st #:current-frame 5000
                                                   #:ally-buildings nex-st #:choke-points '((63.0 . 32.0))
                                                   #:home-x 32.0 #:home-y 32.0 #:natural-x 58.0 #:natural-y 32.0))
     (check-equal? (map spell-directive-ability d-st1) '(stasis-ward))
     (define d-st2-early (plan-protoss-spellcaster-micro (list ora-2-110) '()
                                                         #:claims cl-st #:current-frame 5500
                                                         #:ally-buildings nex-st #:choke-points '((97.0 . 95.0))
                                                         #:home-x 32.0 #:home-y 32.0 #:natural-x 58.0 #:natural-y 32.0))
     (check-false (ormap (lambda (d) (eq? (spell-directive-ability d) 'stasis-ward)) d-st2-early)
                  "Global 45s (1008f) Stasis Ward cooldown must block Oracle #2 at +500f")
     (define d-st2-ready (plan-protoss-spellcaster-micro (list ora-2-110) '()
                                                         #:claims cl-st #:current-frame 6010
                                                         #:ally-buildings nex-st #:choke-points '((97.0 . 95.0))
                                                         #:home-x 32.0 #:home-y 32.0 #:natural-x 58.0 #:natural-y 32.0))
     (check-equal? (map spell-directive-ability d-st2-ready) '(stasis-ward)
                   "Oracle #2 may cast Stasis Ward once >=1008f global cooldown elapses")
     ;; (b) O8d Raven AAM ally-proximity 14.0t (4 Marines at 13.2t from Tempest -> casts AAM!)
     (define rav-aam (mk-unit 'raven 85.0 80.0 #:id 760301 #:energy 100.0 #:flying? #t))
     (define ally-4-13t (for/list ([i (in-range 4)]) (mk-unit 'stalker 80.8 (+ 79.0 (* 0.5 i)) #:id (+ 760311 i))))
     (define e-temps-2 (list (mk-unit 'tempest 94.0 80.0 #:id 760321 #:flying? #t)
                             (mk-unit 'tempest 94.5 81.0 #:id 760322 #:flying? #t)))
     (define d-aam (plan-terran-spellcaster-micro (cons rav-aam ally-4-13t) e-temps-2
                                                  #:interference-matrix-researched? #f #:current-frame 7000))
     (check-equal? (map spell-directive-ability d-aam) '(anti-armor-missile)
                   "Raven must cast AAM when >=4 allied attackers sit within 14.0t (13.2t) of enemy Tempests")
     (check-false (ormap (lambda (d) (eq? (spell-directive-ability d) 'anti-armor-missile))
                         (plan-terran-spellcaster-micro (list rav-aam) e-temps-2
                                                        #:interference-matrix-researched? #f #:current-frame 7000))
                  "Solo Raven with 0 allied attackers in 14.0t must NOT cast AAM")
     ;; (c) O8e On-screen Sentry pre-impact GuardianShield at 13.0t (<=13.5t) vs Tempest
     (define sen-lr (mk-unit 'sentry 50.0 50.0 #:id 760401 #:energy 80.0))
     (define ally-lr (mk-unit 'stalker 52.0 50.0 #:id 760402))
     (define e-temp-13 (mk-unit 'tempest 63.0 50.0 #:id 760411 #:flying? #t))
     (check-equal? (map spell-directive-ability
                        (plan-protoss-spellcaster-micro (list sen-lr ally-lr) (list e-temp-13) #:current-frame 7000))
                   '(guardian-shield)
                   "Sentry must pop pre-impact GuardianShield at 13.0t (<=13.5t) against long-range Tempest"))

   (test-case "Score only targets within Storm after selecting the cast point"
     (define ht (mk-unit 'high-templar 60.0 60.0 #:id 89101 #:energy 80.0))
     (define (coverage offsets use-grid?)
       (define enemies
         (for/list ([dy (in-list offsets)] [id (in-naturals 89201)])
           (mk-unit 'viking-fighter 66.0 (+ 60.0 dy) #:id id #:flying? #t)))
       (define allies (list ht))
       (define fp (and use-grid? (build-frame-perception 12000 allies '() enemies '() #:race 'Protoss)))
       (for/list ([d (in-list (plan-protoss-spellcaster-micro
                               allies enemies #:perception fp
                               #:psi-storm-researched? #t #:current-frame 12000))]
                  #:when (eq? (spell-directive-ability d) 'psi-storm))
         (for/sum ([dy (in-list offsets)])
           (if (<= (+ (sqr (- 66.0 (spell-directive-target-x d)))
                      (sqr (- (+ 60.0 dy) (spell-directive-target-y d))))
                   (sqr 1.5))
               1 0))))
     (for ([grid? '(#f #t)])
       (check-equal? (coverage '(-1.95 0.0 1.95 4.0 5.0) grid?) '(2))
       ;; The broader search alone covers two here. Keep the tighter center.
       (check-equal? (coverage '(-3.0 -1.75 0.0 0.75 3.0) grid?) '(3))
       (check-equal? (coverage '(-1.4 0.0 1.4) grid?) '(3))
       (check-equal? (coverage '(-1.2 1.2) grid?) '(2))
       (check-equal? (coverage '(-1.8 1.8) grid?) '())))

   ;; --------------------------------------------------------------------------
   ;; 14. Wave 51 Lane 4 (W51-P1-3): Sentry 75e GS Reserve & <=14t On/Off-Screen
   ;;     GS Cast + High Templar <=10.5t PsiStorm Priority Before Feedback/Retreat
   ;; --------------------------------------------------------------------------
   (test-case "W51-P1-3: Sentry reserves 75e for GS ahead of Hallucination, fires GS <=14t on/off-screen, & >=75e HT Storms Bio <=10.5t before Feedback/retreat (#5186379)"
     ;; (a) 105e Sentry in active 'commit/'home-defense combat squad (#:combat-squad-active? #t) reserves 75e
     ;;     for GuardianShield ahead of peacetime/entropy Hallucination even when enemies are momentarily in fog!
     (define sen-105-c (mk-unit 'sentry 60.0 60.0 #:id 770101 #:energy 105.0))
     (define stk-c     (mk-unit 'stalker 63.0 60.0 #:id 770102))
     (check-equal? (plan-protoss-spellcaster-micro (list sen-105-c stk-c) '()
                                                   #:current-frame 6000
                                                   #:owm-enemy-staleness-sec 90.0
                                                   #:owm-tech-entropy 0.95
                                                   #:combat-squad-active? #t)
                   '()
                   "W51-P1-3: 105e Sentry in active commit/home-defense squad must reserve 75e for GS ahead of Hallucination")
     ;; (b) 80e Sentry with combat ally <=5t fires GuardianShield cleanly when ranged Marines sit at 13.2t (<=14.0t)!
     (define sen-80-14 (mk-unit 'sentry 60.0 60.0 #:id 770103 #:energy 80.0))
     (define mars-132 (list (mk-unit 'marine 73.2 59.6 #:id 770901)
                            (mk-unit 'marine 73.2 60.4 #:id 770902)))
     (check-equal? (map spell-directive-ability
                        (plan-protoss-spellcaster-micro (list sen-80-14 stk-c) mars-132 #:current-frame 6100))
                   '(guardian-shield)
                   "W51-P1-3: Sentry fires GuardianShield cleanly when >=2 ranged Marines sit at 13.2t (<=14.0t)")
     ;; (c) Off-screen bound-CG NoTarget 76 (guardian-shield) fires via step-squad-micro! at 13.2t (<=14.0t)
     (define reg-gs-off (make-squad-registry))
     (hash-set! (squad-registry-tag-owner reg-gs-off) 770103 'main-army)
     (hash-set! (squad-registry-tag-owner reg-gs-off) 770102 'main-army)
     (define fp-gs-off (build-frame-perception 6150 (list sen-80-14 stk-c) '() mars-132 '() #:race 'Protoss))
     (define sv-gs-off (squad-view 'main-army 'commit '(770103 770102) #f 61.5 60.0 4.0 #f))
     ;; Camera is parked far away at (32, 32) so Sentry @(60, 60) is off-screen!
     (define bud-gs-off
       (make-default-fairplay-tactical-budget
        #:frame 6150 #:cam-x 32.0 #:cam-y 32.0 #:camera-fixated? #t #:max-onscreen-batches 3 #:max-offscreen-batches 2))
     (define bs-gs-off
       (step-squad-micro! reg-gs-off (make-squad-ability-state) fp-gs-off (list sv-gs-off) bud-gs-off (make-order-ledger)))
     (define off-gs-b (findf (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'guardian-shield)) bs-gs-off))
     (check-not-false off-gs-b
                      "W51-P1-3: Off-screen bound-CG Sentry must emit NoTarget guardian-shield (76) at 13.2t (<=14.0t)")
     (check-false (tactical-command-batch-requires-viewport? off-gs-b)
                  "W51-P1-3: Off-screen Sentry GuardianShield uses bound-CG NoTarget (requires-viewport?=#f)")
     ;; (d) Open-field 65e Sentry facing ranged Bio (no close melee dive) holds ForceField to reach 75e for GS
     (define sen-65-hold (mk-unit 'sentry 60.0 60.0 #:id 770104 #:energy 65.0))
     (define bio-9t (list (mk-unit 'marine 69.0 59.5 #:id 770911)
                          (mk-unit 'marine 69.0 60.0 #:id 770912)
                          (mk-unit 'marauder 69.0 60.5 #:id 770913)))
     (check-false (ormap (lambda (d) (eq? (spell-directive-ability d) 'force-field))
                         (plan-protoss-spellcaster-micro (list sen-65-hold stk-c) bio-9t
                                                         #:home-x 20.0 #:home-y 20.0 #:natural-x 35.0 #:natural-y 20.0
                                                         #:current-frame 6200))
                  "W51-P1-3: Open-field 65e Sentry facing ranged Bio holds ForceField so energy reaches 75e for GuardianShield")
     ;; (e) HT PsiStorm priority (#5186379): 80e HT casts PsiStorm on >=3 Bio at 9.8t (<=10.5t) BEFORE Feedback on Medivac or Archon merge!
     (define ht-80-a (mk-unit 'high-templar 60.0 60.0 #:id 770201 #:energy 80.0))
     (define ht-30-b (mk-unit 'high-templar 61.0 60.0 #:id 770202 #:energy 30.0))
     (define bio-98t (list (mk-unit 'marine 69.8 59.5 #:id 770921)
                           (mk-unit 'marine 69.8 60.0 #:id 770922)
                           (mk-unit 'marauder 69.8 60.5 #:id 770923)
                           (hash-set* (mk-unit 'medivac 71.0 60.0 #:id 770924 #:energy 120.0) 'flying? #t)))
     (define d-ht-st
       (plan-protoss-spellcaster-micro (list ht-80-a ht-30-b) bio-98t
                                       #:psi-storm-researched? #t #:current-frame 12000))
     (check-true (ormap (lambda (d) (and (= (spell-directive-caster-tag d) 770201)
                                         (eq? (spell-directive-ability d) 'psi-storm)))
                        d-ht-st)
                 "W51-P1-3 (#5186379): Healthy 80e HT must immediately cast PsiStorm on Bio cluster at 9.8t (<=10.5t) ahead of Medivac Feedback/Archon")
     ;; (f) Even during active 'retreat disengagement, on-screen 80e HT casts PsiStorm on Bio cluster <=10.5t before stepping back!
     (define reg-ht-ret (make-squad-registry))
     (define zeals-ret (for/list ([i (in-range 4)]) (mk-unit 'zealot 62.0 (+ 59.0 (* 0.5 i)) #:id (+ 770210 i))))
     (define ret-pool (cons ht-80-a zeals-ret))
     (define ret-tags (map (lambda (u) (hash-ref u 'id)) ret-pool))
     (for ([t (in-list ret-tags)]) (hash-set! (squad-registry-tag-owner reg-ht-ret) t 'main-army))
     (define sq-ht-ret (hash-ref (squad-registry-squads reg-ht-ret) 'main-army))
     (set-squad-record-state! sq-ht-ret 'retreat)
     (set-squad-record-anchor-x! sq-ht-ret 32.0)
     (set-squad-record-anchor-y! sq-ht-ret 32.0)
     (define fp-ht-ret (build-frame-perception 12100 ret-pool '() bio-98t '() #:race 'Protoss))
     (define sv-ht-ret (squad-view 'main-army 'retreat ret-tags #f 61.5 60.0 10.0 #f))
     (define bud-ht-ret
       (make-default-fairplay-tactical-budget
        #:frame 12100 #:cam-x 65.0 #:cam-y 60.0 #:camera-fixated? #t
        #:focused-squad-id 'main-army #:max-onscreen-batches 3 #:max-offscreen-batches 1))
     (define bs-ht-ret
       (step-squad-micro! reg-ht-ret (make-squad-ability-state) fp-ht-ret (list sv-ht-ret) bud-ht-ret (make-order-ledger)
                          #:ally-upgrades '(psi-storm)))
     (check-not-false (ormap (lambda (b) (and (eq? (tactical-command-batch-ability-sym b) 'psi-storm)
                                              (memv 770201 (tactical-command-batch-unit-tags b))))
                             bs-ht-ret)
                      "W51-P1-3 (#5186379): 80e HT in 'retreat disengagement casts PsiStorm on Bio cluster <=10.5t before walking away"))

   ;; --------------------------------------------------------------------------
   ;; 16. Wave 52 Lane 3: W52-P0-2 Queen Stacked Injects + Creep Protection &
   ;;     W52-P1-5 Viper Proactive <150e Consume + 11.0t High-Value Abduct
   ;; --------------------------------------------------------------------------
   (test-case "An inject Queen on camera can save small defenders during a rush"
     (define (rush-batches en tags #:hurt [hp 10.0] #:kind [kind 'drone] #:foes [n 14] #:distance [dist 5.0])
       (define q (mk-unit 'queen 34.0 32.0 #:id 111 #:energy en))
       (define h (mk-bldg 'hatchery 32.0 32.0 #:id 201))
       (define ally (mk-unit kind 35.0 33.0 #:hp hp #:id 301))
       (define guard (mk-unit 'zergling 34.0 33.0 #:id 401))
       (define foes (for/list ([i (in-range n)]) (mk-unit 'zergling (+ 34.0 dist) (+ 32.0 (/ i 10.0)))))
       (define fp (build-frame-perception 4000 (list q ally guard) (list h) foes '() #:race 'Zerg))
       (define bud (make-default-fairplay-tactical-budget
                    #:frame 4000 #:cam-x 34.0 #:cam-y 32.0 #:camera-fixated? #t #:max-onscreen-batches 2))
       (define-values (bs _acted)
         (step-squad-abilities! (make-squad-ability-state) fp
                                (squad-view 'home-defense 'commit tags #f 34.0 32.0 3.0 #f)
                                bud (make-order-ledger)
                                #:owner-lookup (lambda (uid) 'home-defense)
                                #:max-batches 2))
       (map tactical-command-batch-ability-sym bs))
     ;; A Queen may be on screen without being part of the selected squad.
     (for* ([tags '((111 301 401) (401 301))] [en '(50.0 75.0)])
       (for ([kind '(drone zergling)])
         (check-equal? (rush-batches en tags #:kind kind) '(transfusion)))
       (check-equal? (rush-batches en tags #:hurt 35.0) '())
       (check-equal? (rush-batches en tags #:foes 1) '())
       (check-equal? (rush-batches 25.0 tags) '()))
     (check-equal? (rush-batches 50.0 '(111 301 401) #:distance 30.0) '(inject-larva)))

   (test-case "A healthy Hatchery does not reserve a heal, but an injured Roach gets priority"
     (define q (mk-unit 'queen 34.0 32.0 #:id 111 #:energy 50.0))
     (define h (mk-bldg 'hatchery 32.0 32.0 #:id 201))
     (define drone (mk-unit 'drone 35.0 33.0 #:id 301 #:hp 10.0))
     (define (orders snapshot? type hp)
       (define allies (list q drone (mk-unit 'roach 34.0 31.0 #:id 402 #:hp hp)))
       (define enemies (for/list ([i (in-range 4)]) (mk-unit type 39.0 32.0)))
       (define fp (and snapshot? (build-frame-perception 4000 allies (list h) enemies '() #:race 'Zerg)))
       (for/list ([d (in-list (plan-zerg-spellcaster-micro
                               allies enemies #:ally-buildings (list h) #:inject-queen-tags '(111)
                               #:current-frame 4000 #:perception fp))])
         (list (spell-directive-ability d) (spell-directive-target-tag d))))
     (for ([snapshot? '(#t #f)])
       (check-equal? (orders snapshot? 'zergling 145.0) '((transfusion 301)))
       (check-equal? (orders snapshot? 'zergling 50.0) '((transfusion 402)))
       (check-equal? (orders snapshot? 'overlord 145.0) '((inject-larva 201)))))

   (test-case "W52-P0-2: Queen >=50e stacks inject (<=2) on already-injected Hatchery and blocks Creep Tumor theft while nearby Hatchery <=24t is unstacked"
     ;; (a) 55e Inject Queen next to ALREADY-injected Hatchery (buff queen-spawn-larva-timer, <19 larvae, stack 1)
     ;;     must cast stacked inject-larva (NOT blocked by queen-spawn-larva-timer and NOT casting spawn-creep-tumor)!
     (define h-inj1 (hash-set* (mk-bldg 'hatchery 32.0 32.0 #:id 780101 #:hp 1500.0 #:max-hp 1500.0)
                               'buffs '(queen-spawn-larva-timer)))
     (define q-55 (mk-unit 'queen 34.0 32.0 #:id 780111 #:energy 55.0))
     (define d-q55
       (plan-zerg-spellcaster-micro (list q-55) '()
                                    #:ally-buildings (list h-inj1)
                                    #:inject-queen-tags '(780111)
                                    #:current-frame 6000))
     (check-equal? (map spell-directive-ability d-q55) '(inject-larva)
                   "W52-P0-2: >=50e Inject Queen must stack inject onto already-injected Hatchery (<2 stacks, <19 larvae)")
     (check-equal? (spell-directive-target-tag (first d-q55)) 780101)

     ;; (b) 75e Queen NOT in inject-queen-tags (simulating squad-abilities omitting >=75e Queens) next to
     ;;     an injected stack-1 Hatchery must STILL stack inject-larva ahead of spawn-creep-tumor!
     (define q-75 (mk-unit 'queen 34.0 32.0 #:id 780112 #:energy 75.0))
     (define d-q75
       (plan-zerg-spellcaster-micro (list q-75) '()
                                    #:ally-buildings (list h-inj1)
                                    #:inject-queen-tags '()
                                    #:current-frame 6010))
     (check-equal? (map spell-directive-ability d-q75) '(inject-larva)
                   "W52-P0-2: >=75e home Queen must stack inject-larva ahead of spawn-creep-tumor")

     ;; (c) 40e home Queen near injected stack-1 Hatchery holds energy (NO creep tumor theft!)
     (define q-40 (mk-unit 'queen 34.0 32.0 #:id 780113 #:energy 40.0))
     (check-equal? (plan-zerg-spellcaster-micro (list q-40) '()
                                                #:ally-buildings (list h-inj1)
                                                #:inject-queen-tags '(780113)
                                                #:current-frame 6020)
                   '()
                   "W52-P0-2: 40e home Queen must hold energy for next/stacked inject instead of dumping Creep Tumor")

     ;; (d) Once Hatchery is at 2 stacks: 55e Queen holds >=50e (no tumor), while 80e Queen (>=75e) CAN drop Creep Tumor!
     (define h-inj2 (hash-set* h-inj1 'inject-stack-count 2))
     (check-equal? (plan-zerg-spellcaster-micro (list q-55) '()
                                                #:ally-buildings (list h-inj2)
                                                #:inject-queen-tags '(780111)
                                                #:current-frame 6030)
                   '()
                   "W52-P0-2: Hatchery at 2 stacks must NOT queue a 3rd inject, and 55e pinned Queen keeps >=50e reserve")
     (define q-80 (mk-unit 'queen 34.0 32.0 #:id 780114 #:energy 80.0))
     (check-equal? (map spell-directive-ability
                        (plan-zerg-spellcaster-micro (list q-80) '()
                                                     #:ally-buildings (list h-inj2)
                                                     #:inject-queen-tags '(780114)
                                                     #:current-frame 6040))
                   '(spawn-creep-tumor)
                   "W52-P0-2: >=75e Queen after all nearby Hatcheries are injected+stacked (>=2) may drop Creep Tumor"))

   (test-case "W52-P1-5: <150e Viper proactively Consumes healthy (>450 HP) Hatchery/Evo out of AA fire (>10t) and Abducts high-value Tank/Colossus/Tempest/BC in 11.0t envelope"
     ;; (a) 135e Viper (NOT <75e!) out of enemy AA (>10t from Marine at 14.0t) immediately Consumes healthy Evo Chamber (750 HP)
     (define vip-135 (mk-unit 'viper 50.0 50.0 #:id 780201 #:energy 135.0 #:flying? #t))
     (define evo-750 (mk-bldg 'evolution-chamber 30.0 50.0 #:id 780210 #:hp 750.0 #:max-hp 750.0)) ; 20.0t away, >450 HP
     (define mar-14  (mk-unit 'marine 64.0 50.0 #:id 780290)) ; 14.0t away (>10.0t AA clearance)
     (define d-v135
       (plan-zerg-spellcaster-micro (list vip-135) (list mar-14)
                                    #:ally-buildings (list evo-750)
                                    #:current-frame 11000))
     (check-equal? (map spell-directive-ability d-v135) '(viper-consume)
                   "W52-P1-5: 135e (<150e) Viper >10t from enemy AA must proactively Consume healthy Evo Chamber to enter fights at 150-200e")
     (check-equal? (spell-directive-target-tag (first d-v135)) 780210)

     ;; (b) Same 135e Viper with enemy AA Marine inside <=10t (8.5t) must NOT Consume under AA fire
     (define mar-85 (mk-unit 'marine 58.5 50.0 #:id 780291))
     (check-equal? (plan-zerg-spellcaster-micro (list vip-135) (list mar-85)
                                                #:ally-buildings (list evo-750)
                                                #:current-frame 11020)
                   '()
                   "W52-P1-5: <150e Viper must NOT Consume when enemy AA sits <=10t away")

     ;; (c) 80e Viper with allied DPS within <=12t aggressively Abducts high-value Sieged Tank, Colossus, Tempest & BC at 10.2t (<=11.0t envelope)!
     (define vip-80 (mk-unit 'viper 50.0 50.0 #:id 780202 #:energy 80.0 #:flying? #t))
     (define hyds-12t (list (mk-unit 'hydralisk 41.0 49.5 #:id 780220)
                            (mk-unit 'hydralisk 41.0 50.5 #:id 780221))) ; 9.0t <= 12.0t behind Viper (ground+air DPS)
     (for ([spec (in-list (list (list 'siege-tank-sieged #f 780281)
                                (list 'colossus          #f 780282)
                                (list 'tempest           #t 780283)
                                (list 'battlecruiser     #t 780284)))])
       (define esym (first spec))
       (define efly? (second spec))
       (define eid (third spec))
       (define tgt (mk-unit esym 60.2 50.0 #:id eid #:flying? efly?)) ; 10.2t (<=11.0t scan envelope)
       (define dirs
         (plan-zerg-spellcaster-micro (cons vip-80 hyds-12t) (list tgt) #:current-frame 11100))
       (check-equal? (map spell-directive-ability dirs) '(abduct)
                     (format "W52-P1-5: 80e Viper with <=12t allied DPS must Abduct ~a at 10.2t (<=11.0t)" esym))
       (check-equal? (spell-directive-target-tag (first dirs)) eid)))

   ;; --------------------------------------------------------------------------
   ;; 17. Wave 55 Lane 3: W55-P1-5A Distant 20t Queen Dynamic Walk Dedup &
   ;;     W55-P1-5B 3-4 Vipers <165e Spread Consume + Tank/Colossus Abduct/BC
   ;; --------------------------------------------------------------------------
   (test-case "W55-P1-5A: Distant 20t Queen en-route with 251 is NOT double-commanded mid-walk & dynamic claim TTL holds >=140f"
     (define h-far (mk-bldg 'hatchery 52.0 32.0 #:id 790101 #:hp 1500.0 #:max-hp 1500.0))
     (define q-far1 (mk-unit 'queen 32.0 32.0 #:id 790111 #:energy 35.0)) ; 20.0t away
     (define q-far2 (mk-unit 'queen 31.0 32.0 #:id 790112 #:energy 35.0)) ; 21.0t away
     (define cl-inj (make-spell-claims))
     ;; Initial dispatch at f=16000 claims Hatchery 790101 for dynamic TTL = min(168, ceil(20/0.14)+32) = 168f
     (define d0 (plan-zerg-spellcaster-micro (list q-far1 q-far2) '()
                                             #:ally-buildings (list h-far)
                                             #:claims cl-inj
                                             #:current-frame 16000))
     (check-equal? (map spell-directive-ability d0) '(inject-larva)
                   "W55-P1-5A: Exactly 1 distant Queen claims uninjected Hatchery at f=16000")
     ;; At f=16100 (+100f > old 64f TTL!), Hatchery is still claimed by dynamic 168f TTL AND q-far1 has order 251 -> 0 dup!
     (define q-far1-walk (hash-set* q-far1 'x 46.0 'order-ability-id 251 'order-target-id 790101))
     (check-equal? (plan-zerg-spellcaster-micro (list q-far1-walk q-far2) '()
                                                #:ally-buildings (list h-far)
                                                #:claims cl-inj
                                                #:current-frame 16100)
                   '()
                   "W55-P1-5A: Distant 20t Queen walking at +100f with order 251 must NOT be double-commanded or duplicated by 2nd Queen")
     ;; Even with fresh claims (e.g. >168f off-creep walk), active order-ability-id 251 targeting 790101 blocks 2nd Queen!
     (check-equal? (plan-zerg-spellcaster-micro (list q-far1-walk q-far2) '()
                                                #:ally-buildings (list h-far)
                                                #:current-frame 16200)
                   '()
                   "W55-P1-5A: Any live Queen actively walking with order 251 targeting Hatchery 790101 blocks duplicate 251"))

   (test-case "W55-P1-5B: 3-4 Vipers <165e behind friendly army (>8.5t AA) spread Consume across distinct >350 HP structures & dismantle Tank/Colossus lines"
     ;; (a) 4 Vipers at 155e (<165e) behind friendly Hydras at 9.2t (>8.5t) from enemy Marine AA:
     ;;     must proactively Consume 4 DISTINCT healthy >350 HP structures (Hatchery, Evo, Extractor, 400-HP Spore)!
     (define v1 (mk-unit 'viper 50.0 50.0 #:id 790201 #:energy 155.0 #:flying? #t))
     (define v2 (mk-unit 'viper 50.5 50.0 #:id 790202 #:energy 158.0 #:flying? #t))
     (define v3 (mk-unit 'viper 50.0 50.5 #:id 790203 #:energy 160.0 #:flying? #t))
     (define v4 (mk-unit 'viper 50.5 50.5 #:id 790204 #:energy 162.0 #:flying? #t))
     (define screen-hyds (list (mk-unit 'hydralisk 54.0 49.5 #:id 790220)
                               (mk-unit 'hydralisk 54.0 50.5 #:id 790221)))
     (define mar-92 (mk-unit 'marine 59.2 50.0 #:id 790290)) ; 9.2t from Vipers (>8.5t behind friendly army, <10.0t solo)
     (define h-1500 (mk-bldg 'hatchery 20.0 50.0 #:id 790211 #:hp 1500.0 #:max-hp 1500.0))
     (define e-750  (mk-bldg 'evolution-chamber 18.0 50.0 #:id 790212 #:hp 750.0 #:max-hp 750.0))
     (define x-500  (mk-bldg 'extractor 16.0 50.0 #:id 790213 #:hp 500.0 #:max-hp 500.0))
     (define s-400  (mk-bldg 'spore-crawler 14.0 50.0 #:id 790214 #:hp 400.0 #:max-hp 400.0)) ; 36t <= 52t, >350 HP
     (define d-4v
       (plan-zerg-spellcaster-micro (append (list v1 v2 v3 v4) screen-hyds) (list mar-92)
                                    #:ally-buildings (list h-1500 e-750 x-500 s-400)
                                    #:current-frame 14000))
     (check-equal? (length d-4v) 4
                   "W55-P1-5B: All 4 <165e Vipers behind friendly army (>8.5t AA) must proactively Consume within 52t")
     (check-equal? (map spell-directive-ability d-4v) '(viper-consume viper-consume viper-consume viper-consume))
     (check-equal? (length (remove-duplicates (map spell-directive-target-tag d-4v))) 4
                   (format "W55-P1-5B: 4 Vipers must spread across 4 distinct structures (Hatch/Evo/Extractor/Spore), got ~s"
                           (map spell-directive-target-tag d-4v)))

     ;; (b) Solo unscreened Viper (0 friendly combat units) at 9.2t (<10.0t) from Marine AA must STILL hold off Consume!
     (check-equal? (plan-zerg-spellcaster-micro (list v1) (list mar-92)
                                                #:ally-buildings (list h-1500)
                                                #:current-frame 14010)
                   '()
                   "W55-P1-5B: Solo unscreened Viper without friendly army still respects 10.0t AA clearance")

     ;; (c) 3 Vipers vs 2 clumped Sieged Tanks + 1 Colossus at 11.2t (<=11.5t) cleanly cast Blinding Cloud + Abduct!
     (define vc1 (mk-unit 'viper 50.0 50.0 #:id 790301 #:energy 175.0 #:flying? #t))
     (define vc2 (mk-unit 'viper 50.5 50.0 #:id 790302 #:energy 175.0 #:flying? #t))
     (define vc3 (mk-unit 'viper 50.0 50.5 #:id 790303 #:energy 100.0 #:flying? #t))
     (define hyds-3 (list (mk-unit 'hydralisk 44.0 49.0 #:id 790320)
                          (mk-unit 'hydralisk 44.0 50.0 #:id 790321)
                          (mk-unit 'hydralisk 44.0 51.0 #:id 790322)))
     (define tank-a (mk-unit 'siege-tank-sieged 60.0 49.0 #:id 790381)) ; 10.0t, clumped with tank-b (2.0t apart)
     (define tank-b (mk-unit 'siege-tank-sieged 60.0 51.0 #:id 790382))
     (define col-c  (mk-unit 'colossus 61.2 50.0 #:id 790383)) ; 11.2t (<=11.5t high-value Abduct envelope!)
     (define d-3v-fight
       (plan-zerg-spellcaster-micro (append (list vc1 vc2 vc3) hyds-3) (list tank-a tank-b col-c)
                                    #:current-frame 14100))
     (define fight-abs (map spell-directive-ability d-3v-fight))
     (check-true (and (memq 'blinding-cloud fight-abs) #t)
                 (format "W55-P1-5B: 3 Vipers vs clumped Sieged Tanks + Colossus must cast Blinding Cloud (got ~s)" fight-abs))
     (check-true (and (memq 'abduct fight-abs) #t)
                 (format "W55-P1-5B: 3 Vipers vs clumped Sieged Tanks + Colossus must Abduct high-value Colossus/Tank (got ~s)" fight-abs)))

   ;; --------------------------------------------------------------------------
   ;; W56-P1-5B & W56-P1-5C: Ravager Bile Cadence, Ghost Snipe, Infestor Neural
   ;; --------------------------------------------------------------------------
   (test-case "W56-P1-5B: Ready >=4 Ravager cohort fires full static & velocity-led CorrosiveBile volleys cleanly"
     ;; (a) 5 ready Ravagers vs 400 HP Bunker + 175 HP Sieged Tank within 9.0t: all 5 fire Biles in 1 step
     (define ravs-5
       (for/list ([i (in-range 5)])
         (mk-unit 'ravager 50.0 (+ 48.0 (* 1.0 i)) #:id (+ 801001 i))))
     (define e-tank-bunk
       (list (hash 'id 801051 'type 'siege-tank-sieged 'x 57.5 'y 50.0 'hp 175.0 'max-hp 175.0)
             (hash 'id 801052 'type 'bunker 'x 57.5 'y 52.5 'hp 400.0 'max-hp 400.0)))
     (define d-rav5 (plan-zerg-spellcaster-micro ravs-5 e-tank-bunk #:current-frame 17000))
     (check-equal? (length (filter (lambda (d) (eq? (spell-directive-ability d) 'corrosive-bile)) d-rav5)) 5
                   (format "W56-P1-5B: 5 ready Ravagers vs Tank + Bunker must emit 5 CorrosiveBiles, got ~s"
                           (map spell-directive-ability d-rav5)))
     ;; (b) 4 ready Ravagers vs 2 distinct moving ranged clusters (3 Marauders + 3 Stalkers): all 4 emit velocity-led Biles
     (define ravs-4 (take ravs-5 4))
     (define e-moving-2cl
       (list (hash 'id 801061 'type 'marauder 'x 56.5 'y 48.0 'vx 3.0 'vy 0.0 'hp 125.0 'max-hp 125.0)
             (hash 'id 801062 'type 'marauder 'x 56.8 'y 48.4 'vx 3.0 'vy 0.0 'hp 125.0 'max-hp 125.0)
             (hash 'id 801063 'type 'marauder 'x 56.5 'y 48.8 'vx 3.0 'vy 0.0 'hp 125.0 'max-hp 125.0)
             (hash 'id 801064 'type 'stalker  'x 56.5 'y 53.0 'vx 3.2 'vy 0.0 'hp 80.0 'max-hp 80.0 'shields 80.0 'max-shields 80.0)
             (hash 'id 801065 'type 'stalker  'x 56.8 'y 53.4 'vx 3.2 'vy 0.0 'hp 80.0 'max-hp 80.0 'shields 80.0 'max-shields 80.0)
             (hash 'id 801066 'type 'stalker  'x 56.5 'y 53.8 'vx 3.2 'vy 0.0 'hp 80.0 'max-hp 80.0 'shields 80.0 'max-shields 80.0)))
     (define d-rav4-mv (plan-zerg-spellcaster-micro ravs-4 e-moving-2cl #:current-frame 17020))
     (check-equal? (length (filter (lambda (d) (eq? (spell-directive-ability d) 'corrosive-bile)) d-rav4-mv)) 4
                   (format "W56-P1-5B: 4 ready Ravagers vs moving Marauder+Stalker clumps must emit 4 velocity-led Biles, got ~s"
                           (map spell-directive-ability d-rav4-mv)))
     (check-true (> (/ (apply + (map spell-directive-target-x d-rav4-mv)) (length d-rav4-mv)) 57.1)
                 "W56-P1-5B: Moving ranged clump Biles must lead forward along positive vx"))

   (test-case "Shroud covers the approach to an air fight without making its caster walk"
     (define (cast center enemy-x [kind 'hydralisk])
       (define inf (mk-unit 'infestor 50.0 50.0 #:energy 120.0))
       (define guards
         (for/list ([y '(50.0 48.75 51.25 47.5 52.5)])
           (mk-unit kind center y)))
       (define enemies
         (for/list ([y '(50.0 47.0 53.0)])
           (mk-unit 'carrier enemy-x y #:flying? #t)))
       (define orders
         (plan-zerg-spellcaster-micro (cons inf guards) enemies
                                      #:neural-parasite-researched? #f #:current-frame 600))
       (define shroud (findf (lambda (d) (eq? 'microbial-shroud (spell-directive-ability d))) orders))
       (check-not-false shroud)
       (define x (spell-directive-target-x shroud))
       (define y (spell-directive-target-y shroud))
       (check-true (<= (dist2d 50.0 50.0 x y) (sc2-spell-cast-range 'microbial-shroud)))
       (check-true (> (count (lambda (a)
                               (<= (dist2d x y (hash-ref a 'x) (hash-ref a 'y))
                                   (sc2-spell-effect-radius 'microbial-shroud))) guards)
                      (/ (length guards) 2)))
       x)
     (check-true (> (cast 54.0 65.0) 54.0))
     (check-true (< (cast 46.0 35.0) 46.0))
     (check-equal? (cast 54.0 60.0) 54.0)
     (check-equal? (cast 54.0 65.0 'roach) 54.0))

   (test-case "Concurrent Shrouds follow the local fleet on opposite approaches"
     (define allies
       (append-map
        (lambda (y)
          (cons (mk-unit 'infestor 50.0 y #:energy 120.0)
                (for/list ([dy '(0.0 -1.0 1.0 -2.0 2.0)])
                  (mk-unit 'hydralisk 50.0 (+ y dy))))) '(50.0 80.0)))
     (define ships
       (append-map
        (lambda (x y)
          (for/list ([dy '(0.0 -2.5 2.5)])
            (mk-unit 'carrier x (+ y dy) #:flying? #t))) '(65.0 35.0) '(50.0 80.0)))
     (define orders
       (plan-zerg-spellcaster-micro allies ships
                                    #:neural-parasite-researched? #f #:current-frame 600))
     (define clouds
       (sort (filter (lambda (d) (eq? 'microbial-shroud (spell-directive-ability d))) orders)
             < #:key spell-directive-target-y))
     (check-equal? (length clouds) 2)
     (check-true (> (spell-directive-target-x (first clouds)) 50.0))
     (check-true (< (spell-directive-target-x (second clouds)) 50.0)))

   (test-case "W56-P1-5C: Ghost Snipe vs Zerg bio (Ultralisk/BroodLord/Lurker/Overseer) & Infestor NeuralParasite vs Capitals/Siege"
     ;; (a) Ghost >= 50e behind Marines casts Snipe on Ultralisk, BroodLord, Lurker (even with nearby Creep Tumor!)
     (define gh-55 (mk-unit 'ghost 60.0 60.0 #:id 802001 #:energy 55.0))
     (define gh-100 (mk-unit 'ghost 60.0 60.0 #:id 802002 #:energy 100.0))
     (define screen-mars (list (mk-unit 'marine 64.0 59.5 #:id 802010)
                               (mk-unit 'marine 64.0 60.5 #:id 802011)))
     (define e-tumor-near (mk-bldg 'creep-tumor-burrowed 61.5 60.0 #:id 802080 #:hp 50.0 #:max-hp 50.0))
     (for ([t-spec (in-list '((ultralisk 500.0 #f) (brood-lord 225.0 #t) (lurker-burrowed 200.0 #f) (overseer 200.0 #t)))])
       (define tsym (first t-spec))
       (define thp (second t-spec))
       (define tfly? (third t-spec))
       (define e-tgt (hash 'id 802090 'type tsym 'x 68.5 'y 60.0 'hp thp 'max-hp thp 'shields 0.0 'energy 100.0 'flying? tfly?))
       (define d-sn (plan-terran-spellcaster-micro (cons gh-100 screen-mars) (list e-tgt)
                                                   #:enemy-buildings (list e-tumor-near)
                                                   #:current-frame 18000))
       (check-equal? (map spell-directive-ability d-sn) '(steady-targeting)
                     (format "W56-P1-5C: Ghost must Snipe ~a even near enemy Creep Tumor (got ~s)" tsym d-sn))
       (check-equal? (spell-directive-target-tag (first d-sn)) 802090))
     ;; Ghost at 55e (below 75e EMP) still casts Snipe cleanly on Ultralisk
     (define e-ultra-55 (hash 'id 802091 'type 'ultralisk 'x 68.0 'y 60.0 'hp 500.0 'max-hp 500.0 'shields 0.0))
     (check-equal? (map spell-directive-ability (plan-terran-spellcaster-micro (list gh-55) (list e-ultra-55) #:current-frame 18010))
                   '(steady-targeting)
                   "W56-P1-5C: 55e Ghost (>=50e) casts Snipe on Ultralisk")
     ;; (b) Ghost at 100e STILL prioritizes EMP against Protoss shielded High Templars
     (define e-hts-2 (list (hash 'id 802095 'type 'high-templar 'x 68.0 'y 60.0 'hp 40.0 'max-hp 40.0 'shields 80.0 'max-shields 80.0 'energy 100.0)
                           (hash 'id 802096 'type 'high-templar 'x 68.5 'y 60.4 'hp 40.0 'max-hp 40.0 'shields 80.0 'max-shields 80.0 'energy 100.0)))
     (check-equal? (map spell-directive-ability (plan-terran-spellcaster-micro (cons gh-100 screen-mars) e-hts-2 #:current-frame 18020))
                   '(emp-round)
                   "W56-P1-5C: Ghost prioritizes EMP vs Protoss shielded High Templar cluster")

     ;; (c) Infestor >= 100e safely behind army (13.5t behind Hydras) casts NeuralParasite on BC/Thor/Colossus/SiegedTank
     (define inf-110 (mk-unit 'infestor 50.0 50.0 #:id 802101 #:energy 110.0))
     (define hyds-front (list (mk-unit 'hydralisk 63.5 50.0 #:id 802110) ; 13.5t ahead of safe rear Infestor
                              (mk-unit 'hydralisk 63.5 51.0 #:id 802111)))
     (for ([n-spec (in-list '((battlecruiser 550.0 #t (neural-parasite))
                              (thor 400.0 #f (101))
                              (colossus 200.0 #f (neural-parasite))
                              (siege-tank-sieged 175.0 #f (1455))))])
       (define nsym (first n-spec))
       (define nhp (second n-spec))
       (define nfly? (third n-spec))
       (define nupgs (fourth n-spec))
       (define e-cap (hash 'id 802190 'type nsym 'x 58.0 'y 50.0 'hp nhp 'max-hp nhp 'flying? nfly?)) ; 8.0t <= 8.5t
       (define d-np (plan-zerg-spellcaster-micro (cons inf-110 hyds-front) (list e-cap)
                                                 #:researched-upgrades nupgs
                                                 #:neural-parasite-researched? #f
                                                 #:current-frame 18100))
       (check-equal? (map spell-directive-ability d-np) '(neural-parasite)
                     (format "W56-P1-5C: Infestor with upgrades ~s must Neural ~a at 8.0t (got ~s)" nupgs nsym d-np))
       (check-equal? (spell-directive-target-tag (first d-np)) 802190))
     ;; Without Neural researched (empty/other upgrades + flag=#f), Infestor does NOT cast Neural
     (define e-bc-no-upg (hash 'id 802195 'type 'battlecruiser 'x 58.0 'y 50.0 'hp 550.0 'max-hp 550.0 'flying? #t))
     (check-false (ormap (lambda (d) (eq? (spell-directive-ability d) 'neural-parasite))
                         (plan-zerg-spellcaster-micro (cons inf-110 hyds-front) (list e-bc-no-upg)
                                                      #:researched-upgrades '(metabolic-boost)
                                                      #:neural-parasite-researched? #f
                                                      #:current-frame 18110))
                  "W56-P1-5C: Infestor without neural-parasite upgrade must not cast NeuralParasite"))

   ;; --------------------------------------------------------------------------
   ;; 14. Wave 58 Lane 2 (W58-P1-4A): Excess High Templar (<75e) Archon Merge
   ;; --------------------------------------------------------------------------
   (test-case "W58-P1-4A (#5185752): >=4 HTs with >=2 <75e merge excess pairs into Archon (1766) while preserving >=2 >=75e Storm HTs"
     ;; (a) 4 HTs (2 at 85e + 2 at 60e) + Bio clump -> 85e HTs cast Psi Storm FIRST, 60e pair merges into Archon!
     (define ht-hi1 (mk-unit 'high-templar 60.0 60.0 #:id 803001 #:energy 85.0))
     (define ht-hi2 (mk-unit 'high-templar 61.0 60.0 #:id 803002 #:energy 85.0))
     (define ht-lo1 (mk-unit 'high-templar 60.0 62.0 #:id 803003 #:energy 60.0))
     (define ht-lo2 (mk-unit 'high-templar 61.5 62.0 #:id 803004 #:energy 55.0))
     (define e-bio-clump (list (mk-unit 'marine 69.0 59.5 #:id 803901)
                               (mk-unit 'marine 69.0 60.0 #:id 803902)
                               (mk-unit 'marauder 69.0 60.5 #:id 803903)))
     (define d-ht58
       (plan-protoss-spellcaster-micro (list ht-hi1 ht-hi2 ht-lo1 ht-lo2) e-bio-clump
                                       #:psi-storm-researched? #t #:current-frame 19000))
     (check-not-false (ormap (lambda (d) (and (eq? (spell-directive-ability d) 'psi-storm)
                                              (memv (spell-directive-caster-tag d) '(803001 803002)))) d-ht58)
                      "W58-P1-4A: >=75e High Templars cast Psi Storm FIRST (Storm-before-Archon invariant preserved)")
     (check-not-false (ormap (lambda (d) (and (eq? (spell-directive-ability d) 'morph-archon)
                                              (memv (spell-directive-caster-tag d) '(803003 803004))
                                              (memv (spell-directive-target-tag d) '(803003 803004)))) d-ht58)
                      "W58-P1-4A: Excess <75e HT pair merges into Archon when >=4 HTs are alive")
     (check-false (ormap (lambda (d) (and (eq? (spell-directive-ability d) 'morph-archon)
                                          (or (memv (spell-directive-caster-tag d) '(803001 803002))
                                              (memv (spell-directive-target-tag d) '(803001 803002))))) d-ht58)
                  "W58-P1-4A: >=75e Storm HTs are NEVER merged into Archon")

     ;; (b) 4 HTs all <75e (70e, 65e, 55e, 50e) -> merges lowest pair (50e+55e), reserves 65e+70e to reach 75e for Storm!
     (define ht-c1 (mk-unit 'high-templar 60.0 60.0 #:id 803011 #:energy 70.0))
     (define ht-c2 (mk-unit 'high-templar 61.0 60.0 #:id 803012 #:energy 65.0))
     (define ht-c3 (mk-unit 'high-templar 60.0 62.0 #:id 803013 #:energy 55.0))
     (define ht-c4 (mk-unit 'high-templar 61.0 62.0 #:id 803014 #:energy 50.0))
     (define d-ht58b
       (plan-protoss-spellcaster-micro (list ht-c1 ht-c2 ht-c3 ht-c4) '()
                                       #:psi-storm-researched? #t #:current-frame 19040))
     (define merges-b (filter (lambda (d) (eq? (spell-directive-ability d) 'morph-archon)) d-ht58b))
     (check-equal? (length merges-b) 1 "W58-P1-4A: Merges 1 excess pair while keeping 2 highest-energy HTs charging for Storm")
     (check-not-false (and (memv (spell-directive-caster-tag (first merges-b)) '(803013 803014))
                           (memv (spell-directive-target-tag (first merges-b)) '(803013 803014)))
                      "W58-P1-4A: Merges lowest-energy pair (50e+55e) first")

     ;; (c) Section C proactive batch merge in squad-abilities.rkt: 4 idle HTs (2x85e + 2x58e) emits exact 2-tag 'archon-warp (1766)!
     (define fp-ht58 (build-frame-perception 19100 (list ht-hi1 ht-hi2 ht-lo1 ht-lo2)
                                             (list (mk-bldg 'nexus 32.0 32.0 #:id 803000)) '() '() #:race 'Protoss))
     (define sv-ht58 (squad-view 'main-army 'stage '(803001 803002 803003 803004) #f 60.5 61.0 8.0 #f))
     (define bud-ht58 (make-default-fairplay-tactical-budget
                       #:frame 19100 #:cam-x 60.5 #:cam-y 61.0 #:camera-fixated? #t
                       #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 0))
     (define-values (ab-bs _ab-acted)
       (step-squad-abilities! (make-squad-ability-state) fp-ht58 sv-ht58 bud-ht58 (make-order-ledger)
                              #:ally-upgrades '(psi-storm)))
     (define aw-b (findf (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'archon-warp)) ab-bs))
     (check-not-false aw-b "W58-P1-4A (squad-abilities): Emits batched 'archon-warp (1766) for excess <75e HT pair")
     (check-equal? (length (tactical-command-batch-unit-tags aw-b)) 2 "W58-P1-4A: Exact 2-tag Archon warp pair")
     (check-not-false (and (memv 803003 (tactical-command-batch-unit-tags aw-b))
                           (memv 803004 (tactical-command-batch-unit-tags aw-b)))
                      "W58-P1-4A: Merges the two <75e HTs while preserving both 85e Storm HTs"))

   ;; --------------------------------------------------------------------------
   ;; 15. Wave 59 Lane 3 (W59-P0-3B): Ravager Corrosive Bile Cadence Restoration
   ;; --------------------------------------------------------------------------
   (test-case "W59-P0-3B: Auto-attacking Ravagers fire multi-volley Corrosive Bile even under attack-swing lock & tight batch budget"
     (define st-rv59 (make-squad-ability-state))
     (define ravs-swing-4
       (for/list ([i (in-range 4)])
         (hash-set* (mk-unit 'ravager 60.0 (+ 58.5 (* 1.0 i)) #:id (+ 804001 i))
                    'order-ability-id 23
                    'engaged-target-tag 804901
                    'weapon-cooldown 0.05)))
     (define e-rv59
       (list (mk-unit 'siege-tank-sieged 67.5 59.5 #:id 804901 #:hp 175.0)
             (mk-unit 'stalker 66.5 61.5 #:id 804902 #:hp 160.0)
             (mk-unit 'immortal 66.8 61.8 #:id 804903 #:hp 300.0)))
     (define eff-ff (list (hasheq 'type 'force-field 'x 64.5 'y 60.0 'friendly? #f)))
     (define fp-rv59 (build-frame-perception 20000 ravs-swing-4
                                             (list (mk-bldg 'hatchery 32.0 32.0 #:id 804000))
                                             e-rv59 '() #:race 'Zerg))
     (define sv-rv59 (squad-view 'main-army 'commit '(804001 804002 804003 804004) #f 60.0 60.0 12.0 #f))
     (define bud-rv59 (make-default-fairplay-tactical-budget
                       #:frame 20000 #:cam-x 64.0 #:cam-y 60.0 #:viewport-w 24.0 #:viewport-h 18.0
                       #:camera-fixated? #t #:focused-squad-id 'main-army #:max-onscreen-batches 2))
     (define-values (bs-rv59 _acted-rv59)
       (step-squad-abilities! st-rv59 fp-rv59 sv-rv59 bud-rv59 (make-order-ledger)
                              #:effects eff-ff #:max-batches 1))
     (define bile-bs (filter (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'corrosive-bile)) bs-rv59))
     (check-true (>= (length bile-bs) 3)
                 (format "W59-P0-3B: Swing-locked Ravagers must fire >=3 multi-volley Corrosive Biles (got ~a)" (length bile-bs)))
     (define bile-tags (apply append (map tactical-command-batch-unit-tags bile-bs)))
     (check-equal? (length bile-tags) (length (remove-duplicates bile-tags =))
                   "W59-P0-3B: Zero duplicate Ravager tags across Corrosive Bile volley")

     ;; Co-located on-screen Ravager outside primary squad slice still fires Corrosive Bile on Burrowed Lurker
     (define st-rv59b (make-squad-ability-state))
     (define rav-extra (mk-unit 'ravager 60.0 60.0 #:id 804101))
     (define roach-main (mk-unit 'roach 60.5 60.5 #:id 804102))
     (define e-lurk (list (hash-set (mk-unit 'lurker-burrowed 67.0 60.0 #:id 804910 #:hp 200.0) 'burrowed #t)))
     (define fp-rv59b (build-frame-perception 20100 (list rav-extra roach-main)
                                              (list (mk-bldg 'hatchery 32.0 32.0 #:id 804100))
                                              e-lurk '() #:race 'Zerg))
     (define sv-rv59b (squad-view 'main-army 'commit '(804102) #f 60.5 60.5 2.0 #f))
     (define-values (bs-rv59b _acted-rv59b)
       (step-squad-abilities! st-rv59b fp-rv59b sv-rv59b
                              (struct-copy fairplay-tactical-budget bud-rv59 [frame 20100])
                              (make-order-ledger) #:max-batches 2))
     (check-not-false (findf (lambda (b) (and (eq? (tactical-command-batch-ability-sym b) 'corrosive-bile)
                                              (memv 804101 (tactical-command-batch-unit-tags b))))
                             bs-rv59b)
                      "W59-P0-3B: Co-located on-screen Ravager outside primary slice fires Corrosive Bile on Burrowed Lurker"))

   (test-case "W61-P1-3B & W61-P1-3C: Reloading Widow Mine dwell gate blocks <=12t suicide unburrow & HT+Tempest preserves Tempest focus-fire batch"
     ;; (a) Reloading Widow Mine even after >=358f dwell with Bio cover + enemy at 9.0t (<=12.0t) stays burrowed!
     (define st-wm-p (make-squad-ability-state))
     (hash-set! (squad-ability-state-mode-last-frame-ht st-wm-p) 805001 19000)
     (define wm-rel-p (hash-set* (mk-unit 'widow-mine-burrowed 60.0 60.0 #:id 805001 #:hp 90.0)
                                 'max-hp 90.0 'burrowed #t 'weapon-cooldown 20.0))
     (define bio-p (list (mk-unit 'marine 57.0 60.0 #:id 805010) (mk-unit 'marine 57.0 60.5 #:id 805011)))
     (define e-9t-p (list (mk-unit 'stalker 69.0 60.0 #:id 805901 #:hp 160.0)))
     (define fp-wm-p (build-frame-perception 19600 (cons wm-rel-p bio-p) (list (mk-bldg 'orbital-command 32.0 32.0 #:id 805000))
                                             e-9t-p '() #:race 'Terran))
     (define bud-wm-p (make-default-fairplay-tactical-budget
                       #:frame 19600 #:cam-x 62.0 #:cam-y 60.0 #:viewport-w 24.0 #:viewport-h 18.0
                       #:camera-fixated? #t #:focused-squad-id 'main-army #:max-onscreen-batches 3))
     (define-values (bs-wm-p _awp)
       (step-squad-abilities! st-wm-p fp-wm-p (squad-view 'main-army 'commit '(805001 805010 805011) #f 59.0 60.0 6.0 #f)
                              bud-wm-p (make-order-ledger)))
     (check-false (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'widow-mine-unburrow)) bs-wm-p)
                  "W61-P1-3B: Reloading Mine must not unburrow into 9.0t Stalker even after >358f dwell with Bio cover")
     ;; (b) HT + 3 ready Tempests + 6 Stalkers under tight rem=2 budget: Tempests reserve 1 batch and emit batch-attack-unit!
     (define tps-3p (for/list ([i (in-range 3)]) (mk-unit 'tempest 78.0 (+ 79.0 (* 0.6 i)) #:id (+ 806001 i) #:flying? #t)))
     (define hts-2p (list (mk-unit 'high-templar 81.0 79.5 #:id 806011 #:energy 125.0)
                          (mk-unit 'high-templar 81.0 80.5 #:id 806012 #:energy 125.0)))
     (define stks-6p (for/list ([i (in-range 6)]) (mk-unit 'stalker 83.0 (+ 78.0 (* 0.6 i)) #:id (+ 806021 i))))
     (define e-mix-p (append (list (mk-unit 'siege-tank-sieged 91.5 80.0 #:id 806901 #:hp 175.0))
                             (for/list ([i (in-range 6)]) (mk-unit 'marine 87.5 (+ 78.5 (* 0.4 i)) #:id (+ 806911 i) #:hp 45.0))))
     (define all-p61 (append tps-3p hts-2p stks-6p))
     (define tags-p61 (map (lambda (u) (hash-ref u 'id)) all-p61))
     (define reg-p61 (make-squad-registry))
     (for ([t (in-list tags-p61)]) (hash-set! (squad-registry-tag-owner reg-p61) t 'main-army))
     (set-squad-record-state! (hash-ref (squad-registry-squads reg-p61) 'main-army) 'commit)
     (define fp-p61 (build-frame-perception 20500 all-p61 (list (mk-bldg 'nexus 32.0 32.0 #:id 806000)) e-mix-p '() #:race 'Protoss))
     (define bs-p61
       (step-squad-micro! reg-p61 (make-squad-ability-state) fp-p61
                          (list (squad-view 'main-army 'commit tags-p61 #f 81.5 79.8 31.0 #f))
                          (make-default-fairplay-tactical-budget
                           #:frame 20500 #:cam-x 84.5 #:cam-y 80.0 #:camera-fixated? #t
                           #:focused-squad-id 'main-army #:max-onscreen-batches 2 #:max-offscreen-batches 0)
                          (make-order-ledger) #:ally-upgrades '(psi-storm)))
     (check-not-false (findf (lambda (b) (and (eq? (tactical-command-batch-kind b) 'batch-attack-unit)
                                              (memv 806001 (tactical-command-batch-unit-tags b))))
                             bs-p61)
                      "W61-P1-3C: HT+Tempest mixed army reserves 1 batch for ready Tempests to focus-fire Sieged Tank"))

   ;; --------------------------------------------------------------------------
   ;; 24. Wave 62 Lane 3 (W62-P0-3A & W62-P0-3B): VikingAssault Anti-Suicide
   ;;     Landing Guard & Siege Tank Screen / <=40% Staggered Leapfrog
   ;; --------------------------------------------------------------------------
   (test-case "W62-P0-3A & W62-P0-3B: plan-viking-modes blocks Stalker/Immortal/air landings while keeping isolated cleanup & Tank line requires >=0.70x screen + <=40% leapfrog"
     ;; (a) 4 Viking Fighters: refuse landing into 4 Stalkers, 2 Immortals, <1.60x Stalkers, or Phoenix in 18t; land on isolated Nexus!
     (define vks-4
       (for/list ([i (in-range 4)])
         (hasheq 'tag (+ 807001 i) 'unit-type 'viking-fighter 'x 80.0 'y (+ 78.5 (* 0.8 i)) 'hp 135.0 'max-hp 135.0 'flying? #t)))
     (define e-stk-4
       (for/list ([i (in-range 4)])
         (hasheq 'tag (+ 807101 i) 'unit-type 'stalker 'x 92.0 'y (+ 78.5 (* 0.8 i)) 'hp 80.0 'max-hp 80.0 'shield 80.0 'max-shield 80.0 'flying? #f)))
     (define e-stk-3
       (for/list ([i (in-range 3)])
         (hasheq 'tag (+ 807111 i) 'unit-type 'stalker 'x 94.0 'y (+ 79.0 (* 0.8 i)) 'hp 80.0 'max-hp 80.0 'shield 80.0 'max-shield 80.0 'flying? #f))) ; 14t (>12t!) & <1.60x
     (define e-air-16
       (list (hasheq 'tag 807121 'unit-type 'void-ray 'x 96.0 'y 80.0 'hp 150.0 'max-hp 150.0 'shield 100.0 'max-shield 100.0 'flying? #t)
             (hasheq 'tag 807122 'unit-type 'nexus 'x 88.0 'y 80.0 'hp 1000.0 'max-hp 1000.0 'shield 1000.0 'max-shield 1000.0 'flying? #f)))
     (define e-nx-only
       (list (hasheq 'tag 807131 'unit-type 'nexus 'x 88.0 'y 80.0 'hp 1000.0 'max-hp 1000.0 'shield 1000.0 'max-shield 1000.0 'flying? #f)))
     (check-equal? (plan-viking-modes vks-4 e-stk-4 #:current-frame 22000) '()
                   "W62-P0-3A: 4 Vikings refuse landing into 4 Stalkers (8.0 heavy ground supply)")
     (check-equal? (plan-viking-modes vks-4 e-stk-3 #:current-frame 22020) '()
                   "W62-P0-3A: 4 Vikings refuse landing into 3 Stalkers at 14.0t (<1.60x ground superiority)")
     (check-equal? (plan-viking-modes vks-4 e-air-16 #:current-frame 22040) '()
                   "W62-P0-3A: 4 Vikings refuse landing when Void Ray sits within 18.0t")
     (define d-nx4 (plan-viking-modes vks-4 e-nx-only #:current-frame 22060))
     (check-equal? (length d-nx4) 4 "W62-P0-3A: All 4 Vikings cleanly land on isolated undefended Nexus")
     (check-true (andmap (lambda (d) (eq? (unit-mode-directive-ability d) 'morph-viking-assault)) d-nx4))
     ;; (b) Tank screen guard + <=40% staggered leapfrog vs Zerg Roaches/Hydras at 18t (and pre-22m TvT Bio tether)
     (define tks-5p
       (for/list ([i (in-range 5)])
         (hash-set (mk-unit 'siege-tank-sieged (+ 70.0 (* 1.1 i)) (+ 79.0 (* 0.4 i)) #:id (+ 807201 i)) 'sieged-idle-frames 200)))
     (define e-rh-18t
       (append (for/list ([i (in-range 5)]) (mk-unit 'roach 91.0 (+ 78.5 (* 0.5 i)) #:id (+ 807901 i)))
               (for/list ([i (in-range 4)]) (mk-unit 'hydralisk 92.0 (+ 78.5 (* 0.5 i)) #:id (+ 807911 i))))) ; 1100v
     (define bud-p62
       (make-default-fairplay-tactical-budget
        #:frame 22100 #:cam-x 74.0 #:cam-y 80.0 #:camera-fixated? #t
        #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 0))
     (define-values (bs-unsup _au62)
       (step-squad-abilities! (make-squad-ability-state)
                              (build-frame-perception 22100 tks-5p (list (mk-bldg 'orbital-command 32.0 32.0 #:id 807200)) e-rh-18t '() #:race 'Terran)
                              (squad-view 'main-army 'commit '(807201 807202 807203 807204 807205) #f 72.2 79.8 15.0 #f)
                              bud-p62 (make-order-ledger) #:push-target-xy '(91.0 . 80.0)))
     (check-false (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'unsiege)) bs-unsup)
                  "W62-P0-3B: Unsupported 5-Tank line refuses forward unsiege into <24t Roach/Hydra army")
     (define scr-bio62
       (append (for/list ([i (in-range 8)]) (mk-unit 'marauder 77.0 (+ 78.0 (* 0.5 i)) #:id (+ 807221 i)))
               (for/list ([i (in-range 4)]) (mk-unit 'marine 78.0 (+ 79.0 (* 0.4 i)) #:id (+ 807241 i))))) ; 1200v >= 0.70*1100=770v
     (define all-p62t (append tks-5p scr-bio62))
     (define-values (bs-scr62 _as62)
       (step-squad-abilities! (make-squad-ability-state)
                              (build-frame-perception 22120 all-p62t (list (mk-bldg 'orbital-command 32.0 32.0 #:id 807200)) e-rh-18t '() #:race 'Terran)
                              (squad-view 'main-army 'commit (map (lambda (u) (hash-ref u 'id)) all-p62t) #f 75.5 79.8 35.0 #f)
                              (struct-copy fairplay-tactical-budget bud-p62 [frame 22120])
                              (make-order-ledger) #:push-target-xy '(91.0 . 80.0)))
     (define uns-p62 (findf (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'unsiege)) bs-scr62))
     (check-not-false uns-p62 "W62-P0-3B: Screened 5-Tank line leaps forward cleanly")
     (check-equal? (sort (tactical-command-batch-unit-tags uns-p62) <) '(807201 807202)
                   "W62-P0-3B: Screened 5-Tank line caps simultaneous unsieges at <=2 rearmost Tanks (<=40%)"))

   ;; --------------------------------------------------------------------------
   ;; 25. Wave 68 Lane 3 (W68-P0-3): CG 3 Pure-Caster Rear-Standoff Isolation (3.5..5.0t),
   ;;     Pre-Contact First-Volley Casting (10..13t), Post-Cast Pullback, & Oracle AA Flee
   ;; --------------------------------------------------------------------------
   (test-case "W68-P0-3: CG 3 rear standoff (3.5..5.0t behind centroid), pre-contact first-volley EMP/Storm/BlindingCloud/Matrix/Nova, <50e pullback & Oracle AA disengage"
     ;; (a) Pre-contact first-volley casting at 10..13t approach:
     ;;     1. Ghost EMP at 11.2t on Protoss HT/Archon/Immortal/Stalker clump
     (define bio-front68 (list (mk-unit 'marine 80.0 79.0 #:id 808001)
                               (mk-unit 'marine 80.0 81.0 #:id 808002)
                               (mk-unit 'marauder 80.0 80.0 #:id 808003)))
     (define gh-pre (mk-unit 'ghost 76.0 80.0 #:id 808010 #:energy 100.0))
     (define e-protoss-pre
       (list (mk-unit 'high-templar 87.2 80.0 #:id 808901 #:energy 100.0)
             (mk-unit 'archon 87.4 80.4 #:id 808902)
             (mk-unit 'immortal 87.0 79.6 #:id 808903)))
     (define d-emp68 (plan-terran-spellcaster-micro (cons gh-pre bio-front68) e-protoss-pre #:current-frame 24000))
     (check-equal? (map spell-directive-ability d-emp68) '(emp-round)
                   "W68-P0-3: Ghost fires pre-contact opening EMP at 11.2t on Protoss HT/Archon/Immortal clump")

     ;;     2. High Templar Psi Storm at 10.2t on enemy Bio/Hydra/Lurker cluster
     (define zeal-front68 (list (mk-unit 'zealot 80.0 79.0 #:id 808021)
                                (mk-unit 'zealot 80.0 81.0 #:id 808022)))
     (define ht-pre (mk-unit 'high-templar 76.0 80.0 #:id 808025 #:energy 100.0))
     (define e-hydra-pre
       (list (mk-unit 'hydralisk 86.2 79.6 #:id 808911)
             (mk-unit 'hydralisk 86.2 80.0 #:id 808912)
             (mk-unit 'lurker-burrowed 86.4 80.4 #:id 808913)))
     (define d-storm68 (plan-protoss-spellcaster-micro (cons ht-pre zeal-front68) e-hydra-pre #:psi-storm-researched? #t #:current-frame 24020))
     (check-equal? (map spell-directive-ability d-storm68) '(psi-storm)
                   "W68-P0-3: High Templar fires pre-contact Psi Storm at 10.2t on Hydra/Lurker cluster")

     ;;     3. Viper Blinding Cloud at 12.2t on Sieged Tank line
     (define roach-front68 (list (mk-unit 'roach 80.0 79.0 #:id 808031)
                                 (mk-unit 'roach 80.0 81.0 #:id 808032)))
     (define vip-pre (mk-unit 'viper 76.0 80.0 #:id 808035 #:energy 110.0 #:flying? #t))
     (define e-tanks-pre
       (list (mk-unit 'siege-tank-sieged 88.2 79.2 #:id 808921)
             (mk-unit 'siege-tank-sieged 88.2 80.8 #:id 808922)))
     (define d-bc68 (plan-zerg-spellcaster-micro (cons vip-pre roach-front68) e-tanks-pre #:current-frame 24040))
     (check-equal? (map spell-directive-ability d-bc68) '(blinding-cloud)
                   "W68-P0-3: Viper fires pre-contact Blinding Cloud at 12.2t on Sieged Tank line")

     ;;     4. Raven Interference Matrix at 12.5t on enemy Siege Tank / Colossus / Thor
     (define rav-pre (mk-unit 'raven 76.0 80.0 #:id 808045 #:energy 100.0 #:flying? #t))
     (define e-col-pre (list (mk-unit 'colossus 88.5 80.0 #:id 808931)))
     (define d-mat68 (plan-terran-spellcaster-micro (cons rav-pre bio-front68) e-col-pre #:current-frame 24060))
     (check-equal? (map spell-directive-ability d-mat68) '(interference-matrix)
                   "W68-P0-3: Raven fires pre-contact Interference Matrix at 12.5t on Colossus")

     ;;     5. Disruptor Purification Nova at 13.0t max standoff before frontline lock
     (define dis-pre (mk-unit 'disruptor 76.0 80.0 #:id 808055))
     (define e-bio-13t (list (mk-unit 'marauder 89.0 79.7 #:id 808941)
                             (mk-unit 'marauder 89.0 80.3 #:id 808942)))
     (define d-nova68 (plan-protoss-spellcaster-micro (cons dis-pre zeal-front68) e-bio-13t #:current-frame 24080))
     (check-equal? (map spell-directive-ability d-nova68) '(purification-nova)
                   "W68-P0-3: Disruptor fires pre-contact Purification Nova at 13.0t max standoff")

     ;; (b) Cast-spent (<50e / <75e Viper / on-cooldown Disruptor) pullback immediately to ~5.0t behind x=80.0 frontline!
     (define gh-dry (mk-unit 'ghost 79.5 80.0 #:id 808101 #:energy 25.0))
     (define ht-dry (mk-unit 'high-templar 79.5 80.0 #:id 808102 #:energy 40.0))
     (define rv-dry (mk-unit 'raven 79.5 80.0 #:id 808103 #:energy 30.0 #:flying? #t))
     (define vp-dry (mk-unit 'viper 79.5 80.0 #:id 808104 #:energy 45.0 #:flying? #t))
     (define ds-cd  (hash-set (mk-unit 'disruptor 79.5 80.0 #:id 808105) 'nova-cooldown 300))
     (define d-gh-dry (plan-terran-spellcaster-micro (cons gh-dry bio-front68) e-protoss-pre #:current-frame 24100))
     (define d-ht-dry (plan-protoss-spellcaster-micro (cons ht-dry zeal-front68) e-bio-13t #:psi-storm-researched? #t #:current-frame 24110))
     (define d-rv-dry (plan-terran-spellcaster-micro (cons rv-dry bio-front68) e-col-pre #:current-frame 24120))
     (define d-vp-dry (plan-zerg-spellcaster-micro (cons vp-dry roach-front68) e-tanks-pre #:current-frame 24130))
     (define d-ds-cd  (plan-protoss-spellcaster-micro (cons ds-cd zeal-front68) e-bio-13t #:current-frame 24140))
     (for ([spec (in-list (list (cons "Ghost" d-gh-dry) (cons "HT" d-ht-dry) (cons "Raven" d-rv-dry)
                                (cons "Viper" d-vp-dry) (cons "Disruptor" d-ds-cd)))])
       (define lbl (car spec))
       (define ds (cdr spec))
       (check-equal? (length ds) 1 (format "W68-P0-3: Cast-spent ~a must emit immediate pullback directive" lbl))
       (check-equal? (spell-directive-target-mode (first ds)) 'kite)
       (check-true (<= (spell-directive-target-x (first ds)) 75.2)
                   (format "W68-P0-3: Cast-spent ~a pullback target-x (~a) must be 5.0t behind x=80.0 frontline"
                           lbl (spell-directive-target-x (first ds)))))

     ;; (c) Oracle AA firing-arc flee (3 Marines or dropped shields <55% vs Queen/Hydra/Stalker/Turret/Spore)
     (define ora-full68 (mk-unit 'oracle 80.0 80.0 #:id 808201 #:hp 100.0 #:shield 60.0 #:energy 80.0 #:flying? #t))
     (define ora-dmg68  (mk-unit 'oracle 80.0 80.0 #:id 808202 #:hp 100.0 #:shield 24.0 #:energy 80.0 #:flying? #t))
     (define e-mar3-68 (list (mk-unit 'marine 86.0 79.5 #:id 808951)
                             (mk-unit 'marine 86.0 80.0 #:id 808952)
                             (mk-unit 'marine 86.0 80.5 #:id 808953)))
     (define e-q1-68 (list (mk-unit 'queen 88.0 80.0 #:id 808954)))
     (define d-ora-3m (plan-protoss-spellcaster-micro (list ora-full68) e-mar3-68 #:current-frame 24200))
     (define d-ora-q1 (plan-protoss-spellcaster-micro (list ora-dmg68) e-q1-68 #:current-frame 24210))
     (check-equal? (map spell-directive-pattern-name d-ora-3m) '(oracle-aa-lethality-flee)
                   "W68-P0-3: Full-shield Oracle must disengage immediately from >=3 Marines inside AA arc")
     (check-equal? (map spell-directive-pattern-name d-ora-q1) '(oracle-aa-lethality-flee)
                   "W68-P0-3: Dropped-shield (<55%) Oracle must disengage immediately from Queen AA arc"))

   ;; --------------------------------------------------------------------------
   ;; Disruptor Lead-Velocity Purification Nova (+1.1s * mean_vel, <=13.0t reach)
   ;; & Ghost Targeted / <80% HP Cloak + 5.5t Rear Pullback
   ;; --------------------------------------------------------------------------
   (test-case "Disruptor aims Purification Nova at centroid + 1.1s * mean_velocity clamped within 13.0t reach, and Ghost cloaks / pulls back 5.5t when targeted or <80% HP"
     ;; (a) Moving ground cluster: 3 Marauders at centroid (84.0, 80.0) moving at vx=+2.0, vy=-1.5 t/s
     ;;     Expected Nova aim = (84.0 + 1.1*2.0, 80.0 + 1.1*(-1.5)) = (86.2, 78.35), dist from (76,80) = 10.33t <= 13.0t!
     (define dis-mv (mk-unit 'disruptor 76.0 80.0 #:id 810001))
     (define zeal-mv (list (mk-unit 'zealot 78.0 79.0 #:id 810002)
                           (mk-unit 'zealot 78.0 81.0 #:id 810003)))
     (define e-mara-mv
       (list (hash-set* (mk-unit 'marauder 84.0 79.6 #:id 810101) 'vx 2.0 'vy -1.5)
             (hash-set* (mk-unit 'marauder 84.0 80.0 #:id 810102) 'vx 2.0 'vy -1.5)
             (hash-set* (mk-unit 'marauder 84.0 80.4 #:id 810103) 'vx 2.0 'vy -1.5)))
     (define d-nova-mv
       (plan-protoss-spellcaster-micro (cons dis-mv zeal-mv) e-mara-mv #:current-frame 25000))
     (check-equal? (map spell-directive-ability d-nova-mv) '(purification-nova))
     (define nv1 (first d-nova-mv))
     (check-true (< (abs (- (spell-directive-target-x nv1) 86.2)) 0.05)
                 (format "Disruptor Nova target-x (~a) leads centroid 84.0 by +1.1s * 2.0 = 86.2"
                         (spell-directive-target-x nv1)))
     (check-true (< (abs (- (spell-directive-target-y nv1) 78.35)) 0.05)
                 (format "Disruptor Nova target-y (~a) leads centroid 80.0 by +1.1s * (-1.5) = 78.35"
                         (spell-directive-target-y nv1)))

     ;; (b) Fast retreating cluster at (87.5, 80.0) with vx=+4.0 t/s -> raw lead 91.9 (15.9t > 13.0t) clamps strictly <= 13.0t!
     (define dis-cl (mk-unit 'disruptor 76.0 80.0 #:id 810010))
     (define e-mara-far
       (list (hash-set* (mk-unit 'marauder 87.5 79.7 #:id 810111) 'vx 4.0 'vy 0.0)
             (hash-set* (mk-unit 'marauder 87.5 80.3 #:id 810112) 'vx 4.0 'vy 0.0)))
     (define d-nova-cl
       (plan-protoss-spellcaster-micro (cons dis-cl zeal-mv) e-mara-far #:current-frame 25100))
     (check-equal? (map spell-directive-ability d-nova-cl) '(purification-nova))
     (define nv2 (first d-nova-cl))
     (define d-reach (sqrt (+ (sqr (- (spell-directive-target-x nv2) 76.0))
                              (sqr (- (spell-directive-target-y nv2) 80.0)))))
     (check-true (and (> (spell-directive-target-x nv2) 88.8)
                      (<= d-reach 13.001))
                 (format "Disruptor Nova lead target (~a, ~a) is clamped strictly within 13.0t reach (got ~at)"
                         (spell-directive-target-x nv2) (spell-directive-target-y nv2) d-reach))

     ;; (c) Ghost targeted or <80% HP:
     ;;     1. Targeted uncloaked Ghost with Personal Cloaking + >=50e immediately triggers cloak-ghost (382)!
     (define bio-front70 (list (mk-unit 'marine 80.0 79.0 #:id 810201)
                               (mk-unit 'marine 80.0 81.0 #:id 810202)
                               (mk-unit 'marauder 80.0 80.0 #:id 810203)))
     (define gh-tgt (mk-unit 'ghost 79.0 80.0 #:id 810210 #:energy 80.0))
     (define e-stalker-locking
       (list (hash-set (mk-unit 'stalker 88.0 80.0 #:id 810301) 'engaged-target-tag 810210)))
     (define d-gh-clk
       (plan-terran-spellcaster-micro (cons gh-tgt bio-front70) e-stalker-locking
                                      #:researched-upgrades '(personal-cloaking)
                                      #:current-frame 25200))
     (check-equal? (map spell-directive-ability d-gh-clk) '(cloak-ghost)
                   "Targeted Ghost with Personal Cloaking immediately triggers cloak-ghost")

     ;;     2. <80% HP Ghost (already cloaked or without cloak) immediately pulls back 5.5t behind x=80.0 frontline (to x <= 74.6)!
     (define gh-hurt (hash-set* (mk-unit 'ghost 79.0 80.0 #:id 810220 #:hp 70.0 #:energy 90.0)
                                'max-hp 100.0 'cloaked #t))
     (define d-gh-pb
       (plan-terran-spellcaster-micro (cons gh-hurt bio-front70) e-stalker-locking
                                      #:researched-upgrades '(personal-cloaking)
                                      #:current-frame 25240))
     (check-equal? (length d-gh-pb) 1)
     (check-equal? (spell-directive-target-mode (first d-gh-pb)) 'kite)
     (check-equal? (spell-directive-pattern-name (first d-gh-pb)) 'ghost-targeted-or-hurt-pullback)
     (check-true (<= (spell-directive-target-x (first d-gh-pb)) 74.6)
                 (format "Hurt (<80%% HP) Ghost pulls back 5.5t behind x=80.0 frontline (got x=~a)"
                         (spell-directive-target-x (first d-gh-pb)))))

   ;; --------------------------------------------------------------------------
   ;; Wave 72 Lane 4 (W72-P0-4): Oracle AA-Contested Revelation / Flank Stasis +
   ;; 44f 2375 Cooldown, Viper Cloud/Abduct Excursion, Infestor 9t Neural, &
   ;; Sentry >=3-Ally Engaged Guardian Shield
   ;; --------------------------------------------------------------------------
   (test-case "W72-P0-4: Oracle AA-contested Revelation/Stasis peel + 44f 2375 cd, Viper excursion Cloud/Abduct, Infestor 9t Neural, Sentry >=3-ally GS"
     ;; (a) AA-contested Oracle (>=75e near enemy TownHall <=22t + >=4 workers + >=2 Marines in 10.5t):
     ;;     bypasses save-for-pulsar-raid?, casts oracle-revelation (2146) <=9.0t, then peels out on next tick!
     (define cl-ora-rev (make-spell-claims))
     (define ora-aa-85
       (mk-unit 'oracle 149.0 156.0 #:id 872001 #:hp 100.0 #:shield 60.0 #:energy 85.0 #:flying? #t))
     (define e-th-cc (list (mk-bldg 'orbital-command 160.0 156.0 #:id 872099)))
     (define e-scvs-5 (for/list ([i (in-range 5)])
                        (mk-unit 'scv 159.0 (+ 154.0 (* 0.8 i)) #:id (+ 872010 i))))
     (define e-mars-aa2 (list (mk-unit 'marine 157.5 155.4 #:id 872021)
                              (mk-unit 'marine 157.5 156.6 #:id 872022))) ; 8.52t <= 10.5t, outside 6.5t Marine arc
     (define d-ora-aa-rev
       (plan-protoss-spellcaster-micro (list ora-aa-85) (append e-mars-aa2 e-scvs-5)
                                       #:claims cl-ora-rev #:current-frame 30000
                                       #:enemy-buildings e-th-cc
                                       #:home-x 32.0 #:home-y 32.0 #:natural-x 58.0 #:natural-y 32.0
                                       #:enemy-base-x 160.0 #:enemy-base-y 156.0))
     (check-equal? (map spell-directive-ability d-ora-aa-rev) '(oracle-revelation)
                   "W72-P0-4: >=75e AA-contested Oracle near enemy TownHall casts oracle-revelation instead of dying with unspent energy")
     (check-true (<= (dist2d 149.0 156.0
                             (spell-directive-target-x (first d-ora-aa-rev))
                             (spell-directive-target-y (first d-ora-aa-rev)))
                     9.01)
                 "W72-P0-4: AA-contested Oracle Revelation cast point stays <=9.0t so Oracle never flies into AA")
     (define ora-aa-60
       (mk-unit 'oracle 149.0 156.0 #:id 872001 #:hp 100.0 #:shield 60.0 #:energy 60.0 #:flying? #t))
     (define e-mars-revealed
       (map (lambda (m) (hash-set m 'buffs '(oracle-revelation))) e-mars-aa2))
     (define e-scvs-revealed
       (map (lambda (s) (hash-set s 'buffs '(oracle-revelation))) e-scvs-5))
     (define d-ora-peel1
       (plan-protoss-spellcaster-micro (list ora-aa-60) (append e-mars-revealed e-scvs-revealed)
                                       #:claims cl-ora-rev #:current-frame 30008
                                       #:enemy-buildings e-th-cc
                                       #:home-x 32.0 #:home-y 32.0 #:natural-x 58.0 #:natural-y 32.0
                                       #:enemy-base-x 160.0 #:enemy-base-y 156.0))
     (check-equal? (length d-ora-peel1) 1)
     (check-equal? (spell-directive-target-mode (first d-ora-peel1)) 'kite
                   "W72-P0-4: Immediately after AA-contested Revelation, Oracle peels back out of AA range")
     (check-true (< (spell-directive-target-x (first d-ora-peel1)) 147.0)
                 "W72-P0-4: Oracle peel vector moves away from enemy AA shooters toward safe airspace")

     ;; (b) AA-contested Oracle vs static Spore Crawler guarding mineral line (<=10.5t, >=75e):
     ;;     bypasses save-for-pulsar-raid?, plants flank stasis-ward (2505) at 10..13t outside Spore, then peels!
     (define cl-ora-sw (make-spell-claims))
     (define ora-spore-90
       (mk-unit 'oracle 149.0 156.0 #:id 872002 #:hp 100.0 #:shield 60.0 #:energy 90.0 #:flying? #t))
     (define e-hatch-spore
       (list (mk-bldg 'hatchery 160.0 156.0 #:id 872101)
             (mk-bldg 'spore-crawler 158.5 156.0 #:id 872102 #:hp 400.0 #:max-hp 400.0))) ; 9.5t <= 10.5t, outside 8.5t Spore arc
     (define e-drones-6
       (for/list ([i (in-range 6)])
         (mk-unit 'drone 161.0 (+ 154.0 (* 0.8 i)) #:id (+ 872110 i))))
     (define d-ora-flank-sw
       (plan-protoss-spellcaster-micro (list ora-spore-90) e-drones-6
                                       #:claims cl-ora-sw #:current-frame 30100
                                       #:enemy-buildings e-hatch-spore
                                       #:home-x 32.0 #:home-y 32.0 #:natural-x 58.0 #:natural-y 32.0
                                       #:enemy-base-x 160.0 #:enemy-base-y 156.0))
     (check-equal? (map spell-directive-ability d-ora-flank-sw) '(stasis-ward)
                   "W72-P0-4: >=75e Oracle facing static Spore Crawler plants flank Stasis Ward instead of suiciding")
     (define sw-x (spell-directive-target-x (first d-ora-flank-sw)))
     (define sw-y (spell-directive-target-y (first d-ora-flank-sw)))
     (define d-sw-spore (dist2d 158.5 156.0 sw-x sw-y))
     (check-true (and (>= d-sw-spore 10.0) (<= d-sw-spore 13.0))
                 (format "W72-P0-4: Flank Stasis Ward (~a, ~a) must sit 10.0..13.0t outside Spore (got ~at)"
                         sw-x sw-y d-sw-spore))
     (define ora-spore-40
       (mk-unit 'oracle 149.0 156.0 #:id 872002 #:hp 100.0 #:shield 60.0 #:energy 40.0 #:flying? #t))
     (define d-ora-sw-peel
       (plan-protoss-spellcaster-micro (list ora-spore-40) e-drones-6
                                       #:claims cl-ora-sw #:current-frame 30108
                                       #:enemy-buildings e-hatch-spore
                                       #:home-x 32.0 #:home-y 32.0 #:natural-x 58.0 #:natural-y 32.0
                                       #:enemy-base-x 160.0 #:enemy-base-y 156.0))
     (check-equal? (length d-ora-sw-peel) 1)
     (check-equal? (spell-directive-target-mode (first d-ora-sw-peel)) 'kite
                   "W72-P0-4: After planting AA-contested flank Stasis Ward, Oracle immediately peels out of AA range")

     ;; (c) 44f (2.0s) per-Oracle pulsar-beam-on (2375) command cooldown prevents spam when buff 99 is delayed/absent
     (define cl-beam-cd (make-spell-claims))
     (define ora-beam-70
       (hash-set (mk-unit 'oracle 156.0 156.0 #:id 872003 #:energy 70.0 #:flying? #t) 'buffs '()))
     (define e-uncontested-drones (mk-many 'drone 6 158.0 156.5 1.0))
     (define e-only-hatch (list (mk-bldg 'hatchery 160.0 160.0 #:id 872199)))
     (define d-beam-f0
       (plan-protoss-spellcaster-micro (list ora-beam-70) e-uncontested-drones
                                       #:claims cl-beam-cd #:current-frame 31000
                                       #:enemy-buildings e-only-hatch))
     (check-equal? (map spell-directive-ability d-beam-f0) '(pulsar-beam-on))
     ;; At +18f (>12f stale grace, <44f cooldown) with buff 99 still absent, 2375 must NOT spam!
     (define d-beam-f18
       (plan-protoss-spellcaster-micro (list ora-beam-70) e-uncontested-drones
                                       #:claims cl-beam-cd #:current-frame 31018
                                       #:enemy-buildings e-only-hatch))
     (check-equal? d-beam-f18 '()
                   "W72-P0-4: 44f pulsar-beam-on cooldown blocks duplicate 2375 spam at +18f when buff 99 is delayed")
     ;; At +44f, 2375 is ready again
     (define d-beam-f44
       (plan-protoss-spellcaster-micro (list ora-beam-70) e-uncontested-drones
                                       #:claims cl-beam-cd #:current-frame 31044
                                       #:enemy-buildings e-only-hatch))
     (check-equal? (map spell-directive-ability d-beam-f44) '(pulsar-beam-on)
                   "W72-P0-4: pulsar-beam-on re-arms cleanly once 44f (2.0s) cooldown elapses")

     ;; (d) Viper cg3 Standoff Spell-Excursion (main-army 18.0t behind Viper, Viper 9.5..11.0t from enemy siege/capitals):
     ;;     promptly fires blinding-cloud (2063) on >=2 clumped Tanks and abduct (2067) on HV anchors!
     (define excursion-hydras-4
       (for/list ([i (in-range 4)])
         (mk-unit 'hydralisk 62.0 (+ 78.5 (* 1.0 i)) #:id (+ 872210 i)))) ; 18.0t behind Viper at (80, 80)
     (define vip-exc-110 (mk-unit 'viper 80.0 80.0 #:id 872201 #:energy 110.0 #:flying? #t))
     (define vip-exc-85  (mk-unit 'viper 80.0 80.0 #:id 872202 #:energy 85.0  #:flying? #t))
     (define clumped-tanks-2
       (list (mk-unit 'siege-tank-sieged 90.8 79.2 #:id 872251)
             (mk-unit 'siege-tank-sieged 90.8 80.8 #:id 872252))) ; 10.83t from Viper
     (define d-vip-exc-bc
       (plan-zerg-spellcaster-micro (cons vip-exc-110 excursion-hydras-4) clumped-tanks-2
                                    #:ally-buildings (list (mk-bldg 'hatchery 40.0 80.0 #:id 872299 #:hp 1500.0 #:max-hp 1500.0))
                                    #:current-frame 32000))
     (check-equal? (map spell-directive-ability d-vip-exc-bc) '(blinding-cloud)
                   "W72-P0-4: Excursion Viper (army 18t behind) fires Blinding Cloud on >=2 clumped Sieged Tanks without backward leash/Consume")
     (for ([hv-spec (in-list '((siege-tank-sieged #f 872261)
                               (colossus          #f 872262)
                               (tempest           #t 872263)
                               (carrier           #t 872264)
                               (immortal          #f 872265)
                               (thor              #f 872266)
                               (lurker-burrowed   #f 872267)
                               (brood-lord        #t 872268)))])
       (define hsym (first hv-spec))
       (define hfly? (second hv-spec))
       (define hid (third hv-spec))
       (define hv-u (mk-unit hsym 90.5 80.0 #:id hid #:flying? hfly?)) ; 10.5t excursion range
       (define d-vip-abd
         (plan-zerg-spellcaster-micro (cons vip-exc-85 excursion-hydras-4) (list hv-u)
                                      #:current-frame 32100))
       (check-equal? (map spell-directive-ability d-vip-abd) '(abduct)
                     (format "W72-P0-4: Excursion Viper (army 18t behind) fires Abduct on ~a at 10.5t" hsym))
       (check-equal? (spell-directive-target-tag (first d-vip-abd)) hid))

     ;; (e) Infestor Neural Parasite (249) at 8.9t (<=9.0t range) during standoff excursion on HV capital/siege targets
     (define inf-exc-110 (mk-unit 'infestor 80.0 80.0 #:id 872301 #:energy 110.0))
     (for ([np-spec (in-list '((thor              400.0 #f 872351)
                               (battlecruiser     550.0 #t 872352)
                               (tempest           200.0 #t 872353)
                               (carrier           300.0 #t 872354)
                               (colossus          200.0 #f 872355)
                               (immortal          200.0 #f 872356)
                               (archon            360.0 #f 872357)
                               (siege-tank-sieged 175.0 #f 872358)))])
       (define nsym (first np-spec))
       (define nhp (second np-spec))
       (define nfly? (third np-spec))
       (define nid (fourth np-spec))
       (define np-tgt (hash 'id nid 'type nsym 'x 88.9 'y 80.0 'hp nhp 'max-hp nhp 'flying? nfly?)) ; 8.9t <= 9.0t!
       (define d-inf-np
         (plan-zerg-spellcaster-micro (cons inf-exc-110 excursion-hydras-4) (list np-tgt)
                                      #:researched-upgrades '(neural-parasite)
                                      #:current-frame 33000))
       (check-equal? (map spell-directive-ability d-inf-np) '(neural-parasite)
                     (format "W72-P0-4: Excursion Infestor fires Neural Parasite (249) on ~a at 8.9t (<=9.0t)" nsym))
       (check-equal? (spell-directive-target-tag (first d-inf-np)) nid))

     ;; (f) Sentry Guardian Shield (76) fires promptly when >=3 allied combat units are engaged by ranged attackers within 11.0t
     (define sen-coh (mk-unit 'sentry 50.0 50.0 #:id 872401 #:energy 80.0))
     (define stalk-coh-3
       (list (mk-unit 'stalker 56.5 49.2 #:id 872411)
             (mk-unit 'stalker 56.5 50.0 #:id 872412)
             (mk-unit 'stalker 56.5 50.8 #:id 872413))) ; 6.5t ahead (>5.0t!), >=3 engaged combat allies
     (define e-ranged-105 (list (mk-unit 'marine 60.5 50.0 #:id 872491))) ; 10.5t <= 11.0t from Sentry & 4.0t from Stalkers
     (define d-sen-gs3
       (plan-protoss-spellcaster-micro (cons sen-coh stalk-coh-3) e-ranged-105
                                       #:current-frame 34000))
     (check-equal? (map spell-directive-ability d-sen-gs3) '(guardian-shield)
                   "W72-P0-4: Sentry fires Guardian Shield when >=3 allied combat units are engaged by ranged enemy within 11.0t"))))

(define failures (run-tests w41-pro-spellcaster-and-det-nuke-suite))
(when (> failures 0)
  (exit 1))
