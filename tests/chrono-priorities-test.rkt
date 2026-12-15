#lang racket/base
(require rackunit
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt")

;; Exercise the real fairplay commands with both a Probe and a competing order.
(define (chrono-target frame gateway-order #:chrono? [boosted? #f]
                       #:gate-progress [gate-progress 1.0] #:lings [lings 0]
                       #:expanding? [expanding? #f] #:gate-power? [gate-power? #t]
                       #:placement [placement 'main] #:pylon-progress [pylon-progress 1.0]
                       #:trace [trace #f]
                       #:walking? [walking? #f]
                       #:enemy-expanded? [enemy-expanded? #f] #:runtime [runtime #f]
                       #:twilight [tech 0] #:energy [energy 55.0]
                       #:ranged? [ranged? #f] #:race [enemy 'Terran]
                       #:robo [robo 0] #:live? [live? #f] #:progress [progress 1.0] #:threat? [threat? #f]
                       #:stargate [air 0] #:powered? [powered? #t] #:profile [profile #f] #:reverse? [reverse? #f] #:core? [core? #t])
  (define rt
    (cond
      [runtime runtime]
      [profile
        (make-live-bot-runtime #:race 'Protoss #:cheese-mode? #t #:cheese-profile profile)]
      [else (make-live-bot-runtime #:race 'Protoss)]))
  (define (building id type order #:buff [buff #f])
    (hash 'id id 'type type 'build-progress 1.0 'x (+ 40.0 (- id 200)) 'y 40.0
          'order-count (if (zero? order) 0 1) 'order-ability-id order
          'buffs (if buff '(281) '()) 'energy (if (eq? type 'nexus) energy 0.0)))
  (define (forward id type)
    (hash-set* (building id type 0) 'x 115.0 'y 112.0))
  (define-values (px py gx gy)
    (case placement
      [(wall) (values 74.0 49.0 76.0 46.0)]
      [(isolated) (values 41.0 40.0 76.0 46.0)]
      [else (values 41.0 40.0 42.0 40.0)]))
  (define bases
    (append (list (building 200 'nexus 1006)
                  (hash-set* (building 201 'pylon 0) 'x px 'y py 'build-progress pylon-progress)
                  (hash-set* (building 202 'gateway gateway-order #:buff boosted?) 'x gx 'y gy
                             'in-transit? walking?
                             'build-progress gate-progress 'powered? gate-power?)
                  (building 203 'assimilator 0))
            (if expanding?
                (list (hash-set* (building 211 'nexus 0) 'x 68.0 'build-progress 0.2))
                '())
            (case profile
              [(pvp-proxy-robo-immortal)
               (list (forward 206 'pylon)
                     (hash-set* (building 207 'robotics-facility robo) 'x 115.0 'y 112.0
                                'build-progress progress 'powered? powered?))]
              [(pvt-proxy-stargate-voidray)
               (list (forward 206 'pylon)
                     (hash-set* (building 207 'stargate air) 'x 115.0 'y 112.0 'powered? powered?))]
              [(pvt-proxy-4gate-zealot-stalker)
               (list (forward 206 'pylon) (forward 207 'gateway))]
              [(pvp-cannon-rush)
               (list (forward 206 'pylon) (forward 207 'photon-cannon) (building 208 'forge 0))]
              [else '()])
            (if core? (list (building 204 'cybernetics-core 0)) '())
            (if (positive? tech) (list (building 205 'twilight-council tech)) '())))
  (define army
    (if (or live? ranged?) (list (hash 'id 301 'type (if live? 'immortal 'adept) 'x 42.0 'y 38.0 'hp 70.0 'shield 70.0)) '()))
  (define workers
    (for/list ([id (in-range 100 121)])
      (hash 'id id 'type 'probe 'x 36.0 'y 40.0 'hp 20.0 'shield 20.0 'order-ability-id 3666)))
  (define (commands f)
    (define obs
      (hash 'frame f 'race 'Protoss 'enemy-race enemy 'enable-opponent-world-model (and runtime #t)
            'base-x 40.0 'base-y 40.0 'enemy-x 140.0 'enemy-y 140.0
            'natural-x 68.0 'natural-y 40.0 'minerals 20 'gas 50
            'supply-used 24 'supply-cap 31 'ally-units (append workers army)
            'enemy-buildings (if enemy-expanded?
                                 (list (hash-set* (building 601 'hatchery 0) 'x 140.0 'y 140.0)
                                       (hash-set* (building 602 'hatchery 0) 'x 116.0 'y 140.0))
                                 '())
            'ally-buildings (if reverse? (reverse bases) bases) 'enemy-units
            (if threat? (list (hash 'id 500 'type 'stalker 'x 41.0 'y 38.0 'hp 80 'shield 80))
                (for/list ([i (in-range lings)])
                  (hash 'id (+ 501 i) 'type 'zergling 'x (+ 108.0 i) 'y 95.0 'hp 35)))))
    (define result (step-live-bot-runtime! rt obs #:skip-sexp-roundtrip? (and trace #t)))
    (when trace (set-box! trace (hash-ref (hash-ref result 'telemetry) 'chrono-plan)))
    (fairplay-step-result-wire-unit-commands (hash-ref result 'fairplay-step-result)))
  (for*/first ([f (in-range frame (+ frame 48) 4)]
               [cmd (in-list (commands f))]
               #:when (= 3755 (fairplay-unit-cmd-ability-id cmd)))
    (fairplay-unit-cmd-target-unit-tag cmd)))

(test-case "React to early Lings even if the scout loses sight before the Gateway completes"
  (define rt (make-live-bot-runtime #:race 'Protoss))
  (define (cast frame progress lings order)
    (chrono-target frame order #:gate-progress progress #:lings lings #:runtime rt
                   #:race 'Zerg #:core? #f))
  (check-false (cast 1424 0.35 0 0))
  (check-false (cast 1792 0.71 4 0))
  (check-false (cast 2096 1.0 0 0))
  (check-equal? (cast 2160 1.0 0 916) 202))

(test-case "A warping Gateway can have local Pylon coverage before it reports power"
  (define trace (box #f))
  (define (cast #:placement [placement 'wall] #:pylon-progress [pp 1.0] #:walking? [walking? #f]
                #:progress [gp 0.35] #:energy [energy 50] #:enemy [enemy 'Zerg]
                #:reverse? [rev? #f] #:runtime [rt #f])
    (chrono-target 1424 0 #:race enemy #:core? #f #:energy energy
                   #:gate-progress gp #:gate-power? #f #:placement placement #:trace trace
                   #:pylon-progress pp #:walking? walking? #:reverse? rev? #:runtime rt))
  (check-equal? (cast #:placement 'isolated) 200)
  (check-equal? (cast #:pylon-progress 0.8) 200)
  (check-equal? (cast #:progress 0.0) 200)
  (check-equal? (cast #:walking? #t) 200)
  (check-equal? (cast #:energy 100) 200)
  (check-equal? (cast #:enemy 'Terran) 200)
  (check-equal? (cast #:progress 1.0) 200)
  (check-false (cast #:reverse? #t))
  (define rt (make-live-bot-runtime #:race 'Protoss))
  (check-false (cast #:runtime rt))
  (check-equal? (unbox trace) '(unscouted warping-covered probe reserve-gateway))
  (check-false (chrono-target 1792 0 #:race 'Zerg #:core? #f #:gate-progress 0.70
                              #:placement 'wall #:gate-power? #f #:lings 4 #:runtime rt))
  (check-equal? (chrono-target 2160 916 #:race 'Zerg #:core? #f #:placement 'wall #:runtime rt #:trace trace) 202)
  (check-equal? (unbox trace) '(early-pool ready zealot gateway))
  ;; A completed unpowered Gateway cannot receive a cast, even beside a Pylon.
  (check-equal? (chrono-target 2160 916 #:race 'Zerg #:core? #f #:placement 'wall
                               #:gate-power? #f #:lings 4) 200))

(test-case "PvZ keeps one boost through the first Gateway until the rush is resolved"
  (define (opening progress #:energy [energy 55.0] #:expanding? [expanding? #f]
                   #:lings [lings 0] #:power? [power? #t])
    (chrono-target 1424 0 #:race 'Zerg #:core? #f #:energy energy
                   #:gate-progress progress #:expanding? expanding?
                   #:lings lings #:gate-power? power? #:placement (if power? 'main 'isolated)))
  (check-equal? (opening 0.0) 200)
  (check-false (opening 0.35))
  (check-equal? (opening 0.35 #:energy 100.0) 200)
  (check-equal? (opening 0.35 #:expanding? #t) 200)
  (check-equal? (chrono-target 1424 0 #:race 'Zerg #:core? #f #:gate-progress 0.35
                               #:enemy-expanded? #t) 200)
  (check-equal? (opening 0.35 #:power? #f) 200)
  (check-equal? (opening 1.0) 200)
  (check-false (chrono-target 2100 0 #:race 'Zerg #:core? #f #:lings 4))
  (for ([rev? '(#t #f)])
    (check-equal? (chrono-target 2160 916 #:race 'Zerg #:core? #f #:lings 4
                                 #:reverse? rev?) 202))
  (check-equal? (chrono-target 2160 916 #:race 'Zerg #:core? #f #:lings 4 #:chrono? #t) 200)
  (check-equal? (chrono-target 2160 0 #:race 'Zerg #:lings 4 #:ranged? #t) 200))

(test-case "PvT reserves the next cast for an imminent ranged defender"
  (check-false (chrono-target 2850 0))
  (for* ([order '(922 917)] [rev? '(#f #t)])
    (check-equal? (chrono-target 3210 order #:reverse? rev?) 202))
  (check-equal? (chrono-target 3210 917 #:chrono? #t) 200)
  (check-equal? (chrono-target 3210 0 #:ranged? #t) 200)
  (check-equal? (chrono-target 3210 0 #:core? #f) 200)
  (check-equal? (chrono-target 3210 0 #:energy 100.0) 200)
  (check-equal? (chrono-target 1450 0) 200)
  (check-equal? (chrono-target 3500 0) 200))

(test-case "Use the active playbook's unit and upgrade order, preserving energy limits"
  (check-equal? (chrono-target 4550 0 #:twilight 1593) 205)
  (check-equal? (chrono-target 4550 917 #:twilight 1593) 205)
  (check-equal? (chrono-target 3210 917 #:race 'Protoss) 202)
  (check-equal? (chrono-target 3210 0 #:race 'Zerg) 200)
  (check-equal? (chrono-target 3210 916 #:profile 'pvt-proxy-4gate-zealot-stalker) 202)
  (check-equal? (chrono-target 3210 917 #:profile 'pvp-cannon-rush #:race 'Protoss
                               #:reverse? #t) 200)
  (check-false (chrono-target 3210 922 #:energy 49.0)))

(test-case "Save the last boost for the first Void Ray at a powered proxy Stargate"
  (define profile 'pvt-proxy-stargate-voidray)
  (check-false (chrono-target 4300 917 #:profile profile))
  (check-equal? (chrono-target 4300 917 #:profile profile #:energy 100.0) 202)
  (check-equal? (chrono-target 4300 917 #:profile profile #:powered? #f) 202)
  (for ([rev? '(#f #t)])
    (check-equal? (chrono-target 4624 917 #:profile profile #:stargate 950 #:reverse? rev?) 207)))

(test-case "Protect one cast for the first Immortal while the powered Robotics Facility finishes"
  (define profile 'pvp-proxy-robo-immortal)
  (define (cast #:live? [live? #f] #:energy [energy 55.0] #:progress [progress 1.0] #:order [order 0]
                #:power? [power? #t] #:threat? [threat? #f] #:reverse? [rev? #f])
    (chrono-target 4300 917 #:profile profile #:race 'Protoss #:robo order #:live? live?
                   #:progress progress #:energy energy #:powered? power?
                   #:threat? threat? #:reverse? rev?))
  (check-equal? (cast #:progress 0.0) 202)
  (check-equal? (cast #:live? #t) 202)
  (check-equal? (cast #:power? #f #:order 979) 202)
  (check-false (cast #:progress 0.8))
  (check-false (cast))
  (check-equal? (cast #:energy 100.0) 202)
  (check-equal? (cast #:power? #f) 202)
  (check-equal? (cast #:threat? #t) 202)
  (for ([rev? '(#f #t)])
    (check-equal? (cast #:order 979 #:reverse? rev?) 207)))
