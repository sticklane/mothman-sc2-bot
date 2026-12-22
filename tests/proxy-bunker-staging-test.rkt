#lang racket/base
(require racket/list rackunit
         "../lib/bot-runtime.rkt"
         (only-in "../lib/fairplay/human-attention-controller.rkt"
                  attention-controller-bind-control-group! current-attention-observer)
         "../lib/fairplay/fairplay-types.rkt")

(define (record tag type x y hp [bp 1.0])
  (hash 'id tag 'type type 'x x 'y y 'hp hp 'max-hp hp 'build-progress bp))

;; The lead Marine is at the enemy expansion. Two new Marines spawn
;; before the Bunker finishes, with less than a full convoy available.
(define (sample threat #:contact [contact 2864] #:bunker? [bunker? #t] #:lifted? [lifted? #f]
                #:grouped? [grouped? #t])
  (define rax (if lifted? 'barracks-flying 'barracks))
  (define rt (make-live-bot-runtime #:race 'Terran #:bot-name 'Mothman-TC #:cheese-mode? #t #:cheese-profile 'tvz-proxy-2rax-bunker))
  (define workers (for/list ([i (in-range 17)])
                    (hash-set (record (+ 500 i) 'scv (if (>= i 15) 42.0 148.5)
                                      (if (>= i 15) 115.0 (+ 30.0 (* 0.4 i))) 45)
                              'order-ability-id (if (>= i 15) 324 295))))
  (define orders (make-hash))
  (for ([f (in-range 1960 (if grouped? 2900 2936) 4)])
    (define n (count (lambda (t) (>= f t)) '(2408 2796 2812)))
    (define (progress a b) (max 0.0 (min 1.0 (/ (- f a) (- b a)))))
    (define raiders
      (for/list ([i (in-range n)])
        (define close? (and (zero? i) (>= f 2620)))
        (record (+ i 200) 'marine (if close? 45.0 65.0)
                (if close? 111.0 (+ 96.0 (modulo i 2))) 45)))
    (define obs
      (hash 'race 'Terran 'enemy-race 'Zerg 'frame f
            'base-x 142.5 'base-y 33.5 'natural-x 144.5 'natural-y 58.5
            'enemy-x 33.5 'enemy-y 138.5 'enemy-natural-x 31.5 'enemy-natural-y 113.5
            'minerals 75 'gas 0 'supply-used (+ 17 n) 'supply-cap 31 'army-count n
            'ally-buildings
            (append (list (record 100 'command-center 142.5 33.5 1500)
                          (record 101 'supply-depot 136.0 47.0 400)
                          (record 102 rax 63.5 97.5 1000 (progress 968 2008))
                          (record 103 rax 63.5 102.5 1000 (progress 1288 2328)))
                    (if (and bunker? (> f 2490)) (list (record 104 'bunker 41.5 115.5 400 (progress 2490 3130))) '()))
            'ally-units (append workers raiders)
            'enemy-buildings
            (list (record 655 'hatchery 33.5 138.5 1500)
                  (record 656 'hatchery 31.5 113.5 1500 (progress 752 2352))
                  (record 657 'spawning-pool 39 132 1000))
            'enemy-units (if (or (< f contact) (eq? threat 'quiet)) '()
                             (for/list ([i (in-range 2)])
                               (record (+ 600 i) 'zergling (+ (case threat [(home) 142.0] [(route) 53.0] [else 31.0]) i)
                                       (case threat [(home) 36.0] [(route) 104.0] [else 110.5]) 35)))))
    ;; Exact first-beat checks model an existing selection. The separate
    ;; ungrouped runs below require a real camera visit before selection.
    (when (and grouped? (memv f '(2796 2812)))
      (attention-controller-bind-control-group!
       (rt-attention-controller rt) 0 (if (= f 2796) '(201) '(201 202)) #:append? #f))
    (define out (step-live-bot-runtime! #:free-camera? #f rt obs))
    (define cmds (fairplay-step-result-wire-unit-commands (hash-ref out 'fairplay-step-result)))
    (for* ([c (in-list cmds)] [tag (in-list (fairplay-unit-cmd-unit-tags c))]
           #:when (or (and (memv tag '(102 103)) (= (fairplay-unit-cmd-ability-id c) 3673))
                      (and (memv tag '(201 202)) (memv (fairplay-unit-cmd-ability-id c) '(16 23)))))
      (hash-set! orders (cons f tag) (fairplay-unit-cmd-target-x c))))
  orders)

;; The small off-camera convoy moves every 28 frames from its first
;; order at 2796. Check both Marines at the next beat and reject any
;; earlier wrong-way order. A home breach still requires immediate recall.
(define (check-convoy orders contact safe?)
  (define next-beat (+ 2796 (* 28 (ceiling (/ (- contact 2796) 28)))))
  (for ([tag '(201 202)])
    (check-true (hash-has-key? orders (cons next-beat tag)))
    (for ([(key x) (in-hash orders)]
          #:when (and (= tag (cdr key)) (<= contact (car key) next-beat)))
      (check-true (safe? x) (format "unexpected order at ~a to x=~a" key x)))))

(test-case "Forward Barracks and partial waves stay near an unfinished Bunker"
  (define orders (sample 'expansion))
  (check-false (for/or ([key (in-hash-keys orders)]) (memv (cdr key) '(102 103))))
  (check-true (< (hash-ref orders '(2796 . 201)) 55.0))
  (check-convoy orders 2864 (lambda (x) (< x 55.0))))

(test-case "An attack at home takes priority over the proxy"
  (check-true (> (hash-ref (sample 'home) '(2864 . 201)) 120.0)))

(test-case "A blocked approach prevents a partial wave walking into Zerglings"
  (for ([contact '(2864 2880)])
    (check-convoy (sample 'route #:contact contact) contact (lambda (x) (> x 60.0)))))

(test-case "Reinforcements wait at the proxy if the Bunker never starts"
  (define orders (sample 'quiet #:bunker? #f))
  (check-true (< 55.0 (hash-ref orders '(2796 . 201)) 80.0))
  (for ([(key x) (in-hash orders)] #:when (memv (cdr key) '(201 202)))
    (check-true (< 55.0 x 80.0) (format "unexpected order at ~a to x=~a" key x))))

(test-case "Lifted Barracks cannot anchor an isolated Marine"
  (check-true (> (hash-ref (sample 'expansion #:bunker? #f #:lifted? #t) '(2796 . 201)) 120.0)))

(test-case "A home breach recalls reinforcements waiting by the Barracks"
  (define orders (sample 'home #:bunker? #f))
  (check-true (< 55.0 (hash-ref orders '(2796 . 201)) 80.0))
  (check-true (> (hash-ref orders '(2864 . 201)) 120.0)))

(test-case "Fresh Marines need a camera visit and follow the latest order after selection"
  (for ([threat '(expansion home route route quiet expansion home)]
        [contact '(2864 2864 2864 2880 2864 2864 2864)]
        [bunker? '(#t #t #t #t #f #f #f)]
        [lifted? '(#f #f #f #f #f #t #f)])
    (define seen (make-hasheqv))
    (define (observe f x y ready? . details)
      (for ([tag '(201 202)] [born '(2796 2812)] [uy '(97.0 96.0)])
        (when (and ready? (>= f born) (in-fairplay-viewport? x y 65.0 uy))
          (hash-ref! seen tag f))))
    (define orders
      (parameterize ([current-attention-observer observe])
        (sample threat #:contact contact #:bunker? bunker? #:lifted? lifted? #:grouped? #f)))
    (for ([tag '(201 202)])
      (define delivered? #f)
      (for ([(key x) (in-hash orders)] #:when (= tag (cdr key)))
        (define f (car key))
        (check-true (<= (hash-ref seen tag +inf.0) f))
        (when (>= f contact)
          (case threat
            [(home) (check-true (> x 120.0))]
            [(route) (check-true (> x 60.0))]
            [(quiet) (check-true (< 55.0 x 80.0))]
            [(expansion) (check-true (if lifted? (> x 60.0) (< x 55.0)))])
          (when (or (not lifted?) (> x 120.0)) (set! delivered? #t))))
      (check-true delivered? (format "no response for ~a in ~a at ~a" tag threat contact)))))
