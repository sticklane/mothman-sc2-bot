#lang racket/base

(require racket/list
         racket/set
         (only-in "../sc2-common.rkt" safe-finite-real)
         "../perception/frame-perception.rkt"
         (only-in "tech-dag.rkt" tech-node-morph-parent))

(provide select-morph-parents
         reconcile-morph-parents!)

;; Reconcile previously emitted morphs with current orders before pricing
;; new batches. Completed units and cocoons already appear in counts.
(define (reconcile-morph-parents! fp frame counts slots claimed morphing ordered
                                  pending previous unit-sym)
  (define brood-tags (list->mutable-seteqv ordered))
  (for ([mp (in-list '((overseer . overlord)
                       (brood-lord . corruptor)
                       (lurker . hydralisk)
                       (ravager . roach)))])
    (define target (car mp))
    (define parent (cdr mp))
    (define current (hash-ref counts target 0))
    (define gained (- current (hash-ref previous target current)))
    (hash-set! previous target current)
    (define entries (hash-ref pending target '()))
    (when (pair? entries)
      (define transformed 0)
      (define waiting
        (for/list ([entry (in-list entries)]
                   #:when (and (pair? entry) (<= (- (cdr entry) 32) frame (cdr entry))) ; physics: 32 frames for morph confirmation
                   #:do [(define u (fp-ally-unit-by-tag fp (car entry)))]
                   #:when u
                   #:when (or (eq? parent (unit-sym u))
                              (begin (set! transformed (add1 transformed)) #f)))
          entry))
      ;; A Brood Lord arriving elsewhere cannot release a still-visible
      ;; Corruptor. Its own tag must change type, disappear or time out.
      (define kept
        (if (eq? target 'brood-lord)
            waiting
            (drop waiting (min (length waiting) (max 0 (- gained transformed))))))
      (if (pair? kept) (hash-set! pending target kept) (hash-remove! pending target))
      (cond [(eq? target 'brood-lord)
             (for ([entry (in-list kept)]) (set-add! brood-tags (car entry)))]
            [(pair? kept) (hash-set! counts target (+ current (length kept)))])))
  (for ([tag (in-set brood-tags)])
    (set-add! claimed tag)
    (set-add! morphing tag))
  (define used (set-count brood-tags))
  (when (positive? used)
    (hash-set! counts 'corruptor (max 0 (- (hash-ref counts 'corruptor 0) used)))
    (hash-set! counts 'brood-lord (+ (hash-ref counts 'brood-lord 0) used)))
  ;; Eggs contribute to composition but cannot defend or morph yet.
  (hash-set! slots 'corruptor (max 0 (- (fp-ally-count fp 'corruptor) used))))

;; The ledger has funded the order. Choose complete groups of real, ready
;; parents without taking another producer already claimed this step.
(define (select-morph-parents fp target count claimed bound visible? on-raid?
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
       (define raiding? (on-raid? tag))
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
