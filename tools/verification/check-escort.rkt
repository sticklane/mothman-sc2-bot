#lang racket/base

(require racket/runtime-path racket/system
         (submod "../../tests/field-exchanges-test.rkt" verification))

(define-runtime-path here ".")
(define out (open-output-string))
(parameterize ([current-directory here] [current-output-port out])
  (unless (system* (find-executable-path "lean") "-DwarningAsError=true" "--run" "Escort.lean")
    (error 'escort "~a" (get-output-string out))))
(define expected (open-input-string (get-output-string out)))

(for ([n (in-range 1024)])
  (define (flag bit) (bitwise-bit-set? n bit))
  (define orders
    (escort-orders #:mode 'retreat #:commit? (flag 0)
                   #:cooldown (if (flag 1) 0.0 12.0)
                   #:gap (if (flag 2) 6.7 9.0)
                   #:cloak (if (flag 3) 0 1) #:other-x (and (not (flag 4)) 54.0)
                   #:evacuate? (flag 5) #:withdraw? (flag 6)
                   #:army-x (if (flag 7) 49.0 120.0)
                   #:camera (if (flag 8) 48.0 36.0)
                   #:air (if (flag 9) 'banshee 'overlord)))
  (define row (read expected))
  (unless (or (and (equal? row (list n 0)) (null? orders))
              (and (equal? row (list n 1)) (equal? orders '((100 1 2 3 4 5)))))
    (error 'escort "expected (case attack) ~a, got case ~a with orders ~a" row n orders)))
(unless (eof-object? (read expected)) (error 'escort "extra model output"))
(displayln "Verified 1024 escort decisions including the target and selected units.")
