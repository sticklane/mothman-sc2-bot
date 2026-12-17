#lang racket/base

(provide rear-caster-type? caster-control-group-type?)

;; The launcher follows the firing line. Its projectile has separate steering.
(define (rear-caster-type? sym)
  (case sym
    [(viper infestor infestor-burrowed disruptor raven) #t]
    [else #f]))

;; The selection governor and the squad owner must agree on who travels
;; separately. Some members of this group have their own weapons or modes.
(define (caster-control-group-type? sym)
  (or (rear-caster-type? sym)
      (case sym
        [(high-templar ghost swarm-host swarm-host-mp swarm-host-burrowed swarm-host-burrowed-mp) #t]
        [else #f])))
