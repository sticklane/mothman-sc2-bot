#lang racket/base

(require rackunit
         "../lib/tactics/pro-spellcaster-micro.rkt"
         (only-in "../lib/perception/frame-perception.rkt" build-frame-perception)
         (only-in "../lib/sc2-game-constants.rkt"
                  register-sc2-live-ability-availability!
                  set-sc2-live-data-loaded! reset-sc2-live-availability-tables!))

(define (unit tag sym x y)
  (hasheq 'type sym 'id tag 'x x 'y y 'hp 100 'max-hp 100 'energy 120
          'flying (and (memq sym '(raven viking-fighter carrier interceptor)) #t)))
(define allies
  (cons (unit 1 'raven 80.0 80.0)
        (for/list ([id (in-range 2 8)])
          (unit id 'viking-fighter 81.0 (+ 77.0 (- id 2))))))
(define (group sym n)
  (for/list ([i (in-range n)])
    (unit (+ 100 i) sym (+ 85.0 (* 0.4 (modulo i 5))) (+ 79.0 (* 0.4 (quotient i 5))))))
(define carrier (unit 11 'carrier 89.5 80.0))
(define stalker (unit 12 'stalker 85.0 80.0))
(define (missiles enemies fp?)
  (define fp (and fp? (build-frame-perception 4000 allies '() enemies '() #:race 'Terran)))
  (for/list ([d (in-list (plan-terran-spellcaster-micro
                          allies enemies #:perception fp #:current-frame 4000
                          #:interference-matrix-researched? #f))]
             #:when (eq? (spell-directive-ability d) 'anti-armor-missile))
    (spell-directive-target-tag d)))

(module+ test
  ;; Exercise the small list, spatial index and perception grid paths.
  (for* ([fp? '(#f #t)] [n '(4 12 24)])
    (define swarm (group 'interceptor n))
    (check-equal? (missiles swarm fp?) '() "no missile at returning Interceptors")
    (check-equal? (missiles (cons carrier swarm) fp?) '(11) "keep the reachable Carrier")
    (check-equal? (missiles (cons stalker swarm) fp?) '() "one Stalker is not a group")
    (check-equal? (length (missiles (group 'marine n) fp?)) 1 "retain real groups"))
  (set-sc2-live-data-loaded! #t)
  (register-sc2-live-ability-availability! 3753 #f)
  (check-equal? (missiles (list carrier) #t) '() "disabled ability")
  (reset-sc2-live-availability-tables!))
