#lang racket/base

(require racket/flonum
         "../perception/frame-perception.rkt")

(provide live-hazard-type live-hazard-radius disruptor-phased-fp-entry?
         GROUND-ONLY-HAZARD-SYMS AIR-ONLY-HAZARD-SYMS)

(define LIVE-HAZARD-EFFECT-SYMS
  (hasheq 'psi-storm #t 'psionic-storm #t
          'purification-nova #t 'disruptor-nova #t 'purification-nova-explosion #t
          'corrosive-bile #t 'blinding-cloud #t 'nuke-persistent #t
          'liberator-defender-zone #t 'liberator-defender-zone-setup #t
          'lurker-spines #t 'parasitic-bomb #t
          'guardian-shield #t))

(define GROUND-ONLY-HAZARD-SYMS
  (hasheq 'liberator-defender-zone #t 'liberator-defender-zone-setup #t
          'blinding-cloud #t 'purification-nova #t 'disruptor-nova #t
          'purification-nova-explosion #t 'lurker-spines #t 'baneling #t))

(define AIR-ONLY-HAZARD-SYMS
  (hasheq 'parasitic-bomb #t))

(define (effect-friendly-in-micro? ef)
  (or (eq? (hash-ref ef 'friendly? #f) #t)
      (let ([al (hash-ref ef 'alliance #f)])
        (or (eqv? al 1) (eqv? al 2) (eq? al 'self) (eq? al 'ally) ; physics: Alliance.Self and Alliance.Ally
            (equal? al "Self") (equal? al "Ally")))))

(define (default-hazard-effect-radius et)
  (case et
    [(liberator-defender-zone liberator-defender-zone-setup) 5.0] ; physics: 5.0t Liberator Defender Zone radius
    [(nuke-persistent) 8.0] ; physics: 8.0t Tactical Nuke blast radius
    [(parasitic-bomb) 3.0]  ; physics: 3.0t SC2 Parasitic Bomb air splash radius
    [(corrosive-bile) 1.5]  ; physics: 0.5t splash + 1.0t step buffer
    [else 2.0]))            ; physics: 2.0t Psi Storm / Blinding Cloud radius

(define (disruptor-phased-fp-entry? fe)
  (define sym (fp-entry-sym fe))
  (or (eq? sym 'disruptor-phased)
      (and (not (fp-entry-bldg? fe))
           (memq sym '(unknown unit other))
           (let ([u (fp-entry-unit fe)])
             (and (hash? u)
                  (or (equal? (hash-ref u 'unit_type #f) 733) ; physics: SC2 733 DisruptorPhased
                      (equal? (hash-ref u 'type-id #f) 733) ; physics: SC2 733 DisruptorPhased
                      (equal? (hash-ref u 'unit-type-id #f) 733))))))) ; physics: SC2 733 DisruptorPhased

(define (live-hazard-type ef)
  (define raw (hash-ref ef 'type (hash-ref ef 'name 'none)))
  (define kind
    (if (and (eq? raw 'none) (eqv? (hash-ref ef 'effect-id (hash-ref ef 'id 0)) 7)) ; sc2-constant: NukePersistent
        'nuke-persistent
        raw))
  (and (hash-ref LIVE-HAZARD-EFFECT-SYMS kind #f)
       (not (eq? kind 'guardian-shield))
       (not (and (effect-friendly-in-micro? ef)
                 (memq kind '(blinding-cloud liberator-defender-zone liberator-defender-zone-setup
                              parasitic-bomb lurker-spines))))
       kind))

(define (live-hazard-radius ef kind)
  (define r (hash-ref ef 'radius #f))
  (flmax 1.2 ; physics: minimum dodge radius
         (if (and (rational? r) (positive? r)) (exact->inexact r)
             (default-hazard-effect-radius kind))))
