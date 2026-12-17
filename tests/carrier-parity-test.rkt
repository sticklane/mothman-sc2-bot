#lang racket/base

(require rackunit racket/list
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/tactics/squad-micro.rkt"
         "../lib/perception/frame-perception.rkt")

(define (wing type start n x)
  (for/list ([i (in-range n)])
    (hash 'id (+ start i) 'type type 'hp 100 'max-hp 100 'flying #t
          'x x 'y (+ 94.0 (* (modulo i 4) 0.8)))))

(define (withdraw? n fighters #:hulls [hulls 3] #:escorts [escorts 0]
                   #:cannon? [cannon? #f] #:reverse? [reverse? #f])
  (define air
    (append (wing 'carrier 32 hulls 84.0) (wing 'void-ray 48 escorts 82.0)
            (wing 'interceptor 64 fighters 76.0)))
  (define structures
    (if cannon?
        (list (hash 'id 200 'type 'photon-cannon 'x 81.0 'y 95.0
                    'hp 150 'max-hp 150 'build-progress 1.0))
        '()))
  (define fp
    (build-frame-perception 369 (wing 'viking-fighter 1 n 75.0) '()
                            (if reverse? (reverse air) air) structures #:race 'Terran))
  (define entries (fp-grid-query-radius (frame-perception-enemy-all-grid fp) 75.0 95.0 14.0))
  (define ship (findf (lambda (e) (= 32 (fp-entry-tag e))) entries))
  (and (if cannon?
           (viking-cannon-phoenix-standoff-pt fp 75.0 95.0 entries)
           (viking-tempest-cannon-standoff-pt fp 75.0 95.0 ship 'commit))
       #t))

(module+ test
  (test-case "Launching a Carrier's own weapons does not add another fleet"
    (for* ([i '(0 4 8 16 24)] [rev '(#t #f)])
      (check-false (withdraw? 10 i #:reverse? rev))))
  (test-case "Excess fighters, escorts and superior numbers still matter"
    (check-true (withdraw? 10 32))
    (check-true (withdraw? 10 24 #:escorts 1))
    (check-true (withdraw? 10 24 #:hulls 4))
    (check-true (withdraw? 8 24)))
  (test-case "The same valuation applies when flying into Cannon range"
    (check-false (withdraw? 10 0 #:cannon? #t))
    (check-false (withdraw? 10 24 #:cannon? #t))
    (check-true (withdraw? 8 24 #:cannon? #t))))

;; Reconstruct the first casualty in an open fight. Feed issued orders
;; back to the runtime. The next observation reveals the launched fighters.
(define (after-contact fighters #:ships [ships 3] #:losses [losses 1] #:reverse? [rev? #f])
  (define rt (make-live-bot-runtime #:race 'Zerg #:skip-build-order? #t))
  (set-rt-skip-build-order?! rt #t)
  (define orders (make-hasheqv))
  (define (unit id type x y hp [sh 0])
    (define c (hash-ref orders id #f))
    (hash 'id id 'type type 'x x 'y y 'hp hp 'max-hp hp 'shield sh 'max-shield sh
          'build-progress 1.0 'energy (if (eq? type 'infestor) 120.0 0.0)
          'flying (and (memq type '(carrier tempest interceptor)) #t)
          'order-ability-id (if c (fairplay-unit-cmd-ability-id c) 0)
          'order-target-id (if c (fairplay-unit-cmd-target-unit-tag c) 0)
          'order-target-x (if c (fairplay-unit-cmd-target-x c) 0.0)
          'order-target-y (if c (fairplay-unit-cmd-target-y c) 0.0)))
  (for ([frame '(128 132 136)])
    (define hit? (= frame 136))
    (define air
      (append
       (for/list ([i (in-range (if hit? ships 3))])
         (unit (+ 200 i) 'carrier (+ 85.8 (* 2.5 (quotient i 2))) (- 87.0 (* 3 (modulo i 2))) 300 150))
       (list (unit 220 'tempest 86.5 89.0 200 100) (unit 221 'tempest 88.5 89.0 200 100))
       (for/list ([i (in-range (if hit? fighters 0))])
         (unit (+ 300 i) 'interceptor (+ 79.0 (* 0.6 (quotient i 5))) (+ 85.0 (modulo i 5)) 40 40))))
    (define obs
      (hash 'base-x 33.5 'base-y 138.5 'natural-x 31.5 'natural-y 113.5
            'enemy-x 142.5 'enemy-y 33.5 'frame frame 'race 'Zerg 'enemy-race 'Protoss
            'minerals 0 'gas 0 'supply-cap 200 'supply-used 34
            'researched-upgrades '(grooved-spines muscular-augments)
            'ally-buildings (list (unit 10 'hatchery 33.5 138.5 1500))
            'ally-units
            (append
             (for/list ([i (in-naturals)]
                        [x '(77 76 76 76 75 74 74 74 74 73 73 73 72 76)]
                        [y '(88 86 89 85 88 88 86 89 85 88 89 86 88 90)]
                        #:unless (and hit? (< i losses)))
               (unit (+ 100 i) 'hydralisk (+ x (if hit? 0.7 0.0)) (+ y 0.0) 90))
             (for/list ([i (in-range 3)]) (unit (+ 140 i) 'infestor 71.0 (+ 85.0 (* 2 i)) 90)))
            'enemy-units (if rev? (reverse air) air)))
    (define step (step-live-bot-runtime! rt obs #:skip-sexp-roundtrip? #t))
    (define cmds (fairplay-step-result-wire-unit-commands (hash-ref step 'fairplay-step-result)))
    (when hit? (hash-clear! orders))
    (for* ([c cmds] [tag (fairplay-unit-cmd-unit-tags c)])
      (hash-set! orders tag c)))
  (for/list ([tag (in-range (+ 100 losses) 114)])
    (define c (hash-ref orders tag #f))
    (and c (if (= (fairplay-unit-cmd-ability-id c) 16)
               (and (< (fairplay-unit-cmd-target-x c) 72.0) 'withdraw)
               (and (= (fairplay-unit-cmd-ability-id c) 23)
                    (<= 200 (fairplay-unit-cmd-target-unit-tag c) 202)
                    'attack-carrier)))))

(module+ test
  (test-case "The remaining Hydralisks focus a Carrier after the first loss"
    (for* ([n '(0 14 15 24)] [rev? '(#t #f)])
      (check-equal? (after-contact n #:reverse? rev?) (make-list 13 'attack-carrier))))
  (test-case "Reinforcements, fighters beyond visible capacity and heavy losses still force retreat"
    (check-equal? (after-contact 15 #:ships 4) (make-list 13 'withdraw))
    (check-equal? (after-contact 40) (make-list 13 'withdraw))
    (check-equal? (after-contact 15 #:losses 4) (make-list 10 'withdraw))))
