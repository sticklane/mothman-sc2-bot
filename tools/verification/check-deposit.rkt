#lang racket/base

(require racket/list racket/port racket/runtime-path racket/system
         "../../lib/perception/frame-perception.rkt"
         "../../lib/fairplay/fairplay-types.rkt"
         "../../lib/tactics/worker-retreat.rkt"
         "../../lib/tactics/mineral-line-defense.rkt")

(define-runtime-path here ".")
(define (at id type x y hp)
  (hasheq 'id id 'type type 'x x 'y y 'hp hp 'max-hp hp))

(define (target hp n)
  (define (enabled? bit) (bitwise-bit-set? n bit))
  (define miner (hash-set* (at 100 'drone 43.0 40.0 40)
                           'hp hp 'order-ability-id (if (enabled? 2) 0 16)))
  (define patches
    (filter values (list (and (enabled? 0) (at 800 'mineral-field 47.0 40.0 1500))
                         (and (enabled? 1) (at 801 'mineral-field 43.0 46.0 1500)))))
  (define enemies
    (filter values (list (and (enabled? 3) (at 98 'stalker 37.5 36.0 160))
                         (and (enabled? 4) (at 99 'stalker 37.0 36.0 160)))))
  (define fp
    (build-frame-perception 3721 (list miner) (list (at 1 'hatchery 40.0 40.0 1500))
                            enemies '() #:race 'Zerg))
  (define-values (orders _)
    (released-worker-orders fp '(100) '(100) '((40.0 . 40.0))
                            patches (lambda (_x _y) 'base-1) 44.0 42.0 in-fairplay-viewport?))
  (cond
    [(null? orders) 0]
    [(and (null? (cdr orders)) (= (mld-intent-spec-ability-id (car orders)) 3666)
          (equal? (mld-intent-spec-unit-tags (car orders)) '(100)))
     (mld-intent-spec-target-unit-tag (car orders))]
    [else (error 'deposit "unexpected order ~a" orders)]))

(define out (open-output-string))
(parameterize ([current-directory here] [current-output-port out])
  (unless (system* (find-executable-path "lean") "-DwarningAsError=true" "--run" "Deposit.lean")
    (error 'deposit "~a" (get-output-string out))))
(define expected (port->list read (open-input-string (get-output-string out))))
(define actual (for*/list ([hp '(2 13 15 26 40)] [n (in-range 32)])
                 (list hp n (target hp n))))
(unless (= (length expected) (length actual)) (error 'deposit "incomplete case matrix"))
(for ([a actual] [e expected])
  (unless (equal? a e)
    (error 'deposit "expected (hp inputs patch) ~a, controller returned ~a" e a)))
(displayln "Deposit contracts and all 160 patch choices passed.")
