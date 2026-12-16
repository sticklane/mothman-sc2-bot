#lang racket/base

(require racket/list
         racket/set
         (only-in "../sc2-common.rkt" safe-finite-real)
         "../perception/frame-perception.rkt"
         (only-in "tech-dag.rkt" tech-node-morph-parent))

(provide select-morph-parents)

;; The ledger has funded the order. Choose complete groups of real, ready
;; parents without taking another producer already claimed this step.
(define (select-morph-parents fp target count claimed bound visible? owners
                              #:storm-soon? [storm-soon? #f]
                              #:order-aids order-aids)
  (define-values (parent per-out) (tech-node-morph-parent target))
  (define (energy u) (safe-finite-real (hash-ref u 'energy 0.0) 0.0))
  (define (endangered? u)
    (define hp (safe-finite-real (hash-ref u 'hp (hash-ref u 'health 40.0)) 40.0))
    (define max-hp
      (safe-finite-real (hash-ref u 'max-hp (hash-ref u 'health-max (hash-ref u 'max-health 40.0))) 40.0))
    (< hp (* 0.40 (if (positive? max-hp) max-hp 40.0)))) ; physics: emergency merge below 40% HP
  (define (under-fire? a)
    (fp-grid-ormap-within
     (frame-perception-enemy-all-grid fp) (fp-entry-x a) (fp-entry-y a)
     12.0 ; physics: existing combat and armed structure exclusion radius
     (lambda (e _)
       (or (fp-entry-combat? e)
           (and (fp-entry-bldg? e)
                (memq (fp-entry-sym e)
                      '(photon-cannon missile-turret spore-crawler spine-crawler bunker planetary-fortress)))))))
  (define (eligible? a)
    (define sym (fp-entry-sym a))
    (define tag (fp-entry-tag a))
    (define u (fp-entry-unit a))
    (and (or (eq? sym parent) (and (eq? target 'archon) (eq? sym 'dark-templar)))
         (positive? tag) (not (fp-entry-bldg? a)) (fp-entry-ready-ally? a)
         (not (set-member? claimed tag))
         (or (memq target '(overseer overlord-transport))
             (and (eq? sym 'high-templar) (endangered? u))
             (and (or (not storm-soon?) (not (eq? sym 'high-templar))
                      (< (energy u) 50.0)) ; pro-data: preserve Storm energy
                  (not (memv 2324 (order-aids u))) ; sc2-constant: active Caustic Spray
                  (not (under-fire? a))))))
  (define (rank u)
    (define tag (hash-ref u 'id))
    (define access (cond [(set-member? bound tag) 0] [(visible? u) 1] [else 2]))
    (cond
      [(eq? target 'archon)
       (+ (* 1000 access) (energy u))] ; physics: access precedes the 200 energy range
      ;; Use selectable reserves before interrupting a runby. Keep the
      ;; raiders eligible if the remaining Zerglings require a camera move.
      [(eq? target 'baneling)
       (define raiding? (memq (hash-ref owners tag #f) '(harass-prong-a harass-prong-b)))
       (cond [(= access 2) (if raiding? 5 4)]
             [raiding? (+ 2 access)]
             [else access])]
      [else access]))
  (define ranked
    (sort (for/list ([a (in-vector (spatial-grid-entries (frame-perception-ally-all-grid fp)))]
                     #:when (and (eligible? a) (hash-has-key? (fp-entry-unit a) 'id)))
            (fp-entry-unit a))
          < #:key rank #:cache-keys? #t))
  (if (positive? per-out)
      (take ranked (* per-out (min count (quotient (length ranked) per-out))))
      '()))
