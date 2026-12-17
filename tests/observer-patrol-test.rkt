#lang racket/base

(require rackunit racket/list
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/fairplay/human-attention-controller.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/tactics/squad-registry.rkt"
         "../lib/tactics/squad-abilities.rkt"
         "../lib/tactics/squad-micro.rkt"
         "../lib/tactics/observer-flight.rkt"
         "../lib/tactics/order-ledger.rkt")

(define (unit tag type x y)
  (hash 'id tag 'tag tag 'type type 'x x 'y y 'hp 40.0 'max-hp 40.0
        'display-type 1 'build-progress 1.0 'flying? (eq? type 'observer)))
(define guard (for/list ([i (in-range 10)]) (unit (+ i 10) 'stalker 58.0 (+ 48.0 (* i 0.4)))))
(define first-obs (unit 1 'observer 60.0 49.0))
(define second-obs (unit 2 'observer 60.0 51.0))

(define (patrol left right on? #:limit [limit 2] #:one [one first-obs] #:defenders [defenders guard])
  (define all (append defenders (list one second-obs)))
  (define tags (map (lambda (u) (hash-ref u 'tag)) all))
  (define fp (build-frame-perception 9000 all '() '() '() #:race 'Protoss))
  (define reg (make-squad-registry))
  (for ([t (in-list tags)]) (hash-set! (squad-registry-tag-owner reg) t 'home-defense))
  (hash-set! (squad-registry-tether-map reg) 0
             (hash 'outer-base-observer-patrols (list (cons 1 left) (cons 2 right))))
  (define sq (hash-ref (squad-registry-squads reg) 'home-defense))
  (set-squad-record-state! sq 'commit)
  (set-squad-record-anchor-x! sq 58.0)
  (set-squad-record-anchor-y! sq 50.0)
  (set-squad-record-objective-x! sq 66.0)
  (set-squad-record-objective-y! sq 50.0)
  (define sv (squad-view 'home-defense 'commit tags #f 58.0 50.0 20.0 #f))
  (define cx (if on? 60.0 130.0))
  (define budget
    (make-default-fairplay-tactical-budget
     #:frame 9000 #:cam-x cx #:cam-y 50.0 #:camera-fixated? #t
     #:focused-squad-id 'home-defense #:max-onscreen-batches 4 #:max-offscreen-batches limit))
  (define batches (step-squad-micro! reg (make-squad-ability-state) fp (list sv) budget (make-order-ledger)))
  (define ctrl (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Protoss)
                                                #:initial-cam-x cx #:initial-cam-y 50.0))
  (when (pair? defenders)
    (attention-controller-bind-control-group! ctrl 3 (map (lambda (u) (hash-ref u 'tag)) defenders)))
  (attention-controller-bind-control-group! ctrl 7 '(1 2))
  (define cmds
    (fairplay-step-result-wire-unit-commands
     (step-human-attention-controller! ctrl fp 9000 (map tactical-batch->intent-cmd batches))))
  (for ([b (in-list batches)] #:when (memq (tactical-command-batch-kind b) '(batch-attack-pos batch-attack-unit)))
    (check-false (ormap (lambda (t) (< t 10)) (tactical-command-batch-unit-tags b))))
  (values batches cmds))

(define (flights commands)
  (for*/list ([c (in-list commands)] [t (in-list (fairplay-unit-cmd-unit-tags c))] #:when (< t 10))
    (list t (fairplay-unit-cmd-ability-id c) (fairplay-unit-cmd-target-x c) (fairplay-unit-cmd-target-y c))))

(test-case "A home breach cannot replace patrol destinations with an army attack"
  (define-values (batches cmds) (patrol '(51.0 . 50.0) '(69.0 . 50.0) #t))
  (check-equal? (sort (flights cmds) < #:key car) '((1 16 51.0 50.0) (2 16 69.0 50.0)))
  (check-not-false (member 10 (append-map fairplay-unit-cmd-unit-tags cmds))))

(test-case "Patrols keep one click for a shared destination"
  (define-values (batches cmds) (patrol '(51.0 . 50.0) '(51.0 . 50.0) #t))
  (check-not-false (member '(1 2) (map fairplay-unit-cmd-unit-tags cmds))))

(test-case "An offscreen budget cannot put a waiting patrol back into a combat move"
  (define-values (bs cmds) (patrol '(33.0 . 51.0) '(87.0 . 51.0) #f #:limit 1))
  (check-equal? (flights cmds) null)
  (check-not-false (member 10 (append-map fairplay-unit-cmd-unit-tags cmds))))

(test-case "One offscreen click serves the next patrol once the first move is confirmed"
  (define (next one)
    (define-values (bs cmds)
      (patrol '(33.0 . 51.0) '(87.0 . 51.0) #f #:limit 1 #:one one #:defenders null))
    (flights cmds))
  (check-equal? (next first-obs) '((1 16 33.0 51.0)))
  (define moving (hash-set* first-obs 'order-ability-id 16 'order-target-x 33.0 'order-target-y 51.0))
  (check-equal? (next moving) '((2 16 87.0 51.0))))

(define east (hash-set* first-obs 'order-ability-id 16 'order-target-x 91.0 'order-target-y 49.0))
(define scan (hash 'x 70.0 'y 49.0 'alliance 4 'effect-id 6 'radius 0.0))
(define marine (unit 80 'marine 71.0 49.0))
(define turret (unit 81 'missile-turret 74.0 49.0))

(test-case "A weapon must see the Observer on the part of the route it can hit"
  (define (risk effects [enemies (list marine)] [buildings null])
    (define fp (build-frame-perception 9000 (list east) null enemies buildings #:effects effects))
    (observer-intercept (observer-flight fp east effects) east))
  (check-false (risk null))
  (check-false (risk (list (hash-set scan 'alliance 1))))
  (check-false (risk (list (hash-set* scan 'x 61.0 'radius 2.0))))
  (check-not-false (risk (list scan)))
  (check-not-false (risk null (list marine (unit 82 'raven 70.0 52.0))))
  (check-false (risk null (list marine (hash-set (unit 82 'raven 70.0 52.0) 'display-type 2))))
  ;; The wire decoder clamps unknown building health to 1 in fog.
  (define behind (hash-set* turret 'display-type 2 'snapshot? #t 'hp 1 'x 81.0))
  (check-not-false (risk null null (list behind)))
  (define fp (build-frame-perception 9000 (list east) null null (list behind)))
  (check-not-false (observer-route-unsafe? fp east null '(86.0 . 49.0)))
  (check-false (observer-route-unsafe? fp east null '(69.0 . 49.0)))
  (check-false (risk null null (list (hash-set turret 'build-progress 0.5))))
  (check-false (risk null null (list (hash-set* turret 'type 'photon-cannon 'powered? #f)))))

(test-case "A turret interrupts an active scouting route before damage, on or off camera"
  (for ([on? '(#t #f)])
    (define fp (build-frame-perception 9000 (list east) null null (list turret) #:race 'Protoss))
    (define reg (make-squad-registry))
    (hash-set! (squad-registry-tag-owner reg) 1 'recon-scout)
    (define sv (squad-view 'recon-scout 'commit '(1) #f 60.0 49.0 1.0 #f))
    (define cx (if on? 56.0 125.0))
    (define budget
      (make-default-fairplay-tactical-budget
       #:frame 9000 #:cam-x cx #:cam-y 49.0 #:camera-fixated? #t
       #:focused-squad-id 'recon-scout #:max-onscreen-batches 2 #:max-offscreen-batches 1))
    (define batches (step-squad-micro! reg (make-squad-ability-state) fp (list sv) budget (make-order-ledger)))
    (define ctrl (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Protoss)
                                                  #:initial-cam-x cx #:initial-cam-y 49.0))
    (attention-controller-bind-control-group! ctrl 9 '(1))
    (define moves (flights (fairplay-step-result-wire-unit-commands
                            (step-human-attention-controller! ctrl fp 9000 (map tactical-batch->intent-cmd batches)))))
    (check-equal? (length moves) 1)
    (check-equal? (cadar moves) 16)
    (check-true (< (caddar moves) 60.0))
    (define leaving (hash-set east 'order-target-x 48.0))
    (check-false (observer-intercept (observer-flight fp leaving null) leaving))))
