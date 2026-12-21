#lang racket/base

(require "../sc2-ground-distance.rkt")

(provide make-ground-detour)

;; Only terrain is shared between frames. Do not retain the perception
;; snapshot or the result of a threat check in this cache.
(define terrain-cache (make-weak-hasheq))
(define (tile x) (inexact->exact (floor x)))

;; Trace through the cells touched by a line between tile centers. At an
;; exact corner both cardinal neighbors must be open, as in the distance grid.
(define (clear-ray? free? x y tx ty)
  (define dx (abs (- tx x)))
  (define dy (abs (- ty y)))
  (define sx (if (> tx x) 1 -1))
  (define sy (if (> ty y) 1 -1))
  (let loop ([x x] [y y] [err (- dy dx)])
    (cond
      [(and (= x tx) (= y ty)) #t]
      [(positive? err)
       (and (free? x (+ y sy)) (loop x (+ y sy) (- err (* 2 dx))))]
      [(negative? err)
       (and (free? (+ x sx) y) (loop (+ x sx) y (+ err (* 2 dy))))]
      [else
       (and (free? x (+ y sy)) (free? (+ x sx) y) (free? (+ x sx) (+ y sy))
            (loop (+ x sx) (+ y sy) (+ err (* 2 (- dy dx)))))])))

;; The matching home distance field already records the connected terrain
;; after stamping minerals, gas and neutral blockers. Use it as the source
;; of walkability for partial distance sweeps from any other destination.
(define (make-terrain home)
  (define w (sc2-ground-bfs-width home))
  (define h (sc2-ground-bfs-height home))
  (define (index i j) (+ i (* j w)))
  (define walk (make-bytes (* w h)))
  (for* ([j (in-range h)] [i (in-range w)] #:when (rational? (home i j)))
    (bytes-set! walk (index i j) 1))
  (define (free? i j)
    (and (<= 0 i) (< i w) (<= 0 j) (< j h) (= 1 (bytes-ref walk (index i j)))))
  ;; Check only the first perimeter of the known footprint. Trying
  ;; successively larger rings could jump over an enclosing wall.
  (define (approach i j radius)
    (if (free? i j)
        (list (index i j))
        (for*/list ([x (in-range (- i radius) (+ i radius 1))]
                    [y (in-range (- j radius) (+ j radius 1))]
                    #:when (and (= radius (max (abs (- x i)) (abs (- y j)))) (free? x y)))
          (index x y))))
  (define fields (make-hasheqv))
  (define (field tx ty radius)
    (define k (+ (index tx ty) (* w h radius)))
    (hash-ref! fields k
      (lambda ()
        (define seeds (approach tx ty radius))
        (and (pair? seeds)
             (let-values ([(dist fill!) (make-distance-sweep w h walk seeds)])
               ;; Once the sweep settles a start, every downhill step is
               ;; settled too. Reuse only those bends, never a safety verdict.
               (define routes (make-hasheqv))
               (define (distance x y)
                 (fill! (index x y))
                 (dist x y))
               (define (route x y)
                 (hash-ref! routes (index x y)
                   (lambda ()
                     (when (>= (hash-count routes) 128) (hash-clear! routes))
                     (fill! (index x y))
                     (trace-turns dist x y (free? tx ty)))))
               (when (>= (hash-count fields) 32) (hash-clear! fields))
               (cons distance route))))))
  (define (next dist x y)
    (define d (dist x y))
    (for/or ([delta (in-list '((1 . 1) (1 . -1) (-1 . 1) (-1 . -1)
                               (1 . 0) (-1 . 0) (0 . 1) (0 . -1)))])
      (define nx (+ x (car delta)))
      (define ny (+ y (cdr delta)))
      (define diag? (and (not (= x nx)) (not (= y ny))))
      (and (or (not diag?) (and (free? nx y) (free? x ny)))
           (< (dist nx ny) d)
           (= (round (* 10 (- d (dist nx ny)))) (if diag? 14 10)) ; physics: distance in tenths
           delta)))
  (define (in-bounds? x y) (and (<= 0 x) (< x w) (<= 0 y) (< y h)))
  (define (center i j) (cons (+ i 0.5) (+ j 0.5)))
  (define (trace-turns dist x y open-end?)
    (let loop ([i x] [j y] [last #f] [turns '()])
      (define dir (next dist i j))
      (cond
        [(not dir)
         (if (zero? (dist i j))
             (reverse (if open-end? turns (cons (center i j) turns)))
             'unreachable)]
        [else
         (loop (+ i (car dir)) (+ j (cdr dir)) dir
               (if (and last (not (equal? dir last)))
                   (cons (center i j) turns)
                   turns))])))
  (lambda (sx sy dx dy hall? gas-end)
    (define x (tile sx))
    (define y (tile sy))
    (define tx (tile dx))
    (define ty (tile dy))
    ;; A direct gather can end on a mineral cell. It still has to
    ;; cross every intervening tile, including the edge of any pad.
    (define (open? i j) (or (and (= i tx) (= j ty)) (free? i j)))
    (define (radius i j endpoint)
      (cond [(eq? endpoint gas-end) 2] ; physics: blocked 3x3 geyser footprint
            [(and (not (free? i j)) (hall? i j)) 3] ; physics: 5x5 town hall
            [else 1])) ; physics: single tile or mineral
    (cond
      [(not (and (in-bounds? x y) (in-bounds? tx ty))) 'unreachable]
      [(and (free? x y) (clear-ray? open? x y tx ty)) #f]
      [else
       (define query (field tx ty (radius tx ty 'destination)))
       ;; A mining worker can overlap a blocked resource cell. Trace
       ;; from the closest connected approach, including for return trips.
       (define start
         (and query
              (or (and (free? x y) (cons x y))
                  (for/fold ([best #f] [cost +inf.0] #:result best)
                            ([k (in-list (approach x y (radius x y 'source)))])
                    (define i (remainder k w))
                    (define j (quotient k w))
                    (define d ((car query) i j))
                    (if (< d cost) (values (cons i j) d) (values best cost))))))
       (cond
         [(not start) 'unreachable]
         [else
          (define bends ((cdr query) (car start) (cdr start)))
          (if (or (eq? bends 'unreachable) (free? x y))
              bends
              (cons (center (car start) (cdr start)) bends))])])))

;; No grid or a clear ray needs only a direct segment. A known grid
;; without a connected approach cannot certify that segment.
(define (make-ground-detour home [hall? (lambda (i j) #f)])
  (and (sc2-ground-bfs? home)
       (lambda (sx sy tx ty #:gas-end [gas-end #f])
         ((hash-ref! terrain-cache home (lambda () (make-terrain home)))
          sx sy tx ty hall? gas-end))))
