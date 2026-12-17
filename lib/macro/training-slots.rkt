#lang racket/base

(require racket/list racket/set)

(provide facility-open-slots make-training-selector)

;; A completed Reactor adds a second independent production slot. A parent
;; attaching an add-on cannot train, even if its observed order list is empty.
(define (facility-open-slots addon orders)
  (case (and addon (car addon))
    [(building) 0]
    [(reactor) (max 0 (- 2 orders))] ; physics: two simultaneous trains
    [else (if (zero? orders) 1 0)]))

;; Map paid quantities onto ready, accessible buildings once per step.
;; Whole-building claims exclude lifts, morphs and research. Only training
;; can spend the remaining Reactor slot, including across different orders.
(define (make-training-selector buildings claimed bound family-of addon-of order-count)
  (define spare (mutable-seteqv))
  (lambda (slot count needs-lab? rank)
    (define-values (family kind)
      (case slot
        [(barracks-reactor) (values 'barracks 'reactor)]
        [(factory-reactor) (values 'factory 'reactor)]
        [(starport-reactor) (values 'starport 'reactor)]
        [(barracks-techlab) (values 'barracks 'techlab)]
        [(factory-techlab) (values 'factory 'techlab)]
        [(starport-techlab) (values 'starport 'techlab)]
        [(barracks-naked) (values 'barracks 'naked)]
        [(factory-naked) (values 'factory 'naked)]
        [(starport-naked) (values 'starport 'naked)]
        [else (values slot #f)]))
    (define terran? (memq family '(barracks factory starport)))
    (define (id b) (hash-ref b 'id 0)) ; physics: zero is the null tag
    (define (free b)
      (define cs (family-of b))
      (define tag (id b))
      (cond
        [(or (zero? tag)
             (and (set-member? claimed tag) (not (set-member? spare tag)))) 0]
        [(memq family '(townhall townhall-any))
         (if (and (memq cs '(command-center orbital-command planetary-fortress hatchery lair hive nexus))
                  (zero? (order-count b))) 1 0)]
        [(not (eq? cs family)) 0]
        [terran?
         (define addon (addon-of b))
         (define actual (if addon (car addon) 'naked))
         (cond
           [(or (and needs-lab? (not (eq? actual 'techlab)))
                (and kind (not (eq? kind actual)))) 0]
           [(set-member? spare tag) 1]
           [else (facility-open-slots addon (order-count b))])]
        [(and (zero? (order-count b)) (hash-ref b 'powered? #t)) 1]
        [else 0]))
    (define candidates
      (for/list ([b (in-list buildings)]
                 #:do [(define n (free b))] #:when (positive? n))
        (cons b n)))
    (define ordered
      (sort candidates <
            #:key (lambda (entry)
                    (define b (car entry))
                    (+ (if rank (* 10.0 (rank b)) 0.0) ; governor-param: rank before binding
                       (if (set-member? bound (id b)) 0.0 1.0)))
            #:cache-keys? #t))
    (define first '())
    (define second '())
    (define left count)
    (for ([entry (in-list ordered)] #:break (zero? left))
      (define b (car entry))
      (define tag (id b))
      (define n (min left (cdr entry)))
      (if (or (positive? (order-count b)) (set-member? spare tag))
          (set! second (cons b second))
          (begin
            (set! first (cons b first))
            (when (= n 2) (set! second (cons b second))))) ; physics: second Reactor slot
      (set-add! claimed tag)
      (if (< n (cdr entry)) (set-add! spare tag) (set-remove! spare tag))
      (set! left (- left n)))
    (values (reverse first) (reverse second))))
