#lang racket/base

;; =============================================================================
;; `tests/squad-abilities-test.rkt`
;; Wave 63 Lane W63-P1-4 Unit Verification Suite for `lib/tactics/squad-abilities.rkt`
;; (Unconditional >= 358f Widow Mine dwell enforcement across all tactical states
;;  & narrow emergency survival unburrow exception)
;; =============================================================================

(require rackunit
         rackunit/text-ui
         racket/list
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/tactics/order-ledger.rkt"
         "../lib/tactics/unit-mode-micro.rkt"
         "../lib/tactics/squad-abilities.rkt")

(define (mk-wm-unit id sym x y
                    #:hp [hp 90.0]
                    #:max-hp [max-hp 90.0]
                    #:cd [cd 0.0]
                    #:cloak [cloak 0]
                    #:burrowed? [burrowed? #f])
  (hasheq 'id id
          'tag id
          'type sym
          'unit-type sym
          'x (exact->inexact x)
          'y (exact->inexact y)
          'z 8.0
          'hp (exact->inexact hp)
          'health (exact->inexact hp)
          'max-hp (exact->inexact max-hp)
          'health-max (exact->inexact max-hp)
          'shield 0.0
          'max-shields 0.0
          'energy 0.0
          'weapon-cooldown (exact->inexact cd)
          'cloak cloak
          'burrowed burrowed?
          'is-burrowed burrowed?))

(define (batches-have-wm-unburrow? batches uid)
  (not (not (findf (lambda (b)
                     (and (eq? (tactical-command-batch-ability-sym b) 'widow-mine-unburrow)
                          (memv uid (tactical-command-batch-unit-tags b))))
                   batches))))

(define squad-abilities-tests
  (test-suite
   "Wave 63 Lane W63-P1-4: Squad Abilities Widow Mine >= 358f Dwell Enforcement"

   (test-case "Constants and predicate unit checks for 358f dwell and <25% HP reloading emergency escape"
     (check-equal? WIDOW-MINE-DWELL-MIN-FRAMES 358)
     (check-equal? WIDOW-MINE-EMERGENCY-UNBURROW-HP-FRAC 0.25)
     (define mht (make-hasheqv))
     (define sht (make-hasheqv))
     (hash-set! mht 90001 5000)
     (check-false (widow-mine-358f-dwell-ok? mht sht 90001 5120)
                  "120f dwell must return #f")
     (check-false (widow-mine-358f-dwell-ok? mht sht 90001 5357)
                  "357f dwell must return #f")
     (check-true (widow-mine-358f-dwell-ok? mht sht 90001 5358)
                 "358f dwell must return #t")
     ;; Emergency survival predicate checks
     (define wm-loaded-low (mk-wm-unit 90002 'widow-mine-burrowed 60.0 60.0 #:hp 15.0 #:max-hp 90.0 #:cd 0.0 #:burrowed? #t))
     (define wm-reload-full (mk-wm-unit 90003 'widow-mine-burrowed 60.0 60.0 #:hp 90.0 #:max-hp 90.0 #:cd 25.0 #:burrowed? #t))
     (define wm-reload-26pct (mk-wm-unit 90004 'widow-mine-burrowed 60.0 60.0 #:hp 24.0 #:max-hp 90.0 #:cd 25.0 #:burrowed? #t))
     (define wm-reload-20pct (mk-wm-unit 90005 'widow-mine-burrowed 60.0 60.0 #:hp 18.0 #:max-hp 90.0 #:cd 25.0 #:burrowed? #t))
     (define wm-reload-det-full (mk-wm-unit 90006 'widow-mine-burrowed 60.0 60.0 #:hp 90.0 #:max-hp 90.0 #:cd 25.0 #:cloak 2 #:burrowed? #t))
     (define wm-reload-det-dmg (mk-wm-unit 90007 'widow-mine-burrowed 60.0 60.0 #:hp 55.0 #:max-hp 90.0 #:cd 25.0 #:cloak 2 #:burrowed? #t))
     (check-false (widow-mine-emergency-survival-unburrow? wm-loaded-low #f 60.0 60.0)
                  "Loaded mine (<25% HP, cd=0) must NOT qualify for emergency early unburrow")
     (check-false (widow-mine-emergency-survival-unburrow? wm-reload-full #f 60.0 60.0)
                  "Reloading full-HP undetected mine must NOT qualify for emergency early unburrow")
     (check-false (widow-mine-emergency-survival-unburrow? wm-reload-26pct #f 60.0 60.0)
                  "Reloading undetected mine at >=25% HP (24/90 = 26.7%) must NOT qualify")
     (check-true (widow-mine-emergency-survival-unburrow? wm-reload-20pct #f 60.0 60.0)
                 "Reloading mine at <25% HP (18/90 = 20.0%) MUST qualify for emergency escape")
     (check-false (widow-mine-emergency-survival-unburrow? wm-reload-det-full #f 60.0 60.0)
                  "Detected reloading mine at full HP (not taking damage) must NOT qualify")
     (check-true (widow-mine-emergency-survival-unburrow? wm-reload-det-dmg #f 60.0 60.0)
                 "Detected + damaged reloading mine MUST qualify for emergency escape"))

   (test-case "Non-retreating (and retreating) Widow Mine at 120f/350f dwell is blocked off-screen across ALL tactical states, unburrows at >=358f"
     (define vg-mars
       (for/list ([i (in-range 6)])
         (mk-wm-unit (+ 201001 i) 'marine (+ 96.0 (* 0.4 i)) 80.0 #:hp 45.0 #:max-hp 45.0)))
     (define wm-rear (mk-wm-unit 201104 'widow-mine-burrowed 60.0 80.0 #:hp 90.0 #:max-hp 90.0 #:cd 0.0 #:burrowed? #t))
     (define all-us (cons wm-rear vg-mars))
     (define all-tags (map (lambda (u) (hash-ref u 'id)) all-us))
     (define base-bud (make-default-fairplay-tactical-budget
                       #:frame 5120 #:cam-x 96.0 #:cam-y 80.0 #:viewport-w 24.0 #:viewport-h 18.0
                       #:camera-fixated? #t #:max-onscreen-batches 2 #:max-offscreen-batches 4))
     ;; Every tactical state (attack, defend, push, stage, commit, rally, reposition, retreat) must block at 120f & 350f dwell!
     (for ([st-sym (in-list '(attack defend push stage commit rally reposition retreat))])
       (define st (make-squad-ability-state))
       (hash-set! (squad-ability-state-mode-last-frame-ht st) 201104 5000)
       (define sv (squad-view 'main-army st-sym all-tags #f 90.0 80.0 24.0 #f))
       (for ([f (in-list '(5120 5350))])
         (define-values (bs _aw)
           (step-squad-abilities! st
                                  (build-frame-perception f all-us '() '() '() #:race 'Terran)
                                  sv
                                  (struct-copy fairplay-tactical-budget base-bud [frame f])
                                  (make-order-ledger)
                                  #:push-target-xy '(140.0 . 80.0)
                                  #:max-batches 2
                                  #:max-offscreen-batches 4))
         (check-false (batches-have-wm-unburrow? bs 201104)
                      (format "State ~a at dwell ~af (<358f) must block off-screen Widow Mine unburrow"
                              st-sym (- f 5000)))))
     ;; At f=5358 (exact 358f dwell, >20t behind vanguard, 0 enemies within 20t) in non-retreating 'commit state: unburrows cleanly!
     (define st-ok (make-squad-ability-state))
     (hash-set! (squad-ability-state-mode-last-frame-ht st-ok) 201104 5000)
     (define-values (bs-358 _aw358)
       (step-squad-abilities! st-ok
                              (build-frame-perception 5358 all-us '() '() '() #:race 'Terran)
                              (squad-view 'main-army 'commit all-tags #f 90.0 80.0 24.0 #f)
                              (struct-copy fairplay-tactical-budget base-bud [frame 5358])
                              (make-order-ledger)
                              #:push-target-xy '(140.0 . 80.0)
                              #:max-batches 2
                              #:max-offscreen-batches 4))
     (check-true (batches-have-wm-unburrow? bs-358 201104)
                 "Non-retreating Widow Mine at exact 358f dwell (>20t behind vanguard, clear) must unburrow cleanly"))

   (test-case "Off-screen Pass 0d: Reloading healthy mine blocked at 120f dwell, while <25% HP reloading mine escapes immediately"
     (define vg-mars
       (for/list ([i (in-range 6)])
         (mk-wm-unit (+ 202001 i) 'marine (+ 96.0 (* 0.4 i)) 80.0 #:hp 45.0 #:max-hp 45.0)))
     (define base-bud (make-default-fairplay-tactical-budget
                       #:frame 6120 #:cam-x 96.0 #:cam-y 80.0 #:viewport-w 24.0 #:viewport-h 18.0
                       #:camera-fixated? #t #:max-onscreen-batches 2 #:max-offscreen-batches 4))
     ;; (a) Reloading healthy mine (90/90 HP, cd=25.0) at 120f dwell: blocked off-screen!
     (define wm-rel-healthy (mk-wm-unit 202101 'widow-mine-burrowed 60.0 80.0 #:hp 90.0 #:max-hp 90.0 #:cd 25.0 #:burrowed? #t))
     (define us-a (cons wm-rel-healthy vg-mars))
     (define st-a (make-squad-ability-state))
     (hash-set! (squad-ability-state-mode-last-frame-ht st-a) 202101 6000)
     (define-values (bs-a _aa)
       (step-squad-abilities! st-a
                              (build-frame-perception 6120 us-a '() '() '() #:race 'Terran)
                              (squad-view 'main-army 'commit (map (lambda (u) (hash-ref u 'id)) us-a) #f 90.0 80.0 24.0 #f)
                              base-bud (make-order-ledger)
                              #:push-target-xy '(140.0 . 80.0) #:max-batches 2 #:max-offscreen-batches 4))
     (check-false (batches-have-wm-unburrow? bs-a 202101)
                  "Healthy reloading mine at 120f dwell must NOT unburrow off-screen before 358f")
     ;; (b) Loaded dying mine (18/90 HP < 25%, cd=0.0) at 120f dwell: still blocked (weapon loaded)!
     (define wm-loaded-dying (mk-wm-unit 202102 'widow-mine-burrowed 60.0 80.0 #:hp 18.0 #:max-hp 90.0 #:cd 0.0 #:burrowed? #t))
     (define us-b (cons wm-loaded-dying vg-mars))
     (define st-b (make-squad-ability-state))
     (hash-set! (squad-ability-state-mode-last-frame-ht st-b) 202102 6000)
     (define-values (bs-b _ab)
       (step-squad-abilities! st-b
                              (build-frame-perception 6120 us-b '() '() '() #:race 'Terran)
                              (squad-view 'main-army 'commit (map (lambda (u) (hash-ref u 'id)) us-b) #f 90.0 80.0 24.0 #f)
                              base-bud (make-order-ledger)
                              #:push-target-xy '(140.0 . 80.0) #:max-batches 2 #:max-offscreen-batches 4))
     (check-false (batches-have-wm-unburrow? bs-b 202102)
                  "Loaded mine (<25% HP, cd=0) at 120f dwell must stay burrowed to fire Sentinel Missile")
     ;; (c) Emergency <25% HP reloading mine (18/90 HP, cd=25.0) at 120f dwell even with enemy nearby: escapes!
     (define wm-rel-dying (mk-wm-unit 202103 'widow-mine-burrowed 60.0 80.0 #:hp 18.0 #:max-hp 90.0 #:cd 25.0 #:burrowed? #t))
     (define e-near (list (mk-wm-unit 202901 'stalker 67.0 80.0 #:hp 80.0 #:max-hp 80.0)))
     (define us-c (cons wm-rel-dying vg-mars))
     (define st-c (make-squad-ability-state))
     (hash-set! (squad-ability-state-mode-last-frame-ht st-c) 202103 6000)
     (define-values (bs-c _ac)
       (step-squad-abilities! st-c
                              (build-frame-perception 6120 us-c '() e-near '() #:race 'Terran)
                              (squad-view 'main-army 'commit (map (lambda (u) (hash-ref u 'id)) us-c) #f 90.0 80.0 24.0 #f)
                              base-bud (make-order-ledger)
                              #:push-target-xy '(140.0 . 80.0) #:max-batches 2 #:max-offscreen-batches 4))
     (check-true (batches-have-wm-unburrow? bs-c 202103)
                 "Emergency <25% HP reloading Widow Mine at 120f dwell must unburrow to escape"))

   (test-case "On-screen Pass B: Loaded mine blocked at 120f dwell (via mode-ht, switch-ht, or tracker), emergency <25% HP reloading mine escapes"
     (define far-bio
       (list (mk-wm-unit 203010 'marine 82.0 60.0 #:hp 45.0 #:max-hp 45.0)
             (mk-wm-unit 203011 'marine 82.5 60.0 #:hp 45.0 #:max-hp 45.0)))
     (define wm-on (mk-wm-unit 203101 'widow-mine-burrowed 60.0 60.0 #:hp 90.0 #:max-hp 90.0 #:cd 0.0 #:burrowed? #t))
     (define bud-on (make-default-fairplay-tactical-budget
                     #:frame 7120 #:cam-x 60.0 #:cam-y 60.0 #:viewport-w 24.0 #:viewport-h 18.0
                     #:camera-fixated? #t #:focused-squad-id 'main-army #:max-onscreen-batches 3))
     ;; Stamped ONLY in switch-ht at f=7000 -> at f=7120 (120f < 358f) must STILL be blocked!
     (define st-sw (make-squad-ability-state))
     (hash-set! (squad-ability-state-mode-switch-last-frame-ht st-sw) 203101 7000)
     (define-values (bs-sw _asw)
       (step-squad-abilities! st-sw
                              (build-frame-perception 7120 (cons wm-on far-bio) '() '() '() #:race 'Terran)
                              (squad-view 'main-army 'commit '(203101 203010 203011) #f 60.0 60.0 12.0 #f)
                              bud-on (make-order-ledger)))
     (check-false (batches-have-wm-unburrow? bs-sw 203101)
                  "On-screen loaded mine at 120f dwell in switch-ht must be blocked from unburrowing")
     ;; At f=7358 (358f dwell, 0 enemies, army 22t away): unburrows cleanly!
     (define-values (bs-sw-ok _aswok)
       (step-squad-abilities! st-sw
                              (build-frame-perception 7358 (cons wm-on far-bio) '() '() '() #:race 'Terran)
                              (squad-view 'main-army 'commit '(203101 203010 203011) #f 60.0 60.0 12.0 #f)
                              (struct-copy fairplay-tactical-budget bud-on [frame 7358])
                              (make-order-ledger)))
     (check-true (batches-have-wm-unburrow? bs-sw-ok 203101)
                 "On-screen loaded mine at 358f dwell with army far and 0 enemies must unburrow cleanly")
     ;; On-screen <25% HP reloading mine with close enemy (8t <= 12t, undetected) escapes immediately!
     (define wm-emg (mk-wm-unit 203102 'widow-mine-burrowed 60.0 60.0 #:hp 18.0 #:max-hp 90.0 #:cd 25.0 #:burrowed? #t))
     (define e-8t (list (mk-wm-unit 203901 'stalker 68.0 60.0 #:hp 80.0 #:max-hp 80.0)))
     (define st-emg (make-squad-ability-state))
     (hash-set! (squad-ability-state-mode-last-frame-ht st-emg) 203102 7000)
     (define-values (bs-emg _aemg)
       (step-squad-abilities! st-emg
                              (build-frame-perception 7120 (cons wm-emg far-bio) '() e-8t '() #:race 'Terran)
                              (squad-view 'main-army 'commit '(203102 203010 203011) #f 60.0 60.0 12.0 #f)
                              bud-on (make-order-ledger)))
     (check-true (batches-have-wm-unburrow? bs-emg 203102)
                 "On-screen <25% HP reloading Widow Mine at 120f dwell must unburrow for emergency survival"))))

(define fails (run-tests squad-abilities-tests))
(when (> fails 0)
  (exit 1))
(printf "[SQUAD_ABILITIES_TESTS] ALL PASSED\n")
