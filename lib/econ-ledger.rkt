#lang racket/base

;; =============================================================================
;; `#lang sc-bot` AST Build-Order Combinator Compatibility Shim (`lib/econ-ledger.rkt`)
;;
;; Minimal AST grade combinator shim required by `bots/Mothman-{P,T,Z,R}.rkt`
;; (`def-posture #:build (seq>> (bo-step ...))`). All runtime resource accounting,
;; forward feasibility slack, and macro execution live in `lib/macro/`.
;; =============================================================================

(require racket/list
         racket/match
         "../compiler/syntax.rkt")

(provide (struct-out bo-node)
         bo-step
         seq>>
         par||
         auto-supply
         saturate-bases
         compile-build-order
         build-order-grade)

(struct bo-node (kind op children grade) #:transparent)

(define (bo-step op [minerals 50] [gas 0] [supply 1] [cap 'One]) ; physics: default worker cost
  (bo-node 'primitive op '()
           (sc-grade cap minerals gas supply 1 'fixated 'visible-only)))

(define (seq>> . nodes)
  (define valid (filter values nodes))
  (cond
    [(null? valid) (bo-node 'empty '(noop) '() grade-zero)]
    [(null? (cdr valid)) (car valid)]
    [else
     (define total-grade
       (foldl (lambda (n acc) (grade-seq acc (bo-node-grade n)))
              grade-zero
              valid))
     (bo-node 'seq '(seq) valid total-grade)]))

(define (par|| . nodes)
  (define valid (filter values nodes))
  (cond
    [(null? valid) (bo-node 'empty '(noop) '() grade-zero)]
    [(null? (cdr valid)) (car valid)]
    [else
     (define total-grade
       (foldl (lambda (n acc) (grade-par acc (bo-node-grade n)))
              grade-zero
              valid))
     (bo-node 'par '(par) valid total-grade)]))

(define (auto-supply race node)
  (define supply-bldg
    (case race
      [(Zerg zerg)       (bo-step '(train overlord) 100 0 0 'One)] ; physics: Overlord 100M
      [(Protoss protoss) (bo-step '(build pylon) 100 0 0 'One)]    ; physics: Pylon 100M
      [(Terran terran)   (bo-step '(build supply-depot) 100 0 0 'One)] ; physics: Depot 100M
      [else              (bo-step '(train overlord) 100 0 0 'One)]))
  (define g (bo-node-grade node))
  (if (> (sc-grade-supply g) 0)
      (seq>> supply-bldg node)
      node))

(define (saturate-bases race num-bases)
  (define worker-sym
    (case race
      [(Zerg zerg) 'drone]
      [(Protoss protoss) 'probe]
      [(Terran terran) 'scv]
      [else 'drone]))
  (define steps
    (for/list ([_i (in-range (max 1 (* 3 num-bases)))]) ; physics: 3 workers per geyser batch
      (bo-step (list 'train worker-sym) 50 0 1 'One)))
  (apply seq>> steps))

(define (compile-build-order node)
  (match node
    [(bo-node 'empty _ _ _) '()]
    [(bo-node 'primitive op _ _) (list op)]
    [(bo-node (or 'seq 'par) _ children _)
     (append-map compile-build-order children)]
    [(? list? xs) xs]
    [_ (list node)]))

(define (build-order-grade node)
  (if (bo-node? node)
      (bo-node-grade node)
      (derive-grades-from-bot-ast node)))
