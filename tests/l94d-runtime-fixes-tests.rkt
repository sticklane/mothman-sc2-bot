#lang racket/base

;; =============================================================================
;; Loop 94D Lane 1 Runtime Verification Suite (`lib/bot-runtime.rkt`):
;;   T1      : Protoss `fleet-beacon` exempt from crisis-deferral & escrow block
;;             under `enemy-capital-air?` (`P vs Creepy q2332`).
;;   T2a-T2b : Terran urgent `viking` ahead of `thor` & post-5:30 `cyclone`
;;             training under `enemy-capital-air?` (`T vs sc2ai_protoss q2376`).
;;   T3a-T3b : Terran TvT Viking air control restored vs enemy Factory/Tank/Viking
;;             (`T vs Mothman-T-Base q2333`, while keeping <=2 cap vs pure Bio).
;;   T4a-T4d : Terran anti-cloak 50E OC Scan reserve (even with 1 Raven when
;;             mineral line uncovered by Turret), unseen worker-damage ScannerSweep,
;;             Turret-covered / >=100E MULE release, and 1-2 Ravens + 2nd Starport
;;             vs Lurker/DarkShrine (`T vs who q2349`, `T vs PolyMorph q2344`).
;; =============================================================================

(require racket/list
         "../lib/bot-runtime.rkt")

(define pass-count 0)
(define fail-count 0)

(define (check-test name pred [detail ""])
  (if pred
      (begin
        (set! pass-count (add1 pass-count))
        (printf "  [PASS] ~a\n" name))
      (begin
        (set! fail-count (add1 fail-count))
        (printf "  [FAIL] ~a :: ~a\n" name detail))))

(define (mk-u id sym x y
              #:hp [hp 100.0]
              #:max-hp [max-hp #f]
              #:shield [sh 0.0]
              #:build-progress [bp 1.0]
              #:order-count [oc 0]
              #:flying [fly? #f]
              #:under-attack [ua? #f])
  (hash 'id id 'type sym 'x x 'y y 'z 10.0
        'hp hp 'max-hp (or max-hp hp) 'shield sh 'max-shield sh
        'build-progress bp 'order-count oc 'order-ability-id 0
        'display-type 1 'snapshot? #f 'flying fly?
        'under-attack ua? 'powered? #t))

(define (mk-workers n bx by id0 [utype 'scv])
  (for/list ([i (in-range n)])
    (mk-u (+ id0 i) utype (+ bx (* 0.25 (modulo i 6))) (+ by (* 0.25 (quotient i 6))) #:hp 45.0)))

(define (mk-min-patches bx by id0)
  (for/list ([i (in-range 8)])
    (hash 'id (+ id0 i) 'type 'mineral-field
          'x (- bx 5.0) 'y (+ by (- (* i 1.1) 4.0)) 'mineral-contents 1500)))

(define (mk-live-obs #:race race #:enemy-race enemy-race #:frame frame
                     #:minerals [minerals 350] #:gas [gas 200]
                     #:supply-used [sup-used 60] #:supply-cap [sup-cap 110]
                     #:army-supply [army-sup 20]
                     #:mineral-harvesters [mharv 30] #:vespene-harvesters [vharv 8]
                     #:base-x [bx 32.5] #:base-y [by 32.5]
                     #:nat-x [nx 62.5] #:nat-y [ny 32.5]
                     #:ally-units [au '()] #:ally-buildings [ab '()]
                     #:enemy-units [eu '()] #:enemy-buildings [eb '()]
                     #:mineral-patches [mps '()]
                     #:extra [extra (hasheq)])
  (define base
    (hash 'frame frame 'race race 'enemy-race enemy-race
          'minerals minerals 'gas gas
          'supply-used sup-used 'supply-cap sup-cap 'supply-left (max 0 (- sup-cap sup-used))
          'army-supply army-sup
          'mineral-harvesters mharv 'vespene-harvesters vharv
          'base-x bx 'base-y by 'natural-x nx 'natural-y ny 'enemy-x 136.0 'enemy-y 136.0
          'ally-units au 'ally-buildings ab
          'enemy-units eu 'enemy-buildings eb
          'mineral-patches mps))
  (for/fold ([h base]) ([(k v) (in-hash extra)])
    (hash-set h k v)))

(define (has-build? acts sym)
  (ormap (lambda (a) (and (pair? a) (eq? (car a) 'build) (eq? (second a) sym))) acts))

(define (has-train? acts sym)
  (ormap (lambda (a) (and (pair? a) (eq? (car a) 'train) (eq? (second a) sym))) acts))

(define (has-spell? acts sym)
  (ormap (lambda (a) (and (pair? a) (eq? (car a) 'cast-spell) (>= (length a) 3) (eq? (third a) sym))) acts))

(printf "=== Loop 94D Lane 1 Runtime Verification Suite ===\n")

;; ---------------------------------------------------------------------------
;; T1 (`P vs Creepy q2332`): Protoss `fleet-beacon` exempt from crisis-deferral
;;    and escrow block under `enemy-capital-air?` while under attack!
;; ---------------------------------------------------------------------------
(let ()
  (define bx 32.5) (define by 32.5) (define nx 62.5) (define ny 32.5)
  (define p-bldgs
    (list (mk-u 40001 'nexus bx by #:hp 1000.0 #:shield 1000.0 #:order-count 1)
          (mk-u 40002 'nexus nx ny #:hp 1000.0 #:shield 1000.0 #:order-count 1)
          (mk-u 40003 'pylon 36.0 38.0 #:hp 200.0 #:shield 200.0)
          (mk-u 40004 'pylon 40.0 38.0 #:hp 200.0 #:shield 200.0)
          (mk-u 40005 'gateway 38.0 33.0 #:hp 500.0 #:shield 500.0 #:order-count 1)
          (mk-u 40006 'gateway 42.0 33.0 #:hp 500.0 #:shield 500.0 #:order-count 1)
          (mk-u 40007 'cybernetics-core 35.0 35.0 #:hp 550.0 #:shield 550.0 #:order-count 1)
          (mk-u 40008 'stargate 40.0 42.0 #:hp 600.0 #:shield 600.0 #:order-count 1)
          (mk-u 40009 'assimilator 30.0 36.0 #:hp 300.0 #:shield 300.0)
          (mk-u 40010 'assimilator 35.0 29.0 #:hp 300.0 #:shield 300.0)
          (mk-u 40011 'assimilator 60.0 36.0 #:hp 300.0 #:shield 300.0)
          (mk-u 40012 'assimilator 65.0 29.0 #:hp 300.0 #:shield 300.0)))
  (define p-units
    (append (mk-workers 38 bx by 40100 'probe)
            (for/list ([i (in-range 6)]) (mk-u (+ 40200 i) 'stalker 56.0 (+ 30.0 (* 0.5 i)) #:hp 80.0 #:shield 80.0))
            (for/list ([i (in-range 2)]) (mk-u (+ 40220 i) 'void-ray 52.0 (+ 31.0 (* 1.0 i)) #:hp 150.0 #:shield 100.0 #:flying #t))))
  ;; 6 enemy Tempests attacking natural (`under-attack? = #t` -> triggers crisis-tech-upgrade-deferral!)
  (define e-tempests-6
    (for/list ([i (in-range 6)])
      (mk-u (+ 40300 i) 'tempest 72.0 (+ 30.0 (* 0.8 i)) #:hp 200.0 #:shield 100.0 #:flying #t)))
  (define rt-1 (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define acts-1
    (step-layer2-economy!
     rt-1 (mk-live-obs #:race 'Protoss #:enemy-race 'Protoss #:frame 9200
                       #:minerals 380 #:gas 260 #:supply-used 62 #:supply-cap 110 #:army-supply 20
                       #:mineral-harvesters 28 #:vespene-harvesters 10
                       #:ally-units p-units #:ally-buildings p-bldgs
                       #:enemy-units e-tempests-6
                       #:enemy-buildings (list (mk-u 40390 'nexus 136.0 136.0 #:hp 1000.0 #:shield 1000.0)
                                               (mk-u 40391 'fleet-beacon 132.0 132.0 #:hp 500.0 #:shield 500.0))
                       #:mineral-patches (mk-min-patches bx by 40900)
                       #:extra (hasheq 'under-attack? #t 'researched-upgrades '(warp-gate-research)))))
  (check-test "T1-protoss-builds-fleet-beacon-under-attack-vs-enemy-tempests"
              (has-build? acts-1 'fleet-beacon)
              (format "fleet-beacon?=~a prio=~a acts=~a"
                      (has-build? acts-1 'fleet-beacon)
                      (hash-ref (live-bot-runtime-last-telemetry rt-1) 'priority-log-line #f)
                      acts-1)))

;; ---------------------------------------------------------------------------
;; T2a-T2b (`T vs sc2ai_protoss q2376`): Urgent Viking ahead of Thor & post-5:30 Cyclone
;; ---------------------------------------------------------------------------
(let ()
  (define bx 32.5) (define by 32.5) (define nx 62.5) (define ny 32.5)
  (define (mk-t-bldgs #:sp-busy? [sp-busy? #f] #:with-armory? [arm? #t])
    (append
     (list (mk-u 41001 'orbital-command bx by #:hp 1500.0 #:order-count 1)
           (mk-u 41002 'orbital-command nx ny #:hp 1500.0 #:order-count 1)
           (mk-u 41003 'orbital-command 32.5 62.5 #:hp 1500.0 #:order-count 1)
           (hash-set (mk-u 41004 'barracks 40.0 32.0 #:hp 1000.0 #:order-count 1) 'addon 'barracks-techlab)
           (mk-u 41005 'barracks-techlab 42.5 32.0 #:hp 400.0)
           (hash-set (mk-u 41006 'factory 40.0 36.0 #:hp 1250.0 #:order-count 0) 'addon 'factory-techlab)
           (mk-u 41007 'factory-techlab 42.5 36.0 #:hp 400.0)
           (hash-set (mk-u 41008 'starport 38.0 40.0 #:hp 1300.0 #:order-count (if sp-busy? 2 0)) 'addon 'starport-reactor)
           (mk-u 41009 'starport-reactor 40.5 40.0 #:hp 400.0)
           (mk-u 41010 'engineering-bay 30.0 38.0 #:hp 850.0 #:order-count 1)
           (mk-u 41011 'refinery 30.0 36.0 #:hp 500.0)
           (mk-u 41012 'refinery 35.0 29.0 #:hp 500.0)
           (mk-u 41013 'refinery 60.0 36.0 #:hp 500.0)
           (mk-u 41014 'refinery 65.0 29.0 #:hp 500.0))
     (if arm? (list (mk-u 41015 'armory 30.0 41.0 #:hp 750.0 #:order-count 1)) '())))
  (define t-units
    (append (mk-workers 48 bx by 41100 'scv)
            (for/list ([i (in-range 14)]) (mk-u (+ 41200 i) 'marine 56.0 (+ 30.0 (* 0.3 i)) #:hp 45.0))
            (for/list ([i (in-range 4)]) (mk-u (+ 41240 i) 'viking-fighter 54.0 (+ 30.0 (* 0.6 i)) #:hp 135.0 #:flying #t))))
  (define e-tempests-6
    (for/list ([i (in-range 6)])
      (mk-u (+ 41300 i) 'tempest 108.0 (+ 85.0 (* 0.8 i)) #:hp 200.0 #:shield 100.0 #:flying #t)))

  ;; T2a: At 320M/200G (enough for 1 Thor 300/200 OR 2 Vikings 300/150) vs 6 Tempests -> Viking trains AHEAD of Thor!
  (define rt-2a (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define acts-2a
    (step-layer2-economy!
     rt-2a (mk-live-obs #:race 'Terran #:enemy-race 'Protoss #:frame 9400
                        #:minerals 320 #:gas 200 #:supply-used 84 #:supply-cap 140 #:army-supply 36
                        #:ally-units t-units #:ally-buildings (mk-t-bldgs #:sp-busy? #f #:with-armory? #t)
                        #:enemy-units e-tempests-6
                        #:enemy-buildings (list (mk-u 41390 'nexus 136.0 136.0 #:hp 1000.0 #:shield 1000.0)
                                                (mk-u 41391 'fleet-beacon 132.0 132.0 #:hp 500.0 #:shield 500.0))
                        #:mineral-patches (mk-min-patches bx by 41900)
                        #:extra (hasheq 'researched-upgrades '(stimpack combat-shield)))))
  (check-test "T2a-terran-vs-capital-air-trains-urgent-viking-ahead-of-thor"
              (has-train? acts-2a 'viking)
              (format "viking?=~a thor?=~a acts=~a"
                      (has-train? acts-2a 'viking) (has-train? acts-2a 'thor) acts-2a))

  ;; T2b: Post-5:30 (`f=9400`), Starports busy, Armory in-progress (0 Thor possible), 0 Cyclones vs 6 Tempests -> Factory trains Cyclone!
  (define rt-2b (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define t2b-bldgs
    (append (mk-t-bldgs #:sp-busy? #t #:with-armory? #f)
            (list (hash-set (mk-u 41020 'starport 38.0 46.0 #:hp 1300.0 #:order-count 2) 'addon 'starport-reactor)
                  (mk-u 41021 'starport-reactor 40.5 46.0 #:hp 400.0)
                  (hash-set (mk-u 41022 'starport 38.0 52.0 #:hp 1300.0 #:order-count 2) 'addon 'starport-reactor)
                  (mk-u 41023 'starport-reactor 40.5 52.0 #:hp 400.0)
                  (mk-u 41024 'armory 30.0 41.0 #:hp 400.0 #:build-progress 0.5)
                  (mk-u 41025 'missile-turret 28.0 32.0 #:hp 250.0)
                  (mk-u 41026 'missile-turret 60.0 32.0 #:hp 250.0))))
  (define acts-2b
    (step-layer2-economy!
     rt-2b (mk-live-obs #:race 'Terran #:enemy-race 'Protoss #:frame 9400
                        #:minerals 420 #:gas 200 #:supply-used 84 #:supply-cap 140 #:army-supply 36
                        #:ally-units t-units #:ally-buildings t2b-bldgs
                        #:enemy-units e-tempests-6
                        #:enemy-buildings (list (mk-u 41390 'nexus 136.0 136.0 #:hp 1000.0 #:shield 1000.0)
                                                (mk-u 41391 'fleet-beacon 132.0 132.0 #:hp 500.0 #:shield 500.0))
                        #:mineral-patches (mk-min-patches bx by 41910)
                        #:extra (hasheq 'researched-upgrades '(stimpack combat-shield concussive-shells)))))
  (check-test "T2b-terran-post-530-capital-air-trains-cyclone-from-factory"
              (has-train? acts-2b 'cyclone)
              (format "cyclone?=~a acts=~a" (has-train? acts-2b 'cyclone) acts-2b)))

;; ---------------------------------------------------------------------------
;; T3a-T3b (`T vs Mothman-T-Base q2333`): Restore TvT Viking Air Control
;; ---------------------------------------------------------------------------
(let ()
  (define bx 32.5) (define by 32.5) (define nx 62.5) (define ny 32.5)
  (define t-bldgs
    (list (mk-u 42001 'orbital-command bx by #:hp 1500.0 #:order-count 1)
          (mk-u 42002 'orbital-command nx ny #:hp 1500.0 #:order-count 1)
          (mk-u 42003 'orbital-command 32.5 62.5 #:hp 1500.0 #:order-count 1)
          (mk-u 42023 'orbital-command 62.5 62.5 #:hp 1500.0 #:order-count 1)
          (hash-set (mk-u 42004 'barracks 40.0 32.0 #:hp 1000.0 #:order-count 1) 'addon 'barracks-techlab)
          (mk-u 42005 'barracks-techlab 42.5 32.0 #:hp 400.0)
          (hash-set (mk-u 42006 'barracks 40.0 29.0 #:hp 1000.0 #:order-count 2) 'addon 'barracks-reactor)
          (mk-u 42007 'barracks-reactor 42.5 29.0 #:hp 400.0)
          (hash-set (mk-u 42008 'factory 40.0 36.0 #:hp 1250.0 #:order-count 1) 'addon 'factory-techlab)
          (mk-u 42009 'factory-techlab 42.5 36.0 #:hp 400.0)
          (hash-set (mk-u 42010 'factory 40.0 43.0 #:hp 1250.0 #:order-count 1) 'addon 'factory-techlab)
          (mk-u 42011 'factory-techlab 42.5 43.0 #:hp 400.0)
          (hash-set (mk-u 42012 'starport 38.0 40.0 #:hp 1300.0 #:order-count 0) 'addon 'starport-reactor)
          (mk-u 42013 'starport-reactor 40.5 40.0 #:hp 400.0)
          (hash-set (mk-u 42014 'starport 38.0 46.0 #:hp 1300.0 #:order-count 0) 'addon 'starport-reactor)
          (mk-u 42015 'starport-reactor 40.5 46.0 #:hp 400.0)
          (mk-u 42016 'engineering-bay 30.0 38.0 #:hp 850.0 #:order-count 1)
          (mk-u 42017 'engineering-bay 30.0 44.0 #:hp 850.0 #:order-count 1)
          (mk-u 42018 'armory 30.0 41.0 #:hp 750.0 #:order-count 1)
          (mk-u 42024 'missile-turret 28.0 32.0 #:hp 250.0)
          (mk-u 42025 'missile-turret 60.0 32.0 #:hp 250.0)
          (mk-u 42019 'refinery 30.0 36.0 #:hp 500.0)
          (mk-u 42020 'refinery 35.0 29.0 #:hp 500.0)
          (mk-u 42021 'refinery 60.0 36.0 #:hp 500.0)
          (mk-u 42022 'refinery 65.0 29.0 #:hp 500.0)
          (mk-u 42026 'refinery 30.0 66.0 #:hp 500.0)
          (mk-u 42027 'refinery 35.0 59.0 #:hp 500.0)))
  (define ally-tvt-2med-2vik
    (append (mk-workers 52 bx by 42100 'scv)
            (for/list ([i (in-range 20)]) (mk-u (+ 42200 i) 'marine 56.0 (+ 28.0 (* 0.3 i)) #:hp 45.0))
            (for/list ([i (in-range 4)]) (mk-u (+ 42240 i) 'siege-tank 54.0 (+ 32.0 (* 1.0 i)) #:hp 175.0))
            (list (mk-u 42260 'medivac 53.0 32.0 #:hp 150.0 #:flying #t)
                  (mk-u 42261 'medivac 53.0 34.0 #:hp 150.0 #:flying #t)
                  (mk-u 42262 'viking-fighter 52.0 32.0 #:hp 135.0 #:flying #t)
                  (mk-u 42263 'viking-fighter 52.0 34.0 #:hp 135.0 #:flying #t))))

  ;; T3a: Enemy Terran has 1 Factory + 1 Siege Tank (0 visible Vikings yet) -> trains Viking past 2 after 2 Medivacs!
  (define rt-3a (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define acts-3a
    (step-layer2-economy!
     rt-3a (mk-live-obs #:race 'Terran #:enemy-race 'Terran #:frame 11200
                        #:minerals 600 #:gas 350 #:supply-used 108 #:supply-cap 160 #:army-supply 56
                        #:mineral-harvesters 40 #:vespene-harvesters 12
                        #:ally-units ally-tvt-2med-2vik #:ally-buildings t-bldgs
                        #:enemy-units (list (mk-u 42300 'siege-tank-sieged 112.0 90.0 #:hp 175.0))
                        #:enemy-buildings (list (mk-u 42390 'command-center 136.0 136.0 #:hp 1500.0)
                                                (mk-u 42391 'factory 132.0 132.0 #:hp 1250.0))
                        #:mineral-patches (mk-min-patches bx by 42900)
                        #:extra (hasheq 'researched-upgrades '(stimpack combat-shield concussive-shells)))))
  (check-test "T3a-tvt-vs-enemy-factory-and-1tank-scales-vikings-past-2"
              (has-train? acts-3a 'viking)
              (format "viking?=~a acts=~a" (has-train? acts-3a 'viking) acts-3a))

  ;; T3b: Enemy Terran has 9 Vikings + 4 Tanks + 6 Marines while we have 8 Vikings -> scales past 8 (target >= 11)!
  (define ally-tvt-8vik
    (append ally-tvt-2med-2vik
            (for/list ([i (in-range 6)])
              (mk-u (+ 42270 i) 'viking-fighter 52.0 (+ 36.0 (* 0.5 i)) #:hp 135.0 #:flying #t))))
  (define e-tvt-9vik
    (append (for/list ([i (in-range 9)]) (mk-u (+ 42400 i) 'viking-fighter 112.0 (+ 88.0 (* 0.5 i)) #:hp 135.0 #:flying #t))
            (for/list ([i (in-range 4)]) (mk-u (+ 42420 i) 'siege-tank-sieged 114.0 (+ 90.0 (* 0.8 i)) #:hp 175.0))
            (for/list ([i (in-range 6)]) (mk-u (+ 42440 i) 'marine 115.0 (+ 90.0 (* 0.4 i)) #:hp 45.0))))
  (define rt-3b (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define acts-3b
    (step-layer2-economy!
     rt-3b (mk-live-obs #:race 'Terran #:enemy-race 'Terran #:frame 12400
                        #:minerals 600 #:gas 350 #:supply-used 120 #:supply-cap 170 #:army-supply 68
                        #:mineral-harvesters 40 #:vespene-harvesters 12
                        #:ally-units ally-tvt-8vik #:ally-buildings t-bldgs
                        #:enemy-units e-tvt-9vik
                        #:enemy-buildings (list (mk-u 42490 'command-center 136.0 136.0 #:hp 1500.0))
                        #:mineral-patches (mk-min-patches bx by 42910)
                        #:extra (hasheq 'researched-upgrades '(stimpack combat-shield concussive-shells)))))
  (check-test "T3b-tvt-vs-9-enemy-vikings-scales-past-8-to-outcount"
              (has-train? acts-3b 'viking)
              (format "viking?=~a acts=~a" (has-train? acts-3b 'viking) acts-3b)))

;; ---------------------------------------------------------------------------
;; T4a-T4d (`T vs who q2349` & `T vs PolyMorph q2344`): Anti-Cloak OC Scan Reserve,
;;         Unseen Worker-Damage Scan & 1-2 Ravens vs Lurker/DarkShrine
;; ---------------------------------------------------------------------------
(let ()
  (define bx 32.5) (define by 32.5) (define nx 62.5) (define ny 32.5)
  (define mps (mk-min-patches bx by 43900))
  ;; T4a: Even WITH 1 living Raven hovering 10t away, 0 Missile Turrets + DarkShrine known + OC@70E ->
  ;;      HARD-RESERVES 50E (NO MULE at 70E!) and allows MULE at 105E!
  (define rt-4a (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define t4a-units
    (append (mk-workers 20 bx by 43100 'scv)
            (list (mk-u 43150 'raven 32.5 22.5 #:hp 140.0 #:flying #t))))
  (define (mk-t4a-bldgs oc-e #:with-turret? [tur? #f])
    (append (list (hash-set (mk-u 43001 'orbital-command bx by #:hp 1500.0 #:order-count 1) 'energy oc-e)
                  (mk-u 43002 'barracks 38.0 34.0 #:hp 1000.0 #:order-count 1)
                  (mk-u 43003 'engineering-bay 36.0 38.0 #:hp 850.0 #:order-count 1))
            (if tur? (list (mk-u 43004 'missile-turret 30.0 34.0 #:hp 250.0)) '())))
  (define acts-4a-70
    (step-layer2-economy!
     rt-4a (mk-live-obs #:race 'Terran #:enemy-race 'Protoss #:frame 6000
                        #:minerals 200 #:gas 50 #:supply-used 28 #:supply-cap 47 #:army-supply 4
                        #:mineral-harvesters 18 #:vespene-harvesters 2
                        #:ally-units t4a-units #:ally-buildings (mk-t4a-bldgs 70.0 #:with-turret? #f)
                        #:enemy-units '()
                        #:enemy-buildings (list (mk-u 43290 'dark-shrine 132.0 132.0 #:hp 500.0 #:shield 500.0))
                        #:mineral-patches mps)))
  (define acts-4a-105
    (step-layer2-economy!
     rt-4a (mk-live-obs #:race 'Terran #:enemy-race 'Protoss #:frame 6060
                        #:minerals 200 #:gas 50 #:supply-used 28 #:supply-cap 47 #:army-supply 4
                        #:mineral-harvesters 18 #:vespene-harvesters 2
                        #:ally-units t4a-units #:ally-buildings (mk-t4a-bldgs 105.0 #:with-turret? #f)
                        #:enemy-units '()
                        #:enemy-buildings (list (mk-u 43290 'dark-shrine 132.0 132.0 #:hp 500.0 #:shield 500.0))
                        #:mineral-patches mps)))
  (define rt-4a-tur (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define acts-4a-tur
    (step-layer2-economy!
     rt-4a-tur (mk-live-obs #:race 'Terran #:enemy-race 'Protoss #:frame 6000
                            #:minerals 200 #:gas 50 #:supply-used 28 #:supply-cap 47 #:army-supply 4
                            #:mineral-harvesters 18 #:vespene-harvesters 2
                            #:ally-units t4a-units #:ally-buildings (mk-t4a-bldgs 70.0 #:with-turret? #t)
                            #:enemy-units '()
                            #:enemy-buildings (list (mk-u 43290 'dark-shrine 132.0 132.0 #:hp 500.0 #:shield 500.0))
                            #:mineral-patches mps)))
  (check-test "T4a-oc-hard-reserves-50e-until-turret-covers-th-even-with-living-raven"
              (and (not (has-spell? acts-4a-70 'calldown-mule))
                   (has-spell? acts-4a-105 'calldown-mule)
                   (has-spell? acts-4a-tur 'calldown-mule))
              (format "mule70?=~a mule105?=~a muleTur?=~a"
                      (has-spell? acts-4a-70 'calldown-mule)
                      (has-spell? acts-4a-105 'calldown-mule)
                      (has-spell? acts-4a-tur 'calldown-mule)))

  ;; T4b: SCV near Main TH taking unseen damage (`under-attack = #t`, 0 visible enemies) ->
  ;;      OC@65E immediately casts `scanner-sweep` right on the damaged SCV!
  (define rt-4b (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define damaged-scvs
    (cons (mk-u 43199 'scv 29.0 34.0 #:hp 5.0 #:max-hp 45.0 #:under-attack #t)
          (mk-workers 18 bx by 43100 'scv)))
  (define acts-4b
    (step-layer2-economy!
     rt-4b (mk-live-obs #:race 'Terran #:enemy-race 'Protoss #:frame 6100
                        #:minerals 180 #:gas 50 #:supply-used 24 #:supply-cap 39 #:army-supply 2
                        #:mineral-harvesters 18 #:vespene-harvesters 1
                        #:ally-units damaged-scvs #:ally-buildings (mk-t4a-bldgs 65.0 #:with-turret? #f)
                        #:enemy-units '()
                        #:enemy-buildings (list (mk-u 43291 'nexus 136.0 136.0 #:hp 1000.0 #:shield 1000.0))
                        #:mineral-patches mps)))
  (define scanned-scv?
    (ormap (lambda (a)
             (and (pair? a) (eq? (car a) 'cast-spell) (= (second a) 43001) (eq? (third a) 'scanner-sweep)))
           acts-4b))
  (check-test "T4b-oc-casts-scanner-sweep-on-unseen-worker-damage-near-th"
              scanned-scv?
              (format "scanned?=~a acts=~a" scanned-scv? acts-4b))

  ;; T4c: Against enemy Lurkers/LurkerDen, Terran with Starport-TechLab & 1 Raven trains Raven #2!
  (define rt-4c (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define t4c-bldgs
    (list (mk-u 43401 'orbital-command bx by #:hp 1500.0 #:order-count 1)
          (mk-u 43402 'orbital-command nx ny #:hp 1500.0 #:order-count 1)
          (hash-set (mk-u 43403 'barracks 40.0 32.0 #:hp 1000.0 #:order-count 1) 'addon 'barracks-techlab)
          (mk-u 43404 'barracks-techlab 42.5 32.0 #:hp 400.0)
          (hash-set (mk-u 43405 'factory 40.0 36.0 #:hp 1250.0 #:order-count 1) 'addon 'factory-techlab)
          (mk-u 43406 'factory-techlab 42.5 36.0 #:hp 400.0)
          (hash-set (mk-u 43407 'starport 38.0 40.0 #:hp 1300.0 #:order-count 0) 'addon 'starport-techlab)
          (mk-u 43408 'starport-techlab 40.5 40.0 #:hp 400.0)
          (mk-u 43409 'engineering-bay 30.0 38.0 #:hp 850.0 #:order-count 1)
          (mk-u 43410 'missile-turret 30.0 34.0 #:hp 250.0)
          (mk-u 43411 'missile-turret 60.0 34.0 #:hp 250.0)
          (mk-u 43412 'refinery 30.0 36.0 #:hp 500.0)
          (mk-u 43413 'refinery 35.0 29.0 #:hp 500.0)))
  (define t4c-units
    (append (mk-workers 40 bx by 43500 'scv)
            (for/list ([i (in-range 16)]) (mk-u (+ 43550 i) 'marine 56.0 (+ 30.0 (* 0.3 i)) #:hp 45.0))
            (list (mk-u 43590 'raven 54.0 32.5 #:hp 140.0 #:flying #t))))
  (define acts-4c
    (step-layer2-economy!
     rt-4c (mk-live-obs #:race 'Terran #:enemy-race 'Zerg #:frame 13200
                        #:minerals 450 #:gas 300 #:supply-used 72 #:supply-cap 130 #:army-supply 30
                        #:ally-units t4c-units #:ally-buildings t4c-bldgs
                        #:enemy-units (list (mk-u 43600 'lurker-burrowed 90.0 80.0 #:hp 200.0))
                        #:enemy-buildings (list (mk-u 43690 'hatchery 136.0 136.0 #:hp 1500.0)
                                                (mk-u 43691 'lurker-den 130.0 130.0 #:hp 850.0))
                        #:mineral-patches mps
                        #:extra (hasheq 'researched-upgrades '(stimpack combat-shield)))))
  (check-test "T4c-terran-vs-lurkers-trains-2nd-raven-from-starport-techlab"
              (has-train? acts-4c 'raven)
              (format "raven?=~a acts=~a" (has-train? acts-4c 'raven) acts-4c))

  ;; T4d: Against LurkerDen on 2 bases with 1 Starport-Reactor (0 TechLab) -> builds 2nd Starport for Raven TechLab!
  (define rt-4d (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define t4d-bldgs
    (append (filter (lambda (b) (not (memv (hash-ref b 'id 0) '(43407 43408)))) t4c-bldgs)
            (list (hash-set (mk-u 43420 'starport 38.0 40.0 #:hp 1300.0 #:order-count 2) 'addon 'starport-reactor)
                  (mk-u 43421 'starport-reactor 40.5 40.0 #:hp 400.0))))
  (define acts-4d
    (step-layer2-economy!
     rt-4d (mk-live-obs #:race 'Terran #:enemy-race 'Zerg #:frame 13200
                        #:minerals 620 #:gas 300 #:supply-used 72 #:supply-cap 130 #:army-supply 30
                        #:ally-units (filter (lambda (u) (not (= (hash-ref u 'id 0) 43590))) t4c-units)
                        #:ally-buildings t4d-bldgs
                        #:enemy-units (list (mk-u 43600 'lurker-burrowed 90.0 80.0 #:hp 200.0))
                        #:enemy-buildings (list (mk-u 43690 'hatchery 136.0 136.0 #:hp 1500.0)
                                                (mk-u 43691 'lurker-den 130.0 130.0 #:hp 850.0))
                        #:mineral-patches mps
                        #:extra (hasheq 'researched-upgrades '(stimpack combat-shield)))))
  (check-test "T4d-terran-vs-lurkers-with-only-sp-reactor-builds-2nd-starport-for-raven-tl"
              (has-build? acts-4d 'starport)
              (format "starport?=~a acts=~a" (has-build? acts-4d 'starport) acts-4d)))

(printf "=== Loop 94D Lane 1 Runtime Summary: ~a/~a passed, ~a failed ===\n"
        pass-count (+ pass-count fail-count) fail-count)
(when (> fail-count 0) (exit 1))
