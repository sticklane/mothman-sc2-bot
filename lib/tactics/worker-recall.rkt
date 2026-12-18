#lang racket/base

(require racket/list
         "../perception/frame-perception.rkt"
         "../sc2-game-constants.rkt"
         "recall-control.rkt"
         "recall-geometry.rkt")

(provide rescue-cohort? (struct-out stranded-line) choose-worker-recall)

;; Mineral defense owns routes and mining safety. Only report workers
;; when no other safe hall can be reached on foot.
(struct stranded-line (miners receivers) #:transparent)

;; Creator reselected ten Probes after Recall at IEM 2024 (3b0d7a42). Require
;; that many Probes inside one disc, not just on the same mineral line.
(define minimum-probes 10) ; pro-data: IEM 2024 Probe group
(define (rescue-cohort? miners)
  (and (>= (length miners) minimum-probes)
       (eq? (hash-ref (car miners) 'type #f) 'probe)))

(define-values (_capture choose-disc)
  (make-recall-geometry (lambda (_) (unit-collision-radius 'probe))
                        (lambda (_) 1) (lambda (_) 50))) ; sc2-constant: Probe supply and minerals

(define (choose-worker-recall fp lines frame last bound)
  (and (pair? lines) (nexus-recall-ready? frame last)
       (for/fold ([best #f] [saved 0] #:result best) ([line (in-list lines)])
         (define miners (stranded-line-miners line))
         (define ready
           (filter
            (lambda (n)
              (and (eq? (sc2-canonical-structure-sym (hash-ref n 'type 'unknown)) 'nexus)
                   (>= (hash-ref n 'build-progress 1.0) SC2-BUILD-COMPLETE-PROGRESS)
                   (>= (hash-ref n 'energy 0) 50) ; sc2-constant: Nexus Recall energy
                   (not (fp-grid-ormap-within
                         (frame-perception-enemy-all-grid fp) (hash-ref n 'x) (hash-ref n 'y)
                         16.0 (lambda (_e _d) #t))))) ; physics: Recall landing perimeter
            (stranded-line-receivers line)))
         (cond
           [(null? ready) (values best saved)]
           [else
            (define bound-ready (filter (lambda (n) (memv (hash-ref n 'id) bound)) ready))
            (define caster
              (argmax (lambda (n) (- (hash-ref n 'ideal-harvesters SC2-IDEAL-WORKERS-PER-MINERAL-LINE)
                                     (hash-ref n 'assigned-harvesters 0)))
                      (if (pair? bound-ready) bound-ready ready)))
            (define-values (x y tags supply value)
              (choose-disc miners '() 2.5 minimum-probes)) ; sc2-constant: Nexus Recall disc
            (if (and x (> supply saved)
                     (not (fp-grid-ormap-within
                           (frame-perception-ally-all-grid fp) x y 14.0 ; physics: active Nova guard
                           (lambda (e _d) (eq? (fp-entry-sym e) 'disruptor-phased)))))
                (values (make-nexus-recall-decision (hash-ref caster 'id) x y 'worker-rescue tags supply value)
                        supply)
                (values best saved))]))))
