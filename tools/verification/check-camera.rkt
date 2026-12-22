#lang racket/base

;; Camera.lean reasons about one suffix at a time. Check the exact
;; arithmetic, enumeration and units at the boundary with Racket.
(require racket/runtime-path racket/system)

(define-runtime-path here ".")
(define-runtime-path scheduler "../../lib/fairplay/camera-scheduler.rkt")
(define-runtime-path types "../../lib/fairplay/fairplay-types.rkt")
(define (check-form file expected)
  (unless (call-with-input-file file
            (lambda (in)
              (read-line in) ; #lang racket/base
              (for/or ([form (in-port read in)]) (equal? form expected))))
    (error 'camera "review the proof against the changed ~a in ~a" (cadr expected) file)))

(check-form types '(define FAIRPLAY-LOOPS-PER-MIN 1344))
(check-form scheduler '(define FIELD-RESERVE 4))
(check-form scheduler
  '(define (field-rotation-ready? jumps frame cap)
     (define limit (exact-floor cap))
     (define burst (max 1 (quotient limit 6)))
     (define rate (- limit FIELD-RESERVE burst))
     (or (not (positive? rate))
         (and (pair? jumps) (>= (* (- frame (car jumps)) rate) FAIRPLAY-LOOPS-PER-MIN))
         (for/and ([earliest (in-list jumps)] [count (in-naturals 2)])
           (<= (* (- count burst) FAIRPLAY-LOOPS-PER-MIN)
               (* (- frame earliest) rate))))))

(parameterize ([current-directory here])
  (define lean (find-executable-path "lean"))
  (unless lean (error 'camera "Lean 4 is required, see README.md"))
  (unless (system* lean "-DwarningAsError=true" "Camera.lean") (exit 1))
  (displayln "Camera budget guard matches. Lean checked the rotation contracts."))
