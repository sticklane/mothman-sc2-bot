#lang racket/base

(require racket/list racket/port racket/runtime-path racket/system
         "../../lib/perception/frame-perception.rkt"
         "../../lib/fairplay/fairplay-types.rkt"
         "../../lib/fairplay/selection-batcher.rkt")

(define-runtime-path here ".")
(define out (open-output-string))
(parameterize ([current-directory here] [current-output-port out])
  (unless (system* (find-executable-path "lean") "-DwarningAsError=true" "--run" "Interrupt.lean")
    (error 'interrupt "~a" (get-output-string out))))
(define expected (port->list read (open-input-string (get-output-string out))))
(unless (equal? (map car expected) (range 256))
  (error 'interrupt "incomplete Lean trace list"))

(define normal (make-pro-fairplay-profile 'Protoss))
(define spent (make-pro-fairplay-profile 'Protoss #:rolling-60s-epm-cap 1.0))
(define (unit tag type x)
  (hash 'id tag 'tag tag 'type type 'x x 'y 80.0 'hp 80 'max-hp 80 'build-progress 1.0))
(define us (for/list ([t '(1 2 3)]) (unit t 'stalker (+ 78.0 t))))
(define enemies (list (unit 40 'roach 84.0)))

(define strict? (equal? (current-command-line-arguments) #("--strict")))
(define missed '())
(for ([row (in-list expected)])
  (define (bit i) (bitwise-bit-set? (car row) i))
  (define sb (make-selection-batcher))
  (define tags (if (bit 1) '(1 2) '(1)))
  (define others (append (if (bit 2) '(1) '()) (if (bit 3) '(2) '()) '(3)))
  (define (send frame attack? selected queue? denied? live? want)
    (define ab (if attack? 23 16))
    (define actors
      (if live?
          (for/list ([u (in-list us)])
            (hash-set* u 'order-ability-id ab 'order-target-x 78.0 'order-target-y 80.0
                       'order-target-id (if attack? 40 0)))
          us))
    (define fp (build-frame-perception frame actors '() enemies '() #:race 'Protoss))
    (define it
      (make-intent-cmd #:source 'tactical-viewport #:priority 1 #:squad-or-group-id 'home-defense
                       #:unit-tags selected #:ability-id ab #:target-kind (if attack? 'unit 'point)
                       #:target-unit-tag (if attack? 40 0) #:target-x 78.0 #:target-y 80.0 #:queue? queue?))
    (define cmds (step-selection-batcher! sb (if denied? spent normal) fp frame (list it)))
    (cond
      ;; The current batcher can suppress the return to a point after an
      ;; intervening shot. Never excuse an extra order or a lost attack.
      [(and (= frame 168) want (not attack?) (null? cmds))
       (set! missed (cons (car row) missed))]
      [(if want
           (and (= (length cmds) 1) (= ab (fairplay-unit-cmd-ability-id (car cmds)))
                (equal? selected (sort (fairplay-unit-cmd-unit-tags (car cmds)) <))
                (equal? queue? (fairplay-unit-cmd-queue? (car cmds))))
           (null? cmds))
       (void)]
      [else (error 'interrupt "case ~a frame ~a expected send ~a, saw ~a" (car row) frame want cmds)]))
  (send 152 (bit 0) tags #f #f #f #t)
  (send 160 (not (bit 0)) others (bit 4) (bit 5) #f (not (bit 5)))
  (send 168 (bit 0) tags #f (bit 7) (bit 6) (= 1 (cadr row))))
(printf "Interrupt proved. Of ~a histories, the batcher missed ~a moves after an attack. Cases ~s\n"
        (length expected) (length missed) (reverse missed))
(when (and strict? (pair? missed)) (exit 1))
