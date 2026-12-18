#lang racket/base

(provide (struct-out nexus-recall-decision)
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
