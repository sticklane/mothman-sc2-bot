#lang racket/base
;; Interpret only the Boolean connectors of the actual rotation branch.
;; Unknown forms stop the check. The concrete sensors are tested in Racket.
(require racket/match racket/runtime-path racket/string racket/system)

(define-runtime-path here ".")
(define-runtime-path defense "../../lib/tactics/mineral-line-defense.rkt")
(define (find-guards form)
  (match form
    [`((and ,_ ... (or ,air (can-rotate-past? . ,_) (covered-skirmisher? . ,_)))
       (when prev-st (release-raid-base-workers! tid)) (set-add! rotate-only tid))
     (list air)]
    [(cons x xs) (append (find-guards x) (find-guards xs))]
    [_ '()]))

(define guards
  (call-with-input-file defense
    (lambda (in)
      (read-line in)
      (find-guards (for/list ([form (in-port read in)]) form)))))
(unless (= 1 (length guards)) (error 'air "expected one rotation branch"))

(define (project form)
  (match form
    ['prev-st 0]
    ['(recently-hit? th) 1]
    ['local-worker-dmg-48f? 2]
    ['(let ([pending (pending-raiders)]) (and pending (= (set-count pending) 1))) 3]
    ['(can-wait-for-air-contact? (car hostile-raiders-16) local-ws) 4]
    [`(,(and op (or 'and 'or)) ,xs ...) (cons op (map project xs))]
    [`(not ,x) (list 'not (project x))]
    ['(null? (safer-adj-ths-for tid thx thy)) '(not 5)]
    [_ (error 'air "unmodeled sensor or operator ~s" form)]))

(define guard (project (car guards)))
(define (decision n)
  (define (run x)
    (match x
      [`(and ,xs ...) (andmap run xs)]
      [`(or ,xs ...) (ormap run xs)]
      [`(not ,arg) (not (run arg))]
      [(? exact-integer? i) (bitwise-bit-set? n i)]))
  (if (run guard) "1" "0"))

(parameterize ([current-directory here])
  (define lean (find-executable-path "lean"))
  (unless lean (error 'air "Lean 4 is required, see README.md"))
  (define out (open-output-string))
  (unless (parameterize ([current-output-port out])
            (system* lean "-DwarningAsError=true" "--run" "AirRelease.lean"))
    (error 'air "proof failed~n~a" (get-output-string out)))
  (define output (get-output-string out))
  (define rows (string-split output))
  (unless (= 64 (length rows)) (error 'air "unexpected output ~a" output))
  (for ([row rows] [n (in-naturals)])
    (unless (equal? row (decision n)) (error 'air "guard mismatch for input ~a" n)))
  (displayln "Air release proofs and all 64 guard comparisons passed."))
