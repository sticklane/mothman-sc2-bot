#lang racket/base

(require racket/port racket/runtime-path racket/system
         "../../lib/tactics/squad-abilities.rkt")

(define-runtime-path here ".")
(define-runtime-path abilities "../../lib/tactics/squad-abilities.rkt")
(define request!
  (parameterize ([current-namespace (module->namespace abilities)])
    (unless (and (= (eval 'SIEGE-REENTER-DWELL-MIN-FRAMES) 36)
                 (= (eval 'OFFSCREEN-UNROOT-RETRY) 16))
      (error 'siege "recheck the dwell proof against the production interval"))
    (eval 'request-siege!)))

(define out (open-output-string))
(parameterize ([current-directory here] [current-output-port out])
  (unless (system* (find-executable-path "lean") "-DwarningAsError=true" "--run" "Siege.lean")
    (error 'siege "~a" (get-output-string out))))
(define expected (open-input-string (get-output-string out)))

(define routes '#(#f deploy remote-deploy remote-exit escape advance clear wave))
(define keys '(offscreen-siege-try tank-last-contact-f offscreen-unroot-try
                defense-recall-start tank-oor-since tank-blind-nofire-since))
(for* ([a (in-range (vector-length routes))] [b (in-range (vector-length routes))]
       [n (in-range 16)])
  (define modes (make-hash '((commit-oor-leapfrog-last-f . 80))))
  (define pending (make-hasheqv))
  (define sent
    (for/hash ([sig '((1 . 388) (2 . 388) (1 . 390) (2 . 390))]
               [i (in-naturals)] #:when (bitwise-bit-set? n i))
      (values sig #t)))
  (parameterize ([current-siege-requests pending])
    (for ([tag '(1 2)] [idx (list a b)])
      (hash-set! modes tag (+ 10 tag))
      (for ([key (in-list keys)] [i (in-naturals 2)])
        (hash-set! modes (cons tag key) (+ (* 10 i) tag)))
      (define route (vector-ref routes idx))
      (case route
        [(deploy remote-deploy) (request! modes tag 140 (eq? route 'remote-deploy))]
        [else (when route (request-tank-mode! modes tag 140 route))])))
  (settle-siege-requests! pending modes 140 sent)
  (unless (hash-empty? pending)
    (error 'siege "pending requests after ~a" (list a b n)))
  (define remaining (hash-copy modes))
  (for ([tag '(1 2)])
    (define row (read expected))
    (define actual
      (append (list a b n tag (hash-ref modes tag))
              (for/list ([key (in-list keys)])
                (define k (cons tag key))
                (hash-remove! remaining k)
                (hash-ref modes k 0))
              (list (hash-ref modes 'commit-oor-leapfrog-last-f))))
    (hash-remove! remaining tag)
    (unless (equal? actual row)
      (error 'siege "expected ~a, got ~a" row actual)))
  (hash-remove! remaining 'commit-oor-leapfrog-last-f)
  (unless (hash-empty? remaining) (error 'siege "unexpected writes ~a" remaining)))
(unless (eof-object? (read expected)) (error 'siege "extra model output"))
(displayln "Verified Siege Mode and Unsiege for both Tanks in 1,024 selection cases.")
