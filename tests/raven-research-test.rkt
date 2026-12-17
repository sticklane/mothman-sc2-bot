#lang racket/base
(require rackunit
         "../lib/tactics/pro-spellcaster-micro.rkt"
         (only-in "../lib/sc2-protobuf-ws.rkt"
                  sc2-data sc2-data-entry sc2-ability-data-entry
                  register-sc2-response-data! sc2-id->upgrade-symbol))

;; Exercise the same live catalog and player upgrades that feed a ladder match.
(define (catalog! upgrades [available? #t])
  (register-sc2-response-data!
   (sc2-data (list (sc2-ability-data-entry 3747 "RavenScramblerMissile" available?)
                   (sc2-ability-data-entry 3753 "RavenShredderMissile" #t))
             '() upgrades '() '())))

(define (unit id type x y)
  (hasheq 'type type 'id id 'hp 140 'max-hp 140 'x x 'y y
          'energy 120 'flying? (memq type '(raven tempest))))
(define allies
  (cons (unit 1 'raven 85.0 80.0)
        (for/list ([i (in-range 4)]) (unit (+ 10 i) 'marine 81.0 (+ 79.0 (* 0.5 i))))))
(define enemies (list (unit 21 'tempest 94.0 80.0) (unit 22 'tempest 94.5 81.0)))
(define (plan upgrades)
  (map spell-directive-ability
       (plan-terran-spellcaster-micro allies enemies
                                      #:researched-upgrades upgrades #:current-frame 7000)))

(module+ test
  (define matrix '(interference-matrix))
  (define missile '(anti-armor-missile))
  (check-equal? (plan '()) matrix "standalone simulation")
  (for ([id '(299 300)] [other '(300 299)] [name '("SunderingImpact" "MicrobialShroud")])
    (define data (list (sc2-data-entry id "InterferenceMatrix") (sc2-data-entry other name)))
    (catalog! data)
    (check-equal? (plan '()) missile "no research")
    (check-equal? (plan '(15 16 17)) missile "unrelated infantry upgrades")
    (check-equal? (plan '(807)) missile "the research command is not a completed upgrade")
    (check-equal? (plan (list other)) missile "shifted ID belongs to another upgrade")
    (check-equal? (plan (list id)) matrix)
    (check-equal? (plan (list (sc2-id->upgrade-symbol id))) matrix)
    (catalog! data #f)
    (check-equal? (plan '(interference-matrix)) missile "spell disabled by the live catalog"))
  (catalog! '())
  (check-equal? (plan '(15 16 17)) matrix "ruleset with innate Matrix"))
