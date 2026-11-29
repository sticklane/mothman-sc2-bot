#lang racket/base

;; =============================================================================
;; `tests/l96-anti-queen-and-tempest-micro-test.rkt`
;; Loop 96 Slice A Deterministic Verification Suite:
;;   1. Asymmetric Ally Base-Support vs Enemy Armed Threat (`frame-perception.rkt`):
;;      - Enemy `'queen` and `'queen-burrowed` count as active 2.0-supply armed
;;        combat units in `fp-entry-combat?`, `fp-active-enemy-combat-within?`,
;;        `fp-combat-supply-within` (`enemy?=#t`), `fp-enemy-hostile-near?`,
;;        `fp-pad-contested?`, and `fp-pad-contest-metrics`.
;;      - Hallucinated enemy Queens and non-combat enemy units stay excluded.
;;      - Ally macro Queens carry `FLAG-ALLY-BASE-SUPPORT` (`#x0400000000`) inside
;;        `MASK-ALLY-DONE-COMBAT-EXCL` for 0% Zerg offensive army drift.
;;   2. General In-Range Wounded-Target & Anti-Sustain Focus-Fire (`unit-combat-micro.rkt`):
;;      - `compute-in-range-wounded-focus-bonus` & `select-in-range-wounded-focus-target`
;;        missing-EHP scaling, <= 95.0 EHP execute jump, 1.8x-2.5x sustain/anchor
;;        amplification (Queens, Medivac/Shield-Battery/SCV sustain, high-HP anchors),
;;        and strict negative guards (< 15 dmg, > range + 1.0t, cloak=1, domain).
;;      - Live `run-unit-combat-micro!` multi-unit focus-fire volleys across Zerg,
;;        Terran, and Protoss squads (`fp` and `#f` parity, `tbrain` distractor guard).
;;   3. Generalized Offensive Stalker Blink Gap-Close vs Outranging Siege/Kiters:
;;      - `compute-stalker-outranged-siege-blink-pt` & live `run-unit-combat-micro!`
;;        across Tempest (10.0t), Sieged Tank (13.0t), Colossus (9.0t), Liberator-AG
;;        (10.0t), and Brood Lord (10.0t) in 6.2t..13.5t (<= 7.5t Blink vector).
;;      - Strict priority & negative guards (< 35% EHP survival Blink-back override,
;;        shield-stripped >= 35% EHP offensive Blink, upgrade/cooldown guards,
;;        non-commit > 28t standoff vs <= 28t home defense, >= 0.45x local & AA
;;        parity vs <= 22t inner TH override, <= 8.5t non-outranging & chasm guards).
;; =============================================================================

(require racket/list
         racket/math
         racket/set
         "../lib/sc2-game-constants.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/unit-combat-micro.rkt")

(define pass-cnt 0)
(define fail-cnt 0)

(define (check-test name ok? [detail ""])
  (if ok?
      (begin
        (set! pass-cnt (add1 pass-cnt))
        (printf "  [PASS] ~a\n" name))
      (begin
        (set! fail-cnt (add1 fail-cnt))
        (printf "  [FAIL] ~a -- ~a\n" name detail))))

(define (pt-dist x1 y1 x2 y2)
  (sqrt (+ (sqr (- x1 x2)) (sqr (- y1 y2)))))

(define (mk-u id sym x y
              #:hp [hp 100.0]
              #:max-hp [max-hp hp]
              #:shield [sh 0.0]
              #:max-shield [max-sh sh]
              #:energy [en 0.0]
              #:flying [fly? #f]
              #:sieged [sieged? #f]
              #:burrowed [bur? #f]
              #:structure? [struct? #f]
              #:hallucination [hal? #f]
              #:wcd [wcd 0.0]
              #:buffs [buffs '()]
              #:order-ab [order-ab 0]
              #:cloak [clk #f])
  (define h0
    (hasheq 'id id 'tag id 'type sym
            'x (exact->inexact x) 'y (exact->inexact y) 'z 10.0
            'hp (exact->inexact hp) 'health (exact->inexact hp)
            'max-hp (exact->inexact max-hp) 'health-max (exact->inexact max-hp)
            'shield (exact->inexact sh) 'shields (exact->inexact sh)
            'max-shield (exact->inexact max-sh) 'shield-max (exact->inexact max-sh)
            'energy (exact->inexact en)
            'flying fly? 'flying? fly? 'is-flying fly?
            'sieged sieged? 'burrowed bur? 'is-burrowed bur?
            'structure? struct?
            'hallucination hal? 'is-hallucination hal?
            'weapon-cooldown (exact->inexact wcd)
            'weapon_cooldown (exact->inexact wcd)
            'order-ability-id order-ab
            'buffs buffs
            'build-progress 1.0
            'display-type 1 'snapshot? #f))
  (if clk (hash-set h0 'cloak clk) h0))

(printf "=== Loop 96 Slice A: Perception Asymmetry, Anti-Sustain Focus-Fire & Generalized Siege Blink ===\n")

;; -----------------------------------------------------------------------------
;; Section 1: Asymmetric Ally Base-Support vs Enemy Armed Threat (`frame-perception.rkt`)
;; -----------------------------------------------------------------------------
(let ()
  (define ally-ths
    (list (mk-u 10 'hatchery 32.5 32.5 #:hp 1500.0 #:structure? #t)
          (mk-u 11 'hatchery 56.5 32.5 #:hp 1500.0 #:structure? #t)))
  (define ally-macro-queens
    (list (mk-u 21 'queen 33.5 32.5 #:hp 175.0 #:energy 50.0)
          (mk-u 22 'queen 57.5 32.5 #:hp 175.0 #:energy 75.0)
          (mk-u 23 'queen-burrowed 58.0 33.0 #:hp 140.0 #:max-hp 175.0 #:burrowed #t)))
  ;; 48 standing enemy Queens + 2 burrowed enemy Queens = 50 Queens (100.0 combat supply) in our natural!
  (define enemy-50-queens
    (for/list ([i (in-range 50)])
      (mk-u (+ 1000 i)
            (if (< i 48) 'queen 'queen-burrowed)
            (+ 54.0 (* 0.3 (modulo i 10)))
            (+ 31.0 (* 0.3 (quotient i 10)))
            #:hp 175.0 #:max-hp 175.0 #:energy 60.0
            #:burrowed (>= i 48))))
  (define fp-q
    (build-frame-perception 8000 ally-macro-queens ally-ths enemy-50-queens '() #:race 'Zerg))

  (define sup-enemy-nat (fp-combat-supply-within fp-q 56.5 32.5 15.0 #t))
  (define active-enemy-nat? (fp-active-enemy-combat-within? fp-q 56.5 32.5 15.0))
  (define hostile-nat? (fp-enemy-hostile-near? fp-q 56.5 32.5 15.0))
  (define pad-cont? (fp-pad-contested? fp-q 56.5 32.5 12.0))
  (define-values (camp-bldg? enemy-pad-cnt ally-pad-cnt)
    (fp-pad-contest-metrics fp-q 56.5 32.5 12.0))
  (define all-enemy-entries-combat?
    (for/and ([qe (in-vector (spatial-grid-entries (frame-perception-enemy-all-grid fp-q)))])
      (fp-entry-combat? qe)))

  ;; T1a: 50 enemy Queens + burrowed Queens inside natural register as 100.0 combat supply & active combat!
  (check-test "T1a: 50 enemy Queens (incl. queen-burrowed) register 100.0 combat supply & active hostile combat"
              (and active-enemy-nat?
                   hostile-nat?
                   pad-cont?
                   (not camp-bldg?)
                   all-enemy-entries-combat?
                   (= (length (frame-perception-enemy-combat-units fp-q)) 50)
                   (= enemy-pad-cnt 50)
                   (> (frame-perception-enemy-visible-army-val fp-q) 5000.0)
                   (< (abs (- sup-enemy-nat 100.0)) 1e-6))
              (format "active?=~a hostile?=~a pad?=~a sup=~a ecnt=~a eval=~a"
                      active-enemy-nat? hostile-nat? pad-cont? sup-enemy-nat enemy-pad-cnt
                      (frame-perception-enemy-visible-army-val fp-q)))

  ;; T1b: Ally macro Queens remain 100% excluded from offensive pad-contest counts (`ally-pad-cnt = 0`
  ;; via `MASK-ALLY-DONE-COMBAT-EXCL`, 0% Zerg macro drift), while local base-defense supply query
  ;; (`enemy?=#f`) still counts the 2 local natural Queens (4.0 supply, preserving L90 7c parity!).
  (define sup-ally-nat (fp-combat-supply-within fp-q 56.5 32.5 6.0 #f))
  (check-test "T1b: Ally macro Queens stay 100% excluded from offensive pad metrics while preserving local defense supply parity"
              (and (= ally-pad-cnt 0)
                   (< (abs (- sup-ally-nat 4.0)) 1e-6)
                   (= (length (frame-perception-ally-queens fp-q)) 3))
              (format "ally-pad-cnt=~a sup-ally-nat=~a queens=~a"
                      ally-pad-cnt sup-ally-nat (length (frame-perception-ally-queens fp-q))))

  ;; T1c: Negative guard -- Hallucinated enemy Queens & non-combat enemy Overlords/Drones/Larvae return 0 combat!
  (define enemy-nonthreat
    (list (mk-u 2001 'queen 56.5 32.5 #:hp 175.0 #:hallucination #t)
          (mk-u 2002 'queen-burrowed 57.0 32.5 #:hp 175.0 #:burrowed #t #:hallucination #t)
          (mk-u 2003 'overlord 56.5 33.0 #:hp 200.0 #:flying #t)
          (mk-u 2004 'drone 56.0 32.5 #:hp 40.0)
          (mk-u 2005 'larva 55.5 32.5 #:hp 25.0)))
  (define fp-nonthreat
    (build-frame-perception 8010 '() ally-ths enemy-nonthreat '() #:race 'Zerg))
  (check-test "T1c: NEGATIVE GUARD -- Hallucinated enemy Queens & Overlords/Drones/Larvae report 0.0 combat supply & #f combat"
              (and (not (fp-active-enemy-combat-within? fp-nonthreat 56.5 32.5 15.0))
                   (not (fp-pad-contested? fp-nonthreat 56.5 32.5 12.0))
                   (< (abs (fp-combat-supply-within fp-nonthreat 56.5 32.5 15.0 #t)) 1e-6))
              (format "sup=~a" (fp-combat-supply-within fp-nonthreat 56.5 32.5 15.0 #t))))

;; -----------------------------------------------------------------------------
;; Section 2: General In-Range Wounded-Target & Anti-Sustain Focus-Fire
;; -----------------------------------------------------------------------------
(let ()
  (define q-full    (mk-u 301 'queen 104.2 100.0 #:hp 175.0 #:max-hp 175.0))
  (define q-chip    (mk-u 302 'queen 104.2 100.0 #:hp 163.0 #:max-hp 175.0)) ;; only 12 dmg (< 15.0 floor)
  (define q-light   (mk-u 303 'queen 104.2 100.0 #:hp 150.0 #:max-hp 175.0)) ;; 25 dmg
  (define q-mid     (mk-u 304 'queen 104.2 100.0 #:hp 115.0 #:max-hp 175.0)) ;; 60 dmg (> 95 HP)
  (define q-exec    (mk-u 305 'queen 104.2 100.0 #:hp 80.0  #:max-hp 175.0)) ;; <= 95 HP execute!
  (define q-bur-ex  (mk-u 306 'queen-burrowed 104.2 100.0 #:hp 75.0 #:max-hp 175.0 #:burrowed #t))

  (define b-light (compute-in-range-wounded-focus-bonus 100.0 100.0 4.0 q-light #:attacker-sym 'roach))
  (define b-mid   (compute-in-range-wounded-focus-bonus 100.0 100.0 4.0 q-mid   #:attacker-sym 'roach))
  (define b-exec  (compute-in-range-wounded-focus-bonus 100.0 100.0 4.0 q-exec  #:attacker-sym 'roach))
  (define b-bur   (compute-in-range-wounded-focus-bonus 100.0 100.0 4.0 q-bur-ex #:attacker-sym 'roach))

  ;; T2a: Monotonic missing-EHP scaling + <= 95 HP anti-Transfuse execute jump on `'queen` & `'queen-burrowed`
  (check-test "T2a: Wounded focus bonus scales monotonically with (1 - cur/max) and jumps on <= 95 EHP Queen & queen-burrowed"
              (and (> b-light 4.0)
                   (> b-mid b-light)
                   (> b-exec (+ b-mid 12.0))
                   (> b-bur 25.0))
              (format "b-light=~a b-mid=~a b-exec=~a b-bur=~a" b-light b-mid b-exec b-bur))

  ;; T2b: General sustain & high-HP anchor amplification (1.8x-2.5x): Immortal/Archon/Ravager/Colossus
  ;; and Medivac/Battery-sustained Marauder receive >= 1.8x amplification over unsustained baseline!
  (define mar-wounded (mk-u 310 'marauder 104.5 100.0 #:hp 75.0 #:max-hp 125.0))
  (define imm-wounded (mk-u 311 'immortal 104.5 100.0 #:hp 150.0 #:max-hp 200.0 #:shield 0.0 #:max-shield 100.0))
  (define col-wounded (mk-u 312 'colossus 104.5 100.0 #:hp 175.0 #:max-hp 200.0 #:shield 0.0 #:max-shield 150.0))
  (define b-mar-dry (compute-in-range-wounded-focus-bonus 100.0 100.0 5.0 mar-wounded
                                                          #:attacker-sym 'marine #:enemy-sustain-near? #f))
  (define b-mar-sus (compute-in-range-wounded-focus-bonus 100.0 100.0 5.0 mar-wounded
                                                          #:attacker-sym 'marine #:enemy-sustain-near? #t))
  (define b-imm     (compute-in-range-wounded-focus-bonus 100.0 100.0 5.0 imm-wounded #:attacker-sym 'marine))
  (define b-col     (compute-in-range-wounded-focus-bonus 100.0 100.0 5.0 col-wounded #:attacker-sym 'viking-fighter))
  (check-test "T2b: Sustain-amplified Marauder and wounded Immortal/Colossus anchors receive ~2.0x focus bonus (incl. AA vs tall Colossus)"
              (and (> b-mar-dry 0.0)
                   (>= (/ b-mar-sus b-mar-dry) 1.95)
                   (> b-imm 15.0)
                   (> b-col 15.0))
              (format "dry=~a sus=~a imm=~a col=~a" b-mar-dry b-mar-sus b-imm b-col))

  ;; T2c: Negative guards -- < 15 dmg, out of range (> wr + 1.0), Tank deadzone (< 3.25) / immobile (> 13.0),
  ;; undetected cloak=1, domain mismatch, and worker/structure/broodling exclusions all return 0.0!
  (define q-far        (mk-u 320 'queen 105.3 100.0 #:hp 60.0 #:max-hp 175.0)) ;; 5.3t > 4.0 + 1.0t Roach envelope
  (define q-clk        (mk-u 321 'queen-burrowed 103.5 100.0 #:hp 60.0 #:max-hp 175.0 #:burrowed #t #:cloak 1))
  (define mv-wounded   (mk-u 322 'medivac 103.5 100.0 #:hp 70.0 #:max-hp 150.0 #:flying #t))
  (define drone-w      (mk-u 323 'drone 102.5 100.0 #:hp 15.0 #:max-hp 40.0))
  (define spine-w      (mk-u 324 'spine-crawler 103.0 100.0 #:hp 120.0 #:max-hp 300.0 #:structure? #t))
  (define q-close-tank (mk-u 325 'queen 102.5 100.0 #:hp 60.0 #:max-hp 175.0)) ;; 2.5t < 3.25t Tank deadzone
  (define q-far-tank   (mk-u 326 'queen 113.4 100.0 #:hp 60.0 #:max-hp 175.0)) ;; 13.4t > 13.0t immobile Tank range
  (check-test "T2c: NEGATIVE GUARDS -- <15 dmg, >range+1.0t, Tank deadzone/immobile, cloak=1, domain mismatch & non-combat return 0.0"
              (and (= (compute-in-range-wounded-focus-bonus 100.0 100.0 4.0 q-full #:attacker-sym 'roach) 0.0)
                   (= (compute-in-range-wounded-focus-bonus 100.0 100.0 4.0 q-chip #:attacker-sym 'roach) 0.0)
                   (= (compute-in-range-wounded-focus-bonus 100.0 100.0 4.0 q-far  #:attacker-sym 'roach) 0.0)
                   (= (compute-in-range-wounded-focus-bonus 100.0 100.0 4.0 q-clk  #:attacker-sym 'roach) 0.0)
                   (= (compute-in-range-wounded-focus-bonus 100.0 100.0 4.0 mv-wounded #:attacker-sym 'roach) 0.0)
                   (= (compute-in-range-wounded-focus-bonus 100.0 100.0 9.0 q-exec #:attacker-sym 'viking-fighter) 0.0)
                   (= (compute-in-range-wounded-focus-bonus 100.0 100.0 4.0 drone-w #:attacker-sym 'roach) 0.0)
                   (= (compute-in-range-wounded-focus-bonus 100.0 100.0 4.0 spine-w #:attacker-sym 'roach) 0.0)
                   (= (compute-in-range-wounded-focus-bonus 100.0 100.0 13.0 q-close-tank #:attacker-sym 'siege-tank-sieged) 0.0)
                   (= (compute-in-range-wounded-focus-bonus 100.0 100.0 13.0 q-far-tank #:attacker-sym 'siege-tank-sieged) 0.0))
              "one or more negative guards returned non-zero")

  ;; T2d: Pure `select-in-range-wounded-focus-target` picks in-range wounded Queen over closer full-HP Queen,
  ;; prefers 80-HP Queen over 135-HP Queen, and returns #f when wounded Queen is outside weapon_range + 1.0t!
  (define q-near-full (mk-u 330 'queen 102.6 100.0 #:hp 175.0 #:max-hp 175.0))
  (define q-in-135    (mk-u 331 'queen 104.5 100.0 #:hp 135.0 #:max-hp 175.0))
  (define q-in-80     (mk-u 332 'queen 104.8 100.0 #:hp 80.0  #:max-hp 175.0))
  (define q-out-65    (mk-u 333 'queen 106.5 100.0 #:hp 50.0  #:max-hp 175.0))
  (define sel-1 (select-in-range-wounded-focus-target 100.0 100.0 'roach 4.0 (list q-near-full q-in-135)))
  (define sel-2 (select-in-range-wounded-focus-target 100.0 100.0 'roach 4.0 (list q-near-full q-in-135 q-in-80)))
  (define sel-out (select-in-range-wounded-focus-target 100.0 100.0 'roach 4.0 (list q-near-full q-out-65)))
  (check-test "T2d: `select-in-range-wounded-focus-target` locks onto lowest-EHP in-range Queen and ignores > range+1.0t Queen"
              (and (hash? sel-1) (= (hash-ref sel-1 'id 0) 331)
                   (hash? sel-2) (= (hash-ref sel-2 'id 0) 332)
                   (not sel-out))
              (format "sel-1=~a sel-2=~a sel-out=~a"
                      (and sel-1 (hash-ref sel-1 'id #f))
                      (and sel-2 (hash-ref sel-2 'id #f))
                      sel-out))

  ;; Helper to run live `run-unit-combat-micro!` for focus-fire tests
  (define (run-focus-ucm allies enemies
                         #:race [race 'Zerg]
                         #:enemy-bldgs [ebldgs '()]
                         #:upgs [upgs '()]
                         #:tbrain [tb (hasheqv)]
                         #:use-fp? [use-fp? #t])
    (define acts '())
    (define bldgs
      (list (mk-u 10 (case race [(Protoss) 'nexus] [(Terran) 'command-center] [else 'hatchery])
                  32.5 32.5 #:hp 1500.0 #:structure? #t)
            (mk-u 11 (case race [(Protoss) 'nexus] [(Terran) 'orbital-command] [else 'hatchery])
                  56.5 32.5 #:hp 1500.0 #:structure? #t)))
    (define obs (hasheq 'race race 'frame 9500 'map-width 180.0 'map-height 180.0
                        'ally-units allies 'ally-buildings bldgs
                        'enemy-units enemies 'enemy-buildings ebldgs
                        'base-x 32.5 'base-y 32.5 'nat-x 56.5 'nat-y 32.5))
    (define fp (and use-fp? (build-frame-perception 9500 allies bldgs enemies ebldgs #:race race)))
    (run-unit-combat-micro!
     (make-combat-micro-ctx
      #:obs obs #:fp fp #:frame 9500 #:live-obs? #t #:live-tactics-obs? #t #:live-upgrades-tracked? #t
      #:researched-upgs upgs
      #:base-x 32.5 #:base-y 32.5 #:nat-x 56.5 #:nat-y 32.5
      #:enemy-x 160.0 #:enemy-y 160.0
      #:ally-units allies #:combat-units allies #:ally-bldgs bldgs
      #:enemy-units enemies #:enemy-bldgs ebldgs #:engagement-enemies enemies
      #:live-owned-townhalls 2
      #:tbrain-unit-actions tb
      #:suppress-attack? #f #:eff-wave-commit? #t
      #:emit! (lambda (a) (set! acts (cons a acts)))
      #:emit-preserved! (lambda (a) (set! acts (cons a acts)))))
    (reverse acts))

  ;; T2e: Live Zerg Roach + Hydralisk squad facing 4 closer full-HP Queens + 1 wounded Queen (125/175 HP)
  ;; even when `tbrain` tries to point every unit at its nearest full-HP Queen: ALL 8 units emit
  ;; direct `(attack-unit uid 405)` onto the SAME wounded Queen (`fp` and `#f` exact parity)!
  (define zerg-squad
    (append (for/list ([i (in-range 5)])
              (mk-u (+ 350 i) 'roach 100.0 (+ 98.5 (* 0.75 i)) #:hp 145.0))
            (for/list ([i (in-range 3)])
              (mk-u (+ 360 i) 'hydralisk 99.5 (+ 99.0 (* 1.0 i)) #:hp 90.0))))
  (define queen-wall
    (list (mk-u 401 'queen 102.6 98.5  #:hp 175.0 #:max-hp 175.0 #:energy 75.0)
          (mk-u 402 'queen 102.7 99.6  #:hp 175.0 #:max-hp 175.0 #:energy 75.0)
          (mk-u 403 'queen 102.7 100.7 #:hp 175.0 #:max-hp 175.0 #:energy 75.0)
          (mk-u 404 'queen 102.6 101.8 #:hp 175.0 #:max-hp 175.0 #:energy 75.0)
          (mk-u 405 'queen 104.2 100.0 #:hp 125.0 #:max-hp 175.0 #:energy 40.0)))
  (define bad-tb
    (for/hasheqv ([u (in-list zerg-squad)] [k (in-naturals)])
      (values (hash-ref u 'id 0)
              (list (list 'attack-unit (hash-ref u 'id 0) (+ 401 (modulo k 4)))))))
  (define acts-zq-fp (run-focus-ucm zerg-squad queen-wall #:race 'Zerg #:upgs '(grooved-spines) #:tbrain bad-tb #:use-fp? #t))
  (define acts-zq-no (run-focus-ucm zerg-squad queen-wall #:race 'Zerg #:upgs '(grooved-spines) #:tbrain bad-tb #:use-fp? #f))
  (define all-8-locked-405?
    (for/and ([u (in-list zerg-squad)])
      (define uid (hash-ref u 'id 0))
      (define u-act (findf (lambda (a) (and (pair? a) (equal? (cadr a) uid))) acts-zq-fp))
      (and u-act (eq? (car u-act) 'attack-unit) (= (caddr u-act) 405))))
  (check-test "T2e: Live 5-Roach + 3-Hydra squad unanimously focus-fires wounded Queen 405 over 4 closer full-HP Queens (fp/#f parity)"
              (and all-8-locked-405?
                   (equal? acts-zq-fp acts-zq-no))
              (format "acts-zq-fp=~a" acts-zq-fp))

  ;; T2f: Live Protoss Stalker squad vs Queens + Terran Marines vs Medivac-healed Marauder + Zerg Roaches vs Battery-healed Stalker
  (define stalkers-4
    (for/list ([i (in-range 4)])
      (mk-u (+ 370 i) 'stalker 100.0 (+ 99.0 (* 0.7 i)) #:hp 80.0 #:shield 80.0)))
  (define queens-vs-st
    (list (mk-u 411 'queen 103.2 99.2  #:hp 175.0 #:max-hp 175.0 #:energy 60.0)
          (mk-u 412 'queen 103.3 100.2 #:hp 175.0 #:max-hp 175.0 #:energy 60.0)
          (mk-u 413 'queen 103.2 101.2 #:hp 175.0 #:max-hp 175.0 #:energy 60.0)
          (mk-u 414 'queen 105.6 100.0 #:hp 85.0  #:max-hp 175.0 #:energy 30.0)))
  (define acts-st-q (run-focus-ucm stalkers-4 queens-vs-st #:race 'Protoss))
  (define st-all-414?
    (for/and ([u (in-list stalkers-4)])
      (define uid (hash-ref u 'id 0))
      (define a (findf (lambda (x) (and (pair? x) (equal? (cadr x) uid))) acts-st-q))
      (and a (eq? (car a) 'attack-unit) (= (caddr a) 414))))

  (define marines-5
    (for/list ([i (in-range 5)])
      (mk-u (+ 380 i) 'marine 100.0 (+ 98.8 (* 0.6 i)) #:hp 45.0)))
  (define bio-with-medivac
    (list (mk-u 421 'marauder 103.2 99.5  #:hp 125.0 #:max-hp 125.0)
          (mk-u 422 'marauder 103.3 100.5 #:hp 125.0 #:max-hp 125.0)
          (mk-u 423 'marauder 105.0 100.0 #:hp 70.0  #:max-hp 125.0)
          (mk-u 424 'medivac  108.5 100.0 #:hp 150.0 #:max-hp 150.0 #:energy 80.0 #:flying #t #:order-ab 386)))
  (define tb-mar-distract
    (for/hasheqv ([u (in-list marines-5)])
      (values (hash-ref u 'id 0) (list (list 'attack-unit (hash-ref u 'id 0) 421)))))
  (define acts-mar-sus (run-focus-ucm marines-5 bio-with-medivac #:race 'Terran #:tbrain tb-mar-distract))
  (define mar-all-423?
    (for/and ([u (in-list marines-5)])
      (define uid (hash-ref u 'id 0))
      (define a (findf (lambda (x) (and (pair? x) (equal? (cadr x) uid))) acts-mar-sus))
      (and a (eq? (car a) 'attack-unit) (= (caddr a) 423))))

  (define roaches-4
    (for/list ([i (in-range 4)])
      (mk-u (+ 390 i) 'roach 100.0 (+ 99.0 (* 0.7 i)) #:hp 145.0)))
  (define enemy-bat (list (mk-u 439 'shield-battery 107.5 100.0 #:hp 150.0 #:shield 150.0 #:energy 80.0 #:structure? #t)))
  (define protoss-with-bat
    (list (mk-u 431 'stalker 102.8 99.5  #:hp 80.0 #:max-hp 80.0 #:shield 80.0 #:max-shield 80.0)
          (mk-u 432 'stalker 102.8 100.5 #:hp 80.0 #:max-hp 80.0 #:shield 80.0 #:max-shield 80.0)
          (mk-u 433 'stalker 104.4 100.0 #:hp 70.0 #:max-hp 80.0 #:shield 10.0 #:max-shield 80.0)))
  (define acts-r-bat (run-focus-ucm roaches-4 protoss-with-bat #:race 'Zerg #:enemy-bldgs enemy-bat))
  (define r-all-433?
    (for/and ([u (in-list roaches-4)])
      (define uid (hash-ref u 'id 0))
      (define a (findf (lambda (x) (and (pair? x) (equal? (cadr x) uid))) acts-r-bat))
      (and a (eq? (car a) 'attack-unit) (= (caddr a) 433))))

  (check-test "T2f: Live general anti-sustain focus-fire works across Stalkers vs Queens, Marines vs Medivac-Bio & Roaches vs Shield-Battery"
              (and st-all-414? mar-all-423? r-all-433?)
              (format "st-q=~a mar-sus=~a r-bat=~a" acts-st-q acts-mar-sus acts-r-bat))

  ;; T2g: Live out-of-range guard -- wounded Queen at 8.2t (> weapon_range + 1.0t) NEVER pulls Roaches past closer 3.0t Queen!
  (define queens-far-bait
    (list (mk-u 441 'queen 103.0 100.0 #:hp 175.0 #:max-hp 175.0 #:energy 60.0)
          (mk-u 442 'queen 108.2 100.0 #:hp 40.0  #:max-hp 175.0 #:energy 20.0)))
  (define acts-no-chase (run-focus-ucm roaches-4 queens-far-bait #:race 'Zerg))
  (define any-chased-442?
    (for/or ([a (in-list acts-no-chase)])
      (and (pair? a) (eq? (car a) 'attack-unit) (= (caddr a) 442))))
  (check-test "T2g: NEGATIVE GUARD -- Out-of-range wounded Queen (8.2t > 4.0+1.0t) never pulls Roaches past 3.0t threat"
              (not any-chased-442?)
              (format "acts-no-chase=~a" acts-no-chase)))

;; -----------------------------------------------------------------------------
;; Section 3: Generalized Offensive Stalker Blink Gap-Close vs Outranging Siege
;; -----------------------------------------------------------------------------
(let ()
  (define p-ths '((32.5 . 32.5) (56.5 . 32.5)))
  (define st-base (mk-u 501 'stalker 100.0 100.0 #:hp 80.0 #:max-hp 80.0 #:shield 80.0 #:max-shield 80.0))
  (define st-pack
    (for/list ([i (in-range 5)])
      (mk-u (+ 501 i) 'stalker 100.0 (+ 99.0 (* 0.5 i)) #:hp 80.0 #:max-hp 80.0 #:shield 80.0 #:max-shield 80.0)))

  ;; T3a: Generalized across ALL 5 outranging siege/kiter unit classes (> 8.5t range vs Stalker):
  ;; Tempest (10.0t), Sieged Tank (13.0t), Colossus (9.0t), Liberator-AG (10.0t), Brood Lord (10.0t),
  ;; including a 45-degree diagonal Tempest at 13.5t!
  (define siege-cases
    (list (list 'tempest          (mk-u 601 'tempest 109.5 100.0 #:hp 200.0 #:shield 100.0 #:flying #t))
          (list 'tempest-diag-135 (mk-u 602 'tempest 109.54 109.54 #:hp 200.0 #:shield 100.0 #:flying #t))
          (list 'siege-tank       (mk-u 603 'siege-tank-sieged 111.0 100.0 #:hp 175.0 #:sieged #t))
          (list 'colossus         (mk-u 604 'colossus 108.8 100.0 #:hp 200.0 #:shield 150.0))
          (list 'liberator-ag     (mk-u 605 'liberator-ag 109.8 100.0 #:hp 180.0 #:flying #t #:sieged #t))
          (list 'brood-lord       (mk-u 606 'brood-lord 109.8 100.0 #:hp 225.0 #:flying #t))))
  (define all-5-classes-valid?
    (for/and ([c (in-list siege-cases)])
      (define lbl (car c))
      (define eu  (cadr c))
      (define bpt (compute-stalker-outranged-siege-blink-pt
                   st-base st-pack (list eu)
                   #:blink-researched? #t #:blink-on-cooldown? #f
                   #:committing? #t #:owned-th-pts p-ths))
      (and (pair? bpt)
           (let ([blen (pt-dist 100.0 100.0 (car bpt) (cdr bpt))]
                 [pd   (pt-dist (car bpt) (cdr bpt) (hash-ref eu 'x 0.0) (hash-ref eu 'y 0.0))])
             (and (<= blen 7.500001)
                  (>= blen 1.5)
                  (if (eq? lbl 'tempest-diag-135)
                      (<= pd 6.55)
                      (and (>= pd 3.2) (<= pd 4.8))))))))
  (check-test "T3a: Pure generalized Blink gap-close covers Tempest (incl. 13.5t diag), Sieged Tank, Colossus, Liberator-AG & Brood Lord (<=7.5t)"
              all-5-classes-valid?
              "one or more outranging siege classes failed Blink vector or landing-distance bounds")

  ;; Helper for live Stalker `run-unit-combat-micro!` tests
  (define (run-stalker-ucm allies enemies
                           #:upgs [upgs '(blink)]
                           #:commit? [commit? #t]
                           #:op-mode [op-mode #f]
                           #:cd-tbl [cd-tbl (make-hash)]
                           #:splash-st [sp-st (make-hasheq)]
                           #:pathable? [path-fn (lambda (_x _y) #t)]
                           #:frame [fr 10000]
                           #:use-fp? [use-fp? #t])
    (define acts '())
    (define bldgs
      (list (mk-u 10 'nexus 32.5 32.5 #:hp 1000.0 #:shield 1000.0 #:structure? #t)
            (mk-u 11 'nexus 56.5 32.5 #:hp 1000.0 #:shield 1000.0 #:structure? #t)))
    (define sc (make-hasheq))
    (when op-mode (hash-set! sc 'l88-op-mode op-mode))
    (define obs (hasheq 'race 'Protoss 'frame fr 'map-width 180.0 'map-height 180.0
                        'ally-units allies 'ally-buildings bldgs
                        'enemy-units enemies 'enemy-buildings '()
                        'base-x 32.5 'base-y 32.5 'nat-x 56.5 'nat-y 32.5))
    (define fp (and use-fp? (build-frame-perception fr allies bldgs enemies '() #:race 'Protoss)))
    (run-unit-combat-micro!
     (make-combat-micro-ctx
      #:obs obs #:fp fp #:frame fr #:live-obs? #t #:live-tactics-obs? #t #:live-upgrades-tracked? #t
      #:researched-upgs upgs
      #:base-x 32.5 #:base-y 32.5 #:nat-x 56.5 #:nat-y 32.5
      #:enemy-x 160.0 #:enemy-y 160.0
      #:ally-units allies #:combat-units allies #:ally-bldgs bldgs
      #:enemy-units enemies #:enemy-bldgs '() #:engagement-enemies enemies
      #:live-owned-townhalls 2
      #:suppress-attack? #f #:eff-wave-commit? commit?
      #:l34-sc sc #:cd-table cd-tbl #:splash-st sp-st
      #:wing-point-pathable? path-fn
      #:emit! (lambda (a) (set! acts (cons a acts)))
      #:emit-preserved! (lambda (a) (set! acts (cons a acts)))))
    (reverse acts))

  ;; T3b: Live committing Blink-Stalker squad (including shield-stripped 0-shield / 80-HP = 50% >= 35% EHP Stalker!)
  ;; Blinks underneath Tempests (9.5t) on tick 1 (`fp` and `#f` parity), records 157f cooldown + 45f HV lock,
  ;; and fires `(attack-unit uid tempest-id)` on tick 2 after landing at ~4.0t!
  (define st-dive-squad
    (list (mk-u 511 'stalker 100.0 99.5  #:hp 80.0 #:max-hp 80.0 #:shield 0.0  #:max-shield 80.0) ;; 50% >= 35% EHP!
          (mk-u 512 'stalker 100.0 100.0 #:hp 80.0 #:max-hp 80.0 #:shield 80.0 #:max-shield 80.0)
          (mk-u 513 'stalker 100.0 100.5 #:hp 80.0 #:max-hp 80.0 #:shield 80.0 #:max-shield 80.0)))
  (define enemy-2-tempests
    (list (mk-u 611 'tempest 109.5 100.0 #:hp 200.0 #:max-hp 200.0 #:shield 100.0 #:max-shield 100.0 #:flying #t)
          (mk-u 612 'tempest 110.2 101.0 #:hp 200.0 #:max-hp 200.0 #:shield 100.0 #:max-shield 100.0 #:flying #t)))
  (define shared-cd (make-hash))
  (define shared-sp (make-hasheq))
  (define acts-t1-fp (run-stalker-ucm st-dive-squad enemy-2-tempests #:cd-tbl shared-cd #:splash-st shared-sp #:frame 10000 #:use-fp? #t))
  (define acts-t1-no (run-stalker-ucm st-dive-squad enemy-2-tempests #:cd-tbl (make-hash) #:splash-st (make-hasheq) #:frame 10000 #:use-fp? #f))
  (define all-3-blinked-under?
    (for/and ([st (in-list st-dive-squad)])
      (define uid (hash-ref st 'id 0))
      (define sx  (hash-ref st 'x 100.0))
      (define sy  (hash-ref st 'y 100.0))
      (define ba  (findf (lambda (a) (and (pair? a) (eq? (car a) 'cast-spell) (= (cadr a) uid) (eq? (caddr a) 'blink)))
                         acts-t1-fp))
      (and ba
           (let ([bx (list-ref ba 3)]
                 [by (list-ref ba 4)])
             (and (<= (pt-dist sx sy bx by) 7.500001)
                  (<= (pt-dist bx by 109.5 100.0) 4.8))))))
  ;; Simulate tick 2 (frame 10010, Blink on 157f cooldown, Stalker 511 now at landed position 105.5, 100.0)
  (define st-landed-squad
    (list (mk-u 511 'stalker 105.5 100.0 #:hp 80.0 #:max-hp 80.0 #:shield 0.0  #:max-shield 80.0)
          (mk-u 512 'stalker 105.5 100.0 #:hp 80.0 #:max-hp 80.0 #:shield 80.0 #:max-shield 80.0)
          (mk-u 513 'stalker 105.5 100.5 #:hp 80.0 #:max-hp 80.0 #:shield 80.0 #:max-shield 80.0)))
  (define acts-t2 (run-stalker-ucm st-landed-squad enemy-2-tempests #:cd-tbl shared-cd #:splash-st shared-sp #:frame 10010))
  (define landed-511-fires-611?
    (findf (lambda (a) (and (pair? a) (eq? (car a) 'attack-unit) (= (cadr a) 511) (= (caddr a) 611))) acts-t2))
  (check-test "T3b: Live committing Blink Stalkers (incl. 0-shield 50%-EHP Stalker) Blink underneath Tempests (fp/#f parity) and lock-fire on tick 2"
              (and all-3-blinked-under?
                   (equal? acts-t1-fp acts-t1-no)
                   landed-511-fires-611?)
              (format "t1=~a t2=~a" acts-t1-fp acts-t2))

  ;; T3c: Priority #1 survival override -- critically injured Stalker (< 35% EHP: 35 HP + 10 shield = 28.1%)
  ;; NEVER Blinks forward into Tempest; emits defensive survival Blink-back AWAY from Tempest!
  (define crit-st-squad
    (list (mk-u 521 'stalker 100.0 100.0 #:hp 35.0 #:max-hp 80.0 #:shield 10.0 #:max-shield 80.0) ;; 45/160 = 28.1% < 35%!
          (mk-u 522 'stalker 99.0  100.0 #:hp 80.0 #:max-hp 80.0 #:shield 80.0 #:max-shield 80.0)
          (mk-u 523 'stalker 99.0  100.5 #:hp 80.0 #:max-hp 80.0 #:shield 80.0 #:max-shield 80.0)))
  (define acts-crit (run-stalker-ucm crit-st-squad enemy-2-tempests))
  (define crit-ba
    (findf (lambda (a) (and (pair? a) (eq? (car a) 'cast-spell) (= (cadr a) 521) (eq? (caddr a) 'blink))) acts-crit))
  (check-test "T3c: PRIORITY GUARD -- Critical <35% EHP Stalker Blinks BACKWARD away from Tempest instead of diving forward"
              (and crit-ba
                   (> (pt-dist (list-ref crit-ba 3) (list-ref crit-ba 4) 109.5 100.0)
                      (pt-dist 100.0 100.0 109.5 100.0)))
              (format "crit-ba=~a all=~a" crit-ba acts-crit))

  ;; T3d: Upgrade & cooldown negative guards -- unresearched Blink or Blink on cooldown (< 157f) emits zero Blink!
  (define cd-recent (make-hash (list (cons (list 'stalker-blink 512) 9900))))
  (define acts-no-upg (run-stalker-ucm (list (second st-dive-squad) (third st-dive-squad)) enemy-2-tempests #:upgs '()))
  (define acts-on-cd  (run-stalker-ucm (list (second st-dive-squad) (third st-dive-squad)) enemy-2-tempests #:cd-tbl cd-recent #:frame 10000))
  (check-test "T3d: NEGATIVE GUARD -- Unresearched Blink or Blink on cooldown (<157f) emits zero Blink casts"
              (and (not (findf (lambda (a) (and (pair? a) (eq? (car a) 'cast-spell) (eq? (caddr a) 'blink))) acts-no-upg))
                   (not (findf (lambda (a) (and (pair? a) (eq? (car a) 'cast-spell) (= (cadr a) 512) (eq? (caddr a) 'blink))) acts-on-cd)))
              (format "no-upg=~a on-cd=~a" acts-no-upg acts-on-cd))

  ;; T3e: Non-commit outside 28t (`regroup-stage`, commit?=#f) steps BACK (>= 16.5t standoff, zero Blink),
  ;; while defending home within <= 28.0t of own Nexus (`x=68.0`, 11.5t from Nat Nexus 56.5,32.5) DOES Blink onto Tempest!
  (define acts-noncommit-mid
    (run-stalker-ucm st-dive-squad enemy-2-tempests #:commit? #f #:op-mode 'regroup-stage))
  (define home-def-stalkers
    (list (mk-u 531 'stalker 68.0 32.5 #:hp 80.0 #:shield 80.0)
          (mk-u 532 'stalker 68.0 33.2 #:hp 80.0 #:shield 80.0)
          (mk-u 533 'stalker 68.0 31.8 #:hp 80.0 #:shield 80.0)))
  (define home-sieging-tempests
    (list (mk-u 631 'tempest 77.5 32.5 #:hp 200.0 #:shield 100.0 #:flying #t)
          (mk-u 632 'tempest 78.2 33.2 #:hp 200.0 #:shield 100.0 #:flying #t)))
  (define acts-home-def
    (run-stalker-ucm home-def-stalkers home-sieging-tempests #:commit? #f #:op-mode 'regroup-stage))
  (check-test "T3e: Non-commit outside 28t holds standoff (zero Blink), while <=28t home defense Blinks onto sieging Tempests"
              (and (not (findf (lambda (a) (and (pair? a) (eq? (car a) 'cast-spell) (eq? (caddr a) 'blink))) acts-noncommit-mid))
                   (for/and ([st (in-list home-def-stalkers)])
                     (findf (lambda (a) (and (pair? a) (eq? (car a) 'cast-spell) (= (cadr a) (hash-ref st 'id 0)) (eq? (caddr a) 'blink)))
                            acts-home-def)))
              (format "mid=~a home=~a" acts-noncommit-mid acts-home-def))

  ;; T3f: Local & AA parity floor (>= 0.45x) vs <= 22.0t inner Town Hall override:
  ;; (i) 2 Stalkers + 16 ground-only Zealots vs 10 flying Tempests mid-map (> 28t from TH) -> #f (AA value < 0.45x!)
  ;; (ii) 2 Stalkers defending at 12.0t (<= 22.0t) of own Nexus vs 10 Tempests -> Blinks underneath to save Nexus!
  (define two-st-mid
    (list (mk-u 541 'stalker 100.0 100.0 #:hp 80.0 #:shield 80.0)
          (mk-u 542 'stalker 100.0 100.6 #:hp 80.0 #:shield 80.0)))
  (define sixteen-zealots-mid
    (for/list ([i (in-range 16)])
      (mk-u (+ 550 i) 'zealot 101.0 (+ 96.0 (* 0.5 i)) #:hp 100.0 #:shield 50.0)))
  (define ten-tempests-mid
    (for/list ([i (in-range 10)])
      (mk-u (+ 650 i) 'tempest 109.5 (+ 97.5 (* 0.5 i)) #:hp 200.0 #:shield 100.0 #:flying #t)))
  (define bpt-bad-aa
    (compute-stalker-outranged-siege-blink-pt
     (first two-st-mid) (append two-st-mid sixteen-zealots-mid) ten-tempests-mid
     #:blink-researched? #t #:blink-on-cooldown? #f #:committing? #t #:owned-th-pts p-ths))

  (define two-st-inner-th
    (list (mk-u 571 'stalker 66.5 32.5 #:hp 80.0 #:shield 80.0) ;; 10.0t <= 22.0t of (56.5, 32.5) Nexus!
          (mk-u 572 'stalker 66.5 33.2 #:hp 80.0 #:shield 80.0)))
  (define ten-tempests-nat
    (for/list ([i (in-range 10)])
      (mk-u (+ 670 i) 'tempest 76.0 (+ 30.0 (* 0.5 i)) #:hp 200.0 #:shield 100.0 #:flying #t)))
  (define bpt-inner-th
    (compute-stalker-outranged-siege-blink-pt
     (first two-st-inner-th) two-st-inner-th ten-tempests-nat
     #:blink-researched? #t #:blink-on-cooldown? #f #:committing? #f #:owned-th-pts p-ths))
  (check-test "T3f: Ground-only Zealots never inflate AA parity for mid-map suicide Blink (<0.45x AA -> #f), while <=22t inner Nexus defense Blinks"
              (and (not bpt-bad-aa)
                   (pair? bpt-inner-th)
                   (<= (pt-dist 66.5 32.5 (car bpt-inner-th) (cdr bpt-inner-th)) 7.500001))
              (format "bpt-bad-aa=~a bpt-inner-th=~a" bpt-bad-aa bpt-inner-th))

  ;; T3g: Non-outranging (<= 8.5t), fighter Liberator / unsieged Tank / 0-DPS Viper, already <= 6.0t, & chasm guards!
  (define non-outranging-enemies
    (list (mk-u 701 'roach 108.5 100.0 #:hp 145.0)
          (mk-u 702 'marauder 108.5 100.0 #:hp 125.0)
          (mk-u 703 'siege-tank 109.5 100.0 #:hp 175.0 #:sieged #f)
          (mk-u 704 'liberator 109.5 100.0 #:hp 180.0 #:flying #t #:sieged #f)
          (mk-u 705 'viper 109.5 100.0 #:hp 150.0 #:flying #t)
          (mk-u 706 'tempest 105.5 100.0 #:hp 200.0 #:shield 100.0 #:flying #t))) ;; 5.5t <= 6.0t already in range!
  (define any-false-positive-blink?
    (for/or ([eu (in-list non-outranging-enemies)])
      (compute-stalker-outranged-siege-blink-pt
       st-base st-pack (list eu)
       #:blink-researched? #t #:blink-on-cooldown? #f #:committing? #t #:owned-th-pts p-ths)))
  (define chasm-blocked-blink
    (compute-stalker-outranged-siege-blink-pt
     st-base st-pack enemy-2-tempests
     #:blink-researched? #t #:blink-on-cooldown? #f #:committing? #t #:owned-th-pts p-ths
     #:pathable? (lambda (_x _y) #f)))
  (check-test "T3g: NEGATIVE GUARDS -- <=8.5t units, unsieged Tank, fighter Liberator, Viper, <=6.0t Tempest & unpathable chasm all return #f"
              (and (not any-false-positive-blink?)
                   (not chasm-blocked-blink))
              (format "false-pos=~a chasm=~a" any-false-positive-blink? chasm-blocked-blink)))

(printf "\n=== L96 Slice A Summary: ~a PASS, ~a FAIL ===\n" pass-cnt fail-cnt)
(when (> fail-cnt 0)
  (exit 1))
