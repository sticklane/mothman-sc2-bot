#lang racket/base
(require racket/list "fairplay-types.rkt")
(provide filter-intents-by-recall-stun)

;; Reserve passengers for this batch only when a cast is submitted.
;; A camera bid alone must leave the walking escape intact. The persistent
;; lock starts only after the governor reports a matching point command.
(define (filter-intents-by-recall-stun intents stun-ht loop #:passengers [passengers '()])
  (when (hash? stun-ht)
    (for ([k (in-list (hash-keys stun-ht))] #:when (<= (hash-ref stun-ht k) loop))
      (hash-remove! stun-ht k)))
  (define (free? tag)
    (not (or (memv tag passengers) (and (hash? stun-ht) (hash-has-key? stun-ht tag)))))
  (if (and (null? passengers) (or (not (hash? stun-ht)) (hash-empty? stun-ht)))
      intents
      (filter-map
       (lambda (ic)
         (cond
           [(memv (intent-cmd-ability-id ic) '(3757 142)) ic] ; sc2-constant: Nexus and Mothership Recall
           [else
            (define tags (filter free? (intent-cmd-unit-tags ic)))
            (and (pair? tags) (struct-copy intent-cmd ic [unit-tags tags]))]))
       intents)))
