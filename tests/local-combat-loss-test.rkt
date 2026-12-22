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
(define (fight deaths #:lost [lost 0] #:damaged? [damaged? #f] #:keep? [keep? #f]
               #:fronts [offsets '(0.0)] #:ship [ship-x 125.0]
               #:staging? [staging? #f] #:commit? [commit? #f]
               #:snapshot? [snapshot? #f] #:observer? [observer? #f])
  (define model (make-opponent-world-model 'Protoss))
  (define engine (make-tactics-engine-state))
  (define reg (tactics-engine-state-registry engine))
  (define fighters
    (for/list ([i (in-range 10)])
      (unit (+ 100 i) 'stalker (+ 118.0 (modulo i 3) (list-ref offsets (modulo i (length offsets))))
            (+ 118.0 (quotient i 3)) 80.0 80.0)))
  (define army
    (if observer? (append fighters (list (unit 210 'observer ship-x 118.0))) fighters))
  (define home (list (unit 200 'nexus 32.0 32.0 1000.0 1000.0)))
  (define intent
    (make-default-macro-tactical-intent
     #:primary-objective-xy '(150.0 . 150.0) #:defend-bases-xy '((32.0 . 32.0))
     #:harass-enabled? #f))
  (define (step frame us them dead [state 'commit])
    (step-opponent-world-model!
     model (hasheq 'frame frame 'our-race 'Protoss 'enemy-race 'Protoss
                   'enemy-units them 'ally-units us 'dead-unit-tags dead))
    (define sq (hash-ref (squad-registry-squads reg) 'main-army))
    (for ([u us]) (hash-set! (squad-registry-tag-owner reg) (hash-ref u 'id) 'main-army))
    (set-squad-record-state! sq state)
    (set-squad-record-state-entered-frame! sq 13900)
    (step-tactics-engine!
     engine (build-frame-perception frame us home them '() #:race 'Protoss
                                    #:supply-used 76 #:supply-cap 110)
     model intent
     (make-default-fairplay-tactical-budget
      #:frame frame #:camera-fixated? #t #:cam-x 119.0 #:cam-y 118.0
      #:focused-squad-id 'main-army #:max-onscreen-batches 3)))
  (define local
    (hash-set (unit 1 'carrier ship-x 118.0 300.0 150.0) 'display-type (if snapshot? 2 1)))
  (define remote (unit 2 'carrier 172.0 38.0 300.0 150.0))
  (define guard (unit 3 'zealot 122.0 119.0))
  (define escorts
    (for/list ([dx offsets] [tag (in-naturals 10)] #:when (pair? (cdr offsets)))
      (unit tag 'zealot (+ 122.0 dx) 120.0)))
  (step 14020 army (append escorts (list guard local remote)) '())
  (define enemies
    (append escorts (list (if damaged? (hash-set guard 'shield 20.0) guard))
            (if keep? (list local) '())))
  (define survivors (drop army lost))
  (define first-exchange
    (step 14024 survivors enemies deaths (if staging? 'stage 'commit)))
  (define result
    ;; A fresh enemy arriving at commit forces a new tactical evaluation.
    (if commit?
        (step 14028 survivors (cons (unit 99 'stalker 124.0 118.0) enemies) '())
        first-exchange))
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

(test-case "Credit a confirmed kill at either fight even when the army midpoint is empty"
  (for ([x '(84.0 156.0)])
    (define trade (fight '(1) #:fronts '(-36.0 36.0) #:ship x #:lost 3))
    (check-= (car trade) 600 0.01)
    (check-= (cadr trade) 600 0.01)
    (check-false (caddr trade))))

(test-case "A casualty between distant groups cannot cancel a forced withdrawal"
  (define loss (fight '(1) #:fronts '(-36.0 36.0) #:ship 119.0 #:lost 3))
  (check-= (car loss) 0 0.01)
  (check-true (caddr loss)))

(test-case "Overlapping observation areas count one death once"
  (define trade (fight '(1) #:fronts '(-18.0 18.0) #:ship 119.0))
  (check-= (car trade) 600 0.01)
  (check-= (cadr trade) 600 0.01))

(test-case "A stale sighting or a lone Observer cannot turn a remote death into a trade"
  (for ([result (list (fight '(1) #:snapshot? #t)
                      (fight '(1) #:observer? #t #:ship 54.0))])
    (check-= (car result) 0 0.01)
    (check-= (cadr result) 0 0.01)))

(test-case "Credit the outer fight in a squad covering three to five sites"
  (for ([sites (in-range 3 6)])
    (define offsets (take '(-72.0 -36.0 0.0 36.0 72.0) sites))
    (define result (fight '(1) #:fronts offsets #:ship 48.0))
    (check-= (car result) 600 0.01)
    (check-= (cadr result) 600 0.01)))

(test-case "Record both sides of a staging exchange before deciding to withdraw"
  (define first (fight '() #:lost 3 #:staging? #t))
  (check-false (caddr first))
  (define losing (fight '() #:lost 3 #:staging? #t #:commit? #t))
  (check-true (caddr losing))
  (define trading (fight '(1) #:lost 3 #:staging? #t #:commit? #t))
  (check-= (cadr trading) 600 0.01)
  (check-false (caddr trading)))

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

(module+ verification (provide fight))
