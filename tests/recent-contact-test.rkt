#lang racket/base
(require rackunit racket/list
         "../lib/opponent-world-model.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/tactics-engine.rkt"
         (only-in "../lib/sc2-protobuf-ws.rkt" sc2-image-grid))

(define (unit tag x y [type 'zealot])
  (hasheq 'id tag 'type type 'hp 100.0 'shield 50.0
          'x x 'y y 'z 8.0 'build-progress 1.0))

(define (observe! model frame units #:clear? [clear? #f] #:dead [dead '()] #:cells [cells #f])
  (void (step-opponent-world-model!
         model (hasheq 'frame frame 'enemy-race 'Protoss 'our-race 'Protoss
                       'enemy-units units 'dead-unit-tags dead
                       'visibility-grid (sc2-image-grid 8 200 200 (or cells (make-bytes 40000 (if clear? 2 1))) #f #t)))))

(define screen (unit 1 86.0 98.0))
(define (support x [y 102.0])
  (for/list ([i (in-range 12)]) (unit (+ 2 i) (+ x (modulo i 2)) (+ y (quotient i 2)))))
(define army
  (for/list ([i (in-naturals 100)] [y '(76.0 82.0 85.0 80.0 69.0 95.0 81.0 71.0 79.0
                                        68.0 74.0 69.0 72.0 83.0 73.0 70.0 84.0)])
    (unit i 84.0 y)))
(define halls (list (unit 200 124.0 48.0 'nexus) (unit 201 90.0 76.0 'nexus)))
(define intent
  (make-default-macro-tactical-intent
   #:primary-objective-xy '(36.0 . 160.0)
   #:defend-bases-xy '((124.0 . 48.0) (90.0 . 76.0))))
(define (step! engine model frame enemies #:clear? [clear? #f] #:cells [cells #f])
  (observe! model frame enemies #:clear? clear? #:cells cells)
  (define fp (build-frame-perception frame army halls enemies '()
                                     #:race 'Protoss #:supply-used 80 #:supply-cap 100))
  (define result
    (step-tactics-engine! engine fp model intent
                          (make-default-fairplay-tactical-budget
                           #:frame frame #:cam-x 84.0 #:cam-y 90.0
                           #:assigned-control-groups (hasheq 'main-army 1 'home-defense 2))))
  (define squad (argmax (lambda (v) (length (squad-view-unit-tags v)))
                        (tactics-step-result-squad-views result)))
  (define verdict (squad-view-verdict squad))
  ;; The simulator may use a last position. A targeted command must
  ;; still name an enemy that is visible now.
  (for ([b (in-list (tactics-step-result-command-batches result))]
        #:when (eq? (tactical-command-batch-kind b) 'batch-attack-unit))
    (check-not-false (fp-enemy-unit-by-tag fp (tactical-command-batch-target-tag b))))
  (list (squad-view-state squad) (sim-verdict-trade-ratio verdict)
        (map tactical-command-batch-kind (tactics-step-result-command-batches result))))

(test-case "the front unit of a column is not a lone raider"
  (define engine (make-tactics-engine-state))
  (define model (make-opponent-world-model 'Protoss))
  (define first (step! engine model 11040 (cons screen (support 86.0))))
  (step! engine model 11048 '())
  (for ([frame '(11064 11080 11124)])
    (define partial (step! engine model frame (list screen)))
    (check-equal? (length (owm-recent-hidden-contacts model frame)) 12)
    (check-equal? (car partial) 'regroup)
    (check-= (cadr partial) (cadr first) 0.01)
    (check-equal? (caddr partial) '(batch-move)))
  ;; The same apparent fight four loops later has no local support left.
  (define lone (step! engine model 11128 (list screen)))
  (check-equal? (car lone) 'commit)
  (check-true (> (cadr lone) (cadr first)))
  (check-equal? (caddr lone) '(batch-attack-unit)))

(test-case "ordinary sight of the ground cannot clear cloaked support for an attack"
  (define engine (make-tactics-engine-state))
  (define model (make-opponent-world-model 'Protoss))
  (define group
    (for/list ([u (in-list (take (support 86.0) 6))])
      (hash-set u 'type 'dark-templar)))
  (step! engine model 11040 (cons screen group))
  (define covered (step! engine model 11064 (list screen) #:clear? #t))
  (check-equal? (car covered) 'regroup)
  (check-equal? (caddr covered) '(batch-move))
  (define alone (step! engine model 11184 (list screen) #:clear? #t))
  (check-equal? (car alone) 'commit)
  (check-equal? (caddr alone) '(batch-attack-unit)))

(test-case "a distant group cannot prevent an intercept"
  (define engine (make-tactics-engine-state))
  (define model (make-opponent-world-model 'Protoss))
  (step! engine model 11040 (cons screen (support 158.0)))
  (define local (step! engine model 11064 (list screen)))
  (check-equal? (length (owm-recent-hidden-contacts model 11064)) 12)
  (check-equal? (car local) 'commit)
  (check-equal? (caddr local) '(batch-attack-unit)))

(test-case "intercept at the Nexus with the same remembered support"
  (define engine (make-tactics-engine-state))
  (define model (make-opponent-world-model 'Protoss))
  (define raider (unit 1 86.0 81.0))
  (step! engine model 11040 (cons raider (support 86.0 87.0)))
  (step! engine model 11048 '())
  (define local (step! engine model 11064 (list raider)))
  (check-equal? (length (owm-recent-hidden-contacts model 11064)) 12)
  (check-equal? (car local) 'commit)
  (check-equal? (caddr local) '(batch-attack-unit)))

(test-case "sightings expire by travel distance and clear permanently after fresh vision"
  (define model (make-opponent-world-model 'Protoss))
  (observe! model 100 (list screen (unit 2 84.0 100.0 'zergling)
                            (unit 3 84.0 98.0 'probe)
                            (hash-set (unit 4 84.0 100.0) 'is-hallucination #t)
                            (hash-set (unit 5 84.0 100.0) 'display-type 2)))
  (observe! model 112 '())
  (define snapshot (opponent-world-model-last-summary model))
  (check-equal? (length (owm-recent-hidden-contacts model 112)) 2)
  (observe! model 156 '())
  (check-equal? (length (owm-recent-hidden-contacts snapshot 112)) 2)
  (check-equal? (owm-recent-hidden-contacts snapshot 156) '())
  (check-equal? (owm-recent-hidden-contacts model 156) (list screen))
  (observe! model 160 '() #:clear? #t)
  (observe! model 164 '())
  (check-equal? (owm-recent-hidden-contacts model 164) '())
  (check-true (hash-has-key? (opponent-world-model-known-units model) 1)))

(test-case "a cloaking attacker can disappear over visible terrain"
  (define model (make-opponent-world-model 'Terran))
  (define raid (unit 3 86.0 98.0 'banshee))
  (define turret (unit 4 85.0 98.0 'missile-turret))
  (define scan (hasheq 'effect-id 6 'alliance 1 'x 87.0 'y 98.0 'radius 4.0))
  (define (vanish #:effects [effects '()] #:structures [structures '()] #:units [units '()])
    (observe! model 100 (list raid screen))
    (step-opponent-world-model!
     model (hasheq 'frame 104 'enemy-race 'Terran 'our-race 'Terran
                   'enemy-units '() 'ally-buildings structures 'ally-units units 'effects effects
                   'visibility-grid (sc2-image-grid 8 200 200 (make-bytes 40000 2) #f #t)))
    (owm-recent-hidden-contacts model 104))
  (check-equal? (vanish) (list raid))
  (observe! model 200 '() #:clear? #t)
  (check-equal? (owm-recent-hidden-contacts model 200) '())
  (check-equal? (vanish #:effects (list (hash-set scan 'alliance 4))) (list raid))
  (check-equal? (vanish #:effects (list (hash-set scan 'x 91.0))) (list raid))
  (check-equal? (vanish #:effects (list scan)) '())
  (observe! model 108 '())
  (check-equal? (owm-recent-hidden-contacts model 108) '())
  (check-equal? (vanish #:structures (list (hash-set turret 'build-progress 0.8))) (list raid))
  (check-equal? (vanish #:structures (list turret)) '())
  (check-equal? (vanish #:structures (list (hash-set (unit 4 85.0 98.0 'photon-cannon)
                                                      'powered? #f))) (list raid))
  (check-equal? (vanish #:units (list (hash-set (unit 4 90.0 98.0 'observer)
                                                 'is-hallucination #t))) (list raid))
  (check-equal? (vanish #:units (list (unit 4 98.0 98.0 'observer))) (list raid))
  (check-equal? (vanish #:units (list (unit 4 98.0 98.0 'observer-siege-mode))) '())
  (check-equal? (vanish #:units (list (unit 4 98.0 98.0 'overseer-siege-mode))) '())
  (check-equal? (vanish #:units (list (unit 4 90.0 98.0 'raven))) '())
  (check-equal? (vanish #:units (list (unit 4 110.0 98.0 'raven))) (list raid))
  (observe! model 108 '() #:dead '(3))
  (check-equal? (owm-recent-hidden-contacts model 108) '()))

(test-case "death, reacquisition and reset release a remembered fighter"
  (define model (make-opponent-world-model 'Protoss))
  (observe! model 100 (list screen (unit 2 84.0 100.0)))
  (observe! model 104 '() #:dead '(2))
  (check-equal? (owm-recent-hidden-contacts model 104) (list screen))
  (observe! model 108 (list screen))
  (check-equal? (owm-recent-hidden-contacts model 108) '())
  (observe! model 112 '())
  (check-equal? (owm-recent-hidden-contacts model 112) (list screen))
  (observe! model 116 (list (hash-set screen 'is-hallucination #t)))
  (observe! model 120 '())
  (check-equal? (owm-recent-hidden-contacts model 120) '())
  (observe! model 124 (list (unit 3 84.0 100.0)))
  (observe! model 8 '())
  (check-equal? (owm-recent-hidden-contacts model 8) '()))

(test-case "At the edge of sight, a ship can move into the next fogged cell"
  (define model (make-opponent-world-model 'Protoss))
  (define carrier (hash-set (unit 8 71.8 67.02 'carrier) 'flying #t))
  (define (lost! x y)
    (define cells (make-bytes 40000 2))
    (bytes-set! cells (+ x (* 200 y)) 1)
    (observe! model 104 '() #:cells cells)
    (owm-recent-hidden-contacts model 104))
  (observe! model 100 (list carrier))
  (check-equal? (lost! 71 66) (list carrier))
  (observe! model 108 (list carrier))
  (check-equal? (owm-recent-hidden-contacts model 108) '())
  (observe! model 100 (list carrier))
  (check-equal? (lost! 70 67) '())
  (observe! model 108 '())
  (check-equal? (owm-recent-hidden-contacts model 108) '()))

(test-case "Reported deaths belong only to the frame that reported them"
  (define model (make-opponent-world-model 'Protoss))
  (observe! model 100 (list screen))
  (observe! model 104 '() #:dead '(1))
  (define snapshot (opponent-world-model-last-summary model))
  (check-true (owm-reported-death? model 104 1))
  (check-false (owm-reported-death? model 104 2))
  (observe! model 108 '())
  (check-false (owm-reported-death? model 108 1))
  (check-true (owm-reported-death? snapshot 104 1))
  (check-false (owm-reported-death? snapshot 108 1)))

(test-case "A wave one step from fog still backs up the visible attacker"
  (define engine (make-tactics-engine-state))
  (define model (make-opponent-world-model 'Protoss))
  (define wave (for/list ([u (support 86.0)]) (hash-set u 'x 86.0)))
  (define cells (make-bytes 40000 2))
  (for ([y (in-range 102 108)]) (bytes-set! cells (+ 85 (* 200 y)) 1))
  (step! engine model 11040 (cons screen wave))
  (define partial (step! engine model 11044 (list screen) #:cells cells))
  (check-equal? (length (owm-recent-hidden-contacts model 11044)) 12)
  (check-equal? (caddr partial) '(batch-move))
  (define clear (step! engine model 11048 (list screen) #:clear? #t))
  (check-equal? (owm-recent-hidden-contacts model 11048) '())
  (check-equal? (caddr clear) '(batch-attack-unit)))
