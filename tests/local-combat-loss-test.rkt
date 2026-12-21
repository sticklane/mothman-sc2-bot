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
