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
         "../lib/tactics/pro-spellcaster-micro.rkt"
         "../lib/tactics/squad-abilities.rkt"
         "../lib/tactics/squad-registry.rkt")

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
     (define obs-front (mk-unit 'observer 140.4 89.0 #:id 710351 #:flying? #t))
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
                   "112-army-supply (184/200) maxed deathball promotes cohesively into main-army"))))

(define failures (run-tests w41-pro-spellcaster-and-det-nuke-suite))
(when (> failures 0)
  (exit 1))
