#lang racket/base
(require racket/list racket/match racket/runtime-path racket/system)

(define-runtime-path here ".")
(define-runtime-path source "../../lib/tactics/squad-abilities.rkt")

;; Extract the actual view selection and guards. The two simulated views
;; encode whether the main army is retreating and whether the focused
;; squad independently meets that same test.
(define (collect x)
  (match x
    [`(when (> rem-off-batches 0) (pass-0d-offscreen-unroot! fp ,view budget . ,_))
     (list (cons 'view view))]
    [`(define ,(and key (or 'retreating-main? 'hold-tank-sieged?)) ,expr)
     (list (cons key expr))]
    [(cons a b) (append (collect a) (collect b))]
    [_ '()]))

(define guards
  (call-with-input-file source
    (lambda (in)
      (read-line in)
      (append-map collect (for/list ([x (in-port read in)]) x)))))
(unless (= (length guards) 3) (error 'cover "review view and guard definitions"))

(define (guard key) (cdr (assq key guards)))
(define evaluate
  (parameterize ([current-namespace (make-base-namespace)])
    (eval
     `(lambda (n)
        (define (bit i) (bitwise-bit-set? n i))
        (define owner-lookup (bit 0))
        (define main-squad-view (and (bit 1) (cons 'main-army (if (bit 2) 'retreat 'commit))))
        (define squad-view (cons (if (bit 3) 'main-army 'reinforce-staging) 'retreat))
        (define view ,(guard 'view))
        (define sid (car view))
        (define sstate (cdr view))
        (define retreating-main? ,(guard 'retreating-main?))
        (define unroot-ab 'unsiege)
        (define tank-403-blocked? (bit 4))
        (define melee-overrun? (bit 5))
        (define enemy-combat-22? (bit 6))
        (define recent-contact-18s? (bit 7))
        (define vis-enemy-combat-22? (bit 8))
        (define fp #f)
        (define ux 0.0)
        (define uy 0.0)
        (define (tank-exchanging-fire? _fp _x _y) (bit 9))
        ,(guard 'hold-tank-sieged?)))))

(define out (open-output-string))
(parameterize ([current-directory here] [current-output-port out])
  (unless (system* (find-executable-path "lean") "-DwarningAsError=true" "--run" "Cover.lean")
    (error 'cover "~a" (get-output-string out))))
(define expected (open-input-string (get-output-string out)))
(for ([n (in-range 1024)])
  (define row (read expected))
  (unless (equal? row (list n (if (evaluate n) 'true 'false)))
    (error 'cover "guard mismatch at ~a, model returned ~a" n row)))
(unless (eof-object? (read expected)) (error 'cover "extra model output"))
(displayln "Verified 1,024 combinations of focus, ownership and fire conditions.")
