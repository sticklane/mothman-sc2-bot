#lang racket/base

(require racket/list racket/math
         (only-in "../sc2-game-constants.rkt" SC2-BUILD-COMPLETE-PROGRESS)
         "../perception/frame-perception.rkt")

(provide cannon-pull-plan cannon-pull-groups attacking-target?)

(define (attack-target w)
  (and (or (eq? (hash-ref w 'order-ability-sym #f) 'attack)
           (memv (hash-ref w 'order-ability-id 0) '(23 24 25 3674))) ; physics: SC2 attack orders
       (hash-ref w 'order-target-id #f)))

(define (attacking-target? w tag)
  (eqv? (attack-target w) tag))

;; Use the previous defenders' observed orders, not the order in which
;; buildings arrived or a command that the attention controller might drop.
(define (cannon-pull-plan fp cannons pylons probes previous)
  (define (visible? e)
    (and (exact-positive-integer? (hash-ref e 'id #f))
         (eqv? (hash-ref e 'display-type 1) 1))) ; sc2-constant: Visible, not a fog snapshot
  (define votes (make-hasheqv))
  (for ([tag (in-list previous)])
    (define w (hash-ref (frame-perception-ally-by-tag fp) tag #f))
    (define target (and w (attack-target w)))
    (when target (hash-update! votes target add1 0)))
  (define (preferred? a b)
    (define ta (hash-ref a 'id))
    (define tb (hash-ref b 'id))
    (define na (hash-ref votes ta 0))
    (define nb (hash-ref votes tb 0))
    (define pa (hash-ref a 'build-progress 1.0))
    (define pb (hash-ref b 'build-progress 1.0))
    (cond [(not (= na nb)) (> na nb)]
          [(not (= pa pb)) (> pa pb)]
          [else (< ta tb)]))
  (define (focus xs)
    (and (pair? xs)
         (for/fold ([best (car xs)]) ([e (in-list (cdr xs))])
           (if (preferred? e best) e best))))
  (define live-pylons (filter visible? pylons))
  (define pylon (focus live-pylons))
  (define live-cannons (filter visible? cannons))
  (define probe (and (or pylon (pair? live-cannons)) (focus (filter visible? probes))))
  (define wall?
    (and pylon (pair? (cdr live-pylons))
         ;; Reinforce during construction. A completed wall alone should
         ;; not pull additional miners when the mineral line reopens.
         (or (< (hash-ref pylon 'build-progress 1.0) SC2-BUILD-COMPLETE-PROGRESS)
             (> (hash-ref votes (hash-ref pylon 'id) 0) 4))
         (fp-grid-ormap-within
          (frame-perception-enemy-all-grid fp) (hash-ref pylon 'x) (hash-ref pylon 'y)
          6.5 ; physics: Pylon power radius
          (lambda (ee _)
            (and (eq? (fp-entry-sym ee) 'pylon)
                 (visible? (fp-entry-unit ee))
                 (not (fp-entry-hallucination? ee))
                 (not (= (fp-entry-tag ee) (hash-ref pylon 'id))))))))
  ;; Against overlapping power, break one Pylon before changing targets.
  ;; A Pylon takes 40 shield hits and 50 hull hits from unupgraded workers.
  ;; At 1.07 s per hit a worker gets about 16 hits during an 18 s warp.
  (append (for/list ([e (in-list (sort live-cannons preferred?))])
            (cons e 4)) ; pro-data: existing four workers per unfinished Cannon
          (if pylon (list (cons pylon (if wall? 6 4))) '()) ; physics: ceil(90 / 16) for a wall
          (if probe (list (cons probe 1)) '()))) ; pro-data: one worker follows the builder

;; Fill a fresh Cannon group from unassigned workers first. If there are
;; too few, the Cannon still gets priority over a Pylon or Probe.
(define (cannon-pull-groups plan workers)
  (define active (for/hasheqv ([slot (in-list plan)]) (values (hash-ref (car slot) 'id) #t)))
  (for/fold ([left workers] [groups '()] #:result (reverse groups))
            ([slot (in-list plan)] #:break (null? left))
    (define target (car slot))
    (define tag (hash-ref target 'id))
    (define (rank w)
      (define current (attack-target w))
      (cond [(eqv? current tag) 0]
            [(hash-ref active current #f) 2]
            [else 1]))
    (define (distance w)
      (+ (sqr (- (hash-ref w 'x) (hash-ref target 'x)))
         (sqr (- (hash-ref w 'y) (hash-ref target 'y)))))
    (define ordered
      (sort left (lambda (a b)
                   (define ra (rank a))
                   (define rb (rank b))
                   (if (= ra rb) (< (distance a) (distance b)) (< ra rb)))))
    (define-values (group rest) (split-at ordered (min (cdr slot) (length left))))
    (values rest (cons (cons target group) groups))))
