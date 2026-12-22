#lang racket/base

;; =============================================================================
;; `tests/w74-mineral-defense-and-vc-protoss-test.rkt`
;; Wave 74 Closed-Loop Regressions (Live Ranked Replay Forensics W68-W72):
;;   1. #5190807 Unsafe Evac Destination: simultaneous Main+Nat breach must
;;      evacuate Main Probes to the safe 3rd base (never into Natural Marines/Tanks)
;;      and fallback turret/army/standoff points must reject full-grid enemy zones.
;;   2. #5192857 / #5194198 Rim Deadlock, Retreating-Army Defense Discount,
;;      Pre-7:00 (4:30+) Universal Evac, Destination-Verified Commit Tracking,
;;      and Harmless 1-Unit Feint Control (zero false worker evacuations).
;;   3. #5192997 / #5192995 pvp-proxy-robo-immortal Lone-Scout 2:15 Non-Abort:
;;      a single enemy Adept on the Natural at 135.0s (f=3024) must NOT abort
;;      pvp-proxy-robo-immortal (or pvt-proxy-4gate-zealot-stalker / pvz-32p).
;;   4. #5191541 / #5192993 pvt-proxy-stargate-voidray Timing, Bailout & Proxy Recall:
;;      Void Ray #1 and #2 ordered strictly ahead of Warp Gate (no Stalker #2 gas steal),
;;      clean post-hit macro graduation vs stabilized 2-base Terran, and orphaned
;;      post-cheese Void Ray at proxy Stargate promoted immediately into main-army.
;; =============================================================================

(require rackunit
         rackunit/text-ui
         racket/list
         racket/math
         racket/set
         "../builds/schema.rkt"
         (only-in "../builds/registry.rkt" lookup-playbook-by-id)
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/fairplay/camera-scheduler.rkt"
         "../lib/fairplay/human-attention-controller.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/tactics/squad-registry.rkt"
         "../lib/bot-runtime.rkt"
         "../tools/audit-human-fairplay.rkt")

(define (dist2 x1 y1 x2 y2)
  (sqrt (+ (sqr (- x1 x2)) (sqr (- y1 y2)))))

(define (make-minerals base-x base-y id0)
  (for/list ([i (in-range 8)])
    (hash 'id (+ id0 i) 'type 'mineral-field
          'x (- base-x 6.0) 'y (+ base-y -3.5 (* 1.0 i))
          'minerals 1500 'mineral-contents 1500)))

(define (make-probes cx cy count id0)
  (for/list ([i (in-range count)])
    (hash 'id (+ id0 i) 'type 'probe
          'x (+ cx (* 0.5 (modulo i 4)))
          'y (+ cy (* 0.5 (quotient i 4)))
          'hp 20 'max-hp 20 'shield 20 'max-shield 20
          'order-ability-id 3666)))

(define w74-suite
  (test-suite
   "Wave 74 Mineral-Line Defense & Version C Protoss Recovery Suite"

   ;; -------------------------------------------------------------------------
   ;; 1. #5190807: Main+Nat Simultaneous Breach Evacuates Strictly to Safe 3rd
   ;; -------------------------------------------------------------------------
   (test-case "W74-1: #5190807 Main+Nat dual breach evacuates Main Probes strictly to safe 3rd base (never into Natural enemy army)"
     (define rt (make-live-bot-runtime #:race 'Protoss))
     (define mps
       (append (make-minerals 37.0 34.0 81000)
               (make-minerals 65.0 30.0 81020)
               (make-minerals 30.0 62.0 81040)))
     (define main-probes (make-probes 33.0 34.0 12 81100))
     (define nat-probes  (make-probes 61.0 30.0 6 81140))
     (define third-probes (make-probes 26.0 62.0 5 81160))
     (define ally-ths
       (list (hash 'id 81201 'type 'nexus 'x 37.0 'y 34.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
             (hash 'id 81202 'type 'nexus 'x 65.0 'y 30.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
             (hash 'id 81203 'type 'nexus 'x 30.0 'y 62.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
             ;; Photon Cannon sitting near besieged Natural (must NOT attract Main evac!)
             (hash 'id 81204 'type 'photon-cannon 'x 64.0 'y 38.0 'hp 150 'max-hp 150 'shield 150 'max-shield 150 'build-progress 1.0)))
     (define enemies
       (append
        ;; Hellions + Marines raiding Main (37, 34)
        (for/list ([i (in-range 5)])
          (hash 'id (+ 81300 i) 'type 'marine 'x (+ 41.0 (* 0.4 i)) 'y 34.0 'hp 45 'max-hp 45))
        (for/list ([i (in-range 3)])
          (hash 'id (+ 81310 i) 'type 'hellion 'x (+ 42.0 (* 0.5 i)) 'y 32.0 'hp 90 'max-hp 90))
        ;; Marines + Siege Tank besieging Natural (65, 30)
        (for/list ([i (in-range 8)])
          (hash 'id (+ 81320 i) 'type 'marine 'x (+ 63.0 (* 0.4 i)) 'y 32.0 'hp 45 'max-hp 45))
        (list (hash 'id 81340 'type 'siege-tank-sieged 'x 67.0 'y 35.0 'hp 175 'max-hp 175 'sieged #t))))
     (define main-probe-ids (for/seteqv ([p (in-list main-probes)]) (hash-ref p 'id)))
     ;; Prime camera on Main at f=10400 (no enemies yet)
     (define init-obs
       (hash 'frame 10400 'race 'Protoss 'enemy-race 'Terran
             'minerals 400 'gas 200 'supply-used 60 'supply-cap 90
             'base-x 37.0 'base-y 34.0 'natural-x 65.0 'natural-y 30.0 'enemy-x 150.0 'enemy-y 150.0
             'expansion-pads '((37.0 . 34.0) (65.0 . 30.0) (30.0 . 62.0) (150.0 . 150.0))
             'mineral-patches mps
             'ally-buildings ally-ths
             'ally-units (append main-probes nat-probes third-probes)
             'enemy-units '()))
     (void (step-live-bot-runtime! rt init-obs))
     (define evac-targets '())
     (for ([f (in-range 10420 10540 4)])
       (define res
         (step-live-bot-runtime!
          rt
          (hash-set* init-obs 'frame f 'enemy-units enemies)))
       (define fp-r (hash-ref res 'fairplay-step-result))
       (define sigs (fairplay-step-result-emitted-cmd-sigs fp-r))
       (for ([cmd (in-list (fairplay-step-result-wire-unit-commands fp-r))])
         (when (and (= (fairplay-unit-cmd-ability-id cmd) 16)
                    (eq? (fairplay-unit-cmd-target-kind cmd) 'point)
                    (ormap (lambda (t) (set-member? main-probe-ids t))
                           (fairplay-unit-cmd-unit-tags cmd)))
           (define tx (fairplay-unit-cmd-target-x cmd))
           (define ty (fairplay-unit-cmd-target-y cmd))
           (set! evac-targets (cons (cons tx ty) evac-targets))
           ;; Verify emitted-cmd-sig-point-near? matches actual emitted target and rejects wrong target!
           (define t0 (car (fairplay-unit-cmd-unit-tags cmd)))
           (check-true (emitted-cmd-sig-point-near? sigs t0 16 tx ty 2.5)
                       "emitted-cmd-sig-point-near? must confirm actual emitted evac destination")
           (check-false (emitted-cmd-sig-point-near? sigs t0 16 65.0 30.0 2.5)
                        "emitted-cmd-sig-point-near? must reject unrelated destination"))))
     (check-true (pair? evac-targets)
                 "W74-1: Main Probes under dual breach must emit batched MOVE (16) evacuation")
     (for ([pt (in-list evac-targets)])
       (check-true (<= (dist2 (car pt) (cdr pt) 30.0 62.0) 8.0)
                   (format "W74-1: Main evac target ~s must route to safe 3rd (30,62), never besieged Natural (65,30)" pt))
       (check-true (>= (dist2 (car pt) (cdr pt) 65.0 30.0) 20.0)
                   (format "W74-1: Main evac target ~s must stay >=20t away from Natural Marine+Tank army" pt))))

   ;; -------------------------------------------------------------------------
   ;; 2. #5192857 / #5194198: Rim Deadlock + Retreating Army Discount + Harmless Feint Control
   ;; -------------------------------------------------------------------------
   (test-case "W74-2: Harmless 1-unit feint causes 0 false evac; real pre-7:00 breach while regrouping jumps camera and evacuates"
     ;; 2a. Harmless feint control: 1 enemy Marine at Natural (65, 30) with 3 Stalkers defending at 5:00 (f=6720)
     (define rt-ctrl (make-live-bot-runtime #:race 'Protoss))
     (define mps-2 (append (make-minerals 37.0 34.0 82000) (make-minerals 65.0 30.0 82020)))
     (define nat-ws (make-probes 61.0 30.0 10 82100))
     (define nat-wids (for/seteqv ([p (in-list nat-ws)]) (hash-ref p 'id)))
     (define ths-2
       (list (hash 'id 82201 'type 'nexus 'x 37.0 'y 34.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
             (hash 'id 82202 'type 'nexus 'x 65.0 'y 30.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)))
     (define defenders-3
       (for/list ([i (in-range 3)])
         (hash 'id (+ 82250 i) 'type 'stalker 'x (+ 64.0 i) 'y 32.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)))
     (define feint-obs
       (hash 'frame 6720 'race 'Protoss 'enemy-race 'Terran
             'minerals 300 'gas 100 'supply-used 42 'supply-cap 60
             'base-x 37.0 'base-y 34.0 'natural-x 65.0 'natural-y 30.0 'enemy-x 150.0 'enemy-y 150.0
             'expansion-pads '((37.0 . 34.0) (65.0 . 30.0) (150.0 . 150.0))
             'mineral-patches mps-2
             'ally-buildings ths-2
             'ally-units (append (make-probes 33.0 34.0 12 82050) nat-ws defenders-3)
             'enemy-units (list (hash 'id 82300 'type 'marine 'x 68.0 'y 31.0 'hp 45 'max-hp 45))))
     (define feint-evac-cmds 0)
     (for ([f (in-range 6720 6800 4)])
       (define r (step-live-bot-runtime! rt-ctrl (hash-set feint-obs 'frame f)))
       (define fp-r (hash-ref r 'fairplay-step-result))
       (for ([c (in-list (fairplay-step-result-wire-unit-commands fp-r))])
         (when (and (= (fairplay-unit-cmd-ability-id c) 16)
                    (ormap (lambda (t) (set-member? nat-wids t)) (fairplay-unit-cmd-unit-tags c)))
           (set! feint-evac-cmds (add1 feint-evac-cmds)))))
     (check-equal? feint-evac-cmds 0
                   "W74-2a: Harmless 1-Marine feint vs 3 Stalkers must NOT falsely pull workers")

     ;; 2b. Camera-scheduler rim deadlock & crisis-override-cd break for P0 raid-evac (still >=16f FP-7 safe!)
     (define sched (make-camera-scheduler #:initial-x 129.0 #:initial-y 134.0 #:initial-region 'home-defense))
     (define prof (make-pro-fairplay-profile 'Terran))
     ;; Frame 9000: home-defense high-stakes battle locks camera at (129, 134)
     (void (step-camera-scheduler!
            sched prof 9000
            (list (camera-bid 'home-defense 129.0 134.0 1.14 #t 36))
            #:onscreen-high-stakes-battle? #t))
     ;; Frame 9024 (>=16f saccade dwell elapsed, <36f home-defense dwell & <90f crisis-override-cd):
     ;; raid-evac at (115.0, 141.0) (dist=15.65t, outside 22x15 box-select!) must jump immediately!
     (define mv
       (step-camera-scheduler!
        sched prof 9024
        (list (camera-bid 'home-defense 129.0 134.0 1.14 #t 36)
              (camera-bid 'raid-evac 115.0 141.0 1.24 #t 16))
        #:onscreen-high-stakes-battle? #t))
     (check-true (fairplay-camera-move? mv)
                 "W74-2b: P0 raid-evac (1.24) must jump camera off locked home-defense battle after >=16f FP-7 dwell")
     (when (fairplay-camera-move? mv)
       (check-true (<= (dist2 (fairplay-camera-move-cam-x mv) (fairplay-camera-move-cam-y mv) 115.0 141.0) 1.0)
                   "W74-2b: Camera must center on raided mineral line (115, 141)"))

     ;; 2c. Closed-loop pre-7:00 (f=9072 = 6:45) breach with Marauders+Reapers & retreating allied units
     (define rt-ev (make-live-bot-runtime #:race 'Terran))
     (define mps-t (append (make-minerals 141.0 137.0 83000) (make-minerals 115.0 141.0 83020)))
     (define nat-scvs
       (for/list ([i (in-range 10)])
         (hash 'id (+ 83100 i) 'type 'scv 'x (+ 109.0 (* 0.5 (modulo i 4))) 'y (+ 141.0 (* 0.5 (quotient i 4)))
               'hp 45 'max-hp 45 'order-ability-id 295)))
     (define nat-scv-ids (for/seteqv ([w (in-list nat-scvs)]) (hash-ref w 'id)))
     (define main-scvs
       (for/list ([i (in-range 12)])
         (hash 'id (+ 83150 i) 'type 'scv 'x (+ 136.0 (* 0.5 (modulo i 4))) 'y (+ 136.0 (* 0.5 (quotient i 4)))
               'hp 45 'max-hp 45 'order-ability-id 295)))
     (define t-ths
       (list (hash 'id 83201 'type 'orbital-command 'x 141.0 'y 137.0 'hp 1500 'max-hp 1500 'energy 20.0 'build-progress 1.0)
             (hash 'id 83202 'type 'orbital-command 'x 115.0 'y 141.0 'hp 1500 'max-hp 1500 'energy 20.0 'build-progress 1.0)))
     (define retreating-marines
       (for/list ([i (in-range 4)])
         (hash 'id (+ 83250 i) 'type 'marine 'x (+ 123.0 (* 0.5 i)) 'y 136.0 'hp 35 'max-hp 45)))
     (define marauder-raid
       (append (for/list ([i (in-range 5)])
                 (hash 'id (+ 83300 i) 'type 'marauder 'x (+ 112.0 (* 0.4 i)) 'y 139.0 'hp 125 'max-hp 125))
               (for/list ([i (in-range 4)])
                 (hash 'id (+ 83310 i) 'type 'reaper 'x (+ 111.0 (* 0.4 i)) 'y 142.0 'hp 60 'max-hp 60))))
     (define obs-t0
       (hash 'frame 9056 'race 'Terran 'enemy-race 'Terran
             'minerals 200 'gas 100 'supply-used 52 'supply-cap 70
             'base-x 141.0 'base-y 137.0 'natural-x 115.0 'natural-y 141.0 'enemy-x 42.0 'enemy-y 46.0
             'expansion-pads '((141.0 . 137.0) (115.0 . 141.0) (42.0 . 46.0))
             'mineral-patches mps-t
             'ally-buildings t-ths
             'ally-units (append main-scvs nat-scvs retreating-marines)
             'enemy-units '()))
     (void (step-live-bot-runtime! #:free-camera? #f rt-ev obs-t0))
     (define ev-pairs '())
     ;; Initially every raider lies between the SCVs and Main. Keep the
     ;; attack active but move the pack past the workers to open that route.
     (define raiders-behind
       (for/list ([e (in-list marauder-raid)])
         (hash-update e 'x (lambda (x) (- x 6.0)))))
     (define local-escapes 0)
     (define nat-evac-batches 0)
     (for ([f (in-range 9072 9192 4)])
       (define blocked? (< f 9132))
       (define res (step-live-bot-runtime! #:free-camera? #f rt-ev
                                          (hash-set* obs-t0 'frame f 'enemy-units
                                                     (if blocked? marauder-raid raiders-behind))))
       (define fp-r (hash-ref res 'fairplay-step-result))
       (set! ev-pairs (cons (cons f fp-r) ev-pairs))
       (for ([c (in-list (fairplay-step-result-wire-unit-commands fp-r))])
         (when (and (= (fairplay-unit-cmd-ability-id c) 16)
                    (eq? (fairplay-unit-cmd-target-kind c) 'point)
                    (ormap (lambda (t) (set-member? nat-scv-ids t)) (fairplay-unit-cmd-unit-tags c)))
           (cond
             [blocked?
              (check-true (< (fairplay-unit-cmd-target-x c) 109.0)
                          "SCVs must move away from the pack blocking Main")
              (set! local-escapes (add1 local-escapes))]
             [(<= (dist2 (fairplay-unit-cmd-target-x c) (fairplay-unit-cmd-target-y c) 141.0 137.0) 8.0)
              (set! nat-evac-batches (add1 nat-evac-batches))]))))
     (check-true (positive? local-escapes) "SCVs need an escape while Main is cut off")
     (check-true (>= nat-evac-batches 1)
                 "W74-2c: Pre-7:00 Marauder+Reaper raid at Natural must evacuate SCVs to safe Main (141, 137)")
     (define aud
       (audit-event-trace-fairplay
        (controller-step-results->trace-events (reverse ev-pairs) #:initial-cam-xy '(141.0 . 137.0))
        9196 #:initial-cam-xy '(141.0 . 137.0) #:strict-bot? #t))
     (define m-aud (hash-ref aud 'metrics))
     (check-equal? (hash-ref m-aud 'short_dwell_violations 99) 0
                   "W74-2c: raid-evac camera override must preserve 0 FP-7 short-dwell violations")
     (check-equal? (hash-ref m-aud 'offscreen_viewport_violations 99) 0
                   "W74-2c: raid-evac must preserve 0 FP-8 off-screen viewport violations"))

   ;; -------------------------------------------------------------------------
   ;; 3. #5192997 / #5192995: pvp-proxy-robo-immortal Lone-Scout 2:15 Non-Abort
   ;; -------------------------------------------------------------------------
   (test-case "PvP proxy Robo survives a partial double-gas scout but yields to an attack"
     (define rt (make-live-bot-runtime #:race 'Protoss #:cheese-mode? #t #:cheese-profile 'pvp-proxy-robo-immortal))
     (define (building id kind x y)
       (hash 'id id 'type kind 'x x 'y y 'hp 500 'max-hp 500 'build-progress 1.0))
     ;; The scout reported both gases and one Gateway. The Nexus at the
     ;; natural was still unseen when the rush estimate rose at 2:00.
     (define obs
       (hash 'race 'Protoss 'enemy-race 'Protoss
             'enable-opponent-world-model #t
             'minerals 150 'gas 120 'supply-used 22 'supply-cap 31
             'base-x 42.0 'base-y 46.0 'natural-x 64.0 'natural-y 46.0
             'enemy-x 141.0 'enemy-y 137.0 'enemy-natural-x 119.0 'enemy-natural-y 137.0
             'mineral-patches (make-minerals 42.0 46.0 85000)
             'ally-units (append (make-probes 38.0 46.0 20 85100)
                                 (make-probes 92.0 92.0 1 85200)
                                 (make-probes 142.0 134.0 1 85201))
             'ally-buildings (list (building 85300 'nexus 42.0 46.0)
                                   (building 85301 'pylon 46.0 50.0)
                                   (building 85302 'pylon 46.0 55.0)
                                   (building 85303 'gateway 49.0 50.0)
                                   (building 85304 'gateway 49.0 54.0)
                                   (building 85305 'assimilator 35.0 49.0)
                                   (building 85306 'assimilator 46.0 39.0))
             'enemy-buildings (list (building 85400 'nexus 141.0 137.0)
                                    (building 85401 'assimilator 134.0 140.0)
                                    (building 85402 'assimilator 145.0 130.0)
                                    (building 85403 'gateway 114.0 143.0))
             'enemy-units '()))
     (for ([f '(2676 2684 2688 2692 2696)])
       (void (step-live-bot-runtime! rt (hash-set obs 'frame f))))
     (define partial-risk (hash-ref (live-bot-runtime-last-telemetry rt) 'rush-posterior))
     (check-true (< partial-risk 0.88)
                 "An unseen natural must keep the double-gas scout below the rush threshold")
     (check-equal? (rt-cheese-phase rt) 'build)
     (define forward-obs
       (hash-update obs 'ally-buildings
                    (lambda (bs) (cons (building 85307 'pylon 90.0 90.0) bs))))
     (for ([f '(2800 3000 3024 3100)])
       (void (step-live-bot-runtime! rt (hash-set forward-obs 'frame f))))
     (check-equal? (rt-cheese-phase rt) 'build)
     (define attackers
       (for/list ([i (in-range 3)])
         (hash 'id (+ 85500 i) 'type 'zealot 'x (+ 46.0 i) 'y 46.0
               'hp 100 'max-hp 100 'shield 50 'max-shield 50)))
     (for ([f '(3104 3108 3112)])
       (void (step-live-bot-runtime! rt (hash-set* forward-obs 'frame f 'enemy-units attackers))))
     (check-equal? (rt-cheese-phase rt) 'fallback)

     ;; A second Gateway on our side of the map changes the decision even
     ;; before a Zealot appears.
     (define threatened (make-live-bot-runtime #:race 'Protoss #:cheese-mode? #t #:cheese-profile 'pvp-proxy-robo-immortal))
     (define proxy-obs
       (hash-update obs 'enemy-buildings
                    (lambda (bs)
                      (cons (hash-set (building 85404 'gateway 72.0 56.0) 'is-proxy? #t) bs))))
     (for ([f '(2676 2684 2688 2692 2696)])
       (void (step-live-bot-runtime! threatened (hash-set proxy-obs 'frame f))))
     (define proxy-risk (hash-ref (live-bot-runtime-last-telemetry threatened) 'rush-posterior))
     (check-true (>= proxy-risk 0.88) "The confirmed forward Gateway crosses the rush threshold")
     (check-equal? (rt-cheese-phase threatened) 'fallback))

   (test-case "W74-3: #5192997 pvp-proxy-robo-immortal does NOT abort at 135.0s (f=3024) on lone scouting Adept at Natural"
     (define rt-pvp (make-live-bot-runtime #:race 'Protoss #:cheese-mode? #t #:cheese-profile 'pvp-proxy-robo-immortal))
     (define mps-p (make-minerals 42.0 46.0 84000))
     (define probes-20
       (append (make-probes 38.0 46.0 19 84100)
               (list (hash 'id 84199 'type 'probe 'x 92.0 'y 92.0 'hp 20 'max-hp 20 'shield 20 'max-shield 20))))
     (define bldgs-p
       (list (hash 'id 84201 'type 'nexus 'x 42.0 'y 46.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
             (hash 'id 84202 'type 'pylon 'x 46.0 'y 50.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0)
             (hash 'id 84203 'type 'gateway 'x 48.0 'y 50.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0)
             (hash 'id 84204 'type 'gateway 'x 48.0 'y 54.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0)
             (hash 'id 84205 'type 'cybernetics-core 'x 45.0 'y 54.0 'hp 550 'max-hp 550 'shield 550 'max-shield 550 'build-progress 1.0)
             ;; Proxy Pylon warping/ready on-site with live proxy Probe 84199
             (hash 'id 84206 'type 'pylon 'x 90.0 'y 90.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 0.90)))
     ;; Lone enemy scouting Adept sitting on our empty Natural (64.0, 46.0) right at f=3024 (135.0s)!
     (define lone-scout-adept
       (list (hash 'id 84300 'type 'adept 'x 64.0 'y 46.0 'hp 70 'max-hp 70 'shield 70 'max-shield 70)))
     (for ([f (in-list '(2800 2960 3024 3040 3100))])
       (void (step-live-bot-runtime!
              rt-pvp
              (hash 'frame f 'race 'Protoss 'enemy-race 'Protoss
                    'minerals 220 'gas 120 'supply-used 20 'supply-cap 31
                    'base-x 42.0 'base-y 46.0 'natural-x 64.0 'natural-y 46.0
                    'enemy-x 141.0 'enemy-y 137.0 'enemy-natural-x 119.0 'enemy-natural-y 137.0
                    'expansion-pads '((42.0 . 46.0) (64.0 . 46.0) (119.0 . 137.0) (141.0 . 137.0))
                    'mineral-patches mps-p
                    'ally-buildings bldgs-p
                    'ally-units probes-20
                    'enemy-units lone-scout-adept))))
     (check-true (cheese-mode-active? rt-pvp)
                 "W74-3: pvp-proxy-robo-immortal must remain active in cheese mode past 135.0s lone scout Adept")
     (check-equal? (rt-cheese-phase rt-pvp) 'build
                   "W74-3: pvp-proxy-robo-immortal must stay in 'build (not abort to 'fallback/'follow-up) at 135.0s lone scout"))

   ;; -------------------------------------------------------------------------
   ;; 4. #5191541 / #5192993: pvt-proxy-stargate-voidray Ordering, Bailout & Proxy Recall
   ;; -------------------------------------------------------------------------
   (test-case "W74-4: pvt-proxy-stargate-voidray orders Void Ray #1/#2 before Warp Gate, graduates post-hit, and recalls orphaned proxy Void Ray"
     ;; 4a. Build order ordering check
     (define pvtsg (lookup-playbook-by-id 'pvt-proxy-stargate-voidray))
     (define steps (bo-playbook-steps pvtsg))
     (define (idx-of sym [cnt #f])
       (define s (findf (lambda (st) (and (eq? (bo-step-target-sym st) sym)
                                          (or (not cnt) (= (bo-step-target-count st) cnt))))
                        steps))
       (and s (bo-step-index s)))
     (check-true (< (idx-of 'void-ray 1) (idx-of 'warp-gate-research))
                 "W74-4a: Void Ray #1 must be ordered strictly ahead of Warp Gate Research")
     (check-true (< (idx-of 'void-ray 2) (idx-of 'warp-gate-research))
                 "W74-4a: Void Ray #2 must be ordered strictly ahead of Warp Gate Research")
     (check-false (idx-of 'stalker 2)
                  "W74-4a: Gas-stealing Stalker #2 before Void Ray #1/#2 must be removed")

     ;; 4b. Post-hit clean graduation at 235s (f=5264 > 190+40=230s) vs stabilized 2-base Terran with Bunker + 8 Marines
     (define rt-sg (make-live-bot-runtime #:race 'Protoss #:cheese-mode? #t #:cheese-profile 'pvt-proxy-stargate-voidray))
     (define mps-sg (make-minerals 37.0 145.0 85000))
     (define sg-bldgs
       (list (hash 'id 85201 'type 'nexus 'x 37.0 'y 145.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
             (hash 'id 85202 'type 'gateway 'x 42.0 'y 140.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0)
             (hash 'id 85203 'type 'cybernetics-core 'x 44.0 'y 138.0 'hp 550 'max-hp 550 'shield 550 'max-shield 550 'build-progress 1.0)
             (hash 'id 85204 'type 'stargate 'x 40.0 'y 85.0 'hp 600 'max-hp 600 'shield 600 'max-shield 600 'build-progress 1.0)))
     (define e-terr-bldgs
       (list (hash 'id 85301 'type 'orbital-command 'x 37.0 'y 34.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
             (hash 'id 85302 'type 'command-center 'x 65.0 'y 30.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
             (hash 'id 85303 'type 'bunker 'x 62.0 'y 36.0 'hp 400 'max-hp 400 'build-progress 1.0)))
     (define e-terr-marines
       (for/list ([i (in-range 8)])
         (hash 'id (+ 85320 i) 'type 'marine 'x (+ 60.0 (* 0.5 i)) 'y 36.0 'hp 45 'max-hp 45)))
     ;; First enter commit at f=4300 (192s >= 190s hit-min-sec with VoidRay+Stalker = 6 supply),
     ;; then past +35s post-commit window at f=5264 (235s > 230s), 0 SCV kills vs 2-base Bunker+8 Marines graduates cleanly!
     (define sg-obs-base
       (hash 'frame 4300 'race 'Protoss 'enemy-race 'Terran
             'minerals 420 'gas 120 'supply-used 34 'supply-cap 47
             'base-x 37.0 'base-y 145.0 'natural-x 65.0 'natural-y 149.0
             'enemy-x 37.0 'enemy-y 34.0 'enemy-natural-x 65.0 'enemy-natural-y 30.0
             'expansion-pads '((37.0 . 145.0) (65.0 . 149.0) (65.0 . 30.0) (37.0 . 34.0))
             'mineral-patches mps-sg
             'ally-buildings sg-bldgs
             'ally-units (append (make-probes 33.0 145.0 22 85100)
                                 (list (hash 'id 85250 'type 'void-ray 'x 40.0 'y 88.0 'hp 150 'max-hp 150 'shield 100 'max-shield 100)
                                       (hash 'id 85251 'type 'stalker 'x 44.0 'y 136.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)))
             'enemy-buildings e-terr-bldgs
             'enemy-units e-terr-marines))
     (void (step-live-bot-runtime! rt-sg sg-obs-base))
     (check-equal? (rt-cheese-phase rt-sg) 'commit
                   "W74-4b: Void Ray #1 + Stalker at 192s must enter 'commit phase")
     (void (step-live-bot-runtime! rt-sg (hash-set sg-obs-base 'frame 5264)))
     (check-equal? (rt-cheese-phase rt-sg) 'follow-up
                   "W74-4b: Stabilized 2-base Terran Bunker+8 Marines past 230s (0 SCV kills) must graduate pvt-proxy-stargate-voidray cleanly")

     ;; 4c. Orphaned post-cheese Void Ray at proxy Stargate (40, 88) (>28t from home) promotes into main-army!
     (define reg (make-squad-registry))
     (define fp-orph
       (build-frame-perception
        5720
        (list (hash 'id 85250 'type 'void-ray 'x 40.0 'y 88.0 'hp 150 'max-hp 150 'shield 100 'max-shield 100)
              (hash 'id 85251 'type 'stalker 'x 44.0 'y 136.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)
              (hash 'id 85252 'type 'stalker 'x 45.0 'y 136.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80))
        sg-bldgs
        e-terr-marines
        e-terr-bldgs
        #:minerals 300 #:vespene 120 #:supply-used 36.0 #:supply-cap 47.0 #:race 'Protoss))
     (define intent-hold
       (make-default-macro-tactical-intent
        #:posture 'macro-expand
        #:defend-bases-xy '((37.0 . 145.0) (65.0 . 149.0))
        #:primary-objective-xy '(37.0 . 34.0)
        #:harass-enabled? #f))
     ;; Step twice so initial assignment + promotion both execute
     (define-values (svs1 _nd1 _hb1) (step-squad-registry! reg fp-orph #f intent-hold))
     (define-values (svs2 _nd2 _hb2) (step-squad-registry! reg fp-orph #f intent-hold))
     (define vr-owner (squad-registry-owner-of reg 85250))
     (check-equal? vr-owner 'main-army
                   (format "W74-4c: Orphaned post-cheese Void Ray at proxy Stargate (40,88) must promote into main-army (got ~a)" vr-owner)))))

(define fails (run-tests w74-suite))
(when (> fails 0)
  (error 'w74-mineral-defense-and-vc-protoss-test "~a test(s) failed" fails))
(printf "w74-mineral-defense-and-vc-protoss-test: ALL PASSED\n")
