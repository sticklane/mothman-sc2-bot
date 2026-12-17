#lang racket/base

;; Choose the origin of funded Drones. A vacancy is a preference, never
;; a reason to spend, withhold production, or bypass camera access.
(require racket/list
         "../perception/frame-perception.rkt"
         (only-in "worker-saturation-policy.rkt" mineral-line-pressure))

(provide make-drone-larva-picker)

(struct candidate (tag access jobs))

(define (prefer? a b)
  (or (< (candidate-access a) (candidate-access b))
      (and (= (candidate-access a) (candidate-access b))
           (> (candidate-jobs a) (candidate-jobs b)))))

;; One picker per frame. The caller removes claimed producers before each
;; batch. Only Drones selected by this picker take up local mineral jobs.
(define (make-drone-larva-picker fp access-rank order-aids combat-unit-record?
                                 #:threat-until [threat-until #hasheqv()]
                                 #:evacuations [evacuations #hasheqv()]
                                 #:nukes [nukes '()])
  (define remaining (make-hasheqv))
  (define origins (make-hasheqv))
  (define (origin tag) (cdr (hash-ref origins tag '(+inf.0 . #f))))
  (define (use-job! tag)
    (define tid (origin tag))
    (define jobs (hash-ref remaining tid 0))
    (when (positive? jobs) (hash-set! remaining tid (sub1 jobs))))

  (for ([hall (in-list (frame-perception-ally-completed-ths fp))]
        #:when (and (exact-positive-integer? (hash-ref hall 'id #f))
                    (real? (hash-ref hall 'x #f)) (real? (hash-ref hall 'y #f))))
    (define tid (hash-ref hall 'id))
    (define x (hash-ref hall 'x))
    (define y (hash-ref hall 'y))
    (define-values (inner outer _workers) (mineral-line-pressure fp x y combat-unit-record?))
    (define danger?
      (or (positive? inner) (positive? outer)
          (hash-has-key? evacuations tid)
          (< (frame-perception-frame fp) (hash-ref threat-until tid 0))
          (for/or ([pt (in-list nukes)])
            (define dx (- x (car pt)))
            (define dy (- y (cdr pt)))
            (<= (+ (* dx dx) (* dy dy)) 169.0)))) ; physics: 13 tile nuke alert
    (define ideal (hash-ref hall 'ideal-harvesters 0))
    (define assigned (hash-ref hall 'assigned-harvesters #f))
    (hash-set! remaining tid
               (cond [danger? -1] ; governor-param: avoid even behind a full safe base
                     [(and (real? ideal) (real? assigned)) (max 0 (- ideal assigned))]
                     [else 0]))
    ;; Resolve overlapping spawn rings once, so one Egg never covers two jobs.
    (fp-grid-for-each-within
     (frame-perception-ally-all-grid fp) x y 7.5 ; physics: Hatchery Larva/Egg ring
     (lambda (e d2)
       (when (and (memq (fp-entry-sym e) '(larva egg))
                  (positive? (fp-entry-tag e)) (not (fp-entry-hallucination? e)))
         (define tag (fp-entry-tag e))
         (define old (hash-ref origins tag #f))
         (when (or (not old) (< d2 (car old)))
           (hash-set! origins tag (cons d2 tid)))))))
  (for ([tag (in-hash-keys origins)])
    (when (memv 1342 (order-aids (fp-ally-unit-by-tag fp tag))) ; sc2-constant: TRAIN_DRONE
      (use-job! tag)))

  (lambda (available count)
    ;; Inputs already use access then main distance. Give successive larvae
    ;; at each base diminishing priority. Stable ties retain that input order.
    (define offered (make-hasheqv))
    (define ranked
      (for/list ([tag (in-list available)])
        (define lu (fp-ally-unit-by-tag fp tag))
        (define tid (origin tag))
        (define jobs (hash-ref remaining tid 0))
        (define prior (hash-ref offered tid 0))
        (hash-set! offered tid (add1 prior))
        (candidate tag (if lu (access-rank lu) 1)
                   (if (positive? jobs) (max 0 (- jobs prior)) jobs))))
    (for/list ([c (in-list (sort ranked prefer?))] [i (in-range count)])
      (use-job! (candidate-tag c))
      (candidate-tag c))))
