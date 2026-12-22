#lang racket/base

(require racket/port racket/runtime-path racket/system
         "../../lib/tactics/squad-abilities.rkt")

(define-runtime-path here ".")
(define-runtime-path abilities "../../lib/tactics/squad-abilities.rkt")
(define request!
  (parameterize ([current-namespace (module->namespace abilities)])
    (unless (= (eval 'SIEGE-REENTER-DWELL-MIN-FRAMES) 36)
      (error 'siege "recheck the dwell proof against the production interval"))
    (eval 'request-siege!)))

(define out (open-output-string))
(parameterize ([current-directory here] [current-output-port out])
  (unless (system* (find-executable-path "lean") "-DwarningAsError=true" "--run" "Siege.lean")
    (error 'siege "~a" (get-output-string out))))
(define expected (open-input-string (get-output-string out)))

(for* ([a (in-range 3)] [b (in-range 3)] [n (in-range 16)])
  (define modes (make-hash))
  (define pending (make-hasheqv))
  (define sent
    (for/hash ([sig '((1 . 388) (2 . 388) (1 . 16) (2 . 390))]
               [i (in-naturals)] #:when (bitwise-bit-set? n i))
      (values sig #t)))
  (parameterize ([current-siege-requests pending])
    (for ([tag '(1 2)] [route (list a b)])
      (hash-set! modes tag (+ 10 tag))
      (hash-set! modes (cons tag 'offscreen-siege-try) (+ 20 tag))
      (hash-set! modes (cons tag 'tank-last-contact-f) (+ 30 tag))
      (unless (zero? route) (request! modes tag 140 (= route 2)))))
  (settle-siege-requests! pending modes 140 sent)
  (unless (and (hash-empty? pending) (= 6 (hash-count modes)))
    (error 'siege "unexpected state after ~a" (list a b n)))
  (for ([tag '(1 2)])
    (define row (read expected))
    (define actual
      (list a b n tag (hash-ref modes tag)
            (hash-ref modes (cons tag 'offscreen-siege-try))
            (hash-ref modes (cons tag 'tank-last-contact-f))))
    (unless (equal? actual row)
      (error 'siege "expected ~a, got ~a" row actual))))
(unless (eof-object? (read expected)) (error 'siege "extra model output"))
(displayln "Verified deployment history for both Tanks in 144 selection cases.")
