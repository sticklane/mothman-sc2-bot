#lang racket/base

;; =============================================================================
;; `tests/l66-mode-and-stealth-safety-test.rkt`
;; Standalone Unit & Performance Suite for Pure L2c `mode-and-stealth-safety.rkt`
;; =============================================================================

(require racket/list
         racket/math
         racket/set
         "../lib/tactics/mode-and-stealth-safety.rkt"
         "../lib/tactics/unit-mode-micro.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/opponent-world-model.rkt"
         "../lib/plan/macro-ability-policy.rkt"
         "../lib/engine/arbiter.rkt"
         "../lib/sc2-game-constants.rkt")

(define tests-run 0)
(define tests-passed 0)
(define tests-failed 0)

(define (check-true name cond-val [detail ""])
  (set! tests-run (add1 tests-run))
  (if cond-val
      (begin
        (set! tests-passed (add1 tests-passed))
        (printf "  [PASS] ~a\n" name))
      (begin
        (set! tests-failed (add1 tests-failed))
        (printf "  [FAIL] ~a ~a\n" name detail))))

(define (mk-info tag utype x y
                 #:flying? [fly? #f]
                 #:burrowed? [bur? #f]
                 #:cloaked? [clk? #f]
                 #:detected? [det? #f]
                 #:energy [en 0.0]
                 #:build-progress [bp 1.0]
                 #:order-ability-id [ab 0]
                 #:order-target-x [otx #f]
                 #:order-target-y [oty #f]
                 #:structure? [struct? #f]
                 #:worker? [wrk? #f]
                 #:townhall? [th? #f]
                 #:combat? [cmb? #f])
  (ms-unit-info tag utype (exact->inexact x) (exact->inexact y)
                0.0 0.0 0.5 fly? bur? clk? det?
                (exact->inexact en) (exact->inexact bp)
                ab otx oty struct? wrk? th? cmb?))

(printf "=== Loop 66 Mode & Stealth Safety Leaf Test Suite ===\n")

;; -----------------------------------------------------------------------------
;; 1. Supply Depot Raise/Lower Hysteresis, Fast-Breach Range, Urgent Transit,
;;    Footprint Guard, External Depot-CD Sync & `clear-mode-stealth-depot-cooldown!`
;; -----------------------------------------------------------------------------
(let ()
  (define st (make-mode-stealth-state))
  (define ext-cd (make-hasheqv))
  ;; Standard enemy (Marine 48) at 14.5t -> does NOT raise lowered depot (14.0t threshold)
  (define d-low (mk-info 101 47 50.0 50.0 #:structure? #t))
  (define e-mar-145 (mk-info 201 48 64.5 50.0 #:combat? #t))
  (define p0 (plan-mode-and-stealth-safety!
              st #:loop 500 #:self-units (list d-low) #:enemy-units (list e-mar-145)
              #:depot-cooldown-ht ext-cd))
  (check-true "L66-MS-1a-depot-standard-14.5t-no-raise"
              (null? (mode-stealth-plan-directives p0))
              (format "got=~a" (mode-stealth-plan-directives p0)))

  ;; Fast-breach Zergling (105) at 15.5t -> DOES raise lowered depot (`16.0t` fast-breach threshold)!
  (define e-ling-155 (mk-info 202 105 65.5 50.0 #:combat? #t))
  (define p1 (plan-mode-and-stealth-safety!
              st #:loop 501 #:self-units (list d-low) #:enemy-units (list e-ling-155)
              #:depot-cooldown-ht ext-cd))
  (define dirs1 (mode-stealth-plan-directives p1))
  (check-true "L66-MS-1b-depot-fast-breach-15.5t-raises-558-and-syncs-cd"
              (and (= (length dirs1) 1)
                   (= (ms-directive-ability-id (first dirs1)) 558)
                   (equal? (ms-directive-unit-tags (first dirs1)) '(101))
                   (set-member? (mode-stealth-plan-claimed-mode-unit-tags p1) 101)
                   (= (hash-ref ext-cd 101 0) (+ 501 44)))
              (format "dirs=~a cd=~a" dirs1 (hash-ref ext-cd 101 0)))

  (define rim
    (plan-mode-and-stealth-safety!
     (make-mode-stealth-state) #:loop 501
     #:self-units (list (mk-info 102 19 50.0 50.0 #:structure? #t))
     #:enemy-units (list (mk-info 203 105 67.25 50.0 #:combat? #t))))
  (check-true "Keep the depot raised across the full fast-unit margin"
              (null? (mode-stealth-plan-directives rim))
              (format "got=~a" (mode-stealth-plan-directives rim)))

  ;; Footprint guard: friendly Marine standing on depot footprint (`<= 1.40t`) blocks raise!
  (define d-low2 (mk-info 102 47 50.0 50.0 #:structure? #t))
  (define ally-on-foot (mk-info 150 48 50.8 50.5 #:combat? #t))
  (define e-ling-4 (mk-info 203 105 54.0 50.0 #:combat? #t))
  (check-true "L66-MS-1c-footprint-helper-true"
              (and (friendly-unit-on-depot-footprint-info? 50.0 50.0 (list ally-on-foot)) #t))
  (define p2 (plan-mode-and-stealth-safety!
              st #:loop 502 #:self-units (list d-low2 ally-on-foot) #:enemy-units (list e-ling-4)))
  (check-true "L66-MS-1d-footprint-blocks-raise"
              (null? (mode-stealth-plan-directives p2))
              (format "got=~a" (mode-stealth-plan-directives p2)))

  ;; Batched multi-tag lower (`556`) with urgent friendly transit (`36f` cooldown) + `explicit-depot-tags` skip
  (define d-r1 (mk-info 103 19 60.0 60.0 #:structure? #t))
  (define d-r2 (mk-info 104 19 62.0 60.0 #:structure? #t))
  (define d-r3-exp (mk-info 105 19 64.0 60.0 #:structure? #t))
  (define ally-transiting (mk-info 151 48 60.0 62.5 #:combat? #t
                                   #:order-ability-id 16 #:order-target-x 90.0 #:order-target-y 90.0))
  (check-true "L66-MS-1e-transit-helper-true"
              (and (friendly-unit-requesting-depot-transit-info? 60.0 60.0 (list ally-transiting)) #t))
  (define p3 (plan-mode-and-stealth-safety!
              st #:loop 550
              #:self-units (list d-r1 d-r2 d-r3-exp ally-transiting)
              #:enemy-units '()
              #:explicit-depot-tags (seteqv 105)))
  (define dirs3 (mode-stealth-plan-directives p3))
  (check-true "L66-MS-1f-batched-urgent-depot-lower-556-and-explicit-skip"
              (and (= (length dirs3) 1)
                   (= (ms-directive-ability-id (first dirs3)) 556)
                   (equal? (ms-directive-unit-tags (first dirs3)) '(103 104))
                   (ms-directive-urgent? (first dirs3))
                   (not (set-member? (mode-stealth-plan-claimed-mode-unit-tags p3) 105))
                   (= (hash-ref (mode-stealth-state-depot-toggle-cooldown st) 103 0) (+ 550 36)))
              (format "dirs=~a cd103=~a" dirs3 (hash-ref (mode-stealth-state-depot-toggle-cooldown st) 103 0)))

  ;; `clear-mode-stealth-depot-cooldown!` immediately unblocks depot 103 on next loop (`551`)!
  (clear-mode-stealth-depot-cooldown! st 103)
  (define p4 (plan-mode-and-stealth-safety!
              st #:loop 551 #:self-units (list d-r1) #:enemy-units '()))
  (check-true "L66-MS-1g-clear-depot-cooldown-immediate-retry"
              (and (= (length (mode-stealth-plan-directives p4)) 1)
                   (= (ms-directive-ability-id (first (mode-stealth-plan-directives p4))) 556))
              (format "got=~a" (mode-stealth-plan-directives p4))))

;; -----------------------------------------------------------------------------
;; 2. Siege Tank Unsiege (390), Lurker Unburrow (2110), Widow Mine Hysteresis
;; -----------------------------------------------------------------------------
(let ()
  (define st (make-mode-stealth-state))
  (define tank (mk-info 301 32 40.0 40.0 #:combat? #t))
  (define lurk (mk-info 302 503 80.0 80.0 #:burrowed? #t #:combat? #t))
  (define e-air-near-lurk (mk-info 401 55 84.0 80.0 #:flying? #t #:combat? #t))
  (define e-far-from-tank (mk-info 402 48 60.0 40.0 #:combat? #t)) ;; 20.0t > 15.5t
  (define p1 (plan-mode-and-stealth-safety!
              st #:loop 1000
              #:self-units (list tank lurk)
              #:enemy-units (list e-air-near-lurk e-far-from-tank)))
  (define abs1 (map ms-directive-ability-id (mode-stealth-plan-directives p1)))
  (check-true "L66-MS-2a-tank-unsiege-390-and-lurker-unburrow-2110-ignores-flyer"
              (and (memv 390 abs1) (memv 2110 abs1) #t)
              (format "abs=~a" abs1))

  ;; On cooldown at loop 1020 -> suppressed
  (define p2 (plan-mode-and-stealth-safety!
              st #:loop 1020 #:self-units (list tank lurk) #:enemy-units '()))
  (check-true "L66-MS-2b-mode-toggle-44f-cooldown"
              (null? (mode-stealth-plan-directives p2))
              (format "got=~a" (mode-stealth-plan-directives p2)))

  ;; W59-P0-3A: Widow Mine (498 -> 2095 burrow <= 11.0t; 500 -> 2097 unburrow strictly requires
  ;; >= 358f dwell, > 20.0t clear of both visible & 15s remembered enemies, > 12t from TH, & army > 18t)
  (define wm-unbur (mk-info 303 498 100.0 100.0 #:combat? #t))
  (define e-near-wm (mk-info 403 48 108.0 100.0 #:combat? #t)) ;; 8.0t <= 11.0t
  (define pw1 (plan-mode-and-stealth-safety!
               st #:loop 1100 #:self-units (list wm-unbur) #:enemy-units (list e-near-wm)))
  (check-true "L66-MS-2c-widow-mine-burrow-2095"
              (and (= (length (mode-stealth-plan-directives pw1)) 1)
                   (= (ms-directive-ability-id (first (mode-stealth-plan-directives pw1))) 2095)))

  ;; Now burrowed (500), enemy gone at loop 1300 (200f < 358f dwell AND remembered <= 15s!) -> holds burrowed!
  (define wm-bur (mk-info 303 500 100.0 100.0 #:burrowed? #t #:combat? #t))
  (define pw2 (plan-mode-and-stealth-safety!
               st #:loop 1300 #:self-units (list wm-bur) #:enemy-units '()))
  (check-true "L66-MS-2d-widow-mine-holds-before-358f-dwell"
              (null? (mode-stealth-plan-directives pw2)))

  ;; Visible enemy at 18.0t (<= 20.0t clear radius) at loop 1460 (>= 358f) -> STILL holds burrowed!
  (define e-18t-wm (mk-info 404 48 118.0 100.0 #:combat? #t)) ;; 18.0t <= 20.0t
  (define pw2b (plan-mode-and-stealth-safety!
                st #:loop 1460 #:self-units (list wm-bur) #:enemy-units (list e-18t-wm)))
  (check-true "W59-P0-3A-widow-mine-holds-visible-enemy-within-20t"
              (null? (mode-stealth-plan-directives pw2b)))

  ;; Enemy steps into fog at loop 1560 (100f < 336f remembered TTL & < 358f since refresh) -> STILL holds burrowed!
  (define pw2c (plan-mode-and-stealth-safety!
                st #:loop 1560 #:self-units (list wm-bur) #:enemy-units '()))
  (check-true "W59-P0-3A-widow-mine-holds-remembered-enemy-15s"
              (null? (mode-stealth-plan-directives pw2c)))

  ;; At loop 1830 (>= 358f clear since 1460 & > 336f memory expiry), friendly TownHall 8.0t away (<= 12.0t) -> holds!
  (define th-near (mk-info 310 132 108.0 100.0 #:structure? #t #:townhall? #t))
  (define pw3 (plan-mode-and-stealth-safety!
               st #:loop 1830 #:self-units (list wm-bur th-near) #:enemy-units '()))
  (check-true "L66-MS-2e-widow-mine-holds-near-townhall-12t"
              (null? (mode-stealth-plan-directives pw3)))

  ;; At loop 1830 with nearby allied combat army (8.0t <= 18.0t) -> holds burrowed covering army!
  (define ally-mar (mk-info 311 48 108.0 100.0 #:combat? #t))
  (define pw3b (plan-mode-and-stealth-safety!
                st #:loop 1830 #:self-units (list wm-bur ally-mar) #:enemy-units '()))
  (check-true "W59-P0-3A-widow-mine-holds-near-allied-army-18t"
              (null? (mode-stealth-plan-directives pw3b)))

  ;; Without nearby TownHall/army at loop 1830 (>= 358f dwell & > 20.0t clear of visible/remembered) -> unburrows (2097)!
  (define pw4 (plan-mode-and-stealth-safety!
               st #:loop 1830 #:self-units (list wm-bur) #:enemy-units '()))
  (check-true "L66-MS-2f-widow-mine-unburrows-2097-after-358f-far-from-th"
              (and (= (length (mode-stealth-plan-directives pw4)) 1)
                   (= (ms-directive-ability-id (first (mode-stealth-plan-directives pw4))) 2097))))

;; -----------------------------------------------------------------------------
;; 3. Emergency Mobile Detector Intercept: Priority (-10t Cloaked Raider vs -4t Mine),
;;    Cluster Centroid, Unmorph 1912->3745 / 1911->3739, `claimed-detector-tags`,
;;    Scout Lease Preemption, & `explicit-combat-tags` Respect
;; -----------------------------------------------------------------------------
(let ()
  (define st (make-mode-stealth-state))
  ;; One Overseer (129) with a lower-priority `'scout` lease (prio 70 < 75 `'detector-escort`),
  ;; one explicit-combat Observer (82) that must NOT be stolen,
  ;; plus one sieged Overseer (1912) and one sieged Observer (1911).
  (define wrk (mk-info 501 45 30.0 30.0 #:worker? #t))
  (define ally-c (mk-info 502 105 34.0 30.0 #:combat? #t))
  (define ov-scout (mk-info 510 129 60.0 60.0 #:flying? #t #:order-ability-id 16 #:order-target-x 140.0 #:order-target-y 140.0))
  (define obs-exp (mk-info 511 82 35.0 30.0 #:flying? #t))
  ;; Cloaked Banshee raiding workers at (32, 30) AND burrowed Widow Mine 5t away from another unit at (90, 90)
  (define e-banshee (mk-info 601 55 32.0 30.0 #:flying? #t #:cloaked? #t #:detected? #f #:combat? #t))
  (define e-dt-cl   (mk-info 602 76 36.0 30.0 #:cloaked? #t #:detected? #f #:combat? #t)) ;; 4t from Banshee -> cluster centroid (34, 30)
  (define e-mine    (mk-info 603 500 90.0 90.0 #:burrowed? #t #:detected? #f #:combat? #t))
  (define leases (hasheqv 510 (unit-role-lease 'scout 70 0 140.0 140.0 5000)))
  (define p (plan-mode-and-stealth-safety!
             st #:loop 2000
             #:self-units (list wrk ally-c ov-scout obs-exp)
             #:enemy-units (list e-mine e-banshee e-dt-cl)
             #:explicit-combat-tags (seteqv 511)
             #:role-leases leases))
  (define dirs (mode-stealth-plan-directives p))
  (define d1 (and (= (length dirs) 1) (first dirs)))
  (check-true "L66-MS-3a-detector-preempts-scout-prioritizes-raider-cluster-and-respects-explicit"
              (and (mode-stealth-plan-uncovered-stealth-present? p)
                   d1
                   (= (ms-directive-ability-id d1) 16)
                   (equal? (ms-directive-unit-tags d1) '(510))
                   (ms-directive-urgent? d1)
                   ;; Centroid of (32,30) & (36,30) is (34,30), ally-c is at (34,30) -> aim near (34,30)!
                   (<= (abs (- (ms-directive-target-x d1) 34.0)) 0.5)
                   (<= (abs (- (ms-directive-target-y d1) 30.0)) 0.5)
                   (set-member? (mode-stealth-plan-claimed-detector-tags p) 510)
                   (not (set-member? (mode-stealth-plan-claimed-detector-tags p) 511)))
              (format "dirs=~a claimed=~a" dirs (mode-stealth-plan-claimed-detector-tags p)))

  ;; Unmorph sieged detectors (`1912 -> 3745`, `1911 -> 3739`) on two separate stealth fronts
  (define ov-s (mk-info 520 1912 30.0 30.0 #:flying? #t))
  (define ob-s (mk-info 521 1911 110.0 110.0 #:flying? #t))
  (define e-dt1 (mk-info 610 76 35.0 30.0 #:cloaked? #t #:detected? #f #:combat? #t))
  (define e-dt2 (mk-info 611 76 115.0 110.0 #:cloaked? #t #:detected? #f #:combat? #t))
  (define pu (plan-mode-and-stealth-safety!
              st #:loop 2010
              #:self-units (list ov-s ob-s)
              #:enemy-units (list e-dt1 e-dt2)))
  (define u-abs (map ms-directive-ability-id (mode-stealth-plan-directives pu)))
  (check-true "L66-MS-3b-sieged-detector-unmorph-3745-and-3739"
              (and (memv 3745 u-abs)
                   (memv 3739 u-abs)
                   (set-member? (mode-stealth-plan-claimed-detector-tags pu) 520)
                   (set-member? (mode-stealth-plan-claimed-detector-tags pu) 521))
              (format "u-abs=~a claimed=~a" u-abs (mode-stealth-plan-claimed-detector-tags pu))))

;; -----------------------------------------------------------------------------
;; 4. Emergency Terran OC Scanner Sweep (399): 1.6x vs 1.5x Scoring, 160f Cell
;;    Non-Stack, `explicit-scan-oc-tags` Skip, & Arbiter Energy Win over MULE
;; -----------------------------------------------------------------------------
(let ()
  (define st (make-mode-stealth-state))
  (define ledger (make-arbiter-ledger))
  (define oc1 (mk-info 701 132 30.0 30.0 #:energy 50.0 #:structure? #t #:townhall? #t))
  (define oc2-exp (mk-info 702 132 35.0 30.0 #:energy 120.0 #:structure? #t #:townhall? #t))
  (define scv1 (mk-info 710 45 28.0 30.0 #:worker? #t))
  (define scv2 (mk-info 711 45 78.0 80.0 #:worker? #t))
  ;; Banshee raiding scv1 (1.6x weight) vs lone Widow Mine near scv2 (1.5x weight) -> Scans Banshee!
  (define e-ban (mk-info 801 55 32.0 30.0 #:flying? #t #:cloaked? #t #:detected? #f #:combat? #t))
  (define e-wm  (mk-info 802 500 80.0 80.0 #:burrowed? #t #:detected? #f #:combat? #t))
  (define ps1 (plan-mode-and-stealth-safety!
               st #:loop 3000
               #:self-units (list oc1 oc2-exp scv1 scv2)
               #:enemy-units (list e-wm e-ban)
               #:explicit-scan-oc-tags (seteqv 702)
               #:arbiter-ledger ledger))
  (define sdirs1 (mode-stealth-plan-directives ps1))
  (define sd1 (and (= (length sdirs1) 1) (first sdirs1)))
  (check-true "L66-MS-4a-emerg-scan-399-picks-1.6x-raider-skips-explicit-oc-claims-701"
              (and sd1
                   (= (ms-directive-ability-id sd1) 399)
                   (equal? (ms-directive-unit-tags sd1) '(701))
                   (ms-directive-urgent? sd1)
                   (<= (abs (- (ms-directive-target-x sd1) 32.0)) 0.5)
                   (<= (abs (- (ms-directive-target-y sd1) 30.0)) 0.5)
                   (set-member? (mode-stealth-plan-claimed-scan-oc-tags ps1) 701)
                   (not (set-member? (mode-stealth-plan-claimed-scan-oc-tags ps1) 702)))
              (format "dirs=~a claimed=~a" sdirs1 (mode-stealth-plan-claimed-scan-oc-tags ps1)))

  ;; 160f cell non-stack cooldown blocks repeat scan on same cell at loop 3050, allows at loop 3160!
  (define ps2 (plan-mode-and-stealth-safety!
               st #:loop 3050
               #:self-units (list oc1 scv1)
               #:enemy-units (list e-ban)
               #:arbiter-ledger ledger))
  (define ps3 (plan-mode-and-stealth-safety!
               st #:loop 3160
               #:self-units (list oc1 scv1)
               #:enemy-units (list e-ban)
               #:arbiter-ledger ledger))
  (check-true "L66-MS-4b-emerg-scan-160f-cell-nonstack"
              (and (null? (mode-stealth-plan-directives ps2))
                   (= (length (mode-stealth-plan-directives ps3)) 1)
                   (= (ms-directive-ability-id (first (mode-stealth-plan-directives ps3))) 399))
              (format "ps2=~a ps3=~a" (mode-stealth-plan-directives ps2) (mode-stealth-plan-directives ps3)))

  ;; Direct arbiter-resolve! verification: Scan (prio 980, 50e) beats competing MULE (prio 700, 50e) on 50e OC
  (define comp-ledger (make-arbiter-ledger))
  (define comp-res
    (arbiter-resolve!
     comp-ledger 3200
     (make-arbiter-budget-snapshot #:caster-energy-by-tag (hasheqv 701 50.0))
     (list (make-proposal 'mule-701 'macro-ability-policy 'energy 700.0 '(cast-mule 701)
                          #:energy (make-proposal-energy 701 'orbital-command 50.0))
           (make-proposal 'scan-701 'mode-and-stealth-safety 'tactics 980.0 '(scan 701 32.0 30.0)
                          #:claim (make-proposal-claim '(701) #:role 'detector-escort #:lease-ttl 0)
                          #:energy (make-proposal-energy 701 'orbital-command 50.0)))))
  (check-true "L66-MS-4c-arbiter-scan-980-beats-mule-700-on-50e-oc"
              (and (equal? (arbiter-result-approved-actions comp-res) '((scan 701 32.0 30.0)))
                   (= (length (arbiter-result-override-signals comp-res)) 1)
                   (eq? (override-signal-reason (first (arbiter-result-override-signals comp-res)))
                        'energy-reserved))))

;; -----------------------------------------------------------------------------
;; 5. Frame-Rewind Full State Reset & Hot-Path Performance (< 0.12 ms/step)
;; -----------------------------------------------------------------------------
(let ()
  (define st (make-mode-stealth-state))
  (define d1 (mk-info 901 19 50.0 50.0 #:structure? #t))
  (plan-mode-and-stealth-safety! st #:loop 4000 #:self-units (list d1) #:enemy-units '())
  ;; Rewind to loop 4 -> resets all cooldown tables so depot toggles immediately again!
  (define p-rew (plan-mode-and-stealth-safety! st #:loop 4 #:self-units (list d1) #:enemy-units '()))
  (check-true "L66-MS-5a-frame-rewind-resets-all-cooldowns"
              (and (= (length (mode-stealth-plan-directives p-rew)) 1)
                   (= (ms-directive-ability-id (first (mode-stealth-plan-directives p-rew))) 556)))

  ;; Performance benchmark: 500 typical midgame steps with 60 self + 40 enemy units
  (define self60
    (append (list (mk-info 910 19 40.0 40.0 #:structure? #t)
                  (mk-info 911 132 30.0 30.0 #:energy 80.0 #:structure? #t #:townhall? #t)
                  (mk-info 912 32 60.0 60.0 #:combat? #t))
            (for/list ([i (in-range 57)])
              (mk-info (+ 920 i) 48 (+ 50.0 (* 0.5 i)) 50.0 #:combat? #t))))
  (define enemy40
    (for/list ([i (in-range 40)])
      (mk-info (+ 1920 i) 105 (+ 65.0 (* 0.4 i)) 65.0 #:combat? #t)))
  (define t0 (current-inexact-milliseconds))
  (for ([k (in-range 500)])
    (plan-mode-and-stealth-safety! st #:loop (+ 100 k) #:self-units self60 #:enemy-units enemy40))
  (define avg-ms (/ (- (current-inexact-milliseconds) t0) 500.0))
  (check-true (format "L66-MS-5b-hotpath-avg-step-lt-0.12ms (avg=~a ms/step)"
                      (/ (round (* avg-ms 10000.0)) 10000.0))
              (< avg-ms 0.12)))

;; -----------------------------------------------------------------------------
;; 6. Loop 90B: Active-Scan DT Focus-Fire Override & Defensive Raven
;;    Mineral-Line Anchor (`7-9t` Behind Marines Over Threatened Mineral Line)
;; -----------------------------------------------------------------------------
(let ()
  (define st (make-mode-stealth-state))
  ;; (6a) Active Scanner Sweep covering DTs (`<= 10.5t`):
  ;; - Marks `uncovered-stealth-present? = #f` (no wasted duplicate scan or anti-stealth retreat)
  ;; - Claims nearby Marines (`<= 14.0t`) in `claimed-mode-unit-tags` (suppressing downstream kite)
  ;; - Emits urgent batched `ATTACK (23)` (`'active-scan-dt-focus-fire`) for retreating/idle Marines
  ;; - Skips redundant `ATTACK (23)` for Marines already attacking the DT while STILL claiming them!
  (define oc (mk-info 1001 132 46.0 50.0 #:energy 100.0 #:structure? #t #:townhall? #t))
  (define m-retreat (mk-info 1011 48 51.0 50.0 #:combat? #t
                             #:order-ability-id 16 #:order-target-x 40.0 #:order-target-y 50.0))
  (define m-idle    (mk-info 1012 48 51.5 51.0 #:combat? #t))
  (define m-already (mk-info 1013 48 52.0 49.5 #:combat? #t
                             #:order-ability-id 23 #:order-target-x 58.0 #:order-target-y 50.0))
  (define m-far     (mk-info 1014 48 90.0 90.0 #:combat? #t))
  (define dt1 (mk-info 1051 76 58.0 50.0 #:cloaked? #t #:detected? #t #:combat? #t))
  (define dt2 (mk-info 1052 76 60.0 50.5 #:cloaked? #t #:detected? #f #:combat? #t))
  (define p-scan
    (plan-mode-and-stealth-safety!
     st #:loop 5000
     #:self-units (list oc m-retreat m-idle m-already m-far)
     #:enemy-units (list dt1 dt2)
     #:explicit-combat-tags (seteqv 1011 1012 1013)
     #:active-scan-pts (list (cons 58.5 50.0))))
  (define ff-dirs
    (filter (lambda (d) (eq? (ms-directive-reason d) 'active-scan-dt-focus-fire))
            (mode-stealth-plan-directives p-scan)))
  (define scan-dirs
    (filter (lambda (d) (= (ms-directive-ability-id d) 399))
            (mode-stealth-plan-directives p-scan)))
  (define ff1 (and (= (length ff-dirs) 1) (first ff-dirs)))
  (define claimed-m (mode-stealth-plan-claimed-mode-unit-tags p-scan))
  (check-true "L66-MS-6a-active-scan-dt-focus-fire-claims-marines-blocks-kite-and-no-dup-scan"
              (and (not (mode-stealth-plan-uncovered-stealth-present? p-scan))
                   (null? scan-dirs)
                   ff1
                   (= (ms-directive-ability-id ff1) 23)
                   (ms-directive-urgent? ff1)
                   (equal? (ms-directive-unit-tags ff1) '(1011 1012))
                   (<= (abs (- (ms-directive-target-x ff1) 58.0)) 0.5)
                   (<= (abs (- (ms-directive-target-y ff1) 50.0)) 0.5)
                   (set-member? claimed-m 1011)
                   (set-member? claimed-m 1012)
                   (set-member? claimed-m 1013)
                   (not (set-member? claimed-m 1014)))
              (format "uncov=~a dirs=~a claimed=~a"
                      (mode-stealth-plan-uncovered-stealth-present? p-scan)
                      (mode-stealth-plan-directives p-scan)
                      claimed-m))

  ;; (6b) Defensive Raven mineral-line anchor in `plan-mode-and-stealth-safety!`:
  ;; - Raven drifted forward (`x=55.5`, ahead of Marines at `52.8`, only `4.0t` from DTs at `59.5`)
  ;;   pulls BACK to `7-9t` (`~8.0t`) behind Marines over the SCV mineral line (`46.8, 50.0`),
  ;;   keeping all 3 DTs inside `11.0t` detection!
  (define cc   (mk-info 1101 18 50.0 50.0 #:structure? #t #:townhall? #t))
  (define scv1 (mk-info 1102 45 46.8 49.0 #:worker? #t))
  (define scv2 (mk-info 1103 45 46.8 51.0 #:worker? #t))
  (define mar1 (mk-info 1111 48 52.8 49.0 #:combat? #t))
  (define mar2 (mk-info 1112 48 52.8 50.5 #:combat? #t))
  (define rv-fwd (mk-info 1120 56 55.5 50.0 #:flying? #t #:energy 75.0))
  (define dta (mk-info 1151 76 59.5 49.2 #:cloaked? #t #:detected? #t #:combat? #t))
  (define dtb (mk-info 1152 76 59.5 49.9 #:cloaked? #t #:detected? #t #:combat? #t))
  (define dtc (mk-info 1153 76 59.5 50.6 #:cloaked? #t #:detected? #t #:combat? #t))
  (define p-rv-fwd
    (plan-mode-and-stealth-safety!
     st #:loop 5100
     #:self-units (list cc scv1 scv2 mar1 mar2 rv-fwd)
     #:enemy-units (list dta dtb dtc)))
  (define rv-dirs
    (filter (lambda (d) (eq? (ms-directive-reason d) 'defensive-raven-dt-anchor))
            (mode-stealth-plan-directives p-rv-fwd)))
  (define rvd1 (and (= (length rv-dirs) 1) (first rv-dirs)))
  (define ax1 (and rvd1 (ms-directive-target-x rvd1)))
  (define ay1 (and rvd1 (ms-directive-target-y rvd1)))
  (define d-ax-dt (and ax1 ay1 (sqrt (+ (sqr (- ax1 59.5)) (sqr (- ay1 49.9))))))
  (check-true "L66-MS-6b-raven-forward-drift-pulls-back-7-to-9t-behind-marines-over-minerals"
              (and rvd1
                   (= (ms-directive-ability-id rvd1) 16)
                   (equal? (ms-directive-unit-tags rvd1) '(1120))
                   (ms-directive-urgent? rvd1)
                   (set-member? (mode-stealth-plan-claimed-detector-tags p-rv-fwd) 1120)
                   (<= ax1 52.5) ;; strictly behind Marines (`x=52.8`) over mineral line!
                   (>= d-ax-dt 7.0)
                   (<= d-ax-dt 9.2))
              (format "dir=~a d=~a claimed=~a" rvd1 d-ax-dt
                      (mode-stealth-plan-claimed-detector-tags p-rv-fwd)))

  ;; Once Raven is safely anchored at `(51.6, 51.8)` (`8.1t` behind Marines), it stays steady
  ;; (no move spam) AND STILL claims tag `1120` in `claimed-detector-tags`!
  (define rv-ok (mk-info 1120 56 51.6 51.8 #:flying? #t #:energy 75.0))
  (define p-rv-ok
    (plan-mode-and-stealth-safety!
     st #:loop 5105
     #:self-units (list cc scv1 scv2 mar1 mar2 rv-ok)
     #:enemy-units (list dta dtb dtc)))
  (check-true "L66-MS-6c-raven-already-anchored-holds-steady-and-stays-claimed"
              (and (null? (mode-stealth-plan-directives p-rv-ok))
                   (set-member? (mode-stealth-plan-claimed-detector-tags p-rv-ok) 1120))
              (format "dirs=~a claimed=~a"
                      (mode-stealth-plan-directives p-rv-ok)
                      (mode-stealth-plan-claimed-detector-tags p-rv-ok)))

  ;; Raven executing active Auto-Turret (`1764`) spell is NOT interrupted by anchor!
  (define rv-spell (mk-info 1120 56 55.5 50.0 #:flying? #t #:energy 75.0
                            #:order-ability-id 1764 #:order-target-x 58.0 #:order-target-y 50.0))
  (define p-rv-sp
    (plan-mode-and-stealth-safety!
     st #:loop 5110
     #:self-units (list cc scv1 scv2 mar1 mar2 rv-spell)
     #:enemy-units (list dta dtb dtc)))
  (check-true "L66-MS-6d-raven-active-spell-order-not-interrupted"
              (and (null? (mode-stealth-plan-directives p-rv-sp))
                   (not (set-member? (mode-stealth-plan-claimed-detector-tags p-rv-sp) 1120)))
              (format "dirs=~a claimed=~a"
                      (mode-stealth-plan-directives p-rv-sp)
                      (mode-stealth-plan-claimed-detector-tags p-rv-sp)))

  ;; Enemy Stalker (`74`, AA) at `(57.0, 50.0)` pushes Raven anchor back to `>= 9.5t` AA standoff!
  (define e-stalk (mk-info 1160 74 57.0 50.0 #:combat? #t))
  (define p-rv-aa
    (plan-mode-and-stealth-safety!
     st #:loop 5115
     #:self-units (list cc scv1 scv2 mar1 mar2 rv-fwd)
     #:enemy-units (list dta dtb dtc e-stalk)))
  (define rvd-aa (first (filter (lambda (d) (eq? (ms-directive-reason d) 'defensive-raven-dt-anchor))
                                (mode-stealth-plan-directives p-rv-aa))))
  (define d-aa (sqrt (+ (sqr (- (ms-directive-target-x rvd-aa) 57.0))
                        (sqr (- (ms-directive-target-y rvd-aa) 50.0)))))
  (check-true "L66-MS-6e-raven-anchor-maintains-9.5t-aa-standoff"
              (>= d-aa 9.45)
              (format "target=(~a,~a) d-aa=~a"
                      (ms-directive-target-x rvd-aa) (ms-directive-target-y rvd-aa) d-aa))

  ;; (6f) Phase-7 runtime `plan-mobile-detector-cloak-and-home-escort` NEVER pushes Raven ahead
  ;; of Marines on `rd15` geometry (`51.6 -> 54.0` bug fixed!), and pulls forward-drifted Raven back!
  (define h-cc (hasheq 'id 1101 'type 'command-center 'x 50.0 'y 50.0))
  (define h-scv (hasheq 'id 1102 'type 'scv 'x 46.8 'y 50.0))
  (define h-mar1 (hasheq 'id 1111 'type 'marine 'x 52.8 'y 49.0))
  (define h-mar2 (hasheq 'id 1112 'type 'marine 'x 52.8 'y 50.5))
  (define h-rv-ok (hasheq 'id 1120 'type 'raven 'x 51.6 'y 51.8))
  (define h-rv-fwd (hasheq 'id 1120 'type 'raven 'x 55.5 'y 50.0))
  (define h-dts (list (hasheq 'id 1151 'type 'dark-templar 'x 59.5 'y 49.2 'cloak 2)
                      (hasheq 'id 1152 'type 'dark-templar 'x 59.5 'y 49.9 'cloak 2)
                      (hasheq 'id 1153 'type 'dark-templar 'x 59.5 'y 50.6 'cloak 2)))
  (define-values (cmds-ok cids-ok _esc-ok)
    (plan-mobile-detector-cloak-and-home-escort
     #:ally-units (list h-scv h-mar1 h-mar2 h-rv-ok)
     #:ally-buildings (list h-cc)
     #:combat-units (list h-mar1 h-mar2)
     #:enemy-units h-dts
     #:enemy-buildings '()
     #:base-x 50.0 #:base-y 50.0 #:enemy-x 110.0 #:enemy-y 50.0
     #:frame 5200 #:enemy-race 'Protoss))
  (define rv-moves-ok (filter (lambda (c) (and (pair? c) (eq? (first c) 'move) (eqv? (second c) 1120))) cmds-ok))
  (define-values (cmds-fwd cids-fwd _esc-fwd)
    (plan-mobile-detector-cloak-and-home-escort
     #:ally-units (list h-scv h-mar1 h-mar2 h-rv-fwd)
     #:ally-buildings (list h-cc)
     #:combat-units (list h-mar1 h-mar2)
     #:enemy-units h-dts
     #:enemy-buildings '()
     #:base-x 50.0 #:base-y 50.0 #:enemy-x 110.0 #:enemy-y 50.0
     #:frame 5200 #:enemy-race 'Protoss))
  (define rv-moves-fwd (filter (lambda (c) (and (pair? c) (eq? (first c) 'move) (eqv? (second c) 1120))) cmds-fwd))
  (check-true "L66-MS-6f-runtime-cloak-escort-never-pushes-raven-ahead-of-marines"
              (and (null? rv-moves-ok)
                   (memv 1120 cids-ok)
                   (= (length rv-moves-fwd) 1)
                   (<= (third (first rv-moves-fwd)) 52.5)
                   (memv 1120 cids-fwd))
              (format "ok=~a cids-ok=~a fwd=~a cids-fwd=~a"
                      rv-moves-ok cids-ok rv-moves-fwd cids-fwd)))

;; -----------------------------------------------------------------------------
;; 7. W62-P0-3A (#5188648): VikingAssault Anti-Suicide Landing Guard
;; -----------------------------------------------------------------------------
(let ()
  (define vk-f (hasheq 'tag 91001 'unit-type 'viking-fighter 'x 80.0 'y 80.0 'hp 135.0 'max-hp 135.0 'flying? #t))
  (define vk-pair (list vk-f (hasheq 'tag 91002 'unit-type 'viking-fighter 'x 80.5 'y 80.5 'hp 135.0 'max-hp 135.0 'flying? #t)))
  (define ally-mar-8
    (for/list ([i (in-range 8)])
      (hasheq 'tag (+ 91010 i) 'unit-type 'marauder 'x 79.0 'y (+ 78.0 (* 0.5 i)) 'hp 125.0 'max-hp 125.0 'flying? #f)))
  (define e-stalk-4
    (for/list ([i (in-range 4)])
      (hasheq 'tag (+ 91100 i) 'unit-type 'stalker 'x 91.0 'y (+ 78.5 (* 0.8 i)) 'hp 80.0 'max-hp 80.0 'shield 80.0 'max-shield 80.0 'flying? #f)))
  (define e-imm-2
    (list (hasheq 'tag 91110 'unit-type 'immortal 'x 92.0 'y 79.5 'hp 200.0 'max-hp 200.0 'shield 100.0 'max-shield 100.0 'flying? #f)
          (hasheq 'tag 91111 'unit-type 'immortal 'x 92.0 'y 80.5 'hp 200.0 'max-hp 200.0 'shield 100.0 'max-shield 100.0 'flying? #f)))
  (define e-arc-2
    (list (hasheq 'tag 91120 'unit-type 'archon 'x 93.0 'y 79.5 'hp 10.0 'max-hp 10.0 'shield 350.0 'max-shield 350.0 'flying? #f)
          (hasheq 'tag 91121 'unit-type 'archon 'x 93.0 'y 80.5 'hp 10.0 'max-hp 10.0 'shield 350.0 'max-shield 350.0 'flying? #f)))
  (define e-stalk-2
    (list (hasheq 'tag 91130 'unit-type 'stalker 'x 90.0 'y 79.5 'hp 80.0 'max-hp 80.0 'shield 80.0 'max-shield 80.0 'flying? #f)
          (hasheq 'tag 91131 'unit-type 'stalker 'x 90.0 'y 80.5 'hp 80.0 'max-hp 80.0 'shield 80.0 'max-shield 80.0 'flying? #f)))
  (define e-phx-16
    (list (hasheq 'tag 91140 'unit-type 'phoenix 'x 96.0 'y 80.0 'hp 120.0 'max-hp 120.0 'shield 60.0 'max-shield 60.0 'flying? #t)
          (hasheq 'tag 91141 'unit-type 'probe 'x 88.0 'y 80.0 'hp 20.0 'max-hp 20.0 'shield 20.0 'max-shield 20.0 'flying? #f)))
  (define e-nexus-iso
    (list (hasheq 'tag 91150 'unit-type 'nexus 'x 89.0 'y 80.0 'hp 1000.0 'max-hp 1000.0 'shield 1000.0 'max-shield 1000.0 'flying? #f)))
  (define e-probes-iso
    (list (hasheq 'tag 91160 'unit-type 'probe 'x 88.0 'y 79.5 'hp 20.0 'max-hp 20.0 'shield 20.0 'max-shield 20.0 'flying? #f)
          (hasheq 'tag 91161 'unit-type 'probe 'x 88.0 'y 80.5 'hp 20.0 'max-hp 20.0 'shield 20.0 'max-shield 20.0 'flying? #f)))
  (check-true "W62-P0-3A-viking-refuses-4-stalkers-8sup"
              (not (evaluate-viking-mode vk-f e-stalk-4 (cons vk-f ally-mar-8) #:current-frame 18000)))
  (check-true "W62-P0-3A-viking-refuses-2-immortals-8sup"
              (not (evaluate-viking-mode vk-f e-imm-2 (cons vk-f ally-mar-8) #:current-frame 18020)))
  (check-true "W62-P0-3A-viking-refuses-2-archons-8sup"
              (not (evaluate-viking-mode vk-f e-arc-2 (cons vk-f ally-mar-8) #:current-frame 18040)))
  (check-true "W62-P0-3A-viking-refuses-sub-1.60x-parity-into-2-stalkers"
              (not (evaluate-viking-mode vk-f e-stalk-2 vk-pair #:current-frame 18060)))
  (check-true "W62-P0-3A-viking-refuses-air-threat-within-18t"
              (not (evaluate-viking-mode vk-f e-phx-16 (cons vk-f ally-mar-8) #:current-frame 18080)))
  (define d-nx (evaluate-viking-mode vk-f e-nexus-iso (list vk-f) #:current-frame 18100))
  (check-true "W62-P0-3A-viking-lands-on-isolated-undefended-nexus"
              (and d-nx (eq? (unit-mode-directive-ability d-nx) 'morph-viking-assault)))
  (define d-pr (evaluate-viking-mode vk-f e-probes-iso (list vk-f) #:current-frame 18120))
  (check-true "W62-P0-3A-viking-lands-on-isolated-probes"
              (and d-pr (eq? (unit-mode-directive-ability d-pr) 'morph-viking-assault))))

;; -----------------------------------------------------------------------------
;; 8. W68-P0-3: Fragile-Flyer (Oracle / Raven / Viper) AA Firing-Arc Survival Envelope
;; -----------------------------------------------------------------------------
(let ()
  ;; (a) Full-shield Oracle entering >=3 Marines (6.0t <= 5.0+1.5t) or >=3 Stalkers (7.0t <= 6.0+1.5t) disengages immediately!
  (define ora-full (hasheq 'tag 92001 'unit-type 'oracle 'x 80.0 'y 80.0 'hp 100.0 'max-hp 100.0 'shield 60.0 'max-shield 60.0 'energy 80.0 'flying? #t))
  (define ora-lowsh (hasheq 'tag 92002 'unit-type 'oracle 'x 80.0 'y 80.0 'hp 100.0 'max-hp 100.0 'shield 28.0 'max-shield 60.0 'energy 80.0 'flying? #t))
  (define e-mar-3
    (list (hasheq 'tag 92101 'unit-type 'marine 'x 86.0 'y 79.5 'hp 45.0 'max-hp 45.0)
          (hasheq 'tag 92102 'unit-type 'marine 'x 86.0 'y 80.0 'hp 45.0 'max-hp 45.0)
          (hasheq 'tag 92103 'unit-type 'marine 'x 86.0 'y 80.5 'hp 45.0 'max-hp 45.0)))
  (define e-mar-1
    (list (hasheq 'tag 92104 'unit-type 'marine 'x 86.0 'y 80.0 'hp 45.0 'max-hp 45.0)))
  (define e-spore-1
    (list (hasheq 'tag 92105 'unit-type 'spore-crawler 'x 88.0 'y 80.0 'hp 400.0 'max-hp 400.0 'is-building #t)))
  (define d-ora3 (evaluate-fragile-flyer-aa-survival ora-full e-mar-3 #:home-x 32.0 #:home-y 32.0))
  (check-true "W68-P0-3-oracle-disengages-vs-3-marines-in-aa-arc"
              (and d-ora3
                   (eq? (unit-mode-directive-action d-ora3) 'retreat)
                   (eq? (unit-mode-directive-reason d-ora3) 'oracle-fragile-aa-disengage)
                   (< (unit-mode-directive-tx d-ora3) 76.0))
              (format "d-ora3=~a" d-ora3))
  ;; Full-shield Oracle vs 1 lone Marine at 6.0t stays able to raid workers (not false-positive retreat)
  (check-true "W68-P0-3-full-shield-oracle-ignores-single-marine"
              (not (evaluate-fragile-flyer-aa-survival ora-full e-mar-1 #:home-x 32.0 #:home-y 32.0)))
  ;; Once shields drop (<55%, e.g. 28/60), Oracle immediately disengages out of even 1 Marine or 1 Spore Crawler AA arc!
  (define d-low-m (evaluate-fragile-flyer-aa-survival ora-lowsh e-mar-1 #:home-x 32.0 #:home-y 32.0))
  (define d-low-s (evaluate-fragile-flyer-aa-survival ora-lowsh e-spore-1 #:home-x 32.0 #:home-y 32.0))
  (check-true "W68-P0-3-oracle-low-shields-disengages-from-marine-and-spore-aa-arc"
              (and d-low-m (< (unit-mode-directive-tx d-low-m) 76.0)
                   d-low-s (< (unit-mode-directive-tx d-low-s) 76.0))
              (format "d-low-m=~a d-low-s=~a" d-low-m d-low-s))

  ;; (b) Raven (<75e spent or >=3 AA) & Viper (<75e spent or >=3 AA) disengage cleanly outside AA arcs via plan-fragile-flyer-aa-survival
  (define rav-spent (hasheq 'tag 92011 'unit-type 'raven 'x 80.0 'y 80.0 'hp 140.0 'max-hp 140.0 'energy 40.0 'flying? #t))
  (define vip-spent (hasheq 'tag 92012 'unit-type 'viper 'x 80.0 'y 80.0 'hp 150.0 'max-hp 150.0 'energy 45.0 'flying? #t))
  (define e-turret (list (hasheq 'tag 92106 'unit-type 'missile-turret 'x 88.0 'y 80.0 'hp 250.0 'max-hp 250.0 'is-building #t)))
  (define f-dirs (plan-fragile-flyer-aa-survival (list rav-spent vip-spent) e-turret #:home-x 32.0 #:home-y 32.0))
  (check-true "W68-P0-3-spent-raven-and-viper-disengage-missile-turret-aa-arc"
              (and (= (length f-dirs) 2)
                   (andmap (lambda (d) (and (eq? (unit-mode-directive-action d) 'retreat)
                                            (< (unit-mode-directive-tx d) 76.0)))
                           f-dirs))
              (format "f-dirs=~a" f-dirs)))

;; =============================================================================
;; Group 9 (W70-P0-1): Fog-Safe OC Scan Buffer, Detector Stealth Escort & Thor HIP Hold
;; =============================================================================
(let ()
  (define (mk-owm-obs f erace enemy-units)
    (hasheq 'frame f
            'enemy-race erace
            'map-width 200.0
            'map-height 200.0
            'ally-units '()
            'ally-buildings '()
            'enemy-buildings '()
            'enemy-units enemy-units
            'dead-tags '()
            'enemy-main-xy (cons 160.0 160.0)
            'enemy-nat-xy (cons 142.0 150.0)
            'enemy-third-xy (cons 125.0 155.0)))

  ;; 9a. macro-ability-policy.rkt: OC 50e Scanner Sweep buffer preserved when Banshee / DT / WidowMine enters fog
  (define oc-self
    (append (list (macro-self-unit-info 'orbital-command 132 30.0 30.0 10.0 #t #f #t)
                  (macro-self-unit-info 'barracks 21 34.0 34.0 10.0 #t #f #t))
            (for/list ([i (in-range 16)])
              (macro-self-unit-info 'scv 45 (+ 26.0 (* 0.3 i)) 28.0 10.0 #f #t #t))
            (for/list ([i (in-range 6)])
              (macro-self-unit-info 'marine 48 (+ 36.0 (* 0.5 i)) 36.0 10.0 #f #f #t))))
  (define ths-2
    (list (macro-th-info 101 'orbital-command 30.0 30.0 #t #f)
          (macro-th-info 102 'orbital-command 56.0 30.0 #t #f)))
  (define ocs-75e
    (list (macro-oc-info 101 30.0 30.0 75.0)
          (macro-oc-info 102 56.0 30.0 65.0)))
  (define fp-fog-empty
    (build-frame-perception 6000 '() '() '() '() #:race 'Terran))

  ;; Banshee seen by OWM at f=5700, now in fog at f=6000 (fp-fog-empty has 0 visible enemies, fresh latch!)
  (define owm-ban (make-opponent-world-model 'Terran))
  (step-opponent-world-model!
   owm-ban
   (mk-owm-obs 5700 'Terran
               (list (hasheq 'id 93001 'type 'banshee 'x 90.0 'y 90.0 'hp 140 'max-hp 140 'flying? #t))))
  (step-opponent-world-model! owm-ban (mk-owm-obs 6000 'Terran '()))
  (define pol-ban-fog
    (evaluate-terran-mule-policy
     #:latch (make-macro-policy-latch)
     #:loop 6000
     #:ready-ocs ocs-75e
     #:self-units oc-self
     #:enemy-units '()
     #:townhalls ths-2
     #:worker-count 24
     #:known-enemy-race 'Terran
     #:perception fp-fog-empty
     #:owm owm-ban))
  (check-true "W70-P0-1-oc-scan-buffer-held-when-banshee-in-owm-fog"
              (and (not (terran-oc-mule-allowed? pol-ban-fog 101 75.0))
                   (not (terran-oc-mule-allowed? pol-ban-fog 102 65.0))
                   (terran-oc-mule-allowed? pol-ban-fog 101 100.0))
              (format "pol-ban-fog=~s" pol-ban-fog))

  ;; Dark Templar seen via frame-perception on tick 1 (f=4600, before 3:50 TvP timer!), then enters fog on tick 2 (f=4800)
  (define owm-dt (make-opponent-world-model 'Protoss))
  (step-opponent-world-model!
   owm-dt
   (mk-owm-obs 4600 'Protoss
               (list (hasheq 'id 93002 'type 'dark-templar 'x 88.0 'y 88.0 'hp 80 'max-hp 80))))
  (step-opponent-world-model! owm-dt (mk-owm-obs 4800 'Protoss '()))
  (define pol-dt-fog
    (evaluate-terran-mule-policy
     #:latch (make-macro-policy-latch)
     #:loop 4800
     #:ready-ocs (list (macro-oc-info 101 30.0 30.0 100.0)
                       (macro-oc-info 102 56.0 30.0 80.0))
     #:self-units oc-self
     #:enemy-units '()
     #:townhalls ths-2
     #:worker-count 24
     #:known-enemy-race 'Protoss
     #:perception fp-fog-empty
     #:owm owm-dt))
  (check-true "W70-P0-1-oc-scan-buffer-101e-held-when-dt-in-owm-fog"
              (and (= (terran-mule-policy-result-proactive-scan-floor pol-dt-fog) 101.0)
                   (not (terran-oc-mule-allowed? pol-dt-fog 101 100.0))
                   (not (terran-oc-mule-allowed? pol-dt-fog 102 80.0))
                   (terran-oc-mule-allowed? pol-dt-fog 101 101.0))
              (format "pol-dt-fog=~s" pol-dt-fog))

  ;; 4 OCs + Raven + 3 DTs stepping into fog via latch + perception: dedicated cloak keeps 2 OCs reserved in fog!
  (define latch-4oc (make-macro-policy-latch))
  (define ocs-4
    (list (macro-oc-info 101 30.0 30.0 85.0)
          (macro-oc-info 102 56.0 30.0 80.0)
          (macro-oc-info 103 82.0 30.0 70.0)
          (macro-oc-info 104 108.0 30.0 60.0)))
  (define self-with-raven
    (cons (macro-self-unit-info 'raven 56 38.0 38.0 10.0 #f #f #t) oc-self))
  (define fp-3dts-vis
    (build-frame-perception
     7000 '() '()
     (list (hasheq 'tag 93010 'type 'dark-templar 'x 90.0 'y 90.0 'hp 80.0 'max-hp 80.0)
           (hasheq 'tag 93011 'type 'dark-templar 'x 91.0 'y 90.0 'hp 80.0 'max-hp 80.0)
           (hasheq 'tag 93012 'type 'dark-templar 'x 92.0 'y 90.0 'hp 80.0 'max-hp 80.0))
     (list (hasheq 'tag 93019 'type 'dark-shrine 'x 150.0 'y 150.0 'hp 500.0 'max-hp 500.0))
     #:race 'Terran))
  (evaluate-terran-mule-policy
   #:latch latch-4oc #:loop 7000 #:ready-ocs ocs-4 #:self-units self-with-raven
   #:enemy-units '() #:townhalls ths-2 #:worker-count 48 #:known-enemy-race 'Protoss
   #:perception fp-3dts-vis)
  (define pol-4oc-fog
    (evaluate-terran-mule-policy
     #:latch latch-4oc #:loop 7300 #:ready-ocs ocs-4 #:self-units self-with-raven
     #:enemy-units '() #:townhalls ths-2 #:worker-count 48 #:known-enemy-race 'Protoss
     #:perception fp-fog-empty))
  (check-true "W70-P0-1-4oc-mass-stealth-retains-2oc-scan-floor-across-fog-exit"
              (and (= (length (terran-mule-policy-result-proactive-scan-oc-tags pol-4oc-fog)) 2)
                   (not (terran-oc-mule-allowed? pol-4oc-fog 101 85.0))
                   (not (terran-oc-mule-allowed? pol-4oc-fog 102 80.0))
                   (terran-oc-mule-allowed? pol-4oc-fog 103 70.0))
              (format "pol-4oc-fog=~s" pol-4oc-fog))

  ;; 9b. mode-and-stealth-safety.rkt: Mobile detector army escort stays active when stealth/WarpPrism exits into fog
  (define det-raven
    (hasheq 'id 93101 'tag 93101 'type 'raven 'unit-type 'raven
            'x 35.0 'y 35.0 'hp 140.0 'max-hp 140.0 'energy 60.0 'flying? #t))
  (define push-army
    (for/list ([i (in-range 8)])
      (hasheq 'id (+ 93110 i) 'tag (+ 93110 i) 'type 'marine 'unit-type 'marine
              'x (+ 95.0 (* 0.4 i)) 'y 95.0 'hp 55.0 'max-hp 55.0)))
  (define ally-all (cons det-raven push-army))
  (define ally-ths
    (list (hasheq 'id 93199 'tag 93199 'type 'orbital-command 'unit-type 'orbital-command
                  'x 32.0 'y 32.0 'hp 1500.0 'max-hp 1500.0 'is-building #t)))
  (define fp-push-fog
    (build-frame-perception 8000 ally-all ally-ths '() '() #:race 'Terran))

  ;; Control: 0 visible enemies, owm=#f, stealth-state=#f -> 0 detectors escorted
  (define-values (_cmds-none _cids-none esc-none)
    (plan-mobile-detector-cloak-and-home-escort
     #:perception fp-push-fog
     #:ally-units ally-all
     #:ally-buildings ally-ths
     #:combat-units push-army
     #:enemy-units '()
     #:enemy-buildings '()
     #:base-x 32.0 #:base-y 32.0
     #:enemy-x 160.0 #:enemy-y 160.0
     #:frame 8000))
  (check-true "W70-P0-1-detector-escort-idle-when-zero-stealth-history"
              (set-empty? esc-none))

  ;; With OWM remembering Banshee, Lurker, WidowMine, or WarpPrism in fog -> detector stays escorted!
  (for ([st-spec (in-list (list (cons 'Terran  'banshee)
                                (cons 'Protoss 'dark-templar)
                                (cons 'Terran  'ghost)
                                (cons 'Terran  'widow-mine)
                                (cons 'Zerg    'lurker)
                                (cons 'Protoss 'warp-prism)))])
    (define er (car st-spec))
    (define esym (cdr st-spec))
    (define owm-e (make-opponent-world-model er))
    (step-opponent-world-model!
     owm-e
     (mk-owm-obs 7700 er
                 (list (hasheq 'id 93201 'type esym 'x 110.0 'y 110.0 'hp 120 'max-hp 120
                               'flying? (and (memq esym '(banshee warp-prism)) #t)))))
    (step-opponent-world-model! owm-e (mk-owm-obs 8000 er '()))
    (define-values (cmds-owm _cids-owm esc-owm)
      (plan-mobile-detector-cloak-and-home-escort
       #:perception fp-push-fog
       #:owm owm-e
       #:ally-units ally-all
       #:ally-buildings ally-ths
       #:combat-units push-army
       #:enemy-units '()
       #:enemy-buildings '()
       #:base-x 32.0 #:base-y 32.0
       #:enemy-x 160.0 #:enemy-y 160.0
       #:frame 8000
       #:enemy-race er))
    (check-true (format "W70-P0-1-detector-escort-retained-in-fog-from-owm-~a" esym)
                (and (set-member? esc-owm 93101)
                     (pair? cmds-owm))
                (format "esym=~a esc=~s cmds=~s" esym esc-owm cmds-owm)))

  ;; Also verify 90s mode-stealth-state memory retains escort across fog when #:owm is #f
  (define st-mem (make-mode-stealth-state))
  (define lurker-vis
    (list (hasheq 'id 93250 'tag 93250 'type 'lurker-burrowed 'unit-type 'lurker-burrowed
                  'x 115.0 'y 115.0 'hp 200.0 'max-hp 200.0 'burrowed #t)))
  (define fp-lurker-vis
    (build-frame-perception 7800 ally-all ally-ths lurker-vis '() #:race 'Terran))
  (plan-mobile-detector-cloak-and-home-escort
   #:perception fp-lurker-vis #:stealth-state st-mem
   #:ally-units ally-all #:ally-buildings ally-ths #:combat-units push-army
   #:enemy-units lurker-vis #:enemy-buildings '()
   #:base-x 32.0 #:base-y 32.0 #:enemy-x 160.0 #:enemy-y 160.0 #:frame 7800 #:enemy-race 'Zerg)
  (define-values (_cmds-st _cids-st esc-st-fog)
    (plan-mobile-detector-cloak-and-home-escort
     #:perception fp-push-fog #:stealth-state st-mem
     #:ally-units ally-all #:ally-buildings ally-ths #:combat-units push-army
     #:enemy-units '() #:enemy-buildings '()
     #:base-x 32.0 #:base-y 32.0 #:enemy-x 160.0 #:enemy-y 160.0 #:frame 8100 #:enemy-race 'Zerg))
  (check-true "W70-P0-1-detector-escort-retained-via-stealth-state-90s-memory"
              (set-member? esc-st-fog 93101))

  ;; 9c. unit-mode-micro.rkt: Thor pre-morphs to High-Impact (2362) from OWM capital air and
  ;;     holds High-Impact mode across fog exits without suffering 3.6s morph-stun toggling!
  (define thor-exp
    (hasheq 'tag 93301 'unit-type 'thor 'x 80.0 'y 80.0 'hp 400.0 'max-hp 400.0))
  (define thor-hip
    (hasheq 'tag 93301 'unit-type 'thor-ap 'x 80.0 'y 80.0 'hp 400.0 'max-hp 400.0))
  (define light-phoenix-clump
    (list (hasheq 'tag 93311 'unit-type 'phoenix 'x 86.0 'y 80.0 'hp 180.0 'max-hp 180.0 'flying? #t)
          (hasheq 'tag 93312 'unit-type 'phoenix 'x 86.5 'y 80.0 'hp 180.0 'max-hp 180.0 'flying? #t)
          (hasheq 'tag 93313 'unit-type 'phoenix 'x 87.0 'y 80.0 'hp 180.0 'max-hp 180.0 'flying? #t)))

  (for ([cap-sym (in-list '(brood-lord carrier tempest battlecruiser liberator corruptor))])
    (define d-pre
      (evaluate-thor-mode thor-exp '()
                          #:current-frame 5000
                          #:owm-enemy-counts (hasheq cap-sym 1)))
    (define d-hold
      (evaluate-thor-mode thor-hip light-phoenix-clump
                          #:current-frame 5400
                          #:owm-enemy-counts (hasheq cap-sym 1)))
    (check-true (format "W70-P0-1-thor-owm-premorphs-2362-and-holds-across-fog-for-~a" cap-sym)
                (and d-pre
                     (= (unit-mode-directive-ability-id d-pre) 2362)
                     (not d-hold))
                (format "cap=~a d-pre=~s d-hold=~s" cap-sym d-pre d-hold)))

  ;; Tracker 90s air memory: Carrier visible at f=1000 -> morphs 2362; Carrier steps into fog at f=1400 (>224f dwell)
  ;; leaving 3 Phoenixes in 13t -> ThorAP holds High-Impact (#f)! Once Carrier tag is pruned dead at f=1450 -> reverts 2364!
  (define tr-thor (make-unit-mode-tracker))
  (define vis-carrier
    (list (hasheq 'tag 93399 'unit-type 'carrier 'x 91.0 'y 80.0 'hp 450.0 'max-hp 450.0 'flying? #t)))
  (define d-vis-2362
    (evaluate-thor-mode thor-exp vis-carrier #:tracker tr-thor #:current-frame 1000))
  (define d-fog-hold
    (evaluate-thor-mode thor-hip light-phoenix-clump #:tracker tr-thor #:current-frame 1400))
  (unit-mode-tracker-prune-dead! tr-thor '(93399))
  (define d-post-kill-2364
    (evaluate-thor-mode thor-hip light-phoenix-clump #:tracker tr-thor #:current-frame 1450))
  (check-true "W70-P0-1-thor-tracker-90s-memory-holds-hip-in-fog-and-reverts-after-kill"
              (and d-vis-2362
                   (= (unit-mode-directive-ability-id d-vis-2362) 2362)
                   (not d-fog-hold)
                   d-post-kill-2364
                   (= (unit-mode-directive-ability-id d-post-kill-2364) 2364))
              (format "vis=~s fog=~s post-kill=~s" d-vis-2362 d-fog-hold d-post-kill-2364)))

(printf "\n=== Loop 66 Mode & Stealth Safety Summary: ~a/~a passed, ~a failed ===\n"
        tests-passed tests-run tests-failed)
(when (> tests-failed 0)
  (exit 1))
