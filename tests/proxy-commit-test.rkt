#lang racket/base

(require rackunit racket/list
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt")

(define (record tag type x y hp [bp 1.0])
  (hash 'id tag 'type type 'x x 'y y 'hp hp 'max-hp hp 'build-progress bp))

(define (sample-launch threat [stop 5100])
  (define rt (make-live-bot-runtime #:race 'Protoss #:bot-name 'Mothman-PC
                                    #:cheese-mode? #t #:cheese-profile 'pvt-proxy-stargate-voidray))
  (define probes
    (for/list ([i (in-range 22)])
      (hash-set (record (+ 500 i) 'probe 31.0 (+ 134.0 (* 0.4 i)) 20) 'order-ability-id 295)))
  (define air (hash-set (record 200 'void-ray 124.0 51.0 150) 'flying #t))
  (define entered #f)
  (define exited #f)
  (define orders '())
  (define frames
    (if (eq? threat 'deadline)
        ;; Reveal the third facility just before the end of the hold.
        '(4504 4816 4928 5040 5044 5280 5284 5288 5292)
        (in-range 4812 stop 4)))
  (for ([f frames])
    (define army
      (append (for/list ([i (in-range 2)]) (record (+ 201 i) 'stalker (+ 121.0 i) 61.0 80))
              (list (record 220 'zealot 120.0 58.0 100))
              (if (and (eq? threat 'lost) (>= f 5080)) '() (list air))))
    ;; The two Barracks are followed by a Factory in the enemy main.
    ;; No invaders have been seen. The Terran natural remains unscouted.
    (define seen? (>= f (if (eq? threat 'deadline) 5284 5044)))
    (define obs
      (hash 'enable-opponent-world-model #t 'race 'Protoss 'enemy-race 'Terran 'frame f
            'base-x 33.5 'base-y 138.5 'natural-x 31.5 'natural-y 113.5
            'enemy-x 142.5 'enemy-y 33.5 'enemy-natural-x 144.5 'enemy-natural-y 58.5
            'minerals 125 'gas 125 'supply-used (if (member air army) 32 28)
            'supply-cap 39 'army-count (length army)
            'ally-buildings
            (list (record 100 'nexus 33.5 138.5 1000)
                  (record 101 'pylon 43.0 137.0 200)
                  (record 102 'gateway 42.0 131.0 500)
                  (record 103 'gateway 37.0 104.0 500 0.6)
                  (record 104 'cybernetics-core 48.0 138.0 550)
                  (record 105 'pylon 89.0 47.0 200)
                  (record 106 'stargate 90.0 41.0 450)
                  (record 107 'shield-battery 90.0 52.0 150)
                  (record 108 'shield-battery 93.0 44.0 150)
                  (record 109 'pylon 33.0 108.0 200)
                  (record 110 'assimilator 26.0 135.0 300)
                  (record 111 'assimilator 37.0 145.0 300))
            'ally-units (append probes army)
            'enemy-buildings
            (append (list (record 655 'orbital-command 142.5 33.5 1500)
                          (record 656 'barracks 133.0 47.0 1000)
                          (record 657 'refinery 135.0 33.0 500)
                          (record 658 'refinery 146.0 39.0 500))
                    (if (>= f 4928) (list (record 659 'barracks 131.0 35.0 700 0.5)) '())
                    (if (and seen? (not (eq? threat 'two)))
                        (list (record 660 'factory 124.0 38.0 1000)) '()))
            'enemy-units
            (if (and (>= f 5080) (memq threat '(home crossed there)))
                (for/list ([i (in-range 8)])
                  (record (+ 700 i) 'marine (+ i (case threat [(home) 35.0] [(there) 130.0] [else 62.0]))
                          (case threat [(home) 135.0] [(there) 30.0] [else 105.0]) 45))
                '())))
    (define step (step-live-bot-runtime! rt obs #:skip-sexp-roundtrip? #t))
    (when (and (not entered) (eq? (rt-cheese-phase rt) 'commit)) (set! entered f))
    (when (and (not exited) (memq (rt-cheese-phase rt) '(fallback follow-up))) (set! exited f))
    (for ([c (in-list (fairplay-step-result-wire-unit-commands (hash-ref step 'fairplay-step-result)))]
          #:when (and seen? (member 200 (fairplay-unit-cmd-unit-tags c))))
      (set! orders (cons (list f (fairplay-unit-cmd-ability-id c) (fairplay-unit-cmd-target-x c) (fairplay-unit-cmd-target-y c)) orders))))
  (values entered exited (rt-cheese-phase rt) (reverse orders)))

(test-case "Revealing another facility alone does not turn a live proxy attack around"
  (define-values (_start _exit _phase reference) (sample-launch 'two))
  (define-values (start exit phase orders) (sample-launch 'three))
  (check-equal? start 4812)
  (check-false exit)
  (check-equal? phase 'commit)
  (check-true (pair? orders))
  (check-equal? (first orders) (first reference)))

(test-case "A real threat or loss of the lead unit releases the commitment"
  (for ([threat '(home crossed there lost)])
    (define-values (start exit phase orders) (sample-launch threat))
    (check-equal? exit 5080 (symbol->string threat))
    (check-equal? phase 'fallback)))

(test-case "A production deficit can force defense again after the commitment expires"
  (define-values (start exit phase orders) (sample-launch 'deadline))
  (check-equal? start 4504)
  (check-true (and exit (<= 5288 exit 5292)))
  (check-equal? phase 'fallback))

(test-case "A successful attack can still move to its normal follow-up"
  (define-values (start exit phase orders) (sample-launch 'three 5500))
  (check-equal? phase 'follow-up)
  (check-equal? (- exit start) (* 30 112/5)))
