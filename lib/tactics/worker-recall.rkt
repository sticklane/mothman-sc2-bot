#lang racket/base

(require racket/list racket/math
         "../perception/frame-perception.rkt"
         "../sc2-game-constants.rkt"
         "recall-control.rkt"
         "recall-geometry.rkt")

(provide mineral-line-has-room? rescue-cohort? (struct-out stranded-line) choose-worker-recall)

;; Mineral defense owns routes and mining safety. Only report workers
;; when no other safe hall can be reached on foot.
(struct stranded-line (miners receivers) #:transparent)

;; Creator reselected ten Probes after Recall at IEM 2024 (3b0d7a42). Require
;; that many Probes inside one disc, not just on the same mineral line.
(define minimum-probes 10) ; pro-data: IEM 2024 Probe group
(define (mineral-line-has-room? th)
  (< (hash-ref th 'assigned-harvesters 0)
     (hash-ref th 'ideal-harvesters SC2-IDEAL-WORKERS-PER-MINERAL-LINE)))

(define (rescue-cohort? miners)
  (and (>= (length miners) minimum-probes)
       (eq? (hash-ref (car miners) 'type #f) 'probe)))

(define-values (_capture choose-disc)
  (make-recall-geometry (lambda (_) (unit-collision-radius 'probe))
                        (lambda (_) 1) (lambda (_) 50))) ; sc2-constant: Probe supply and minerals

(define (nova-clear? fp x y)
  (not (fp-grid-ormap-within
        (frame-perception-ally-all-grid fp) x y 14.0 ; physics: active Nova guard
        (lambda (e _d) (eq? (fp-entry-sym e) 'disruptor-phased)))))

;; Only refine an already authorized rescue. The decision counts stranded
;; Probes. The cast and stun filter include every passenger in the disc.
(define (include-escorts fp original hull)
  (define x (nexus-recall-decision-target-x original))
  (define y (nexus-recall-decision-target-y original))
  (define radius (recall-radius (nexus-recall-decision-ability-id original)))
  (define step (* 0.5 (unit-collision-radius 'probe))) ; geometry: half a Probe radius
  (define dx 0.0)
  (define dy 0.0)
  (define escorts '())
  (fp-grid-for-each-within
   (frame-perception-ally-all-grid fp) x y (+ radius step 2.0) ; physics: include overlapping hulls
   (lambda (e d2)
     (when (and (fp-entry-ready-ally? e) (fp-entry-combat? e)
                (not (fp-entry-air? e)) (not (fp-entry-true-worker? e)))
       (define reach (+ radius (hull (fp-entry-unit e))))
       (when (and (> d2 (sqr reach)) (<= d2 (sqr (+ reach step))))
         (set! dx (+ dx (- (fp-entry-x e) x)))
         (set! dy (+ dy (- (fp-entry-y e) y)))
         (set! escorts (cons (fp-entry-tag e) escorts)))))
   #:include-bldgs? #f)
  (define distance (sqrt (+ (sqr dx) (sqr dy))))
  (or (and (positive? distance)
           (let ([tx (+ x (* step (/ dx distance)))]
                 [ty (+ y (* step (/ dy distance)))])
             (define shifted (struct-copy nexus-recall-decision original [target-x tx] [target-y ty]))
             (define inside
               (for/hasheqv ([tag (in-list (recall-passengers fp shifted hull))])
                 (values tag #t)))
             (define (kept? tag) (hash-has-key? inside tag))
             (and (ormap kept? escorts)
                  (andmap kept? (nexus-recall-decision-captured-tags original))
                  (andmap kept? (recall-passengers fp original hull))
                  (nova-clear? fp tx ty)
                  shifted)))
      original))

(define (choose-worker-recall fp lines frame last bound
                              #:hull [hull (lambda (u) (unit-collision-radius (hash-ref u 'type)))])
  (and (pair? lines) (nexus-recall-ready? frame last)
       (for/fold ([best #f] [saved 0] #:result (and best (include-escorts fp best hull))) ([line (in-list lines)])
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
            (define direct (filter mineral-line-has-room? ready))
            (define candidates (if (pair? direct) direct ready))
            (define bound-ready (filter (lambda (n) (memv (hash-ref n 'id) bound)) candidates))
            (define caster
              (argmax (lambda (n) (- (hash-ref n 'ideal-harvesters SC2-IDEAL-WORKERS-PER-MINERAL-LINE)
                                     (hash-ref n 'assigned-harvesters 0)))
                      (if (pair? bound-ready) bound-ready candidates)))
            (define-values (x y tags supply value)
              (choose-disc miners '() 2.5 minimum-probes)) ; sc2-constant: Nexus Recall disc
            (if (and x (> supply saved)
                     (nova-clear? fp x y))
                (values (make-nexus-recall-decision (hash-ref caster 'id) x y 'worker-rescue tags supply value)
                        supply)
                (values best saved))]))))
