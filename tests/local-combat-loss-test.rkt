#lang racket/base

(require rackunit racket/list
         "../lib/opponent-world-model.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/tactics-engine.rkt"
         "../lib/tactics/squad-registry.rkt")

(define (unit id type x y [hp 100.0] [shield 50.0])
  (hasheq 'id id 'type type 'hp hp 'shield shield 'x x 'y y 'z 8.0
          'flying (eq? type 'carrier) 'build-progress 1.0))

;; A fleet skirts the edge of vision while another fight happens far away.
(define (fight deaths #:lost [lost 0] #:damaged? [damaged? #f] #:keep? [keep? #f])
  (define model (make-opponent-world-model 'Protoss))
  (define engine (make-tactics-engine-state))
  (define reg (tactics-engine-state-registry engine))
  (define army
    (for/list ([i (in-range 10)])
      (unit (+ 100 i) 'stalker (+ 118.0 (modulo i 3)) (+ 118.0 (quotient i 3)) 80.0 80.0)))
  (define home (list (unit 200 'nexus 32.0 32.0 1000.0 1000.0)))
  (define intent
    (make-default-macro-tactical-intent
     #:primary-objective-xy '(150.0 . 150.0) #:defend-bases-xy '((32.0 . 32.0))
     #:harass-enabled? #f))
  (define (step frame us them dead)
    (step-opponent-world-model!
     model (hasheq 'frame frame 'our-race 'Protoss 'enemy-race 'Protoss
                   'enemy-units them 'ally-units us 'dead-unit-tags dead))
    (define sq (hash-ref (squad-registry-squads reg) 'main-army))
    (for ([u us]) (hash-set! (squad-registry-tag-owner reg) (hash-ref u 'id) 'main-army))
    (set-squad-record-state! sq 'commit)
    (set-squad-record-state-entered-frame! sq 13900)
    (step-tactics-engine!
     engine (build-frame-perception frame us home them '() #:race 'Protoss
                                    #:supply-used 76 #:supply-cap 110)
     model intent
     (make-default-fairplay-tactical-budget
      #:frame frame #:camera-fixated? #t #:cam-x 119.0 #:cam-y 118.0
      #:focused-squad-id 'main-army #:max-onscreen-batches 3)))
  (define local (unit 1 'carrier 125.0 118.0 300.0 150.0))
  (define remote (unit 2 'carrier 172.0 38.0 300.0 150.0))
  (define guard (unit 3 'zealot 122.0 119.0))
  (step 14020 army (list guard local remote) '())
  (define result (step 14024 (drop army lost)
                       (cons (if damaged? (hash-set guard 'shield 20.0) guard)
                             (if keep? (list local) '()))
                       deaths))
  (define memory (squad-registry-visited-sweep-pads reg))
  (define (loss key column)
    (for/sum ([event (vector-ref (hash-ref memory (cons key 'main-army)) 2)])
      (vector-ref event column)))
  (list (loss 'combat-loss-4s 4) (loss 'combat-loss-6s 2)
        (hash-has-key? memory '(early-wipe-disengage-until . main-army))
        (map tactical-command-batch-kind (tactics-step-result-command-batches result))))

(test-case "A disappearing ship or a distant kill cannot earn local credit"
  (for ([deaths '(() (2))])
    (define result (fight deaths))
    (check-= (car result) 0 0.01)
    (check-= (cadr result) 0 0.01)))

(test-case "A confirmed kill on the far side of the map stays out of both windows"
  (define result (fight '(2) #:keep? #t))
  (check-= (car result) 0 0.01)
  (check-= (cadr result) 0 0.01))

(test-case "Preserve visible damage and count a reported local kill once"
  (define damage (fight '() #:damaged? #t))
  (check-true (> (car damage) 0))
  (check-= (cadr damage) 0 0.01)
  (define both (fight '(1 2) #:damaged? #t))
  (check-= (car both) (+ 600 (car damage)) 0.01)
  (check-= (cadr both) 600 0.01))

(test-case "A heavy loss forces withdrawal unless the squad made a real trade"
  (define retreat (fight '(2) #:lost 3))
  (check-true (caddr retreat))
  (check-not-false (member 'batch-move (cadddr retreat)))
  (define traded (fight '(1) #:lost 3))
  (check-false (caddr traded))
  (check-not-false (member 'batch-attack-unit (cadddr traded))))

;; Compare the same engagement with and without a confirmed Stim buff.
(define (infantry-exchange type maximum cost buff #:mirror? [mirror? #t])
  (define model (make-opponent-world-model 'Terran))
  (define engine (make-tactics-engine-state))
  (define reg (tactics-engine-state-registry engine))
  (define home (list (unit 200 'command-center 32.0 32.0 1500.0 0.0)))
  (define intent
    (make-default-macro-tactical-intent
     #:primary-objective-xy '(150.0 . 150.0) #:defend-bases-xy '((32.0 . 32.0))
     #:harass-enabled? #f))
  (define (line start x count hp buffs)
    (for/list ([i (in-range count)])
      (hash-set* (unit (+ start i) type (+ x (modulo i 3)) (+ 118.0 (quotient i 3)) hp 0.0)
                 'max-hp maximum 'buff-ids buffs)))
  (define (step frame count hp buffs)
    (define us (line 100 118.0 count hp buffs))
    (define them (line 1 125.0 13 (if mirror? hp maximum) (if mirror? buffs '())))
    (step-opponent-world-model!
     model (hasheq 'frame frame 'our-race 'Terran 'enemy-race 'Terran
                   'enemy-units them 'ally-units us))
    (for ([u us]) (hash-set! (squad-registry-tag-owner reg) (hash-ref u 'id) 'main-army))
    (define sq (hash-ref (squad-registry-squads reg) 'main-army))
    (set-squad-record-state! sq 'commit)
    (set-squad-record-state-entered-frame! sq 13900)
    (step-tactics-engine!
     engine (build-frame-perception frame us home them '() #:race 'Terran
                                    #:supply-used 76 #:supply-cap 110)
     model intent (make-default-fairplay-tactical-budget
                   #:frame frame #:camera-fixated? #t #:cam-x 119.0 #:cam-y 118.0
                   #:focused-squad-id 'main-army #:max-onscreen-batches 3))
    (define meta (hash-ref (squad-registry-tether-map reg) 0))
    (list (hash-ref meta 'ally-lost-4s) (hash-ref meta 'enemy-lost-4s)
          (hash-ref meta 'offbase-negative-slope-breakoff?)))
  (step 14020 10 maximum '())
  (define hp (- maximum cost))
  (list (step 14024 9 hp buff)
        (step 14028 9 (- hp 4.0) buff)
        (step 14032 9 (- hp 6.0) '())
        (step 14036 9 (- hp 6.0 cost 2.0) buff)))

(test-case "Stim plus a casualty cannot manufacture a losing trade"
  (for ([buff (list '(stimpack-marauder) #(24))])
    (define first (car (infantry-exchange 'marauder 125.0 20.0 buff #:mirror? #f)))
    (check-= (car first) 125 0.01)
    (check-= (cadr first) 0 0.01)
    (check-false (caddr first))))

(test-case "Combat Shield and repeated Stim preserve ordinary and simultaneous hits"
  (for ([buff (list '(27) #(stimpack))])
    (for ([r (infantry-exchange 'marine 55.0 10.0 buff)] [hit '(0 4 6 8)])
      (check-= (car r) (+ 50 (* 9 50 (/ hit 55))) 0.01)
      (check-= (cadr r) (* 13 50 (/ hit 55)) 0.01))))

(test-case "The same damage without Stim still forces a losing front to retreat"
  (define hit (car (infantry-exchange 'marauder 125.0 20.0 '() #:mirror? #f)))
  (check-= (car hit) 305 0.01)
  (check-true (caddr hit)))
