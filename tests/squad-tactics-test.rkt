#lang racket/base

;; =============================================================================
;; `tests/squad-tactics-test.rkt`
;; Wave 41 Lane 5 (`w41-micro-splash-rush`) Unit & Tactical Verification Suite:
;;   1. Friendly `disruptor-phased` (`733`) self-splash hazard extraction & dodge
;;   2. Sieged Tank melee friendly-fire `unsiege` (`390`) & Nuke-Ghost `+5000` snipe
;;   3. Worker-rush `13.5t` TownHall ramp-bait leash, `12.5t` clamp, & off-screen
;;      `'home-defense` `'batch-attack-pos` (`'attack`, weapons ON) in all states
;;   4. `< 4` cooling capital-artillery (`tempest`/`colossus`/`brood-lord`) `FP-8b`
;;      `4+`-cohort kiting vs `>= 4` hunters & Viking `9.0t` anti-Cannon standoff
;; =============================================================================

(require rackunit
         rackunit/text-ui
         racket/flonum
         racket/list
         racket/math
         "../lib/perception/frame-perception.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         (only-in "../lib/fairplay/selection-batcher.rkt"
                  make-selection-batcher selection-batcher-sync-onscreen-groups!
                  selection-batcher-control-groups-hash)
         "../lib/fairplay/camera-scheduler.rkt"
         "../lib/fairplay/human-attention-controller.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/tactics/combat-sim.rkt"
         "../lib/tactics/squad-registry.rkt"
         "../lib/tactics/squad-abilities.rkt"
         (only-in "../lib/tactics/disruptor-micro.rkt" disruptor-tracker-friendly-cooldown
                  record-disruptor-cooldown! DISRUPTOR-NOVA-COOLDOWN-FRAMES)
         "../lib/tactics/squad-micro.rkt"
         "../lib/tactics/unit-mode-micro.rkt"
         "../lib/tactics/pro-spellcaster-micro.rkt"
         "../lib/tactics/tactics-engine.rkt"
         "../lib/tactics/order-ledger.rkt")

(define (mk-unit id sym x y
                 #:hp [hp #f]
                 #:shield [sh #f]
                 #:energy [en 0.0]
                 #:z [z 8.0]
                 #:cd [cd 0.0]
                 #:flying? [fly? #f]
                 #:order-ab [order-ab 0])
  (define p (lookup-sim-unit-profile sym))
  (define mhp (sim-unit-profile-max-hp p))
  (define msh (sim-unit-profile-max-shield p))
  (define base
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
  (if (> order-ab 0)
      (hash-set* base 'order-ability-id order-ab 'orders (list (hasheq 'ability-id order-ab)))
      base))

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

(define w41-squad-tactics-suite
  (test-suite
   "Wave 41 Squad Micro, Self-Splash Prevention & Worker-Rush Defense Suite"

   (test-case "A mixed defense keeps the two mineral lines separate through the wire"
     (define (run mode)
      (define n (if (eq? mode 'small) 3 8))
      (define remote-x (if (eq? mode 'small) 48.0 36.0))
      (define miners? (eq? mode 'miners))
      (define guards
        (for/list ([i n])
          (mk-unit (+ i 100) (if miners? 'probe 'stalker) (+ remote-x 2.0) (+ 42.0 (* i 0.4)) #:order-ab 23)))
      (define army (for/list ([i n]) (mk-unit (+ i 200) 'stalker 70.0 (+ 42.0 (* i 0.4)) #:order-ab 23)))
      (define allies (append army guards))
      (define tags (map (lambda (u) (hash-ref u 'id)) allies))
      (define halls (list (mk-bldg 1 'nexus 72.0 42.0) (mk-bldg 2 'nexus remote-x 42.0)))
      (define attackers
        (for/list ([i 8] #:unless (and (eq? mode 'clear) (< i 4)))
          (mk-unit (+ 300 i) 'zergling (if (< i 4) (if miners? 39.0 remote-x) 69.0) (+ 42.0 (* i 0.3)))))
      (define fp (build-frame-perception 3100 allies halls attackers '() #:race 'Protoss))
      ;; Only one target is visible at either edge. With neither in view the
      ;; shared control group has only one minimap start, even with spare APM.
      (for* ([x (list (- remote-x 11.0) 83.0 120.0)] [slots '(2 1)] [limited? '(#f #t)])
        (define reg (make-squad-registry))
        (define sq (hash-ref (squad-registry-squads reg) 'home-defense))
        (set-squad-record-state! sq 'regroup)
        (set-squad-record-state-entered-frame! sq 2750)
        (set-squad-record-anchor-x! sq 72.0)
        (set-squad-record-anchor-y! sq 42.0)
        (hash-set! (squad-registry-tether-map reg) 0
                   (hasheq 'base-x 72.0 'base-y 42.0 'nat-x remote-x 'nat-y 42.0
                           'breached-mineral-lines `((72.0 . 42.0) (,remote-x . 42.0))))
        (for ([tag tags]) (hash-set! (squad-registry-tag-owner reg) tag 'home-defense))
        (define sv (squad-view 'home-defense 'regroup tags #f 54.0 43.4 8.0 #f))
        (define budget
          (make-default-fairplay-tactical-budget
           #:frame 3100 #:cam-x x #:cam-y 42.0 #:camera-fixated? #t #:focused-squad-id 'home-defense
           #:max-onscreen-batches 4 #:max-offscreen-batches slots))
        (define commands
          (step-squad-micro! reg (make-squad-ability-state) fp (list sv) budget (make-order-ledger)))
        (check-equal? (length commands) (if (eq? mode 'clear) 1 slots))
        (define ctrl
          (make-human-attention-controller
           #:initial-cam-x x #:initial-cam-y 42.0
           #:profile (if limited? (make-pro-fairplay-profile 'Protoss #:rolling-60s-epm-cap 1)
                         (make-pro-fairplay-profile 'Protoss))))
        (attention-controller-bind-control-group! ctrl 3 tags)
        (define result
          (step-human-attention-controller!
           ctrl fp 3100 (map tactical-batch->intent-cmd commands)
           (list (camera-bid 'home-defense x 42.0 1.24 #t 8))))
        (define wire (fairplay-step-result-wire-unit-commands result))
        (define both? (and (= slots 2) (not limited?) (< x 120.0)))
        (check-equal?
         (sort (for/list ([c wire])
                 (list (fairplay-unit-cmd-target-x c) (fairplay-unit-cmd-unit-tags c)))
               < #:key car)
         (cond
           [(eq? mode 'clear) (list (list 72.0 (sort tags <)))]
           ;; Without two admitted intents, a lone three-unit click has
           ;; no prior batch credit in this fresh controller.
           [(and (eq? mode 'small) (or (= slots 1) (= x 120.0))) '()]
           [else (append (if both? (list (list remote-x (range 100 (+ 100 n)))) '())
                         (list (list 72.0 (range 200 (+ 200 n)))))])
         (format "~a, camera ~a, slots ~a, limited ~a" mode x slots limited?))))
     (for-each run '(miners guards small clear)))

   ;; --------------------------------------------------------------------------
   ;; 1. Friendly Purification Nova (`disruptor-phased`) Self-Splash Dodge
   ;; --------------------------------------------------------------------------
   (test-case "Revisit an idle Disruptor after recharge with a visible ground contact"
     (define st (make-squad-ability-state))
     (define tracker (squad-ability-state-disruptor-tracker st))
     (define dis (mk-unit 7201 'disruptor 78.0 68.0))
     (define target (mk-unit 7202 'lurker-burrowed 85.0 88.0))
     (define camera (cons 78.0 89.0))
     (define (visit frame [enemy target] [caster dis] [breach? #f] [cam camera])
       (define fp (build-frame-perception frame (list caster) '() (if enemy (list enemy) '())
                                          '() #:race 'Protoss))
       (define budget
         (make-default-fairplay-tactical-budget #:frame frame #:cam-x (car cam) #:cam-y (cdr cam)
                                                 #:viewport-w 24.0 #:viewport-h 18.0))
       (define sv (squad-view 'reinforce-staging 'retreat '(7201) #f 78.0 68.0 3.0 #f))
       (findf (lambda (req) (eq? (camera-salience-request-squad-id req) 'stranded-siege))
              (compute-squad-camera-requests fp (list sv) breach?
                                             #:nova-tracker tracker #:camera-budget budget #:cam-xy cam)))
     (define ready (+ 24 DISRUPTOR-NOVA-COOLDOWN-FRAMES 1))
     (check-false (visit 24))
     (record-disruptor-cooldown! tracker 7201 24)
     (check-false (visit (sub1 ready)))
     (check-false (visit ready #f))
     (check-false (visit ready (hash-set target 'display-type 2)))
     (check-false (visit ready (mk-unit 7202 'mutalisk 85.0 88.0 #:flying? #t)))
     (check-false (visit ready (hash-set target 'y 72.0)))
     (check-false (visit ready target (hash-set dis 'orders '(16))))
     (check-false (visit ready target dis #t))
     (define req (visit ready))
     (check-not-false req)
     (check-equal? (list (camera-salience-request-focus-x req) (camera-salience-request-focus-y req))
                   '(81.5 75.5))
     ;; A withheld camera request cannot spend the visit.
     (check-not-false (visit (+ ready 12)))
     (check-false (visit (+ ready 16) target dis #f (cons 81.5 75.5)))
     ;; Once in range, leave the cast to normal combat focus.
     (define close (visit (+ ready 32) (hash-set* target 'x 78.0 'y 80.0)))
     (check-false close)
     (check-false (visit (+ ready DISRUPTOR-NOVA-COOLDOWN-FRAMES))))

   (test-case "A Nova begins cooling on execution, one loop after the decision"
     (define st (make-squad-ability-state))
     (define dis (mk-unit 1201 'disruptor 50.0 50.0))
     (define enemies
       (for/list ([i (in-range 4)])
         (mk-unit (+ 2100 i) 'marine (+ 56.0 (* 0.7 (modulo i 2)))
                  (+ 50.0 (* 0.7 (quotient i 2))))))
     (define (fires? frame)
       (define fp (build-frame-perception frame (list dis) '() enemies '() #:race 'Protoss))
       (define budget
         (make-default-fairplay-tactical-budget
          #:frame frame #:cam-x 54.0 #:cam-y 52.0 #:camera-fixated? #t #:max-onscreen-batches 3))
       (define-values (batches _acted)
         (step-squad-abilities! st fp
                                (squad-view 'main-army 'commit '(1201) #f 50.0 50.0 3.0 #f)
                                budget (make-order-ledger) #:max-batches 3))
       (for/or ([b (in-list batches)])
         (eq? (tactical-command-batch-ability-sym b) 'purification-nova)))
     (define decision 192)
     (define boundary (+ decision DISRUPTOR-NOVA-COOLDOWN-FRAMES))
     (check-true (fires? decision))
     (check-false (fires? boundary))
     (check-equal? (disruptor-tracker-friendly-cooldown
                    (squad-ability-state-disruptor-tracker st) 1201 (add1 boundary)) 0)
     (check-true (fires? (+ boundary 4))))

   (test-case "Disruptor planning accounts for miners outside the squad"
     (define dis (mk-unit 1201 'disruptor 50.0 50.0))
     (define nova (hash-set (mk-unit 1202 'disruptor-phased 56.0 50.0 #:hp 1) 'unit_type 733))
     (define (pack x y)
       (for/list ([i (in-range 4)])
         (mk-unit (+ (if (< x 56) 2100 2200) i) 'marine
                  (+ x (* 0.7 (modulo i 2))) (+ y (* 0.7 (quotient i 2))))))
     (define miners
       (for/list ([i (in-range 8)])
         (mk-unit (+ 3000 i) 'probe (+ 56.0 (* 0.7 (modulo i 4))) (+ 50.0 (* 0.7 (quotient i 4))))))
     (define (orders workers enemies [ball? #f] [cam-x 54.0] [ball-x 56.0])
       (define units (append (list dis) (if ball? (list (hash-set nova 'x ball-x)) '()) workers))
       (define fp (build-frame-perception 8000 units '() enemies '() #:race 'Protoss))
       (define budget
         (make-default-fairplay-tactical-budget
          #:frame 8000 #:cam-x cam-x #:cam-y 52.0 #:camera-fixated? #t #:max-onscreen-batches 3))
       (define st (make-squad-ability-state))
       (define-values (batches _acted)
         (step-squad-abilities! st fp
                                (squad-view 'main-army 'commit '(1201) #f 50.0 50.0 3.0 #f)
                                budget (make-order-ledger) #:max-batches 3))
       ;; Only a cast that survived the final camera and budget checks spends cooldown.
       (unless ball?
         (check-equal?
          (positive? (disruptor-tracker-friendly-cooldown
                      (squad-ability-state-disruptor-tracker st) 1201 8001))
          (for/or ([b (in-list batches)])
            (eq? (tactical-command-batch-ability-sym b) 'purification-nova))))
       (for* ([b (in-list batches)]
              [tag (in-list (tactical-command-batch-unit-tags b))])
         (check-false (<= 3000 tag 3007)))
       (for/list ([b (in-list batches)]
                  #:when (if ball?
                             (member 1202 (tactical-command-batch-unit-tags b))
                             (eq? (tactical-command-batch-ability-sym b) 'purification-nova)))
         (list (tactical-command-batch-target-x b) (tactical-command-batch-target-y b))))
     (define attack (pack 56.7 50.0))
     (define clear (orders '() attack))
     (check-equal? (length clear) 1)
     (check-true (> (caar clear) 55.0))
     (check-equal? (orders miners attack) '())
     ;; Camera clipping can move the intended impact onto a mineral line.
     (define edge-miners (for/list ([w (in-list miners)]) (hash-set w 'x 53.7)))
     (check-equal? (orders '() attack #f 43.5) '((54.0 50.0)))
     (check-equal? (orders edge-miners attack #f 43.5) '())
     (define decoys (for/list ([w (in-list miners)]) (hash-set w 'is-hallucination #t)))
     (check-equal? (orders decoys attack) clear)
     (check-equal? (orders '() attack #t 43.5 50.0) '((54.0 50.0)))
     (check-equal? (orders edge-miners attack #t 43.5 50.0) '())
     (check-equal? (orders edge-miners attack #t 43.5 53.7) '((54.0 50.0)))
     (define redirected (orders miners (append attack (pack 50.0 56.0))))
     (check-equal? (length redirected) 1)
     (check-true (> (cadar redirected) 55.0))
     (define escape (orders miners '() #t))
     (check-equal? (length escape) 1)
     (check-true (< (caar escape) 55.0)))

   (test-case "Late Nova steering checks the reachable blast, even on the first camera visit"
     (define (steer left miners enemies buildings #:continue? [continue? #f])
       (define ball
         (hash-set* (mk-unit 1250 'disruptor-phased 60.0 60.0 #:hp 1 #:order-ab (if continue? 16 0))
                    'unit_type 733 'remaining-frames left
                    'order-target-x (and continue? 60.0) 'order-target-y (and continue? 65.0)))
       (define dis (mk-unit 1251 'disruptor 61.0 66.0))
       (define fp (build-frame-perception 8000 (list* ball dis miners) buildings enemies '() #:race 'Protoss))
       (define budget
         (make-default-fairplay-tactical-budget
          #:frame 8000 #:cam-x 60.0 #:cam-y 60.0 #:camera-fixated? #t #:max-onscreen-batches 3))
       (define-values (bs _)
         (step-squad-abilities! (make-squad-ability-state) fp
                                (squad-view 'main-army 'commit '(1251) #f 60.0 60.0 3.0 #f)
                                budget (make-order-ledger) #:max-batches 3))
       (define b (findf (lambda (b) (member 1250 (tactical-command-batch-unit-tags b))) bs))
       (if continue? (check-false b) (check-not-false b))
       (define dx (if b (- (tactical-command-batch-target-x b) 60.0) 0.0))
       (define dy (if b (- (tactical-command-batch-target-y b) 60.0) 5.0))
       (define f (min 1.0 (/ (* (sub1 left) (/ 5.95 22.4)) (max 0.01 (sqrt (+ (sqr dx) (sqr dy)))))))
       (values (+ 60.0 (* f dx)) (+ 60.0 (* f dy))))
     (define workers
       (cons (mk-unit 3010 'probe 61.2 59.0)
             (for/list ([i (in-range 8)])
               (mk-unit (+ 3000 i) 'probe 57.5 (+ 59.6 (* 0.1 i))))))
     (define enemies
       (for/list ([i (in-range 5)])
         (mk-unit (+ 4000 i) 'hydralisk (+ 57.0 (* 0.3 i)) 56.0)))
     (define-values (x y) (steer 8 workers enemies '()))
     (for ([u workers])
       (check-true (> (d2 x y (hash-ref u 'x) (hash-ref u 'y)) 2.2)))
     ;; A clear existing order needs no new click.
     (define-values (_cx _cy) (steer 8 workers enemies '() #:continue? #t))
     ;; The same escape cannot go straight through a building footprint.
     (define bx (+ x (- x 60.0)))
     (define by (+ y (- y 60.0)))
     (define-values (dx dy) (steer 8 workers enemies (list (mk-bldg 2000 'nexus bx by))))
     (check-true (> (d2 dx dy bx by) 2.9))
     ;; A packed evacuation has no risk-free direction. A nominally empty
     ;; landing inside the Nexus would still strand the Nova among miners.
     (define evacuation
       (append (for/list ([i (in-range 10)])
                 (mk-unit (+ 3200 i) 'probe 60.0 (+ 59.5 (* 0.1 i))))
               (for/list ([i (in-range 9)])
                 (define a (* (+ i 2) (/ pi 6)))
                 (mk-unit (+ 3300 i) 'probe (+ 60.0 (* 2.8 (cos a))) (+ 60.0 (* 2.8 (sin a)))))))
     (define-values (ex ey)
       (steer 12 evacuation (list (mk-unit 4100 'roach 68.0 60.0))
              (list (mk-bldg 2010 'nexus 64.0 60.0))))
     (check-true (> (d2 ex ey 64.0 60.0) 2.9))
     ;; A lone exposed worker does not justify abandoning a profitable hit.
     (define-values (px py)
       (steer 16 (list (mk-unit 3011 'probe 57.6 56.0)) enemies '()))
     (check-true (< (d2 px py 57.6 56.0) 1.5))
     ;; With time to reach the enemy, the blast can clear the mineral line.
     (define-values (ax ay) (steer 40 workers enemies '()))
     (check-true (< (d2 ax ay 57.6 56.0) 1.0)))

   (test-case "Split across a tracked Nova path even when facing is constant or the centers coincide"
     (define troops
       (for/list ([i (in-range 8)])
         (mk-unit (+ 1100 i) 'marine 80.0 (+ 78.25 (* 0.5 i)))))
     (define tags (map (lambda (u) (hash-ref u 'id)) troops))
     (define (observe frame x [prev #f] [id 1150])
       (define nova (and x (hash-set (mk-unit id 'disruptor-phased x 80.0) 'facing 4.71)))
       (build-frame-perception frame troops null (if nova (list nova) null) null
                               #:previous prev #:race 'Terran))
     (define (dodge fp)
       (define reg (make-squad-registry))
       (for ([id tags]) (hash-set! (squad-registry-tag-owner reg) id 'main-army))
       (define sq (hash-ref (squad-registry-squads reg) 'main-army))
       (set-squad-record-state! sq 'commit)
       (set-squad-record-objective-x! sq 110.0)
       (set-squad-record-objective-y! sq 80.0)
       (define sv (squad-view 'main-army 'commit tags #f 80.0 80.0 8.0 #f))
       (define budget
         (make-default-fairplay-tactical-budget #:frame (frame-perception-frame fp)
           #:cam-x 80.0 #:cam-y 80.0 #:focused-squad-id 'main-army
           #:camera-fixated? #t #:max-onscreen-batches 2 #:max-offscreen-batches 0))
       (filter (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'aoe-dodge))
               (step-squad-micro! reg (make-squad-ability-state) fp (list sv) budget (make-order-ledger))))
     (define start (observe 2000 71.0))
     (define incoming (observe 2004 72.0 start))
     ;; A stationary grenade has no flight vector. Only ground units split.
     (define grenade (mk-unit 1150 'kd8-charge 80.0 80.0))
     (define (grenade-orders group)
       (dodge (build-frame-perception 2000 group null (list grenade) null #:race 'Terran)))
     (define splits (grenade-orders troops))
     (check-equal? (sort (append-map tactical-command-batch-unit-tags splits) <) tags)
     (for ([b (in-list splits)])
       (check-true (> (fairplay-dist2d (tactical-command-batch-target-x b)
                                       (tactical-command-batch-target-y b) 80.0 80.0) 2.0)))
     (check-equal? (grenade-orders (for/list ([id tags])
                                    (mk-unit id 'viking 80.0 80.0 #:flying? #t))) null)
     (for ([fp (list incoming (observe 2000 80.0) (observe 2000 80.25))])
       (define moves (dodge fp))
       (check-equal? (length moves) 2)
       (check-equal? (sort (append-map tactical-command-batch-unit-tags moves) <) tags)
       (define ys (map tactical-command-batch-target-y moves))
       (check-true (< (apply min ys) 77.8))
       (check-true (> (apply max ys) 82.2)))
     (for ([fp (list start (observe 2008 71.0 incoming)
                     (observe 2008 72.0 incoming) (observe 2008 72.0 incoming 1151)
                     (observe 2008 #f incoming) (observe 1996 73.0 incoming)
                     (observe 2044 73.0 (observe 2040 72.0 start)))])
       (check-equal? (dodge fp) null)))
   (test-case "An incoming Nova requests the threatened ground group across the camera boundary"
     (define workers
       (for/list ([id (in-range 1 13)]) (mk-unit id 'probe 114.0 139.0)))
     (define soldiers
       (for/list ([id (in-range 21 29)]) (mk-unit id 'marine 75.0 54.0)))
     (define group (append soldiers workers))
     (define (nova x) (mk-unit 100 'disruptor-phased x 139.0))
     (define (snapshot f units balls [previous #f])
       (build-frame-perception f units null balls null #:previous previous))
     (define (requests fp)
       (filter (lambda (r) (eq? (camera-salience-request-squad-id r) 'nova-ball))
               (compute-squad-camera-requests fp null #f)))
     (define a (snapshot 2000 group (list (nova 105.0))))
     (define b (snapshot 2004 group (list (nova 106.0)) a))
     (check-equal? (requests a) null)
     (define moves (requests b))
     (check-equal? (length moves) 1)
     (check-true (camera-salience-request-urgent-crisis? (car moves)))
     (check-= (camera-salience-request-focus-x (car moves)) 114.0 3.45)
     (define second (mk-unit 101 'disruptor-phased 75.0 54.0))
     (define both (snapshot 2008 group (list second (nova 114.0)) b))
     (check-equal? (length (requests both)) 1)
     (check-= (camera-salience-request-focus-y (car (requests both))) 139.0 0.01)
     (check-= (camera-salience-request-focus-y
               (car (requests (snapshot 2012 soldiers (list second) both)))) 54.0 0.01)
     (for ([fp (list (snapshot 2008 group null b)
                     (snapshot 2008 group (list (nova 105.0)) b)
                     (snapshot 2008 group (list (hash-set (nova 114.0) 'display-type 2)) b)
                     (snapshot 2008 (list (mk-unit 1 'phoenix 114.0 139.0 #:flying? #t))
                               (list (nova 114.0)) b))])
       (check-equal? (requests fp) null)))

   (test-case "W41-1: extract-live-hazards includes allied disruptor-phased (2.2t) and cohorts dodge self-splash"
     (define zealots-8
       (for/list ([i (in-range 8)])
         (mk-unit (+ 1001 i) 'zealot 80.0 (+ 78.6 (* 0.4 i)))))
     (define own-disruptor (mk-unit 1020 'disruptor 73.0 80.0))
     (define own-nova (hash-set (mk-unit 1099 'disruptor-phased 80.5 80.0) 'unit_type 733))
     (define enemies-4
       (for/list ([i (in-range 4)])
         (mk-unit (+ 1901 i) 'marauder 81.2 (+ 79.2 (* 0.4 i)))))
     (define fp
       (build-frame-perception 2000
                               (append zealots-8 (list own-disruptor own-nova))
                               (list (mk-bldg 1000 'nexus 32.0 32.0))
                               enemies-4 '()
                               #:race 'Protoss))
     (define hzs (extract-live-hazards fp 80.0 80.0 '()))
     (define nova-hz
       (findf (lambda (h) (eq? (fourth h) 'purification-nova)) hzs))
     (check-not-false nova-hz "Allied disruptor-phased within 14t must emit purification-nova hazard")
     (check-within (first nova-hz) 80.5 0.01)
     (check-within (second nova-hz) 80.0 0.01)
     (check-within (third nova-hz) 2.2 0.01)

     (define eng (make-tactics-engine-state))
     (define bud
       (make-default-fairplay-tactical-budget
        #:frame 2000 #:cam-x 80.0 #:cam-y 80.0 #:camera-fixated? #t
        #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 0))
     (define res (step-tactics-engine! eng fp #f #f bud (make-order-ledger)))
     (define batches (tactics-step-result-command-batches res))
     (define zealot-dodge-moves
       (filter (lambda (b)
                 (and (eq? (tactical-command-batch-squad-id b) 'main-army)
                      (eq? (tactical-command-batch-kind b) 'batch-move)
                      (ormap (lambda (t) (<= 1001 t 1008)) (tactical-command-batch-unit-tags b))))
               batches))
     (check-true (pair? zealot-dodge-moves)
                 "Friendly Zealots overlapping allied disruptor-phased must emit lateral dodge batch-move")
     (for ([mb (in-list zealot-dodge-moves)])
       (check-false (memv 1099 (tactical-command-batch-unit-tags mb))
                    "Allied disruptor-phased must never be swept into ground dodge batch")
       (check-true (>= (length (tactical-command-batch-unit-tags mb)) 4)
                   "Dodge wing preserves >=4 FP-8 cohort batching when live-combat >= 8")
       (check-true (> (d2 (tactical-command-batch-target-x mb)
                          (tactical-command-batch-target-y mb)
                          80.5 80.0)
                      2.2)
                   "Dodge waypoint clears 2.2t allied Nova hazard radius")))

   ;; --------------------------------------------------------------------------
   ;; 2. Sieged Tank Melee Friendly-Fire Unsiege (390) + Nuke-Ghost +5000 Focus
   ;; --------------------------------------------------------------------------
   (test-case "Light infantry split away from the approaching wave even with melee already in the line"
     (define troops
       (for/list ([i (in-range 8)])
         (mk-unit (+ 201 i) 'marine 80.0 (+ 78.25 (* 0.5 i)) #:cd 12.0)))
     (define tags (map (lambda (u) (hash-ref u 'tag)) troops))
     (define (split enemies)
       (define reg (make-squad-registry))
       (define sq (hash-ref (squad-registry-squads reg) 'main-army))
       (for ([tag (in-list tags)]) (hash-set! (squad-registry-tag-owner reg) tag 'main-army))
       (set-squad-record-state! sq 'commit)
       (set-squad-record-state-entered-frame! sq 2800)
       (define fp (build-frame-perception 3000 troops '() enemies '() #:race 'Terran))
       (define budget
         (make-default-fairplay-tactical-budget
          #:frame 3000 #:cam-x 80.0 #:cam-y 80.0 #:camera-fixated? #t
          #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 0))
       (define batches
         (step-squad-micro! reg (make-squad-ability-state) fp
                            (list (squad-view 'main-army 'commit tags #f 80.0 80.0 8.0 #f))
                            budget (make-order-ledger)))
       (filter (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'aoe-dodge)) batches))
     (for ([side '(-1.0 1.0)])
       (define x (+ 80.0 (* side 5.0)))
       (define wave (list (mk-unit 301 'baneling x 79.0)
                          (mk-unit 302 'baneling x 81.0)))
       (define ling (mk-unit 303 'zergling 80.0 80.0))
       (define moves (split (cons ling wave)))
       (check-equal? (length moves) 2)
       (check-equal? (sort (append-map tactical-command-batch-unit-tags moves) <) tags)
       (for ([m (in-list moves)])
         (check-true (< (* side (- (tactical-command-batch-target-x m) 80.0)) 0.0)
                     "Do not advance toward the Banelings while splitting"))
       (check-true (> (abs (- (tactical-command-batch-target-y (car moves))
                              (tactical-command-batch-target-y (cadr moves)))) 4.4)
                   "Keep both wings outside a shared Baneling blast"))
     (for ([axis '((5.0 . 0.0) (0.0 . 5.0))])
       (define flanks
         (for/list ([sign '(-1 1)])
           (mk-unit (+ 400 sign) 'baneling
                    (+ 80.0 (* sign (car axis))) (+ 80.0 (* sign (cdr axis))))))
       (define moves (split flanks))
       (check-equal? moves (split (reverse flanks)) "Keep the same split if enemy order changes")
       (check-equal? (length moves) 2)
       (for* ([b (in-list flanks)] [m (in-list moves)])
         (check-true (> (d2 (hash-ref b 'x) (hash-ref b 'y)
                            (tactical-command-batch-target-x m) (tactical-command-batch-target-y m))
                        2.2)
                     "Avoid both blasts when the wave center coincides with our formation"))))

   (test-case "W41-2a: Sieged Tanks emit MORPH_UNSIEGE (390) when all in-range enemies hug friendly Bio or close <=5.5t"
     (define tanks-2
       (list (mk-unit 2001 'siege-tank-sieged 72.0 79.5 #:cd 42.0)
             (mk-unit 2002 'siege-tank-sieged 72.0 80.5 #:cd 0.0)))
     (define marines-6
       (for/list ([i (in-range 6)])
         (mk-unit (+ 2011 i) 'marine 79.0 (+ 78.8 (* 0.4 i)))))
     (define chargelots-4
       (for/list ([i (in-range 4)])
         (mk-unit (+ 2901 i) 'zealot 79.6 (+ 79.0 (* 0.5 i)))))
     (define fp-ff
       (build-frame-perception 3000
                               (append tanks-2 marines-6)
                               (list (mk-bldg 2000 'command-center 32.0 32.0))
                               chargelots-4 '()
                               #:race 'Terran))
     (define eng-ff (make-tactics-engine-state))
     (define bud-ff
       (make-default-fairplay-tactical-budget
        #:frame 3000 #:cam-x 76.0 #:cam-y 80.0 #:camera-fixated? #t
        #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 0))
     (define res-ff (step-tactics-engine! eng-ff fp-ff #f #f bud-ff (make-order-ledger)))
     (define unsiege-b
       (findf (lambda (b)
                (and (eq? (tactical-command-batch-kind b) 'batch-ability-no-target)
                     (eq? (tactical-command-batch-ability-sym b) 'unsiege)))
              (tactics-step-result-command-batches res-ff)))
     (check-not-false unsiege-b
                      "Sieged Tanks with tfe=#f and Chargelots hugging >=2 Bio must emit unsiege batch")
     (check-equal? (sort (tactical-command-batch-unit-tags unsiege-b) <) '(2001 2002)
                   "Both cooling and ready Sieged Tanks unsiege together in one batch")
     (define unsiege-ic (tactical-batch->intent-cmd unsiege-b))
     (check-not-false unsiege-ic)
     (check-equal? (intent-cmd-ability-id unsiege-ic) 390 "unsiege batch resolves to SC2 MORPH_UNSIEGE (390)")

     ;; One more melee unit is inside the approach margin but clear of blast.
     ;; Only the gun that can fire before the next decision needs to move.
     (define (unsiege-with extra)
       (define fp-window
         (build-frame-perception 3050 (append tanks-2 marines-6) '()
                                 (append extra chargelots-4) '() #:race 'Terran))
       (define res
         (step-tactics-engine! (make-tactics-engine-state) fp-window #f #f
                               (struct-copy fairplay-tactical-budget bud-ff [frame 3050])
                               (make-order-ledger)))
       (define bs (tactics-step-result-command-batches res))
       (check-false (for/or ([b (in-list bs)])
                      (and (eq? (tactical-command-batch-kind b) 'batch-attack-unit)
                           (member 2001 (tactical-command-batch-unit-tags b))))
                    "Waiting for a clear shot never authorizes unsafe fire")
       (sort (append-map tactical-command-batch-unit-tags
                         (filter (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'unsiege)) bs)) <))
     (define trailing (mk-unit 2997 'zealot 81.3 80.0))
     (check-equal? (unsiege-with (list trailing)) '(2002)
                   "Reassess the trailing unit after another micro beat on the cooling gun")
     (check-equal? (unsiege-with (list trailing (mk-unit 2998 'zergling 71.0 79.5))) '(2001 2002)
                   "Do not wait if melee reaches the tank's blind spot")

     ;; Negative guard: when a splash-safe backline Stalker sits at 10.0t away from friendly Bio, Tank stays sieged & fires!
     (define safe-stalker (mk-unit 2999 'stalker 82.0 80.0))
     (define fp-safe
       (build-frame-perception 3100
                               (append tanks-2 marines-6)
                               (list (mk-bldg 2000 'command-center 32.0 32.0))
                               (cons safe-stalker chargelots-4) '()
                               #:race 'Terran))
     (define res-safe
       (step-tactics-engine! (make-tactics-engine-state) fp-safe #f #f
                             (struct-copy fairplay-tactical-budget bud-ff [frame 3100])
                             (make-order-ledger)))
     (check-false (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'unsiege))
                         (tactics-step-result-command-batches res-safe))
                  "Sieged Tanks stay sieged when a splash-safe backline target exists in 2..13t")
     (check-not-false
      (ormap (lambda (b)
               (and (eq? (tactical-command-batch-kind b) 'batch-attack-unit)
                    (= (tactical-command-batch-target-tag b) 2999)
                    (memv 2002 (tactical-command-batch-unit-tags b))))
             (tactics-step-result-command-batches res-safe))
      "Sieged Tanks focus-fire the splash-safe backline Stalker"))

   (test-case "W41-2b: Channelling Nuke Ghost (order 1622 or <=12.5t of nuke-point) gets +5000 focus priority"
     (define shooters
       (for/list ([i (in-range 6)])
         (mk-unit (+ 3101 i) 'hydralisk 70.0 (+ 79.0 (* 0.3 i)))))
     (define wounded-marauder (mk-unit 3901 'marauder 74.5 80.0 #:hp 25.0))
     (define nuke-ghost-near-dot (mk-unit 3902 'ghost 75.5 81.0 #:hp 100.0))
     (define fp-nk
       (build-frame-perception 3500 shooters '()
                               (list wounded-marauder nuke-ghost-near-dot) '()
                               #:race 'Zerg))
     (define e-entries (fp-grid-query-radius (frame-perception-enemy-all-grid fp-nk) 72.0 80.0 20.0))
     ;; Without Nuke laser dot or order 1622, 25-HP wounded Marauder wins finish-off score
     (define fe-normal (select-squad-focus-enemy shooters e-entries 70.0 80.0))
     (check-equal? (fp-entry-tag fe-normal) 3901)
     ;; With active EffectId=7 Nuke laser dot within <=12.5t of Ghost (at (83.0, 81.0), dist=7.5t), Ghost wins (+5000)!
     (define fe-nuke-dot
       (select-squad-focus-enemy shooters e-entries 70.0 80.0
                                 #:effects (list (hasheq 'effect-id 7 'type 'nuke-persistent 'x 83.0 'y 81.0))))
     (check-equal? (fp-entry-tag fe-nuke-dot) 3902
                   "Ghost within <=12.5t of active Nuke red dot receives +5000 snipe priority")
     ;; With order-ability-id = 1622 (TACNUKESTRIKE_NUKECALLDOWN), Ghost also wins even if dot is fogged!
     (define channelling-ghost (mk-unit 3903 'ghost 75.5 81.0 #:hp 100.0 #:order-ab 1622))
     (define fp-nk2
       (build-frame-perception 3504 shooters '()
                               (list wounded-marauder channelling-ghost) '()
                               #:race 'Zerg))
     (define e-entries2 (fp-grid-query-radius (frame-perception-enemy-all-grid fp-nk2) 72.0 80.0 20.0))
     (define fe-chan (select-squad-focus-enemy shooters e-entries2 70.0 80.0))
     (check-equal? (fp-entry-tag fe-chan) 3903
                   "Ghost executing order 1622 Nuke channel receives +5000 snipe priority"))

   ;; --------------------------------------------------------------------------
   ;; 3. Worker-Rush 13.5t TownHall Leash, 12.5t Clamp & Off-Screen 'home-defense A-Move
   ;; --------------------------------------------------------------------------
   (test-case "W41-3a: Worker-rush sticky target enforces <=13.5t TownHall leash and <=12.5t fallback surround clamp"
     (define thx 155.5)
     (define thy 133.5)
     (define drones-10
       (for/list ([i (in-range 10)])
         (mk-unit (+ 4001 i) 'drone 155.5 (- 123.0 (* 0.15 i)))))
     ;; Probe 4901 is inside 12.0t of Hatchery; Probe 4902 is ramp-baiting at 18.5t down the ramp (y=115.0, z=4.0)
     (define probe-in  (mk-unit 4901 'probe 155.5 121.8 #:hp 20.0 #:shield 10.0 #:z 8.0))
     (define probe-out (mk-unit 4902 'probe 155.5 115.0 #:hp 5.0 #:shield 0.0 #:z 4.0))
     (define fp-wr1
       (build-frame-perception 900 drones-10 (list (mk-bldg 4000 'hatchery thx thy))
                               (list probe-in probe-out) '() #:race 'Zerg))
     (define bud-wr
       (make-default-fairplay-tactical-budget
        #:frame 900 #:cam-x 155.5 #:cam-y 124.0 #:camera-fixated? #t
        #:focused-squad-id 'home-defense #:max-onscreen-batches 4 #:max-offscreen-batches 1))
     (define sq-rec (hash-ref (squad-registry-squads (make-squad-registry)) 'home-defense))
     (define gnd-es1 (fp-grid-query-radius (frame-perception-enemy-all-grid fp-wr1) 155.5 122.0 16.0))
     (define picked1 (select-sticky-worker-rush-enemy sq-rec 900 bud-wr 155.5 122.2 gnd-es1 thx thy 8.0))
     (check-not-false picked1)
     (check-equal? (fp-entry-tag picked1) 4901 "Selects Probe inside <=13.0t of TownHall")

     ;; 8 frames later (<24f sticky window!), Probe 4901 kites down the ramp slope to y=118.0, z=6.5 (15.5t > 13.0t, |dz|=1.5)
     ;; even though still within 3.5t of vanguard Drones at y=121.0 -> sticky lock MUST release!
     (define probe-baited (mk-unit 4901 'probe 155.5 118.0 #:hp 20.0 #:shield 10.0 #:z 6.5))
     (define drones-ramp
       (for/list ([i (in-range 10)])
         (mk-unit (+ 4001 i) 'drone 155.5 (- 121.2 (* 0.1 i)))))
     (define fp-wr2
       (build-frame-perception 908 drones-ramp (list (mk-bldg 4000 'hatchery thx thy))
                               (list probe-baited probe-out) '() #:race 'Zerg))
     (define gnd-es2 (fp-grid-query-radius (frame-perception-enemy-all-grid fp-wr2) 155.5 120.5 16.0))
     (define picked2 (select-sticky-worker-rush-enemy sq-rec 908 bud-wr 155.5 120.8 gnd-es2 thx thy 8.0))
     (check-false picked2 "Ramp-kiting Probe on lower elevation >13.0t from TownHall must NEVER lure pulled workers")

     ;; End-to-end step-squad-micro! fallback attack-pos clusters workers in inner mineral pocket <=7.5t of TownHall
     (define reg-wr (make-squad-registry))
     (define hd-sq (hash-ref (squad-registry-squads reg-wr) 'home-defense))
     (set-squad-record-state! hd-sq 'retreat)
     (set-squad-record-anchor-x! hd-sq thx)
     (set-squad-record-anchor-y! hd-sq thy)
     (hash-set! (squad-registry-tether-map reg-wr) 0 (hasheq 'base-x thx 'base-y thy 'nat-x 125.0 'nat-y 116.0))
     (define d-tags (map (lambda (u) (hash-ref u 'id)) drones-ramp))
     (for ([t (in-list d-tags)]) (hash-set! (squad-registry-tag-owner reg-wr) t 'home-defense))
     (define sv-wr (squad-view 'home-defense 'retreat d-tags #f 155.5 120.8 10.0 #f))
     (define wr-batches
       (step-squad-micro! reg-wr (make-squad-ability-state) fp-wr2 (list sv-wr)
                          (struct-copy fairplay-tactical-budget bud-wr [frame 908] [cam-y 128.0])
                          (make-order-ledger)))
     (define atk-pos-b
       (findf (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-attack-pos)) wr-batches))
     (check-not-false atk-pos-b "Pulled workers hold inner pocket with batch-attack-pos when Probes kite down ramp")
     (check-true (<= (d2 thx thy
                         (tactical-command-batch-target-x atk-pos-b)
                         (tactical-command-batch-target-y atk-pos-b))
                     7.5)
                 "Fallback worker-defense position clusters in inner mineral pocket <=7.5t of TownHall"))

   (test-case "An off-camera worker pull stays at the threatened hall after crossing the midpoint"
     (define (target-x side offset mode camera [gap 26.0])
       (define (x d) (+ 141.0 (* side d)))
       (define wx (x offset))
       (define workers
         (for/list ([i (in-range 8)])
           (mk-unit (+ i 100) 'drone wx (+ 137.0 (* i 0.4)) #:order-ab 23)))
       (define halls (list (mk-bldg 1 'hatchery 141.0 137.0)
                           (mk-bldg 2 'hatchery (x gap) 141.0)))
       (define attackers
         (for/list ([i (in-range (if (eq? mode 'single) 1 6))])
           (define at-main? (and (eq? mode 'split) (< i 4)))
           (mk-unit (+ 200 i) 'zergling (x (if at-main? 3.0 gap)) (+ 138.0 (* i 0.3)))))
       (define fp (build-frame-perception 3100 workers halls attackers '() #:race 'Zerg))
       (define reg (make-squad-registry))
       (define sq (hash-ref (squad-registry-squads reg) 'home-defense))
       (set-squad-record-state! sq 'regroup)
       (set-squad-record-state-entered-frame! sq 2750)
       (set-squad-record-anchor-x! sq 141.0)
       (set-squad-record-anchor-y! sq 137.0)
       (hash-set! (squad-registry-tether-map reg) 0
                  (hasheq 'base-x 141.0 'base-y 137.0 'nat-x (x gap) 'nat-y 141.0))
       (define tags (map (lambda (u) (hash-ref u 'id)) workers))
       (for ([tag (in-list tags)])
         (hash-set! (squad-registry-tag-owner reg) tag 'home-defense))
       (define sv (squad-view 'home-defense 'regroup tags #f wx 139.0 8.0 #f))
       (define budget
         (make-default-fairplay-tactical-budget
          #:frame 3100 #:cam-x (if (eq? camera 'workers) wx 75.0)
          #:cam-y (if (eq? camera 'workers) 139.0 75.0) #:camera-fixated? #t
          #:focused-squad-id (and (eq? camera 'workers) 'home-defense)
          #:max-onscreen-batches 4 #:max-offscreen-batches 2))
       (define commands
         (step-squad-micro! reg (make-squad-ability-state) fp (list sv) budget (make-order-ledger)))
       (check-equal? (length commands) 1)
       (define order (car commands))
       (check-equal? (tactical-command-batch-kind order) 'batch-attack-pos)
       (* side (- (tactical-command-batch-target-x order) 141.0)))
     (for ([side '(-1 1)])
       (for* ([camera '(away workers)] [offset '(12.0 14.0 22.0)])
         (check-= (target-x side offset 'natural camera) 26.0 3.0))
       ;; Beyond the main's 28-tile scan, these are still attack orders.
       (check-= (target-x side 5.0 'natural 'away 32.0) 32.0 3.0)
       (check-= (target-x side 20.0 'natural 'away 32.0) 32.0 3.0)
       ;; When both halls are hit, defend the one closest to these workers.
       (check-= (target-x side 4.0 'split 'away) 0.0 3.0)
       (check-= (target-x side 22.0 'split 'away) 26.0 3.0)
       (check-= (target-x side 22.0 'single 'away) 0.0 3.0)))

   (test-case "W41-3b: Off-screen 'home-defense with enemy within 22.0t of home ALWAYS emits 'batch-attack-pos ('attack) even in 'regroup/'retreat"
     (define home-x 155.5)
     (define home-y 133.5)
     (define drones-7
       (for/list ([i (in-range 7)])
         (mk-unit (+ 4501 i) 'drone 155.0 (+ 126.0 (* 0.3 i)) #:order-ab 16)))
     (define probes-6
       (for/list ([i (in-range 6)])
         (mk-unit (+ 4951 i) 'probe 155.0 (+ 118.0 (* 0.4 i)))))
     (define fp-off
       (build-frame-perception 1109 drones-7 (list (mk-bldg 4500 'hatchery home-x home-y))
                               probes-6 '() #:race 'Zerg))
     (for ([st-sym (in-list '(regroup retreat))])
       (define reg-off (make-squad-registry))
       (define hd-off (hash-ref (squad-registry-squads reg-off) 'home-defense))
       (set-squad-record-state! hd-off st-sym)
       (set-squad-record-state-entered-frame! hd-off 1100)
       (set-squad-record-anchor-x! hd-off 155.0)
       (set-squad-record-anchor-y! hd-off 132.0)
       (hash-set! (squad-registry-tether-map reg-off) 0
                  (hasheq 'base-x home-x 'base-y home-y 'nat-x 125.0 'nat-y 116.0))
       (define tags-7 (map (lambda (u) (hash-ref u 'id)) drones-7))
       (for ([t (in-list tags-7)]) (hash-set! (squad-registry-tag-owner reg-off) t 'home-defense))
       (define sv-off (squad-view 'home-defense st-sym tags-7 #f 155.0 127.0 7.0 #f))
       ;; Camera is off-screen (e.g. macro glance at (80, 80)), so 'home-defense runs via step-offscreen-squad!
       (define bud-off
         (make-default-fairplay-tactical-budget
          #:frame 1109 #:cam-x 80.0 #:cam-y 80.0 #:camera-fixated? #t
          #:focused-squad-id #f #:max-onscreen-batches 2 #:max-offscreen-batches 2))
       (define off-batches
         (step-squad-micro! reg-off (make-squad-ability-state) fp-off (list sv-off) bud-off (make-order-ledger)))
       (define hd-b (findf (lambda (b) (eq? (tactical-command-batch-squad-id b) 'home-defense)) off-batches))
       (check-not-false hd-b (format "Off-screen home-defense in ~a must emit command batch" st-sym))
       (check-equal? (tactical-command-batch-kind hd-b) 'batch-attack-pos
                     (format "Off-screen home-defense in ~a with enemy <=22t must emit batch-attack-pos, never passive batch-move" st-sym))
       (check-equal? (tactical-command-batch-ability-sym hd-b) 'attack)))

   ;; --------------------------------------------------------------------------
   ;; 4. <4 Capital-Artillery FP-8b Kiting vs Hunters & Viking Anti-Cannon Standoff
   ;; --------------------------------------------------------------------------
   (test-case "W41-4a: 1..3 cooling Tempests/Colossi vs >=4 enemy Blink Stalkers within 14.5t kite in >=4 cohort instead of forward A-move or HOLD"
     ;; 2 cooling Tempests + 4 ready Stalkers on-screen (6 units on-screen) + 4 Stalkers off-screen (live-combat = 10 >= 8)
     ;; vs 6 enemy Blink Stalkers at 12.0t (x = 90.0 vs our x = 78.0)
     (define tempests-2
       (list (mk-unit 5001 'tempest 78.0 79.5 #:cd 45.0 #:flying? #t)
             (mk-unit 5002 'tempest 78.0 80.5 #:cd 45.0 #:flying? #t)))
     (define stalkers-on-3
       (list (mk-unit 5011 'stalker 79.0 79.0 #:cd 0.0)
             (mk-unit 5012 'stalker 79.0 80.0 #:cd 0.0)
             (mk-unit 5013 'stalker 79.0 81.0 #:cd 0.0)))
     (define stalkers-off-4
       (for/list ([i (in-range 4)])
         (mk-unit (+ 5021 i) 'stalker 35.0 (+ 35.0 i) #:cd 0.0)))
     (define enemy-hunters-6
       (for/list ([i (in-range 6)])
         (mk-unit (+ 5901 i) 'stalker 90.0 (+ 78.5 (* 0.6 i)))))
     (define fp-cap
       (build-frame-perception 5000
                               (append tempests-2 stalkers-on-3 stalkers-off-4)
                               (list (mk-bldg 5000 'nexus 32.0 32.0))
                               enemy-hunters-6 '() #:race 'Protoss))
     (define reg-cap (make-squad-registry))
     (define msq-cap (hash-ref (squad-registry-squads reg-cap) 'main-army))
     (set-squad-record-state! msq-cap 'commit)
     (set-squad-record-objective-x! msq-cap 90.0)
     (set-squad-record-objective-y! msq-cap 80.0)
     (define on-tags '(5001 5002 5011 5012 5013))
     (for ([t (in-list on-tags)]) (hash-set! (squad-registry-tag-owner reg-cap) t 'main-army))
     (define sv-cap (squad-view 'main-army 'commit on-tags #f 78.6 80.0 16.0 #f))
     (define bud-cap
       (make-default-fairplay-tactical-budget
        #:frame 5000 #:cam-x 82.0 #:cam-y 80.0 #:camera-fixated? #t
        #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 0))
     (define cap-batches
       (step-squad-micro! reg-cap (make-squad-ability-state) fp-cap (list sv-cap) bud-cap (make-order-ledger)))
     ;; Tempests 5001 & 5002 must NOT be in any attack batch or hold-position batch; they must kite back (< 78.0) in a >=4 batch!
     (for ([b (in-list cap-batches)])
       (when (memq (tactical-command-batch-kind b) '(batch-attack-pos batch-attack-unit batch-hold))
         (check-false (or (memv 5001 (tactical-command-batch-unit-tags b))
                          (memv 5002 (tactical-command-batch-unit-tags b)))
                      "Cooling Tempests vs >=4 Stalkers must not A-move forward or freeze in HOLD_POSITION")))
     (define kite-b
       (findf (lambda (b)
                (and (eq? (tactical-command-batch-kind b) 'batch-move)
                     (memv 5001 (tactical-command-batch-unit-tags b))
                     (memv 5002 (tactical-command-batch-unit-tags b))))
              cap-batches))
     (check-not-false kite-b "Cooling Tempests must receive rear-leash kite batch-move")
     (check-true (>= (length (tactical-command-batch-unit-tags kite-b)) 4)
                 "Kite cohort preserves >=4 unit batching when live-combat >= 8")
     (check-true (< (tactical-command-batch-target-x kite-b) 78.0)
                 "Kite waypoint moves away from enemy Blink Stalkers at x=90.0"))

   (test-case "W41-4b: Viking Fighters hold ~9.0t edge standoff outside 7.0t Cannon AA vs Tempests over >=4 Cannons unless >=1.15x air+AA mass"
     (define cannons-4
       (list (mk-bldg 6801 'photon-cannon 89.0 78.5 #:hp 150.0 #:sh 150.0)
             (mk-bldg 6802 'photon-cannon 89.0 81.5 #:hp 150.0 #:sh 150.0)
             (mk-bldg 6803 'photon-cannon 91.0 79.0 #:hp 150.0 #:sh 150.0)
             (mk-bldg 6804 'photon-cannon 91.0 81.0 #:hp 150.0 #:sh 150.0)))
     (define tempest-over-cannons (mk-unit 6901 'tempest 90.0 80.0 #:flying? #t))
     ;; Under-mass: 4 cooling Vikings (4 * 225 = 900 < 1.15 * (425 + 4*150) = 1178.75) at x=81.5 (8.5t from Tempest)
     (define vikings-4
       (for/list ([i (in-range 4)])
         (mk-unit (+ 6001 i) 'viking-fighter 81.5 (+ 79.1 (* 0.6 i)) #:cd 20.0 #:flying? #t)))
     (define fp-vk-low
       (build-frame-perception 6000 vikings-4 (list (mk-bldg 6000 'command-center 32.0 32.0))
                               (list tempest-over-cannons) cannons-4 #:race 'Terran))
     (define te-entry
       (findf (lambda (e) (= (fp-entry-tag e) 6901))
              (fp-grid-query-radius (frame-perception-enemy-all-grid fp-vk-low) 90.0 80.0 5.0)))
     (define st-info (viking-tempest-cannon-standoff-pt fp-vk-low 81.5 80.0 te-entry))
     (check-not-false st-info "Under-mass Vikings vs Tempest over 4 Cannons compute standoff point")
     (for ([c (in-list cannons-4)])
       (check-true (> (d2 (vector-ref st-info 0) (vector-ref st-info 1)
                          (hash-ref c 'x) (hash-ref c 'y))
                      7.0)
                   "Standoff point strictly clears 7.0t Photon Cannon AA range"))

     (define eng-vkl (make-tactics-engine-state))
     (define bud-vkl
       (make-default-fairplay-tactical-budget
        #:frame 6000 #:cam-x 84.0 #:cam-y 80.0 #:camera-fixated? #t
        #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 0))
     (define res-vkl (step-tactics-engine! eng-vkl fp-vk-low #f #f bud-vkl (make-order-ledger)))
     (define vk-move-low
       (findf (lambda (b)
                (and (eq? (tactical-command-batch-kind b) 'batch-move)
                     (memv 6001 (tactical-command-batch-unit-tags b))))
              (tactics-step-result-command-batches res-vkl)))
     (check-not-false vk-move-low "Cooling under-mass Vikings must NOT dive inward to 7.0t into Cannon AA")
     (check-true (<= (tactical-command-batch-target-x vk-move-low) 81.5)
                 "Cooling Vikings hold/step out to ~9.0t edge standoff outside 7.0t Cannons")

     ;; Over-mass (>=1.15x): 8 Vikings (8 * 225 = 1800 >= 1.15 * 1025 = 1178.75) overrides Cannon standoff!
     (define vikings-8
       (for/list ([i (in-range 8)])
         (mk-unit (+ 6101 i) 'viking-fighter 81.5 (+ 78.6 (* 0.4 i)) #:cd 20.0 #:flying? #t)))
     (define fp-vk-hi
       (build-frame-perception 6100 vikings-8 (list (mk-bldg 6000 'command-center 32.0 32.0))
                               (list tempest-over-cannons) cannons-4 #:race 'Terran))
     (define te-entry-hi
       (findf (lambda (e) (= (fp-entry-tag e) 6901))
              (fp-grid-query-radius (frame-perception-enemy-all-grid fp-vk-hi) 90.0 80.0 5.0)))
     (check-false (viking-tempest-cannon-standoff-pt fp-vk-hi 81.5 80.0 te-entry-hi)
                  ">=1.15x allied Viking/BC mass unlocks direct Tempest commit over Cannons"))

   ;; --------------------------------------------------------------------------
   ;; 5. Wave 42 Fixes: W42-BUG-10, W42-BUG-6D, U-02 & U-03
   ;; --------------------------------------------------------------------------
   (test-case "W42-5a: Cannon-screened Tempest jumps sub-critical Viking standoff to >=15.5t (>14.0t) and >=14 Vikings+BCs in 'commit focus-fire in unison"
     (define front-cannons-4
       (list (mk-bldg 7801 'photon-cannon 86.0 78.5 #:hp 150.0 #:sh 150.0)
             (mk-bldg 7802 'photon-cannon 86.0 79.5 #:hp 150.0 #:sh 150.0)
             (mk-bldg 7803 'photon-cannon 86.0 80.5 #:hp 150.0 #:sh 150.0)
             (mk-bldg 7804 'photon-cannon 86.0 81.5 #:hp 150.0 #:sh 150.0)))
     (define screened-tempests
       (for/list ([i (in-range 7)])
         (mk-unit (+ 7901 i) 'tempest 90.0 (+ 78.2 (* 0.6 i)) #:flying? #t)))
     (define sub-vikings-4
       (for/list ([i (in-range 4)])
         (mk-unit (+ 7001 i) 'viking-fighter 81.5 (+ 79.1 (* 0.6 i)) #:cd 0.0 #:flying? #t)))
     (define fp-screen-sub
       (build-frame-perception 7000 sub-vikings-4 (list (mk-bldg 7000 'command-center 32.0 32.0))
                               screened-tempests front-cannons-4 #:race 'Terran))
     (define te-screen
       (findf (lambda (e) (= (fp-entry-tag e) 7901))
              (fp-grid-query-radius (frame-perception-enemy-all-grid fp-screen-sub) 90.0 80.0 5.0)))
     (define st-screen (viking-tempest-cannon-standoff-pt fp-screen-sub 81.5 80.0 te-screen 'commit))
     (check-not-false st-screen "Sub-critical Vikings vs Cannon-screened Tempests return standoff vector")
     (check-false (vector-ref st-screen 2) "can-shoot? is #f when front Cannons screen <=9.0t edge-snipe band")
     (check-true (>= (d2 90.0 78.2 (vector-ref st-screen 0) (vector-ref st-screen 1)) 15.5)
                 "Standoff jumps directly to >=15.5t outside Tempest 14.0t Kinetic Overload air range")
     (define reg-sub (make-squad-registry))
     (set-squad-record-state! (hash-ref (squad-registry-squads reg-sub) 'main-army) 'commit)
     (for ([t (in-list '(7001 7002 7003 7004))]) (hash-set! (squad-registry-tag-owner reg-sub) t 'main-army))
     (define sv-sub (squad-view 'main-army 'commit '(7001 7002 7003 7004) #f 81.5 80.0 8.0 #f))
     (define bud-sub
       (make-default-fairplay-tactical-budget
        #:frame 7000 #:cam-x 82.0 #:cam-y 80.0 #:camera-fixated? #t
        #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 0))
     (define sub-bs (step-squad-micro! reg-sub (make-squad-ability-state) fp-screen-sub (list sv-sub) bud-sub (make-order-ledger)))
     (define sub-mv (findf (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-move)) sub-bs))
     (check-not-false sub-mv "Sub-critical ready Vikings pull back via batch-move outside 14.0t Tempest range")
     (check-true (>= (d2 90.0 80.0 (tactical-command-batch-target-x sub-mv) (tactical-command-batch-target-y sub-mv)) 15.5))

     ;; Critical mass in 'commit: 12 Vikings + 2 BCs (= 14 units, <1.15x value vs 7 Tempests + 4 Cannons) returns #f & focus-fires in unison!
     (define crit-air-14
       (append (for/list ([i (in-range 12)])
                 (mk-unit (+ 7101 i) 'viking-fighter 82.0 (+ 78.2 (* 0.3 i)) #:cd 0.0 #:flying? #t))
               (list (mk-unit 7121 'battlecruiser 82.5 79.5 #:cd 0.0 #:flying? #t)
                     (mk-unit 7122 'battlecruiser 82.5 80.5 #:cd 0.0 #:flying? #t))))
     (define fp-screen-crit
       (build-frame-perception 7100 crit-air-14 (list (mk-bldg 7000 'command-center 32.0 32.0))
                               screened-tempests front-cannons-4 #:race 'Terran))
     (define te-crit
       (findf (lambda (e) (= (fp-entry-tag e) 7901))
              (fp-grid-query-radius (frame-perception-enemy-all-grid fp-screen-crit) 90.0 80.0 5.0)))
     (check-false (viking-tempest-cannon-standoff-pt fp-screen-crit 82.0 80.0 te-crit 'commit)
                  ">=14 Vikings+BCs in 'commit returns #f to unlock unified Tempest focus-fire")
     (define reg-crit (make-squad-registry))
     (set-squad-record-state! (hash-ref (squad-registry-squads reg-crit) 'main-army) 'commit)
     (define crit-tags (map (lambda (u) (hash-ref u 'id)) crit-air-14))
     (for ([t (in-list crit-tags)]) (hash-set! (squad-registry-tag-owner reg-crit) t 'main-army))
     (define sv-crit (squad-view 'main-army 'commit crit-tags #f 82.1 80.0 36.0 #f))
     (define crit-bs
       (step-squad-micro! reg-crit (make-squad-ability-state) fp-screen-crit (list sv-crit)
                          (struct-copy fairplay-tactical-budget bud-sub [frame 7100] [cam-x 86.0])
                          (make-order-ledger)))
     (define focus-b (findf (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-attack-unit)) crit-bs))
     (check-not-false focus-b "Committed >=14 Vikings+BCs emit batch-attack-unit focus-firing Tempest")
     (check-equal? (length (tactical-command-batch-unit-tags focus-b)) 14
                   "All 12 Vikings + 2 BCs focus-fire Tempest together in one unified 14-unit cohort"))

   (test-case "An army attack leaves the Disruptors behind the firing line"
     (define units
       (append (for/list ([i (in-range 6)])
                 (mk-unit (+ 7100 i) 'immortal 84.0 (+ 78.5 (* i 0.5))))
               (for/list ([i (in-range 5)])
                 (mk-unit (+ 7200 i) 'disruptor 86.0 (+ 79.0 (* i 0.5)) #:order-ab 19))))
     (define fp
       (build-frame-perception 8000 units (list (mk-bldg 7000 'nexus 32.0 80.0))
                               null (list (mk-bldg 7300 'planetary-fortress 90.0 80.0))
                               #:race 'Protoss))
     (define sb (make-selection-batcher))
     (selection-batcher-sync-onscreen-groups! sb fp 84.0 80.0 #t)
     (define groups (selection-batcher-control-groups-hash sb))
     (check-equal? (sort (hash-ref groups 6) <) (range 7200 7205))
     (check-equal? (sort (hash-ref groups 1) <) (range 7100 7106))
     (for ([on? '(#t #f)])
       (define reg (make-squad-registry))
       (define sq (hash-ref (squad-registry-squads reg) 'main-army))
       (set-squad-record-state! sq 'commit)
       (set-squad-record-anchor-x! sq 84.0)
       (set-squad-record-anchor-y! sq 80.0)
       (set-squad-record-objective-x! sq 90.0)
       (set-squad-record-objective-y! sq 80.0)
       (define ids (map (lambda (u) (hash-ref u 'id)) units))
       (for ([t (in-list ids)]) (hash-set! (squad-registry-tag-owner reg) t 'main-army))
       (define sv (squad-view 'main-army 'commit ids #f 85.0 80.0 20.0 #f))
       (define budget
         (make-default-fairplay-tactical-budget
          #:frame 8000 #:cam-x (if on? 84.0 32.0) #:cam-y 80.0 #:camera-fixated? #t
          #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 2))
       (define bs (step-squad-micro! reg (make-squad-ability-state) fp (list sv) budget (make-order-ledger)))
       (define attacks (filter (lambda (b) (memq (tactical-command-batch-kind b)
                                                 '(batch-attack-unit batch-attack-pos))) bs))
       (check-not-false (member 7100 (append-map tactical-command-batch-unit-tags attacks)) (format "~a" bs))
       (check-not-false (member 7200 (append-map tactical-command-batch-unit-tags bs)) (format "~a" bs))
       (for ([b (in-list bs)] #:when (ormap (lambda (t) (>= t 7200)) (tactical-command-batch-unit-tags b)))
         (check-eq? (tactical-command-batch-kind b) 'batch-move)
         (check-true (< (tactical-command-batch-target-x b) 81.0) (format "~a" bs)))))

   (test-case "Do not move an escort from one defensive gun into another"
     (define fp (build-frame-perception 8000 null null null
                                        (list (mk-bldg 8100 'planetary-fortress 90.0 80.0)
                                              (mk-bldg 8101 'bunker 75.0 80.0))))
     (check-false (caster-escort-point fp 87.0 81.0 82.0 80.0))
     (check-equal? (caster-escort-point fp 60.0 81.0 82.0 80.0) (cons 60.0 81.0)))

   (test-case "W42-5b: HighTemplar excluded from 6.0t forward Attack vs armed ranged/splash enemies and <75e held on >=10.5t rear caster leash behind frontline buffers"
     (define buffers-8
       (append (for/list ([i (in-range 4)])
                 (mk-unit (+ 8001 i) 'zealot 85.0 (+ 79.1 (* 0.6 i)) #:cd 0.0))
               (for/list ([i (in-range 4)])
                 (mk-unit (+ 8011 i) 'stalker 82.5 (+ 79.1 (* 0.6 i)) #:cd 0.0))))
     ;; <75e HighTemplars (55e & 64e regenerating toward 75e Storm, plus <50e EMP'd 30e HT, with stale order 23 ATTACK)
     (define hts-3
       (list (mk-unit 8091 'high-templar 83.0 79.5 #:energy 55.0 #:cd 0.0 #:order-ab 23)
             (mk-unit 8092 'high-templar 83.0 80.0 #:energy 64.0 #:cd 0.0)
             (mk-unit 8093 'high-templar 83.0 80.5 #:energy 30.0 #:cd 0.0 #:order-ab 23)))
     (define armed-enemies
       (list (mk-unit 8901 'ghost 90.0 79.6 #:energy 25.0)
             (mk-unit 8902 'ghost 90.0 80.4 #:energy 25.0)
             (mk-unit 8903 'marine 89.5 79.2)
             (mk-unit 8904 'marine 89.5 80.8)
             (mk-unit 8905 'siege-tank-sieged 92.5 80.0)))
     (define fp-ht
       (build-frame-perception 8000 (append buffers-8 hts-3)
                               (list (mk-bldg 8000 'nexus 32.0 32.0))
                               armed-enemies '() #:race 'Protoss))
     (for ([st-sym (in-list '(commit stage))])
       (define reg-ht (make-squad-registry))
       (define msq-ht (hash-ref (squad-registry-squads reg-ht) 'main-army))
       (set-squad-record-state! msq-ht st-sym)
       (set-squad-record-anchor-x! msq-ht 84.0)
       (set-squad-record-anchor-y! msq-ht 80.0)
       (set-squad-record-objective-x! msq-ht 90.0)
       (set-squad-record-objective-y! msq-ht 80.0)
       (define ht-sq-tags (map (lambda (u) (hash-ref u 'id)) (append buffers-8 hts-3)))
       (for ([t (in-list ht-sq-tags)]) (hash-set! (squad-registry-tag-owner reg-ht) t 'main-army))
       (define sv-ht (squad-view 'main-army st-sym ht-sq-tags #f 83.6 80.0 22.0 #f))
       (define bud-ht
         (make-default-fairplay-tactical-budget
          #:frame 8000 #:cam-x 84.0 #:cam-y 80.0 #:camera-fixated? #t
          #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 0))
       (define ht-bs
         (step-squad-micro! reg-ht (make-squad-ability-state) fp-ht (list sv-ht) bud-ht (make-order-ledger)
                            #:ally-upgrades '(psi-storm)))
       (for ([b (in-list ht-bs)])
         (when (memq (tactical-command-batch-kind b) '(batch-attack-unit batch-attack-pos))
           (check-false (or (memv 8091 (tactical-command-batch-unit-tags b))
                            (memv 8092 (tactical-command-batch-unit-tags b))
                            (memv 8093 (tactical-command-batch-unit-tags b)))
                        (format "HighTemplar in ~a must NEVER receive 6.0t forward Attack vs armed ranged enemies" st-sym))
           (check-true (>= (length (tactical-command-batch-unit-tags b)) 4)
                       "Non-caster forward Attack cohort preserves >=4 unit batching when live-combat >= 8")))
       (for ([ht-id (in-list '(8091 8092 8093))])
         (define mv-b
           (findf (lambda (b)
                    (and (eq? (tactical-command-batch-kind b) 'batch-move)
                         (memv ht-id (tactical-command-batch-unit-tags b))))
                  ht-bs))
         (check-not-false mv-b (format "<75e HighTemplar ~a in ~a receives rear caster leash batch-move" ht-id st-sym))
         (check-true (and (< (tactical-command-batch-target-x mv-b) 82.5)
                          (>= (d2 89.5 80.0
                                  (tactical-command-batch-target-x mv-b)
                                  (tactical-command-batch-target-y mv-b))
                              10.5))
                     "<75e HighTemplar rear leash holds >=10.5t clear of armed enemies and behind frontline buffers"))))

   (test-case "W42-5c: Worker-rush same-plateau <=15.5t sticky focus vs low-ground <=13.0t ramp leash, <=7.5t 24f pocket debounce, and <=10.5t off-screen home-defense clamp"
     (define hx 38.5)
     (define hy 141.5)
     (define hz 12.0)
     (define drones-8
       (for/list ([i (in-range 8)])
         (mk-unit (+ 9001 i) 'drone 37.5 (- 136.0 (* 0.2 i)) #:z hz #:order-ab 16)))
     ;; 1. Same high-ground plateau (z=12.0, |dz|=0.0 < 0.45) at 14.8t (35.5, 127.0) -> focus-ee SELECTED (closes 13.6..15.5t dead-zone!)
     (define probe-crest-same-z (mk-unit 9901 'probe 35.5 127.0 #:hp 20.0 #:shield 15.0 #:z 12.0))
     (define fp-crest
       (build-frame-perception 1200 drones-8 (list (mk-bldg 9000 'hatchery hx hy #:z hz))
                               (list probe-crest-same-z) '() #:race 'Zerg))
     (define bud-crest
       (make-default-fairplay-tactical-budget
        #:frame 1200 #:cam-x 37.0 #:cam-y 133.0 #:camera-fixated? #t
        #:focused-squad-id 'home-defense #:max-onscreen-batches 4 #:max-offscreen-batches 1))
     (define sq-crest (hash-ref (squad-registry-squads (make-squad-registry)) 'home-defense))
     (define gnd-crest (fp-grid-query-radius (frame-perception-enemy-all-grid fp-crest) 36.5 131.0 16.0))
     (define picked-crest (select-sticky-worker-rush-enemy sq-crest 1200 bud-crest 37.5 135.3 gnd-crest hx hy hz))
     (check-not-false picked-crest "Same-plateau Probe at 14.8t (<=15.5t, |dz|<0.45) is focus-targeted")
     (check-equal? (fp-entry-tag picked-crest) 9901)

     ;; 2. Ramp slope / low-ground (z=10.6, |dz|=1.4 >= 0.45) at 14.0t (>13.0t) -> rejected (#f), and pocket hold debounces >=24f!
     (define probe-slope-low-z (mk-unit 9901 'probe 35.5 127.8 #:hp 20.0 #:shield 15.0 #:z 10.6))
     (define fp-slope
       (build-frame-perception 1208 drones-8 (list (mk-bldg 9000 'hatchery hx hy #:z hz))
                               (list probe-slope-low-z) '() #:race 'Zerg))
     (define gnd-slope (fp-grid-query-radius (frame-perception-enemy-all-grid fp-slope) 36.5 131.0 16.0))
     (check-false (select-sticky-worker-rush-enemy sq-crest 1208 bud-crest 37.5 135.3 gnd-slope hx hy hz)
                  "Lower-elevation ramp Probe at 14.0t (>13.0t, |dz|>=0.45) must NOT lure workers down ramp")
     (define reg-pock (make-squad-registry))
     (define hd-pock (hash-ref (squad-registry-squads reg-pock) 'home-defense))
     (set-squad-record-state! hd-pock 'commit)
     (set-squad-record-anchor-x! hd-pock hx)
     (set-squad-record-anchor-y! hd-pock hy)
     (hash-set! (squad-registry-tether-map reg-pock) 0 (hasheq 'base-x hx 'base-y hy))
     (define d8-tags (map (lambda (u) (hash-ref u 'id)) drones-8))
     (for ([t (in-list d8-tags)]) (hash-set! (squad-registry-tag-owner reg-pock) t 'home-defense))
     (define sv-pock (squad-view 'home-defense 'commit d8-tags #f 37.5 135.3 8.0 #f))
     (define bs-1208 (step-squad-micro! reg-pock (make-squad-ability-state) fp-slope (list sv-pock)
                                        (struct-copy fairplay-tactical-budget bud-crest [frame 1208] [cam-y 138.0])
                                        (make-order-ledger)))
     (define pock-b (findf (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-attack-pos)) bs-1208))
     (check-not-false pock-b)
     (check-true (<= (d2 hx hy (tactical-command-batch-target-x pock-b) (tactical-command-batch-target-y pock-b)) 7.5))
     ;; +8f (<24f) with <2.0t shift emits ZERO swing-cancel reissue!
     (define bs-1216 (step-squad-micro! reg-pock (make-squad-ability-state)
                                        (build-frame-perception 1216 drones-8 (list (mk-bldg 9000 'hatchery hx hy #:z hz))
                                                                (list (mk-unit 9901 'probe 35.8 127.6 #:z 10.6)) '() #:race 'Zerg)
                                        (list sv-pock)
                                        (struct-copy fairplay-tactical-budget bud-crest [frame 1216] [cam-y 138.0])
                                        (make-order-ledger)))
     (check-equal? bs-1216 '() "Inner-pocket hold debounces >=24f (<2.0t delta) so melee swings never cancel mid-windup")

     ;; 3. Off-screen 'home-defense clamp <=10.5t of (home-x, home-y) & 28.0t 'batch-attack-pos (Probes at 24.5t, objective at 25.7t)
     (set-squad-record-objective-x! hd-pock 35.0)
     (set-squad-record-objective-y! hd-pock 116.0)
     (set-squad-record-state! hd-pock 'stage)
     (set-squad-record-state-entered-frame! hd-pock 1300)
     (define probes-24t
       (for/list ([i (in-range 6)])
         (mk-unit (+ 9951 i) 'probe 35.5 (+ 117.0 (* 0.3 i)) #:z 8.0)))
     (define fp-off24
       (build-frame-perception 1310 drones-8 (list (mk-bldg 9000 'hatchery hx hy #:z hz))
                               probes-24t '() #:race 'Zerg))
     (define bud-glance
       (make-default-fairplay-tactical-budget
        #:frame 1310 #:cam-x 96.0 #:cam-y 96.0 #:camera-fixated? #t
        #:focused-squad-id #f #:max-onscreen-batches 2 #:max-offscreen-batches 2))
     (define off24-bs
       (step-squad-micro! reg-pock (make-squad-ability-state) fp-off24
                          (list (squad-view 'home-defense 'stage d8-tags #f 37.5 135.3 8.0 #f))
                          bud-glance (make-order-ledger)))
     (define off24-hd (findf (lambda (b) (eq? (tactical-command-batch-squad-id b) 'home-defense)) off24-bs))
     (check-not-false off24-hd "Off-screen home-defense emits clamped defensive batch during camera glance")
     (check-equal? (tactical-command-batch-kind off24-hd) 'batch-attack-pos
                   "Enemy rushers at 24.5t (<=28.0t) keep weapons ON ('batch-attack-pos), never passive 'batch-move")
     (check-true (<= (d2 hx hy (tactical-command-batch-target-x off24-hd) (tactical-command-batch-target-y off24-hd)) 10.5)
                 "Off-screen worker-rush 'home-defense clamps target to <=10.5t of (home-x, home-y)"))

   ;; --------------------------------------------------------------------------
   ;; 6. Wave 43 Fixes: W43-P0-4, W43-P0-2 & W43-P0-1B
   ;; --------------------------------------------------------------------------
   (test-case "W43-6a: unit-mode-micro <0.45x splash-safe check rejects 1 Marauder vs 1 Chargelot, redirects to safe structure, and emits 36f-debounced 390 unsiege on melee overrun"
     (define tank-sg (mk-unit 10001 'siege-tank-sieged 70.0 70.0))
     (define ally-mrd (mk-unit 10011 'marauder 75.0 70.0))
     (define ally-mar (mk-unit 10012 'marine 75.0 70.4))
     (define e-zlot (mk-unit 10901 'zealot 75.2 70.0))
     (define e-mars-3
       (list (mk-unit 10911 'marine 79.0 69.7)
             (mk-unit 10912 'marine 79.0 70.0)
             (mk-unit 10913 'marine 79.0 70.3)))
     (define ally-mar-far (mk-unit 10013 'marine 78.6 70.0))
     ;; 2.0 == 2.0 (1 Marauder hugging 1 Chargelot) MUST be rejected (< 0.45 * 2.0 = 0.90 fails!)
     (check-false (siege-tank-target-safe? tank-sg e-zlot (list tank-sg ally-mrd) (list e-zlot))
                  "1 Marauder (2.0) hugging 1 Chargelot (2.0) must fail <0.45x splash safety")
     ;; 1 Marine (1.0) vs 3 enemy Marines (3.0 -> 0.45 * 3.0 = 1.35) passes (<0.45x)
     (check-true (siege-tank-target-safe? tank-sg (car e-mars-3) (list tank-sg ally-mar-far) e-mars-3)
                 "1 Marine (1.0) vs 3 enemy Marines (3.0) passes <0.45x splash safety")

     ;; Structure redirect FIRST when all in-range units fail splash check (both fp and non-fp paths)
     (define safe-pylon (mk-bldg 10950 'pylon 80.5 70.0 #:hp 200.0 #:sh 200.0))
     (define fp-redir
       (build-frame-perception 4000 (list tank-sg ally-mrd) '() (list e-zlot) (list safe-pylon) #:race 'Terran))
     (define acts-redir
       (step-unit-mode-micro! (list tank-sg ally-mrd) (list e-zlot safe-pylon)
                              #:tracker (make-unit-mode-tracker) #:current-frame 4000 #:perception fp-redir))
     (check-not-false (member '(attack-unit 10001 10950) acts-redir)
                      "Sieged Tank redirects fire onto splash-safe enemy structure in [2..13]t instead of unsieging")

     ;; Melee overrun (<=5.5t Chargelot hugging Marauder, 0 safe backline unit/structure) -> MORPH_UNSIEGE (390) w/ 36f debounce
     (define tr-ov (make-unit-mode-tracker))
     (define fp-ov
       (build-frame-perception 4100 (list tank-sg ally-mrd ally-mar) '() (list e-zlot) '() #:race 'Terran))
     (define acts-ov1
       (step-unit-mode-micro! (list tank-sg ally-mrd ally-mar) (list e-zlot)
                              #:tracker tr-ov #:current-frame 4100 #:perception fp-ov))
     (check-not-false (member '(cast-spell 10001 unsiege-mode) acts-ov1)
                      "Melee overrun with 0 safe targets emits unsiege-mode (MORPH_UNSIEGE 390)")
     (define dirs-ov-nofp (plan-siege-tank-targets (list tank-sg ally-mrd) (list e-zlot) #:only-on-splash-risk? #t))
     (check-equal? (unit-mode-directive-ability-id (car dirs-ov-nofp)) 390)
     ;; Debounced within <36f (+20f = 4120)
     (define acts-ov-deb
       (step-unit-mode-micro! (list tank-sg ally-mrd ally-mar) (list e-zlot)
                              #:tracker tr-ov #:current-frame 4120 #:perception fp-ov))
     (check-false (member '(cast-spell 10001 unsiege-mode) acts-ov-deb)
                  "36f debounce suppresses duplicate melee-overrun unsiege within 36 frames"))

   (test-case "W43-6b: 15..25t >=160f out-of-range SiegeTankSieged unsiege (<=50% 96f leapfrog vs 100% clear) and >13.0t rooted point Attack-Move strip"
     (define (mk-idle-tank id x y)
       (hash-set (mk-unit id 'siege-tank-sieged x y) 'sieged-idle-frames 180))
     (define tanks-4
       (list (mk-idle-tank 11001 70.0 79.0)
             (mk-idle-tank 11002 71.0 79.5)
             (mk-idle-tank 11003 73.0 80.0)
             (mk-idle-tank 11004 74.0 80.5)))
     (define t-tags '(11001 11002 11003 11004))
     (define sv-c (squad-view 'main-army 'commit t-tags #f 72.0 79.75 12.0 #f))
     ;; (1) Enemy SiegeTankSieged at 19.0t (in 13.2..24.0t dead-zone): unsieges rearmost <=50% (2/4) & holds 96f cadence
     (define e-tank-19t (mk-unit 11901 'siege-tank-sieged 91.0 80.0))
     (define fp-dz-threat
       (build-frame-perception 5000 tanks-4 (list (mk-bldg 11000 'command-center 32.0 32.0))
                               (list e-tank-19t) '() #:race 'Terran))
     (define ab-st1 (make-squad-ability-state))
     (define bud-dz
       (make-default-fairplay-tactical-budget
        #:frame 5000 #:cam-x 74.0 #:cam-y 80.0 #:camera-fixated? #t
        #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 0))
     (define-values (bs-lf1 _act1)
       (step-squad-abilities! ab-st1 fp-dz-threat sv-c bud-dz (make-order-ledger) #:push-target-xy '(91.0 . 80.0)))
     (define uns-lf1 (findf (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'unsiege)) bs-lf1))
     (check-not-false uns-lf1 "15..25t dead-zone Tanks (>=160f idle) unsiege rearmost wave in 'commit")
     (check-equal? (sort (tactical-command-batch-unit-tags uns-lf1) <) '(11001)
                   "Rearmost <=40% (1/4) unsiege while front >=60% (3/4) keep siege overwatch vs 19t enemy Tank")
     (define-values (bs-lf-cd _act2)
       (step-squad-abilities! ab-st1 fp-dz-threat sv-c
                              (struct-copy fairplay-tactical-budget bud-dz [frame 5048])
                              (make-order-ledger) #:push-target-xy '(91.0 . 80.0)))
     (check-false (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'unsiege)) bs-lf-cd)
                  "96f leapfrog cadence blocks second unsiege wave at +48f")

     ;; (2) 0 enemy siege/combat threats in 24.0t (only unarmed enemy Supply Depot at 19.0t): 100% (4/4) unsiege!
     (define fp-dz-clear
       (build-frame-perception 5200 tanks-4 (list (mk-bldg 11000 'command-center 32.0 32.0))
                               '() (list (mk-bldg 11950 'supply-depot 91.0 80.0 #:hp 400.0)) #:race 'Terran))
     (define-values (bs-clr _act3)
       (step-squad-abilities! (make-squad-ability-state) fp-dz-clear sv-c
                              (struct-copy fairplay-tactical-budget bud-dz [frame 5200])
                              (make-order-ledger) #:push-target-xy '(91.0 . 80.0)))
     (define uns-clr (findf (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'unsiege)) bs-clr))
     (check-not-false uns-clr)
     (check-equal? (length (tactical-command-batch-unit-tags uns-clr)) 4
                   "100% of out-of-range Tanks unsiege when 0 enemy siege/combat threats sit in 24.0t")

     ;; (3) Strip immobile siege-tank-sieged, lurker-mp-burrowed & liberator-ag from >13.0t point Attack-Move batches
     (define rooted-3
       (list (mk-unit 11101 'siege-tank-sieged 70.0 79.0)
             (mk-unit 11102 'lurker-mp-burrowed 70.0 80.0)
             (mk-unit 11103 'liberator-ag 70.0 81.0 #:flying? #t)))
     (define mobile-6
       (for/list ([i (in-range 6)]) (mk-unit (+ 11111 i) 'marine 72.0 (+ 79.0 (* 0.4 i)))))
     (define all-mix (append rooted-3 mobile-6))
     (define mix-tags (map (lambda (u) (hash-ref u 'id)) all-mix))
     (define fp-strip
       (build-frame-perception 5300 all-mix (list (mk-bldg 11100 'command-center 32.0 32.0)) '() '() #:race 'Terran))
     (define reg-st (make-squad-registry))
     (define msq-st (hash-ref (squad-registry-squads reg-st) 'main-army))
     (set-squad-record-state! msq-st 'stage)
     (set-squad-record-anchor-x! msq-st 96.0)
     (set-squad-record-anchor-y! msq-st 80.0)
     (set-squad-record-objective-x! msq-st 120.0)
     (set-squad-record-objective-y! msq-st 80.0)
     (set-squad-record-verdict! msq-st (sim-verdict 100.0 0.0 2.0 0.9 0.0 0.0 #f 'commit 0))
     (for ([t (in-list mix-tags)]) (hash-set! (squad-registry-tag-owner reg-st) t 'main-army))
     (define sv-st (squad-view 'main-army 'stage mix-tags #f 71.3 80.0 21.0 #f))
     ;; On-screen 'stage reposition >13.0t (70.0 -> 96.0 = 26.0t) AND off-screen 'commit >13.0t
     (define bs-on-strip
       (step-squad-micro! reg-st (make-squad-ability-state) fp-strip (list sv-st)
                          (make-default-fairplay-tactical-budget
                           #:frame 5300 #:cam-x 72.0 #:cam-y 80.0 #:camera-fixated? #t
                           #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 2)
                          (make-order-ledger)))
     (define atk-on-b (findf (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-attack-pos)) bs-on-strip))
     (check-not-false atk-on-b "Mobile Marines still receive >13.0t point Attack-Move batch")
     (for ([b (in-list bs-on-strip)]
           #:when (eq? (tactical-command-batch-kind b) 'batch-attack-pos))
       (for ([rt (in-list '(11101 11102 11103))])
         (check-false (memv rt (tactical-command-batch-unit-tags b))
                      "Immobile rooted SiegeTank/LurkerBurrowed/LiberatorAG stripped from >13.0t point Attack-Move"))))

   (test-case "W43-6c: compute-convoy-anchor-paced-target bypasses 6.8t slow Tank/Thor leash when believed-enemy-army-supply < 6.0 and ally-army-supply >= 40.0"
     (define slow-anchors
       (list (mk-unit 12001 'siege-tank 65.0 79.5)
             (mk-unit 12002 'thor 65.0 80.5)))
     (define fast-sweepers
       (append (for/list ([i (in-range 10)]) (mk-unit (+ 12011 i) 'marine 72.0 (+ 78.0 (* 0.4 i))))
               (for/list ([i (in-range 6)]) (mk-unit (+ 12031 i) 'viking-fighter 73.0 (+ 78.5 (* 0.5 i)) #:flying? #t))
               (for/list ([i (in-range 3)]) (mk-unit (+ 12041 i) 'battlecruiser 73.5 (+ 79.0 i) #:flying? #t))))
     (define sweep-units (append slow-anchors fast-sweepers))
     (define sweep-tags (map (lambda (u) (hash-ref u 'id)) sweep-units))
     ;; Ally army supply = 3 + 6 + 10 + 12 + 18 = 49.0 >= 40.0; enemy has only 1 Marine (1.0 < 6.0) + buildings
     (define fp-zero-army
       (build-frame-perception 14000 sweep-units (list (mk-bldg 12000 'command-center 32.0 32.0))
                               (list (mk-unit 12901 'marine 140.0 140.0))
                               (list (mk-bldg 12950 'barracks 142.0 140.0)) #:race 'Terran))
     (check-false (compute-convoy-anchor-paced-target fp-zero-army 'main-army 'commit sweep-tags 142.0 140.0 32.0 32.0)
                  "Bypasses 6.8t Tank/Thor convoy leash when enemy army < 6.0 and ally army >= 40.0")
     ;; Negative guard: when enemy army supply >= 6.0 (4 Marauders = 8.0 supply at far base), convoy leash stays active!
     (define fp-has-army
       (build-frame-perception 14050 sweep-units (list (mk-bldg 12000 'command-center 32.0 32.0))
                               (for/list ([i (in-range 4)]) (mk-unit (+ 12911 i) 'marauder 140.0 (+ 139.0 i)))
                               '() #:race 'Terran))
     (check-not-false (compute-convoy-anchor-paced-target fp-has-army 'main-army 'commit sweep-tags 142.0 140.0 32.0 32.0)
                      "Preserves 6.8t convoy leash when enemy army supply >= 6.0"))

   (test-case "W43-6d: Weaponless Viper/Infestor Attack-Move exclusion & >=11.2t rear Move leash, ZvP Abduct (2067), >=2.8t friendly-safe OracleStasisTrap & FP-4a drill-patch filter"
     ;; (1) Weaponless Viper & Infestor NEVER receive Attack-Move / Attack-Unit and receive >=10.5..11.2t rear Move leash
     (define hydras-8
       (for/list ([i (in-range 8)]) (mk-unit (+ 13001 i) 'hydralisk 84.0 (+ 78.6 (* 0.4 i)) #:cd 0.0)))
     (define z-casters-3
       (list (mk-unit 13091 'viper 83.2 79.5 #:energy 50.0 #:flying? #t #:order-ab 23)
             (mk-unit 13092 'viper 83.2 80.0 #:energy 60.0 #:flying? #t)
             (mk-unit 13093 'infestor 83.2 80.5 #:energy 55.0 #:order-ab 23)))
     (define protoss-es
       (list (mk-unit 13901 'immortal 90.5 79.5)
             (mk-unit 13902 'immortal 90.5 80.5)
             (mk-unit 13903 'colossus 92.0 80.0)
             (mk-unit 13904 'stalker 89.8 79.2)
             (mk-unit 13905 'stalker 89.8 80.8)))
     (define fp-zc
       (build-frame-perception 9000 (append hydras-8 z-casters-3)
                               (list (mk-bldg 13000 'hatchery 32.0 32.0))
                               protoss-es '() #:race 'Zerg))
     (for ([st-sym (in-list '(commit stage))])
       (define reg-zc (make-squad-registry))
       (define msq-zc (hash-ref (squad-registry-squads reg-zc) 'main-army))
       (set-squad-record-state! msq-zc st-sym)
       (set-squad-record-anchor-x! msq-zc 84.0)
       (set-squad-record-anchor-y! msq-zc 80.0)
       (set-squad-record-objective-x! msq-zc 91.0)
       (set-squad-record-objective-y! msq-zc 80.0)
       (define zc-tags (map (lambda (u) (hash-ref u 'id)) (append hydras-8 z-casters-3)))
       (for ([t (in-list zc-tags)]) (hash-set! (squad-registry-tag-owner reg-zc) t 'main-army))
       (define sv-zc (squad-view 'main-army st-sym zc-tags #f 83.8 80.0 25.0 #f))
       (define zc-bs
         (step-squad-micro! reg-zc (make-squad-ability-state) fp-zc (list sv-zc)
                            (make-default-fairplay-tactical-budget
                             #:frame 9000 #:cam-x 84.0 #:cam-y 80.0 #:camera-fixated? #t
                             #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 0)
                            (make-order-ledger)))
       (for ([b (in-list zc-bs)])
         (when (memq (tactical-command-batch-kind b) '(batch-attack-unit batch-attack-pos))
           (for ([cid (in-list '(13091 13092 13093))])
             (check-false (memv cid (tactical-command-batch-unit-tags b))
                          (format "Weaponless Viper/Infestor ~a in ~a must NEVER enter Attack batch" cid st-sym)))))
       (for ([cid (in-list '(13091 13092 13093))])
         (define cmv
           (findf (lambda (b) (and (eq? (tactical-command-batch-kind b) 'batch-move)
                                   (memv cid (tactical-command-batch-unit-tags b))))
                  zc-bs))
         (check-not-false cmv (format "Viper/Infestor ~a in ~a receives rear-leash Move escort" cid st-sym))
         (check-true (and (< (tactical-command-batch-target-x cmv) 82.0)
                          (>= (d2 89.8 80.0 (tactical-command-batch-target-x cmv) (tactical-command-batch-target-y cmv)) 10.5))
                     "Viper/Infestor rear leash holds >=10.5..11.2t clear of armed enemies and 3.0t behind Hydras")))

     ;; (2) ZvP >=75e Viper Abduct (2067) yanks Immortal/Colossus/Tempest anchors instead of Stalker BlindingCloud or passive walk
     (define vip-zvp (mk-unit 13201 'viper 80.0 80.0 #:energy 135.0 #:flying? #t))
     (define hydras-4 (for/list ([i (in-range 4)]) (mk-unit (+ 13211 i) 'hydralisk 83.0 (+ 79.0 (* 0.6 i)))))
     (define zvp-enemies
       (list (mk-unit 13921 'stalker 90.0 79.6)
             (mk-unit 13922 'stalker 90.0 80.4)
             (mk-unit 13923 'immortal 91.5 79.5)
             (mk-unit 13924 'colossus 92.2 80.0)
             (mk-unit 13925 'tempest 93.0 79.0 #:flying? #t)
             (mk-unit 13926 'tempest 93.0 81.0 #:flying? #t)))
     (define zvp-dirs
       (plan-zerg-spellcaster-micro (cons vip-zvp hydras-4) zvp-enemies #:current-frame 9500))
     (check-equal? (length zvp-dirs) 1)
     (check-equal? (spell-directive-ability (car zvp-dirs)) 'abduct
                   "ZvP >=75e Viper actively yanks Protoss Colossus/Tempest/Immortal anchor instead of clouding Stalkers")
     (check-not-false (memv (spell-directive-target-tag (car zvp-dirs)) '(13923 13924 13925 13926)))

     ;; (3) Friendly-safe OracleStasisTrap checks >=2.8t clearance from friendly Zealots/Immortals engaging
     (define ora-80 (mk-unit 13301 'oracle 62.0 32.0 #:energy 80.0 #:flying? #t))
     (define e-roaches (for/list ([i (in-range 3)]) (mk-unit (+ 13931 i) 'roach 74.0 (+ 31.5 (* 0.5 i)))))
     (define nex-pair (list (mk-bldg 13310 'nexus 32.0 32.0) (mk-bldg 13311 'nexus 58.0 32.0)))
     (define zealot-at-choke (mk-unit 13320 'zealot 64.0 32.0))
     (define ward-blocked
       (plan-protoss-spellcaster-micro (list ora-80 zealot-at-choke) e-roaches
                                       #:claims (make-spell-claims) #:current-frame 6000
                                       #:ally-buildings nex-pair #:choke-points '((64.0 . 32.0))
                                       #:home-x 32.0 #:home-y 32.0 #:natural-x 58.0 #:natural-y 32.0
                                       #:enemy-base-x 160.0 #:enemy-base-y 160.0))
     (for ([d (in-list ward-blocked)] #:when (eq? (spell-directive-ability d) 'stasis-ward))
       (check-true (>= (d2 64.0 32.0 (spell-directive-target-x d) (spell-directive-target-y d)) 2.8)
                   "OracleStasisTrap must never be planted within <2.8t of friendly Zealot/Immortal"))

     ;; (4) select-mineral-walk-drill-patch filters to <=13.5t of own Main/Nat TH and >19.5t from any enemy TH (FP-4a)
     (define (mk-min id x y) (hasheq 'id id 'tag id 'type 'mineral-field 'x x 'y y 'mineral-contents 1500))
     (define bud-min
       (make-default-fairplay-tactical-budget #:frame 1500 #:cam-x 36.0 #:cam-y 36.0 #:camera-fixated? #t))
     (define m-safe (mk-min 13401 26.0 32.0))  ;; 6.0t <= 13.5t of own Main (32,32) and >19.5t of enemy TH
     (define m-far  (mk-min 13402 45.8 32.0))  ;; 13.8t > 13.5t of own Main -> rejected
     (define m-eth  (mk-min 13403 38.0 32.0))  ;; 12.0t <= 19.5t of proxy enemy TH (50,32) -> rejected
     ;; The wire supplies zero mineral contents on every other neutral.
     ;; Put them farther from the attacker so an eligible impostor wins.
     (define gas (hasheq 'id 13404 'type 'space-platform-geyser 'x 25.5 'y 32.0
                         'mineral-contents 0 'vespene-contents 2250))
     (define empty (hash-set (mk-min 13405 25.5 32.0) 'mineral-contents 0))
     (define rock (hash-set* gas 'type 'destructible-rock 'minerals 0 'id 13406))
     (define (pick neutrals)
       (select-mineral-walk-drill-patch neutrals bud-min 32.0 32.0 40.0 32.0))
     (check-false (pick (list gas empty rock)))
     (for ([patch (in-list (list m-safe (hash-set (hash-remove m-safe 'mineral-contents) 'minerals 5)))])
       (check-equal? (pick (list gas empty rock patch)) (vector 13401 26.0 32.0))
       (check-equal? (pick (list patch rock empty gas)) (vector 13401 26.0 32.0)))
     (define picked-min
       (select-mineral-walk-drill-patch (list m-safe m-far m-eth) bud-min 32.0 32.0 40.0 32.0
                                        #:own-main-nat-pts '((32.0 . 32.0))
                                        #:enemy-th-pts '((50.0 . 32.0))))
     (check-not-false picked-min)
     (check-equal? (vector-ref picked-min 0) 13401
                   "Drill-patch filter selects only mineral patch <=13.5t of own Main/Nat and >19.5t from enemy TH"))

   ;; --------------------------------------------------------------------------
   ;; 7. Wave 44 Lane 3: Mixed Convoy Pacing, Supply-Quantum Reinforce, Caster/Home Leash & 24x18 Camera
   ;; --------------------------------------------------------------------------
   (test-case "A paced march clears the end of a cliff before crossing it"
     (define (march x y walk [extra '()])
       (define fp
         (build-frame-perception 4800
           (list* (mk-unit 801 'stalker x y) (mk-unit 802 'zealot (+ x 1.0) y) extra)
           '() '() '() #:race 'Protoss #:map-grids (hash 'pathing-ref walk)))
       (compute-convoy-anchor-paced-target fp 'main-army 'commit
                                           (append '(801 802) (map (lambda (u) (hash-ref u 'id)) extra))
                                           36.0 80.0 172.0 80.0))
     (define (clear x y) #t)
     (check-equal? (march 128.0 80.0 clear) (march 128.0 80.0 #f))
     (define second-anchor (list (mk-unit 803 'stalker 128.0 81.0)))
     (define (rock x y) (not (and (= x 124) (<= y 84))))
     (check-not-equal? (march 128.0 80.0 rock) (march 128.0 80.0 clear))
     ;; A building can occupy the objective. Its edge remains reachable
     ;; from the escort, unless a separate wall cuts off that approach.
     (define (occupied x y)
       (and (rock x y) (not (and (<= 34 x 38) (<= 78 y 82)))))
     (check-not-equal? (march 128.0 80.0 occupied) (march 128.0 80.0 clear))
     (define (sealed x y)
       (and (occupied x y) (not (= x 40))))
     (check-equal? (march 128.0 80.0 sealed) (march 128.0 80.0 clear))
     (check-equal? (march 128.0 80.0 rock second-anchor)
                   (march 128.0 80.0 clear second-anchor))
     ;; Only the snapped minimap click at (120,81) is blocked.
     (define (islet x y) (not (and (= x 120) (= y 81))))
     (check-not-equal? (march 128.0 80.0 islet) (march 128.0 80.0 clear))
     (for ([side '(-1 1)])
       ;; The straight click is walkable but the line to it crosses rock.
       (define (walk x y) (not (and (<= 123 x 125) (<= (* side (- y 80)) 4))))
       (define end
         (for/fold ([p '(128.0 . 80.0)]) ([_ (in-range 4)] #:break (< (car p) 120.0))
           (define v (march (car p) (cdr p) walk))
           (check-not-false v)
           (define x (vector-ref v 0))
           (define y (vector-ref v 1))
           (check-true (<= (sqrt (+ (sqr (- x (car p))) (sqr (- y (cdr p))))) 9.0))
           (for ([n (in-range 1 21)])
             (define f (/ n 20.0))
             (check-true (walk (exact-floor (+ (car p) (* f (- x (car p)))))
                               (exact-floor (+ (cdr p) (* f (- y (cdr p))))))))
           (cons x y)))
       (check-true (< (car end) 120.0))))

   (test-case "W44-7a: Mixed air/ground convoy anchors on ground core, ignores unarmed structures, & requires anchor/45% contact release"
     (define gnd-core
       (append (for/list ([i (in-range 8)]) (mk-unit (+ 14001 i) 'roach 70.0 (+ 79.0 (* 0.25 i))))
               (for/list ([i (in-range 6)]) (mk-unit (+ 14021 i) 'hydralisk 71.0 (+ 79.0 (* 0.3 i))))))
     (define cliff-flyers
       (list (mk-unit 14051 'brood-lord 96.0 79.5 #:flying? #t)
             (mk-unit 14052 'brood-lord 96.0 80.5 #:flying? #t)
             (mk-unit 14053 'viper 95.0 80.0 #:energy 120.0 #:flying? #t)))
     (define lone-ling (mk-unit 14061 'zergling 106.0 80.0))
     (define mix-units (append gnd-core cliff-flyers (list lone-ling)))
     (define mix-tags (map (lambda (u) (hash-ref u 'id)) mix-units))
     ;; Unarmed Pylon/Nexus at 10..12t from ground core + armed Stalkers at 10t from lone Zergling (46t from ground core!)
     (define e-stk-4 (for/list ([i (in-range 4)]) (mk-unit (+ 14901 i) 'stalker 116.0 (+ 79.0 (* 0.5 i)))))
     (define e-unarmed (list (mk-bldg 14951 'pylon 80.0 80.0 #:hp 200.0 #:sh 200.0)
                             (mk-bldg 14952 'nexus 82.0 80.0 #:hp 1000.0 #:sh 1000.0)))
     (define fp-mix
       (build-frame-perception 12000 mix-units (list (mk-bldg 14000 'hatchery 32.0 32.0)) e-stk-4 e-unarmed #:race 'Zerg))
     (define pace-v
       (compute-convoy-anchor-paced-target fp-mix 'main-army 'commit mix-tags 140.0 80.0 32.0 32.0))
     (check-not-false pace-v "Unarmed Pylon/Nexus & 1 lone Zergling in 16t must NOT drop mixed air/ground convoy leash")
     (check-true (< (abs (- (vector-ref pace-v 2) 70.43)) 1.5)
                 "Mixed air/ground convoy anchors (anc-x, anc-y) on Roach/Hydra ground core, NOT cliff-flying BroodLords")
     (check-true (vector-ref pace-v 4) "Cliff-flying BroodLords/Viper >9.0t ahead of ground core mark overextended? = #t")
     ;; Once armed Stalkers close within <=18.0t of ground anchor core @(86, 80), convoy leash releases (#f)!
     (define fp-close
       (build-frame-perception 12020 mix-units (list (mk-bldg 14000 'hatchery 32.0 32.0))
                               (for/list ([i (in-range 4)]) (mk-unit (+ 14901 i) 'stalker 86.0 (+ 79.0 (* 0.5 i))))
                               e-unarmed #:race 'Zerg))
     (check-false (compute-convoy-anchor-paced-target fp-close 'main-army 'commit mix-tags 140.0 80.0 32.0 32.0)
                  "Anchor core within <=18.0t of armed enemy Stalkers releases convoy march leash"))

   (test-case "W44-7b: Supply-quantum reinforce-staging dispatches >=6.0-sup 2..3-tag cohorts via batched Move while holding 1-tag/<6-sup"
     (define main-stks (for/list ([i (in-range 8)]) (mk-unit (+ 15001 i) 'stalker 110.0 (+ 109.0 (* 0.25 i)))))
     (define m-tags (map (lambda (u) (hash-ref u 'id)) main-stks))
     (define immos-2 (list (mk-unit 15101 'immortal 40.0 40.0) (mk-unit 15102 'immortal 40.8 40.0))) ; 8.0 >= 6.0 sup!
     (define fp-r2
       (build-frame-perception 6000 (append main-stks immos-2) (list (mk-bldg 15000 'nexus 32.0 32.0)) '() '() #:race 'Protoss))
     (define reg-r2 (make-squad-registry))
     (define rsq (hash-ref (squad-registry-squads reg-r2) 'reinforce-staging))
     (set-squad-record-state! rsq 'commit)
     (set-squad-record-objective-x! rsq 45.0)
     (set-squad-record-objective-y! rsq 40.0)
     (for ([t (in-list m-tags)]) (hash-set! (squad-registry-tag-owner reg-r2) t 'main-army))
     (for ([t (in-list '(15101 15102))]) (hash-set! (squad-registry-tag-owner reg-r2) t 'reinforce-staging))
     (define sv-m (squad-view 'main-army 'stage m-tags #f 110.0 110.0 16.0 #f))
     (define sv-r2 (squad-view 'reinforce-staging 'commit '(15101 15102) #f 40.4 40.0 8.0 #f))
     (define bs-r2
       (step-squad-micro! reg-r2 (make-squad-ability-state) fp-r2 (list sv-m sv-r2)
                          (make-default-fairplay-tactical-budget
                           #:frame 6000 #:cam-x 42.0 #:cam-y 40.0 #:camera-fixated? #t
                           #:focused-squad-id 'reinforce-staging #:max-onscreen-batches 3 #:max-offscreen-batches 1)
                          (make-order-ledger)))
     (define rb-mv (findf (lambda (b) (eq? (tactical-command-batch-squad-id b) 'reinforce-staging)) bs-r2))
     (check-not-false rb-mv "2 Immortals (8.0 >= 6.0 sup) in reinforce-staging dispatch instead of freezing")
     (check-equal? (tactical-command-batch-kind rb-mv) 'batch-move "Sub-4 high-supply reinforce dispatches via batched Move")
     (check-equal? (length (tactical-command-batch-unit-tags rb-mv)) 2)
     ;; 1 lone Immortal (1 < 2 tags) MUST hold so single_unit_combat_pct <= 10%!
     (define fp-r1
       (build-frame-perception 6020 (append main-stks (list (car immos-2))) (list (mk-bldg 15000 'nexus 32.0 32.0)) '() '() #:race 'Protoss))
     (define bs-r1
       (step-squad-micro! reg-r2 (make-squad-ability-state) fp-r1
                          (list sv-m (squad-view 'reinforce-staging 'commit '(15101) #f 40.0 40.0 4.0 #f))
                          (make-default-fairplay-tactical-budget
                           #:frame 6020 #:cam-x 42.0 #:cam-y 40.0 #:camera-fixated? #t
                           #:focused-squad-id 'reinforce-staging #:max-onscreen-batches 3 #:max-offscreen-batches 0)
                          (make-order-ledger)))
     (check-false (findf (lambda (b) (eq? (tactical-command-batch-squad-id b) 'reinforce-staging)) bs-r1)
                  "Single 1-tag non-exempt unit in reinforce-staging still holds to protect FP-8 single-unit cap"))

   (test-case "W44-7c: Empty-enemy HT Attack-Move suppression, Sentry 2.5..3.5t aura pocket, <=18t TH leash & Queen <=9.5t Spore tether"
     ;; (1) HT Attack-Move suppression even when enemy-entries within 28t is empty!
     (define zlots-6 (for/list ([i (in-range 6)]) (mk-unit (+ 16001 i) 'zealot 70.0 (+ 79.0 (* 0.3 i)))))
     (define ht-40 (mk-unit 16091 'high-templar 69.0 80.0 #:energy 40.0))
     (check-true (high-templar-suppress-psi-blast? ht-40 (cons ht-40 zlots-6) '() '())
                 "HighTemplar suppresses Psi-Blast Attack-Move even when enemy-entries is empty and Storm unresearched")
     (define fp-htm (build-frame-perception 7000 (cons ht-40 zlots-6) (list (mk-bldg 16000 'nexus 32.0 32.0)) '() '() #:race 'Protoss))
     (define reg-htm (make-squad-registry))
     (define msq-htm (hash-ref (squad-registry-squads reg-htm) 'main-army))
     (set-squad-record-state! msq-htm 'stage)
     (set-squad-record-anchor-x! msq-htm 76.0)
     (set-squad-record-anchor-y! msq-htm 80.0)
     (set-squad-record-verdict! msq-htm (sim-verdict 100.0 0.0 2.0 0.9 0.0 0.0 #f 'commit 0))
     (define htm-tags (map (lambda (u) (hash-ref u 'id)) (cons ht-40 zlots-6)))
     (for ([t (in-list htm-tags)]) (hash-set! (squad-registry-tag-owner reg-htm) t 'main-army))
     (define bs-htm
       (step-squad-micro! reg-htm (make-squad-ability-state) fp-htm
                          (list (squad-view 'main-army 'stage htm-tags #f 69.8 80.0 14.0 #f))
                          (make-default-fairplay-tactical-budget
                           #:frame 7000 #:cam-x 72.0 #:cam-y 80.0 #:camera-fixated? #t
                           #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 0)
                          (make-order-ledger)))
     (for ([b (in-list bs-htm)] #:when (memq (tactical-command-batch-kind b) '(batch-attack-pos batch-attack-unit)))
       (check-false (memv 16091 (tactical-command-batch-unit-tags b))
                    "HighTemplar never receives point Attack-Move even with 0 enemies in 28t"))

     ;; (2) >=75e / GuardianShield-active Sentry held in 2.5..3.5t GuardianShield aura pocket behind front ground buffer (85.0 -> 82.0)
     (define fg-zlots (for/list ([i (in-range 4)]) (mk-unit (+ 16101 i) 'zealot 85.0 (+ 79.4 (* 0.4 i)))))
     (define sen-80 (hash-set (mk-unit 16191 'sentry 86.2 80.0 #:energy 80.0 #:cd 8.0) 'buffs '(18)))
     (define e-mars (for/list ([i (in-range 4)]) (mk-unit (+ 16901 i) 'marine 90.0 (+ 79.4 (* 0.4 i)))))
     (define reg-sn (make-squad-registry))
     (define msq-sn (hash-ref (squad-registry-squads reg-sn) 'main-army))
     (set-squad-record-state! msq-sn 'commit)
     (set-squad-record-objective-x! msq-sn 90.0)
     (set-squad-record-objective-y! msq-sn 80.0)
     (define sn-tags '(16101 16102 16103 16104 16191))
     (for ([t (in-list sn-tags)]) (hash-set! (squad-registry-tag-owner reg-sn) t 'main-army))
     (define bs-sn
       (step-squad-micro! reg-sn (make-squad-ability-state)
                          (build-frame-perception 7100 (cons sen-80 fg-zlots) (list (mk-bldg 16000 'nexus 32.0 32.0)) e-mars '() #:race 'Protoss)
                          (list (squad-view 'main-army 'commit sn-tags #f 85.2 80.0 10.0 #f))
                          (make-default-fairplay-tactical-budget
                           #:frame 7100 #:cam-x 86.0 #:cam-y 80.0 #:camera-fixated? #t
                           #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 0)
                          (make-order-ledger)))
     (define sn-mv (findf (lambda (b) (and (eq? (tactical-command-batch-kind b) 'batch-move)
                                           (memv 16191 (tactical-command-batch-unit-tags b))))
                          bs-sn))
     (check-not-false sn-mv ">=75e Sentry ahead of Zealots pulls back into 2.5..3.5t GuardianShield aura pocket")
     (check-true (<= 81.5 (tactical-command-batch-target-x sn-mv) 82.5)
                 "Sentry pocket target sits 2.5..3.5t behind front Zealot buffer (85.0 - 3.0 = 82.0)")

     ;; (3) Threatened-TownHall 18.0t combat leash & Queen <=9.5t Spore detection tether
     (define sole-hat (mk-bldg 16200 'hatchery 32.0 32.0 #:hp 900.0))
     (define spore-1 (mk-bldg 16201 'spore-crawler 35.0 32.0 #:hp 400.0))
     (define lings-4 (for/list ([i (in-range 4)]) (mk-unit (+ 16211 i) 'zergling 46.0 (+ 31.6 (* 0.25 i)))))
     (define probes-atk (for/list ([i (in-range 4)]) (mk-unit (+ 16921 i) 'probe 35.0 (+ 31.5 (* 0.3 i)))))
     (define probe-flee (mk-unit 16929 'probe 54.5 32.0)) ; 19.5t from Spore & 22.5t from Hatchery (>18.0t), closer to Lings!
     (define reg-th (make-squad-registry))
     (define hsq-th (hash-ref (squad-registry-squads reg-th) 'home-defense))
     (set-squad-record-state! hsq-th 'commit)
     (set-squad-record-objective-x! hsq-th 35.0)
     (set-squad-record-objective-y! hsq-th 32.0)
     (for ([t (in-list '(16211 16212 16213 16214))]) (hash-set! (squad-registry-tag-owner reg-th) t 'home-defense))
     (define bs-th
       (step-squad-micro! reg-th (make-squad-ability-state)
                          (build-frame-perception 2200 lings-4 (list sole-hat spore-1) (cons probe-flee probes-atk) '() #:race 'Zerg)
                          (list (squad-view 'home-defense 'commit '(16211 16212 16213 16214) #f 46.0 32.0 2.0 #f))
                          (make-default-fairplay-tactical-budget
                           #:frame 2200 #:cam-x 44.0 #:cam-y 32.0 #:camera-fixated? #t
                           #:focused-squad-id 'home-defense #:max-onscreen-batches 3 #:max-offscreen-batches 0)
                          (make-order-ledger)))
     (for ([b (in-list bs-th)])
       (check-not-equal? (tactical-command-batch-target-tag b) 16929
                         "Zerglings must NEVER chase fleeing Probe >18.0t from structures while sole Hatchery is attacked"))
     (define queens-2 (list (mk-unit 16301 'queen 47.5 31.8) (mk-unit 16302 'queen 47.5 32.2))) ; 12.5t > 9.5t from Spore @(35,32)
     (define cloak-banshee (hash-set (mk-unit 16941 'banshee 51.0 32.0 #:flying? #t) 'cloak 1))
     (for ([t (in-list '(16301 16302))]) (hash-set! (squad-registry-tag-owner reg-th) t 'home-defense))
     (define bs-qsp
       (step-squad-micro! reg-th (make-squad-ability-state)
                          (build-frame-perception 2300 queens-2 (list sole-hat spore-1) (list cloak-banshee) '() #:race 'Zerg)
                          (list (squad-view 'home-defense 'commit '(16301 16302) #f 47.5 32.0 4.0 #f))
                          (make-default-fairplay-tactical-budget
                           #:frame 2300 #:cam-x 44.0 #:cam-y 32.0 #:camera-fixated? #t
                           #:focused-squad-id 'home-defense #:max-onscreen-batches 3 #:max-offscreen-batches 0)
                          (make-order-ledger)))
     (define q-mv (findf (lambda (b) (and (eq? (tactical-command-batch-kind b) 'batch-move)
                                          (memv 16301 (tactical-command-batch-unit-tags b))))
                         bs-qsp))
     (check-not-false q-mv "Defending Queens >9.5t from Spore pull back into Spore detection zone vs undetected Banshee")
     (check-true (<= (d2 35.0 32.0 (tactical-command-batch-target-x q-mv) (tactical-command-batch-target-y q-mv)) 9.5)
                 "Queen tether target lies strictly within <=9.5t of allied SporeCrawler"))

   (test-case "W44-7d: Battle-span 24x18 caster co-framing & 112f high-stakes crisis dwell hold"
     (define zl-2 (list (mk-unit 17001 'zealot 100.0 91.2) (mk-unit 17002 'zealot 100.4 91.2)))
     (define ht-cast (mk-unit 17003 'high-templar 100.0 80.0 #:energy 80.0))
     (define closer-pylon (mk-bldg 17901 'pylon 100.0 93.0))
     (define armed-marines (list (mk-unit 17911 'marine 100.0 98.0) (mk-unit 17912 'marine 100.4 98.0)))
     (define fp-cf (build-frame-perception 3000 (cons ht-cast zl-2) '() armed-marines (list closer-pylon) #:race 'Protoss))
     (define sv-cf (squad-view 'main-army 'commit '(17001 17002 17003) #f 100.0 87.5 8.0 #f))
     (define-values (fx fy) (squad-focus-xy fp-cf sv-cf))
     (check-true (and (<= (abs (- fx 100.0)) 10.0) (<= (abs (- fy 80.0)) 7.001))
                 "Caster medoid (100,80) stays clamped inside [cam_x +/- 10.0, cam_y +/- 7.0] inner 20x14 box")
     (check-true (< (abs (- fy 87.0)) 0.5) "Midpoint (89.0) clamps down to 87.0 so rear HT at y=80.0 stays on-screen")
     (define reqs-cf (compute-squad-camera-requests fp-cf (list sv-cf) #f))
     (define bid-cf (findf (lambda (r) (eq? (camera-salience-request-squad-id r) 'main-army)) reqs-cf))
     (check-not-false bid-cf "main-army emits camera request on active armed contact")
     (check-true (and (>= (camera-salience-request-salience bid-cf) 1.12)
                      (>= (camera-salience-request-min-dwell-frames bid-cf) 36))
                 "Cast-ready spellcaster battle emits high-stakes >=1.12 salience and >=36f dwell")
     (define prof (make-pro-fairplay-profile 'Protoss))
     (define sched (make-camera-scheduler #:initial-x 100.0 #:initial-y 87.0 #:initial-region 'main-army))
     (define battle-bid (make-camera-bid #:region-id 'main-army #:focus-x 100.0 #:focus-y 87.0
                                         #:salience 1.14 #:urgent-crisis? #t #:min-dwell-loops 36))
     (define exp-bid (make-camera-bid #:region-id 'base-expand #:focus-x 32.0 #:focus-y 32.0
                                      #:salience 0.96 #:urgent-crisis? #f #:min-dwell-loops 16))
     (define sync-bid (make-camera-bid #:region-id 'producer-bind-glance #:focus-x 32.0 #:focus-y 32.0
                                       #:salience 0.95 #:urgent-crisis? #f #:min-dwell-loops 16))
     (define mv-pre #f)
     (for ([f (in-range 1000 1112 4)])
       (define m (step-camera-scheduler! sched prof f (list battle-bid exp-bid sync-bid)))
       (when m (set! mv-pre m)))
     (check-false mv-pre "High-stakes caster battle suppresses base-expand & unbound-sync preemption for <112f (1000..1108)")
     (define mv-post (step-camera-scheduler! sched prof 1116 (list battle-bid exp-bid sync-bid)))
     (check-not-false mv-post "Once >=112f (5.0s) battle hold expires at f=1116, overdue glance is permitted"))

   ;; --------------------------------------------------------------------------
   ;; 8. Wave 45: Cluster-Median Convoy Anchor, Urgent 16f Retreat + Hard-Disengage,
   ;;    Co-Located Viewport Coalescing, 2-Wing Staging Concave, Ramp Hold & Shift-Queue Recon
   ;; --------------------------------------------------------------------------
   (test-case "W45-5a: Cluster-median convoy anchor includes sieged Tanks/burrowed Lurkers & excludes wedged home stragglers"
     ;; 8 sieged/mobile Tanks forward at (86, 86) + 2 wedged home Tanks at (34, 34) (<=24t from home, >22t behind lead!)
     ;; + 10 Marines at (90, 90): must NOT yank army backward (overextended? = #f)!
     (define fwd-tanks (append (for/list ([i (in-range 4)]) (mk-unit (+ 18001 i) 'siege-tank-sieged (+ 85.0 (* 0.5 i)) 86.0))
                               (for/list ([i (in-range 4)]) (mk-unit (+ 18011 i) 'siege-tank (+ 85.5 (* 0.5 i)) 85.5))))
     (define wedged-home (list (mk-unit 18021 'siege-tank 34.0 34.0) (mk-unit 18022 'thor 35.0 34.5)))
     (define fwd-bio (for/list ([i (in-range 10)]) (mk-unit (+ 18031 i) 'marine (+ 89.0 (* 0.4 i)) 89.0)))
     (define all-u (append fwd-tanks wedged-home fwd-bio))
     (define fp-cm (build-frame-perception 36000 all-u (list (mk-bldg 18000 'orbital-command 32.0 32.0))
                                           (for/list ([i (in-range 6)]) (mk-unit (+ 18901 i) 'siege-tank-sieged 140.0 (+ 136.0 i)))
                                           '() #:supply-used 196 #:supply-cap 200 #:race 'Terran))
     (define cp (compute-convoy-anchor-paced-target fp-cm 'main-army 'commit (map (lambda (u) (hash-ref u 'id)) all-u)
                                                    140.0 140.0 32.0 32.0))
     (check-not-false cp "Forward cluster anchor still paces advance")
     (check-true (> (vector-ref cp 2) 80.0) "Cluster-median anchor stays at forward (85,86), ignoring wedged home Tanks at (34,34)")
     (check-false (vector-ref cp 4) "Frontline at (89,89) is NOT overextended relative to forward cluster median (85,86)"))

   (test-case "Retreating Roaches outside weapon range do not turn the Banelings around"
     (define (group sym id n x y)
       (for/list ([i (in-range n)])
         (mk-unit (+ id i) sym (+ x (quotient i 3)) (+ y (modulo i 3)))))
     (define allies (append (group 'baneling 100 3 74 76)
                            (group 'baneling 110 3 77 82)
                            (group 'roach 120 6 74 79)))
     (define enemies (append (group 'marauder 200 3 82 79)
                             (group 'marine 210 5 83 76)
                             (group 'marine 220 5 84 82)))
     (define tags (map (lambda (u) (hash-ref u 'id)) allies))
     (define reg (make-squad-registry))
     (for ([t (in-list tags)]) (hash-set! (squad-registry-tag-owner reg) t 'main-army))
     (define sq (hash-ref (squad-registry-squads reg) 'main-army))
     (set-squad-record-state! sq 'retreat)
     (define ledger (make-order-ledger))
     (define ab (make-squad-ability-state))
     (define sv (squad-view 'main-army 'retreat tags #f 75.0 80.0 15.0 #f))
     (define (orders-against targets start)
       (for*/list ([f (in-range start (+ start 24) 4)]
                   [b (in-list
                       (step-squad-micro!
                        reg ab (build-frame-perception f allies (list (mk-bldg 11 'hatchery 33.5 138.5))
                                                       targets '() #:race 'Zerg)
                        (list sv)
                        (make-default-fairplay-tactical-budget
                         #:frame f #:cam-x 75.0 #:cam-y 80.0 #:camera-fixated? #t
                         #:focused-squad-id 'main-army #:max-onscreen-batches 3)
                        ledger))])
         (tactical-command-batch-kind b)))
     (define orders (orders-against enemies 144))
     (check-not-false (memq 'batch-move orders))
     (check-false (memq 'batch-attack-pos orders))
     (define close-orders (orders-against (cons (mk-unit 299 'marine 79.5 80.0) enemies) 180))
     (check-true (for/or ([order (in-list close-orders)])
                   (or (eq? order 'batch-attack-pos) (eq? order 'batch-attack-unit)))
                 "Return fire once a pursuer comes into range"))

   (test-case "W45-5b: Urgent 16f off-screen retreat, 0.96 salience, pure batch-move hard-disengage & co-located viewport coalescing"
     ;; 1. Urgent 16f off-screen retreat dispatches at dt=18f (< 45f) with ability-sym 'urgent-retreat & salience >= 0.96
     (define reg-ur (make-squad-registry))
     (define bio-6 (for/list ([i (in-range 6)]) (mk-unit (+ 18101 i) 'marine (+ 110.0 (* 0.4 i)) 110.0 #:cd 0.0)))
     (define tags-ur (map (lambda (u) (hash-ref u 'id)) bio-6))
     (for ([t (in-list tags-ur)]) (hash-set! (squad-registry-tag-owner reg-ur) t 'main-army))
     (define msq-ur (hash-ref (squad-registry-squads reg-ur) 'main-army))
     (set-squad-record-state! msq-ur 'retreat)
     (set-squad-record-state-entered-frame! msq-ur 5010)
     (set-squad-record-last-offscreen-frame! msq-ur 5000)
     (set-squad-record-anchor-x! msq-ur 40.0)
     (set-squad-record-anchor-y! msq-ur 40.0)
     (set-squad-record-verdict! msq-ur (sim-verdict -300.0 0.0 0.45 0.25 0.0 12.0 #f 'retreat 0))
     (define fast-lings (for/list ([i (in-range 14)]) (mk-unit (+ 18151 i) 'zergling (+ 114.0 (* 0.3 i)) 110.0)))
     (define fp-ur (build-frame-perception 5018 bio-6 (list (mk-bldg 18100 'command-center 32.0 32.0)) fast-lings '() #:race 'Terran))
     (define sv-ur (squad-view 'main-army 'retreat tags-ur #f 111.0 110.0 6.0 (squad-record-verdict msq-ur)))
     ;; Off-screen (cam at home 32,32) at f=5018 (dt=18f >= 16f, < 45f!)
     (define bs-off-ur (step-squad-micro! reg-ur (make-squad-ability-state) fp-ur (list sv-ur)
                                          (make-default-fairplay-tactical-budget #:frame 5018 #:cam-x 32.0 #:cam-y 32.0 #:max-offscreen-batches 1)
                                          (make-order-ledger)))
     (check-true (ormap (lambda (b) (and (eq? (tactical-command-batch-kind b) 'batch-move)
                                         (eq? (tactical-command-batch-ability-sym b) 'urgent-retreat)))
                        bs-off-ur)
                 "Off-screen retreat dispatches at 16f cadence with 'urgent-retreat instead of 45f lockout")
     ;; On-screen hard-disengage (<0.75x vs faster Zerglings) emits pure batch-move with 0 stop-and-shoot attacks!
     (define bs-on-hd (step-squad-micro! reg-ur (make-squad-ability-state) fp-ur (list sv-ur)
                                         (make-default-fairplay-tactical-budget #:frame 5024 #:cam-x 111.0 #:cam-y 110.0 #:max-onscreen-batches 3)
                                         (make-order-ledger)))
     (check-false (ormap (lambda (b) (memq (tactical-command-batch-kind b) '(batch-attack-pos batch-attack-unit))) bs-on-hd)
                  "Hard-disengage (<0.75x vs faster pursuers) emits 0 fighting-retreat stop-and-shoot attacks")
     (check-true (ormap (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-move)) bs-on-hd)
                 "Hard-disengage emits pure batch-move")
     ;; Retreat camera salience lifted to >= 0.96
     (define fp-ur-far (build-frame-perception 5018 bio-6 (list (mk-bldg 18100 'command-center 32.0 32.0)) '() '() #:race 'Terran))
     (define reqs-ur (compute-squad-camera-requests fp-ur-far (list sv-ur) #f))
     (define bid-ur (findf (lambda (r) (eq? (camera-salience-request-squad-id r) 'main-army)) reqs-ur))
     (check-true (>= (camera-salience-request-salience bid-ur) 0.96) "SALIENCE-MAIN-RETREAT lifted to >= 0.96")

     ;; 2. Co-located viewport batch coalescing: main-army + home-defense in SAME 24x18 viewport BOTH get on-screen batches!
     (define reg-co (make-squad-registry))
     (define m-co (for/list ([i (in-range 4)]) (mk-unit (+ 18201 i) 'stalker (+ 58.0 (* 0.4 i)) 58.0 #:cd 0.0)))
     (define h-co (for/list ([i (in-range 4)]) (mk-unit (+ 18211 i) 'zealot (+ 61.0 (* 0.4 i)) 58.0 #:cd 0.0)))
     (define e-co (for/list ([i (in-range 5)]) (mk-unit (+ 18251 i) 'roach (+ 65.0 (* 0.4 i)) 58.0)))
     (for ([u (in-list m-co)]) (hash-set! (squad-registry-tag-owner reg-co) (hash-ref u 'id) 'main-army))
     (for ([u (in-list h-co)]) (hash-set! (squad-registry-tag-owner reg-co) (hash-ref u 'id) 'home-defense))
     (define sv-m-co (squad-view 'main-army 'commit (map (lambda (u) (hash-ref u 'id)) m-co) #f 58.6 58.0 8.0 #f))
     (define sv-h-co (squad-view 'home-defense 'commit (map (lambda (u) (hash-ref u 'id)) h-co) #f 61.6 58.0 8.0 #f))
     (define fp-co (build-frame-perception 6000 (append m-co h-co) (list (mk-bldg 18200 'nexus 50.0 58.0)) e-co '() #:race 'Protoss))
     (define bs-co (step-squad-micro! reg-co (make-squad-ability-state) fp-co (list sv-m-co sv-h-co)
                                      (make-default-fairplay-tactical-budget #:frame 6000 #:cam-x 60.0 #:cam-y 58.0 #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 0)
                                      (make-order-ledger)))
     (check-true (and (ormap (lambda (b) (and (eq? (tactical-command-batch-squad-id b) 'main-army) (tactical-command-batch-requires-viewport? b))) bs-co)
                      (ormap (lambda (b) (and (eq? (tactical-command-batch-squad-id b) 'home-defense) (tactical-command-batch-requires-viewport? b))) bs-co))
                 "Co-located main-army and home-defense inside same 24x18 viewport BOTH receive on-screen combat batches"))

   (test-case "W45-5c: 2-wing 'stage concave (6+ core <=22t), 14.5t ramp hold, quiet Overseer camera & shift-queued recon"
     ;; 1. Pre-contact 2-wing staging concave for 6 core Stalkers at enemy_dist=18.0t <= 22.0t (CONCAVE-LATERAL-SPAN-TILES=6.5t)
     (define reg-cc (make-squad-registry))
     (define stk-6 (for/list ([i (in-range 6)]) (mk-unit (+ 18301 i) 'stalker 80.0 (+ 78.5 (* 0.6 i)))))
     (define stk-tags (map (lambda (u) (hash-ref u 'id)) stk-6))
     (for ([t (in-list stk-tags)]) (hash-set! (squad-registry-tag-owner reg-cc) t 'main-army))
     (define msq-cc (hash-ref (squad-registry-squads reg-cc) 'main-army))
     (set-squad-record-state! msq-cc 'stage)
     (set-squad-record-anchor-x! msq-cc 82.0)
     (set-squad-record-anchor-y! msq-cc 80.0)
     (set-squad-record-verdict! msq-cc (sim-verdict 80.0 0.0 1.05 0.60 0.0 15.0 #f 'stage 0))
     (define e-mar-6 (for/list ([i (in-range 6)]) (mk-unit (+ 18351 i) 'marine 98.0 (+ 78.5 (* 0.6 i)))))
     (define fp-cc (build-frame-perception 7000 stk-6 (list (mk-bldg 18300 'nexus 32.0 32.0)) e-mar-6 '() #:race 'Protoss))
     (define bs-cc (step-squad-micro! reg-cc (make-squad-ability-state) fp-cc
                                      (list (squad-view 'main-army 'stage stk-tags #f 80.0 80.0 12.0 (squad-record-verdict msq-cc)))
                                      (make-default-fairplay-tactical-budget #:frame 7000 #:cam-x 84.0 #:cam-y 80.0 #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 0)
                                      (make-order-ledger)))
     (define wing-bs (filter (lambda (b) (and (eq? (tactical-command-batch-squad-id b) 'main-army) (eq? (tactical-command-batch-kind b) 'batch-move))) bs-cc))
     (check-equal? (length wing-bs) 2 "6 core Stalkers in 'stage <=22t emit 2 distinct lateral concave wing batches")
     (check-true (>= (d2 (tactical-command-batch-target-x (first wing-bs)) (tactical-command-batch-target-y (first wing-bs))
                         (tactical-command-batch-target-x (second wing-bs)) (tactical-command-batch-target-y (second wing-bs))) 10.0)
                 "2-wing staging concave separates wings across CONCAVE-LATERAL-SPAN-TILES = 6.5t (~13t span)")

     ;; 2. W45-T3: Short-range Marines hold 14.5t outside high-ground Tank ramp while Liberators engage cliff line
     (define reg-rh (make-squad-registry))
     (define bio-rh (for/list ([i (in-range 6)]) (hash-set (mk-unit (+ 18401 i) 'marine 85.0 (+ 78.5 (* 0.5 i))) 'z 8.0)))
     (define lib-rh (list (hash-set (mk-unit 18421 'liberator 86.0 79.5 #:flying? #t) 'z 10.0)
                          (hash-set (mk-unit 18422 'liberator 86.0 80.5 #:flying? #t) 'z 10.0)))
     (define rh-tags (map (lambda (u) (hash-ref u 'id)) (append bio-rh lib-rh)))
     (for ([t (in-list rh-tags)]) (hash-set! (squad-registry-tag-owner reg-rh) t 'main-army))
     (define msq-rh (hash-ref (squad-registry-squads reg-rh) 'main-army))
     (set-squad-record-state! msq-rh 'commit)
     (set-squad-record-objective-x! msq-rh 96.0)
     (set-squad-record-objective-y! msq-rh 80.0)
     (define hg-tanks (list (hash-set (mk-unit 18451 'siege-tank-sieged 96.0 79.5) 'z 10.0)
                            (hash-set (mk-unit 18452 'siege-tank-sieged 96.0 80.5) 'z 10.0)))
     (define fp-rh (build-frame-perception 8000 (append bio-rh lib-rh) (list (mk-bldg 18400 'command-center 32.0 32.0)) hg-tanks '() #:race 'Terran))
     (define bs-rh (step-squad-micro! reg-rh (make-squad-ability-state) fp-rh
                                      (list (squad-view 'main-army 'commit rh-tags #f 85.2 80.0 12.0 #f))
                                      (make-default-fairplay-tactical-budget #:frame 8000 #:cam-x 88.0 #:cam-y 80.0 #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 0)
                                      (make-order-ledger)))
     (define bio-hold-b (findf (lambda (b) (and (eq? (tactical-command-batch-kind b) 'batch-move) (memv 18401 (tactical-command-batch-unit-tags b)))) bs-rh))
     (check-not-false bio-hold-b "Short-range Marines hold via batch-move outside high-ground Tank cliff while Liberators engage")
     (check-true (>= (d2 96.0 80.0 (tactical-command-batch-target-x bio-hold-b) (tactical-command-batch-target-y bio-hold-b)) 13.5)
                 "Marine ramp-hold standoff target sits ~14.5t clear of high-ground sieged Tanks")

     ;; 3. Quiet Overseer Changeling camera (zero 0.99 crisis jump) & shift-queued (queue?=#t) recon waypoints
     (define ovs-75 (mk-unit 18501 'overseer 60.0 60.0 #:energy 75.0 #:flying? #t))
     (define fp-ovc (build-frame-perception 9000 (list ovs-75) (list (mk-bldg 18500 'lair 32.0 32.0)) '() '() #:race 'Zerg))
     (define reqs-ovc (compute-squad-camera-requests fp-ovc (list (squad-view 'recon-scout 'stage '(18501) #f 60.0 60.0 0.0 #f)) #f))
     (check-false (ormap (lambda (r) (>= (camera-salience-request-salience r) 0.95)) reqs-ovc)
                  "Overseer >=50e Changeling never emits a 0.99 crisis camera jump (bound-CG NoTarget hotkey)")
     (define obs-sq (mk-unit 18502 'observer 60.0 60.0 #:flying? #t))
     (define fp-sq0 (build-frame-perception 9000 (list obs-sq) (list (mk-bldg 18500 'nexus 32.0 32.0)) '() '() #:race 'Protoss))
     (define reg-sq (make-squad-registry))
     (hash-set! (squad-registry-tag-owner reg-sq) 18502 'recon-scout)
     (hash-set! (squad-registry-tether-map reg-sq) 0 (hasheq 'recon-ring-pts '((110.0 . 110.0) (140.0 . 80.0) (110.0 . 50.0))))
     (define rsq-sq (hash-ref (squad-registry-squads reg-sq) 'recon-scout))
     (set-squad-record-state! rsq-sq 'stage)
     (set-squad-record-anchor-x! rsq-sq 110.0)
     (set-squad-record-anchor-y! rsq-sq 110.0)
     (define led-sq (make-order-ledger))
     (define bs-q0 (step-squad-micro! reg-sq (make-squad-ability-state) fp-sq0
                                      (list (squad-view 'recon-scout 'stage '(18502) #f 60.0 60.0 0.0 #f))
                                      (make-default-fairplay-tactical-budget #:frame 9000 #:cam-x 32.0 #:cam-y 32.0 #:max-offscreen-batches 1)
                                      led-sq))
     (define fp-sq4 (build-frame-perception 9004 (list obs-sq) (list (mk-bldg 18500 'nexus 32.0 32.0)) '() '() #:race 'Protoss))
     (define bs-q1 (step-squad-micro! reg-sq (make-squad-ability-state) fp-sq4
                                      (list (squad-view 'recon-scout 'stage '(18502) #f 60.0 60.0 0.0 #f))
                                      (make-default-fairplay-tactical-budget #:frame 9004 #:cam-x 32.0 #:cam-y 32.0 #:max-offscreen-batches 1)
                                      led-sq))
     (check-true (and (pair? bs-q0) (eq? (tactical-command-batch-kind (first bs-q0)) 'batch-move) (not (tactical-command-batch-queue? (first bs-q0))))
                 "Primary recon waypoint emits batch-move with queue?=#f")
     (check-true (and (pair? bs-q1) (eq? (tactical-command-batch-kind (first bs-q1)) 'batch-move) (tactical-command-batch-queue? (first bs-q1)))
                 "Follow-up recon waypoint emits shift-queued batch-move with queue?=#t"))

   ;; --------------------------------------------------------------------------
   ;; 9. Wave 46 Lane 1: W46-OPEN-1 Recon-Scout/Pass-0d Disjointness,
   ;;    O1 Zerg Speed-Tier Anchor + Home-Defense Cohesion & O2b Viking/VoidRay Convoy Leash
   ;; --------------------------------------------------------------------------
   (test-case "W46-9a: Pass 1b/0d Overseer 'recon-scout zero duplicate same-tick tag + O1 Zerg speed-tier anchor & home-defense cohesion + O2b Viking/VoidRay leash"
     ;; 1. W46-OPEN-1 (#5184806): Overseer owned by 'recon-scout with energy >= 50 active on-screen while Pass 1b + Pass 0d runs
     (define reg-ov (make-squad-registry))
     (define ov-tag 4368105)
     (define ov-recon (mk-unit ov-tag 'overseer 80.0 80.0 #:energy 75.0 #:flying? #t))
     (hash-set! (squad-registry-tag-owner reg-ov) ov-tag 'recon-scout)
     (define rsq-ov (hash-ref (squad-registry-squads reg-ov) 'recon-scout))
     (set-squad-record-state! rsq-ov 'stage)
     (set-squad-record-anchor-x! rsq-ov 120.0)
     (set-squad-record-anchor-y! rsq-ov 120.0)
     (define fp-ov (build-frame-perception 13440 (list ov-recon) (list (mk-bldg 19000 'lair 32.0 32.0)) '() '() #:race 'Zerg))
     (define bs-ov
       (step-squad-micro! reg-ov (make-squad-ability-state) fp-ov
                          (list (squad-view 'recon-scout 'stage (list ov-tag) #f 80.0 80.0 0.0 #f))
                          (make-default-fairplay-tactical-budget
                           #:frame 13440 #:cam-x 80.0 #:cam-y 80.0 #:camera-fixated? #t
                           #:focused-squad-id 'recon-scout #:max-onscreen-batches 3 #:max-offscreen-batches 2)
                          (make-order-ledger)))
     (define seen-ov (make-hasheqv))
     (for ([b (in-list bs-ov)])
       (for ([t (in-list (tactical-command-batch-unit-tags b))])
         (check-false (hash-has-key? seen-ov t)
                      (format "Pass 1 + Pass 1b/0d must NEVER emit duplicate same-tick command for tag ~a" t))
         (hash-set! seen-ov t #t)))
     (check-true (hash-has-key? seen-ov ov-tag) "On-screen recon-scout Overseer still receives its primary move command")

     ;; 2. O1 (#5183221): Zerg Ravager/Hydra speed-tier anchor fallback + home-defense cohesion when Banes/Lings sprint >9t ahead
     (define ravs-6 (for/list ([i (in-range 6)]) (mk-unit (+ 19101 i) 'ravager 155.0 (+ 77.0 (* 0.4 i))))) ; 18 sup
     (define hyds-2 (for/list ([i (in-range 2)]) (mk-unit (+ 19111 i) 'hydralisk 155.5 (+ 78.0 (* 0.5 i))))) ; 4 sup -> 22 sup >= 30%
     (define banes-6 (for/list ([i (in-range 6)]) (mk-unit (+ 19121 i) 'baneling 135.0 (+ 94.0 (* 0.3 i))))) ; 3 sup, >25t ahead!
     (define lings-12 (for/list ([i (in-range 12)]) (mk-unit (+ 19131 i) 'zergling 134.0 (+ 95.0 (* 0.25 i))))) ; 6 sup, >25t ahead!
     (define z-mix (append ravs-6 hyds-2 banes-6 lings-12))
     (define z-tags (map (lambda (u) (hash-ref u 'id)) z-mix))
     (define z-ths (list (mk-bldg 19100 'hatchery 175.0 73.0) (mk-bldg 19109 'hatchery 149.0 71.0)))
     (define e-stks-far (for/list ([i (in-range 8)]) (mk-unit (+ 19181 i) 'stalker 121.0 (+ 105.0 (* 0.4 i))))) ; >30t from THs
     (define fp-zdef (build-frame-perception 12000 z-mix z-ths e-stks-far '() #:race 'Zerg))
     (define zp-hd (compute-convoy-anchor-paced-target fp-zdef 'home-defense 'commit z-tags 121.0 106.0 175.0 73.0))
     (check-not-false zp-hd "O1: home-defense Zerg Ling/Bane >9t ahead of Ravager/Hydra activates speed-tier anchor cohesion")
     (check-true (vector-ref zp-hd 4) "O1: Overextended Banes/Lings >9t ahead of Ravager/Hydra mark overextended?=#t")
     (check-true (< (abs (- (vector-ref zp-hd 2) 155.0)) 2.0) "O1: Convoy anchors on slower Ravager/Hydra ranged core @(155,78)")
     ;; Release immediately if enemy actively attacks an allied Hatchery within <=10t!
     (define e-stks-breach (for/list ([i (in-range 4)]) (mk-unit (+ 19191 i) 'stalker 153.0 (+ 74.0 (* 0.4 i))))) ; 5t from Nat Hatch!
     (define fp-zbr (build-frame-perception 12020 z-mix z-ths e-stks-breach '() #:race 'Zerg))
     (check-false (compute-convoy-anchor-paced-target fp-zbr 'home-defense 'commit z-tags 153.0 74.0 175.0 73.0)
                  "O1: Active <=10t TownHall breach immediately releases home-defense convoy leash")

     ;; 3. O2b (#5183215): 8 Vikings + Bio ground core (>=25% ground sup) leashes Vikings so they never dive solo into Tempests!
     (define bio-core (append (for/list ([i (in-range 8)]) (mk-unit (+ 19201 i) 'marine 70.0 (+ 79.0 (* 0.3 i))))
                              (for/list ([i (in-range 4)]) (mk-unit (+ 19211 i) 'marauder 70.5 (+ 79.5 (* 0.4 i)))))) ; 16 sup ground
     (define viks-8 (for/list ([i (in-range 8)]) (mk-unit (+ 19221 i) 'viking-fighter 94.0 (+ 79.0 (* 0.4 i)) #:flying? #t))) ; 16 sup air, 24t ahead!
     (define tvp-u (append bio-core viks-8))
     (define tvp-tags (map (lambda (u) (hash-ref u 'id)) tvp-u))
     (define e-temps (for/list ([i (in-range 6)]) (mk-unit (+ 19291 i) 'tempest 122.0 (+ 78.0 (* 0.6 i)) #:flying? #t)))
     (define fp-vik (build-frame-perception 17000 tvp-u (list (mk-bldg 19200 'orbital-command 32.0 32.0)) e-temps '() #:race 'Terran))
     (define vp-vik (compute-convoy-anchor-paced-target fp-vik 'main-army 'commit tvp-tags 122.0 80.0 32.0 32.0))
     (check-not-false vp-vik "O2b: 8 Vikings with >=25% ground Bio core stay on convoy anchor tether")
     (check-true (vector-ref vp-vik 4) "O2b: Vikings 24t ahead of Bio core mark overextended?=#t and pull back to Bio")
     (check-true (< (abs (- (vector-ref vp-vik 2) 70.25)) 1.5) "O2b: Bio+Viking convoy anchors on Bio ground core @(70,80)")
     ;; Also verify VoidRay + Stalker air-escort leash and <30% ranged-core negative guard (pure Ling flood stays fast!)
     (define stk-4 (for/list ([i (in-range 4)]) (mk-unit (+ 19301 i) 'stalker 70.0 (+ 79.0 (* 0.4 i))))) ; 8 sup ground
     (define vr-4 (for/list ([i (in-range 4)]) (mk-unit (+ 19311 i) 'void-ray 95.0 (+ 79.0 (* 0.4 i)) #:flying? #t))) ; 16 sup air (gnd=33% >= 25%)
     (define pv-u (append stk-4 vr-4))
     (define fp-vr (build-frame-perception 17020 pv-u (list (mk-bldg 19300 'nexus 32.0 32.0)) e-temps '() #:race 'Protoss))
     (define vp-vr (compute-convoy-anchor-paced-target fp-vr 'main-army 'commit (map (lambda (u) (hash-ref u 'id)) pv-u) 122.0 80.0 32.0 32.0))
     (check-not-false vp-vr "O2b: VoidRays with >=25% ground Stalker core stay on convoy anchor tether")
     (check-true (vector-ref vp-vr 4) "O2b: VoidRays 25t ahead of Stalker core mark overextended?=#t")
     ;; Negative guard: 1 Roach (2 sup) + 20 Zerglings (10 sup) -> ranged core = 16.7% < 30% -> no speed-tier leash!
     (define flood-u (cons (mk-unit 19401 'roach 70.0 80.0)
                           (for/list ([i (in-range 20)]) (mk-unit (+ 19411 i) 'zergling 95.0 (+ 78.0 (* 0.2 i))))))
     (define fp-fl (build-frame-perception 12040 flood-u (list (mk-bldg 19400 'hatchery 32.0 32.0)) e-stks-far '() #:race 'Zerg))
     (check-false (compute-convoy-anchor-paced-target fp-fl 'main-army 'commit (map (lambda (u) (hash-ref u 'id)) flood-u) 121.0 106.0 32.0 32.0)
                  "O1 negative guard: <30% slower ranged core does not hold back a Ling flood"))

   (test-case "W47-10a: Outnumbered off-screen home-defense muster emits batch-move + winning near-TH bio skips zero-fire hard-disengage while losing still hard-disengages"
     ;; 1. Off-screen outnumbered home-defense in 'regroup (trade-ratio=0.22 < 0.72, non-worker-rush) emits 'batch-move to rear muster!
     (define reg-hm (make-squad-registry))
     (define hm-sq (hash-ref (squad-registry-squads reg-hm) 'home-defense))
     (define hm-units (list (mk-unit 20101 'immortal 46.0 32.0)
                            (mk-unit 20102 'zealot 46.5 32.5)))
     (define hm-tags (map (lambda (u) (hash-ref u 'id)) hm-units))
     (for ([t (in-list hm-tags)]) (hash-set! (squad-registry-tag-owner reg-hm) t 'home-defense))
     (set-squad-record-state! hm-sq 'regroup)
     (set-squad-record-state-entered-frame! hm-sq 9000)
     (set-squad-record-anchor-x! hm-sq 27.0)
     (set-squad-record-anchor-y! hm-sq 32.0)
     (set-squad-record-verdict! hm-sq (sim-verdict -400.0 0.0 0.22 0.10 0.0 14.0 #f 'standoff 0))
     (hash-set! (squad-registry-tether-map reg-hm) 0
                (hasheq 'base-x 32.0 'base-y 32.0 'nat-x 54.0 'nat-y 32.0))
     (define e-roaches-hm (for/list ([i (in-range 12)]) (mk-unit (+ 20151 i) 'roach (+ 54.0 (* 0.4 i)) 32.0)))
     (define fp-hm (build-frame-perception 9010 hm-units (list (mk-bldg 20100 'nexus 32.0 32.0)) e-roaches-hm '() #:race 'Protoss))
     (define sv-hm (squad-view 'home-defense 'regroup hm-tags #f 46.2 32.2 6.0 (squad-record-verdict hm-sq)))
     (define bs-hm
       (step-squad-micro! reg-hm (make-squad-ability-state) fp-hm (list sv-hm)
                          (make-default-fairplay-tactical-budget #:frame 9010 #:cam-x 110.0 #:cam-y 110.0 #:max-offscreen-batches 2)
                          (make-order-ledger)))
     (define b-hm (findf (lambda (b) (eq? (tactical-command-batch-squad-id b) 'home-defense)) bs-hm))
     (check-not-false b-hm "Outnumbered off-screen home-defense muster emits batch toward rear anchor")
     (check-equal? (tactical-command-batch-kind b-hm) 'batch-move
                   "Outnumbered (<0.72x) off-screen home-defense muster uses batch-move, never suicide batch-attack-pos")

     ;; 2a. Winning/equal bio near own active TH (<=18t) does NOT run passive zero-fire hard-disengage!
     (define reg-win (make-squad-registry))
     (define m-win (for/list ([i (in-range 12)]) (mk-unit (+ 20201 i) 'marine (+ 40.0 (* 0.3 i)) 32.0 #:cd 0.0)))
     (define tags-win (map (lambda (u) (hash-ref u 'id)) m-win))
     (for ([t (in-list tags-win)]) (hash-set! (squad-registry-tag-owner reg-win) t 'main-army))
     (define sq-win (hash-ref (squad-registry-squads reg-win) 'main-army))
     (set-squad-record-state! sq-win 'retreat)
     (set-squad-record-state-entered-frame! sq-win 7000)
     (set-squad-record-anchor-x! sq-win 32.0)
     (set-squad-record-anchor-y! sq-win 32.0)
     (set-squad-record-verdict! sq-win (sim-verdict 200.0 0.0 1.25 0.78 0.0 12.0 #f 'commit 0))
     (define lings-few (for/list ([i (in-range 8)]) (mk-unit (+ 20251 i) 'zergling (+ 44.0 (* 0.3 i)) 32.0))) ; 4 sup vs 12 sup Marines!
     (define fp-win (build-frame-perception 7010 m-win (list (mk-bldg 20200 'command-center 32.0 32.0)) lings-few '() #:race 'Terran))
     (define sv-win (squad-view 'main-army 'retreat tags-win #f 41.5 32.0 12.0 (squad-record-verdict sq-win))) ; 9.5t <= 18.0t of CC!
     (define bs-win
       (step-squad-micro! reg-win (make-squad-ability-state) fp-win (list sv-win)
                          (make-default-fairplay-tactical-budget #:frame 7010 #:cam-x 41.5 #:cam-y 32.0 #:max-onscreen-batches 3)
                          (make-order-ledger)))
     (check-not-false (ormap (lambda (b) (memq (tactical-command-batch-kind b) '(batch-attack-pos batch-attack-unit))) bs-win)
                      "Winning/equal bio within <=18t of own active TH fights back instead of zero-fire hard-disengage")

     ;; 2b. Genuinely losing bio (<0.75x & outnumbered) STILL runs pure batch-move hard-disengage with 0 attacks!
     (define reg-lose (make-squad-registry))
     (define m-lose (for/list ([i (in-range 6)]) (mk-unit (+ 20301 i) 'marine (+ 40.0 (* 0.3 i)) 32.0 #:cd 0.0)))
     (define tags-lose (map (lambda (u) (hash-ref u 'id)) m-lose))
     (for ([t (in-list tags-lose)]) (hash-set! (squad-registry-tag-owner reg-lose) t 'main-army))
     (define sq-lose (hash-ref (squad-registry-squads reg-lose) 'main-army))
     (set-squad-record-state! sq-lose 'retreat)
     (set-squad-record-state-entered-frame! sq-lose 7000)
     (set-squad-record-anchor-x! sq-lose 32.0)
     (set-squad-record-anchor-y! sq-lose 32.0)
     (set-squad-record-verdict! sq-lose (sim-verdict -350.0 0.0 0.38 0.20 0.0 12.0 #f 'retreat 0))
     (define lings-many (for/list ([i (in-range 20)]) (mk-unit (+ 20351 i) 'zergling (+ 44.0 (* 0.3 i)) 32.0))) ; 10 sup > 1.35 * 6 = 8.1!
     (define fp-lose (build-frame-perception 7010 m-lose (list (mk-bldg 20300 'command-center 32.0 32.0)) lings-many '() #:race 'Terran))
     (define sv-lose (squad-view 'main-army 'retreat tags-lose #f 41.0 32.0 6.0 (squad-record-verdict sq-lose)))
     (define bs-lose
       (step-squad-micro! reg-lose (make-squad-ability-state) fp-lose (list sv-lose)
                          (make-default-fairplay-tactical-budget #:frame 7010 #:cam-x 41.0 #:cam-y 32.0 #:max-onscreen-batches 3)
                          (make-order-ledger)))
     (check-false (ormap (lambda (b) (memq (tactical-command-batch-kind b) '(batch-attack-pos batch-attack-unit))) bs-lose)
                  "Genuinely losing bio (<0.75x & >1.35x outnumbered) keeps pure batch-move hard-disengage intact")
     (check-true (ormap (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-move)) bs-lose)
                 "Genuinely losing bio emits batch-move retreat"))

   (test-case "W48-OPEN-4A & W48-OPEN-2: Lowest-HP capital-ship focus-fire before Tactical Jump (#5186054) & HT Archon over-merge curb"
     ;; 1a. select-squad-focus-enemy for ranged AA cohort (Stalkers + VoidRays) fighting multiple BCs
     ;; picks the lowest-HP+shield injured Battlecruiser in firing range ahead of closer healthy BCs!
     (define stk-vr-cohort
       (append (for/list ([i (in-range 6)]) (mk-unit (+ 21001 i) 'stalker 80.0 (+ 79.0 (* 0.3 i)) #:cd 0.0))
               (for/list ([i (in-range 2)]) (mk-unit (+ 21011 i) 'void-ray 80.5 (+ 79.5 (* 0.4 i)) #:flying? #t #:cd 0.0))))
     (define bcs-5
       (list (mk-unit 21101 'battlecruiser 84.5 79.5 #:hp 550.0 #:flying? #t) ; closest, 100% HP
             (mk-unit 21102 'battlecruiser 85.0 80.0 #:hp 390.0 #:flying? #t) ; moderately injured
             (mk-unit 21103 'battlecruiser 85.5 80.2 #:hp 210.0 #:flying? #t) ; LOWEST HP in Stalker/VR 6.0t firing range!
             (mk-unit 21104 'battlecruiser 86.0 79.0 #:hp 550.0 #:flying? #t) ; healthy
             (mk-unit 21105 'battlecruiser 85.8 81.0 #:hp 550.0 #:flying? #t))) ; healthy
     (define fp-bc48
       (build-frame-perception 11000 stk-vr-cohort (list (mk-bldg 21000 'nexus 32.0 32.0)) bcs-5 '()
                               #:supply-used 76 #:supply-cap 110 #:race 'Protoss))
     (define bc-es48 (fp-grid-query-radius (frame-perception-enemy-all-grid fp-bc48) 80.2 79.8 20.0))
     (define fe-bc48 (select-squad-focus-enemy stk-vr-cohort bc-es48 80.2 79.8))
     (check-not-false fe-bc48)
     (check-equal? (fp-entry-tag fe-bc48) 21103
                   "W48-OPEN-4A (#5186054): Ranged AA cohort selects lowest-HP injured Battlecruiser (21103) in firing range")

     ;; 1b. step-squad-micro! in 'commit emits batched cohort 'batch-attack-unit (>=4 units, FP8 clean, NO wing A-move spread!)
     ;; locked onto the lowest-HP Battlecruiser (21103) so it dies before Tactical Jump!
     (define reg-bc (make-squad-registry))
     (define bc-tags (map (lambda (u) (hash-ref u 'id)) stk-vr-cohort))
     (for ([t (in-list bc-tags)]) (hash-set! (squad-registry-tag-owner reg-bc) t 'main-army))
     (define sq-bc (hash-ref (squad-registry-squads reg-bc) 'main-army))
     (set-squad-record-state! sq-bc 'commit)
     (set-squad-record-state-entered-frame! sq-bc 10900)
     (set-squad-record-objective-x! sq-bc 85.5)
     (set-squad-record-objective-y! sq-bc 80.0)
     (set-squad-record-verdict! sq-bc (sim-verdict 300.0 0.0 1.25 0.72 0.0 10.0 #f 'commit 21103))
     (define sv-bc (squad-view 'main-army 'commit bc-tags #f 80.2 79.8 20.0 (squad-record-verdict sq-bc)))
     (define bs-bc
       (step-squad-micro! reg-bc (make-squad-ability-state) fp-bc48 (list sv-bc)
                          (make-default-fairplay-tactical-budget #:frame 11000 #:cam-x 83.0 #:cam-y 80.0 #:camera-fixated? #t #:max-onscreen-batches 4)
                          (make-order-ledger)))
     (define focus-b
       (findf (lambda (b)
                (and (eq? (tactical-command-batch-kind b) 'batch-attack-unit)
                     (= (tactical-command-batch-target-tag b) 21103)))
              bs-bc))
     (check-not-false focus-b "W48-OPEN-4A: main-army ranged AA cohort emits batch-attack-unit focus-fire on lowest-HP BC (21103)")
     (check-true (>= (length (tactical-command-batch-unit-tags focus-b)) 4)
                 "W48-OPEN-4A: Capital-ship focus-fire uses >=4-unit human cohort batching (FP8 compliant)")

     ;; 2a. W48-OPEN-2 (HT Archon over-merge curb): Healthy HT pair with Psi Storm researched & >=40e at safe range
     ;; (no melee Zealot/Ling within 4.5t) must NOT prematurely merge into Archon!
     (define ht-safe1 (mk-unit 21201 'high-templar 80.0 80.0 #:energy 40.0))
     (define ht-safe2 (mk-unit 21202 'high-templar 81.0 80.0 #:energy 45.0))
     (define e-far-mar (list (mk-unit 21290 'marine 91.0 80.0))) ; 10..11t away, safe range
     (define dirs-ht-safe
       (plan-protoss-spellcaster-micro (list ht-safe1 ht-safe2) e-far-mar
                                       #:claims (make-spell-claims) #:current-frame 16000
                                       #:ally-buildings (list (mk-bldg 21200 'nexus 32.0 32.0)
                                                              (mk-bldg 21205 'templar-archive 36.0 34.0))
                                       #:psi-storm-researched? #t))
     (check-false (ormap (lambda (d) (eq? (spell-directive-ability d) 'morph-archon)) dirs-ht-safe)
                  "W48-OPEN-2: Healthy Storm-researched HTs with >=40e at safe range do NOT prematurely merge into Archon")

     ;; 2b. Healthy HT pair with >=50e outside combat while Storm is unresearched must NOT prematurely merge into Archon!
     (define ht-pre1 (mk-unit 21211 'high-templar 40.0 40.0 #:energy 50.0))
     (define ht-pre2 (mk-unit 21212 'high-templar 41.0 40.0 #:energy 55.0))
     (define dirs-ht-pre
       (plan-protoss-spellcaster-micro (list ht-pre1 ht-pre2) '()
                                       #:claims (make-spell-claims) #:current-frame 16100
                                       #:ally-buildings (list (mk-bldg 21200 'nexus 32.0 32.0)
                                                              (mk-bldg 21205 'templar-archive 36.0 34.0))
                                       #:psi-storm-researched? #f))
     (check-false (ormap (lambda (d) (eq? (spell-directive-ability d) 'morph-archon)) dirs-ht-pre)
                  "W48-OPEN-2: Healthy >=50e HTs sitting safely outside combat do NOT prematurely merge before Storm finishes")

     ;; 2c. Emergency melee dive (Zergling within <=4.5t of 40e HTs) STILL allows life-saving Archon merge!
     (define e-ling-dive (list (mk-unit 21295 'zergling 82.0 80.0))) ; 1..2t <= 4.5t melee dive!
     (define dirs-ht-dive
       (plan-protoss-spellcaster-micro (list ht-safe1 ht-safe2) e-ling-dive
                                       #:claims (make-spell-claims) #:current-frame 16200
                                       #:ally-buildings (list (mk-bldg 21200 'nexus 32.0 32.0))
                                       #:psi-storm-researched? #t))
     (check-true (ormap (lambda (d) (eq? (spell-directive-ability d) 'morph-archon)) dirs-ht-dive)
                 "W48-OPEN-2: 40e HTs under <=4.5t melee Zergling dive still emergency-merge into Archon"))

   (test-case "W49-OPEN-3 & W49-OPEN-5: Winning-endgame sweep emits active batch-attack-pos (no orders=0) & runby shifts through outer-flank waypoint"
     ;; 1a. Winning-endgame sweep (#5186446): 199-sup army in 'commit with 0 visible enemies and winning-endgame-sweep-active?
     ;; emits a clean batched batch-attack-pos instead of orders=0 stalling, and advances on next rotated waypoint!
     (define reg-swp (make-squad-registry))
     (define m-swp
       (append (for/list ([i (in-range 10)]) (mk-unit (+ 22001 i) 'marauder (+ 80.0 (* 0.3 i)) 120.0 #:cd 0.0))
               (for/list ([i (in-range 10)]) (mk-unit (+ 22021 i) 'marine (+ 81.0 (* 0.3 i)) 120.5 #:cd 0.0))))
     (define tags-swp (map (lambda (u) (hash-ref u 'id)) m-swp))
     (for ([t (in-list tags-swp)]) (hash-set! (squad-registry-tag-owner reg-swp) t 'main-army))
     (define sq-swp (hash-ref (squad-registry-squads reg-swp) 'main-army))
     (set-squad-record-state! sq-swp 'commit)
     (set-squad-record-state-entered-frame! sq-swp 30400)
     (set-squad-record-objective-x! sq-swp 34.0)
     (set-squad-record-objective-y! sq-swp 74.0)
     (set-squad-record-last-offscreen-frame! sq-swp 30300)
     (set-squad-record-last-offscreen-x! sq-swp 81.0)
     (set-squad-record-last-offscreen-y! sq-swp 120.0)
     (set-squad-record-verdict! sq-swp (sim-verdict 500.0 0.0 2.0 0.99 0.0 10.0 #f 'commit 0))
     (hash-set! (squad-registry-tether-map reg-swp) 0
                (hasheq 'base-x 32.0 'base-y 32.0 'nat-x 54.0 'nat-y 32.0
                        'winning-endgame-sweep-active? #t
                        'winning-sweep-pt '(34.0 . 74.0)
                        'winning-sweep-epoch 1
                        'zero-army-endgame-cleanup? #t))
     (define fp-swp
       (build-frame-perception 30460 m-swp (list (mk-bldg 22000 'orbital-command 32.0 32.0)) '() '()
                               #:supply-used 199 #:supply-cap 200 #:race 'Terran))
     (define sv-swp (squad-view 'main-army 'commit tags-swp #f 81.0 120.2 30.0 (squad-record-verdict sq-swp)))
     ;; Even when camera is away (off-screen) and orders=0 might otherwise occur, emits clean batched batch-attack-pos!
     (define bs-swp
       (step-squad-micro! reg-swp (make-squad-ability-state) fp-swp (list sv-swp)
                          (make-default-fairplay-tactical-budget #:frame 30460 #:cam-x 32.0 #:cam-y 32.0
                                                                 #:camera-fixated? #t #:max-onscreen-batches 3 #:max-offscreen-batches 2)
                          (make-order-ledger)))
     (define atk-swp
       (findf (lambda (b)
                (and (eq? (tactical-command-batch-squad-id b) 'main-army)
                     (eq? (tactical-command-batch-kind b) 'batch-attack-pos)))
              bs-swp))
     (check-not-false atk-swp "W49-OPEN-3 (#5186446): Winning-endgame sweep emits active batch-attack-pos instead of orders=0")
     (check-true (>= (length (tactical-command-batch-unit-tags atk-swp)) 4)
                 "W49-OPEN-3: Sweep batch-attack-pos uses full >=4-unit human cohort batching (FP8 compliant)")
     (check-true (<= (abs (- (tactical-command-batch-target-x atk-swp) 33.0)) 3.0)
                 "W49-OPEN-3: Sweep batch-attack-pos targets quantized hidden base pad (34, 74)")

     ;; 1b. W49-OPEN-5: Off-screen 'harass-prong-a runby >28t from enemy 3rd routes via outer-flank waypoint + Shift+A-move!
     (define reg-flk (make-squad-registry))
     (define lings-flk (for/list ([i (in-range 10)]) (mk-unit (+ 22101 i) 'zergling (+ 60.0 (* 0.2 i)) 40.0 #:cd 0.0)))
     (define tags-flk (map (lambda (u) (hash-ref u 'id)) lings-flk))
     (for ([t (in-list tags-flk)]) (hash-set! (squad-registry-tag-owner reg-flk) t 'harass-prong-a))
     (define sq-flk (hash-ref (squad-registry-squads reg-flk) 'harass-prong-a))
     (set-squad-record-state! sq-flk 'commit)
     (set-squad-record-state-entered-frame! sq-flk 10000)
     (set-squad-record-objective-x! sq-flk 150.0)
     (set-squad-record-objective-y! sq-flk 100.0)
     (hash-set! (squad-registry-tether-map reg-flk) 0
                (hasheq 'base-x 32.0 'base-y 32.0 'nat-x 54.0 'nat-y 32.0
                        'harass-flank-wp '(110.0 . 50.0)))
     (define fp-flk
       (build-frame-perception 10000 lings-flk (list (mk-bldg 22100 'hatchery 32.0 32.0)) '() '()
                               #:supply-used 90 #:supply-cap 120 #:race 'Zerg))
     (define sv-flk (squad-view 'harass-prong-a 'commit tags-flk #f 61.0 40.0 5.0 #f))
     (define ol-flk (make-order-ledger))
     (define ab-flk (make-squad-ability-state))
     (define bs-flk1
       (step-squad-micro! reg-flk ab-flk fp-flk (list sv-flk)
                          (make-default-fairplay-tactical-budget #:frame 10000 #:cam-x 32.0 #:cam-y 32.0 #:max-offscreen-batches 2)
                          ol-flk))
     (define b-flk1 (findf (lambda (b) (eq? (tactical-command-batch-squad-id b) 'harass-prong-a)) bs-flk1))
     (check-not-false b-flk1 "W49-OPEN-5: Far runby prong emits batched outer-flank approach order")
     (check-equal? (tactical-command-batch-kind b-flk1) 'batch-move)
     (check-true (<= (abs (- (tactical-command-batch-target-x b-flk1) 111.0)) 3.0)
                 "W49-OPEN-5: Initial runby move routes through outer-flank waypoint (110, 50)")
     (define bs-flk2
       (step-squad-micro! reg-flk ab-flk (build-frame-perception 10004 lings-flk (list (mk-bldg 22100 'hatchery 32.0 32.0)) '() '()
                                                                 #:supply-used 90 #:supply-cap 120 #:race 'Zerg)
                          (list sv-flk)
                          (make-default-fairplay-tactical-budget #:frame 10004 #:cam-x 32.0 #:cam-y 32.0 #:max-offscreen-batches 2)
                          ol-flk))
     (define b-flk2 (findf (lambda (b) (eq? (tactical-command-batch-squad-id b) 'harass-prong-a)) bs-flk2))
     (check-not-false b-flk2 "W49-OPEN-5: T+4f shift-queues follow-up attack onto enemy 3rd mineral line")
     (check-equal? (tactical-command-batch-kind b-flk2) 'batch-attack-pos)
     (check-true (tactical-command-batch-queue? b-flk2) "W49-OPEN-5: Follow-up mineral-line attack uses Shift+Queue (queue? = #t)")
     (check-true (<= (abs (- (tactical-command-batch-target-x b-flk2) 150.0)) 3.0)
                 "W49-OPEN-5: Shift-queued runby attack targets enemy 3rd expansion @(150, 100)"))

   (test-case "A runby keeps its route across camera changes and leaves the waypoint behind"
     (define sid 'harass-prong-a)
     (define reg (make-squad-registry))
     (define sq (hash-ref (squad-registry-squads reg) sid))
     (define ab (make-squad-ability-state))
     (define ol (make-order-ledger))
     (define (order id x y) (hasheq 'ability-id id 'target-x x 'target-y y))
     (define moving (order 16 150.0 141.0))
     (define attacking (order 23 99.0 174.0))
     (define route (list moving attacking))
     (define (step f x y #:orders [orders '()] #:cam [focused? #f] #:destination [goal '(100.0 . 173.0)] #:foes [foes '()]
                   #:state [st 'commit] #:flank [flank '(151.0 . 140.0)] #:sweep [sweep #f] #:first [start 101])
       (define units
         (for/list ([i (in-range 8)])
           (define u (mk-unit (+ start i) (if (< i 6) 'zergling 'roach) x (+ y (* 0.1 i))))
           (if (null? orders) u
               (hash-set* u 'orders orders 'order-ability-id (hash-ref (car orders) 'ability-id)
                          'order-target-x (hash-ref (car orders) 'target-x)
                          'order-target-y (hash-ref (car orders) 'target-y)))))
       (define tags (map (lambda (u) (hash-ref u 'id)) units))
       (for ([t tags]) (hash-set! (squad-registry-tag-owner reg) t sid))
       (set-squad-record-state! sq st)
       (unless (positive? (squad-record-state-entered-frame sq))
         (set-squad-record-state-entered-frame! sq 7400))
       (set-squad-record-objective-x! sq (car goal))
       (set-squad-record-objective-y! sq (cdr goal))
       (set-squad-record-anchor-x! sq 132.0)
       (set-squad-record-anchor-y! sq 62.0)
       (hash-set! (squad-registry-tether-map reg) 0
                  (hasheq 'base-x 132.0 'base-y 62.0 'harass-flank-wp flank 'winning-endgame-sweep-active? sweep))
       (define fp (build-frame-perception f units (list (mk-bldg 90 'hatchery 132.0 62.0)) foes '() #:race 'Zerg))
       (define sv (squad-view sid st tags #f x y 7.0 #f))
       (define b (make-default-fairplay-tactical-budget #:frame f #:cam-x (if focused? x 32.0) #:cam-y (if focused? y 32.0)
                      #:camera-fixated? focused? #:focused-squad-id (if focused? sid 'home-defense)
                      #:max-onscreen-batches 4 #:max-offscreen-batches 2))
       (define out (step-squad-micro! reg ab fp (list sv) b ol))
       (filter (lambda (b) (eq? sid (tactical-command-batch-squad-id b))) out))

     (define (kinds frames) (map tactical-command-batch-kind frames))
     (check-equal? (kinds (step 7400 139.0 92.0)) '(batch-move))
     ;; The camera arrives between the two clicks. The observation
     ;; acknowledges the queued attack one step after the move.
     (define second (step 7404 139.0 92.0 #:orders (list moving) #:cam #t))
     (check-equal? (kinds second) '(batch-attack-pos))
     (check-true (tactical-command-batch-queue? (car second)))
     (check-equal? (step 7408 139.0 92.0 #:orders (list moving) #:cam #t) '())
     ;; Follow the same move and queued attack through several camera changes.
     (check-equal? (step 7424 140.0 95.0 #:orders route #:cam #t) '())
     (check-equal? (step 7444 142.0 103.0 #:orders route) '())
     (check-equal? (step 7468 143.0 111.0 #:orders route #:cam #t) '())
     (check-equal? (step 7492 144.0 120.0 #:orders route #:flank #f) '())
     (check-equal? (step 7516 147.0 130.0 #:orders route) '())
     ;; Far enough past the turn to be outside its arrival radius again.
     (check-equal? (step 7540 134.0 150.0 #:orders (list attacking)) '())
     (check-equal? (step 7564 130.0 152.0 #:orders (list attacking)) '())
     ;; A new group departing home must still be routed.
     (check-equal? (kinds (step 7600 139.0 92.0 #:first 201)) '(batch-move))
     (define redirected (step 7604 139.0 92.0 #:first 201 #:destination '(60.0 . 90.0)))
     (check-false (ormap tactical-command-batch-queue? redirected))
     (define retreat (step 7640 139.0 92.0 #:first 201 #:state 'retreat #:orders route))
     (check-equal? (kinds retreat) '(batch-move))
     (check-false (tactical-command-batch-queue? (car retreat)))
     ;; A live route must yield to local combat, a sweep or a changed target.
     (define contact (step 7680 140.0 95.0 #:orders route #:cam #t
                           #:foes (list (mk-unit 4000 'marine 143.0 96.0))))
     (check-equal? (kinds contact) '(batch-attack-unit))
     (check-equal? (tactical-command-batch-target-tag (car contact)) 4000)
     (check-equal? (kinds (step 7720 135.0 98.0 #:orders route #:sweep #t)) '(batch-attack-pos))
     (define changed (step 7760 139.0 92.0 #:orders route #:cam #t #:destination '(60.0 . 90.0)))
     (check-equal? (kinds changed) '(batch-attack-pos))
     (check-equal? (tactical-command-batch-target-x (car changed)) 60.0)
     ;; A replacement group must not inherit the previous group's queued attack.
     (check-equal? (kinds (step 7800 139.0 92.0 #:first 301)) '(batch-move))
     (check-equal? (step 7804 139.0 92.0 #:first 401) '())
     (check-equal? (kinds (step 7840 139.0 92.0 #:first 401)) '(batch-move))
     (check-equal? (step 7844 139.0 92.0 #:first 401
                         #:foes (list (mk-unit 4000 'marine 141.0 96.0))) '()))

   ;; --------------------------------------------------------------------------
   ;; 13. Wave 50 Lane 4: Early-Wipe Latched Hard-Disengage Micro (#5187141)
   ;; --------------------------------------------------------------------------
   (test-case "W50-P1-5A (#5187141): Early-wipe latched 'retreat executes pure zero-fire batched hard-disengage move"
     (define reg-hd (make-squad-registry))
     (define stks-hd (for/list ([i (in-range 8)]) (mk-unit (+ 23001 i) 'stalker 90.0 (+ 88.0 (* 0.4 i)) #:cd 0.0)))
     (define tags-hd (map (lambda (u) (hash-ref u 'id)) stks-hd))
     (for ([t (in-list tags-hd)]) (hash-set! (squad-registry-tag-owner reg-hd) t 'main-army))
     (define sq-hd (hash-ref (squad-registry-squads reg-hd) 'main-army))
     (set-squad-record-state! sq-hd 'retreat)
     (set-squad-record-state-entered-frame! sq-hd 10080)
     (set-squad-record-anchor-x! sq-hd 54.0)
     (set-squad-record-anchor-y! sq-hd 32.0)
     ;; Even with a nominally equal sim-verdict (0.95x) and close slow enemy Zealots (range advantage!),
     ;; an active early-wipe-disengage-until latch MUST force pure zero-fire hard-disengage batch-move!
     (set-squad-record-verdict! sq-hd (sim-verdict 0.0 0.0 0.95 0.65 0.0 0.0 #f 'retreat 0))
     (hash-set! (squad-registry-visited-sweep-pads reg-hd) '(early-wipe-disengage-until . main-army) 10192)
     (define e-hd (for/list ([i (in-range 6)]) (mk-unit (+ 23901 i) 'zealot 94.5 (+ 88.5 (* 0.4 i)) #:cd 0.0)))
     (define fp-hd
       (build-frame-perception 10100 stks-hd (list (mk-bldg 23000 'nexus 32.0 32.0)) e-hd '()
                               #:supply-used 60 #:supply-cap 110 #:race 'Protoss))
     (define sv-hd (squad-view 'main-army 'retreat tags-hd #f 90.0 89.4 16.0 (squad-record-verdict sq-hd)))
     (define bs-hd
       (step-squad-micro! reg-hd (make-squad-ability-state) fp-hd (list sv-hd)
                          (make-default-fairplay-tactical-budget #:frame 10100 #:cam-x 90.0 #:cam-y 89.4
                                                                 #:camera-fixated? #t #:focused-squad-id 'main-army
                                                                 #:max-onscreen-batches 3 #:max-offscreen-batches 1)
                          (make-order-ledger)))
     (check-false (ormap (lambda (b) (memq (tactical-command-batch-kind b) '(batch-attack-unit batch-attack-pos))) bs-hd)
                  "W50-P1-5A (#5187141): Hard-disengage must emit ZERO attack/stop-and-shoot batches")
     (define mv-hd (findf (lambda (b) (and (eq? (tactical-command-batch-squad-id b) 'main-army)
                                           (eq? (tactical-command-batch-kind b) 'batch-move)))
                          bs-hd))
     (check-not-false mv-hd "W50-P1-5A: Hard-disengage emits clean batched Move pullback toward rear anchor")
     (check-true (< (tactical-command-batch-target-x mv-hd) 88.0)
                 "W50-P1-5A: Hard-disengage Move pulls survivors away from enemies toward rear anchor"))

   ;; --------------------------------------------------------------------------
   ;; 27. Wave 51 Lane 4 (W51-P1-5): Terran Bio-Tank Push Synchronization Tether
   ;; --------------------------------------------------------------------------
   (test-case "W51-P1-5 (#5185645/#5186376): Terran Bio+6 Tank push tethers Bio <=10.5t of friendly Tank umbrella instead of charging ahead solo"
     ;; 1. Convoy pacing tether: 6 Tanks @(75, 80) + 16 Bio @(93, 80) (18t ahead!) + Protoss @(104, 80)
     ;;    Even though Protoss is 11t (<18t) from Bio, Tanks are 29t (>13t) from Protoss -> tether holds on Tank centroid!
     (define tks-6 (for/list ([i (in-range 6)]) (mk-unit (+ 24001 i) 'siege-tank 75.0 (+ 78.5 (* 0.5 i)))))
     (define bio-16
       (append (for/list ([i (in-range 10)]) (mk-unit (+ 24011 i) 'marine 93.0 (+ 78.0 (* 0.4 i))))
               (for/list ([i (in-range 6)])  (mk-unit (+ 24031 i) 'marauder 93.5 (+ 78.5 (* 0.4 i))))))
     (define bt-all (append tks-6 bio-16))
     (define bt-tags (map (lambda (u) (hash-ref u 'id)) bt-all))
     (define t-ths-bt (list (mk-bldg 24000 'orbital-command 32.0 32.0)))
     (define p-force (append (for/list ([i (in-range 8)]) (mk-unit (+ 24901 i) 'stalker 104.0 (+ 78.0 (* 0.5 i))))
                             (for/list ([i (in-range 2)]) (mk-unit (+ 24921 i) 'colossus 105.0 (+ 79.5 (* 0.6 i))))))
     (define fp-bt1 (build-frame-perception 17000 bt-all t-ths-bt p-force '() #:race 'Terran))
     (define pace-bt (compute-convoy-anchor-paced-target fp-bt1 'main-army 'commit bt-tags 104.0 80.0 32.0 32.0))
     (check-not-false pace-bt "W51-P1-5 (#5185645/#5186376): Bio+6 Tank push keeps convoy tether active when Bio runs ahead of Tank umbrella")
     (check-true (vector-ref pace-bt 4) "W51-P1-5: Bio 18t ahead of 6 Tanks marks overextended?=#t")
     (check-true (<= (abs (- (vector-ref pace-bt 0) 75.0)) 10.5)
                 "W51-P1-5: Tethered target stays strictly <=10.5t of friendly Siege Tank centroid @(75, 80)")

     ;; 2. On-screen 'commit micro: 6 Tanks @(75, 80) + 12 Bio @(89, 80) (14t ahead!) + Protoss @(97, 80)
     ;;    Bio is pulled back inside <=10.5t of Tank centroid instead of charging to x=97 solo!
     (define reg-bt (make-squad-registry))
     (define bio-12
       (append (for/list ([i (in-range 8)]) (mk-unit (+ 24111 i) 'marine 89.0 (+ 78.5 (* 0.4 i)) #:cd 0.0))
               (for/list ([i (in-range 4)]) (mk-unit (+ 24131 i) 'marauder 89.5 (+ 79.0 (* 0.4 i)) #:cd 0.0))))
     (define bt-on (append tks-6 bio-12))
     (define bt-on-tags (map (lambda (u) (hash-ref u 'id)) bt-on))
     (for ([t (in-list bt-on-tags)]) (hash-set! (squad-registry-tag-owner reg-bt) t 'main-army))
     (define sq-bt (hash-ref (squad-registry-squads reg-bt) 'main-army))
     (set-squad-record-state! sq-bt 'commit)
     (set-squad-record-state-entered-frame! sq-bt 17050)
     (set-squad-record-objective-x! sq-bt 97.0)
     (set-squad-record-objective-y! sq-bt 80.0)
     (define p-on (append (for/list ([i (in-range 6)]) (mk-unit (+ 24941 i) 'stalker 97.0 (+ 78.5 (* 0.5 i))))
                          (for/list ([i (in-range 2)]) (mk-unit (+ 24951 i) 'immortal 97.5 (+ 79.5 (* 0.5 i))))))
     (define fp-bt2 (build-frame-perception 17100 bt-on t-ths-bt p-on '() #:supply-used 96 #:supply-cap 130 #:race 'Terran))
     (define sv-bt2 (squad-view 'main-army 'commit bt-on-tags #f 84.5 80.0 34.0 #f))
     (define bs-bt2
       (step-squad-micro! reg-bt (make-squad-ability-state) fp-bt2 (list sv-bt2)
                          (make-default-fairplay-tactical-budget
                           #:frame 17100 #:cam-x 85.0 #:cam-y 80.0 #:camera-fixated? #t
                           #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 1)
                          (make-order-ledger)))
     (define bio-b
       (findf (lambda (b)
                (and (memq (tactical-command-batch-kind b) '(batch-move batch-attack-pos))
                     (ormap (lambda (t) (<= 24111 t 24134)) (tactical-command-batch-unit-tags b))))
              bs-bt2))
     (check-not-false bio-b "W51-P1-5: On-screen Bio+Tank commit emits tethered Bio cohort command")
     (check-true (<= (abs (- (tactical-command-batch-target-x bio-b) 75.0)) 10.5)
                 "W51-P1-5 (#5185645/#5186376): Bio advance/pullback target stays <=10.5t of friendly 6-Tank centroid @(75, 80)")

     ;; 3. Negative guard: Active Main TH breach (<=10t of Main OC @(32, 32)) immediately releases Bio-Tank tether!
     (define p-breach (for/list ([i (in-range 6)]) (mk-unit (+ 24981 i) 'zealot 37.0 (+ 31.0 (* 0.5 i)))))
     (define fp-bt-br (build-frame-perception 17150 bt-all t-ths-bt p-breach '() #:race 'Terran))
     (check-false (compute-convoy-anchor-paced-target fp-bt-br 'main-army 'commit bt-tags 37.0 32.0 32.0 32.0)
                  "W51-P1-5 negative guard: Active <=10t Main TH breach immediately releases Bio-Tank tether"))

   ;; --------------------------------------------------------------------------
   ;; 28. Wave 52 Lane 4 (W52-P0-3): Off-Screen 'home-defense Wipe Disengage,
   ;;     Terran Pre-Contact Cohesion (<=9.5t) & TvT Tank 403f Dwell / 50% Cover
   ;; --------------------------------------------------------------------------
   (test-case "W52-P0-3 (1b): Off-screen 'home-defense during early-wipe disengage emits pure zero-fire 'batch-move even with enemies <=28t of home"
     (define reg-hdw (make-squad-registry))
     (define bio-hdw (for/list ([i (in-range 8)]) (mk-unit (+ 25001 i) 'marine 52.0 (+ 31.0 (* 0.4 i)) #:cd 0.0)))
     (define tags-hdw (map (lambda (u) (hash-ref u 'id)) bio-hdw))
     (for ([t (in-list tags-hdw)]) (hash-set! (squad-registry-tag-owner reg-hdw) t 'home-defense))
     (define sq-hdw (hash-ref (squad-registry-squads reg-hdw) 'home-defense))
     (set-squad-record-state! sq-hdw 'retreat)
     (set-squad-record-state-entered-frame! sq-hdw 12080)
     (set-squad-record-anchor-x! sq-hdw 27.0)
     (set-squad-record-anchor-y! sq-hdw 32.0)
     (set-squad-record-verdict! sq-hdw (sim-verdict -400.0 0.0 0.40 0.25 0.0 0.0 #f 'retreat 0))
     (hash-set! (squad-registry-visited-sweep-pads reg-hdw) '(early-wipe-disengage-until . home-defense) 12192)
     ;; Enemies at (56, 32) = 24t <= 28t from home (32, 32); camera is off-screen at (140, 140)!
     (define e-hdw (for/list ([i (in-range 8)]) (mk-unit (+ 25901 i) 'stalker 56.0 (+ 31.0 (* 0.4 i)))))
     (define fp-hdw (build-frame-perception 12100 bio-hdw (list (mk-bldg 25000 'orbital-command 32.0 32.0)) e-hdw '() #:race 'Terran))
     (define sv-hdw (squad-view 'home-defense 'retreat tags-hdw #f 52.0 32.4 8.0 (squad-record-verdict sq-hdw)))
     (define bs-hdw
       (step-squad-micro! reg-hdw (make-squad-ability-state) fp-hdw (list sv-hdw)
                          (make-default-fairplay-tactical-budget #:frame 12100 #:cam-x 140.0 #:cam-y 140.0
                                                                 #:camera-fixated? #t #:max-onscreen-batches 3 #:max-offscreen-batches 2)
                          (make-order-ledger)))
     (check-false (ormap (lambda (b) (memq (tactical-command-batch-kind b) '(batch-attack-pos batch-attack-unit))) bs-hdw)
                  "W52-P0-3: Off-screen 'home-defense hard-disengage must emit ZERO attack/A-move orders")
     (define mv-hdw (findf (lambda (b) (and (eq? (tactical-command-batch-squad-id b) 'home-defense)
                                            (eq? (tactical-command-batch-kind b) 'batch-move)))
                           bs-hdw))
     (check-not-false mv-hdw "W52-P0-3: Off-screen 'home-defense hard-disengage emits urgent zero-fire batch-move to rear muster")
     (check-true (< (tactical-command-batch-target-x mv-hdw) 35.0)
                 "W52-P0-3: Off-screen 'home-defense pullback routes cleanly toward rear muster @(27, 32)"))

   (test-case "W52-P0-3 (2a): Terran 14..24t pre-contact pacing holds spread <=9.5t & Tank 403f dwell + 50% cover guard blocks TvT unsiege churn"
     ;; Part A: Terran Bio + 1 Tank spread >9.5t ahead of cohort median at 18t pre-contact (14..24t) tightens <=9.5t!
     (define tk-1 (list (mk-unit 26001 'siege-tank 72.0 80.0)))
     (define bio-rear (for/list ([i (in-range 6)]) (mk-unit (+ 26011 i) 'marauder 73.0 (+ 79.0 (* 0.4 i)))))
     (define bio-lead (for/list ([i (in-range 4)]) (mk-unit (+ 26031 i) 'marine 86.0 (+ 79.0 (* 0.4 i))))) ; 13t ahead of median @(73, 80)!
     (define t-mix (append tk-1 bio-rear bio-lead))
     (define t-tags (map (lambda (u) (hash-ref u 'id)) t-mix))
     (define e-18t (for/list ([i (in-range 6)]) (mk-unit (+ 26901 i) 'stalker 104.0 (+ 79.0 (* 0.5 i))))) ; 18t from lead Marines (in 14..24t band)
     (define fp-tcoh (build-frame-perception 14000 t-mix (list (mk-bldg 26000 'orbital-command 32.0 32.0)) e-18t '() #:race 'Terran))
     (define pace-tc (compute-convoy-anchor-paced-target fp-tcoh 'main-army 'commit t-tags 104.0 80.0 32.0 32.0))
     (check-not-false pace-tc "W52-P0-3: Terran 14..24t pre-contact spread >9.5t activates cohort median cohesion pacing")
     (check-true (vector-ref pace-tc 4) "W52-P0-3: Spread-out leading Terran Bio marks overextended?=#t")
     (check-true (<= (abs (- (vector-ref pace-tc 0) 73.0)) 9.5)
                 "W52-P0-3: Paced Terran target stays <=9.5t of cohort median @(73, 80)")

     ;; Part B: Newly sieged Tanks (f=8000) with enemy combat at 19t (<=22t) obey strict 403f dwell (both visible AND remembered <15s!)
     (define (mk-idle-sg id x y) (hash-set (mk-unit id 'siege-tank-sieged x y) 'sieged-idle-frames 200))
     (define sg-4 (list (mk-idle-sg 26101 70.0 79.0) (mk-idle-sg 26102 71.0 79.5)
                        (mk-idle-sg 26103 73.0 80.0) (mk-idle-sg 26104 74.0 80.5)))
     (define sg-tags '(26101 26102 26103 26104))
     (define ab-403 (make-squad-ability-state))
     (for ([tid (in-list sg-tags)])
       (hash-set! (squad-ability-state-mode-last-frame-ht ab-403) tid 8000)) ; sieged at f=8000!
     (define e-tk19 (list (mk-unit 26951 'siege-tank-sieged 91.0 80.0))) ; 17..21t <= 22.0t
     (define bud-80 (make-default-fairplay-tactical-budget
                     #:frame 8050 #:cam-x 74.0 #:cam-y 80.0 #:camera-fixated? #t
                     #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 0))
     (define sv-sg4 (squad-view 'main-army 'commit sg-tags #f 72.0 79.75 12.0 #f))
     ;; Step at f=8050 records visible enemy @(91, 80); at f=8220 (+220f < 403f) enemy steps into fog (<15s = 336f remembered!)
     (step-squad-abilities! ab-403 (build-frame-perception 8050 sg-4 '() e-tk19 '() #:race 'Terran)
                            sv-sg4 bud-80 (make-order-ledger) #:push-target-xy '(91.0 . 80.0))
     (define-values (bs-mem220 _am220)
       (step-squad-abilities! ab-403 (build-frame-perception 8220 sg-4 '() '() '() #:race 'Terran)
                              sv-sg4 (struct-copy fairplay-tactical-budget bud-80 [frame 8220])
                              (make-order-ledger) #:push-target-xy '(91.0 . 80.0)))
     (check-false (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'unsiege)) bs-mem220)
                  "W52-P0-3: Strict 403f dwell blocks non-emergency unsiege at +220f when enemy was seen <=15s ago within <=22t")

     ;; Part C: Block leapfrog unsiege oscillation when <50% of Tanks are currently sieged covering the line!
     (define mix-4 (list (mk-idle-sg 26201 70.0 79.0) ; only 1 of 4 sieged (25% < 50%!)
                         (mk-unit 26202 'siege-tank 71.0 79.5)
                         (mk-unit 26203 'siege-tank 73.0 80.0)
                         (mk-unit 26204 'siege-tank 74.0 80.5)))
     (define sv-m4 (squad-view 'main-army 'commit '(26201 26202 26203 26204) #f 72.0 79.75 12.0 #f))
     (define-values (bs-cov50 _ac50)
       (step-squad-abilities! (make-squad-ability-state)
                              (build-frame-perception 9000 mix-4 '() e-tk19 '() #:race 'Terran)
                              sv-m4 (struct-copy fairplay-tactical-budget bud-80 [frame 9000])
                              (make-order-ledger) #:push-target-xy '(91.0 . 80.0)))
     (check-false (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'unsiege)) bs-cov50)
                  "W52-P0-3: Leapfrog unsiege oscillation is blocked when <50% of our Tanks (1/4) are covering the line"))

   ;; -------------------------------------------------------------------------
   ;; 29. Wave 53 Lane 3 (W53-P0-3 & W53-P1-4): Roach+Hydra+Queen Anti-Tank/PF
   ;;     End-to-End Micro Hold & Spread-Squad `squad-focus-xy` Accuracy
   ;; -------------------------------------------------------------------------
   (test-case "W53-P0-3 & W53-P1-4: Roach+Hydra+Queen holds standoff outside 4 Sieged Tanks in micro & spread-squad squad-focus-xy pins frontline"
     ;; Part A: End-to-end registry + micro with Roach+Hydra+Queen facing 4 Sieged Tanks
     (define reg-w53 (make-squad-registry))
     (define ab-w53 (make-squad-ability-state))
     (define z-ths-53 (list (mk-bldg 27001 'hatchery 32.0 32.0) (mk-bldg 27002 'hatchery 54.0 32.0)))
     (define rhq-53
       (append (for/list ([i (in-range 12)]) (mk-unit (+ 27100 i) 'roach (+ 101.0 (* 0.4 (modulo i 4))) (+ 99.0 (* 0.4 (quotient i 4)))))
               (for/list ([i (in-range 8)])  (mk-unit (+ 27140 i) 'hydralisk (+ 100.0 (* 0.4 (modulo i 4))) (+ 99.0 (* 0.4 (quotient i 4)))))
               (for/list ([i (in-range 4)])  (mk-unit (+ 27160 i) 'queen (+ 99.5 (* 0.4 i)) 100.0))))
     (for ([u (in-list rhq-53)]) (hash-set! (squad-registry-tag-owner reg-w53) (hash-ref u 'id) 'main-army))
     (define msq-53 (hash-ref (squad-registry-squads reg-w53) 'main-army))
     (set-squad-record-state! msq-53 'commit)
     (set-squad-record-state-entered-frame! msq-53 20000)
     (define tanks-53
       (append (for/list ([i (in-range 4)]) (mk-unit (+ 27500 i) 'siege-tank-sieged (+ 118.0 (* 0.5 i)) 100.0))
               (for/list ([i (in-range 12)]) (mk-unit (+ 27520 i) 'marine (+ 116.5 (* 0.3 (modulo i 4))) (+ 99.0 (* 0.4 (quotient i 4)))))))
     (define e-cc-53 (list (mk-bldg 27600 'command-center 122.0 100.0)))
     (define intent-53
       (make-default-macro-tactical-intent
        #:posture 'counter-timing #:timing-attack-ready? #t #:harass-enabled? #f
        #:primary-objective-xy '(122.0 . 100.0)
        #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
     (define fp-53 (build-frame-perception 20050 rhq-53 z-ths-53 tanks-53 e-cc-53 #:supply-used 100 #:supply-cap 130 #:race 'Zerg))
     (define-values (svs-53 _nd-53 _hb-53) (step-squad-registry! reg-w53 fp-53 #f intent-53))
     (define main-53 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-53))
     (check-not-false main-53)
     (check-true (and (memq (squad-view-state main-53) '(stage retreat)) #t)
                 "W53-P0-3: Roach+Hydra+Queen without >=9t siege-breakers drops out of 'commit facing 4 Sieged Tanks")
     (define bud-53
       (make-default-fairplay-tactical-budget
        #:frame 20050 #:cam-x 101.0 #:cam-y 100.0 #:camera-fixated? #t
        #:focused-squad-id 'main-army #:max-onscreen-batches 4))
     (define bs-53 (step-squad-micro! reg-w53 ab-w53 fp-53 svs-53 bud-53 (make-order-ledger)))
     (check-false (ormap (lambda (b)
                           (and (memq (tactical-command-batch-kind b) '(batch-attack-pos batch-attack-unit))
                                (real? (tactical-command-batch-target-x b))
                                (> (tactical-command-batch-target-x b) 110.0)))
                         bs-53)
                  "W53-P0-3: Held Roach+Hydra+Queen micro must NOT A-move forward into the 4-Tank kill zone @(118, 100)")

     ;; Part B: W53-P1-4 spread-out squad (>24t span) `squad-focus-xy` pins frontline armed contact (ignoring creep tumor / distant noise)
     (define spread-ally
       (append (for/list ([i (in-range 10)]) (mk-unit (+ 27800 i) 'marine (+ 50.0 (* 0.5 i)) 50.0)) ; rear wave @(52, 50)
               (for/list ([i (in-range 10)]) (mk-unit (+ 27820 i) 'marauder (+ 102.0 (* 0.5 i)) 100.0)))) ; front wave @(104, 100)
     (define spread-enemy
       (list (mk-unit 27901 'creep-tumor-burrowed 52.5 50.0) ; noise right next to rear wave (must be ignored!)
             (mk-unit 27902 'siege-tank-sieged 114.0 100.0))) ; armed Tank 10t from front wave
     (define fp-sp (build-frame-perception 21000 spread-ally '() spread-enemy '() #:race 'Terran))
     (define sv-sp (squad-view 'main-army 'commit (map (lambda (u) (hash-ref u 'id)) spread-ally) #f 78.0 75.0 30.0 #f))
     (define-values (fx-sp fy-sp) (squad-focus-xy fp-sp sv-sp))
     (check-true (> fx-sp 98.0) "W53-P1-4: Spread-squad (>24t) `squad-focus-xy` pins frontline armed contact X @(104..107), ignoring rear tumor")
     (check-true (> fy-sp 95.0) "W53-P1-4: Spread-squad (>24t) `squad-focus-xy` pins frontline armed contact Y @(100)"))

   ;; -------------------------------------------------------------------------
   ;; 30. Wave 54 Lane 4 (W54-P0-2A, W54-P1-5A, W54-P1-5B):
   ;;     Outnumbered home-defense Zero-Fire Hard-Disengage, Late TvT Bio-Tank
   ;;     Closeout Tether, & Terran Rally/Counter-Attack Cohesion Pacing
   ;; -------------------------------------------------------------------------
   (test-case "W54-P0-2A & W54-P1-5A/5B: Outnumbered home-defense emits pure zero-fire batch-move, >=22m TvT tethers Bio to Tanks, & Terran rally paces <=9.5t"
     ;; Part A (W54-P0-2A): Outnumbered 'home-defense in 'retreat (defend-outnumbered-retreat latched) emits pure zero-fire batch-move both on-screen & off-screen!
     (define reg-w54 (make-squad-registry))
     (define stks-54 (for/list ([i (in-range 6)]) (mk-unit (+ 28001 i) 'stalker 54.0 (+ 31.0 (* 0.4 i)) #:cd 0.0)))
     (define tags-54 (map (lambda (u) (hash-ref u 'id)) stks-54))
     (for ([t (in-list tags-54)]) (hash-set! (squad-registry-tag-owner reg-w54) t 'home-defense))
     (define sq-54 (hash-ref (squad-registry-squads reg-w54) 'home-defense))
     (set-squad-record-state! sq-54 'retreat)
     (set-squad-record-state-entered-frame! sq-54 11040)
     (set-squad-record-anchor-x! sq-54 27.0)
     (set-squad-record-anchor-y! sq-54 32.0)
     (set-squad-record-verdict! sq-54 (sim-verdict -600.0 0.0 0.45 0.25 0.0 0.0 #f 'retreat 0))
     (hash-set! (squad-registry-visited-sweep-pads reg-w54) '(defend-outnumbered-retreat . home-defense) #t)
     (define e-54 (for/list ([i (in-range 14)]) (mk-unit (+ 28901 i) 'stalker 58.0 (+ 30.0 (* 0.35 i)))))
     (define fp-54 (build-frame-perception 11060 stks-54 (list (mk-bldg 28000 'nexus 32.0 32.0)) e-54 '() #:race 'Protoss))
     (define sv-54 (squad-view 'home-defense 'retreat tags-54 #f 54.0 32.0 12.0 (squad-record-verdict sq-54)))
     ;; Off-screen check (even with enemy 26t <=28t of home Nexus!)
     (define bs-off54
       (step-squad-micro! reg-w54 (make-squad-ability-state) fp-54 (list sv-54)
                          (make-default-fairplay-tactical-budget #:frame 11060 #:cam-x 140.0 #:cam-y 140.0
                                                                 #:camera-fixated? #t #:max-onscreen-batches 3 #:max-offscreen-batches 2)
                          (make-order-ledger)))
     (check-false (ormap (lambda (b) (memq (tactical-command-batch-kind b) '(batch-attack-pos batch-attack-unit))) bs-off54)
                  "W54-P0-2A: Off-screen outnumbered home-defense retreat emits ZERO A-move orders")
     (check-not-false (findf (lambda (b) (and (eq? (tactical-command-batch-squad-id b) 'home-defense)
                                              (eq? (tactical-command-batch-kind b) 'batch-move)))
                             bs-off54)
                      "W54-P0-2A: Off-screen outnumbered home-defense retreat emits pure zero-fire batch-move behind Main")
     ;; On-screen check
     (define bs-on54
       (step-squad-micro! reg-w54 (make-squad-ability-state) fp-54 (list sv-54)
                          (make-default-fairplay-tactical-budget #:frame 11080 #:cam-x 54.0 #:cam-y 32.0
                                                                 #:camera-fixated? #t #:focused-squad-id 'home-defense
                                                                 #:max-onscreen-batches 3 #:max-offscreen-batches 1)
                          (make-order-ledger)))
     (check-false (ormap (lambda (b) (memq (tactical-command-batch-kind b) '(batch-attack-pos batch-attack-unit))) bs-on54)
                  "W54-P0-2A: On-screen outnumbered home-defense retreat emits ZERO stop-and-shoot attack batches")
     (define mv-on54 (findf (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-move)) bs-on54))
     (check-not-false mv-on54 "W54-P0-2A: On-screen outnumbered home-defense emits pure batch-move pullback")
     (check-true (< (tactical-command-batch-target-x mv-on54) 50.0)
                 "W54-P0-2A: Pullback move routes survivors rearward toward intact Main Nexus")

     ;; Part B (W54-P1-5A): Past 22:00 (f=30200 >= 29568), TvT Bio+Tank 'commit keeps Bio tethered <=10.5t of friendly Tanks even vs enemy Sieged Tanks!
     (define tks-tvt54 (for/list ([i (in-range 4)]) (mk-unit (+ 28101 i) 'siege-tank-sieged 96.0 (+ 99.0 (* 0.6 i)))))
     (define bio-tvt54 (for/list ([i (in-range 10)]) (mk-unit (+ 28111 i) 'marine 110.0 (+ 98.5 (* 0.4 i))))) ; 14t ahead of Tanks!
     (define tvt-all54 (append tks-tvt54 bio-tvt54))
     (define e-tvt-sg54 (for/list ([i (in-range 3)]) (mk-unit (+ 28951 i) 'siege-tank-sieged 112.0 (+ 99.0 (* 0.6 i))))) ; 16t <= 18t from friendly Tanks!
     (define fp-tvt54 (build-frame-perception 30200 tvt-all54 (list (mk-bldg 28100 'orbital-command 32.0 32.0)) e-tvt-sg54 '() #:race 'Terran))
     (define pace-tvt54
       (compute-convoy-anchor-paced-target fp-tvt54 'main-army 'commit (map (lambda (u) (hash-ref u 'id)) tvt-all54)
                                           118.0 100.0 32.0 32.0))
     (check-not-false pace-tvt54 "W54-P1-5A: >=22:00 TvT closeout push keeps Bio-Tank tether active even with enemy Sieged Tanks <=18t")
     (check-true (<= (abs (- (vector-ref pace-tvt54 0) 96.0)) 10.5)
                 "W54-P1-5A: Bio stays tethered <=10.5t inside friendly Tank umbrella @(96, 100)")

     ;; Part C (W54-P1-5B): Strung-out Terran rally/counter-attack with 0 visible enemies at 22t from target paces <=9.5t of cohort median!
     (define rally-tks (for/list ([i (in-range 2)]) (mk-unit (+ 28201 i) 'siege-tank 72.0 (+ 79.5 (* 0.6 i)))))
     (define rally-mrd (for/list ([i (in-range 5)]) (mk-unit (+ 28211 i) 'marauder 73.0 (+ 79.0 (* 0.4 i)))))
     (define rally-mar (for/list ([i (in-range 5)]) (mk-unit (+ 28231 i) 'marine 88.0 (+ 79.0 (* 0.4 i))))) ; 15t ahead of median @(73, 80)!
     (define rally-all (append rally-tks rally-mrd rally-mar))
     (define fp-rally54 (build-frame-perception 16000 rally-all (list (mk-bldg 28200 'orbital-command 32.0 32.0)) '() '() #:race 'Terran))
     (define pace-rally54
       (compute-convoy-anchor-paced-target fp-rally54 'main-army 'commit (map (lambda (u) (hash-ref u 'id)) rally-all)
                                           110.0 80.0 32.0 32.0)) ; 22t from lead Marines (in 16..28t target band!)
     (check-not-false pace-rally54 "W54-P1-5B: Strung-out Terran rally/counter-attack at 22t from fog target activates cohesion pacing")
     (check-true (vector-ref pace-rally54 4) "W54-P1-5B: Overextended lead Marines mark overextended?=#t")
     (check-true (<= (abs (- (vector-ref pace-rally54 0) 73.0)) 9.5)
                 "W54-P1-5B: Paced rally target holds <=9.5t of cohort median @(73, 80)"))

   ;; -------------------------------------------------------------------------
   ;; 31. Wave 55 Lane 4 (W55-P0-2B & W55-P0-3):
   ;;     All-Race <=18t Pre-Contact Cohesion Pacing (incl. Homogeneous Squads
   ;;     & Timeout Sync) + Late-Game Counter-Harass Outer-Flank Shift-Queue
   ;; -------------------------------------------------------------------------
   (test-case "W55-P0-2B & W55-P0-3: Protoss/Zerg <=18t pre-contact pacing (incl. pure Stalkers & timeout release) + late-game counter-harass shift-queue"
     ;; Part A (W55-P0-2B): Homogeneous Protoss Stalker army (10 Stalkers = 20 sup, 0 heavy anchors) spread >18t at 20t approach paces <=9.0t!
     (define stk-rear (for/list ([i (in-range 6)]) (mk-unit (+ 29001 i) 'stalker 72.0 (+ 79.0 (* 0.4 i)))))
     (define stk-lead (for/list ([i (in-range 4)]) (mk-unit (+ 29011 i) 'stalker 92.0 (+ 79.0 (* 0.4 i))))) ; 20t ahead of rear median @(72, 80)!
     (define p-homog (append stk-rear stk-lead))
     (define e-p20 (for/list ([i (in-range 8)]) (mk-unit (+ 29901 i) 'marine 112.0 (+ 79.0 (* 0.4 i))))) ; 20t from lead Stalkers (in 14..28t band)
     (define fp-pcoh (build-frame-perception 15000 p-homog (list (mk-bldg 29000 'nexus 32.0 32.0)) e-p20 '() #:race 'Protoss))
     (define pace-p55
       (compute-convoy-anchor-paced-target fp-pcoh 'main-army 'commit (map (lambda (u) (hash-ref u 'id)) p-homog)
                                           112.0 80.0 32.0 32.0))
     (check-not-false pace-p55 "W55-P0-2B: Homogeneous strung-out Protoss Stalker army activates <=18t pre-contact cohesion pacing")
     (check-true (vector-ref pace-p55 4) "W55-P0-2B: Overextended lead Stalkers mark overextended?=#t")
     (check-true (<= (abs (- (vector-ref pace-p55 0) 72.0)) 9.0)
                 "W55-P0-2B: Paced Protoss target stays <=9.0t of cohort median @(72, 80)")
     ;; Timeout sync: when nav-meta reports precontact-coh-timed-out? = #t, homogeneous army releases cleanly!
     (check-false
      (compute-convoy-anchor-paced-target fp-pcoh 'main-army 'commit (map (lambda (u) (hash-ref u 'id)) p-homog)
                                          112.0 80.0 32.0 32.0
                                          #:nav-meta (hasheq 'precontact-coh-timed-out? #t))
      "W55-P0-2B: Pre-contact cohesion pacing respects 5.0s timeout release from nav-meta")

     ;; Part B (W55-P0-2B): Strung-out Zerg Roach/Hydra/Ling army at 20t approach activates <=18t cohesion pacing!
     (define z-rear (append (for/list ([i (in-range 5)]) (mk-unit (+ 29101 i) 'hydralisk 70.0 (+ 79.0 (* 0.4 i))))
                            (for/list ([i (in-range 5)]) (mk-unit (+ 29111 i) 'roach 72.0 (+ 79.0 (* 0.4 i))))))
     (define z-lead (for/list ([i (in-range 8)]) (mk-unit (+ 29121 i) 'zergling 91.0 (+ 79.0 (* 0.3 i)))))
     (define z-mix55 (append z-rear z-lead))
     (define fp-zcoh (build-frame-perception 15000 z-mix55 (list (mk-bldg 29100 'hatchery 32.0 32.0)) e-p20 '() #:race 'Zerg))
     (define pace-z55
       (compute-convoy-anchor-paced-target fp-zcoh 'main-army 'commit (map (lambda (u) (hash-ref u 'id)) z-mix55)
                                           112.0 80.0 32.0 32.0))
     (check-not-false pace-z55 "W55-P0-2B: Strung-out Zerg Roach/Hydra/Ling army activates <=18t pre-contact cohesion pacing")
     (check-true (<= (abs (- (vector-ref pace-z55 0) 72.0)) 9.0)
                 "W55-P0-2B: Paced Zerg target stays <=9.0t of cohort median @(72, 80)")

     ;; Part C (W55-P0-3): Late-game (14:00 = 18816f) 4-Zealot (8 sup) 'harass-prong-a routes via outer-flank waypoint + shift-queues attack!
     (define reg-ch55 (make-squad-registry))
     (define zlt-4 (for/list ([i (in-range 4)]) (mk-unit (+ 29201 i) 'zealot 64.0 (+ 38.0 (* 0.4 i)))))
     (define zlt-tags (map (lambda (u) (hash-ref u 'id)) zlt-4))
     (for ([t (in-list zlt-tags)]) (hash-set! (squad-registry-tag-owner reg-ch55) t 'harass-prong-a))
     (define hsq-ch55 (hash-ref (squad-registry-squads reg-ch55) 'harass-prong-a))
     (set-squad-record-state! hsq-ch55 'commit)
     (set-squad-record-state-entered-frame! hsq-ch55 18816)
     (set-squad-record-objective-x! hsq-ch55 150.0)
     (set-squad-record-objective-y! hsq-ch55 100.0)
     (hash-set! (squad-registry-tether-map reg-ch55) 0 (hasheq 'harass-flank-wp '(106.0 . 50.0)))
     (define fp-ch55 (build-frame-perception 18816 zlt-4 (list (mk-bldg 29200 'nexus 32.0 32.0)) '() '() #:race 'Protoss))
     (define sv-ch55 (squad-view 'harass-prong-a 'commit zlt-tags #f 64.0 38.5 8.0 #f))
     (define oledger-ch55 (make-order-ledger))
     (define bs-ch1
       (step-squad-micro! reg-ch55 (make-squad-ability-state) fp-ch55 (list sv-ch55)
                          (make-default-fairplay-tactical-budget #:frame 18816 #:cam-x 32.0 #:cam-y 32.0
                                                                 #:camera-fixated? #t #:max-onscreen-batches 2 #:max-offscreen-batches 2)
                          oledger-ch55))
     (check-not-false (findf (lambda (b) (and (eq? (tactical-command-batch-squad-id b) 'harass-prong-a)
                                              (eq? (tactical-command-batch-kind b) 'batch-move)
                                              (not (tactical-command-batch-queue? b))))
                             bs-ch1)
                      "W55-P0-3: Late-game 4-Zealot counter-harass emits outer-flank batch-move waypoint first")
     (define bs-ch2
       (step-squad-micro! reg-ch55 (make-squad-ability-state)
                          (build-frame-perception 18820 zlt-4 (list (mk-bldg 29200 'nexus 32.0 32.0)) '() '() #:race 'Protoss)
                          (list sv-ch55)
                          (make-default-fairplay-tactical-budget #:frame 18820 #:cam-x 32.0 #:cam-y 32.0
                                                                 #:camera-fixated? #t #:max-onscreen-batches 2 #:max-offscreen-batches 2)
                          oledger-ch55))
     (check-not-false (findf (lambda (b) (and (eq? (tactical-command-batch-squad-id b) 'harass-prong-a)
                                              (eq? (tactical-command-batch-kind b) 'batch-attack-pos)
                                              (eq? (tactical-command-batch-queue? b) #t)))
                             bs-ch2)
                      "W55-P0-3: Late-game 4-Zealot counter-harass shift-queues (queue?=#t) batch-attack-pos onto enemy outer expansion"))

   ;; -------------------------------------------------------------------------
   ;; 32. Wave 56 Lane 3: W56-P0-1 (Priority-0 AoE Dodge, BBox, Domain Filter,
   ;;     ParasiticBomb Peel, <=6f Re-Split), W56-P0-2A (Stimmed Marine Kite),
   ;;     W56-P1-4 (Tempest Focus-Fire), W56-P1-5 (Sub-4 Baneling Light Peel)
   ;; -------------------------------------------------------------------------
   (test-case "W56-P0-1: Priority-0 AoE dodge before abilities (0 dup tags), >16t vanguard bbox, air ignores Liberator, ParasiticBomb peel, <=6f re-split"
     ;; 1a. Priority-0 PsiStorm dodge runs BEFORE Stimpack/abilities with 0 duplicate unit-tag collisions
     (define reg-p0 (make-squad-registry))
     (define ab-p0 (make-squad-ability-state))
     (define mar-p0 (for/list ([i (in-range 6)]) (mk-unit (+ 31001 i) 'marine (+ 99.5 (* 0.25 i)) 100.0)))
     (define mar-tags-p0 (map (lambda (u) (hash-ref u 'id)) mar-p0))
     (for ([t (in-list mar-tags-p0)]) (hash-set! (squad-registry-tag-owner reg-p0) t 'main-army))
     (define msq-p0 (hash-ref (squad-registry-squads reg-p0) 'main-army))
     (set-squad-record-state! msq-p0 'commit)
     (set-squad-record-state-entered-frame! msq-p0 9900)
     (set-squad-record-objective-x! msq-p0 115.0)
     (set-squad-record-objective-y! msq-p0 100.0)
     (define e-p0 (for/list ([i (in-range 4)]) (mk-unit (+ 31901 i) 'stalker 105.5 (+ 99.0 (* 0.5 i)))))
     (define fp-p0 (build-frame-perception 10000 mar-p0 (list (mk-bldg 31000 'orbital-command 32.0 32.0)) e-p0 '() #:race 'Terran))
     (define sv-p0 (squad-view 'main-army 'commit mar-tags-p0 #f 100.1 100.0 6.0 #f))
     (define storm-eff (list (hasheq 'type 'psi-storm 'x 100.0 'y 100.0 'radius 2.0 'alliance 4)))
     (define bud-p0 (make-default-fairplay-tactical-budget #:frame 10000 #:cam-x 100.0 #:cam-y 100.0
                                                           #:camera-fixated? #t #:focused-squad-id 'main-army
                                                           #:max-onscreen-batches 2 #:max-offscreen-batches 1))
     (define bs-p0 (step-squad-micro! reg-p0 ab-p0 fp-p0 (list sv-p0) bud-p0 (make-order-ledger)
                                      #:effects storm-eff #:ally-upgrades '(stimpack)))
     (define mv-p0 (filter (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-move)) bs-p0))
     (check-true (pair? mv-p0) "W56-P0-1: Marines inside active PsiStorm dodge via batch-move BEFORE Stimpack")
     (define seen-p0 (make-hasheqv))
     (define dup-p0 0)
     (for ([b (in-list bs-p0)])
       (for ([t (in-list (tactical-command-batch-unit-tags b))])
         (if (hash-has-key? seen-p0 t) (set! dup-p0 (+ dup-p0 1)) (hash-set! seen-p0 t #t))))
     (check-equal? dup-p0 0 "W56-P0-1: Priority-0 dodge + abilities must emit 0 duplicate unit tags")
     (check-true (for/and ([t (in-list mar-tags-p0)])
                   (for/or ([b (in-list mv-p0)]) (not (not (memv t (tactical-command-batch-unit-tags b))))))
                 "W56-P0-1: Every Marine inside PsiStorm receives a dodge batch-move")

     ;; 1b. Multi-AoE <=6f re-split: new distinct Storm at frame+6 (10006) triggers re-split dodge!
     (define storm-eff-2 (list (hasheq 'type 'psi-storm 'x 100.0 'y 100.0 'radius 2.0 'alliance 4)
                               (hasheq 'type 'psi-storm 'x 102.2 'y 100.0 'radius 2.0 'alliance 4)))
     (define fp-p0b (build-frame-perception 10006 mar-p0 (list (mk-bldg 31000 'orbital-command 32.0 32.0)) e-p0 '() #:race 'Terran))
     (define bud-p0b (struct-copy fairplay-tactical-budget bud-p0 [frame 10006]))
     (define bs-p0b (step-squad-micro! reg-p0 ab-p0 fp-p0b (list sv-p0) bud-p0b (make-order-ledger)
                                       #:effects storm-eff-2 #:ally-upgrades '(stimpack)))
     (check-true (pair? (filter (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-move)) bs-p0b))
                 "W56-P0-1: Distinct new AoE landing 6f later triggers <=6f re-split dodge")

     ;; 1c. Visible-unit bbox scan: vanguard units >16t from squad centroid detect & dodge incoming Bile!
     (define rear-vg (for/list ([i (in-range 8)]) (mk-unit (+ 31101 i) 'marine 72.0 (+ 99.0 (* 0.3 i)))))
     (define lead-vg (for/list ([i (in-range 2)]) (mk-unit (+ 31121 i) 'marine 97.0 (+ 99.8 (* 0.4 i))))) ; 20t from centroid @(77, 100)!
     (define all-vg (append rear-vg lead-vg))
     (define fp-vg (build-frame-perception 10100 all-vg (list (mk-bldg 31100 'orbital-command 32.0 32.0)) '() '() #:race 'Terran))
     (define bile-vg (list (hasheq 'type 'corrosive-bile 'x 97.0 'y 100.0 'radius 1.5 'alliance 4)))
     (check-true (pair? (extract-live-hazards fp-vg 77.0 100.0 bile-vg #:units lead-vg))
                 "W56-P0-1: extract-live-hazards bbox scan detects Bile 20t (>16t) from centroid on vanguard units")
     (define reg-vg (make-squad-registry))
     (define vg-tags (map (lambda (u) (hash-ref u 'id)) all-vg))
     (for ([t (in-list vg-tags)]) (hash-set! (squad-registry-tag-owner reg-vg) t 'main-army))
     (define sv-vg (squad-view 'main-army 'commit vg-tags #f 77.0 100.0 10.0 #f))
     (define bud-vg (make-default-fairplay-tactical-budget #:frame 10100 #:cam-x 95.0 #:cam-y 100.0
                                                           #:camera-fixated? #t #:focused-squad-id 'main-army
                                                           #:max-onscreen-batches 2 #:max-offscreen-batches 1))
     (define bs-vg (step-squad-micro! reg-vg (make-squad-ability-state) fp-vg (list sv-vg) bud-vg (make-order-ledger)
                                      #:effects bile-vg))
     (check-true (not (not (findf (lambda (b) (and (eq? (tactical-command-batch-kind b) 'batch-move)
                                                   (memv 31121 (tactical-command-batch-unit-tags b))))
                                  bs-vg)))
                 "W56-P0-1: Vanguard unit 20t ahead of squad centroid dodges Ravager Corrosive Bile")

     ;; 1d. Air/Ground domain filter: air Vikings IGNORE ground-only Liberator Defender Zone while ground Marines dodge!
     (define reg-dom (make-squad-registry))
     (define vik-4 (for/list ([i (in-range 4)]) (hash-set (mk-unit (+ 31201 i) 'viking (+ 100.0 (* 0.3 i)) 100.0) 'flying? #t)))
     (define mar-4 (for/list ([i (in-range 4)]) (mk-unit (+ 31211 i) 'marine (+ 100.0 (* 0.3 i)) 100.5)))
     (define mix-dom (append vik-4 mar-4))
     (define mix-tags (map (lambda (u) (hash-ref u 'id)) mix-dom))
     (for ([t (in-list mix-tags)]) (hash-set! (squad-registry-tag-owner reg-dom) t 'main-army))
     (define msq-dom (hash-ref (squad-registry-squads reg-dom) 'main-army))
     (set-squad-record-state! msq-dom 'commit)
     (set-squad-record-state-entered-frame! msq-dom 10150)
     (define e-lib (list (hash-set (mk-unit 31951 'liberator-ag 105.0 100.0) 'flying? #t)))
     (define lib-eff (list (hasheq 'type 'liberator-defender-zone 'x 100.5 'y 100.0 'radius 5.0 'alliance 4)))
     (define fp-dom (build-frame-perception 10200 mix-dom (list (mk-bldg 31200 'orbital-command 32.0 32.0)) e-lib '() #:race 'Terran))
     (define sv-dom (squad-view 'main-army 'commit mix-tags #f 100.5 100.2 12.0 #f))
     (define bud-dom (make-default-fairplay-tactical-budget #:frame 10200 #:cam-x 100.0 #:cam-y 100.0
                                                            #:camera-fixated? #t #:focused-squad-id 'main-army
                                                            #:max-onscreen-batches 3 #:max-offscreen-batches 1))
     (define bs-dom (step-squad-micro! reg-dom (make-squad-ability-state) fp-dom (list sv-dom) bud-dom (make-order-ledger)
                                       #:effects lib-eff))
     (define dom-mv (filter (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-move)) bs-dom))
     (check-true (not (not (findf (lambda (b) (memv 31211 (tactical-command-batch-unit-tags b))) dom-mv)))
                 "W56-P0-1: Ground Marines inside Liberator AG circle dodge out cleanly")
     (check-false (findf (lambda (b) (memv 31201 (tactical-command-batch-unit-tags b))) dom-mv)
                  "W56-P0-1: Flying Vikings NEVER flee ground-only Liberator Defender Zone")

     ;; 1e. Parasitic Bomb (buff-132 & dummy-824) flyer peel + ground immunity
     (define reg-pb (make-squad-registry))
     (define vik-bombed (hash-set (hash-set (mk-unit 31301 'viking 100.0 100.0) 'flying? #t) 'buffs '(132)))
     (define vik-ok (for/list ([i (in-range 5)]) (hash-set (mk-unit (+ 31302 i) 'viking (+ 100.6 (* 0.25 i)) 100.0) 'flying? #t)))
     (define mar-under (for/list ([i (in-range 4)]) (mk-unit (+ 31311 i) 'marine (+ 100.2 (* 0.25 i)) 100.0)))
     (define pb-all (cons vik-bombed (append vik-ok mar-under)))
     (define pb-tags (map (lambda (u) (hash-ref u 'id)) pb-all))
     (for ([t (in-list pb-tags)]) (hash-set! (squad-registry-tag-owner reg-pb) t 'main-army))
     (define fp-pb (build-frame-perception 10300 pb-all (list (mk-bldg 31300 'orbital-command 32.0 32.0))
                                           (list (mk-unit 31961 'viper 109.0 100.0)) '() #:race 'Terran))
     (define sv-pb (squad-view 'main-army 'commit pb-tags #f 100.5 100.0 16.0 #f))
     (define bud-pb (make-default-fairplay-tactical-budget #:frame 10300 #:cam-x 100.0 #:cam-y 100.0
                                                           #:camera-fixated? #t #:focused-squad-id 'main-army
                                                           #:max-onscreen-batches 3 #:max-offscreen-batches 1))
     (define bs-pb (step-squad-micro! reg-pb (make-squad-ability-state) fp-pb (list sv-pb) bud-pb (make-order-ledger)))
     (define pb-peel-b (findf (lambda (b) (and (eq? (tactical-command-batch-kind b) 'batch-move)
                                               (equal? (tactical-command-batch-unit-tags b) '(31301))))
                              bs-pb))
     (check-not-false pb-peel-b "W56-P0-1: Parasitic-Bombed (buff-132) Viking peels away from allied air flock")
     (check-true (< (tactical-command-batch-target-x pb-peel-b) 97.0)
                 "W56-P0-1: Bombed Viking peels cleanly away from flock centroid @(101.1, 100.0)")
     (check-false (findf (lambda (b) (and (eq? (tactical-command-batch-kind b) 'batch-move)
                                          (memv 31311 (tactical-command-batch-unit-tags b))))
                         bs-pb)
                  "W56-P0-1: Ground Marines ignore air-only Parasitic Bomb hazard")
     ;; Also verify dummy-824 detection in extract-live-hazards
     (define pb-dummy (hash-set (mk-unit 31970 'parasitic-bomb-dummy 101.0 100.0) 'type-id 824))
     (define fp-pbd (build-frame-perception 10310 vik-ok '() (list pb-dummy) '() #:race 'Terran))
     (check-true (not (not (findf (lambda (hz) (eq? (fourth hz) 'parasitic-bomb))
                                  (extract-live-hazards fp-pbd 101.0 100.0 '() #:units vik-ok))))
                 "W56-P0-1: extract-live-hazards detects parasitic-bomb-dummy (type-id 824)"))

   (test-case "W56-P0-2A: Stimmed Marines (cd=7.0f) with >=3 Marauders stutter-step cleanly and never cancel <=2.5f fire windup"
     (define reg-sk (make-squad-registry))
     (define mrd-4 (for/list ([i (in-range 4)]) (mk-unit (+ 32001 i) 'marauder 95.0 (+ 99.0 (* 0.4 i)) #:cd 0.0)))
     (define mar-stim-6
       (for/list ([i (in-range 6)])
         (hash-set (hash-set (mk-unit (+ 32011 i) 'marine 94.5 (+ 98.8 (* 0.4 i)))
                             'weapon-cooldown-frames 7.0)
                   'buffs '(27)))) ; Stimpack buff-27, cd=7.0f (full Stim Marine cd=9.1f!)
     (define bio-sk (append mrd-4 mar-stim-6))
     (define bio-sk-tags (map (lambda (u) (hash-ref u 'id)) bio-sk))
     (for ([t (in-list bio-sk-tags)]) (hash-set! (squad-registry-tag-owner reg-sk) t 'main-army))
     (define msq-sk (hash-ref (squad-registry-squads reg-sk) 'main-army))
     (set-squad-record-state! msq-sk 'commit)
     (set-squad-record-state-entered-frame! msq-sk 11000)
     (define e-sk (for/list ([i (in-range 5)]) (mk-unit (+ 32901 i) 'stalker 99.5 (+ 99.0 (* 0.4 i)))))
     (define fp-sk (build-frame-perception 11020 bio-sk (list (mk-bldg 32000 'orbital-command 32.0 32.0)) e-sk '() #:race 'Terran))
     (define sv-sk (squad-view 'main-army 'commit bio-sk-tags #f 94.7 99.8 14.0 #f))
     (define bud-sk (make-default-fairplay-tactical-budget #:frame 11020 #:cam-x 97.0 #:cam-y 100.0
                                                           #:camera-fixated? #t #:focused-squad-id 'main-army
                                                           #:max-onscreen-batches 3 #:max-offscreen-batches 1))
     (define bs-sk (step-squad-micro! reg-sk (make-squad-ability-state) fp-sk (list sv-sk) bud-sk (make-order-ledger)))
     (define mv-sk (findf (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-move)) bs-sk))
     (define atk-sk (findf (lambda (b) (memq (tactical-command-batch-kind b) '(batch-attack-pos batch-attack-unit))) bs-sk))
     (check-not-false mv-sk "W56-P0-2A: Stimmed Marines (cd=7.0f) with >=3 Marauders emit batched stutter-step batch-move")
     (check-true (and (= (length (tactical-command-batch-unit-tags mv-sk)) 6)
                      (not (not (memv 32011 (tactical-command-batch-unit-tags mv-sk)))))
                 "W56-P0-2A: All 6 cooling Stimmed Marines stutter-step in one batched cohort")
     (check-not-false atk-sk "W56-P0-2A: 4 ready Marauders fire simultaneously in their own cohort")
     ;; Windup guard: at cd=2.0f (<=2.5f before firing), Stimmed Marines must NOT emit batch-move!
     (define mar-windup-6
       (for/list ([i (in-range 6)])
         (hash-set (hash-set (mk-unit (+ 32011 i) 'marine 94.5 (+ 98.8 (* 0.4 i)))
                             'weapon-cooldown-frames 2.0)
                   'buffs '(27))))
     (define fp-sk2 (build-frame-perception 11040 (append mrd-4 mar-windup-6)
                                            (list (mk-bldg 32000 'orbital-command 32.0 32.0)) e-sk '() #:race 'Terran))
     (define bs-sk2 (step-squad-micro! reg-sk (make-squad-ability-state) fp-sk2 (list sv-sk)
                                       (struct-copy fairplay-tactical-budget bud-sk [frame 11040]) (make-order-ledger)))
     (check-false (findf (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-move)) bs-sk2)
                  "W56-P0-2A: Stimmed Marines in last <=2.5f fire windup (cd=2.0f) NEVER receive a cancelling batch-move"))

   (test-case "W56-P1-4 & W56-P1-5: Tempest focus-fire on Sieged Tanks/Liberators/BCs AND sub-4 Baneling Light-target priority"
     ;; Part A (W56-P1-4): 4 Tempests + 6 Zealots vs Sieged Tank + Liberator AG + Marines -> Tempests focus-fire siege/capital via batch-attack-unit!
     (define reg-tp (make-squad-registry))
     (define tp-4 (for/list ([i (in-range 4)]) (hash-set (mk-unit (+ 33001 i) 'tempest 90.0 (+ 99.0 (* 0.5 i))) 'flying? #t)))
     (define zlt-6 (for/list ([i (in-range 6)]) (mk-unit (+ 33011 i) 'zealot 94.0 (+ 98.5 (* 0.4 i)))))
     (define tp-all (append tp-4 zlt-6))
     (define tp-tags (map (lambda (u) (hash-ref u 'id)) tp-all))
     (for ([t (in-list tp-tags)]) (hash-set! (squad-registry-tag-owner reg-tp) t 'main-army))
     (define msq-tp (hash-ref (squad-registry-squads reg-tp) 'main-army))
     (set-squad-record-state! msq-tp 'commit)
     (set-squad-record-state-entered-frame! msq-tp 14000)
     (define e-tank-id 33901)
     (define e-bc-id 33902)
     (define e-tp-mix
       (append (list (mk-unit e-tank-id 'siege-tank-sieged 99.5 100.0)
                     (hash-set (mk-unit e-bc-id 'battlecruiser 102.0 100.0) 'flying? #t))
               (for/list ([i (in-range 6)]) (mk-unit (+ 33911 i) 'marine 96.0 (+ 98.5 (* 0.4 i))))))
     (define fp-tp (build-frame-perception 14020 tp-all (list (mk-bldg 33000 'nexus 32.0 32.0)) e-tp-mix '() #:race 'Protoss))
     (define sv-tp (squad-view 'main-army 'commit tp-tags #f 92.4 99.6 28.0 #f))
     (define bud-tp (make-default-fairplay-tactical-budget #:frame 14020 #:cam-x 96.0 #:cam-y 100.0
                                                           #:camera-fixated? #t #:focused-squad-id 'main-army
                                                           #:max-onscreen-batches 3 #:max-offscreen-batches 1))
     (define bs-tp (step-squad-micro! reg-tp (make-squad-ability-state) fp-tp (list sv-tp) bud-tp (make-order-ledger)))
     (define tp-atk-b (findf (lambda (b) (and (eq? (tactical-command-batch-kind b) 'batch-attack-unit)
                                              (memv 33001 (tactical-command-batch-unit-tags b))))
                             bs-tp))
     (check-not-false tp-atk-b "W56-P1-4: Tempest cohort emits batch-attack-unit focus-fire instead of generic ground attack-pos")
     (check-true (not (not (memv (tactical-command-batch-target-tag tp-atk-b) (list e-tank-id e-bc-id))))
                 "W56-P1-4: Tempests focus-fire high-value Sieged Tank or Battlecruiser instead of frontline Marines")

     ;; Part B (W56-P1-5): Sub-4 Banelings (2 Banes + 8 Roaches) peel onto Light Marines behind Armored Marauders!
     (define reg-bn (make-squad-registry))
     (define bane-2 (list (mk-unit 34001 'baneling 98.0 100.0)
                          (mk-unit 34002 'baneling 98.2 100.4)))
     (define roach-8 (for/list ([i (in-range 8)]) (mk-unit (+ 34011 i) 'roach 96.0 (+ 98.5 (* 0.4 i)))))
     (define bn-all (append bane-2 roach-8))
     (define bn-tags (map (lambda (u) (hash-ref u 'id)) bn-all))
     (for ([t (in-list bn-tags)]) (hash-set! (squad-registry-tag-owner reg-bn) t 'main-army))
     (define msq-bn (hash-ref (squad-registry-squads reg-bn) 'main-army))
     (set-squad-record-state! msq-bn 'commit)
     (set-squad-record-state-entered-frame! msq-bn 15000)
     ;; Armored Marauders directly in front @(100.5, 100), Light Marines clustered behind @(104.5, 100)
     (define e-bn-mix
       (append (for/list ([i (in-range 4)]) (mk-unit (+ 34901 i) 'marauder 100.5 (+ 99.2 (* 0.4 i))))
               (for/list ([i (in-range 6)]) (mk-unit (+ 34911 i) 'marine 104.5 (+ 99.0 (* 0.35 i))))))
     (define fp-bn (build-frame-perception 15020 bn-all (list (mk-bldg 34000 'hatchery 32.0 32.0)) e-bn-mix '() #:race 'Zerg))
     (define sv-bn (squad-view 'main-army 'commit bn-tags #f 96.4 99.8 17.0 #f))
     (define bud-bn (make-default-fairplay-tactical-budget #:frame 15020 #:cam-x 100.0 #:cam-y 100.0
                                                           #:camera-fixated? #t #:focused-squad-id 'main-army
                                                           #:max-onscreen-batches 3 #:max-offscreen-batches 1))
     (define bs-bn (step-squad-micro! reg-bn (make-squad-ability-state) fp-bn (list sv-bn) bud-bn (make-order-ledger)))
     (define bn-b (findf (lambda (b) (and (memv 34001 (tactical-command-batch-unit-tags b))
                                          (memv 34002 (tactical-command-batch-unit-tags b))
                                          (= (length (tactical-command-batch-unit-tags b)) 2)))
                         bs-bn))
     (check-not-false bn-b "W56-P1-5: 2 Banelings (<4 gate removed!) peel cleanly onto Light Marines instead of Armored Marauders")
     (check-equal? (tactical-command-batch-kind bn-b) 'batch-move
                   "W56-P1-5: Sub-4 Banelings >2.2t from Marines move-roll past Armored Marauders toward Light Marine clump")
     (check-true (> (tactical-command-batch-target-x bn-b) 103.5)
                 "W56-P1-5: Sub-4 Baneling move-roll targets Light Marine clump @(104.5, 100), past front Marauders @(100.5, 100)")
     ;; A lone light unit must not trigger an attack on the way to a
     ;; better splash target. A dense screen is itself a good target.
     (define (screen-order screen-size target-count target-type order)
       (define reg (make-squad-registry))
       (for ([t (in-list order)]) (hash-set! (squad-registry-tag-owner reg) t 'main-army))
       (define sq (hash-ref (squad-registry-squads reg) 'main-army))
       (set-squad-record-state! sq 'commit)
       (set-squad-record-state-entered-frame! sq 15000)
       (define enemies
         (append (for/list ([i (in-range screen-size)])
                   (mk-unit (+ 34901 i) 'zergling 100.1 (+ 100.0 (* 0.4 i))))
                 (for/list ([i (in-range target-count)])
                   (mk-unit (+ 34911 i) target-type 104.5 (+ 99.0 (* 0.35 i))))))
       (define fp
         (build-frame-perception 15020 bn-all (list (mk-bldg 34000 'hatchery 32.0 32.0))
                                 enemies (list (mk-bldg 34999 'hatchery 108.0 100.0)) #:race 'Zerg))
       (define orders
         (step-squad-micro! reg (make-squad-ability-state) fp
                            (list (squad-view 'main-army 'commit order #f 96.4 99.8 17.0 #f))
                            bud-bn (make-order-ledger)))
       (findf (lambda (b) (memv 34001 (tactical-command-batch-unit-tags b))) orders))
     (for* ([order (in-list (list bn-tags (reverse bn-tags)))]
            [target (in-list '(drone marine))])
       (define approach (screen-order 1 8 target order))
       (check-equal? (tactical-command-batch-kind approach) 'batch-move)
       (check-equal? (tactical-command-batch-target-x approach) 104.5)
       (check-equal? (sort (tactical-command-batch-unit-tags approach) <) '(34001 34002))
       (define contact (screen-order 8 2 target order))
       (check-equal? (tactical-command-batch-kind contact) 'batch-attack-unit)
       (check-true (<= 34901 (tactical-command-batch-target-tag contact) 34908)))
     ;; The rear Baneling sees a different Marine first. The leading
     ;; Baneling is already in contact on the far side of the screen.
     (define contact-units
       (append (list (mk-unit 34001 'baneling 98.0 98.0)
                     (mk-unit 34002 'baneling 103.5 102.0)) roach-8))
     (define contact-fp
       (build-frame-perception 15024 contact-units '()
                               (list (mk-unit 34921 'marine 101.0 98.0)
                                     (mk-unit 34922 'marine 104.5 102.0))
                               '() #:race 'Zerg))
     (for ([order (in-list (list bn-tags (reverse bn-tags)))])
       (define contact-reg (make-squad-registry))
       (for ([t (in-list order)]) (hash-set! (squad-registry-tag-owner contact-reg) t 'main-army))
       (define sq (hash-ref (squad-registry-squads contact-reg) 'main-army))
       (set-squad-record-state! sq 'commit)
       (set-squad-record-state-entered-frame! sq 15000)
       (define batches
         (step-squad-micro! contact-reg (make-squad-ability-state) contact-fp
                            (list (squad-view 'main-army 'commit order #f 96.4 99.8 17.0 #f))
                            bud-bn (make-order-ledger)))
       (define hit (findf (lambda (b) (memv 34002 (tactical-command-batch-unit-tags b))) batches))
       (check-not-false hit (format "~a" batches))
       (check-equal? (tactical-command-batch-kind hit) 'batch-attack-unit)
       (check-equal? (tactical-command-batch-target-tag hit) 34922
                     "Either squad order should attack the Marine in contact")))

   (test-case "A staged melee group does not wrap into a forecast loss before firing range"
     (define (play state action frame)
       (define reg (make-squad-registry))
       (define army (for/list ([i (in-range 10)])
                      (mk-unit (+ 36001 i) 'zergling 80.0 (+ 78.0 (* i 0.4)))))
       (define tags (map (lambda (u) (hash-ref u 'id)) army))
       (define enemy (for/list ([i (in-range 7)])
                       (mk-unit (+ 37001 i) 'marine 87.0 (+ 78.0 (* i 0.5)))))
       (define sq (hash-ref (squad-registry-squads reg) 'main-army))
       (define v (sim-verdict -200.0 -40.0 0.65 0.60 0.0 9.5 #f action 37001))
       (for ([tag (in-list tags)]) (hash-set! (squad-registry-tag-owner reg) tag 'main-army))
       (set-squad-record-state! sq state)
       (set-squad-record-state-entered-frame! sq frame)
       (set-squad-record-verdict! sq v)
       (set-squad-record-anchor-x! sq 74.0)
       (set-squad-record-anchor-y! sq 80.0)
       (define fp (build-frame-perception frame army (list (mk-bldg 36000 'hatchery 32.0 32.0))
                                          enemy '() #:race 'Zerg))
       (define budget (make-default-fairplay-tactical-budget
                       #:frame frame #:cam-x 80.0 #:cam-y 80.0 #:camera-fixated? #t
                       #:focused-squad-id 'main-army #:max-onscreen-batches 3 #:max-offscreen-batches 0))
       (step-squad-micro! reg (make-squad-ability-state) fp
                          (list (squad-view 'main-army state tags #f 80.0 80.0 5.0 v))
                          budget (make-order-ledger)))
     (define pull (play 'stage 'standoff 16000))
     (check-equal? (length pull) 1)
     (check-equal? (tactical-command-batch-kind (car pull)) 'batch-move)
     (check-true (< (tactical-command-batch-target-x (car pull)) 80.0))
     (check-equal? (length (tactical-command-batch-unit-tags (car pull))) 10)
     (define wrap (play 'commit 'commit 16024))
     (check-equal? (length wrap) 2)
     (for ([b (in-list wrap)]) (check-true (> (tactical-command-batch-target-x b) 80.0))))

   (test-case "A mixed group saves Banelings while Zerglings handle an isolated armored pursuer"
     (define banes
       (for/list ([i (in-range 8)]) (mk-unit (+ 34001 i) 'baneling 66.0 (+ 100.5 (* i 0.5)))))
     (define lings
       (for/list ([i (in-range 24)])
         (mk-unit (+ 34021 i) 'zergling (+ 57.0 (modulo i 4)) (+ 102.0 (quotient i 4)))))
     (define army (append banes lings))
     (define tags (map (lambda (u) (hash-ref u 'id)) army))
     (define (orders sym order [slots 3] [attacking? #f])
       (define reg (make-squad-registry))
       (for ([tag (in-list tags)]) (hash-set! (squad-registry-tag-owner reg) tag 'main-army))
       (define sq (hash-ref (squad-registry-squads reg) 'main-army))
       (set-squad-record-state! sq 'stage)
       (set-squad-record-state-entered-frame! sq 15000)
       (define active
         (if attacking?
             (append (for/list ([u (in-list banes)]) (hash-set u 'order-ability-id 23)) lings)
             army))
       (define fp (build-frame-perception 15024 active (list (mk-bldg 34000 'hatchery 32.0 132.0))
                                          (list (mk-unit 34901 sym 73.9 97.8)) '() #:race 'Zerg))
       (define budget (make-default-fairplay-tactical-budget
                       #:frame 15024 #:cam-x 66.0 #:cam-y 102.0 #:camera-fixated? #t
                       #:focused-squad-id 'main-army #:max-onscreen-batches slots #:max-offscreen-batches 1))
       (step-squad-micro! reg (make-squad-ability-state) fp
                          (list (squad-view 'main-army 'stage order #f 60.2 104.1 24.0 #f))
                          budget (make-order-ledger)))
     (define (command bs tag)
       (findf (lambda (b) (memv tag (tactical-command-batch-unit-tags b))) bs))
     (for* ([kind '(marauder stalker)] [order (list tags (reverse tags))])
       (define bs (orders kind order))
       (define roll (command bs 34001))
       (check-not-false roll)
       (check-equal? (tactical-command-batch-kind roll) 'batch-move)
       (check-equal? (length (tactical-command-batch-unit-tags roll)) 8)
       (check-true (< (tactical-command-batch-target-x roll) 66.0))
       (check-not-false (memq (tactical-command-batch-kind (command bs 34021))
                              '(batch-attack-unit batch-attack-pos))))
     (define single (orders 'marauder tags 1))
     (check-equal? (length single) 1)
     (check-not-false (command single 34021))
     (define cancel (orders 'marauder tags 1 #t))
     (check-equal? (length cancel) 1)
     (check-equal? (tactical-command-batch-kind (command cancel 34001)) 'batch-move)
     (define light (command (orders 'marine tags) 34001))
     (check-equal? (tactical-command-batch-kind light) 'batch-move)
     (check-true (> (tactical-command-batch-target-x light) 66.0)))

   ;; --------------------------------------------------------------------------
   ;; 19. Wave 57 Lane 4 (W57-P0-1): Viking 9t vs 6t Air-Kiting & General Capital-Air Standoff
   ;; --------------------------------------------------------------------------
   (test-case "W57-P0-1: Viking cohort kites Battlecruisers (9t vs 6t, lowest-HP focus, >=4 batched, 0 dup tags) & <12 Vikings hold >=16t standoff vs >=4 Tempests (0 Cannons)"
     ;; Part A: 8 Vikings (4 ready cd=0, 4 cooling cd=14) at 6.0t from 2 Battlecruisers (one injured lowest-HP!)
     ;; Ready 4 Vikings focus lowest-HP BC; cooling 4 Vikings step cleanly back to >=8.5t standoff!
     (define reg-vk57 (make-squad-registry))
     (define ready-vk-4
       (for/list ([i (in-range 4)])
         (mk-unit (+ 35001 i) 'viking-fighter 84.0 (+ 79.0 (* 0.5 i)) #:cd 0.0 #:flying? #t)))
     (define cool-vk-4
       (for/list ([i (in-range 4)])
         (mk-unit (+ 35011 i) 'viking-fighter 84.0 (+ 79.2 (* 0.5 i)) #:cd 14.0 #:flying? #t)))
     (define vk-8-all (append ready-vk-4 cool-vk-4))
     (define vk-8-tags (map (lambda (u) (hash-ref u 'id)) vk-8-all))
     (for ([t (in-list vk-8-tags)]) (hash-set! (squad-registry-tag-owner reg-vk57) t 'main-army))
     (set-squad-record-state! (hash-ref (squad-registry-squads reg-vk57) 'main-army) 'commit)
     (define bc-full (hash-set (mk-unit 35901 'battlecruiser 90.0 79.5 #:hp 550.0 #:flying? #t) 'max-hp 550.0))
     (define bc-low  (hash-set (mk-unit 35902 'battlecruiser 90.0 80.5 #:hp 180.0 #:flying? #t) 'max-hp 550.0))
     (define fp-vk57
       (build-frame-perception 16000 vk-8-all (list (mk-bldg 35000 'command-center 32.0 32.0))
                               (list bc-full bc-low) '() #:race 'Terran))
     (define sv-vk57 (squad-view 'main-army 'commit vk-8-tags #f 84.0 80.0 16.0 #f))
     (define bud-vk57
       (make-default-fairplay-tactical-budget
        #:frame 16000 #:cam-x 86.0 #:cam-y 80.0 #:camera-fixated? #t
        #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 0))
     (define bs-vk57 (step-squad-micro! reg-vk57 (make-squad-ability-state) fp-vk57 (list sv-vk57) bud-vk57 (make-order-ledger)))
     (define vk-atk-b (findf (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-attack-unit)) bs-vk57))
     (define vk-mv-b  (findf (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-move)) bs-vk57))
     (check-not-false vk-atk-b "W57-P0-1: Ready 4-Viking cohort emits batch-attack-unit")
     (check-equal? (tactical-command-batch-target-tag vk-atk-b) 35902
                   "W57-P0-1: Ready Vikings focus injured lowest-HP Battlecruiser")
     (check-equal? (length (tactical-command-batch-unit-tags vk-atk-b)) 4
                   "W57-P0-1: Ready cohort is cleanly batched (>=4 units)")
     (check-not-false vk-mv-b "W57-P0-1: Cooling 4-Viking cohort emits batch-move step-back")
     (check-equal? (length (tactical-command-batch-unit-tags vk-mv-b)) 4
                   "W57-P0-1: Cooling cohort is cleanly batched (>=4 units)")
     (check-true (>= (d2 90.0 80.0 (tactical-command-batch-target-x vk-mv-b) (tactical-command-batch-target-y vk-mv-b)) 8.4)
                 "W57-P0-1: Cooling Vikings step back cleanly to >=8.5t standoff outside 6.0t BC range")
     (define all-vk-issued (append (tactical-command-batch-unit-tags vk-atk-b) (tactical-command-batch-unit-tags vk-mv-b)))
     (check-equal? (length all-vk-issued) (length (remove-duplicates all-vk-issued =))
                   "W57-P0-1: Zero duplicate unit-tag commands across ready/cooling Viking cohorts")

     ;; After losing the first Carrier, the opposing Void Rays pursue the
     ;; Vikings. Keeping away from the remaining Carriers must still leave a
     ;; shot at an escort already in range.
     (define (escort-orders ready-count escort-range [n 11])
       (define fighters
         (for/list ([i (in-range n)])
           (mk-unit (+ 100 i) 'viking-fighter 86.0 (+ 97.0 (* 0.2 i))
                    #:cd (if (< i ready-count) 0.0 16.0) #:flying? #t)))
       (define tags (map (lambda (u) (hash-ref u 'id)) fighters))
       (define fleet
         (append (for/list ([i (in-range 3)])
                   (mk-unit (+ 220 i) 'void-ray (+ 86.0 escort-range) (+ 97.0 i) #:flying? #t))
                 (for/list ([i (in-range 3)])
                   (mk-unit (+ 223 i) 'carrier 98.0 (+ 97.0 i) #:flying? #t))))
       (define reg (make-squad-registry))
       (for ([tag (in-list tags)]) (hash-set! (squad-registry-tag-owner reg) tag 'main-army))
       (set-squad-record-state! (hash-ref (squad-registry-squads reg) 'main-army) 'commit)
       (step-squad-micro!
        reg (make-squad-ability-state)
        (build-frame-perception 148 fighters '() fleet '() #:race 'Terran)
        (list (squad-view 'main-army 'commit tags #f 86.0 98.0 (* 2.0 n) #f))
        (struct-copy fairplay-tactical-budget bud-vk57 [frame 148] [cam-x 91.0] [cam-y 98.0])
        (make-order-ledger)))
     (define (escort-shot? b)
       (and (eq? (tactical-command-batch-kind b) 'batch-attack-unit)
            (<= 220 (tactical-command-batch-target-tag b) 222)))
     (define volley (findf escort-shot? (escort-orders 11 6.5)))
     (check-not-false volley "Ready Vikings can fire without chasing the Carriers")
     (check-equal? (length (tactical-command-batch-unit-tags volley)) 11)
     (define split (escort-orders 6 6.5))
     (check-equal? (sort (tactical-command-batch-unit-tags (findf escort-shot? split)) <)
                   '(100 101 102 103 104 105))
     (check-equal? (sort (append-map tactical-command-batch-unit-tags split) <)
                   (range 100 111) "Each Viking has one order across both batches")
     (check-not-false
      (findf (lambda (b) (and (eq? (tactical-command-batch-kind b) 'batch-attack-unit)
                              (<= 223 (tactical-command-batch-target-tag b) 225)))
             (escort-orders 12 6.5 12))
      "A full wing still commits to the Carrier")
     (for ([orders (in-list (list (escort-orders 0 6.5) (escort-orders 11 13.0)))])
       (check-not-false (findf (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-move)) orders))
       (check-false (findf escort-shot? orders)))

     ;; Part B: General Capital-Air Viking Standoff Gate (0 Photon Cannons!)
     ;; 6 Vikings (<12 and <1.15x, 0 Thor/Marine cover) vs 4 Tempests (0 Cannons!) MUST hold >=16.0t standoff!
     (define tempests-4
       (for/list ([i (in-range 4)])
         (mk-unit (+ 36901 i) 'tempest 90.0 (+ 78.5 (* 1.0 i)) #:flying? #t)))
     (define vikings-6-sub
       (for/list ([i (in-range 6)])
         (mk-unit (+ 36001 i) 'viking-fighter 81.0 (+ 78.5 (* 0.6 i)) #:cd 0.0 #:flying? #t)))
     (define fp-vk6-nocan
       (build-frame-perception 17000 vikings-6-sub (list (mk-bldg 36000 'command-center 32.0 32.0))
                               tempests-4 '() #:race 'Terran))
     (define te-nocan
       (findf (lambda (e) (= (fp-entry-tag e) 36901))
              (fp-grid-query-radius (frame-perception-enemy-all-grid fp-vk6-nocan) 90.0 80.0 6.0)))
     (define st-nocan (viking-tempest-cannon-standoff-pt fp-vk6-nocan 81.0 80.0 te-nocan 'commit))
     (check-not-false st-nocan "W57-P0-1: <12 Vikings vs 4 Tempests (0 Cannons!) triggers generalized capital-air standoff")
     (check-false (vector-ref st-nocan 2) "W57-P0-1: Outnumbered Vikings must NOT edge-snipe into 4 Tempests")
     (check-true (>= (d2 90.0 78.5 (vector-ref st-nocan 0) (vector-ref st-nocan 1)) 16.0)
                 "W57-P0-1: Standoff anchor sits >=16.0t outside 14.0t Tempest range")
     (define reg-vk6 (make-squad-registry))
     (define vk6-tags (map (lambda (u) (hash-ref u 'id)) vikings-6-sub))
     (for ([t (in-list vk6-tags)]) (hash-set! (squad-registry-tag-owner reg-vk6) t 'main-army))
     (set-squad-record-state! (hash-ref (squad-registry-squads reg-vk6) 'main-army) 'commit)
     (define bs-vk6
       (step-squad-micro! reg-vk6 (make-squad-ability-state) fp-vk6-nocan
                          (list (squad-view 'main-army 'commit vk6-tags #f 81.0 80.0 12.0 #f))
                          (struct-copy fairplay-tactical-budget bud-vk57 [frame 17000] [cam-x 82.0])
                          (make-order-ledger)))
     (define mv-vk6 (findf (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-move)) bs-vk6))
     (check-not-false mv-vk6 "W57-P0-1: 6 outnumbered Vikings pull back via batch-move instead of diving 4 Tempests")
     (check-true (>= (d2 90.0 80.0 (tactical-command-batch-target-x mv-vk6) (tactical-command-batch-target-y mv-vk6)) 16.0)
                 "W57-P0-1: 6 Vikings move target sits >=16.0t away from Tempests")

     ;; A rear target can hide a closer firing line from the retreat calculation.
     (define staggered
       (cons (hash-set (car tempests-4) 'x 96.0) (cdr tempests-4)))
     (define fp-staggered
       (build-frame-perception 17004 vikings-6-sub '() staggered '() #:race 'Terran))
     (define rear
       (car (fp-grid-query-radius (frame-perception-enemy-all-grid fp-staggered) 96.0 78.5 1.0)))
     (define back (viking-tempest-cannon-standoff-pt fp-staggered 81.0 80.0 rear 'commit))
     (check-not-false back)
     (for* ([te (in-list staggered)] [grid? '(#f #t)])
       (define (coord i)
         (define v (vector-ref back i))
         (if grid? (* 3.0 (round (/ v 3.0))) v))
       (check-true (>= (d2 (hash-ref te 'x) (hash-ref te 'y) (coord 0) (coord 1)) 16.0)
                   "Retreat must clear the front Tempests even when targeting the rear"))

     ;; Part C: >=12 Vikings OR Thor-backed cover unlocks commit cleanly!
     (define vikings-12-mass
       (for/list ([i (in-range 12)])
         (mk-unit (+ 36101 i) 'viking-fighter 81.0 (+ 77.5 (* 0.4 i)) #:cd 0.0 #:flying? #t)))
     (define fp-vk12
       (build-frame-perception 17100 vikings-12-mass (list (mk-bldg 36000 'command-center 32.0 32.0))
                               tempests-4 '() #:race 'Terran))
     (define te-vk12
       (findf (lambda (e) (= (fp-entry-tag e) 36901))
              (fp-grid-query-radius (frame-perception-enemy-all-grid fp-vk12) 90.0 80.0 6.0)))
     (check-false (viking-tempest-cannon-standoff-pt fp-vk12 81.0 80.0 te-vk12 'commit)
                  "W57-P0-1: >=12 Vikings unlocks unified focus-fire commit vs 4 Tempests")
     (define vikings-6-with-thor
       (append vikings-6-sub (list (mk-unit 36201 'thor 82.0 80.0 #:hp 400.0))))
     (define fp-vk6-thor
       (build-frame-perception 17200 vikings-6-with-thor (list (mk-bldg 36000 'command-center 32.0 32.0))
                               tempests-4 '() #:race 'Terran))
     (define te-thor
       (findf (lambda (e) (= (fp-entry-tag e) 36901))
              (fp-grid-query-radius (frame-perception-enemy-all-grid fp-vk6-thor) 90.0 80.0 6.0)))
     (define (with-ground units)
       (define fp (build-frame-perception 17204 (append vikings-6-sub units) '() tempests-4 '() #:race 'Terran))
       (viking-tempest-cannon-standoff-pt fp 81.0 80.0 te-thor 'commit))
     (check-false (with-ground (list (mk-unit 36201 'thor 70.0 80.0)))
                  "A nearby trailing Thor can advance with the Vikings")
     (check-not-false (with-ground (list (mk-unit 36201 'thor 65.0 80.0)))
                      "A distant Thor cannot join the attack")
     (define seventh (mk-unit 36202 'viking-fighter 81.0 80.0 #:flying? #t))
     (check-false (with-ground (list seventh)) "Two volleys can kill an isolated Tempest")
     (check-not-false (with-ground (list (hash-set seventh 'x 68.0)))
                      "A reinforcement outside the group cannot add to the volley")
     (define fp-screened
       (build-frame-perception 17208 (cons seventh vikings-6-sub) '()
                               (cons (mk-unit 36910 'stalker 89.0 80.0) tempests-4) '() #:race 'Terran))
     (check-not-false (viking-tempest-cannon-standoff-pt fp-screened 81.0 80.0 te-thor 'commit)
                      "A Stalker screen prevents the early dive")
     (define (marines x)
       (for/list ([i (in-range 10)]) (mk-unit (+ 36301 i) 'marine x (+ 78.0 (* 0.4 i)))))
     (check-not-false (with-ground (marines 79.0)) "Marines behind the Vikings cannot cover the dive")
     (check-false (with-ground (marines 85.0)) "Marines in firing range can support the dive")
     (check-false (viking-tempest-cannon-standoff-pt fp-vk6-thor 81.0 80.0 te-thor 'commit)
                  "W57-P0-1: Nearby Thor AA cover within 12t unlocks Viking commit vs 4 Tempests"))

   ;; --------------------------------------------------------------------------
   ;; Wave 58 Lane 2 (W58-P0-2A & W58-P0-2B):
   ;;   - Corruptor capital-air muster standoff (>=16.0t rear muster when <12)
   ;;   - Tempest 14t cooldown kiting (13.5..14.0t) & outnumbered <0.85x standoff
   ;; --------------------------------------------------------------------------
   (test-case "Direct fire checks each weapon when a small air wing merges with Hydralisks"
     (define (focus-batches target)
       (define allies
         (cons (mk-unit 11 'corruptor 81.0 80.0 #:flying? #t)
               (for/list ([i (in-range 7)]) (mk-unit (+ 1 i) 'hydralisk 81.0 (+ 78.5 (* 0.5 i))))))
       (define enemies
         (list (mk-unit 31 target 85.0 80.0 #:hp 30.0 #:shield 0.0)
               (mk-unit 32 'warp-prism 90.0 80.0 #:flying? #t)))
       (define fp (build-frame-perception 16500 allies (list (mk-bldg 30 'hive 32.0 32.0)) enemies '() #:race 'Zerg))
       (define reg (make-squad-registry))
       (define tags (map (lambda (u) (hash-ref u 'id)) allies))
       (for ([t (in-list tags)]) (hash-set! (squad-registry-tag-owner reg) t 'main-army))
       (set-squad-record-state! (hash-ref (squad-registry-squads reg) 'main-army) 'commit)
       (step-squad-micro! reg (make-squad-ability-state) fp
                          (list (squad-view 'main-army 'commit tags #f 81.0 80.0 10.0 #f))
                          (make-default-fairplay-tactical-budget
                           #:frame 16500 #:cam-x 82.0 #:cam-y 80.0 #:camera-fixated? #t
                           #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 0)
                          (make-order-ledger)))
     (for ([target '(immortal stalker colossus void-ray)])
       (define shots
         (filter (lambda (b) (and (eq? (tactical-command-batch-kind b) 'batch-attack-unit)
                                  (= 31 (tactical-command-batch-target-tag b))))
                 (focus-batches target)))
       (check-equal? (length shots) 1)
       (check-equal? (sort (tactical-command-batch-unit-tags (car shots)) <)
                     (if (memq target '(colossus void-ray))
                         '(1 2 3 4 5 6 7 11)
                         '(1 2 3 4 5 6 7))
                     (symbol->string target))))

   (test-case "W58-P0-2A (micro): Outnumbered Zerg Corruptors hold >=16.0t standoff vs BCs+Vikings; >=12 Corruptors unlocks commit"
     (define corrs-5
       (for/list ([i (in-range 5)])
         (mk-unit (+ 37001 i) 'corruptor 81.0 (+ 78.5 (* 0.6 i)) #:cd 0.0 #:flying? #t)))
     (define e-bcs-vk
       (append (for/list ([i (in-range 4)]) (mk-unit (+ 37901 i) 'battlecruiser 90.0 (+ 78.5 (* 0.9 i)) #:flying? #t))
               (for/list ([i (in-range 6)]) (mk-unit (+ 37911 i) 'viking-fighter 91.0 (+ 78.0 (* 0.6 i)) #:flying? #t))))
     (define fp-cr5
       (build-frame-perception 17500 corrs-5 (list (mk-bldg 37000 'hive 32.0 32.0)) e-bcs-vk '() #:race 'Zerg))
     (define bc-e0
       (findf (lambda (e) (= (fp-entry-tag e) 37901))
              (fp-grid-query-radius (frame-perception-enemy-all-grid fp-cr5) 90.0 80.0 6.0)))
     (define st-cr5 (viking-tempest-cannon-standoff-pt fp-cr5 81.0 80.0 bc-e0 'commit #:unit-sym 'corruptor))
     (check-not-false st-cr5 "W58-P0-2A: 5 Corruptors vs 4 BCs + 6 Vikings triggers capital-air muster standoff")
     (check-true (>= (d2 90.0 78.5 (vector-ref st-cr5 0) (vector-ref st-cr5 1)) 16.0)
                 "W58-P0-2A: Corruptor standoff target sits >=16.0t away from BCs")
     (define reg-cr5 (make-squad-registry))
     (define cr5-tags (map (lambda (u) (hash-ref u 'id)) corrs-5))
     (for ([t (in-list cr5-tags)]) (hash-set! (squad-registry-tag-owner reg-cr5) t 'main-army))
     (set-squad-record-state! (hash-ref (squad-registry-squads reg-cr5) 'main-army) 'commit)
     (define bud-cr5
       (make-default-fairplay-tactical-budget
        #:frame 17500 #:cam-x 82.0 #:cam-y 80.0 #:camera-fixated? #t
        #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 0))
     (define bs-cr5
       (step-squad-micro! reg-cr5 (make-squad-ability-state) fp-cr5
                          (list (squad-view 'main-army 'commit cr5-tags #f 81.0 80.0 10.0 #f))
                          bud-cr5 (make-order-ledger)))
     (define mv-cr5 (findf (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-move)) bs-cr5))
     (check-not-false mv-cr5 "W58-P0-2A: 5 outnumbered Corruptors pull back via batch-move instead of feeding into BCs")
     (check-true (>= (d2 90.0 80.0 (tactical-command-batch-target-x mv-cr5) (tactical-command-batch-target-y mv-cr5)) 16.0)
                 "W58-P0-2A: Corruptors pull back >=16.0t from BCs")
     ;; Negative control: 12 Corruptors unlocks commit cleanly
     (define corrs-12
       (for/list ([i (in-range 12)])
         (mk-unit (+ 37101 i) 'corruptor 81.0 (+ 77.5 (* 0.4 i)) #:cd 0.0 #:flying? #t)))
     (define fp-cr12
       (build-frame-perception 17540 corrs-12 (list (mk-bldg 37000 'hive 32.0 32.0)) e-bcs-vk '() #:race 'Zerg))
     (define bc-e12
       (findf (lambda (e) (= (fp-entry-tag e) 37901))
              (fp-grid-query-radius (frame-perception-enemy-all-grid fp-cr12) 90.0 80.0 6.0)))
     (check-false (viking-tempest-cannon-standoff-pt fp-cr12 81.0 80.0 bc-e12 'commit #:unit-sym 'corruptor)
                  "W58-P0-2A: >=12 Corruptors unlocks cohesive commit vs BCs"))

   (test-case "W58-P0-2B: Tempest 14t cooldown kiting (13.5..14.0t FP-8 cohort, 0 decel HOLD) & outnumbered <0.85x >=15.5t standoff"
     ;; Part A: 4 cooling Tempests (cd=45f) + 4 ready Tempests (cd=0f) at 10.0t from enemy Stalkers+Tempests -> clean 4+4 split!
     (define tp-cool-4 (for/list ([i (in-range 4)]) (mk-unit (+ 38001 i) 'tempest 80.0 (+ 78.5 (* 0.7 i)) #:cd 45.0 #:flying? #t)))
     (define tp-rdy-4  (for/list ([i (in-range 4)]) (mk-unit (+ 38011 i) 'tempest 80.5 (+ 78.5 (* 0.7 i)) #:cd 0.0 #:flying? #t)))
     (define e-stks-tp (append (for/list ([i (in-range 4)]) (mk-unit (+ 38901 i) 'stalker 90.0 (+ 78.5 (* 0.7 i))))
                               (for/list ([i (in-range 4)]) (mk-unit (+ 38911 i) 'tempest 91.0 (+ 78.5 (* 0.7 i)) #:flying? #t))))
     (define fp-tpk (build-frame-perception 18000 (append tp-cool-4 tp-rdy-4) (list (mk-bldg 38000 'nexus 32.0 32.0)) e-stks-tp '() #:race 'Protoss))
     (define reg-tpk (make-squad-registry))
     (define tpk-tags (map (lambda (u) (hash-ref u 'id)) (append tp-cool-4 tp-rdy-4)))
     (for ([t (in-list tpk-tags)]) (hash-set! (squad-registry-tag-owner reg-tpk) t 'main-army))
     (set-squad-record-state! (hash-ref (squad-registry-squads reg-tpk) 'main-army) 'commit)
     (define bs-tpk
       (step-squad-micro! reg-tpk (make-squad-ability-state) fp-tpk
                          (list (squad-view 'main-army 'commit tpk-tags #f 80.2 79.5 32.0 #f))
                          (make-default-fairplay-tactical-budget
                           #:frame 18000 #:cam-x 84.0 #:cam-y 80.0 #:camera-fixated? #t
                           #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 0)
                          (make-order-ledger)))
     (define mv-tpk (findf (lambda (b) (and (eq? (tactical-command-batch-kind b) 'batch-move)
                                            (memv 38001 (tactical-command-batch-unit-tags b)))) bs-tpk))
     (check-not-false mv-tpk "W58-P0-2B: Cooling Tempests (cd>=6f) step back via batch-move")
     (check-true (>= (length (tactical-command-batch-unit-tags mv-tpk)) 4) "W58-P0-2B: >=4-unit FP-8 cooling cohort")
     (check-true (<= (tactical-command-batch-target-x mv-tpk) 77.0)
                 "W58-P0-2B: Cooling Tempests step back toward 13.5..14.0t from enemy at x=90.0")
     (check-false (ormap (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-hold)) bs-tpk)
                  "W58-P0-2B: Zero FP-2 decel HOLD_POSITION skips during Tempest cooldown kiting")
     ;; Part B: 3 outnumbered Tempests (<0.85x vs 5 enemy Tempests + 6 Stalkers) hold at >=15.5t rear muster
     (define tp-out-3 (for/list ([i (in-range 3)]) (mk-unit (+ 38101 i) 'tempest 80.0 (+ 79.0 (* 0.8 i)) #:cd 0.0 #:flying? #t)))
     (define e-heavy-tp (append (for/list ([i (in-range 5)]) (mk-unit (+ 38921 i) 'tempest 90.0 (+ 78.0 (* 0.8 i)) #:flying? #t))
                                (for/list ([i (in-range 6)]) (mk-unit (+ 38931 i) 'stalker 89.5 (+ 78.0 (* 0.6 i))))))
     (define fp-tpo (build-frame-perception 18060 tp-out-3 (list (mk-bldg 38000 'nexus 32.0 32.0)) e-heavy-tp '() #:race 'Protoss))
     (define st-tpo (tempest-outnumbered-standoff-pt fp-tpo 80.0 79.8 (fp-grid-query-radius (frame-perception-enemy-all-grid fp-tpo) 80.0 79.8 20.0) 'commit))
     (check-not-false st-tpo "W58-P0-2B: 3 outnumbered Tempests (<0.85x vs 5 Tempests + 6 Stalkers) trigger rear muster standoff")
     (check-true (>= (d2 89.5 79.8 (car st-tpo) (cdr st-tpo)) 15.5)
                 "W58-P0-2B: Outnumbered Tempest standoff target sits >=15.5t away from threat"))

   (test-case "W59-P1-5B: Keep the entire infantry target outside overlapping Tank ranges"
     (define bio-18 (for/list ([i (in-range 18)]) (mk-unit (+ 39001 i) 'marine (+ 79.5 (* 0.05 i)) (+ 77.0 (* 0.3 i)))))
     (define e-tanks-5 (for/list ([i (in-range 5)]) (mk-unit (+ 39901 i) 'siege-tank-sieged 91.0 (+ 78.0 (* 0.8 i)))))
     (define fp-ts1 (build-frame-perception 19000 bio-18 (list (mk-bldg 39000 'orbital-command 32.0 32.0)) e-tanks-5 '() #:race 'Terran))
     (define reg-ts1 (make-squad-registry))
     (define bio-tags (map (lambda (u) (hash-ref u 'id)) bio-18))
     (for ([t (in-list bio-tags)]) (hash-set! (squad-registry-tag-owner reg-ts1) t 'main-army))
     (set-squad-record-state! (hash-ref (squad-registry-squads reg-ts1) 'main-army) 'commit)
     (define bs-ts1
       (step-squad-micro! reg-ts1 (make-squad-ability-state) fp-ts1
                          (list (squad-view 'main-army 'commit bio-tags #f 80.0 79.8 10.0 #f))
                          (make-default-fairplay-tactical-budget
                           #:frame 19000 #:cam-x 84.0 #:cam-y 80.0 #:camera-fixated? #t
                           #:focused-squad-id 'main-army #:max-onscreen-batches 3 #:max-offscreen-batches 0)
                          (make-order-ledger)))
     (define mv-ts1 (findf (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-move)) bs-ts1))
     (check-not-false mv-ts1 "W59-P1-5B: Ground Bio vs >=4 Sieged Tanks without cover holds via batch-move")
     (define st-d1 (d2 91.0 79.6 (tactical-command-batch-target-x mv-ts1) (tactical-command-batch-target-y mv-ts1)))
     (check-true (and (> st-d1 (+ 13.0 0.875 0.375)) (<= st-d1 15.0))
                 (format "Marine destination must clear the Tank weapon and both radii (got ~a)" st-d1))
     ;; A minimap order at x=78 would put even the Marines in range.
     (define mixed (cons (mk-unit 39800 'marauder 80.0 80.0) bio-18))
     (define line (for/list ([t (in-list e-tanks-5)]) (hash-set t 'x 92.0)))
     (define fp-line (build-frame-perception 19004 mixed '() line '() #:race 'Terran))
     (for ([visible? '(#t #f)])
       (define pt
         (compute-tank-siege-line-standoff-pt
          fp-line 'main-army 'commit 80.0 79.8 mixed
          (fp-grid-query-radius (frame-perception-enemy-all-grid fp-line) 80.0 79.8 20.0)
          32.0 32.0 #:point-visible? (lambda (_x _y) visible?)))
       (check-not-false pt)
       (define (click i)
         (define v (vector-ref pt i))
         (if visible? v (* 3.0 (round (/ v 3.0)))))
       (for ([tank (in-list line)])
         (check-true (> (d2 (click 2) (click 3) (hash-ref tank 'x) (hash-ref tank 'y))
                        (+ 13.0 0.875 0.5625))
                     "A shared destination must clear every Tank for the larger Marauder")))
     (check-false (ormap (lambda (b) (memq (tactical-command-batch-kind b) '(batch-attack-pos batch-attack-unit))) bs-ts1)
                  "W59-P1-5B: Bio must not march single-file via attack-move into 5 overlapping Sieged Tanks")
     (define e-tanks-3 (take e-tanks-5 3))
     (define fp-ts3 (build-frame-perception 19020 bio-18 (list (mk-bldg 39000 'orbital-command 32.0 32.0)) e-tanks-3 '() #:race 'Terran))
     (check-false (compute-tank-siege-line-standoff-pt fp-ts3 'main-army 'commit 80.0 79.8 bio-18
                                                       (fp-grid-query-radius (frame-perception-enemy-all-grid fp-ts3) 80.0 79.8 20.0) 32.0 32.0)
                  "W59-P1-5B: <4 enemy Sieged Tanks preserves normal ground close")
     (define ally-cov-1 (cons (mk-unit 39099 'siege-tank-sieged 79.0 80.0) bio-18))
     (define fp-tsc1 (build-frame-perception 19040 ally-cov-1 (list (mk-bldg 39000 'orbital-command 32.0 32.0)) e-tanks-5 '() #:race 'Terran))
     (check-not-false (compute-tank-siege-line-standoff-pt fp-tsc1 'main-army 'commit 80.0 79.8 ally-cov-1
                                                           (fp-grid-query-radius (frame-perception-enemy-all-grid fp-tsc1) 80.0 79.8 20.0) 32.0 32.0)
                      "W61-P1-3A: Single allied Sieged Tank (3/15=0.20x < 0.45x) no longer releases Bio into 5 enemy Tanks")
     (define ally-cov-3
       (append (for/list ([i (in-range 3)]) (mk-unit (+ 39095 i) 'siege-tank-sieged 79.0 (+ 79.0 (* 0.8 i)))) bio-18))
     (define fp-tsc (build-frame-perception 19042 ally-cov-3 (list (mk-bldg 39000 'orbital-command 32.0 32.0)) e-tanks-5 '() #:race 'Terran))
     (check-false (compute-tank-siege-line-standoff-pt fp-tsc 'main-army 'commit 80.0 79.8 ally-cov-3
                                                       (fp-grid-query-radius (frame-perception-enemy-all-grid fp-tsc) 80.0 79.8 20.0) 32.0 32.0)
                  "W59-P1-5B/W61-P1-3A: Proportional (>=0.45x) allied Sieged Tank cover preserves normal engage")
     (define bio-6 (take bio-18 6))
     (define fp-tslow (build-frame-perception 19050 bio-6 (list (mk-bldg 39000 'orbital-command 32.0 32.0)) e-tanks-5 '() #:race 'Terran))
     (check-false (compute-tank-siege-line-standoff-pt fp-tslow 'main-army 'commit 80.0 79.8 bio-6
                                                       (fp-grid-query-radius (frame-perception-enemy-all-grid fp-tslow) 80.0 79.8 20.0) 32.0 32.0)
                  "W59-P1-5B: <0.48x hopeless parity defers to W58-P0-3A full retreat to home")
     (define bio-60 (for/list ([i (in-range 60)]) (mk-unit (+ 39101 i) 'marine (+ 79.0 (* 0.05 i)) (+ 77.0 (* 0.1 i)))))
     (define fp-tsp (build-frame-perception 19060 bio-60 (list (mk-bldg 39000 'orbital-command 32.0 32.0)) (take e-tanks-5 4) '() #:race 'Terran))
     (check-false (compute-tank-siege-line-standoff-pt fp-tsp 'main-army 'commit 80.0 79.8 bio-60
                                                       (fp-grid-query-radius (frame-perception-enemy-all-grid fp-tsp) 80.0 79.8 20.0) 32.0 32.0)
                  "W59-P1-5B: >=1.8x local parity preserves overwhelming wrap into Sieged Tanks"))

   (test-case "W59-P1-5C: >=2 ready Tempests (cd<6f) in mixed army enforce batch-attack-unit focus-fire within 14.0t while preserving cooldown kite"
     (define tp-rdy-3 (for/list ([i (in-range 3)]) (mk-unit (+ 39501 i) 'tempest 80.0 (+ 79.0 (* 0.6 i)) #:cd 0.0 #:flying? #t)))
     (define tp-cool-2 (for/list ([i (in-range 2)]) (mk-unit (+ 39511 i) 'tempest 79.5 (+ 79.0 (* 0.8 i)) #:cd 45.0 #:flying? #t)))
     (define zlt-8 (for/list ([i (in-range 8)]) (mk-unit (+ 39521 i) 'zealot 84.0 (+ 77.5 (* 0.5 i)) #:cd 0.0)))
     (define e-thors-mars
       (append (list (mk-unit 39951 'thor 92.5 79.5)
                     (mk-unit 39952 'thor-ap 92.5 80.5))
               (for/list ([i (in-range 6)]) (mk-unit (+ 39961 i) 'marine 89.5 (+ 78.0 (* 0.5 i))))))
     (define all-tp59 (append tp-rdy-3 tp-cool-2 zlt-8))
     (define tags-tp59 (map (lambda (u) (hash-ref u 'id)) all-tp59))
     (define fp-tp59 (build-frame-perception 19200 all-tp59 (list (mk-bldg 39500 'nexus 32.0 32.0)) e-thors-mars '() #:race 'Protoss))
     (define reg-tp59 (make-squad-registry))
     (for ([t (in-list tags-tp59)]) (hash-set! (squad-registry-tag-owner reg-tp59) t 'main-army))
     (set-squad-record-state! (hash-ref (squad-registry-squads reg-tp59) 'main-army) 'commit)
     (define bs-tp59
       (step-squad-micro! reg-tp59 (make-squad-ability-state) fp-tp59
                          (list (squad-view 'main-army 'commit tags-tp59 #f 82.0 79.5 36.0 #f))
                          (make-default-fairplay-tactical-budget
                           #:frame 19200 #:cam-x 86.0 #:cam-y 80.0 #:camera-fixated? #t
                           #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 0)
                          (make-order-ledger)))
     (define tp-ff-b
       (findf (lambda (b) (and (eq? (tactical-command-batch-kind b) 'batch-attack-unit)
                               (memv 39501 (tactical-command-batch-unit-tags b))))
              bs-tp59))
     (check-not-false tp-ff-b "W59-P1-5C: >=2 ready Tempests in mixed army emit batch-attack-unit focus-fire (not batch-attack-pos)")
     (check-true (not (not (memv (tactical-command-batch-target-tag tp-ff-b) '(39951 39952))))
                 "W59-P1-5C: Ready Tempests focus-fire Thor/ThorAP at 12.5t (<=14.0t) over frontline Marines")
     (define tp-kite-b
       (findf (lambda (b) (and (eq? (tactical-command-batch-kind b) 'batch-move)
                               (memv 39511 (tactical-command-batch-unit-tags b))))
              bs-tp59))
     (check-not-false tp-kite-b "W59-P1-5C: Cooling Tempests (cd>=6f) preserve Wave 58 cooldown kite batch-move"))

   (test-case "W60-P1-4B (1): Dense Static-Defense Fortress 8.5..9.5t Siege Standoff preserves >=2.0x wraps and >=3.0x 0-siege sweeps"
     (define bio-16 (for/list ([i (in-range 16)]) (mk-unit (+ 41001 i) 'marine (+ 81.5 (* 0.08 i)) (+ 78.0 (* 0.25 i)))))
     (define tanks-3 (for/list ([i (in-range 3)]) (mk-unit (+ 41031 i) 'siege-tank-sieged 77.5 (+ 79.0 (* 1.0 i)))))
     (define cannons-4 (for/list ([i (in-range 4)]) (mk-bldg (+ 41901 i) 'photon-cannon 90.0 (+ 78.5 (* 1.0 i)) #:hp 150.0 #:sh 150.0)))
     (define bats-2 (for/list ([i (in-range 2)]) (mk-bldg (+ 41911 i) 'shield-battery 92.0 (+ 79.0 (* 1.5 i)) #:hp 150.0 #:sh 150.0)))
     ;; (a) 16 Marines + 3 Sieged Tanks approaching 4 Cannons within 10.0t -> Marines hold 8.5..9.5t while Tanks shell wall!
     (define mix-19 (append bio-16 tanks-3))
     (define fp-sd1 (build-frame-perception 22000 mix-19 (list (mk-bldg 41000 'orbital-command 32.0 32.0)) '() cannons-4 #:race 'Terran))
     (define reg-sd1 (make-squad-registry))
     (define tags-sd1 (map (lambda (u) (hash-ref u 'id)) mix-19))
     (for ([t (in-list tags-sd1)]) (hash-set! (squad-registry-tag-owner reg-sd1) t 'main-army))
     (set-squad-record-state! (hash-ref (squad-registry-squads reg-sd1) 'main-army) 'commit)
     (define bs-sd1
       (step-squad-micro! reg-sd1 (make-squad-ability-state) fp-sd1
                          (list (squad-view 'main-army 'commit tags-sd1 #f 81.5 79.8 25.0 #f))
                          (make-default-fairplay-tactical-budget
                           #:frame 22000 #:cam-x 85.0 #:cam-y 80.0 #:camera-fixated? #t
                           #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 0)
                          (make-order-ledger)))
     (define mv-sd1 (findf (lambda (b) (and (eq? (tactical-command-batch-kind b) 'batch-move)
                                            (memv 41001 (tactical-command-batch-unit-tags b))))
                           bs-sd1))
     (check-not-false mv-sd1 "W60-P1-4B: Bio screen holds via batch-move outside 4-Cannon wall while allied Tanks shell")
     (define sd-d1 (d2 90.0 79.5 (tactical-command-batch-target-x mv-sd1) (tactical-command-batch-target-y mv-sd1)))
     (check-true (and (>= sd-d1 8.4) (<= sd-d1 9.8))
                 (format "W60-P1-4B: Bio screen standoff sits in 8.5..9.5t band outside 7.5t Cannon range (got ~a)" sd-d1))
     ;; (b) 16 Zerglings vs 3 Cannons + 2 Shield Batteries (0 siege, <2.0x parity) -> holds at 8.5..9.5t!
     (define lings-16 (for/list ([i (in-range 16)]) (mk-unit (+ 41101 i) 'zergling (+ 82.0 (* 0.08 i)) (+ 78.0 (* 0.25 i)))))
     (define can3-bat2 (append (take cannons-4 3) bats-2))
     (define fp-sd2 (build-frame-perception 22020 lings-16 (list (mk-bldg 41100 'hatchery 32.0 32.0)) '() can3-bat2 #:race 'Zerg))
     (define sd-v2 (compute-static-defense-fortress-standoff-pt
                    fp-sd2 'main-army 'commit 82.0 79.8 lings-16
                    (fp-grid-query-radius (frame-perception-enemy-all-grid fp-sd2) 82.0 79.8 18.0) 32.0 32.0))
     (check-not-false sd-v2 "W60-P1-4B: 3 Cannons + 2 Shield Batteries triggers 8.5..9.5t standoff for short-range Lings")
     ;; (c) Negative guards: >=2.0x overwhelming wrap (0 siege), >=3.0x closeout sweep (0 siege), and <4 Cannons w/ <2 Batteries!
     (define bio-30 (for/list ([i (in-range 30)]) (mk-unit (+ 41201 i) 'marine (+ 81.5 (* 0.05 i)) (+ 77.5 (* 0.15 i))))) ; 1500v >= 2.0x 600v
     (define fp-sd3 (build-frame-perception 22040 bio-30 (list (mk-bldg 41000 'orbital-command 32.0 32.0)) '() cannons-4 #:race 'Terran))
     (check-false (compute-static-defense-fortress-standoff-pt
                   fp-sd3 'main-army 'commit 81.5 79.8 bio-30
                   (fp-grid-query-radius (frame-perception-enemy-all-grid fp-sd3) 81.5 79.8 18.0) 32.0 32.0)
                  "W60-P1-4B negative guard: >=2.0x local parity with 0 allied siege preserves overwhelming wrap")
     (define bio-40 (for/list ([i (in-range 40)]) (mk-unit (+ 41301 i) 'marine (+ 81.5 (* 0.04 i)) (+ 77.0 (* 0.12 i))))) ; 2000v >= 3.0x 600v
     (define fp-sd4 (build-frame-perception 22060 bio-40 (list (mk-bldg 41000 'orbital-command 32.0 32.0)) '() cannons-4 #:race 'Terran))
     (check-false (compute-static-defense-fortress-standoff-pt
                   fp-sd4 'main-army 'commit 81.5 79.8 bio-40
                   (fp-grid-query-radius (frame-perception-enemy-all-grid fp-sd4) 81.5 79.8 18.0) 32.0 32.0
                   #:nav-meta (hasheq 'winning-endgame-sweep-active? #t))
                  "W60-P1-4B negative guard: 0 allied-siege >=3.0x closeout sweep clears Cannons directly")
     (define fp-sd5 (build-frame-perception 22080 bio-16 (list (mk-bldg 41000 'orbital-command 32.0 32.0)) '() (append (take cannons-4 3) (take bats-2 1)) #:race 'Terran))
     (check-false (compute-static-defense-fortress-standoff-pt
                   fp-sd5 'main-army 'commit 81.5 79.8 bio-16
                   (fp-grid-query-radius (frame-perception-enemy-all-grid fp-sd5) 81.5 79.8 18.0) 32.0 32.0)
                  "W60-P1-4B negative guard: 3 Cannons + 1 Battery (<4 static def, <2 Batteries) does not over-hold"))

   (test-case "W60-P1-4B (2): Viking TvP air discipline holds outside 7.5t Cannon+Phoenix kill pockets unless priority capital air with >=1.0x parity"
     (define cannons-vk (for/list ([i (in-range 4)]) (mk-bldg (+ 42901 i) 'photon-cannon 90.0 (+ 78.5 (* 1.0 i)) #:hp 150.0 #:sh 150.0)))
     (define phx-4 (for/list ([i (in-range 4)]) (mk-unit (+ 42911 i) 'phoenix 89.5 (+ 78.5 (* 1.0 i)) #:flying? #t)))
     (define viks-6 (for/list ([i (in-range 6)]) (mk-unit (+ 42001 i) 'viking-fighter 83.5 (+ 78.5 (* 0.5 i)) #:cd 0.0 #:flying? #t))) ; 6.5t inside 7.5t Cannon!
     ;; (a) 6 Vikings inside 7.5t of 4 Cannons + 4 Phoenixes (0 capital air) -> MUST pull outside >=8.5t via batch-move!
     (define fp-vkcp1 (build-frame-perception 22200 viks-6 (list (mk-bldg 42000 'orbital-command 32.0 32.0)) phx-4 cannons-vk #:race 'Terran))
     (define es-vkcp1 (fp-grid-query-radius (frame-perception-enemy-all-grid fp-vkcp1) 83.5 80.0 18.0))
     (define st-vkcp1 (viking-cannon-phoenix-standoff-pt fp-vkcp1 83.5 80.0 es-vkcp1 0.0 32.0 32.0))
     (check-not-false st-vkcp1 "W60-P1-4B: Vikings inside 7.5t Cannon+Phoenix pocket (0 capital air) trigger standoff")
     (check-true (>= (d2 90.0 79.5 (vector-ref st-vkcp1 0) (vector-ref st-vkcp1 1)) 8.4)
                 "W60-P1-4B: Viking standoff target clears >=8.5t outside 7.5t Photon Cannon AA range")
     (define reg-vkcp1 (make-squad-registry))
     (define tags-vkcp1 (map (lambda (u) (hash-ref u 'id)) viks-6))
     (for ([t (in-list tags-vkcp1)]) (hash-set! (squad-registry-tag-owner reg-vkcp1) t 'main-army))
     (set-squad-record-state! (hash-ref (squad-registry-squads reg-vkcp1) 'main-army) 'commit)
     (define bs-vkcp1
       (step-squad-micro! reg-vkcp1 (make-squad-ability-state) fp-vkcp1
                          (list (squad-view 'main-army 'commit tags-vkcp1 #f 83.5 80.0 12.0 #f))
                          (make-default-fairplay-tactical-budget
                           #:frame 22200 #:cam-x 85.0 #:cam-y 80.0 #:camera-fixated? #t
                           #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 0)
                          (make-order-ledger)))
     (define mv-vkcp1 (findf (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-move)) bs-vkcp1))
     (check-not-false mv-vkcp1 "W60-P1-4B: 6 Vikings in Cannon+Phoenix pocket emit batch-move retreat outside 7.5t Cannons")
     (check-true (>= (d2 90.0 79.5 (tactical-command-batch-target-x mv-vkcp1) (tactical-command-batch-target-y mv-vkcp1)) 8.4)
                 "W60-P1-4B: batch-move target sits >=8.5t away from Cannon wall")
     ;; (b) Under-parity (<1.0x): 4 Vikings (900v) vs 1 Carrier + 4 Cannons + 4 Phoenixes (2200v) -> MUST hold outside 7.5t!
     (define car-1 (list (mk-unit 42951 'carrier 91.0 80.0 #:flying? #t)))
     (define fp-vkcp2 (build-frame-perception 22220 (take viks-6 4) (list (mk-bldg 42000 'orbital-command 32.0 32.0))
                                              (append car-1 phx-4) cannons-vk #:race 'Terran))
     (check-not-false (viking-cannon-phoenix-standoff-pt
                       fp-vkcp2 83.5 80.0 (fp-grid-query-radius (frame-perception-enemy-all-grid fp-vkcp2) 83.5 80.0 18.0) 0.0 32.0 32.0)
                      "W60-P1-4B: <1.0x parity Vikings vs Carrier+Cannons+Phoenixes stay outside 7.5t Cannon pocket")
     ;; (c) Negative control: 10 Vikings (2250v >= 1.0x 1700v) vs 1 Carrier + 4 Cannons + 2 Phoenixes unlocks commit!
     (define viks-10 (for/list ([i (in-range 10)]) (mk-unit (+ 42101 i) 'viking-fighter 83.5 (+ 77.5 (* 0.4 i)) #:cd 0.0 #:flying? #t)))
     (define fp-vkcp3 (build-frame-perception 22240 viks-10 (list (mk-bldg 42000 'orbital-command 32.0 32.0))
                                              (append car-1 (take phx-4 2)) cannons-vk #:race 'Terran))
     (check-false (viking-cannon-phoenix-standoff-pt
                   fp-vkcp3 83.5 80.0 (fp-grid-query-radius (frame-perception-enemy-all-grid fp-vkcp3) 83.5 80.0 18.0) 0.0 32.0 32.0)
                  "W60-P1-4B negative guard: >=1.0x parity Vikings engaging priority Carrier unlock Cannon+Phoenix commit"))

   (test-case "W61-P1-3A: Tank Siege-Line 13.5t standoff excludes 9t Colossus/Ravager and requires >=0.45x genuine out-ranging siege cover"
     (define e-tanks-4 (for/list ([i (in-range 4)]) (mk-unit (+ 43901 i) 'siege-tank-sieged 91.0 (+ 78.5 (* 0.8 i)))))
     (define e-line-4 (append e-tanks-4 (for/list ([i (in-range 6)]) (mk-unit (+ 43921 i) 'marine 89.5 (+ 78.0 (* 0.5 i))))))
     (define stk-4 (for/list ([i (in-range 4)]) (mk-unit (+ 43001 i) 'stalker 80.0 (+ 78.5 (* 0.5 i)))))
     ;; (a) 2 Colossi (9t) or 4 Ravagers (9t) MUST NOT disable 13.5t Tank standoff!
     (define p-col-2 (append (list (mk-unit 43021 'colossus 80.5 79.5) (mk-unit 43022 'colossus 80.5 80.5)) stk-4))
     (define fp-col (build-frame-perception 23000 p-col-2 (list (mk-bldg 43000 'nexus 32.0 32.0)) e-line-4 '() #:race 'Protoss))
     (check-not-false (compute-tank-siege-line-standoff-pt fp-col 'main-army 'commit 80.0 79.8 p-col-2
                                                           (fp-grid-query-radius (frame-perception-enemy-all-grid fp-col) 80.0 79.8 20.0) 32.0 32.0)
                      "W61-P1-3A: 9t Colossi must NOT set has-siege-cover? or release Gateway army into 4 Sieged Tanks")
     (define z-rav-4 (append (for/list ([i (in-range 4)]) (mk-unit (+ 43031 i) 'ravager 80.5 (+ 78.5 (* 0.6 i))))
                             (for/list ([i (in-range 6)]) (mk-unit (+ 43041 i) 'roach 79.8 (+ 78.0 (* 0.5 i))))))
     (define fp-rav (build-frame-perception 23010 z-rav-4 (list (mk-bldg 43000 'hatchery 32.0 32.0)) e-line-4 '() #:race 'Zerg))
     (check-not-false (compute-tank-siege-line-standoff-pt fp-rav 'main-army 'commit 80.0 79.8 z-rav-4
                                                           (fp-grid-query-radius (frame-perception-enemy-all-grid fp-rav) 80.0 79.8 20.0) 32.0 32.0)
                      "W61-P1-3A: 9t Ravagers must NOT set has-siege-cover? or release Roach army into 4 Sieged Tanks")
     ;; (b) 1 Tempest (5/12=0.417x < 0.45x) or 1 Liberator-AG (3/12=0.25x) STILL holds; 2 Tempests (10/12=0.83x) or 2 BroodLords (8/12=0.67x) releases!
     (define p-tp-1 (cons (mk-unit 43061 'tempest 79.0 80.0 #:flying? #t) stk-4))
     (define fp-tp1 (build-frame-perception 23020 p-tp-1 (list (mk-bldg 43000 'nexus 32.0 32.0)) e-line-4 '() #:race 'Protoss))
     (check-not-false (compute-tank-siege-line-standoff-pt fp-tp1 'main-army 'commit 80.0 79.8 p-tp-1
                                                           (fp-grid-query-radius (frame-perception-enemy-all-grid fp-tp1) 80.0 79.8 20.0) 32.0 32.0)
                      "W61-P1-3A: 1 Tempest (0.417x < 0.45x) holds short-range ground outside 4 Sieged Tanks")
     (define p-tp-2 (append (list (mk-unit 43061 'tempest 79.0 79.5 #:flying? #t)
                                  (mk-unit 43062 'tempest 79.0 80.5 #:flying? #t)) stk-4))
     (define fp-tp2 (build-frame-perception 23030 p-tp-2 (list (mk-bldg 43000 'nexus 32.0 32.0)) e-line-4 '() #:race 'Protoss))
     (check-false (compute-tank-siege-line-standoff-pt fp-tp2 'main-army 'commit 80.0 79.8 p-tp-2
                                                       (fp-grid-query-radius (frame-perception-enemy-all-grid fp-tp2) 80.0 79.8 20.0) 32.0 32.0)
                  "W61-P1-3A: >=0.45x genuine out-ranging Tempest cover (2 Tempests vs 4 Tanks) releases ground engage")
     (define z-bl-2 (append (list (mk-unit 43071 'brood-lord 79.5 79.5 #:flying? #t)
                                  (mk-unit 43072 'brood-lord 79.5 80.5 #:flying? #t))
                            (for/list ([i (in-range 6)]) (mk-unit (+ 43081 i) 'hydralisk 80.0 (+ 78.0 (* 0.5 i))))))
     (define fp-bl2 (build-frame-perception 23040 z-bl-2 (list (mk-bldg 43000 'hatchery 32.0 32.0)) e-line-4 '() #:race 'Zerg))
     (check-false (compute-tank-siege-line-standoff-pt fp-bl2 'main-army 'commit 80.0 79.8 z-bl-2
                                                       (fp-grid-query-radius (frame-perception-enemy-all-grid fp-bl2) 80.0 79.8 20.0) 32.0 32.0)
                  "W61-P1-3A: >=0.45x genuine Brood Lord cover (2 Brood Lords vs 4 Tanks) releases ground engage")
     ;; (c) Preserves point-blank <=3.5t wrap and breached home-defense TH!
     (define stk-wrap (for/list ([i (in-range 6)]) (mk-unit (+ 43101 i) 'stalker 88.5 (+ 78.0 (* 0.4 i)))))
     (define fp-wrap (build-frame-perception 23050 stk-wrap (list (mk-bldg 43000 'nexus 32.0 32.0)) e-line-4 '() #:race 'Protoss))
     (check-false (compute-tank-siege-line-standoff-pt fp-wrap 'main-army 'commit 88.5 79.8 stk-wrap
                                                       (fp-grid-query-radius (frame-perception-enemy-all-grid fp-wrap) 88.5 79.8 20.0) 32.0 32.0)
                  "W61-P1-3A guard: Point-blank <=3.5t wrap fights to finish")
     (define fp-hd (build-frame-perception 23060 stk-4 (list (mk-bldg 43000 'nexus 83.0 80.0)) e-line-4 '() #:race 'Protoss))
     (check-false (compute-tank-siege-line-standoff-pt fp-hd 'home-defense 'commit 80.0 79.8 stk-4
                                                       (fp-grid-query-radius (frame-perception-enemy-all-grid fp-hd) 80.0 79.8 20.0) 83.0 80.0)
                  "W61-P1-3A guard: Breached home-defense TH <=12t never abandons base"))

   (test-case "W61-P1-3C: Mixed-army Tempests keep unified batch-attack-unit focus-fire across staggered cooldowns & reserve 1 batch ahead of wings/casters"
     ;; (a) Staggered cooldowns (1 ready cd=0 + 3 non-kiting cooling cd=35 vs Sieged Tanks) + 10 Stalkers/Zealots
     ;;     must emit unified batch-attack-unit for all 4 Tempests (0 Tempests leaking into ground commit-wings batch-attack-pos)!
     (define tp-stag
       (list (mk-unit 44001 'tempest 78.0 79.0 #:cd 0.0 #:flying? #t)
             (mk-unit 44002 'tempest 78.0 79.8 #:cd 35.0 #:flying? #t)
             (mk-unit 44003 'tempest 78.0 80.6 #:cd 45.0 #:flying? #t)
             (mk-unit 44004 'tempest 78.0 81.4 #:cd 55.0 #:flying? #t)))
     (define gnd-10 (for/list ([i (in-range 10)]) (mk-unit (+ 44011 i) 'stalker 83.5 (+ 77.5 (* 0.5 i)) #:cd 0.0)))
     (define e-tks-2 (list (mk-unit 44901 'siege-tank-sieged 92.2 79.8) (mk-unit 44902 'siege-tank-sieged 92.4 80.8))) ; 14.2t from Tempests
     (define all-stag (append tp-stag gnd-10))
     (define tags-stag (map (lambda (u) (hash-ref u 'id)) all-stag))
     (define fp-stag (build-frame-perception 23500 all-stag (list (mk-bldg 44000 'nexus 32.0 32.0)) e-tks-2 '() #:race 'Protoss))
     (define reg-stag (make-squad-registry))
     (for ([t (in-list tags-stag)]) (hash-set! (squad-registry-tag-owner reg-stag) t 'main-army))
     (set-squad-record-state! (hash-ref (squad-registry-squads reg-stag) 'main-army) 'commit)
     (define bs-stag
       (step-squad-micro! reg-stag (make-squad-ability-state) fp-stag
                          (list (squad-view 'main-army 'commit tags-stag #f 82.0 79.8 40.0 #f))
                          (make-default-fairplay-tactical-budget
                           #:frame 23500 #:cam-x 85.0 #:cam-y 80.0 #:camera-fixated? #t
                           #:focused-squad-id 'main-army #:max-onscreen-batches 3 #:max-offscreen-batches 0)
                          (make-order-ledger)))
     (define tp-au (findf (lambda (b) (and (eq? (tactical-command-batch-kind b) 'batch-attack-unit)
                                           (memv 44001 (tactical-command-batch-unit-tags b))))
                          bs-stag))
     (check-not-false tp-au "W61-P1-3C: Staggered-cd mixed-army Tempests emit batch-attack-unit focus-fire at 14.2t")
     (check-equal? (length (tactical-command-batch-unit-tags tp-au)) 4
                   "W61-P1-3C: All 4 non-kiting Tempests stay unified on batch-attack-unit (0 cooling Tempests leak to ground A-move)")
     (check-false (ormap (lambda (b) (and (eq? (tactical-command-batch-kind b) 'batch-attack-pos)
                                          (ormap (lambda (tid) (memv tid '(44001 44002 44003 44004)))
                                                 (tactical-command-batch-unit-tags b))))
                         bs-stag)
                  "W61-P1-3C: Zero Tempests fall through into ground commit-wings batch-attack-pos")
     ;; (b) Tight budget (max-onscreen-batches = 2) with 2 ready High Templar casters + 3 ready Tempests:
     ;;     Tempests strictly reserve 1 micro batch ahead of casters/ground wings!
     (define tp-rdy-3b (for/list ([i (in-range 3)]) (mk-unit (+ 44101 i) 'tempest 79.0 (+ 79.0 (* 0.6 i)) #:cd 0.0 #:flying? #t)))
     (define hts-2b (list (mk-unit 44111 'high-templar 81.5 79.5 #:energy 125.0)
                          (mk-unit 44112 'high-templar 81.5 80.5 #:energy 125.0)))
     (define e-clus-b (append (list (mk-unit 44911 'siege-tank-sieged 92.0 80.0))
                              (for/list ([i (in-range 6)]) (mk-unit (+ 44921 i) 'marine 88.0 (+ 78.5 (* 0.4 i))))))
     (define all-res-b (append tp-rdy-3b hts-2b gnd-10))
     (define tags-res-b (map (lambda (u) (hash-ref u 'id)) all-res-b))
     (define fp-res-b (build-frame-perception 23600 all-res-b (list (mk-bldg 44100 'nexus 32.0 32.0)) e-clus-b '() #:race 'Protoss))
     (define reg-res-b (make-squad-registry))
     (for ([t (in-list tags-res-b)]) (hash-set! (squad-registry-tag-owner reg-res-b) t 'main-army))
     (set-squad-record-state! (hash-ref (squad-registry-squads reg-res-b) 'main-army) 'commit)
     (define bs-res-b
       (step-squad-micro! reg-res-b (make-squad-ability-state) fp-res-b
                          (list (squad-view 'main-army 'commit tags-res-b #f 82.0 79.8 39.0 #f))
                          (make-default-fairplay-tactical-budget
                           #:frame 23600 #:cam-x 85.0 #:cam-y 80.0 #:camera-fixated? #t
                           #:focused-squad-id 'main-army #:max-onscreen-batches 2 #:max-offscreen-batches 0)
                          (make-order-ledger) #:ally-upgrades '(psi-storm)))
     (check-not-false (findf (lambda (b) (and (eq? (tactical-command-batch-kind b) 'batch-attack-unit)
                                              (memv 44101 (tactical-command-batch-unit-tags b))))
                             bs-res-b)
                      "W61-P1-3C: Ready Tempests strictly reserve 1 micro batch ahead of casters/ground wings at rem=2"))

   ;; -------------------------------------------------------------------------
   ;; 39. Wave 62 Lane 3 (W62-P0-3B): Unsupported Siege Tank Unsiege Screen Guard
   ;;     & True Staggered Leapfrog (<=40% Rearmost Unsiege, >=60% Cover)
   ;; -------------------------------------------------------------------------
   (test-case "W62-P0-3B (#5187701): Unsupported Tank line refuses forward unsiege without >=0.70x screen & screened 5-Tank line caps unsiege at <=2 rearmost"
     (define (mk-idle-sg id x y)
       (hash-set (mk-unit id 'siege-tank-sieged x y) 'sieged-idle-frames 200))
     (define tks-5
       (list (mk-idle-sg 45001 70.0 79.0)
             (mk-idle-sg 45002 71.0 79.5)
             (mk-idle-sg 45003 72.5 80.0)
             (mk-idle-sg 45004 73.5 80.5)
             (mk-idle-sg 45005 74.5 81.0)))
     (define e-bio-18t
       (append (for/list ([i (in-range 8)]) (mk-unit (+ 45901 i) 'marine 91.0 (+ 78.5 (* 0.4 i))))
               (for/list ([i (in-range 4)]) (mk-unit (+ 45911 i) 'marauder 91.5 (+ 79.0 (* 0.5 i)))))) ; 900v at 16.5..21.5t
     (define bud-t5
       (make-default-fairplay-tactical-budget
        #:frame 18500 #:cam-x 74.0 #:cam-y 80.0 #:camera-fixated? #t
        #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 0))
     ;; (a) 0 Bio screen (and weak 2-Marine = 100v < 0.70*900 = 630v screen): MUST refuse forward unsiege!
     (define sv-noscr (squad-view 'main-army 'commit '(45001 45002 45003 45004 45005) #f 72.3 80.0 15.0 #f))
     (define-values (bs-noscr _an0)
       (step-squad-abilities! (make-squad-ability-state)
                              (build-frame-perception 18500 tks-5 (list (mk-bldg 45000 'orbital-command 32.0 32.0)) e-bio-18t '() #:race 'Terran)
                              sv-noscr bud-t5 (make-order-ledger) #:push-target-xy '(91.0 . 80.0)))
     (check-false (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'unsiege)) bs-noscr)
                  "W62-P0-3B: Unsupported 5-Tank line (0 screen) MUST refuse forward unsiege into <24t enemy Bio")
     (define weak-bio (list (mk-unit 45020 'marine 77.0 79.5) (mk-unit 45021 'marine 77.0 80.5))) ; 100v < 630v
     (define-values (bs-wkscr _awk)
       (step-squad-abilities! (make-squad-ability-state)
                              (build-frame-perception 18520 (append tks-5 weak-bio) (list (mk-bldg 45000 'orbital-command 32.0 32.0)) e-bio-18t '() #:race 'Terran)
                              (squad-view 'main-army 'commit '(45001 45002 45003 45004 45005 45020 45021) #f 73.5 80.0 17.0 #f)
                              (struct-copy fairplay-tactical-budget bud-t5 [frame 18520])
                              (make-order-ledger) #:push-target-xy '(91.0 . 80.0)))
     (check-false (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'unsiege)) bs-wkscr)
                  "W62-P0-3B: Weakly screened Tank line (100v < 0.70*900v) MUST refuse forward unsiege")
     ;; (b) Screened 5-Tank line (10 Marines + 4 Marauders = 1000v >= 630v within 14t): caps unsieges at <=2 rearmost (45001, 45002)!
     (define good-bio
       (append (for/list ([i (in-range 10)]) (mk-unit (+ 45030 i) 'marine 77.0 (+ 78.0 (* 0.4 i))))
               (for/list ([i (in-range 4)]) (mk-unit (+ 45045 i) 'marauder 78.0 (+ 79.0 (* 0.5 i)))))) ; 1000v within 6t
     (define all-scr (append tks-5 good-bio))
     (define tags-scr (map (lambda (u) (hash-ref u 'id)) all-scr))
     (define-values (bs-scr _ascr)
       (step-squad-abilities! (make-squad-ability-state)
                              (build-frame-perception 18540 all-scr (list (mk-bldg 45000 'orbital-command 32.0 32.0)) e-bio-18t '() #:race 'Terran)
                              (squad-view 'main-army 'commit tags-scr #f 75.5 80.0 33.0 #f)
                              (struct-copy fairplay-tactical-budget bud-t5 [frame 18540])
                              (make-order-ledger) #:push-target-xy '(91.0 . 80.0)))
     (define uns-scr (findf (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'unsiege)) bs-scr))
     (check-not-false uns-scr "W62-P0-3B: Screened 5-Tank line (>=0.70x screen) executes staggered forward leapfrog")
     (check-equal? (sort (tactical-command-batch-unit-tags uns-scr) <) '(45001 45002)
                   "W62-P0-3B: Screened 5-Tank line unsieges ONLY <=40% (2 rearmost Tanks), keeping 3/5 (60%) sieged covering")
     ;; (c) Once 2/5 Tanks are mobile (3/5 = 60% sieged): 0 additional Tanks unsiege!
     (define tks-3sg-2mob (append (list (mk-unit 45001 'siege-tank 71.0 79.0) (mk-unit 45002 'siege-tank 72.0 79.5)) (cddr tks-5)))
     (define-values (bs-cov60 _ac60)
       (step-squad-abilities! (make-squad-ability-state)
                              (build-frame-perception 18700 (append tks-3sg-2mob good-bio) (list (mk-bldg 45000 'orbital-command 32.0 32.0)) e-bio-18t '() #:race 'Terran)
                              (squad-view 'main-army 'commit tags-scr #f 75.5 80.0 33.0 #f)
                              (struct-copy fairplay-tactical-budget bud-t5 [frame 18700])
                              (make-order-ledger) #:push-target-xy '(91.0 . 80.0)))
     (check-false (ormap (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'unsiege)) bs-cov60)
                  "W62-P0-3B: When 2/5 Tanks are already mobile (3/5 = 60% sieged), 0 additional Tanks unsiege"))
   ))

(define fail-cnt (run-tests w41-squad-tactics-suite))
(unless (zero? fail-cnt)
  (exit 1))
(printf "squad-tactics-test: ALL PASSED\n")
