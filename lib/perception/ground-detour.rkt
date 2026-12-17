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
  (define (approach i j)
    (if (free? i j)
        (list (index i j))
        ;; A mineral occupies two tiles. A gather can end on either side.
        (for*/list ([x (in-range (sub1 i) (+ i 2))]
                    [y (in-range (sub1 j) (+ j 2))]
                    #:when (free? x y))
          (index x y))))
  (define fields (make-hasheqv))
  (define (field tx ty)
    (define k (index tx ty))
    (hash-ref! fields k
      (lambda ()
        (define seeds (approach tx ty))
        (and (pair? seeds)
             (let-values ([(dist fill!) (make-distance-sweep w h walk seeds)])
               ;; Bound the number of destination fields per map.
               (when (>= (hash-count fields) 32) (hash-clear! fields))
               (lambda (x y)
                 (fill! (index x y))
                 dist))))))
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
  (lambda (sx sy dx dy)
    (define x (tile sx))
    (define y (tile sy))
    (define tx (tile dx))
    (define ty (tile dy))
    (define (open? i j) (or (and (= i tx) (= j ty)) (free? i j)))
    (and (free? x y) (<= 0 tx) (< tx w) (<= 0 ty) (< ty h)
         (not (clear-ray? open? x y tx ty))
         (let* ([query (field tx ty)] [dist (and query (query x y))])
           (and dist (rational? (dist x y))
                (let loop ([i x] [j y] [last #f] [turns '()])
                  (define dir (next dist i j))
                  (cond
                    [(not dir) (reverse turns)]
                    [else
                     (loop (+ i (car dir)) (+ j (cdr dir)) dir
                           (if (and last (not (equal? dir last)))
                               (cons (cons (+ i 0.5) (+ j 0.5)) turns)
                               turns))])))))))

(define (make-ground-detour home)
  (and (sc2-ground-bfs? home)
       (lambda (sx sy tx ty)
         ((hash-ref! terrain-cache home (lambda () (make-terrain home))) sx sy tx ty))))
