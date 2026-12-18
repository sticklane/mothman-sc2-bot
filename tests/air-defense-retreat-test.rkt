#lang racket/base
(require rackunit racket/list
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/tactics/squad-registry.rkt"
         "../lib/tactics/squad-micro.rkt"
         "../lib/tactics/squad-abilities.rkt"
         "../lib/tactics/order-ledger.rkt")

(define (unit tag sym x)
  (hasheq 'id tag 'tag tag 'type sym 'unit-type sym 'x x 'y 55.0
          'display-type 1 'hp 100.0 'max-hp 100.0 'build-progress 1.0
          'flying? (and (memq sym '(banshee phoenix observer viking-fighter)) #t)))

;; In a losing ground defense, two Phoenixes could safely reach detected
;; Banshees but followed the ground retreat after every firing order.
(define (orders #:off [off #f] #:ground [ground #t] #:cap [cap 3]
                #:raider [raider (hash-set (unit 100 'banshee 36.0) 'cloak 2)]
                #:support [support '()] #:structures [structures '()])
  (define reg (make-squad-registry))
  (define sid 'home-defense)
  (define sq (hash-ref (squad-registry-squads reg) sid))
  (define allies
    (append (list (unit 1 'phoenix 29.0) (unit 2 'phoenix 30.0)
                  (unit 3 'observer 30.0))
            (if ground (list (unit 4 'zealot 29.0) (unit 5 'stalker 31.0)) '())))
  (define tags (map (lambda (u) (hash-ref u 'id)) allies))
  (for ([t tags]) (hash-set! (squad-registry-tag-owner reg) t sid))
  (hash-set! (squad-registry-visited-sweep-pads reg) (cons 'defend-outnumbered-retreat sid) #t)
  (set-squad-record-state! sq 'retreat)
  (set-squad-record-anchor-x! sq 18.0)
  (set-squad-record-anchor-y! sq 55.0)
  (define fp
    (build-frame-perception 13172 allies (list (unit 8 'nexus 24.0))
                            (cons raider support) structures #:race 'Protoss))
  (step-squad-micro!
   reg (make-squad-ability-state) fp
   (list (squad-view sid 'retreat tags #f 30.0 55.0 9.0 #f))
   (make-default-fairplay-tactical-budget
    #:frame 13172 #:cam-x (if off 110.0 32.0) #:cam-y 55.0 #:camera-fixated? #t
    #:focused-squad-id sid #:max-onscreen-batches cap #:max-offscreen-batches 1)
   (make-order-ledger)))

(define (tags-for bs kind)
  (sort (append* (for/list ([b bs] #:when (eq? kind (tactical-command-batch-kind b)))
                   (tactical-command-batch-unit-tags b))) <))

(test-case "Only the wing intercepts while ground defenders pull back"
  (define bs (orders))
  (check-equal? (tags-for bs 'batch-attack-unit) '(1 2))
  (check-equal? (for/list ([b bs] #:when (eq? (tactical-command-batch-kind b) 'batch-attack-unit))
                  (tactical-command-batch-target-tag b)) '(100))
  (check-not-false (member 4 (tags-for bs 'batch-move)))
  (check-false (member 3 (tags-for bs 'batch-move)))
  (check-false (member 1 (tags-for bs 'batch-move))))

(test-case "A single click saves the ground line or engages with the isolated wing"
  (for ([off '(#t #f)])
    (define mixed (orders #:off off #:cap 1))
    (check-not-false (member 4 (tags-for mixed 'batch-move)))
    (check-false (member 3 (tags-for mixed 'batch-move)))
    (check-false (member 1 (tags-for mixed 'batch-move)))
    (define air (orders #:off off #:cap 1 #:ground #f))
    (check-equal? (tags-for air (if off 'batch-attack-pos 'batch-attack-unit)) '(1 2))))

(test-case "Enemy support or a lost contact restores withdrawal"
  (for ([off '(#f #t)])
    (define target (unit 100 'banshee 36.0))
    (for ([bs (list (orders #:off off #:support (list (unit 101 'marine 41.0)))
                    (orders #:off off #:support (list (unit 101 'marauder 34.0)))
                    (orders #:off off #:support (list (unit 101 'viking-fighter 43.0)))
                    (orders #:off off #:structures (list (unit 101 'missile-turret 43.0)))
                    (orders #:off off #:raider (hash-set target 'cloak 1))
                    (orders #:off off #:raider (hash-set target 'is-shimmer? #t))
                    (orders #:off off #:raider (unit 100 'banshee 52.0))
                    (orders #:off off #:raider (hash-set target 'snapshot? #t))
                    (orders #:off off #:raider (hash-set target 'display-type 2))
                    (orders #:off off #:raider (hash-set target 'hallucination #t)))])
      (check-not-false (member 1 (tags-for bs 'batch-move)))
      (check-equal? (tags-for bs 'batch-attack-unit) '())
      (check-equal? (tags-for bs 'batch-attack-pos) '()))))
