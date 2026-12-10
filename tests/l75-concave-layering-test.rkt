#lang racket/base

;; =============================================================================
;; Loop 75 Lane C Unit Tests:
;;   1. Strict Air-to-Ground Combat Attacker Filter (`enemy-air-pts` & 14t radius)
;;   2. Durable Zerg Frontline Anchor (`roach`/`ultralisk`/`baneling` >= 2)
;;   3. Zerg Pure-Ling Fallback (`< 2` durable frontliners)
;;   4. Zerg Mid-Screen Calibration (`(2.4, 5.5, 16.0)`, `wr + 0.5`, `fproj - 0.5`)
;;      with Zero In-Range Shot Cancellation
;;   5. Protoss `PROTOSS-MID-SYMS` `(1.2, 8.0, 14.0)` & `wr + 1.0` Preservation
;; =============================================================================

(require racket/list
         racket/math
         "../lib/tactics/concave-positioning.rkt")

(define pass-cnt 0)
(define fail-cnt 0)

(define (check-true name cond [detail ""])
  (if cond
      (set! pass-cnt (add1 pass-cnt))
      (begin
        (set! fail-cnt (add1 fail-cnt))
        (eprintf "FAIL [~a]: ~a\n" name detail))))

(define (mk-u id type x y #:hp [hp 100.0] #:shield [sh 0.0] #:flying [fly #f])
  (hasheq 'id id
          'type type
          'x x
          'y y
          'hp hp
          'max-hp hp
          'shield sh
          'shields sh
          'flying? fly
          'flying fly
          'is-flying fly
          'display-type 1))

;; -----------------------------------------------------------------------------
;; 1. Strict Air-to-Ground Combat Attacker Filter (`enemy-air-pts` & 14.0t radius)
;; -----------------------------------------------------------------------------
(let ()
  (define z1 (mk-u 1001 'zealot 70.0 50.0 #:hp 100.0 #:shield 50.0))
  (define s-inv (mk-u 1002 'stalker 73.0 50.0 #:hp 80.0 #:shield 80.0)) ;; d=11t to x=84
  (define e-mar (mk-u 2001 'marine 84.0 50.0 #:hp 45.0))

  ;; (a) Support / AA-only flyers MUST be excluded from `enemy-air-pts` even with `flying? = #t`
  (define support-air
    (list (mk-u 2010 'medivac 81.0 50.0 #:flying #t)
          (mk-u 2011 'warp-prism 81.0 51.0 #:flying #t)
          (mk-u 2012 'warp-prism-phasing 81.0 49.0 #:flying #t)
          (mk-u 2013 'raven 82.0 50.0 #:flying #t)
          (mk-u 2014 'viper 82.0 51.0 #:flying #t)
          (mk-u 2015 'overlord 82.0 49.0 #:flying #t)
          (mk-u 2016 'overlord-transport 82.0 48.0 #:flying #t)
          (mk-u 2017 'overseer 82.0 52.0 #:flying #t)
          (mk-u 2018 'observer 82.0 53.0 #:flying #t)
          (mk-u 2019 'corruptor 81.0 52.0 #:flying #t)
          (mk-u 2020 'viking-fighter 81.0 48.0 #:flying #t)))
  (define ctx-supp (build-combat-positioning-context (list z1 s-inv) (cons e-mar support-air)))
  (check-true "l75-c1-support-and-aa-only-air-excluded-from-enemy-air-pts"
              (null? (combat-pos-ctx-enemy-air-pts ctx-supp))
              (format "enemy-air-pts=~a" (combat-pos-ctx-enemy-air-pts ctx-supp)))

  ;; (b) Protoss Stalker at 11t vs Terran Marine + Medivac (8t away) STILL holds behind Zealot!
  (define ctx-med (build-combat-positioning-context (list z1 s-inv)
                                                    (list e-mar (mk-u 2021 'medivac 81.0 50.0 #:flying #t))))
  (define-values (shx shy) (compute-front-to-back-advance-pt ctx-med s-inv 84.0 50.0 6.0))
  (check-true "l75-c1-stalker-holds-behind-zealot-when-only-medivac-air"
              (and shx shy (<= (abs (- shx 68.8)) 0.15))
              (format "shx=~a shy=~a" shx shy))

  ;; (c) Real combat air attackers ARE collected in `enemy-air-pts`
  (define combat-air
    (list (mk-u 2030 'mutalisk 85.0 50.0 #:flying #t)
          (mk-u 2031 'banshee 85.0 51.0 #:flying #t)
          (mk-u 2032 'oracle 85.0 49.0 #:flying #t)
          (mk-u 2033 'void-ray 86.0 50.0 #:flying #t)
          (mk-u 2034 'liberator-ag 86.0 51.0 #:flying #t)
          (mk-u 2035 'battlecruiser 86.0 49.0 #:flying #t)
          (mk-u 2036 'carrier 87.0 50.0 #:flying #t)
          (mk-u 2037 'tempest 87.0 51.0 #:flying #t)
          (mk-u 2038 'brood-lord 87.0 49.0 #:flying #t)
          (mk-u 2039 'phoenix 85.0 52.0 #:flying #t)))
  (define ctx-cair (build-combat-positioning-context (list z1 s-inv) (cons e-mar combat-air)))
  (check-true "l75-c1-combat-air-attackers-included-in-enemy-air-pts"
              (= (length (combat-pos-ctx-enemy-air-pts ctx-cair)) (length combat-air))
              (format "len=~a expected=~a" (length (combat-pos-ctx-enemy-air-pts ctx-cair)) (length combat-air)))

  ;; (d) Banshee / Mutalisk within <= 16.0t (12.0t) exempts Stalker from hold (`#f`)
  (define ctx-ban-12 (build-combat-positioning-context (list z1 s-inv)
                                                       (list e-mar (mk-u 2040 'banshee 85.0 50.0 #:flying #t))))
  (define ctx-muta-12 (build-combat-positioning-context (list z1 s-inv)
                                                        (list e-mar (mk-u 2041 'mutalisk 85.0 50.0 #:flying #t))))
  (define-values (bx12 _by12) (compute-front-to-back-advance-pt ctx-ban-12 s-inv 84.0 50.0 6.0))
  (define-values (mx12 _my12) (compute-front-to-back-advance-pt ctx-muta-12 s-inv 84.0 50.0 6.0))
  (check-true "l75-c1-banshee-or-mutalisk-within-16t-disables-aa-hold"
              (and (not bx12) (not mx12))
              (format "bx12=~a mx12=~a" bx12 mx12))

  ;; (e) Banshee at 17.0t (> 16.0t restored threshold) STILL allows ground role screening;
  ;;     Banshee at 15.0t (<= 16.0t) lets Stalker step up for AA!
  (define ctx-ban-15 (build-combat-positioning-context (list z1 s-inv)
                                                       (list e-mar (mk-u 2042 'banshee 88.0 50.0 #:flying #t))))
  (define ctx-ban-17 (build-combat-positioning-context (list z1 s-inv)
                                                       (list e-mar (mk-u 2043 'banshee 90.0 50.0 #:flying #t))))
  (define-values (bx15 _by15) (compute-front-to-back-advance-pt ctx-ban-15 s-inv 84.0 50.0 6.0))
  (define-values (bx17 _by17) (compute-front-to-back-advance-pt ctx-ban-17 s-inv 84.0 50.0 6.0))
  (check-true "l75-c1-banshee-beyond-16t-allows-ground-screening"
              (and (not bx15)
                   bx17 (<= (abs (- bx17 68.8)) 0.15))
              (format "bx15=~a bx17=~a" bx15 bx17)))

;; -----------------------------------------------------------------------------
;; 2. Durable Zerg Frontline Anchor (`roach`/`ultralisk`/`baneling` >= 2)
;; -----------------------------------------------------------------------------
(let ()
  (define e-marines
    (for/list ([i (in-range 6)]) (mk-u (+ 3900 i) 'marine 84.0 (+ 48.0 (* 0.8 i)) #:hp 45.0)))
  (define roaches-4
    (for/list ([i (in-range 4)]) (mk-u (+ 3000 i) 'roach 70.0 (+ 48.5 (* 1.0 i)) #:hp 145.0)))
  (define flank-lings-12
    (for/list ([i (in-range 12)]) (mk-u (+ 3100 i) 'zergling 80.0 (+ 44.0 (* 1.0 i)) #:hp 35.0)))
  (define hydra-inv (mk-u 3201 'hydralisk 72.0 50.0 #:hp 90.0))
  (define rav-inv   (mk-u 3202 'ravager   74.0 50.0 #:hp 120.0))

  ;; (a) 4 Roaches at x=70 + 12 fast flanking Zerglings at x=80 -> `z-front-cx` anchored at 70.0 (Roaches!)
  ;;     and Hydralisk at x=72 (d=12t) holds cleanly behind Roaches (`hx < 68.0`, ~67.8)!
  (define ctx-dur (build-combat-positioning-context (append roaches-4 flank-lings-12 (list hydra-inv rav-inv))
                                                    e-marines))
  (define-values (hx hy) (compute-front-to-back-advance-pt ctx-dur hydra-inv 84.0 50.0 6.0))
  (define-values (rx _ry) (compute-front-to-back-advance-pt ctx-dur rav-inv 84.0 50.0 6.0))
  (check-true "l75-c2-zerg-durable-roach-anchor-ignores-flanking-zerglings"
              (and (= (combat-pos-ctx-z-front-cnt ctx-dur) 4)
                   (<= (abs (- (combat-pos-ctx-z-front-cx ctx-dur) 70.0)) 0.05)
                   hx hy (< hx 68.0) (<= (abs (- hx 67.8)) 0.20)
                   rx (< rx 68.0))
              (format "zfc=~a zfcx=~a h=(~a,~a) rx=~a"
                      (combat-pos-ctx-z-front-cnt ctx-dur)
                      (combat-pos-ctx-z-front-cx ctx-dur)
                      hx hy rx))

  ;; (b) Ultralisk (2) & Baneling (2) durable anchors also prevent flanking Zergling skew
  (define ultras-2 (list (mk-u 3301 'ultralisk 70.0 49.0 #:hp 500.0)
                         (mk-u 3302 'ultralisk 70.0 51.0 #:hp 500.0)))
  (define banes-2  (list (mk-u 3303 'baneling 70.0 49.0 #:hp 30.0)
                         (mk-u 3304 'baneling 70.0 51.0 #:hp 30.0)))
  (define ctx-ultra (build-combat-positioning-context (append ultras-2 flank-lings-12 (list hydra-inv)) e-marines))
  (define ctx-bane  (build-combat-positioning-context (append banes-2 flank-lings-12 (list hydra-inv)) e-marines))
  (check-true "l75-c2-ultralisk-and-baneling-durable-anchors-work"
              (and (= (combat-pos-ctx-z-front-cnt ctx-ultra) 2)
                   (<= (abs (- (combat-pos-ctx-z-front-cx ctx-ultra) 70.0)) 0.05)
                   (= (combat-pos-ctx-z-front-cnt ctx-bane) 2)
                   (<= (abs (- (combat-pos-ctx-z-front-cx ctx-bane) 70.0)) 0.05))
              (format "ultra=(~a,~a) bane=(~a,~a)"
                      (combat-pos-ctx-z-front-cnt ctx-ultra) (combat-pos-ctx-z-front-cx ctx-ultra)
                      (combat-pos-ctx-z-front-cnt ctx-bane) (combat-pos-ctx-z-front-cx ctx-bane)))

  ;; (c) Pure-Ling fallback (`0` Roaches + `10` Zerglings at x=70) & single-Roach fallback (`1 < 2`)
  (define lings-10 (for/list ([i (in-range 10)]) (mk-u (+ 3400 i) 'zergling 70.0 (+ 45.5 (* 1.0 i)) #:hp 35.0)))
  (define ctx-pure-ling (build-combat-positioning-context (cons hydra-inv lings-10) e-marines))
  (define-values (lhx _lhy) (compute-front-to-back-advance-pt ctx-pure-ling hydra-inv 84.0 50.0 6.0))
  (define ctx-one-roach (build-combat-positioning-context (cons (first roaches-4) (cons hydra-inv lings-10)) e-marines))
  (check-true "l75-c2-pure-ling-and-lt2-durable-fallback-preserved"
              (and (= (combat-pos-ctx-z-front-cnt ctx-pure-ling) 10)
                   (<= (abs (- (combat-pos-ctx-z-front-cx ctx-pure-ling) 70.0)) 0.05)
                   lhx (< lhx 68.0)
                   (= (combat-pos-ctx-z-front-cnt ctx-one-roach) 11))
              (format "pure=(~a,~a,lhx=~a) one-r-cnt=~a"
                      (combat-pos-ctx-z-front-cnt ctx-pure-ling)
                      (combat-pos-ctx-z-front-cx ctx-pure-ling)
                      lhx
                      (combat-pos-ctx-z-front-cnt ctx-one-roach))))

;; -----------------------------------------------------------------------------
;; 3. Restored Non-Freezing Screening Guardrails (`2.2/6.0/16.0`, `wr+1.0`, `fproj-0.25`)
;; -----------------------------------------------------------------------------
(let ()
  (define e-mar (list (mk-u 4901 'marine 84.0 50.0 #:hp 45.0)))
  (define r-front (list (mk-u 4001 'roach 70.0 49.5 #:hp 145.0)
                        (mk-u 4002 'roach 70.0 50.5 #:hp 145.0)))

  ;; (a) Zero in-range shot cancellation: Hydralisk (`wr=6.0`) at d=5.8t and d=6.9t (`<= wr + 1.0`) -> `#f`!
  (define h-inrange-58 (mk-u 4101 'hydralisk 78.2 50.0 #:hp 90.0)) ;; d=5.8t
  (define h-inrange-69 (mk-u 4102 'hydralisk 77.1 50.0 #:hp 90.0)) ;; d=6.9t
  (define ctx-z (build-combat-positioning-context (append r-front (list h-inrange-58 h-inrange-69)) e-mar))
  (define-values (x58 _y58) (compute-front-to-back-advance-pt ctx-z h-inrange-58 84.0 50.0 6.0))
  (define-values (x69 _y69) (compute-front-to-back-advance-pt ctx-z h-inrange-69 84.0 50.0 6.0))
  (check-true "l75-c3-hydra-never-cancels-in-range-shot-le-wr-plus-1.0"
              (and (not x58) (not x69))
              (format "x58=~a x69=~a" x58 x69))

  ;; (b) Unupgraded Hydralisk (`wr=5.0`) at d=6.5t (`> wr + 1.0` & `>= 6.0` min-app-d) holds behind Roaches (`2.2t`);
  ;;     at d=5.8t (`< 6.0` & `<= wr + 1.0`) returns `#f` (never freezes entering range)!
  (define r-close (list (mk-u 4003 'roach 76.0 49.5 #:hp 145.0)
                        (mk-u 4004 'roach 76.0 50.5 #:hp 145.0)))
  (define h-wr5-65 (mk-u 4103 'hydralisk 77.5 50.0 #:hp 90.0)) ;; d=6.5t > 6.0
  (define h-wr5-58 (mk-u 4104 'hydralisk 78.2 50.0 #:hp 90.0)) ;; d=5.8t < 6.0
  (define ctx-z5 (build-combat-positioning-context (append r-close (list h-wr5-65 h-wr5-58)) e-mar))
  (define-values (xw65 _yw65) (compute-front-to-back-advance-pt ctx-z5 h-wr5-65 84.0 50.0 5.0))
  (define-values (xw58 _yw58) (compute-front-to-back-advance-pt ctx-z5 h-wr5-58 84.0 50.0 5.0))
  (check-true "l75-c3-hydra-wr5-screens-at-6.5t-and-skips-at-5.8t"
              (and xw65 (<= (abs (- xw65 (- 76.0 2.2))) 0.15)
                   (not xw58))
              (format "xw65=~a xw58=~a" xw65 xw58))

  ;; (c) Restored inversion threshold (`u-proj >= fproj - 0.25`):
  ;;     Hydra at x=69.8 (`fproj - 0.2`) tucks behind (`67.8`); Hydra at x=69.6 (`fproj - 0.4`) is NOT frozen!
  (define h-level  (mk-u 4105 'hydralisk 69.8 50.0 #:hp 90.0))
  (define h-behind (mk-u 4106 'hydralisk 69.6 50.0 #:hp 90.0))
  (define ctx-lvl (build-combat-positioning-context (append r-front (list h-level h-behind)) e-mar))
  (define-values (xlvl _ylvl) (compute-front-to-back-advance-pt ctx-lvl h-level 84.0 50.0 6.0))
  (define-values (xbhd _ybhd) (compute-front-to-back-advance-pt ctx-lvl h-behind 84.0 50.0 6.0))
  (check-true "l75-c3-inversion-threshold-restored-fproj-minus-0.25"
              (and xlvl (<= (abs (- xlvl 67.8)) 0.15)
                   (not xbhd))
              (format "xlvl=~a xbhd=~a" xlvl xbhd))

  ;; (d) Protoss `PROTOSS-MID-SYMS` preserves exact `(1.2, 8.0, 14.0)` & `wr + 1.0` (`5d2` contract!)
  (define z-front (mk-u 4201 'zealot 70.0 50.0 #:hp 100.0 #:shield 50.0))
  (define st-ok   (mk-u 4202 'stalker 73.0 50.0 #:hp 80.0 #:shield 80.0)) ;; d=11t
  (define st-75   (mk-u 4203 'stalker 76.5 50.0 #:hp 80.0 #:shield 80.0)) ;; d=7.5t < 8.0
  (define st-150  (mk-u 4204 'stalker 69.0 50.0 #:hp 80.0 #:shield 80.0)) ;; d=15.0t > 14.0
  (define ctx-p (build-combat-positioning-context (list z-front st-ok st-75 st-150) e-mar))
  (define-values (px-ok _py-ok) (compute-front-to-back-advance-pt ctx-p st-ok 84.0 50.0 6.0))
  (define-values (px-75 _py-75) (compute-front-to-back-advance-pt ctx-p st-75 84.0 50.0 6.0))
  (define-values (px-15 _py-15) (compute-front-to-back-advance-pt ctx-p st-150 84.0 50.0 6.0))
  (check-true "l75-c3-protoss-mid-syms-1.2-8.0-14.0-preserved"
              (and px-ok (<= (abs (- px-ok 68.8)) 0.15)
                   (not px-75)
                   (not px-15))
              (format "ok=~a d75=~a d150=~a" px-ok px-75 px-15)))

;; -----------------------------------------------------------------------------
;; 4. W67-P1-3: Splash-Adaptive 2-Wing Concave Widening, Back-Row in_range_pct
;;    Gate & Body-Blocked Back-Row Lateral Step-In
;; -----------------------------------------------------------------------------
(let ()
  (define (dist2 x1 y1 x2 y2)
    (sqrt (+ (sqr (- x1 x2)) (sqr (- y1 y2)))))

  ;; (a) 16-Marine TvT: front 4 already inside rng - 0.5 (d = 4.0 < 4.5), back 12 out of range (d = 6.5..8.5)
  ;;     in-range-frac = 4/16 = 0.25 < 0.72, median-d = 6.5 <= 11.5 -> fans into 2 wings (>=4 tags/wing)!
  ;;     Normal lat-span = 4.5t; Tank splash widens continuously -> 7.0t (>= 6.5t).
  (define marines-16
    (append (for/list ([i (in-range 4)]) (mk-u (+ 5101 i) 'marine 96.0 (+ 78.5 (* 1.0 i)) #:hp 45.0))
            (for/list ([i (in-range 6)]) (mk-u (+ 5111 i) 'marine 93.5 (+ 78.0 (* 0.8 i)) #:hp 45.0))
            (for/list ([i (in-range 6)]) (mk-u (+ 5121 i) 'marine 91.5 (+ 78.0 (* 0.8 i)) #:hp 45.0))))
  (define w-tvt-norm
    (partition-commit-concave-wings marines-16 93.5 80.0 100.0 80.0 1.0 0.0
                                    #:unit-range-fn (lambda (_u) 5.0)
                                    #:splash-near? #f))
  (define w-tvt-mid
    (partition-commit-concave-wings marines-16 93.5 80.0 100.0 80.0 1.0 0.0
                                    #:unit-range-fn (lambda (_u) 5.0)
                                    #:splash-near? 0.5))
  (define w-tvt-splash
    (partition-commit-concave-wings marines-16 93.5 80.0 100.0 80.0 1.0 0.0
                                    #:unit-range-fn (lambda (_u) 5.0)
                                    #:splash-near? #t))
  (check-true "w67-c4a-16-marine-front4-in-range-still-fans-2-wings-fp8-safe"
              (and w-tvt-norm
                   w-tvt-mid
                   w-tvt-splash
                   (>= (length (first w-tvt-norm)) 4)
                   (>= (length (fourth w-tvt-norm)) 4)
                   (>= (length (first w-tvt-splash)) 4)
                   (>= (length (fourth w-tvt-splash)) 4))
              (format "norm=~a splash=~a" (and w-tvt-norm (length (first w-tvt-norm))) (and w-tvt-splash (length (first w-tvt-splash)))))
  (define norm-lat (and w-tvt-norm (* 0.5 (abs (- (sixth w-tvt-norm) (third w-tvt-norm))))))
  (define mid-lat  (and w-tvt-mid  (* 0.5 (abs (- (sixth w-tvt-mid)  (third w-tvt-mid))))))
  (define spl-lat  (and w-tvt-splash (* 0.5 (abs (- (sixth w-tvt-splash) (third w-tvt-splash))))))
  (check-true "w67-c4a-splash-adaptive-lat-span-widens-4.5-to-7.0"
              (and norm-lat mid-lat spl-lat
                   (<= (abs (- norm-lat 4.5)) 0.05)
                   (<= (abs (- mid-lat 5.75)) 0.05)
                   (>= spl-lat 6.5)
                   (<= (abs (- spl-lat 7.0)) 0.05))
              (format "norm=~a mid=~a splash=~a" norm-lat mid-lat spl-lat))

  ;; (b) 14-Stalker PvP: front 4 at d = 5.0 (< 5.5 = rng - 0.5), back 10 at d = 7.5..9.5 -> fans into 2 wings (>=4 each)
  ;;     with >=6.5t lat-span under Colossus splash; aborts once >=72% are in range OR median-d > rng + 6.5.
  (define stalkers-14
    (append (for/list ([i (in-range 4)]) (mk-u (+ 5201 i) 'stalker 95.0 (+ 78.5 (* 1.0 i)) #:hp 80.0 #:shield 80.0))
            (for/list ([i (in-range 5)]) (mk-u (+ 5211 i) 'stalker 92.5 (+ 78.0 (* 1.0 i)) #:hp 80.0 #:shield 80.0))
            (for/list ([i (in-range 5)]) (mk-u (+ 5221 i) 'stalker 90.5 (+ 78.0 (* 1.0 i)) #:hp 80.0 #:shield 80.0))))
  (define w-pvp-splash
    (partition-commit-concave-wings stalkers-14 92.5 80.0 100.0 80.0 1.0 0.0
                                    #:unit-range-fn (lambda (_u) 6.0)
                                    #:splash-near? #t))
  (define pvp-spl-lat (and w-pvp-splash (* 0.5 (abs (- (sixth w-pvp-splash) (third w-pvp-splash))))))
  (check-true "w67-c4b-14-stalker-pvp-front4-in-range-fans-wide-under-colossus-splash"
              (and w-pvp-splash
                   (>= (length (first w-pvp-splash)) 4)
                   (>= (length (fourth w-pvp-splash)) 4)
                   pvp-spl-lat (>= pvp-spl-lat 6.5))
              (format "wings=~a lat=~a" (and w-pvp-splash (list (length (first w-pvp-splash)) (length (fourth w-pvp-splash)))) pvp-spl-lat))

  ;; Negative controls: >=72% in range (11/14 = 78.6%, d <= 5.15 <= 6.0) OR median-d > mean-rng + 6.5 (15.0 > 12.5) returns #f
  (define stalkers-14-mostly-in
    (append (for/list ([i (in-range 11)]) (mk-u (+ 5251 i) 'stalker 95.5 (+ 77.5 (* 0.5 i)) #:hp 80.0 #:shield 80.0))
            (for/list ([i (in-range 3)])  (mk-u (+ 5271 i) 'stalker 92.0 (+ 79.0 (* 1.0 i)) #:hp 80.0 #:shield 80.0))))
  (define stalkers-14-far
    (for/list ([i (in-range 14)]) (mk-u (+ 5281 i) 'stalker 85.0 (+ 76.0 (* 0.6 i)) #:hp 80.0 #:shield 80.0)))
  (check-true "w67-c4b-in-range-ge-72pct-and-too-far-abort-cleanly"
              (and (not (partition-commit-concave-wings stalkers-14-mostly-in 94.5 80.0 100.0 80.0 1.0 0.0
                                                        #:unit-range-fn (lambda (_u) 6.0)))
                   (not (partition-commit-concave-wings stalkers-14-far 85.0 80.0 100.0 80.0 1.0 0.0
                                                        #:unit-range-fn (lambda (_u) 6.0))))
              "expected #f when in-range-frac >= 0.72 or median-d > mean-rng + 6.5")

  ;; (c) `compute-lateral-concave-spread-pt` moves body-blocked back-row ranged units with d-tgt > wr - 0.5
  ;;     (even at wcd = 0.0!) laterally into weapon firing range, while front-row in-range units keep firing.
  (define e-front (list (mk-u 5901 'marine 100.0 79.5 #:hp 45.0)
                        (mk-u 5902 'marine 100.0 80.5 #:hp 45.0)))
  (define m-front
    (for/list ([i (in-range 4)]) (mk-u (+ 5301 i) 'marine 96.0 (+ 79.1 (* 0.6 i)) #:hp 45.0)))
  (define m-back
    (for/list ([i (in-range 6)]) (mk-u (+ 5311 i) 'marine 94.5 (+ 79.25 (* 0.3 i)) #:hp 45.0)))
  (define ctx-m (build-combat-positioning-context (append m-front m-back) e-front))
  (define m-back-outer (first m-back))
  (define-values (mbx mby)
    (compute-lateral-concave-spread-pt ctx-m m-back-outer 100.0 80.0 5.0 #:in-combat-step? #t))
  (define-values (micx micy)
    (compute-in-combat-concave-step-pt ctx-m m-back-outer 100.0 80.0 5.0))
  (define-values (mfx _mfy)
    (compute-lateral-concave-spread-pt ctx-m (first m-front) 100.0 80.0 5.0 #:in-combat-step? #t))
  (check-true "w67-c4c-back-row-marine-steps-laterally-into-weapon-range-without-canceling-front"
              (and mbx mby micx micy
                   (> (abs (- mby (hash-ref m-back-outer 'y))) 1.0)
                   (<= (dist2 mbx mby 100.0 80.0) 5.0)
                   (<= (dist2 micx micy 100.0 80.0) 5.0)
                   (not mfx))
              (format "mb=(~a,~a) d=~a mic=(~a,~a) mf=~a"
                      mbx mby (and mbx mby (dist2 mbx mby 100.0 80.0)) micx micy mfx))

  ;; Also verify Stalker & Hydralisk back-row out-of-range units (wr = 6.0, d = 6.5, wcd = 0.0)
  (define s-front (for/list ([i (in-range 4)]) (mk-u (+ 5401 i) 'stalker 95.0 (+ 79.1 (* 0.6 i)) #:hp 80.0 #:shield 80.0)))
  (define s-back  (for/list ([i (in-range 6)]) (mk-u (+ 5411 i) 'stalker 93.5 (+ 79.25 (* 0.3 i)) #:hp 80.0 #:shield 80.0)))
  (define ctx-s (build-combat-positioning-context (append s-front s-back) e-front))
  (define-values (sbx sby) (compute-lateral-concave-spread-pt ctx-s (last s-back) 100.0 80.0 6.0 #:in-combat-step? #t))
  (define h-front (for/list ([i (in-range 4)]) (mk-u (+ 5501 i) 'hydralisk 95.0 (+ 79.1 (* 0.6 i)) #:hp 90.0)))
  (define h-back  (for/list ([i (in-range 6)]) (mk-u (+ 5511 i) 'hydralisk 93.5 (+ 79.25 (* 0.3 i)) #:hp 90.0)))
  (define ctx-h (build-combat-positioning-context (append h-front h-back) e-front))
  (define-values (hbx hby) (compute-lateral-concave-spread-pt ctx-h (first h-back) 100.0 80.0 6.0 #:in-combat-step? #t))
  (check-true "w67-c4c-back-row-stalker-and-hydra-step-laterally-into-firing-range"
              (and sbx sby (> (abs (- sby (hash-ref (last s-back) 'y))) 1.0) (<= (dist2 sbx sby 100.0 80.0) 6.0)
                   hbx hby (> (abs (- hby (hash-ref (first h-back) 'y))) 1.0) (<= (dist2 hbx hby 100.0 80.0) 6.0))
              (format "sb=(~a,~a) d=~a hb=(~a,~a) d=~a"
                      sbx sby (and sbx sby (dist2 sbx sby 100.0 80.0))
                      hbx hby (and hbx hby (dist2 hbx hby 100.0 80.0)))))

(printf "l75-concave-layering-test: ~a/~a passed\n" pass-cnt (+ pass-cnt fail-cnt))
(when (> fail-cnt 0)
  (exit 1))
