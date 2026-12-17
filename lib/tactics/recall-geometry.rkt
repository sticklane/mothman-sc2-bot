#lang racket/base

(require racket/math)
(provide make-recall-geometry)

;; The cast, camera latch and stun filter must agree about which hulls
;; intersect the spell. Callers supply the same weights as the army estimate.
(define (make-recall-geometry hull supply value)
  (define (x u) (exact->inexact (hash-ref u 'x 0.0)))
  (define (y u) (exact->inexact (hash-ref u 'y 0.0)))
  (define (distance2 u cx cy) (+ (sqr (- (x u) cx)) (sqr (- (y u) cy))))
  (define (capture cx cy units radius)
    (for/fold ([tags '()] [s 0.0] [v 0.0] #:result (values (reverse tags) s v))
              ([u (in-list units)]
               #:when (<= (distance2 u cx cy) (sqr (+ radius (hull u)))))
      (values (cons (hash-ref u 'id) tags) (+ s (supply u)) (+ v (value u)))))

  ;; A center between two units can save both. Try one extra point using
  ;; two linear sweeps across the local group, without testing every pair.
  (define (refine cx cy nearby radius clear? resolve)
    (define (farthest ax ay)
      (for/fold ([best #f] [max-d2 0.0] #:result best)
                ([u (in-list nearby)]
                 #:when (<= (distance2 u cx cy) (sqr (+ radius radius (hull u)))))
        (define d2 (distance2 u ax ay))
        (if (> d2 max-d2) (values u d2) (values best max-d2))))
    (define a (farthest cx cy))
    (define b (and a (farthest (x a) (y a))))
    (and b
         (let* ([mx (* 0.5 (+ (x a) (x b)))]
                [my (* 0.5 (+ (y a) (y b)))]
                ;; Give the most exposed original passenger room to move
                ;; during the cast. Keep its center inside the new disc.
                [edge (for/fold ([best #f] [dist -1.0] #:result best)
                                ([u (in-list nearby)]
                                 #:when (<= (distance2 u cx cy) (sqr (+ radius (hull u)))))
                        (define d (distance2 u mx my))
                        (if (> d dist) (values u d) (values best dist)))]
                [scale (/ radius (max radius (sqrt (distance2 edge mx my))))]
                [px (+ (x edge) (* scale (- mx (x edge))))]
                [py (+ (y edge) (* scale (- my (y edge))))])
           (and (clear? px py)
                (let-values ([(old _s _v) (capture cx cy nearby radius)]
                             [(tags s v) (capture px py nearby radius)])
                  (and (> (length tags) (length old))
                       (let ([inside (for/hasheqv ([tag (in-list tags)]) (values tag #t))])
                         (for/and ([tag (in-list old)]) (hash-has-key? inside tag)))
                       (resolve px py tags s v)))))))

  ;; Only an eligible unit-centered disc can authorize Recall. A refinement
  ;; must retain every passenger and pass the original operational checks.
  (define (choose units novas radius floor-supply #:nearby [nearby units] #:resolve [authorize #f])
    (define (clear? cx cy)
      (for/and ([p (in-list novas)])
        (> (+ (sqr (- cx (car p))) (sqr (- cy (cdr p)))) (sqr 14.0)))) ; physics: active Nova guard
    (define-values (cx cy tags s v)
      (for/fold ([bx #f] [by #f] [bt '()] [bs 0.0] [bv -1.0])
                ([u (in-list units)] #:when (clear? (x u) (y u)))
        (define-values (ts ss vs) (capture (x u) (y u) units radius))
        (if (and (>= ss floor-supply) (> vs bv))
            (values (x u) (y u) ts ss vs)
            (values bx by bt bs bv))))
    (define resolve (or authorize list))
    (define result
      (or (and cx (< (length tags) (length nearby))
               (refine cx cy nearby radius clear? resolve))
          (and (or cx (not authorize)) (resolve cx cy tags s v))))
    (if authorize result (apply values result)))
  (values capture choose))
