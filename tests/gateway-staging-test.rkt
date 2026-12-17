#lang racket/base

(require rackunit
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/macro/proxy-dispatch.rkt"
         (only-in "../lib/opponent-world-model.rkt" step-opponent-world-model!)
         (only-in "../lib/sc2-placement.rkt" gateway-proxy-site))

(define home '(80.5 . 30.5))
(define natural '(80.5 . 50.5))
(define enemy '(80.5 . 170.5))
(define expansion '(80.5 . 150.5))
(define (open x y) 1)
(define flat (hasheq 'width 160 'height 200 'pathing-ref open 'placement-ref open
                     'height-ref (lambda (x y) 128) 'visibility-ref (lambda (x y) 2)))
(define (ours x y) (if (< x 80) 90.0 115.0))
(define (theirs x y) (if (< x 80) 100.0 50.0))
(define buildings '(pylon gateway gateway gateway pylon gateway))

(test-case "Both legs matter and a disconnected site cannot win on distance"
  (define a '(45.5 . 110.5))
  (define b '(115.5 . 145.5))
  (define (pick worker army)
    (define (field cost)
      (lambda (x y) (and (member (cons x y) (list a b)) (cost x y))))
    (gateway-proxy-site (list a b) home natural enemy expansion flat '()
                        (field worker) (field army)))
  (check-equal? (pick ours theirs) b)
  ;; A marginal gain can disappear when the actual Gateway is placed.
  (check-equal? (pick ours (lambda (x y) (if (< x 80) 75.0 50.0))) a)
  (check-equal? (pick ours (lambda (x y) (if (< x 80) 55.0 50.0))) a)
  (check-equal? (pick (lambda (x y) (and (< x 80) 90.0)) theirs) a)
  (check-equal? (pick ours (lambda (x y) (and (< x 80) 100.0))) a))

(test-case "Gateway staging updates only before the builder leaves"
  (define (stage state army)
    (prepare-proxy-staging! state 'off-path-mid buildings
                            (hash 'map-grids flat 'our-ground-bfs ours 'enemy-ground-bfs army)
                            home natural enemy expansion)
    (hash-ref state 'proxy-xy))
  (define state (make-hasheq))
  (define first (stage state theirs))
  (check-true (> (car first) 80))
  (record-proxy-builder! state 501)
  (define (reversed x y) (theirs (- 161.0 x) y))
  (check-equal? (stage state reversed) first)
  (check-true (< (car (stage (make-hasheq) reversed)) 80)))

(test-case "The designated Probe goes forward and powers the first two Gateways"
  (define rt (make-live-bot-runtime #:race 'Protoss #:cheese-mode? #t
                                     #:cheese-profile 'pvt-proxy-4gate-zealot-stalker))
  (define (at id type pt)
    (hash 'id id 'type type 'x (car pt) 'y (cdr pt) 'build-progress 1.0 'hp 40))
  (define (tick frame supply bank structures)
    (define tags (hash-ref (rt-cheese-state rt) 'proxy-worker-tags '()))
    (define obs
      (hash 'frame frame 'race 'Protoss 'enemy-race 'Terran 'opponent-requested-race 'Terran
            'minerals bank 'gas 0 'supply-used supply 'supply-cap (if (pair? structures) 23 15)
            'map-grids flat 'our-ground-bfs ours 'enemy-ground-bfs theirs
            'base-x (car home) 'base-y (cdr home) 'natural-x (car natural) 'natural-y (cdr natural)
            'enemy-x (car enemy) 'enemy-y (cdr enemy) 'enemy-natural-x (car expansion) 'enemy-natural-y (cdr expansion)
            'ally-buildings (cons (at 401 'nexus home) structures)
            'ally-units (for/list ([id (in-range 500 (+ 500 supply))])
                          (define away? (memv id tags))
                          (hash-set (at id 'probe (if away? (rt-cheese-proxy-xy rt) home))
                                    'order-ability-id (if away? 16 3666)))))
    (define step (step-live-bot-runtime! rt obs #:skip-sexp-roundtrip? #t))
    (fairplay-step-result-wire-unit-commands (hash-ref step 'fairplay-step-result)))
  (define (issue start ability supply bank structures)
    (for*/first ([f (in-range start (+ start 40) 4)]
                 [c (in-list (tick f supply bank structures))]
                 #:when (= (fairplay-unit-cmd-ability-id c) ability)) c))
  (define (point c) (cons (fairplay-unit-cmd-target-x c) (fairplay-unit-cmd-target-y c)))
  (define sent (issue 0 16 12 0 '()))
  (check-not-false sent)
  (define pylon (issue 760 881 14 100 '()))
  (check-not-false pylon)
  (check-equal? (fairplay-unit-cmd-unit-tags pylon) (fairplay-unit-cmd-unit-tags sent))
  (check-true (> (cdr (point pylon)) 90))
  (define power (at 402 'pylon (point pylon)))
  (define first (issue 1200 883 15 150 (list power)))
  (check-not-false first)
  (define second (issue 1260 883 15 150 (list power (at 403 'gateway (point first)))))
  (check-not-false second)
  (check-not-equal? (point first) (point second))
  (for ([c (in-list (list first second))])
    (define dx (- (car (point pylon)) (car (point c))))
    (define dy (- (cdr (point pylon)) (cdr (point c))))
    (check-true (<= (+ (* dx dx) (* dy dy)) (* 6.5 6.5)))))

(define (proxy-opening threat [start 2016])
  (define rt (make-live-bot-runtime #:race 'Protoss #:cheese-mode? #t #:cheese-profile 'pvt-proxy-4gate-zealot-stalker))
  (define (at id type x y [progress 1.0])
    (hash 'id id 'type type 'x x 'y y 'build-progress progress 'hp 100 'max-hp 100))
  ;; Replay construction times. Supply the same observations regardless
  ;; of our orders so that we can compare the first production command.
  (define (structures f)
    (define (gate tag x y started)
      (at tag 'gateway x y (min 1.0 (/ (- f started) 1040.0))))
    (list* (at 401 'nexus 41 46) (at 402 'pylon 107 112) (at 403 'pylon 111 109)
          (gate 404 112 113 1176) (gate 405 109 111 1360) (gate 406 116 107 1787)
          (if (> f 2067) (list (gate 407 111 103 2067)) '())))
  (define probes
    (cons (at 501 'probe 139 134)
          (cons (at 502 'probe 109 110)
                (for/list ([id (in-range 503 517)]) (at id 'probe 43 45)))))
  (define trained? #f)
  (for ([f (in-range start (+ start 240) 4)] #:break (eq? (rt-cheese-phase rt) 'fallback))
    (define enemy-production
      (case threat
        [(proxy) (list (at 800 'barracks 50 47))]
        [(home) (list (at 800 'barracks 136 137))]
        [(three) (list (at 800 'barracks 136 137) (at 801 'barracks 136 141) (at 802 'barracks 132 141))]
        [else '()]))
    (define obs
      (hash 'enable-opponent-world-model #t 'frame f 'race 'Protoss 'enemy-race 'Terran 'opponent-requested-race 'Terran
            'minerals 150 'gas 0 'supply-used 16 'supply-cap 31
            'base-x 41.0 'base-y 46.0 'natural-x 68.0 'natural-y 42.0
            'enemy-x 141.0 'enemy-y 137.0 'enemy-natural-x 117.0 'enemy-natural-y 141.0
            'ally-buildings (structures f) 'ally-units probes
            'enemy-buildings (cons (at 700 'command-center 141 137) enemy-production)
            'enemy-units (if (eq? threat 'breach)
                             (list (at 900 'marauder 43 48) (at 901 'marauder 45 48)) '())))
    (when (and (eq? threat 'remembered) (= f start))
      (step-opponent-world-model!
       (rt-opponent-world-model rt)
       (hash-set* obs 'frame (- f 4) 'our-race 'Protoss
                  'enemy-buildings (list (hash-set (at 800 'barracks 62 78) 'is-proxy? #t)))))
    (define step (step-live-bot-runtime! rt obs #:skip-sexp-roundtrip? #t))
    (for ([c (in-list (fairplay-step-result-wire-unit-commands (hash-ref step 'fairplay-step-result)))])
      (when (and (= (fairplay-unit-cmd-ability-id c) 916)
                 (member 404 (fairplay-unit-cmd-unit-tags c)))
        (set! trained? #t))))
  (list (rt-cheese-phase rt) trained?))

(test-case "The first forward Gateway can train a Zealot even when the enemy main is empty"
  (check-equal? (proxy-opening 'empty) '(build #t))
  (check-equal? (proxy-opening 'home) '(build #t)))

(test-case "Direct evidence interrupts an opening even before the first Zealot"
  (for ([threat '(proxy remembered three breach)])
    (check-equal? (car (proxy-opening threat)) 'fallback (symbol->string threat))))

(test-case "An empty main still prompts defense once the proxy hit window closes"
  (check-equal? (car (proxy-opening 'empty 3700)) 'fallback))
