#lang racket/base

(require racket/list racket/port racket/runtime-path racket/system
         "../../lib/perception/frame-perception.rkt"
         "../../lib/tactics/squad-micro.rkt")

(define-runtime-path here ".")
(define out (open-output-string))
(parameterize ([current-directory here] [current-output-port out])
  (unless (system* (find-executable-path "lean") "-DwarningAsError=true" "--run" "Handoff.lean")
    (error 'handoff "~a" (get-output-string out))))
(define expected (port->list read (open-input-string (get-output-string out))))
(define-runtime-path micro "../../lib/tactics/squad-micro.rkt")
(define hold?
  (parameterize ([current-namespace (module->namespace micro)])
    (eval 'keep-field-volley?)))

(define (unit tag sym x)
  (hasheq 'id tag 'tag tag 'type sym 'x x 'y 80.0 'display-type 1
          'health 40.0 'hp 40.0 'max-hp 45.0 'build-progress 1.0))

(define (trial n)
  (define (bit i) (bitwise-bit-set? n i))
  (define attack (if (bit 9) 3674 23))
  (define (gun tag attacking? engaged order x)
    (hash-set* (unit tag 'marine x) 'order-ability-id (if attacking? attack 16)
               'engaged-target-tag engaged 'order-target-id order
               'weapon-cooldown-frames 10.0))
  (define engaged (if (bit 1) 100 99))
  (define guns
    (list (gun 1 (bit 0) engaged (cond [(bit 3) 101] [(bit 9) 0] [else engaged]) (if (bit 4) 45.0 40.0))
          (gun 2 (bit 5) 100 100 45.0)))
  (define enemies
    (cons (unit 100 (if (bit 6) 'marine 'zergling) 50.0)
          (if (bit 7) (list (unit 102 'marine 51.0)) '())))
  (define fp (build-frame-perception 64 guns '() enemies '() #:race 'Terran))
  (define contacts '())
  (fp-grid-for-each-within (frame-perception-enemy-all-grid fp) 50.0 80.0 3.0
                           (lambda (e _) (set! contacts (cons e contacts))))
  (define (step report?)
    (if (hold? guns contacts (if (bit 8) 42.0 46.0) 80.0 '()
               (lambda (tag) (and report? (= tag 99)))) 1 0))
  (list n (step (bit 2)) (step #f)))

(define actual (build-list 1024 trial))
(unless (= (length expected) (length actual))
  (error 'handoff "expected 1024 Lean rows, received ~a" (length expected)))
(for ([predicted (in-list expected)] [observed (in-list actual)])
  (unless (equal? predicted observed)
    (error 'handoff "(inputs hold next) Lean ~a, controller ~a" predicted observed)))
(printf "Verified ~a two-observation volley decisions.\n" (length actual))
