#lang racket/base
;; Recompute every declarative decision from the normalized observation.
;; This checks policy semantics. Raw SC2 counts have separate fixture tests.
(require json
         "book-oracle.rkt"
         "../../../builds/evaluator.rkt"
         "../../../builds/registry.rkt"
         "../../../builds/schema.rkt")

(define (world-from book row)
  (define raw (hash-ref row 'world))
  (define (get k) (hash-ref raw k))
  (bo-eval-world (bo-playbook-race book) (opponent book)
                 (get 'frame) (get 'minerals) (get 'gas)
                 (get 'supply_used) (get 'supply_cap)
                 (get 'workers) (get 'ready_bases) (get 'total_bases)
                 (get 'ready_buildings) (get 'total_buildings)
                 (get 'live_units) (get 'produced_units)
                 (map string->symbol (get 'researched_upgrades))
                 (map string->symbol (get 'pending_upgrades))
                 (get 'natural_safe)))

(define (check report)
  (define rows (hash-ref report 'book_trace))
  (define end (hash-ref report 'end_tick))
  (define next-id (hash-ref (car rows) 'id))
  (define switches 0)
  (define handed-off #f)
  (for ([row (in-list rows)] [tick (in-range 0 (* 4 (length rows)) 4)])
    (define id (hash-ref row 'id))
    (define book (lookup-playbook-by-id id))
    (define signals (hash-ref row 'scouts))
    (define scouts (make-scouts (filter (lambda (k) (hash-ref signals k)) scout-keys)))
    (define world (world-from book row))
    (define front (evaluate-bo-step-front book world scouts))
    (define active (bo-front-result-active-playbook front))
    (unless (and (equal? id next-id) (not handed-off)
                 (= tick (hash-ref (hash-ref row 'world) 'frame))
                 (or (< tick end) (and (= tick end) (not (equal? (hash-ref report 'result) "Limit")))))
      (error 'check-books "invalid clock or transition at loop ~a" tick))
    (unless (equal? (front->json front) (hash-ref row 'front))
      (error 'check-books "loop ~a expected ~a got ~a" tick (front->json front) (hash-ref row 'front)))
    (define readiness
      (for/list ([step (in-list (bo-playbook-steps active))])
        (list (and (bo-step-trigger-ready? step world) #t)
              (and (bo-step-prereqs-ready? step world) #t))))
    (unless (equal? readiness (hash-ref row 'readiness))
      (error 'check-books "step readiness differs in ~a at loop ~a" id tick))
    (set! handed-off (bo-front-result-handoff-active? front))
    (set! next-id (symbol->string (bo-playbook-id active)))
    (unless (equal? next-id id) (set! switches (add1 switches))))
  (unless (or handed-off (>= (* 4 (length rows)) end))
    (error 'check-books "incomplete trace"))
  (hasheq 'rows (length rows) 'id (hash-ref (car rows) 'id)
          'switches switches 'handoff handed-off))

(module+ main
  (when (zero? (vector-length (current-command-line-arguments)))
    (error 'check-books "expected match report paths"))
  (for ([path (in-vector (current-command-line-arguments))])
    (write-json (check (call-with-input-file path read-json)))
    (newline)))
