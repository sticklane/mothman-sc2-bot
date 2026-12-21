#lang racket/base

(require "../perception/frame-perception.rkt")

(provide recall-passengers recall-radius confirm-recall! start-recall!
         (struct-out nexus-recall-decision)
         make-nexus-recall-decision nexus-recall-decision-ability-id
         nexus-recall-ready?)

(struct nexus-recall-decision
  (nexus-tag target-x target-y mode captured-tags captured-supply captured-value)
  #:transparent)

(define RECALL-DECISION-ABILITY-HT (make-weak-hasheq))

(define (make-nexus-recall-decision caster-tag tx ty mode ctags csup cval [ab-id 3757]) ; sc2-constant: 3757 EFFECT_MASSRECALL_NEXUS default
  (define dec (nexus-recall-decision caster-tag tx ty mode ctags csup cval))
  (hash-set! RECALL-DECISION-ABILITY-HT dec ab-id)
  dec)

(define (nexus-recall-decision-ability-id dec)
  (if (nexus-recall-decision? dec)
      (hash-ref RECALL-DECISION-ABILITY-HT dec 3757) ; sc2-constant: 3757 EFFECT_MASSRECALL_NEXUS
      3757)) ; sc2-constant: 3757 EFFECT_MASSRECALL_NEXUS

(define (nexus-recall-ready? frame last)
  (or (< frame last) (>= (- frame last) 2912))) ; sc2-constant: 130s global Nexus cooldown

(define (recall-radius ability)
  (if (= ability 142) 6.5 2.5)) ; sc2-constant: Mothership and Nexus Recall discs

;; The squad that motivates Recall may omit workers and support casters
;; inside the spell. Reserve them only when submitting the cast.
(define (recall-passengers fp decision hull)
  (define radius (recall-radius (nexus-recall-decision-ability-id decision)))
  (define tags '())
  (fp-grid-for-each-within
   (frame-perception-ally-all-grid fp)
   (nexus-recall-decision-target-x decision) (nexus-recall-decision-target-y decision)
   (+ radius 2.0) ; physics: broad phase includes large overlapping hulls
   (lambda (entry d2)
     (define reach (+ radius (hull (fp-entry-unit entry))))
     (when (and (<= d2 (* reach reach))
                (not (= (fp-entry-tag entry) (nexus-recall-decision-nexus-tag decision)))
                (not (memq (fp-entry-sym entry)
                           '(disruptor-phased adept-phase-shift interceptor oracle-stasis-trap))))
       (set! tags (cons (fp-entry-tag entry) tags))))
   #:include-bldgs? #f)
  tags)

;; A charge or a move already in progress can carry a unit out before
;; the spell takes hold. Recheck once, before the teleport itself.
(struct pending-recall (cast until decision tags))

(define (start-recall! scratch locks frame decision tags)
  (define until (+ frame 108)) ; sc2-constant: shimmer and arrival stun
  (for ([tag (in-list tags)]) (hash-set! locks tag until))
  (hash-set! scratch 'v2-confirm-recall (pending-recall frame until decision tags)))

(define (confirm-recall! scratch locks frame fp hull)
  (define pending (hash-ref scratch 'v2-confirm-recall #f))
  (when pending
    (define age (- frame (pending-recall-cast pending)))
    (unless (zero? age)
      (hash-remove! scratch 'v2-confirm-recall)
      (when (< 0 age 68) ; physics: only compare positions before arrival is possible
        (define inside
          (for/hasheqv ([tag (in-list (recall-passengers fp (pending-recall-decision pending) hull))])
            (values tag #t)))
        (for ([tag (in-list (pending-recall-tags pending))]
              #:when (and (not (hash-has-key? inside tag))
                          (equal? (hash-ref locks tag #f) (pending-recall-until pending))))
          (hash-remove! locks tag))))))
