#lang racket/base

(require racket/list
         racket/set
         (only-in "../sc2-common.rkt" safe-finite-real)
         (only-in "../sc2-game-constants.rkt"
                  SC2-TACTICAL-ARENA-CLUSTER-RADIUS SC2-TACTICAL-ARENA-ENGAGE-RADIUS
                  sc2-unit-can-attack-ground?)
         "../perception/frame-perception.rkt"
         (only-in "tech-dag.rkt" tech-node-morph-parent))

(provide select-morph-parents
         record-ordered-parent!
         reconcile-morph-parents!)

(define (morph-exposed? fp parent x y)
  ;; A Lurker egg is stationary for 18 seconds. Include ground attackers
  ;; in the engagement even if they have not reached the squad cluster.
  (define close SC2-TACTICAL-ARENA-CLUSTER-RADIUS)
  (case parent
    [(corruptor) (fp-enemy-aa-within? fp x y close)]
    [else
     (fp-grid-ormap-within
      (frame-perception-enemy-all-grid fp) x y
      (if (eq? parent 'hydralisk) SC2-TACTICAL-ARENA-ENGAGE-RADIUS close)
      (lambda (e d2)
        (cond
          [(fp-entry-bldg? e)
           (and (<= d2 (* close close))
                (memq (fp-entry-sym e)
                      '(photon-cannon missile-turret spore-crawler spine-crawler bunker planetary-fortress)))]
          [else
           (and (fp-entry-combat? e)
                (or (<= d2 (* close close)) (sc2-unit-can-attack-ground? (fp-entry-sym e))))])))]))

(define (candidate-key parent)
  (if (eq? parent 'hydralisk) 'lurker-morph-capacity 'brood-lord-morph-capacity))

(define (record-ordered-parent! ordered sym u order-aids)
  (define ability
    (case sym
      [(corruptor) 1372] ; sc2-constant: MORPH_BROODLORD
      [(hydralisk) 2332] ; sc2-constant: MORPH_LURKER
      [else #f]))
  (when ability
    (define aids (order-aids u))
    (cond
      [(memv ability aids)
       (hash-update! ordered sym (lambda (tags) (cons (hash-ref u 'id 0) tags)) '())]
      [(not (memv 2324 aids)) ; sc2-constant: active Caustic Spray
       (hash-update! ordered (candidate-key sym) (lambda (us) (cons u us)) '())])))

;; Reconcile previously emitted morphs with current orders before pricing
;; new batches. Completed units and cocoons already appear in counts.
(define (reconcile-morph-parents! fp frame counts slots claimed morphing ordered
                                  pending previous unit-sym)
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
    (define anti-air? (memq parent '(corruptor hydralisk)))
    (define transformed 0)
    (define waiting
      (for/list ([entry (in-list entries)]
                 #:when (and (pair? entry) (<= (- (cdr entry) 32) frame (cdr entry))) ; physics: 32 frames for morph confirmation
                 #:do [(define u (fp-ally-unit-by-tag fp (car entry)))]
                 #:when u
                 #:when (or (eq? parent (unit-sym u))
                            (begin (set! transformed (add1 transformed)) #f)))
        entry))
    ;; A result elsewhere cannot release an anti-air parent whose own
    ;; tag is still visible. Wait for transformation, death or timeout.
    (define kept
      (if anti-air?
          waiting
          (drop waiting (min (length waiting) (max 0 (- gained transformed))))))
    (when (pair? entries)
      (if (pair? kept) (hash-set! pending target kept) (hash-remove! pending target)))
    (cond
      [anti-air?
       (define tags (remove-duplicates (append (hash-ref ordered parent '()) (map car kept)) eqv?))
       (for ([tag (in-list tags)])
         (set-add! claimed tag)
         (set-add! morphing tag))
       (define used (length tags))
       (when (positive? used)
         (hash-set! counts parent (max 0 (- (hash-ref counts parent 0) used)))
         (hash-set! counts target (+ current used)))
       ;; Eggs contribute to composition but cannot defend or morph yet.
       (define live (max 0 (- (fp-ally-count fp parent) used)))
       (hash-set! slots parent live)
       ;; Exposed fighters still provide anti-air cover. Apply this cap
       ;; after the ledger accounts for the shared escort requirement.
       (when (positive? live)
         (define key (candidate-key parent))
         (define available
           (for/sum ([u (in-list (hash-ref ordered key '()))]
                     #:do [(define id (hash-ref u 'id 0))]
                     #:when (and (positive? id) (not (set-member? claimed id)))
                     #:unless (morph-exposed? fp parent (hash-ref u 'x 0.0) (hash-ref u 'y 0.0)))
             1))
         (when (< available live) (hash-set! slots key available)))]
      [(pair? kept) (hash-set! counts target (+ current (length kept)))])))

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
                  (not (morph-exposed? fp sym (fp-entry-x a) (fp-entry-y a)))))))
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
