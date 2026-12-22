#lang racket/base

(require racket/port racket/runtime-path racket/system
         (submod "../../tests/local-combat-loss-test.rkt" verification))

(define-runtime-path here ".")
(define out (open-output-string))
(parameterize ([current-directory here] [current-output-port out])
  (unless (system* (find-executable-path "lean") "-DwarningAsError=true" "--run" "Exchange.lean")
    (error 'exchange "~a" (get-output-string out))))
(define expected (port->list read (open-input-string (get-output-string out))))
(define actual
  (for*/list ([layout (in-range 3)] [ship (in-range 3)] [n (in-range 16)])
    (define (flag bit) (bitwise-bit-set? n bit))
    (define result
      (fight (if (flag 0) '(1) '()) #:keep? (flag 1)
             #:lost (if (flag 2) 3 0) #:staging? (flag 3) #:commit? (flag 3)
             #:fronts (list-ref '((0.0) (-18.0 18.0) (-36.0 36.0)) layout)
             #:ship (list-ref '(84.0 119.0 156.0) ship)))
    (unless (= (car result) (cadr result))
      (error 'exchange "full-health ship differs across loss windows ~a" result))
    (list layout ship n (inexact->exact (car result)) (if (caddr result) 1 0))))
(unless (= (length expected) (length actual)) (error 'exchange "incomplete case matrix"))
(for ([e expected] [a actual])
  (unless (equal? a e)
    (error 'exchange "expected (layout ship inputs kills retreat) ~a, got ~a" e a)))
(displayln "Exchange contracts and all 144 controller transitions passed.")
