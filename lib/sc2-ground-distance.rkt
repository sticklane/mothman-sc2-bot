#lang racket/base

(provide sc2-ground-bfs? sc2-ground-bfs-width sc2-ground-bfs-height
         make-distance-sweep)

(struct sc2-ground-bfs
  (width height dists)
  #:transparent
  #:property prop:procedure
  (case-lambda
    [(self tx ty)
     (define w (sc2-ground-bfs-width self))
     (define h (sc2-ground-bfs-height self))
     (define ix (if (exact-integer? tx) tx (inexact->exact (floor tx))))
     (define iy (if (exact-integer? ty) ty (inexact->exact (floor ty))))
     (if (or (< ix 0) (< iy 0) (>= ix w) (>= iy h))
         +inf.0
         (let ([d0 (vector-ref (sc2-ground-bfs-dists self) (+ ix (* iy w)))])
           (if (< d0 999999999) (/ (exact->inexact d0) 10.0) +inf.0)))]
    [(self tx ty ring-r)
     (define w (sc2-ground-bfs-width self))
     (define h (sc2-ground-bfs-height self))
     (define dists (sc2-ground-bfs-dists self))
     (define ix (if (exact-integer? tx) tx (inexact->exact (floor tx))))
     (define iy (if (exact-integer? ty) ty (inexact->exact (floor ty))))
     (define INF 999999999)
     (cond
       [(or (< ix 0) (< iy 0) (>= ix w) (>= iy h)) +inf.0]
       [else
        (define d0 (vector-ref dists (+ ix (* iy w))))
        (cond
          [(< d0 INF) (/ (exact->inexact d0) 10.0)]
          [(<= ring-r 0) +inf.0]
          [else
           (define best INF)
           (for* ([ox (in-range (- ring-r) (add1 ring-r))]
                  [oy (in-range (- ring-r) (add1 ring-r))])
             (define nx (+ ix ox))
             (define ny (+ iy oy))
             (when (and (>= nx 0) (>= ny 0) (< nx w) (< ny h))
               (define dv (vector-ref dists (+ nx (* ny w))))
               (when (< dv best)
                 (set! best dv))))
           (if (< best INF) (/ (exact->inexact best) 10.0) +inf.0)])])]))

;; The match-start field and paths to other destinations must agree on
;; movement costs and corner cutting. A query can pause the same sweep
;; after settling one cell, then continue it for the next worker.
(define (make-distance-sweep w h walk seeds)
  (define dists (make-vector (* w h) 999999999)) ; physics: unreachable grid cell
  (define buckets (make-vector 64 '()))
  (for ([start (in-list seeds)]) (vector-set! dists start 0))
  (vector-set! buckets 0 seeds)
  (define remaining (length seeds))
  (define cur-d 0)
  (define (fill! stop)
    (let dial-loop ()
      (when (and (> remaining 0) (or (not stop) (>= (vector-ref dists stop) cur-d)))
        (define bidx (bitwise-and cur-d 63))
        (define cell-list (vector-ref buckets bidx))
        (cond
          [(null? cell-list)
           (set! cur-d (add1 cur-d))
           (dial-loop)]
          [else
           (define u-idx (car cell-list))
           (vector-set! buckets bidx (cdr cell-list))
           (set! remaining (sub1 remaining))
           (when (= (vector-ref dists u-idx) cur-d)
             (define ux (remainder u-idx w))
             (define uy (quotient u-idx w))
             (define (relax! nx ny step-cost)
               (define n-idx (+ nx (* ny w)))
               (when (= (bytes-ref walk n-idx) 1)
                 (define nd (+ cur-d step-cost))
                 (when (< nd (vector-ref dists n-idx))
                   (vector-set! dists n-idx nd)
                   (define nb (bitwise-and nd 63))
                   (vector-set! buckets nb (cons n-idx (vector-ref buckets nb)))
                   (set! remaining (add1 remaining)))))
             ;; 4 orthogonal neighbors (+10)
             (define e-ok? (and (< (add1 ux) w) (= (bytes-ref walk (+ (add1 ux) (* uy w))) 1)))
             (define w-ok? (and (> ux 0) (= (bytes-ref walk (+ (sub1 ux) (* uy w))) 1)))
             (define n-ok? (and (< (add1 uy) h) (= (bytes-ref walk (+ ux (* (add1 uy) w))) 1)))
             (define s-ok? (and (> uy 0) (= (bytes-ref walk (+ ux (* (sub1 uy) w))) 1)))
             (when e-ok? (relax! (add1 ux) uy 10))
             (when w-ok? (relax! (sub1 ux) uy 10))
             (when n-ok? (relax! ux (add1 uy) 10))
             (when s-ok? (relax! ux (sub1 uy) 10))
             ;; 4 diagonal neighbors (+14) strictly without corner cutting
             (when (and e-ok? n-ok?) (relax! (add1 ux) (add1 uy) 14))
             (when (and e-ok? s-ok?) (relax! (add1 ux) (sub1 uy) 14))
             (when (and w-ok? n-ok?) (relax! (sub1 ux) (add1 uy) 14))
             (when (and w-ok? s-ok?) (relax! (sub1 ux) (sub1 uy) 14)))
           (dial-loop)]))))
  (values (sc2-ground-bfs w h dists) fill!))
