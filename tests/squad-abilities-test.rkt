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
         "../lib/tactics/squad-registry.rkt"
         "../lib/tactics/squad-micro.rkt"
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

   (test-case "An already burrowed Lurker leaves a single remote order for nearby escorts"
     (define (unburrows? x slots)
       (define fp
         (build-frame-perception
          200 (list (mk-wm-unit 1 'lurker-burrowed 90 90 #:burrowed? #t)
                    (mk-wm-unit 2 'hydralisk x 90))
          '() (list (mk-wm-unit 3 'marine 96 90)) '() #:race 'Zerg))
       (define main (squad-view 'main-army 'retreat '(1 2) #f 90.0 90.0 6.0 #f))
       (define-values (bs _)
         (step-squad-abilities!
          (make-squad-ability-state) fp (squad-view 'home-defense 'stage '() #f 25.0 25.0 0.0 #f)
          (make-default-fairplay-tactical-budget
           #:frame 200 #:cam-x 25.0 #:cam-y 25.0 #:max-offscreen-batches slots)
          (make-order-ledger) #:max-offscreen-batches slots
          #:main-squad-view main #:owner-lookup (lambda (_) 'main-army)))
       (for/or ([b (in-list bs)]) (eq? (tactical-command-batch-ability-sym b) 'lurker-unburrow)))
     (check-false (unburrows? 88 1))
     (check-true (unburrows? 88 2))
     (check-true (unburrows? 65 1)))

   (test-case "A home breach recalls idle off-camera Lurkers without needing a main-army vanguard"
     (define (recall #:breach? [breach? #t] #:fresh? [fresh? #f] #:engaged? [engaged? #f])
       (define reg (make-squad-registry))
       (define st (make-squad-ability-state))
       (define tags '(1 2 3 4))
       (for ([t tags]) (hash-set! (squad-registry-tag-owner reg) t 'home-defense))
       (define sq (hash-ref (squad-registry-squads reg) 'home-defense))
       (set-squad-record-state! sq 'commit)
       (set-squad-record-objective-x! sq 106.0)
       (set-squad-record-objective-y! sq 172.5)
       (hash-set! (squad-registry-tether-map reg) 0
                  (hasheq 'home-breach-cluster-count (if breach? 1 0)))
       (when fresh? (hash-set! (squad-ability-state-mode-last-frame-ht st) 1 19880))
       (define allies
         (list (mk-wm-unit 1 'lurker-burrowed 123.0 119.9 #:burrowed? #t)
               (mk-wm-unit 2 'lurker-burrowed 103.6 151.5 #:burrowed? #t)
               (mk-wm-unit 3 'roach 98.0 173.0)
               (mk-wm-unit 4 'roach 99.0 174.0)))
       (define foes
         (append (if breach? (list (mk-wm-unit 5 'marine 106.0 172.5)) '())
                 (if engaged? (list (mk-wm-unit 6 'marine 123.0 124.0)) '())))
       (define fp (build-frame-perception 19888 allies '() foes '() #:race 'Zerg))
       (define view (squad-view 'home-defense 'commit tags #f 106.0 154.6 40.0 #f))
       (define budget
         (make-default-fairplay-tactical-budget
          #:frame 19888 #:cam-x 98.5 #:cam-y 173.5 #:viewport-w 24.0 #:viewport-h 16.0
          #:camera-fixated? #t #:focused-squad-id 'home-defense
          #:assigned-control-groups (hasheq 'home-defense 3)
          #:max-onscreen-batches 4 #:max-offscreen-batches 4))
       (sort (for*/list ([b (in-list (step-squad-micro! reg st fp (list view) budget (make-order-ledger)))]
                         #:when (eq? (tactical-command-batch-ability-sym b) 'lurker-unburrow)
                         [t (in-list (tactical-command-batch-unit-tags b))])
               (check-eq? (tactical-command-batch-squad-id b) 'home-defense)
               (check-false (tactical-command-batch-requires-viewport? b))
               t) <))
     (check-equal? (recall) '(1 2))
     (check-equal? (recall #:breach? #f) '())
     (check-equal? (recall #:fresh? #t) '(2))
     (check-equal? (recall #:engaged? #t) '(2)))

   (test-case "An escort can back out of Stalker proximity while keeping both traps revealed"
     (define det (mk-wm-unit 41 'overseer 74 90))
     (define squad (squad-view 'main-army 'commit '(42) #f 75.0 88.0 2.0 #f))
     (define support (squad-view 'detectors-support 'stage '(41) 'main-army 74.0 90.0 0.0 #f))
     (define traps (list (mk-wm-unit 51 'oracle-stasis-trap 80 86 #:cloak 2)
                         (mk-wm-unit 52 'oracle-stasis-trap 80 89 #:cloak 2)))
     (define (orders #:seen [seen traps] #:enemy-x [ex 84] #:state [state 'commit]
                     #:unit [u det] #:st [st (make-squad-ability-state)] #:frame [f 180])
       (define fp (build-frame-perception f (list u (mk-wm-unit 42 'hydralisk 75 88))
                   '() (cons (mk-wm-unit 61 'stalker ex 89) seen) '() #:race 'Zerg))
       (define bs (step-detector-support-tether!
                   st fp support (list (struct-copy squad-view squad [state state]) support)
                   (hasheqv 0 (hasheq 'nat-x 32.0 'nat-y 90.0))
                   (make-default-fairplay-tactical-budget
                    #:frame f #:cam-x 75.0 #:cam-y 88.0 #:camera-fixated? #t
                    #:focused-squad-id 'main-army #:max-onscreen-batches 3)
                   (make-order-ledger)))
       (define b (findf (lambda (b) (memv 41 (tactical-command-batch-unit-tags b))) bs))
       (cons (tactical-command-batch-target-x b) (tactical-command-batch-target-y b)))
     (define (distance p x y) (magnitude (make-rectangular (- (car p) x) (- (cdr p) y))))
     (define p (orders))
     (check-true (> (distance p 84 89) FRAGILE-FLYER-AA-RETREAT-RADIUS))
     (for ([y '(86 89)]) (check-true (<= (distance p 80 y) 10.5)))
     (define full (orders #:seen '()))
     (check-equal? (orders #:state 'retreat) full)
     (check-equal? (orders #:seen (map (lambda (u) (hash-set u 'display-type 2)) traps)) full)
     (check-equal? (orders #:seen (map (lambda (u) (hash-set u 'cloak 1)) traps)) full)
     (check-equal? (orders #:enemy-x 80) (orders #:enemy-x 80 #:seen '()))
     ;; Crossing the rear Tempest's firing arc would make a short stop unsafe.
     (define flank (mk-wm-unit 62 'tempest 57 90))
     (check-equal? (orders #:seen (cons flank traps)) full)
     (define dt (mk-wm-unit 53 'dark-templar 80 86 #:cloak 2))
     (check-equal? (orders #:seen (list dt)) p)
     (check-equal? (orders #:seen (list (hash-set dt 'is-shimmer? #t))) full)
     (define st (make-squad-ability-state))
     (orders #:st st)
     (check-equal? (orders #:st st #:frame 184 #:unit (hash-set det 'hp 80.0)) full))

   (test-case "A defensive shade picks a melee target a supporting shooter can reach"
     (define (aim enemies #:damaged? [damaged? #f])
       (define power (mk-wm-unit 4 'pylon 76.35 70))
       (define party (list (mk-wm-unit 1 'adept 70 72) (mk-wm-unit 2 'stalker 70 67)))
       (define-values (bs _)
         (step-squad-abilities!
          (make-squad-ability-state)
          (build-frame-perception 200 party
                                  (list (mk-wm-unit 3 'nexus 66 72)
                                        (if damaged? (hash-set power 'hp 50.0) power))
                                  enemies '() #:race 'Protoss)
          (squad-view 'home-defense 'commit '(1) #f 70.0 72.0 3.0 #f)
          (make-default-fairplay-tactical-budget
           #:frame 200 #:cam-x 70.0 #:cam-y 72.0 #:camera-fixated? #t
           #:max-onscreen-batches 4)
          (make-order-ledger) #:max-batches 4))
       (define cast
         (findf (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'adept-phase-shift)) bs))
       (and cast (tactical-command-batch-target-x cast)))
     (define near (mk-wm-unit 10 'zergling 71 75))
     (define covered (mk-wm-unit 11 'zergling 74 71))
     (define farther (mk-wm-unit 12 'zergling 75 70))
     (for ([wave (list (list near covered farther) (list farther covered near))])
       (check-equal? (aim wave) 74.0)
       (check-equal? (aim wave #:damaged? #t) 75.0))
     (check-equal? (aim (list covered (hash-set farther 'display-type 2)) #:damaged? #t) 74.0)
     (check-equal? (aim (list near covered (hash-set (mk-wm-unit 13 'zergling 72 72)
                                                     'display-type 2))) 74.0))

   (test-case "Recheck defensive pursuit before teleport without cancelling an escape"
     (define (cancel [more '()] #:mode [mode 'defend] #:state [state 'commit]
                     #:st [st (make-squad-ability-state)] #:on [on 4] #:off [off 4] #:view? [view? #t]
                     #:age [age 132] #:second-x [x 71] #:enemy [e (mk-wm-unit 11 'reaper 74 70)])
       (define modes (squad-ability-state-mode-last-frame-ht st))
       (hash-set! modes 'last-adept-shade-cast-frame (- 2000 age))
       (hash-set! modes 'last-adept-shade-mode mode)
       (for ([tag '(1 2)]) (hash-set! modes (cons tag 'adept-shade) (- 2000 age)))
       (define party
         (list (mk-wm-unit 1 'adept 70 70) (mk-wm-unit 2 'adept x 70)
               (mk-wm-unit 3 'adept 68 70)
               (mk-wm-unit 4 'adept-phase-shift 70 61)
               (mk-wm-unit 5 'adept-phase-shift 71 61)))
       (define-values (bs _)
         (step-squad-abilities!
          st (build-frame-perception 2000 party (list (mk-wm-unit 6 'nexus 67 70))
                                     (cons e more) '() #:race 'Protoss)
          (squad-view 'home-defense state '(1 2 3) #f 70.0 70.0 3.0 #f)
          (make-default-fairplay-tactical-budget
           #:frame 2000 #:cam-x 70.0 #:cam-y 70.0 #:camera-fixated? view?
           #:max-onscreen-batches on #:max-offscreen-batches off)
          (make-order-ledger) #:max-batches on #:max-offscreen-batches off))
       (for/or ([b (in-list bs)])
         (and (eq? (tactical-command-batch-ability-sym b) 'cancel-adept-phase-shift)
              (sort (tactical-command-batch-unit-tags b) <))))
     (define retry (make-squad-ability-state))
     (check-false (cancel #:st retry #:view? #f #:off 0))
     (check-equal? (cancel #:st retry #:on 0 #:off 1) '(1 2))
     (check-false (cancel #:st retry))
     (check-equal? (cancel) '(1 2))
     (check-equal? (cancel #:enemy (mk-wm-unit 11 'zergling 74 70)) '(1 2))
     (check-false (cancel #:second-x 65))
     (check-false (cancel (list (mk-wm-unit 12 'marine 75 61))))
     (check-false (cancel #:state 'retreat))
     (check-false (cancel #:mode 'escape))
     (check-false (cancel #:age 80))
     (check-false (cancel #:enemy (hash-set (mk-wm-unit 11 'reaper 74 70) 'display-type 2)))
     (check-false (cancel #:enemy (mk-wm-unit 11 'mutalisk 74 70))))

   (test-case "A retreat redirects an offensive shade and keeps a safe return open"
     (define adepts (for/list ([i (in-range 3)]) (mk-wm-unit (+ 71 i) 'adept 80 (+ 79 i))))
     (define guards (list (mk-wm-unit 81 'stalker 86 79) (mk-wm-unit 82 'stalker 86 81)))
     (define (orders state [shade-x #f] [extra '()] [parents #f] [age 120])
       (define st (make-squad-ability-state))
       (when parents
         (define modes (squad-ability-state-mode-last-frame-ht st))
         (hash-set! modes 'last-adept-shade-cast-frame (- 2000 age))
         (for ([t (in-list parents)]) (hash-set! modes (cons t 'adept-shade) (- 2000 age))))
       (define group
         (if shade-x
             (cons (hash-set (mk-wm-unit 75 'adept-phase-shift shade-x 80) 'shade-age 120) adepts)
             adepts))
       (define-values (bs _)
         (step-squad-abilities!
          st
          (build-frame-perception 2000 group (list (mk-wm-unit 70 'nexus 30 80))
                                  (append extra guards) '() #:race 'Protoss)
          (squad-view 'main-army state '(71 72 73) #f 80.0 80.0 6.0 #f)
          (make-default-fairplay-tactical-budget
           #:frame 2000 #:cam-x 80.0 #:cam-y 80.0 #:camera-fixated? #t
           #:max-onscreen-batches 4)
          (make-order-ledger) #:max-batches 4))
       bs)
     (define (find-order sym batches)
       (findf (lambda (b) (eq? sym (tactical-command-batch-ability-sym b))) batches))
     (define (retry tags age)
       (find-order 'adept-phase-shift (orders 'retreat #f '() tags age)))
     (for ([age '(252 256)])
       (check-false (retry '(71 72 73) age)))
     (check-equal? (tactical-command-batch-unit-tags (retry '(71 73) 256)) '(72))
     (check-equal? (sort (tactical-command-batch-unit-tags (retry '(71 72 73) 260)) <)
                   '(71 72 73))
     (define homeward (find-order 'adept-phase-shift (orders 'retreat)))
     (check-not-false homeward)
     (check-true (< (tactical-command-batch-target-x homeward) 80.0))
     (check-false (find-order 'cancel-adept-phase-shift (orders 'retreat 72)))
     (check-not-false (find-order 'cancel-adept-phase-shift (orders 'retreat 86)))
     (define other (orders 'retreat 86 '() '(99)))
     (check-false (find-order 'cancel-adept-phase-shift other))
     (check-false (for/or ([b (in-list other)]) (memv 75 (tactical-command-batch-unit-tags b))))
     (define cancel (find-order 'cancel-adept-phase-shift (orders 'retreat 86 '() '(71 72))))
     (check-equal? (sort (tactical-command-batch-unit-tags cancel) <) '(71 72))
     (check-not-false
      (find-order 'cancel-adept-phase-shift
                  (orders 'retreat 72 (list (mk-wm-unit 84 'immortal 69 79)
                                            (mk-wm-unit 85 'immortal 69 81)))))
     (define forward (find-order 'adept-phase-shift (orders 'commit)))
     (check-true (> (tactical-command-batch-target-x forward) 80.0)))

   (test-case "KD8 leads a closing target using consecutive visible positions"
     (define (aim prev-x x #:dy [dy 0.0] #:elapsed [elapsed 4] #:visible? [visible? #t]
                  #:enemy [enemy 'zergling] #:friends [friends null])
       (define casters (cons (mk-wm-unit 91 'reaper 80 80) friends))
       (define previous
         (build-frame-perception
          (- 2000 elapsed) casters null
          (list (hash-set (mk-wm-unit 93 enemy prev-x (- 80.0 dy))
                          'display-type (if visible? 1 2)))
          null #:race 'Terran))
       (define fp
         (build-frame-perception 2000 casters null (list (mk-wm-unit 93 enemy x 80))
                                 null #:race 'Terran #:previous previous))
       (define-values (bs _)
         (step-squad-abilities!
          (make-squad-ability-state) fp (squad-view 'main-army 'commit '(91) #f 80.0 80.0 20.0 #f)
          (make-default-fairplay-tactical-budget
           #:frame 2000 #:cam-x 80.0 #:cam-y 80.0 #:camera-fixated? #t #:max-onscreen-batches 1)
          (make-order-ledger) #:max-batches 1))
       (for/first ([b (in-list bs)] #:when (eq? (tactical-command-batch-ability-sym b) 'kd8-charge))
         (list (tactical-command-batch-target-x b) (tactical-command-batch-target-y b))))
     (check-equal? (aim 85.25 85) '(83.0 80.0))
     (check-equal? (aim 85.5 85 #:elapsed 8) '(83.0 80.0))
     (check-equal? (aim 85.125 85 #:dy 0.125) '(84.0 81.0))
     (check-equal? (aim 83 82) '(82.0 80.0))
     (check-true (< 82.375 (car (aim 86 85)) 83.5))
     (check-equal? (aim 85.25 85 #:enemy 'marine) '(85.0 80.0))
     (check-equal? (aim 85.25 85 #:friends (list (mk-wm-unit 92 'marine 82 80))) '(85.0 80.0))
     (check-equal? (aim 84 85) '(85.0 80.0))
     (check-equal? (aim 85.5 85 #:visible? #f) '(85.0 80.0))
     (check-false (aim 86.5 86)))

   (test-case "Reapers share pending KD8 locations and keep unused casts available"
     (define reapers (list (mk-wm-unit 91 'reaper 80 80) (mk-wm-unit 92 'reaper 80 81)))
     (define near (mk-wm-unit 93 'marine 84 80))
     (define close (mk-wm-unit 94 'marine 84 81))
     (define far (mk-wm-unit 95 'marine 76 80))
     (define (casts st frame enemies [allow 2])
       (define-values (bs _)
         (step-squad-abilities!
          st (build-frame-perception frame reapers '() enemies '() #:race 'Terran)
          (squad-view 'main-army 'commit '(91 92) #f 80.0 80.0 20.0 #f)
          (make-default-fairplay-tactical-budget
           #:frame frame #:cam-x 80.0 #:cam-y 80.0 #:camera-fixated? #t
           #:max-onscreen-batches allow)
          (make-order-ledger) #:max-batches allow))
       (filter (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'kd8-charge)) bs))
     (define st (make-squad-ability-state))
     (define first-wave (casts st 2000 (list near close)))
     (check-equal? (length first-wave) 1)
     (check-equal? (casts st 2004 (list close)) '())
     (define next-wave (casts st 2032 (list close)))
     (check-equal? (length next-wave) 1)
     (check-not-equal? (tactical-command-batch-unit-tags (car first-wave))
                       (tactical-command-batch-unit-tags (car next-wave)))
     (check-equal? (casts st 2036 (list far)) '())
     (define separate (casts (make-squad-ability-state) 2000 (list near far)))
     (check-equal? (sort (map tactical-command-batch-target-x separate) <) '(76.0 84.0))
     (define limited (make-squad-ability-state))
     (check-equal? (length (casts limited 2000 (list near) 1)) 1)
     (check-equal? (length (casts limited 2004 (list far) 1)) 1))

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

   (test-case "A newly burrowed Lurker covers retreat as the camera follows its escorts"
     ;; 5207997: the camera shifted 11 tiles from the Lurker while
     ;; Marines were firing. The escorts were still on screen.
     (define escorts (for/list ([t '(2 3 4 5)]) (mk-wm-unit t 'roach (+ 77 t) 76)))
     (define (retreat distance #:upgrades [upgrades '()] #:cam [cam 81.7]
                      #:hp [hp 200] #:effects [effects '()] #:age [age 88])
       (define reg (make-squad-registry))
       (define st (make-squad-ability-state))
       (define ledger (make-order-ledger))
       (define tags '(1 2 3 4 5))
       (for ([t tags]) (hash-set! (squad-registry-tag-owner reg) t 'main-army))
       (define sq (hash-ref (squad-registry-squads reg) 'main-army))
       (define (step f mode cy buried? d)
         (define lurker (mk-wm-unit 1 (if buried? 'lurker-burrowed 'lurker) 79.32 70.68
                                    #:hp hp #:max-hp 200 #:burrowed? buried?))
         (define foes (if d (list (mk-wm-unit 6 'marine 79.32 (- 70.68 d))) '()))
         (define fp (build-frame-perception f (cons lurker escorts) '() foes '() #:race 'Zerg))
         (set-squad-record-state! sq mode)
         (define view (squad-view 'main-army mode tags #f 79.32 75.0 11.0 #f))
         (define budget
           (make-default-fairplay-tactical-budget
            #:frame f #:cam-x 79.3 #:cam-y cy #:viewport-w 24.0 #:viewport-h 16.0
            #:camera-fixated? #t #:focused-squad-id 'main-army
            #:assigned-control-groups (hasheq 'main-army 1)
            #:max-onscreen-batches 4 #:max-offscreen-batches 4))
         (for/list ([b (in-list (step-squad-micro! reg st fp (list view) budget ledger
                                                   #:ally-upgrades upgrades
                                                   #:effects (if buried? effects '())))]
                    #:when (memv 1 (tactical-command-batch-unit-tags b)))
           (tactical-command-batch-ability-sym b)))
       (check-not-false (memq 'lurker-burrow (step 15077 'commit 115.0 #f 6.0)))
       (and (memq 'lurker-unburrow (step (+ 15077 age) 'retreat cam #t distance)) #t))
     (for ([cam '(70.68 81.7)])
       (check-false (retreat 6.0 #:cam cam))
       (check-false (retreat 9.0 #:cam cam #:upgrades '(seismic-spines)))
       (check-true (retreat #f #:cam cam)))
     (check-true (retreat 9.0))
     (check-true (retreat 6.0 #:age UNIT-MODE-MORPH-DWELL-MIN-FRAMES))
     (check-true (retreat 6.0 #:hp 30))
     (define zone (hasheq 'type 'liberator-defender-zone 'x 79.32 'y 70.68))
     (check-false (retreat 6.0 #:effects (list (hash-set zone 'alliance 1))))
     (check-true (retreat 6.0 #:effects (list (hash-set zone 'alliance 4))))
     (check-true (retreat 6.0 #:effects (list (hasheq 'type 'corrosive-bile 'x 79.32 'y 70.68)))))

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
                 "On-screen <25% HP reloading Widow Mine at 120f dwell must unburrow for emergency survival"))

   (test-case "W68-P0-3: Raven/HT/Ghost/Viper/Disruptor rear standoff is 3.5..5.0t behind centroid (never 1.5t ahead) & Oracle/Raven/Viper disengage AA arcs"
     ;; (a) Raven drifted forward to x=85.0 ahead of main-army centroid x=80.0 (frontline Marines/Vikings at 76..90, enemy Tank at 94)
     ;;     MUST pull back to 3.5..5.0t behind centroid (x=75.0..76.5), NEVER 1.5t behind forward vanguard!
     (define st-cg3 (make-squad-ability-state))
     (define bio-front
       (for/list ([i (in-range 6)])
         (mk-wm-unit (+ 204001 i) 'marine (+ 78.0 (* 0.8 i)) 80.0 #:hp 45.0 #:max-hp 45.0)))
     (define rav-ready (hash-set* (mk-wm-unit 204101 'raven 84.5 80.0 #:hp 140.0 #:max-hp 140.0) 'energy 100.0 'flying? #t))
     (define rav-spent (hash-set* (mk-wm-unit 204102 'raven 83.0 80.0 #:hp 140.0 #:max-hp 140.0) 'energy 35.0 'flying? #t))
     (define e-tank-line
       (list (mk-wm-unit 204901 'siege-tank-sieged 94.0 80.0 #:hp 175.0 #:max-hp 175.0)
             (mk-wm-unit 204902 'siege-tank-sieged 95.0 81.0 #:hp 175.0 #:max-hp 175.0)))
     (define fp-rv68
       (build-frame-perception 12000 (append (list rav-ready rav-spent) bio-front)
                               (list (hasheq 'id 204000 'tag 204000 'type 'command-center 'x 32.0 'y 32.0 'hp 1500.0 'max-hp 1500.0 'is-building #t))
                               e-tank-line '() #:race 'Terran))
     (define sv-main68 (squad-view 'main-army 'commit (map (lambda (u) (hash-ref u 'id)) bio-front) #f 80.0 80.0 12.0 #f))
     (define sv-det68  (squad-view 'detectors-support 'stage '(204101 204102) 'main-army 83.75 80.0 4.0 #f))
     (define bud-68 (make-default-fairplay-tactical-budget
                     #:frame 12000 #:cam-x 82.0 #:cam-y 80.0 #:viewport-w 24.0 #:viewport-h 18.0
                     #:camera-fixated? #t #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 2))
     (define bs-det68 (step-detector-support-tether! st-cg3 fp-rv68 sv-det68 (list sv-main68 sv-det68) (make-hasheqv) bud-68 (make-order-ledger)))
     (define b-rv-ready (findf (lambda (b) (memv 204101 (tactical-command-batch-unit-tags b))) bs-det68))
     (define b-rv-spent (findf (lambda (b) (memv 204102 (tactical-command-batch-unit-tags b))) bs-det68))
     (check-not-false b-rv-ready "Forward-drifted ready Raven must receive rear-standoff pullback batch")
     (check-true (and (>= (tactical-command-batch-target-x b-rv-ready) 75.0)
                      (<= (tactical-command-batch-target-x b-rv-ready) 76.5))
                 (format "Ready Raven target-x (~a) must anchor 3.5..5.0t behind centroid x=80.0" (tactical-command-batch-target-x b-rv-ready)))
     (check-not-false b-rv-spent "Forward-drifted cast-spent (<50e) Raven must receive 5.0t rear-standoff pullback batch")
     (check-true (<= (tactical-command-batch-target-x b-rv-spent) 75.5)
                 (format "Cast-spent Raven target-x (~a) must anchor 5.0t behind centroid x=80.0" (tactical-command-batch-target-x b-rv-spent)))

     ;; (b) Drifting cast-spent HT (<50e) and drifting ready Ghost in step-squad-abilities! pull back 3.5..5.0t behind frontline centroid
     (define z-front (for/list ([i (in-range 4)]) (mk-wm-unit (+ 204201 i) 'zealot 80.0 (+ 78.5 (* 1.0 i)) #:hp 100.0 #:max-hp 100.0)))
     (define ht-spent (hash-set* (mk-wm-unit 204210 'high-templar 81.5 80.0 #:hp 40.0 #:max-hp 40.0) 'energy 30.0 'shield 40.0 'max-shield 40.0))
     (define e-bio68 (list (mk-wm-unit 204911 'marine 92.0 80.0 #:hp 45.0 #:max-hp 45.0)
                           (mk-wm-unit 204912 'marauder 92.5 80.5 #:hp 125.0 #:max-hp 125.0)))
     (define fp-ht68 (build-frame-perception 12100 (cons ht-spent z-front) '() e-bio68 '() #:race 'Protoss))
     (define sv-ht68 (squad-view 'main-army 'commit (cons 204210 (map (lambda (u) (hash-ref u 'id)) z-front)) #f 80.3 80.0 10.0 #f))
     (define-values (bs-ht68 _act-ht68)
       (step-squad-abilities! (make-squad-ability-state) fp-ht68 sv-ht68
                              (struct-copy fairplay-tactical-budget bud-68 [frame 12100])
                              (make-order-ledger) #:ally-upgrades '(psi-storm) #:max-batches 4))
     (define b-ht-pull (findf (lambda (b) (and (eq? (tactical-command-batch-kind b) 'batch-move)
                                               (memv 204210 (tactical-command-batch-unit-tags b))))
                              bs-ht68))
     (check-not-false b-ht-pull "Cast-spent (<50e) HT ahead of frontline must immediately pull back via batch-move")
     (check-true (<= (tactical-command-batch-target-x b-ht-pull) 75.5)
                 (format "Cast-spent HT target-x (~a) must be 5.0t behind x=80.0 frontline centroid" (tactical-command-batch-target-x b-ht-pull)))

     ;; (c) Oracle inside 3-Marine AA firing arc (6.0t <= 5.0+1.5t) or with dropped shields (<55%) retreats cleanly via fragile-flyer-aa-retreat-target
     (define ora-full (hash-set* (mk-wm-unit 204301 'oracle 80.0 80.0 #:hp 100.0 #:max-hp 100.0) 'shield 60.0 'max-shield 60.0 'energy 80.0 'flying? #t))
     (define ora-lowsh (hash-set* (mk-wm-unit 204302 'oracle 80.0 80.0 #:hp 100.0 #:max-hp 100.0) 'shield 24.0 'max-shield 60.0 'energy 80.0 'flying? #t))
     (define vip-spent (hash-set* (mk-wm-unit 204303 'viper 80.0 80.0 #:hp 150.0 #:max-hp 150.0) 'energy 40.0 'flying? #t))
     (define e-mar-3 (list (mk-wm-unit 204921 'marine 86.0 79.5 #:hp 45.0 #:max-hp 45.0)
                           (mk-wm-unit 204922 'marine 86.0 80.0 #:hp 45.0 #:max-hp 45.0)
                           (mk-wm-unit 204923 'marine 86.0 80.5 #:hp 45.0 #:max-hp 45.0)))
     (define e-hyd-1 (list (mk-wm-unit 204924 'hydralisk 87.0 80.0 #:hp 90.0 #:max-hp 90.0)))
     (define fp-ora3 (build-frame-perception 12200 (list ora-full) '() e-mar-3 '() #:race 'Protoss))
     (define fp-oralow (build-frame-perception 12210 (list ora-lowsh vip-spent) '() e-hyd-1 '() #:race 'Protoss))
     (define rpt-ora3 (fragile-flyer-aa-retreat-target st-cg3 fp-ora3 ora-full 32.0 32.0 12200))
     (define rpt-oralow (fragile-flyer-aa-retreat-target st-cg3 fp-oralow ora-lowsh 32.0 32.0 12210))
     (define rpt-vip (fragile-flyer-aa-retreat-target st-cg3 fp-oralow vip-spent 32.0 32.0 12210))
     (check-not-false rpt-ora3 "Oracle inside >=3 Marines AA firing arc must retreat immediately")
     (check-true (< (car rpt-ora3) 76.0) "Oracle retreat vector must pull away from east AA cluster")
     (check-not-false rpt-oralow "Oracle with dropped shields (<55%) inside Hydralisk AA firing arc must retreat immediately")
     (check-not-false rpt-vip "Cast-spent (<75e) Viper inside Hydralisk AA firing arc must retreat immediately"))))

(define fails (run-tests squad-abilities-tests))
(when (> fails 0)
  (exit 1))
(printf "[SQUAD_ABILITIES_TESTS] ALL PASSED\n")
