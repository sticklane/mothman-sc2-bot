#lang racket/base
(require racket/list racket/match racket/port racket/runtime-path racket/system
         "../../lib/fairplay/fairplay-types.rkt"
         "../../lib/fairplay/selection-batcher.rkt"
         "../../lib/perception/frame-perception.rkt")

(define-runtime-path here ".")
(define out (open-output-string))
(parameterize ([current-directory here] [current-output-port out])
  (unless (system* (find-executable-path "lean") "-DwarningAsError=true" "--run" "Retreat.lean")
    (error 'retreat "~a" (get-output-string out))))
(define cases (port->list read (open-input-string (get-output-string out))))
(define profile (make-pro-fairplay-profile 'Zerg))
(define exhausted (struct-copy fairplay-profile profile [rolling-60s-apm-cap 0.0]))

;; Read only the four fields of the proof model.
(define-runtime-path batcher "../../lib/fairplay/selection-batcher.rkt")
(define counters
  (parameterize ([current-namespace (module->namespace batcher)])
    (map eval '(selection-batcher-emitted-combat-8plus
                selection-batcher-emitted-combat-tags-8plus
                selection-batcher-emitted-sub4-8plus
                selection-batcher-last-sub4-8plus-frame))))

;; Exercise the real counters with distinct order targets. Never seed
;; credit by mutating the batcher. The caller has checked locality.
(define (make-issuer)
  (define sb (make-selection-batcher))
  (lambda (frame start count group x budget [ability 16] [priority 2])
    (define fp
      (build-frame-perception
       frame (for/list ([t (in-range 1 17)])
               (hash 'id t 'tag t 'type 'hydralisk 'x (if (< t 9) 32.0 112.0)
                     'y 32.0 'hp 90.0 'max-hp 90.0))
       '() '() '() #:race 'Zerg))
    (define tags (range start (+ start count)))
    (define it
      (make-intent-cmd #:source 'tactical-viewport #:squad-or-group-id group
                       #:unit-tags tags #:ability-id ability #:priority priority #:target-kind 'point
                       #:target-x x #:target-y 42.0))
    (define commands (step-selection-batcher! sb budget fp frame (list it)))
    (define (snapshot emitted)
      (cons emitted (for/list ([read-field counters]) (read-field sb))))
    (cond [(null? commands) (snapshot 0)]
          [(and (= (length commands) 1) (= (fairplay-unit-cmd-ability-id (car commands)) ability)
                (equal? tags (sort (fairplay-unit-cmd-unit-tags (car commands)) <))) (snapshot 1)]
          [else (error 'retreat "unexpected selection ~a" commands)])))

(define (trial sizes n gap available)
  (define issue (make-issuer))
  (for ([k sizes] [i (in-naturals)])
    (define result (issue (+ 100 (* 48 i)) 1 k 'main-army (+ 36.0 (* 5 i)) profile))
    (unless (= 1 (car result))
      (error 'retreat "setup failed at ~a of ~a" i sizes)))
  (list (issue 800 9 n 'reinforce-staging 110.0 (if (zero? available) exhausted profile))
        (issue (+ 800 gap) 12 (- 5 n) 'reinforce-staging 118.0 profile)))

(define inputs (for/list ([row cases]) (take row 4)))
(unless (= 312 (length inputs) (length (remove-duplicates inputs)))
  (error 'retreat "unexpected case coverage"))
(define differences
  (for/list ([row cases]
             #:do [(match-define (list sizes n gap available first second) row)
                   (define actual (trial sizes n gap available))]
             #:unless (equal? (list first second) actual))
    (list row actual)))
(unless (null? differences)
  (error 'retreat "~a differences, first (Lean Racket) ~a" (length differences) (car differences)))
(printf "Verified ~a pairs of retreat requests.\n" (length cases))

;; Replay the sizes and times at the gate, omitting rejected singles.
;; Add a six-unit Move at 96 to check that the same retry can then pass.
(define issue (make-issuer))
(define (wing tick n [priority 2])
  (car (issue tick (if (= n 2) 9 12) n 'reinforce-staging 110.0 profile 16 priority)))
(define (main tick n x [ability 16] [priority 2])
  (unless (= 1 (car (issue tick 1 n 'main-army x profile ability priority)))
    (error 'retreat "missing main order at ~a" tick)))
(define trace
  (list (wing 32 2) (wing 40 2) (wing 48 2)
        (begin (main 64 5 40.0 23) (wing 64 2 1))
        (begin (main 72 4 22.0) (main 80 5 32.0) (main 88 5 42.0 16 1) (wing 92 3))
        (begin (main 96 6 26.0) (wing 100 3))))
(unless (equal? trace '(0 0 0 0 0 1))
  (error 'retreat "unexpected retry sequence ~a" trace))
(printf "Verified five denials and recovery on the next eligible retry.\n")
