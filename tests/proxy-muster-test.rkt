#lang racket/base

(require rackunit racket/list
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt")

(define (record tag type x y hp [bp 1.0])
  (hash 'id tag 'type type 'x x 'y y 'hp hp 'max-hp hp 'build-progress bp))

(define (sample-muster threat)
  (define rt (make-live-bot-runtime #:race 'Protoss #:bot-name 'Mothman-PC
                                    #:cheese-mode? #t #:cheese-profile 'pvp-proxy-robo-immortal))
  (define probes
    (for/list ([i (in-range 22)])
      (hash-set (record (+ 500 i) 'probe 119.0 (+ 44.0 (* 0.4 i)) 20) 'order-ability-id 295)))
  (define orders '())
  (define start #f)
  (define stop (if threat 4820 5632))
  (for ([f (in-range 4704 stop 4)])
    ;; The lead wave reaches the Robo first. Six fighters are alive at
    ;; 4:00, but only three are forward and the Immortal is still training.
    (define forward? (>= f 5180))
    (define ready? (>= f 5460))
    (define army
      (append (for/list ([i (in-range (if forward? 6 3))])
                (define arrived? (and forward? (or (< i 3) (>= f 5560))))
                (record (+ 201 i) (if (< i 2) 'zealot 'stalker)
                        (+ (if arrived? 81.0 108.0) i) (if arrived? 137.0 56.0) 80))
              (if ready? (list (record 200 'immortal 83.0 140.0 200)) '())))
    (define obs
      (hash 'enable-opponent-world-model #t 'race 'Protoss 'enemy-race 'Protoss 'frame f
            'base-x 118.0 'base-y 48.0 'natural-x 95.0 'natural-y 50.0
            'enemy-x 95.0 'enemy-y 158.0 'enemy-natural-x 124.0 'enemy-natural-y 159.0
            'minerals 125 'gas 125 'supply-used (cond [ready? 38] [forward? 34] [else 28])
            'supply-cap 39 'army-count (length army)
            'ally-buildings
            (list (record 100 'nexus 118.0 48.0 1000)
                  (record 101 'pylon 113.0 47.0 200)
                  (record 102 'gateway 112.0 51.0 500)
                  (record 103 'gateway 115.0 55.0 500)
                  (record 104 'cybernetics-core 109.0 48.0 550)
                  (record 105 'pylon 80.0 144.0 200)
                  (hash-set (record 106 'robotics-facility
                                    (if (eq? threat 'local) 109.0 80.0)
                                    (if (eq? threat 'local) 43.0 140.0) 450)
                            'powered? (not (eq? threat 'offline)))
                  (record 109 'pylon 109.0 54.0 200)
                  (record 110 'assimilator 126.0 45.0 300)
                  (record 111 'assimilator 120.0 41.0 300))
            'ally-units (append probes army)
            'enemy-buildings (list (record 655 'nexus 95.0 158.0 1000))
            'enemy-units
            (case threat
              [(home) (for/list ([i (in-range 5)])
                        (record (+ 700 i) 'zealot (+ 112.0 i) 50.0 100))]
              [(producer) (list (record 700 'stalker 80.0 136.0 80))]
              [(route) (list (record 700 'stalker 99.0 93.0 80))]
              [else '()])))
    (define step (step-live-bot-runtime! rt obs #:skip-sexp-roundtrip? #t))
    (when (and (not start) (eq? (rt-cheese-phase rt) 'commit)) (set! start f))
    (define fair (hash-ref step 'fairplay-step-result))
    (for ([c (in-list (fairplay-step-result-wire-unit-commands fair))]
          #:when (ormap (lambda (t) (<= 200 t 206)) (fairplay-unit-cmd-unit-tags c)))
      (set! orders (cons (list f (fairplay-unit-cmd-unit-tags c) (fairplay-unit-cmd-ability-id c)
                               (fairplay-unit-cmd-target-x c) (fairplay-unit-cmd-target-y c))
                         orders))))
  (values start (reverse orders)))

(define (rally? order)
  (and (eqv? (third order) 16)
       (real? (fourth order)) (real? (fifth order))
       (<= 3.5 (sqrt (+ (expt (- (fourth order) 80) 2)
                        (expt (- (fifth order) 140) 2))) 5)))

(test-case "Proxy attack waits for the escort to reach the Immortal"
  (define-values (start orders) (sample-muster #f))
  (check-equal? start 5560)
  (define before (filter (lambda (o) (< (first o) 5560)) orders))
  ;; Viewport moves may advance a short step toward the minimap rally.
  (for ([o (in-list before)])
    (check-true (or (rally? o)
                    (and (< (first o) 5180) (= (third o) 16)
                         (< 80 (fourth o) 108) (< 56 (fifth o) 140)))))
  (for ([tag '(201 202 203 204 205 206)])
    (check-not-false (for/or ([o (in-list before)])
                       (and (rally? o) (< (first o) (if (<= tag 203) 5180 5560))
                            (member tag (second o))))))
  (check-true
   (for/or ([o (in-list orders)])
     (and (>= (first o) 5560) (= (third o) 23) (> (fifth o) 140)
          (equal? (sort (second o) <) '(200 201 202 203 204 205 206))))))

(test-case "A compromised rally or a home breach cancels the march"
  (for ([threat '(home producer offline route local)])
    (define-values (start orders) (sample-muster threat))
    (check-false start)
    (check-false (for/or ([o (in-list orders)]) (and (real? (fifth o)) (> (fifth o) 90)))
                 (symbol->string threat))
    (when (eq? threat 'home)
      (check-true (for/or ([o (in-list orders)]) (= (third o) 23))))))
