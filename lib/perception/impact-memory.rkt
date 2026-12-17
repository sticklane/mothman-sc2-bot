#lang racket/base

(require (only-in "../sc2-game-constants.rkt" SC2-SECONDS->FRAMES))
(provide make-impact-memory reset-impact-memory! with-pending-impacts!)

;; Native replay 5210597, sampled every four loops. The markers last appeared
;; at 13037 and 13065. Damage landed at 13055 and 13083 respectively.
(define BILE-TAIL (SC2-SECONDS->FRAMES 0.8)) ; physics: 18 loops from last warning to hit
(struct impact-memory (frame shots) #:mutable)
(struct shot (key seen effect))

(define (make-impact-memory) (impact-memory 0 null))
(define (reset-impact-memory! m)
  (set-impact-memory-frame! m 0)
  (set-impact-memory-shots! m null))

;; Consume only fresh, sanitized observations. Never refresh a shot from its
;; predicted tail. Keep observation order stable when several shots overlap.
(define (with-pending-impacts! m obs)
  (define frame (hash-ref obs 'frame))
  (when (< frame (impact-memory-frame m)) (reset-impact-memory! m))
  (set-impact-memory-frame! m frame)
  (define effects (hash-ref obs 'effects null))
  (define prior (impact-memory-shots m))
  (cond
    [(and (null? effects) (null? prior)) obs]
    [else
     (define seen (make-hash))
     (define fresh
       (for/list ([e (in-list effects)]
                  #:when (eq? (hash-ref e 'type #f) 'corrosive-bile)
                  #:do [(define key (list (hash-ref e 'owner #f) (hash-ref e 'alliance #f)
                                          (hash-ref e 'x) (hash-ref e 'y)))]
                  #:unless (hash-has-key? seen key))
         (hash-set! seen key #t)
         (shot key frame e)))
     (define pending
       (for/list ([s (in-list prior)]
                  #:when (and (<= (- frame (shot-seen s)) BILE-TAIL)
                              (not (hash-has-key? seen (shot-key s)))))
         s))
     (set-impact-memory-shots! m (append fresh pending))
     (if (null? pending) obs
         (hash-set obs 'effects (append effects (map shot-effect pending))))]))
