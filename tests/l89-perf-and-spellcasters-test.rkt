#lang racket/base

;; =============================================================================
;; `tests/l89-perf-and-spellcasters-test.rkt`
;; Loop 89 Track 2 Unit Tests:
;;   1. `unit-mode-micro.rkt` 4t Spatial-Grid SiegeTank Splash-Safety Equivalence & Speed
;;   2. `pro-spellcaster-micro.rkt` 4t Spatial-Grid Speed & `CloakState = 4` (`CloakedAllied`)
;;   3. Sentry Force Field (`1526`) Range-4.0 Roaches & Per-Sentry Guardian Shield (`76`) Lockout
;;   4. Oracle Revelation (`2146`) on `lurker-spines` & Non-HT Armies While Beam ON +
;;      Pulsar Beam TownHall Hold + `arena-minimax.rkt` `buff=99` (`oracle-weapon`)
;;   5. Infestor `4111` SC2 4.10 Gate & Disruptor `2346` Per-Unit `480f` Cooldown Guard
;;   6. Loop 89P Layer 1 `frame-perception` Wiring Equivalence (Tanks, Spellcasters, Op-Controller)
;; =============================================================================

(require racket/list
         racket/math
         "../lib/sc2-game-constants.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/unit-mode-micro.rkt"
         "../lib/tactics/pro-spellcaster-micro.rkt"
         "../lib/tactics/operation-controller.rkt"
         "../lib/tactics/arena-minimax.rkt")

(define pass-cnt 0)
(define fail-cnt 0)

(define (check-true name cond [detail ""])
  (if cond
      (set! pass-cnt (add1 pass-cnt))
      (begin
        (set! fail-cnt (add1 fail-cnt))
        (eprintf "FAIL [~a]: ~a\n" name detail))))

(define (mk-u id type x y
              #:hp [hp 100.0]
              #:max-hp [mhp hp]
              #:shield [sh 0.0]
              #:max-shield [msh sh]
              #:energy [en 0.0]
              #:flying [fly #f]
              #:cloak [cloak 3]
              #:buffs [buffs '()]
              #:orders [orders '()]
              #:w-cd [w-cd 0.0])
  (hasheq 'id id
          'tag id
          'type type
          'unit-type type
          'x (exact->inexact x)
          'y (exact->inexact y)
          'hp (exact->inexact hp)
          'health (exact->inexact hp)
          'max-hp (exact->inexact mhp)
          'health-max (exact->inexact mhp)
          'shield (exact->inexact sh)
          'shields (exact->inexact sh)
          'max-shield (exact->inexact msh)
          'energy (exact->inexact en)
          'flying fly
          'flying? fly
          'is-flying fly
          'cloak cloak
          'buffs buffs
          'orders orders
          'weapon-cooldown (exact->inexact w-cd)
          'display-type 1))

;; =============================================================================
;; Group 1: `unit-mode-micro.rkt` Spatial-Grid SiegeTank Splash-Safety & Speed
;; =============================================================================
(let ()
  ;; 1a. Exact safety equivalence: 1 enemy Zergling surrounded by 4 friendly Marines is UNSAFE;
  ;;     1 enemy Roach 7t away with 0 nearby allies is SAFE -> Tank selects the Roach!
  (define tank1 (mk-u 1001 'siege-tank-sieged 50.0 50.0 #:hp 175.0))
  (define friendly-bio
    (for/list ([i (in-range 4)])
      (mk-u (+ 1010 i) 'marine (+ 56.0 (* 0.3 i)) 50.0 #:hp 45.0)))
  (define unsafe-ling (mk-u 2001 'zergling 56.2 50.2 #:hp 35.0))
  (define safe-roach (mk-u 2002 'roach 59.0 52.0 #:hp 145.0))
  (define too-close-ling (mk-u 2003 'zergling 51.0 50.0 #:hp 35.0)) ;; d=1.0 < 2.0 min range
  (define too-far-roach (mk-u 2004 'roach 70.0 50.0 #:hp 145.0))   ;; d=20.0 > 13.0 max range
  (define all-allies (cons tank1 friendly-bio))
  (define all-enemies (list unsafe-ling safe-roach too-close-ling too-far-roach))
  (define dirs (plan-siege-tank-targets all-allies all-enemies #:only-on-splash-risk? #t))
  (check-true "g1-tank-grid-matches-exact-splash-safety"
              (and (not (siege-tank-target-safe? tank1 unsafe-ling all-allies all-enemies))
                   (siege-tank-target-safe? tank1 safe-roach all-allies all-enemies)
                   (= (length dirs) 1)
                   (= (unit-mode-directive-target-tag (car dirs)) 2002))
              (format "dirs=~a" dirs))

  ;; 1b. 200-supply SiegeTank splash-target benchmark: 12 Tanks, 120 allies, 80 enemies < 5ms!
  (define tanks12
    (for/list ([i (in-range 12)])
      (mk-u (+ 3000 i) 'siege-tank-sieged (+ 60.0 (* 1.5 (modulo i 6))) (+ 60.0 (* 2.0 (quotient i 6))) #:hp 175.0)))
  (define allies120
    (append tanks12
            (for/list ([i (in-range 108)])
              (mk-u (+ 3100 i) 'marine (+ 66.0 (* 0.5 (modulo i 18))) (+ 58.0 (* 0.8 (quotient i 18))) #:hp 45.0))))
  (define enemies80
    (for/list ([i (in-range 80)])
      (mk-u (+ 4000 i) (if (even? i) 'zergling 'roach)
            (+ 67.0 (* 0.45 (modulo i 16))) (+ 58.5 (* 0.9 (quotient i 16))) #:hp 100.0)))
  ;; Warmup once, then time 5 calls
  (void (plan-siege-tank-targets allies120 enemies80 #:only-on-splash-risk? #t))
  (define t0 (current-inexact-milliseconds))
  (define bench-dirs
    (for/last ([_ (in-range 5)])
      (plan-siege-tank-targets allies120 enemies80 #:only-on-splash-risk? #t)))
  (define avg-ms (/ (- (current-inexact-milliseconds) t0) 5.0))
  ;; Cross-check every chosen directive against reference `siege-tank-target-safe?`
  (define en-by-tag (for/hasheqv ([e (in-list enemies80)]) (values (hash-ref e 'id) e)))
  (define tk-by-tag (for/hasheqv ([t (in-list tanks12)]) (values (hash-ref t 'id) t)))
  (define all-ref-safe?
    (for/and ([d (in-list bench-dirs)])
      (define tk (hash-ref tk-by-tag (unit-mode-directive-unit-tag d)))
      (define en (hash-ref en-by-tag (unit-mode-directive-target-tag d)))
      (siege-tank-target-safe? tk en allies120 enemies80)))
  (check-true "g1-tank-200sup-spatial-grid-fast-and-exact"
              (and (pair? bench-dirs) all-ref-safe? (< avg-ms 5.0))
              (format "cnt=~a safe=~a avg-ms=~a" (length bench-dirs) all-ref-safe? avg-ms)))

;; =============================================================================
;; Group 2: `pro-spellcaster-micro.rkt` Spatial-Grid Speed & `CloakState = 4`
;; =============================================================================
(let ()
  ;; 2a. `CloakState = 4` (`CloakedAllied`) prevents Ghost `382` re-cloak reject spam!
  (define cloaked-ghost (mk-u 5001 'ghost 80.0 80.0 #:hp 100.0 #:energy 100.0 #:cloak 4))
  (define near-enemy-stalkers
    (for/list ([i (in-range 4)])
      (mk-u (+ 5100 i) 'stalker (+ 85.0 (* 0.4 i)) 80.0 #:hp 80.0 #:shield 80.0)))
  (define cl-g (make-spell-claims))
  (define g-dirs
    (step-pro-spellcaster-micro!
     (list cloaked-ghost) near-enemy-stalkers
     #:claims cl-g #:current-frame 7000 #:ghost-cloak-researched? #t))
  (define ghost-recloaked?
    (ormap (lambda (d) (eq? (spell-directive-ability d) 'ghost-cloak)) g-dirs))
  (check-true "g2-cloak-state-4-recognized-as-cloaked-no-382-spam"
              (not ghost-recloaked?)
              (format "dirs=~a" g-dirs))

  ;; 2b. 200-supply Protoss spellcaster spatial-grid speed (`< 10 ms` per step)
  (define p-allies100
    (append
     (list (mk-u 5201 'high-templar 80.0 80.0 #:hp 40.0 #:shield 40.0 #:energy 100.0)
           (mk-u 5202 'high-templar 80.5 81.0 #:hp 40.0 #:shield 40.0 #:energy 100.0)
           (mk-u 5203 'sentry 81.0 80.0 #:hp 40.0 #:shield 40.0 #:energy 100.0)
           (mk-u 5204 'sentry 81.0 81.0 #:hp 40.0 #:shield 40.0 #:energy 100.0))
     (for/list ([i (in-range 96)])
       (mk-u (+ 5300 i) 'stalker (+ 75.0 (* 0.6 (modulo i 12))) (+ 76.0 (* 0.8 (quotient i 12)))
             #:hp 80.0 #:shield 80.0))))
  (define z-enemies90
    (for/list ([i (in-range 90)])
      (mk-u (+ 5500 i) (if (< i 30) 'roach 'hydralisk)
            (+ 86.0 (* 0.45 (modulo i 15))) (+ 77.0 (* 0.7 (quotient i 15))) #:hp 90.0)))
  (define t0 (current-inexact-milliseconds))
  (define p-dirs
    (for/last ([k (in-range 4)])
      (step-pro-spellcaster-micro!
       p-allies100 z-enemies90
       #:claims (make-spell-claims) #:current-frame (+ 9000 (* k 4))
       #:psi-storm-researched? #t)))
  (define p-avg-ms (/ (- (current-inexact-milliseconds) t0) 4.0))
  (check-true "g2-protoss-200sup-spatial-grid-fast-and-casts"
              (and (pair? p-dirs) (< p-avg-ms 10.0))
              (format "cnt=~a avg-ms=~a" (length p-dirs) p-avg-ms)))

;; =============================================================================
;; Group 3: Sentry Force Field (`1526`) on Roaches & Per-Sentry GS Lockout
;; =============================================================================
(let ()
  ;; 2 Sentries + 4 Stalkers facing 5 Roaches (range 4.0!) at 5.5t:
  ;; Sentry #1 casts Guardian Shield (`76`) AND Sentry #2 IMMEDIATELY casts Force Field (`1526`)
  ;; on the SAME frame (per-Sentry stagger, NOT global 27f lockout!), while Sentry #1 itself
  ;; still respects its own 27f post-GS stagger on frame +4!
  (define s1 (mk-u 6001 'sentry 70.0 50.0 #:hp 40.0 #:shield 40.0 #:energy 125.0))
  (define s2 (mk-u 6002 'sentry 70.2 51.0 #:hp 40.0 #:shield 40.0 #:energy 100.0))
  (define allies
    (append (list s1 s2)
            (for/list ([i (in-range 4)])
              (mk-u (+ 6010 i) 'stalker (+ 68.5 (* 0.4 i)) 50.5 #:hp 80.0 #:shield 80.0))))
  (define roaches5
    (for/list ([i (in-range 5)])
      (mk-u (+ 6100 i) 'roach (+ 75.5 (* 0.3 i)) (+ 50.0 (* 0.3 i)) #:hp 145.0)))
  (define cl (make-spell-claims))
  (define dirs-f0
    (step-pro-spellcaster-micro! allies roaches5 #:claims cl #:current-frame 5000))
  (define gs-cnt (count (lambda (d) (eq? (spell-directive-ability d) 'guardian-shield)) dirs-f0))
  (define ff-cnt (count (lambda (d) (eq? (spell-directive-ability d) 'force-field)) dirs-f0))
  ;; Next tick (+4f): Sentry #1 (which cast GS at 5000, now buffed with 'guardian-shield)
  ;; MUST still stagger its own Force Field inside 27f!
  (define s1-buffed (mk-u 6001 'sentry 70.0 50.0 #:hp 40.0 #:shield 40.0 #:energy 75.0 #:buffs '(guardian-shield)))
  (define dirs-f4
    (step-pro-spellcaster-micro! (cons s1-buffed (cddr allies)) roaches5 #:claims cl #:current-frame 5004))
  (define s1-ff-early?
    (ormap (lambda (d) (and (= (spell-directive-caster-tag d) 6001)
                            (eq? (spell-directive-ability d) 'force-field)))
           dirs-f4))
  (check-true "g3-sentry-forcefield-hits-roaches-and-per-sentry-gs-lockout"
              (and (= gs-cnt 1) (= ff-cnt 1) (not s1-ff-early?))
              (format "gs=~a ff=~a s1-early=~a f0=~a" gs-cnt ff-cnt s1-ff-early? dirs-f0)))

;; =============================================================================
;; Group 4: Oracle Revelation (`2146`), Pulsar Beam TH Hold, & `buff=99`
;; =============================================================================
(let ()
  ;; 4a. Oracle with Pulsar Beam ALREADY ON (`buffs='(99)`) facing active `lurker-spines`
  ;;     effect (0 HTs, 0 detected Lurkers in `enemy-units`) fires `'oracle-revelation` (`2146`)!
  (define ora-on (mk-u 7001 'oracle 80.0 80.0 #:hp 100.0 #:shield 60.0 #:energy 80.0 #:flying #t #:buffs '(99)))
  (define lurker-eff (hasheq 'type 'lurker-spines 'x 86.0 'y 80.0 'friendly? #f))
  (define cl-lurk (make-spell-claims))
  (define dirs-lurk
    (step-pro-spellcaster-micro!
     (list ora-on) '()
     #:claims cl-lurk #:current-frame 8000 #:effects (list lurker-eff)))
  (check-true "g4-oracle-reveals-undetected-lurker-spines-even-with-beam-on"
              (and (= (length dirs-lurk) 1)
                   (eq? (spell-directive-ability (car dirs-lurk)) 'oracle-revelation))
              (format "dirs=~a" dirs-lurk))

  ;; 4b. Oracle with Pulsar Beam ON + 8 Adepts/Immortals (0 HTs, 0 Observers) facing
  ;;     6 Hydralisks fires `'oracle-revelation` (`2146`) on the enemy combat line!
  (define p18-allies
    (append (list ora-on)
            (for/list ([i (in-range 4)]) (mk-u (+ 7010 i) 'adept (+ 78.0 (* 0.4 i)) 80.0 #:hp 70.0 #:shield 70.0))
            (for/list ([i (in-range 2)]) (mk-u (+ 7020 i) 'immortal (+ 77.0 i) 81.0 #:hp 200.0 #:shield 100.0))))
  (define p18-hydras
    (for/list ([i (in-range 6)]) (mk-u (+ 7100 i) 'hydralisk (+ 86.0 (* 0.4 i)) 80.0 #:hp 90.0)))
  (define cl-p18 (make-spell-claims))
  (define dirs-p18
    (step-pro-spellcaster-micro! p18-allies p18-hydras #:claims cl-p18 #:current-frame 8000))
  (check-true "g4-oracle-reveals-combat-army-for-non-ht-force-with-beam-on"
              (ormap (lambda (d) (eq? (spell-directive-ability d) 'oracle-revelation)) dirs-p18)
              (format "dirs=~a" dirs-p18))

  ;; 4c. Oracle near visible enemy TownHall (`16t` away) holds Pulsar Beam ON even when
  ;;     0 enemies are within `8.0t` after >= 111f dwell; turns OFF far from enemy TH (`45t`)!
  (define cl-th (make-spell-claims))
  (hash-set! (spell-claims-oracle-beam-start cl-th) 7001 7000)
  (define enemy-cc-near (list (mk-u 7201 'command-center 94.0 80.0 #:hp 1500.0)))
  (define enemy-cc-far  (list (mk-u 7202 'command-center 130.0 80.0 #:hp 1500.0)))
  (define dirs-hold-th
    (step-pro-spellcaster-micro!
     (list ora-on) '()
     #:claims cl-th #:current-frame 7200 #:enemy-buildings enemy-cc-near))
  (define dirs-off-far
    (step-pro-spellcaster-micro!
     (list ora-on) '()
     #:claims cl-th #:current-frame 7200 #:enemy-buildings enemy-cc-far))
  (check-true "g4-oracle-holds-pulsar-beam-near-enemy-th-turns-off-far"
              (and (not (ormap (lambda (d) (eq? (spell-directive-ability d) 'pulsar-beam-off)) dirs-hold-th))
                   (ormap (lambda (d) (eq? (spell-directive-ability d) 'pulsar-beam-off)) dirs-off-far))
              (format "near=~a far=~a" dirs-hold-th dirs-off-far))

  ;; 4d. `arena-minimax.rkt`: `buff=99` (`oracle-weapon`) has active DPS; `buff=56` is weaponless!
  (define sim-ora-99
    (unit-hash->tactical-sim-unit
     (hasheq 'id 7301 'type 'oracle 'x 80.0 'y 80.0 'hp 160.0 'max-hp 160.0 'buffs '(99))))
  (define sim-ora-56
    (unit-hash->tactical-sim-unit
     (hasheq 'id 7302 'type 'oracle 'x 80.0 'y 80.0 'hp 160.0 'max-hp 160.0 'buffs '(56))))
  (check-true "g4-arena-minimax-oracle-weapon-buff-99-not-56"
              (and (> (tactical-sim-unit-ground-dps sim-ora-99) 0.0)
                   (= (tactical-sim-unit-ground-dps sim-ora-56) 0.0))
              (format "dps99=~a dps56=~a"
                      (tactical-sim-unit-ground-dps sim-ora-99)
                      (tactical-sim-unit-ground-dps sim-ora-56))))

;; =============================================================================
;; Group 5: Infestor `4111` SC2 4.10 Gate & Disruptor `2346` Per-Unit CD Guard
;; =============================================================================
(let ()
  ;; 5a. Infestor `4111` suppressed when live SC2 4.10 data is loaded without `4111`,
  ;;     enabled when `4111 -> #t` is present (5.0.14+)!
  (define inf1 (mk-u 8001 'infestor 70.0 70.0 #:hp 90.0 #:energy 100.0))
  (define hydras4
    (for/list ([i (in-range 4)]) (mk-u (+ 8010 i) 'hydralisk (+ 72.0 (* 0.5 i)) 70.0 #:hp 90.0)))
  (define carriers4
    (for/list ([i (in-range 4)]) (mk-u (+ 8100 i) 'carrier (+ 78.0 (* 1.0 i)) 70.0 #:hp 300.0 #:shield 150.0 #:flying #t)))
  (define prev-loaded? (unbox SC2-LIVE-DATA-LOADED?))
  (define prev-4111-present? (hash-has-key? SC2-LIVE-AVAILABLE-ABILITIES 4111))
  (define prev-4111-val (hash-ref SC2-LIVE-AVAILABLE-ABILITIES 4111 (lambda () #f)))
  (define-values (dirs-410 dirs-5014)
    (dynamic-wind
      void
      (lambda ()
        ;; Simulate SC2 4.10 Base75689 (`SC2-LIVE-DATA-LOADED? = #t`, `4111` absent)
        (set-box! SC2-LIVE-DATA-LOADED? #t)
        (hash-remove! SC2-LIVE-AVAILABLE-ABILITIES 4111)
        (define d410
          (step-pro-spellcaster-micro!
           (cons inf1 hydras4) carriers4
           #:claims (make-spell-claims) #:current-frame 9000
           #:neural-parasite-researched? #f #:microbial-shroud-ok? #t))
        ;; Simulate SC2 5.0.14 (`4111 -> #t`)
        (hash-set! SC2-LIVE-AVAILABLE-ABILITIES 4111 #t)
        (define d5014
          (step-pro-spellcaster-micro!
           (cons inf1 hydras4) carriers4
           #:claims (make-spell-claims) #:current-frame 9000
           #:neural-parasite-researched? #f #:microbial-shroud-ok? #t))
        (values d410 d5014))
      (lambda ()
        (set-box! SC2-LIVE-DATA-LOADED? prev-loaded?)
        (if prev-4111-present?
            (hash-set! SC2-LIVE-AVAILABLE-ABILITIES 4111 prev-4111-val)
            (hash-remove! SC2-LIVE-AVAILABLE-ABILITIES 4111)))))
  (check-true "g5-infestor-4111-gated-off-on-410-enabled-on-5014"
              (and (not (ormap (lambda (d) (eq? (spell-directive-ability d) 'microbial-shroud)) dirs-410))
                   (ormap (lambda (d) (eq? (spell-directive-ability d) 'microbial-shroud)) dirs-5014))
              (format "d410=~a d5014=~a" dirs-410 dirs-5014))

  ;; 5b. Per-Disruptor Purification Nova (`2346`) `480f` cooldown prevents `code=6` reject spam
  ;;     while allowing sister Disruptor #2 to fire cleanly 40f later!
  (define dis1 (mk-u 8501 'disruptor 70.0 70.0 #:hp 100.0 #:shield 100.0))
  (define dis2 (mk-u 8502 'disruptor 70.0 72.0 #:hp 100.0 #:shield 100.0))
  (define enemy-clump
    (for/list ([i (in-range 5)]) (mk-u (+ 8600 i) 'marauder (+ 78.0 (* 0.3 i)) 71.0 #:hp 125.0)))
  (define cl-dis (make-spell-claims))
  (define dn1 (step-pro-spellcaster-micro! (list dis1) enemy-clump #:claims cl-dis #:current-frame 7000))
  ;; 40f later (past 31f army stagger, inside 480f per-Disruptor CD): dis1 blocked, dis2 fires!
  (define dn2-dis1 (step-pro-spellcaster-micro! (list dis1) enemy-clump #:claims cl-dis #:current-frame 7040))
  (define dn2-dis2 (step-pro-spellcaster-micro! (list dis2) enemy-clump #:claims cl-dis #:current-frame 7040))
  ;; 490f later (>= 480f CD): dis1 ready again!
  (define dn3-dis1 (step-pro-spellcaster-micro! (list dis1) enemy-clump #:claims cl-dis #:current-frame 7490))
  (check-true "g5-disruptor-per-unit-480f-nova-cd-prevents-code6-spam"
              (and (= (length dn1) 1)
                   (eq? (spell-directive-ability (car dn1)) 'purification-nova)
                   (null? dn2-dis1)
                   (= (length dn2-dis2) 1)
                   (= (spell-directive-caster-tag (car dn2-dis2)) 8502)
                   (= (length dn3-dis1) 1)
                   (= (spell-directive-caster-tag (car dn3-dis1)) 8501))
              (format "dn1=~a dn2_1=~a dn2_2=~a dn3_1=~a" dn1 dn2-dis1 dn2-dis2 dn3-dis1)))

;; =============================================================================
;; Group 6: Loop 89P Layer 1 `frame-perception` Wiring Equivalence Tests
;; =============================================================================
(let ()
  ;; 6a. SiegeTank targeting: `#:perception fp` vs `#:perception #f` exact equivalence
  (define tank (mk-u 9101 'siege-tank-sieged 40.0 40.0 #:hp 175.0))
  (define allies (list tank
                       (mk-u 9102 'marine 48.0 40.0 #:hp 45.0)
                       (mk-u 9103 'marine 48.2 40.2 #:hp 45.0)
                       (mk-u 9104 'marine 48.0 40.4 #:hp 45.0)))
  (define enemies (list (mk-u 9201 'zergling 48.1 40.1 #:hp 35.0)  ;; unsafe: 3 Marines (3 sup) vs 0.5 sup
                        (mk-u 9202 'roach 50.0 46.0 #:hp 145.0)    ;; safe: 2.0 sup, 0 allies nearby
                        (mk-u 9203 'zergling 46.0 46.0 #:hp 35.0))) ;; safe lower value
  (define fp-tank (build-frame-perception 5000 allies '() enemies '() #:race 'Terran))
  (define d-no-fp (plan-siege-tank-targets allies enemies #:only-on-splash-risk? #t))
  (define d-fp    (plan-siege-tank-targets allies enemies #:only-on-splash-risk? #t #:perception fp-tank))
  (define d-list-fp (plan-siege-tank-targets/list (list tank) allies enemies #t #:perception fp-tank))
  (define d-step-no (step-unit-mode-micro! allies enemies #:current-frame 5000))
  (define d-step-fp (step-unit-mode-micro! allies enemies #:current-frame 5000 #:perception fp-tank))
  (check-true "g6a-tank-targets-frame-perception-exact-equivalence"
              (and (= (length d-no-fp) 1)
                   (= (length d-fp) 1)
                   (= (length d-list-fp) 1)
                   (= (unit-mode-directive-target-tag (car d-no-fp)) 9202)
                   (= (unit-mode-directive-target-tag (car d-fp)) 9202)
                   (= (unit-mode-directive-target-tag (car d-list-fp)) 9202)
                   (equal? d-step-no d-step-fp))
              (format "no=~a fp=~a list-fp=~a step-eq=~a"
                      d-no-fp d-fp d-list-fp (equal? d-step-no d-step-fp)))

  ;; 6b. Spellcasters (Protoss, Terran, Zerg): `#:perception fp` vs `#:perception #f` equivalence
  (define p-allies (list (mk-u 9301 'sentry 50.0 50.0 #:hp 40.0 #:shield 40.0 #:energy 120.0)
                         (mk-u 9302 'high-templar 49.0 50.0 #:hp 40.0 #:shield 40.0 #:energy 120.0)
                         (mk-u 9303 'stalker 51.0 50.0 #:hp 80.0 #:shield 80.0)
                         (mk-u 9304 'stalker 51.5 51.0 #:hp 80.0 #:shield 80.0)
                         (mk-u 9305 'stalker 51.5 49.0 #:hp 80.0 #:shield 80.0)))
  (define p-enemies (list (mk-u 9401 'roach 57.0 50.0 #:hp 145.0)
                          (mk-u 9402 'roach 57.5 50.5 #:hp 145.0)
                          (mk-u 9403 'roach 57.5 49.5 #:hp 145.0)
                          (mk-u 9404 'hydralisk 58.0 50.0 #:hp 90.0)
                          (mk-u 9405 'hydralisk 58.2 50.4 #:hp 90.0)))
  (define fp-p (build-frame-perception 5200 p-allies '() p-enemies '() #:race 'Protoss))
  (define p-no (plan-protoss-spellcaster-micro p-allies p-enemies
                                               #:claims (make-spell-claims) #:current-frame 5200
                                               #:psi-storm-researched? #t))
  (define p-fp (plan-protoss-spellcaster-micro p-allies p-enemies
                                               #:claims (make-spell-claims) #:current-frame 5200
                                               #:psi-storm-researched? #t #:perception fp-p))
  (define (dir-sig ds)
    (map (lambda (d) (list (spell-directive-caster-tag d)
                           (spell-directive-ability d)
                           (spell-directive-target-tag d)))
         ds))
  (define t-allies (list (mk-u 9501 'ghost 50.0 50.0 #:hp 100.0 #:energy 120.0)
                         (mk-u 9502 'marine 49.0 50.0 #:hp 45.0)))
  (define t-enemies (list (mk-u 9601 'high-templar 58.0 50.0 #:hp 40.0 #:shield 40.0 #:energy 150.0)
                          (mk-u 9602 'high-templar 58.4 50.2 #:hp 40.0 #:shield 40.0 #:energy 150.0)
                          (mk-u 9603 'sentry 58.2 49.7 #:hp 40.0 #:shield 40.0 #:energy 100.0)))
  (define fp-t (build-frame-perception 5300 t-allies '() t-enemies '() #:race 'Terran))
  (define t-no (plan-terran-spellcaster-micro t-allies t-enemies
                                              #:claims (make-spell-claims) #:current-frame 5300))
  (define t-fp (plan-terran-spellcaster-micro t-allies t-enemies
                                              #:claims (make-spell-claims) #:current-frame 5300
                                              #:perception fp-t))
  (define z-allies (list (mk-u 9701 'infestor 50.0 50.0 #:hp 90.0 #:energy 120.0)
                         (mk-u 9702 'roach 49.0 50.0 #:hp 145.0)))
  (define z-enemies (list (mk-u 9801 'marine 57.5 50.0 #:hp 45.0)
                          (mk-u 9802 'marine 57.8 50.3 #:hp 45.0)
                          (mk-u 9803 'marine 57.8 49.7 #:hp 45.0)
                          (mk-u 9804 'marine 58.0 50.0 #:hp 45.0)
                          (mk-u 9805 'marine 58.1 50.4 #:hp 45.0)))
  (define fp-z (build-frame-perception 5400 z-allies '() z-enemies '() #:race 'Zerg))
  (define z-no (plan-zerg-spellcaster-micro z-allies z-enemies
                                            #:claims (make-spell-claims) #:current-frame 5400))
  (define z-fp (plan-zerg-spellcaster-micro z-allies z-enemies
                                            #:claims (make-spell-claims) #:current-frame 5400
                                            #:perception fp-z))
  (check-true "g6b-spellcasters-frame-perception-3race-equivalence"
              (and (pair? p-no) (equal? (dir-sig p-no) (dir-sig p-fp))
                   (pair? t-no) (equal? (dir-sig t-no) (dir-sig t-fp))
                   (pair? z-no) (equal? (dir-sig z-no) (dir-sig z-fp)))
              (format "p=~a/~a t=~a/~a z=~a/~a"
                      (dir-sig p-no) (dir-sig p-fp)
                      (dir-sig t-no) (dir-sig t-fp)
                      (dir-sig z-no) (dir-sig z-fp)))

  ;; 6c. Operation Controller: `#:perception fp` vs `#:perception #f` equivalence + 0-TH Arena parity
  (define th-home (hasheq 'tag 9900 'type 'nexus 'x 32.0 'y 32.0 'hp 1000.0 'shield 1000.0 'build-progress 1.0))
  (define op-allies (list (mk-u 9901 'stalker 44.0 34.0 #:hp 80.0 #:shield 80.0)
                          (mk-u 9902 'stalker 45.0 34.0 #:hp 80.0 #:shield 80.0)
                          (mk-u 9903 'stalker 46.0 34.0 #:hp 80.0 #:shield 80.0)
                          (mk-u 9904 'immortal 45.0 35.0 #:hp 200.0 #:shield 100.0)))
  (define op-enemies-home (list (mk-u 9911 'roach 50.0 36.0 #:hp 145.0)
                                (mk-u 9912 'roach 51.0 36.0 #:hp 145.0)
                                (mk-u 9913 'roach 51.0 37.0 #:hp 145.0)))
  (define fp-op-home (build-frame-perception 6000 op-allies (list th-home) op-enemies-home '() #:race 'Protoss))
  (define plan-home-no
    (evaluate-tactical-operation #:frame 6000 #:race 'Protoss
                                 #:combat-units op-allies #:enemy-units op-enemies-home
                                 #:ally-buildings (list th-home) #:base-x 32.0 #:base-y 32.0))
  (define plan-home-fp
    (evaluate-tactical-operation #:frame 6000 #:race 'Protoss
                                 #:ally-buildings (list th-home) #:base-x 32.0 #:base-y 32.0
                                 #:perception fp-op-home))
  ;; 0-TH Arena skirmish (no owned THs -> never false `'defend-home`!)
  (define fp-op-arena (build-frame-perception 6000 op-allies '() op-enemies-home '()
                                              #:race 'Protoss #:skip-build-order? #t))
  (define plan-arena-no
    (evaluate-tactical-operation #:frame 6000 #:race 'Protoss
                                 #:combat-units op-allies #:enemy-units op-enemies-home
                                 #:ally-buildings '() #:has-home-economy-base? #f
                                 #:skip-build-order? #t #:base-x 32.0 #:base-y 32.0))
  (define plan-arena-fp
    (evaluate-tactical-operation #:frame 6000 #:race 'Protoss
                                 #:ally-buildings '() #:has-home-economy-base? #f
                                 #:skip-build-order? #t #:base-x 32.0 #:base-y 32.0
                                 #:perception fp-op-arena))
  (check-true "g6c-operation-controller-frame-perception-equivalence-and-0th-arena"
              (and (eq? (tactical-op-plan-op-mode plan-home-no) 'defend-home)
                   (eq? (tactical-op-plan-op-mode plan-home-fp) 'defend-home)
                   (eq? (tactical-op-plan-active-home-defense-engaged? plan-home-no)
                        (tactical-op-plan-active-home-defense-engaged? plan-home-fp))
                   (eq? (tactical-op-plan-op-mode plan-arena-no) 'commit-push)
                   (eq? (tactical-op-plan-op-mode plan-arena-fp) 'commit-push)
                   (not (tactical-op-plan-active-home-defense-engaged? plan-arena-fp)))
              (format "home=~a/~a arena=~a/~a"
                      (tactical-op-plan-op-mode plan-home-no)
                      (tactical-op-plan-op-mode plan-home-fp)
                      (tactical-op-plan-op-mode plan-arena-no)
                      (tactical-op-plan-op-mode plan-arena-fp)))

  ;; 6d (Loop 89P-T1 `#3130` `sc2-runby-ro09`): Oracle `oracle-pulsar-beam-active?` only trusts
  ;;     stale `start-ht` for <= 12f when live `'buffs` lacks `oracle-weapon` (retries `2375` cleanly!).
  (define cl-ora-stale (make-spell-claims))
  (hash-set! (spell-claims-oracle-beam-start cl-ora-stale) 9951 1000)
  (define ora-live-nobuff (mk-u 9951 'oracle 60.0 60.0 #:hp 100.0 #:shield 60.0 #:energy 90.0 #:flying #t #:buffs '()))
  (define scv-near (list (mk-u 9952 'scv 63.0 60.0 #:hp 45.0)
                         (mk-u 9953 'scv 63.5 60.5 #:hp 45.0)
                         (mk-u 9954 'scv 64.0 60.0 #:hp 45.0)))
  (define ora-at-1008
    (plan-protoss-spellcaster-micro (list ora-live-nobuff) scv-near
                                    #:claims cl-ora-stale #:current-frame 1008))
  (define ora-at-1020
    (plan-protoss-spellcaster-micro (list ora-live-nobuff) scv-near
                                    #:claims cl-ora-stale #:current-frame 1020))
  (check-true "g6d-oracle-stale-beam-start-clears-after-12f-when-live-buffs-empty"
              (and (not (ormap (lambda (d) (eq? (spell-directive-ability d) 'pulsar-beam-on)) ora-at-1008))
                   (ormap (lambda (d) (eq? (spell-directive-ability d) 'pulsar-beam-on)) ora-at-1020))
              (format "f1008=~a f1020=~a" ora-at-1008 ora-at-1020))

  ;; 6e (Loop 89P-T1 `#3130` `sc2-real-z08`): When Viper #1 claims `parasitic-bomb-zone` on a tight
  ;;     air clump (no live `824` dummy yet), Viper #2 (`125+` energy) holds its Parasitic Bomb energy
  ;;     instead of blowing 75e on Abduct on the same tick; when `824` dummy IS live, Abduct still fires!
  (define z08-allies
    (list (mk-u 9961 'viper 50.0 50.0 #:hp 150.0 #:energy 150.0 #:flying #t)
          (mk-u 9962 'viper 50.5 50.5 #:hp 150.0 #:energy 150.0 #:flying #t)
          (mk-u 9963 'corruptor 49.0 50.0 #:hp 200.0 #:flying #t)
          (mk-u 9964 'corruptor 49.0 51.0 #:hp 200.0 #:flying #t)
          (mk-u 9965 'corruptor 49.0 49.0 #:hp 200.0 #:flying #t)
          (mk-u 9966 'corruptor 48.5 50.0 #:hp 200.0 #:flying #t)))
  (define z08-air-clump
    (list (mk-u 9971 'carrier 56.0 50.0 #:hp 300.0 #:shield 150.0 #:flying #t)
          (mk-u 9972 'tempest 56.5 51.5 #:hp 200.0 #:shield 100.0 #:flying #t)
          (mk-u 9973 'tempest 56.5 48.5 #:hp 200.0 #:shield 100.0 #:flying #t)))
  (define fp-z08 (build-frame-perception 6100 z08-allies '() z08-air-clump '() #:race 'Zerg))
  (define z08-dirs
    (plan-zerg-spellcaster-micro z08-allies z08-air-clump
                                 #:claims (make-spell-claims) #:current-frame 6100
                                 #:perception fp-z08))
  (define z08-with-dummy
    (cons (mk-u 9979 'parasitic-bomb-dummy 56.0 50.0 #:hp 1.0 #:flying #t) z08-air-clump))
  (define z08-dummy-dirs
    (plan-zerg-spellcaster-micro z08-allies z08-with-dummy
                                 #:claims (make-spell-claims) #:current-frame 6150))
  (check-true "g6e-viper2-holds-abduct-on-sister-pbomb-claim-and-abducts-when-dummy-live"
              (and (ormap (lambda (d) (eq? (spell-directive-ability d) 'parasitic-bomb)) z08-dirs)
                   (not (ormap (lambda (d) (eq? (spell-directive-ability d) 'abduct)) z08-dirs))
                   (ormap (lambda (d) (eq? (spell-directive-ability d) 'abduct)) z08-dummy-dirs))
              (format "nodummy=~a withdummy=~a" z08-dirs z08-dummy-dirs))

  ;; 6f (Loop 89B `#3141` `sc2-ab-t01`): `44f` Colossus/enemy-air fog-flicker memory in
  ;;     `plan-viking-modes` holds Vikings in Fighter mode during a 20f fogout (`< 44f`),
  ;;     allows landing once `>= 44f` elapsed OR immediately when pruned as dead (`dead-tags`),
  ;;     and clears cleanly on frame rewind!
  (define tr-v (make-unit-mode-tracker))
  (define v-allies (list (mk-u 9981 'viking-fighter 70.0 70.0 #:hp 135.0 #:max-hp 135.0 #:flying #t)
                         (mk-u 9982 'viking-fighter 70.5 71.0 #:hp 135.0 #:max-hp 135.0 #:flying #t)
                         (mk-u 9983 'marine 71.0 70.0 #:hp 45.0)
                         (mk-u 9984 'marine 71.5 70.5 #:hp 45.0)
                         (mk-u 9985 'marine 71.0 71.0 #:hp 45.0)
                         (mk-u 9986 'marine 72.0 70.0 #:hp 45.0)))
  (define v-stalkers (list (mk-u 9991 'stalker 76.0 70.0 #:hp 80.0 #:shield 80.0)))
  (define v-colossus (mk-u 9992 'colossus 79.0 70.5 #:hp 200.0 #:shield 150.0))
  ;; f=5000: Colossus visible -> records into 44f fog-flicker memory (no land!)
  (define v-f0 (plan-viking-modes v-allies (cons v-colossus v-stalkers) #:tracker tr-v #:current-frame 5000))
  ;; f=5020 (+20f < 44f): Colossus briefly fogs out -> MUST NOT land prematurely!
  (define v-f20 (plan-viking-modes v-allies v-stalkers #:tracker tr-v #:current-frame 5020))
  ;; f=5050 (+50f >= 44f): Memory expired -> Vikings can land to clean up lone Stalker!
  (define v-f50 (plan-viking-modes v-allies v-stalkers #:tracker tr-v #:current-frame 5050))
  ;; Re-arm on fresh tracker `tr-v-dead`, then prune Colossus via `dead-tags` (+10f) -> lands immediately!
  (define tr-v-dead (make-unit-mode-tracker))
  (void (plan-viking-modes v-allies (cons v-colossus v-stalkers) #:tracker tr-v-dead #:current-frame 5100))
  (unit-mode-tracker-prune-dead! tr-v-dead '(9992))
  (define v-dead (plan-viking-modes v-allies v-stalkers #:tracker tr-v-dead #:current-frame 5110))
  ;; Re-arm on fresh tracker `tr-v-rew`, then rewind frame (`f=1000 < 5200`) -> clears memory & lands cleanly!
  (define tr-v-rew (make-unit-mode-tracker))
  (void (plan-viking-modes v-allies (cons v-colossus v-stalkers) #:tracker tr-v-rew #:current-frame 5200))
  (define v-rew (plan-viking-modes v-allies v-stalkers #:tracker tr-v-rew #:current-frame 1000))
  (check-true "g6f-viking-44f-colossus-fog-flicker-memory-prevents-premature-landing"
              (and (null? v-f0)
                   (null? v-f20)
                   (ormap (lambda (d) (eq? (unit-mode-directive-ability d) 'morph-viking-assault)) v-f50)
                   (ormap (lambda (d) (eq? (unit-mode-directive-ability d) 'morph-viking-assault)) v-dead)
                   (ormap (lambda (d) (eq? (unit-mode-directive-ability d) 'morph-viking-assault)) v-rew))
              (format "f0=~a f20=~a f50=~a dead=~a rew=~a" v-f0 v-f20 v-f50 v-dead v-rew)))

(printf "l89-perf-and-spellcasters-test: ~a/~a passed (~a failed)\n"
        pass-cnt (+ pass-cnt fail-cnt) fail-cnt)
(when (> fail-cnt 0) (exit 1))
