#lang racket/base

(require racket/list racket/port racket/promise racket/runtime-path racket/system
         "../../lib/perception/frame-perception.rkt"
         "../../lib/tactics/order-ledger.rkt"
         "../../lib/tactics/squad-micro.rkt")

(define-runtime-path here ".")
(define out (open-output-string))
(parameterize ([current-directory here] [current-output-port out])
  (unless (system* (find-executable-path "lean") "-DwarningAsError=true" "--run" "Volley.lean")
    (error 'volley "~a" (get-output-string out))))
(define expected (port->list read (open-input-string (get-output-string out))))

(define-runtime-path micro "../../lib/tactics/squad-micro.rkt")
(define choose
  (parameterize ([current-namespace (module->namespace micro)])
    (eval 'field-click-tags)))

(define (unit id sym x)
  (hasheq 'id id 'tag id 'x x 'y 80.0 'type sym 'display-type 1
          'health 80.0 'hp 80.0 'max-hp 80.0 'build-progress 1.0))

(define (selected? order n)
  (define (bit i) (bitwise-bit-set? n i))
  (define sid 'reinforce-staging)
  (define target (if (bit 4) 100 110))
  (define shooter
    (hash-set* (unit 1 'roach 45.0) 'order-ability-id order
               'order-target-id target 'engaged-target-tag target
               'weapon-cooldown-frames (if (bit 3) 0.0 12.0)))
  (define fp
    (build-frame-perception
     64 (list shooter (unit 2 'roach 125.0)) '()
     (list (unit 100 'stalker (if (bit 2) 49.0 55.0)) (unit 110 'stalker 129.0))
     '() #:race 'Zerg))
  (define local (delay (bit 1)))
  (define other (if (bit 0) (delay (bit 5)) local))
  (define nav (hasheq 'field-fights (hasheq sid (delay (hasheqv 1 local 2 other)))))
  (pair? (choose fp (make-order-ledger) nav sid '(1) '(38.0 . 80.0) '()
                 #:withdraw? (bit 6))))

(define actual
  (for*/list ([i (in-range 3)] [n (in-range 128)])
    (list i n (if (selected? (list-ref '(23 16 0) i) n) 1 0))))
(unless (equal? actual expected)
  (error 'volley "different (order inputs selected) rows ~a" (remove* expected actual)))
(printf "Verified ~a short retreat decisions.\n" (length actual))
