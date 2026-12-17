#lang typed/racket/base

(provide neutral-obstacle-kind reusable-obstacle-attacker?)

;; A standing tower drops a new blocker when destroyed. Only the trap
;; planner can decide when to bring it down. Debris is safe to clear.
;; Numeric IDs come from data/proto/unit_typeid.py. Live neutrals can
;; have a known ID even when their symbol is 'unknown.
(: neutral-obstacle-kind (-> Integer Symbol Boolean (U 'tower 'blocker False)))
(define (neutral-obstacle-kind id sym destructible?)
  (cond
    [(memv id '(588 589 590 591 609 610 663 664 882 2003 2004)) 'tower]
    [(memv id '(485 490 517 518 747 1999 2000)) 'blocker] ; fallen towers
    [(or (<= 364 id 377) (<= 624 id 631) (<= 634 id 653)
         (memv id '(312 475 486 487 613 658 836))) 'blocker]
    [(or (<= 472 id 474) (<= 602 id 605) (memv id '(149 656 657))
         (<= 559 id 564) (memv id '(798 2001 2002))) #f] ; walkable plates and push units
    [else
     (define name (string-downcase (symbol->string sym)))
     (cond
       [(regexp-match? #rx"unbuildable|plate|brick|mineral|vespene|geyser|xelnaga-tower|push-?unit" name) #f]
       [(regexp-match? #rx"debris" name) 'blocker]
       [(regexp-match? #rx"collapsible|rock-?tower" name) 'tower]
       [(or destructible? (regexp-match? #rx"destructible|rock" name)) 'blocker]
       [else #f])]))

;; Check before counting a group or selecting shooters. An attack by a
;; Baneling consumes it even when the target is a neutral structure.
(: reusable-obstacle-attacker? (-> Symbol Boolean))
(define (reusable-obstacle-attacker? sym)
  (not (memq sym '(baneling baneling-burrowed baneling-cocoon))))
