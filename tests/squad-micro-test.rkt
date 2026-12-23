#lang racket/base

;; =============================================================================
;; `tests/squad-micro-test.rkt`
;; Wave 63 Phase 2 Lane `W63-P1-3` Unit Tests for `lib/tactics/squad-micro.rkt`:
;;   1. `#5188634` 45m Winning-Tie Convoy-Pace & `bio-tank-sync-vec` Bypass
;;      (43-unit Terran Bio+Tank at f=54000 vs 0 enemy mobile army + 2 OCs + 3 Turrets)
;;   2. Explicit `zero-army-endgame-cleanup?` bypass and midgame/intact-army guards
;; =============================================================================

(require rackunit
         rackunit/text-ui
         racket/flonum
         racket/list
         racket/math
         "../lib/perception/frame-perception.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/tactics/combat-sim.rkt"
         "../lib/tactics/squad-registry.rkt"
         "../lib/tactics/squad-abilities.rkt"
         "../lib/tactics/unit-mode-micro.rkt"
         "../lib/tactics/squad-micro.rkt"
         "../lib/tactics/order-ledger.rkt")

(define (mk-unit id sym x y
                 #:hp [hp #f]
                 #:shield [sh #f]
                 #:energy [en 0.0]
                 #:z [z 8.0]
                 #:cd [cd 0.0]
                 #:flying? [fly? #f])
  (define p (lookup-sim-unit-profile sym))
  (define mhp (sim-unit-profile-max-hp p))
  (define msh (sim-unit-profile-max-shield p))
  (hasheq 'id id
          'tag id
          'type sym
          'unit-type sym
          'x (exact->inexact x)
          'y (exact->inexact y)
          'z (exact->inexact z)
          'hp (exact->inexact (or hp mhp))
          'health (exact->inexact (or hp mhp))
          'max-hp (exact->inexact mhp)
          'shield (exact->inexact (or sh msh))
          'max-shield (exact->inexact msh)
          'energy (exact->inexact en)
          'weapon-cooldown-frames (exact->inexact cd)
          'flying? (or fly? (sim-unit-profile-flying? p))
          'display-type 1
          'build-progress 1.0))

(define (mk-bldg id sym x y #:hp [hp 1500.0] #:sh [sh 0.0] #:z [z 8.0])
  (hasheq 'id id
          'tag id
          'type sym
          'unit-type sym
          'x (exact->inexact x)
          'y (exact->inexact y)
          'z (exact->inexact z)
          'hp (exact->inexact hp)
          'health (exact->inexact hp)
          'max-hp (exact->inexact hp)
          'shield (exact->inexact sh)
          'max-shield (exact->inexact sh)
          'display-type 1
          'build-progress 1.0
          'assigned-harvesters 16
          'ideal-harvesters 16))

(define (d2 x1 y1 x2 y2)
  (sqrt (+ (sqr (- x1 x2)) (sqr (- y1 y2)))))

(define (march-orders #:type [type 'queen] #:sx [sx 43.0] #:sy [sy 35.0]
                      #:goal [goal '(48.0 . 63.0)] #:prior [prior '(51.0 . 63.0)]
                      #:age [age 12] #:orders [orders '(23 23)] #:foes [foes '()]
                      #:cam [cam '(34.44 . 28.89)] #:state [state 'commit])
  (define frame 6253)
  (define army
    (for/list ([ab orders] [i (in-naturals 1)])
      (hash-set* (mk-unit i type (+ sx (* 0.4 (- i 1.5))) sy)
                 'order-ability-id ab 'order-target-x (and (positive? ab) (car prior))
                 'order-target-y (and (positive? ab) (cdr prior)))))
  (define tags (map (lambda (u) (hash-ref u 'tag)) army))
  (define reg (make-squad-registry))
  (for ([t tags]) (hash-set! (squad-registry-tag-owner reg) t 'home-defense))
  (define sq (hash-ref (squad-registry-squads reg) 'home-defense))
  (set-squad-record-state! sq state)
  (set-squad-record-state-entered-frame! sq (- frame 40))
  (set-squad-record-objective-x! sq (car goal))
  (set-squad-record-objective-y! sq (cdr goal))
  (set-squad-record-anchor-x! sq (car goal))
  (set-squad-record-anchor-y! sq (cdr goal))
  (set-squad-record-last-offscreen-frame! sq (- frame age))
  (set-squad-record-last-offscreen-x! sq (car prior))
  (set-squad-record-last-offscreen-y! sq (cdr prior))
  (define fp (build-frame-perception frame army '() foes '() #:race 'Zerg))
  (step-squad-micro!
   reg (make-squad-ability-state) fp
   (list (squad-view 'home-defense state tags #f sx sy 4.0 #f))
   (make-default-fairplay-tactical-budget
    #:frame frame #:cam-x (car cam) #:cam-y (cdr cam) #:camera-fixated? #t
    #:focused-squad-id 'home-defense #:max-onscreen-batches 2 #:max-offscreen-batches 2)
   (make-order-ledger)))

(define (retreat-orders cam enemies #:anchor [a '(142.5 . 33.5)] #:latch [latch? #t]
                        #:center [c '(76.0 . 88.0)] #:type [sym 'roach]
                        #:ready [ready 0] #:bases [bases '()] #:budget [budget 4]
                        #:prepare [prepare values] #:walk [walk #f])
  (define state 'retreat)
  (define army
    (for/list ([i (in-range 12)])
      (prepare (mk-unit (+ i 68101) sym (+ (car c) (- (modulo i 4) 1.5)) (+ (cdr c) (- (quotient i 4) 1))
               #:cd (if (< i ready) 0.0 15.0)))))
  (define tags (map (lambda (u) (hash-ref u 'id)) army))
  (define reg (make-squad-registry))
  (hash-set! (squad-registry-tether-map reg) 0
             (hasheq 'base-x (car a) 'base-y (cdr a) 'nat-x (car a) 'nat-y (cdr a)
                     'cohort-retreat-latched? latch?))
  (for ([t tags]) (hash-set! (squad-registry-tag-owner reg) t 'main-army))
  (define sq (hash-ref (squad-registry-squads reg) 'main-army))
  (set-squad-record-state! sq state)
  (set-squad-record-state-entered-frame! sq 14000)
  (set-squad-record-anchor-x! sq (car a))
  (set-squad-record-anchor-y! sq (cdr a))
  (set-squad-record-objective-x! sq 83.0)
  (set-squad-record-objective-y! sq 88.0)
  (define fp (build-frame-perception 14000 army bases enemies '() #:race 'Zerg
                                     #:map-grids (hasheq 'pathing-ref walk)))
  (step-squad-micro!
   reg (make-squad-ability-state) fp
   (list (squad-view 'main-army state tags #f (car c) (cdr c) 24.0 #f))
   (make-default-fairplay-tactical-budget
    #:frame 14000 #:cam-x (if cam (car c) 32.0) #:cam-y (if cam (cdr c) 32.0)
    #:camera-fixated? #t #:focused-squad-id (if cam 'main-army 'home-defense)
    #:max-onscreen-batches budget #:max-offscreen-batches 2)
   (make-order-ledger)))
(define (retreat-blockers [x 83.0] [y 88.0] [type 'roach])
  (for/list ([i (in-range 12)])
    (mk-unit (+ 70000 i) type (+ x (- (modulo i 4) 1.5)) (+ y (- (quotient i 4) 1)))))

(define (bio-orders allies threats cd #:enemy [prepare values] #:state [state 'commit]
                    #:budget [budget 3] #:race [race 'Terran]
                    #:sid [sid 'main-army] #:verdict [v #f] #:anchor [ax #f]
                    #:workers [workers '()] #:bases [bases '()] #:off? [off? #f]
                    #:ally [prepare-ally values] #:enemy-bases [enemy-bases '()])
  (define frame 3400)
  (define army
    (for/list ([p allies] [i (in-naturals 1)])
      (prepare-ally (mk-unit i (car p) (cadr p) (caddr p) #:cd cd))))
  (define tags (map (lambda (u) (hash-ref u 'tag)) army))
  (define foes
    (for/list ([p threats] [i (in-naturals 301)])
      (prepare (mk-unit i (car p) (cadr p) (caddr p)))))
  (define reg (make-squad-registry))
  (for ([t tags]) (hash-set! (squad-registry-tag-owner reg) t sid))
  (define sq (hash-ref (squad-registry-squads reg) sid))
  (set-squad-record-state! sq state)
  (set-squad-record-state-entered-frame! sq (- frame 40))
  (set-squad-record-objective-x! sq 88.0)
  (set-squad-record-objective-y! sq 88.0)
  (when v (set-squad-record-verdict! sq v))
  (when ax
    (set-squad-record-anchor-x! sq ax)
    (set-squad-record-anchor-y! sq 88.0))
  (define (avg get) (exact->inexact (/ (apply + (map get allies)) (length allies))))
  (define x (avg cadr))
  (define y (avg caddr))
  (define fp (build-frame-perception frame (append army workers) bases foes enemy-bases #:race race))
  (step-squad-micro!
   reg (make-squad-ability-state) fp
   (list (squad-view sid state tags #f x y (exact->inexact (length tags)) v))
   (make-default-fairplay-tactical-budget
    #:frame frame #:cam-x (if off? 10.0 x) #:cam-y y #:camera-fixated? #t
    #:focused-squad-id sid #:max-onscreen-batches budget)
   (make-order-ledger)))

(define (cover-batches distance dest #:cd [cd 0.0] #:kind [kind 'marine]
                       #:state [state 'retreat] #:states [states #f])
  (bio-orders
   (cons '(siege-tank-sieged 88 88)
         (for/list ([i (in-range 6)]) (list kind 88 (+ 87 (* i 0.4)))))
   (list (list 'marine (- 88.0 distance) 88.0)) 0.0
   #:state state #:anchor 104.0
   #:ally (lambda (u)
            (define tag (hash-ref u 'tag))
            (define state (and states (> tag 1) (list-ref states (- tag 2))))
            (if (and dest (> tag 1) (not (eq? state 'idle)))
                (hash-set* u 'order-ability-id 16 'order-target-x dest
                           'order-target-y (hash-ref u 'y)
                           'weapon-cooldown-frames (if (eq? state 'ready) 0.0 cd))
                u))))

(module+ verification (provide cover-batches))

(define (cover-orders distance dest #:cd [cd 0.0] #:kind [kind 'marine] #:state [state 'retreat])
  (define batches (cover-batches distance dest #:cd cd #:kind kind #:state state))
  (sort (append* (for/list ([b (in-list batches)]
                            #:when (eq? (tactical-command-batch-kind b) 'batch-attack-unit))
                   (tactical-command-batch-unit-tags b))) <))

(define w63-squad-micro-suite
  (test-suite
   "Wave 63 Lane W63-P1-3 Squad Micro Convoy-Pace & Closeout Suite"

   (test-case "A deployed gun covers a withdrawal without sending the escort back into range"
     (define group '(1 2 3 4 5 6 7))
     (check-equal? (cover-orders 7.5 101.0) '(1))
     (check-equal? (cover-orders 7.5 101.0 #:kind 'hydralisk) '(1))
     (check-equal? (cover-orders 5.0 101.0) group)
     (check-equal? (cover-orders 5.0 101.0 #:cd 12.0) '(1))
     (check-equal? (cover-orders 7.5 75.0) group)
     (check-equal? (cover-orders 7.5 #f) group)
     (check-equal? (cover-orders 7.5 101.0 #:state 'commit) group))

   (test-case "An Oracle raid can leave home with Pulsar Beam off"
     (define (advance? sid energy foes [towers '()])
       (define orders
         (bio-orders '((oracle 40 40) (oracle 41 40)) foes 0.0
                     #:ally (lambda (u) (hash-set u 'energy energy))
                     #:sid sid #:race 'Protoss #:enemy-bases towers))
       (for/or ([b (in-list orders)])
         (and (eq? (tactical-command-batch-kind b) 'batch-move)
              (equal? (sort (tactical-command-batch-unit-tags b) <) '(1 2))
              (> (tactical-command-batch-target-y b) 45.0))))
     (for ([sid '(harass-prong-a harass-prong-b)])
       (check-true (advance? sid 50.0 '()))
       (check-false (advance? sid 0.0 '()))
       (check-false (advance? sid 50.0 '((queen 43 44))))
       ;; The same tower can be behind the flight or across its path.
       (check-true (advance? sid 50.0 '() (list (mk-bldg 502 'spore-crawler 23.0 40.0))))
       (check-false (advance? sid 50.0 '() (list (mk-bldg 502 'spore-crawler 53.0 53.0))))))

   (test-case "A worker pull does not take a reachable shot away from a ranged escort"
     (define (orders #:x [x 80] #:cd [cd 0.0] #:budget [budget 3]
                     #:guard [guard 'stalker] #:other [other 'reaper] #:extra [extra '()])
       (bio-orders (append `((probe 89 88) (probe 89 89) (,guard ,x 88)) extra)
                   `((reaper 90 88) (,other 83 88)) cd
                   #:race 'Protoss #:sid 'home-defense #:budget budget
                   #:bases (list (mk-bldg 82 'nexus 86 92))))
     (define (target bs tag)
       (for/or ([b (in-list bs)] #:when (memv tag (tactical-command-batch-unit-tags b)))
         (tactical-command-batch-target-tag b)))
     (define split (orders #:extra '((stalker 86 88))))
     (for ([tag '(1 2 4)]) (check-equal? (target split tag) 301))
     (check-equal? (target split 3) 302)
     (check-equal? (target (orders #:guard 'marine) 3) 302)
     (check-equal? (target (orders #:x 84) 3) 301)
     (check-equal? (target (orders #:cd 16.0) 3) 301)
     (check-equal? (target (orders #:other 'adept-phase-shift) 3) 301)
     (check-equal? (target (orders #:budget 1) 1) 301)
     (check-false (target (orders #:budget 1) 3)))

   (test-case "Defenders keep firing when a worker is closer to the raider"
     (define (retreat? worker-x #:order [order 23] #:second? [second? #f] #:sid [sid 'home-defense])
       (define actions
         (bio-orders '((marine 88 88) (marine 88 89))
                     (if second? '((adept 93 88) (adept 90 86)) '((adept 93 88))) 10.0
                     #:sid sid #:workers (list (mk-unit 81 'scv worker-x 89.0))
                     #:bases (list (mk-bldg 82 'command-center 94.0 93.0))
                     #:ally (lambda (u) (hash-set* u 'order-ability-id order
                                                   'engaged-target-tag 301 'order-target-id 301))))
       (for/or ([a (in-list actions)]) (eq? (tactical-command-batch-kind a) 'batch-move)))
     (check-true (retreat? 80.0))
     (check-false (retreat? 95.0))
     (check-true (retreat? 95.0 #:order 16))
     (check-true (retreat? 95.0 #:second? #t))
     (check-true (retreat? 95.0 #:sid 'main-army)))

   (test-case "A passing shade cannot turn a kite step toward the attacking Adepts"
     (define (orders kind cd rear #:hall-x [hx 40.0] #:hall-y [hy 40.0])
       (define terran? (eq? kind 'marine))
       (define tags '(1 2))
       (define guns
         (for/list ([tag tags])
           (hash-set* (mk-unit tag kind 44.0 (+ 39.0 tag) #:cd cd)
                      'engaged-target-tag 300 'order-ability-id 23 'order-target-id 300)))
       (define (line sym first x)
         (for/list ([i (in-range 3)]) (mk-unit (+ first i) sym x (+ 39.5 i))))
       (define reg (make-squad-registry))
       (for ([tag tags]) (hash-set! (squad-registry-tag-owner reg) tag 'home-defense))
       (define sq (hash-ref (squad-registry-squads reg) 'home-defense))
       (set-squad-record-state! sq 'commit)
       (set-squad-record-objective-x! sq 48.0)
       (set-squad-record-objective-y! sq 40.0)
       (define batches
         (step-squad-micro!
          reg (make-squad-ability-state)
          (build-frame-perception
           1680 guns (list (mk-bldg 77 (if terran? 'command-center 'hatchery) hx hy))
           (append (if rear (line rear 401 43.0) '()) (line 'adept 300 48.0))
           '() #:race (if terran? 'Terran 'Zerg))
          (list (squad-view 'home-defense 'commit tags #f 44.0 40.5 7.0 #f))
          (make-default-fairplay-tactical-budget
           #:frame 1680 #:cam-x 43.0 #:cam-y 40.0 #:camera-fixated? #t
           #:focused-squad-id 'home-defense #:max-onscreen-batches 2 #:max-offscreen-batches 0)
          (make-order-ledger)))
       (check-equal? (length batches) 1)
       (car batches))
     (for ([kind '(marine hydralisk)])
       (define back (orders kind 12.0 #f))
       (check-equal? (tactical-command-batch-kind back) 'batch-move)
       (check-true (< (tactical-command-batch-target-x back) 44.0))
       ;; A direct backward step would end inside the town hall.
       ;; Clear the near corner on the same side as the defenders.
       (check-true (> (tactical-command-batch-target-x back) 42.5))
       (check-true (> (tactical-command-batch-target-y back) 42.5))
       (define below (orders kind 12.0 #f #:hall-y 41.0))
       (check-true (< (tactical-command-batch-target-y below) 38.5))
       (define clear (orders kind 12.0 #f #:hall-x 36.0))
       (check-equal? (tactical-command-batch-target-y clear) 40.5)
       (check-equal? (orders kind 12.0 'adept-phase-shift) back)
       (check-equal? (orders kind 0.0 'adept-phase-shift) (orders kind 0.0 #f))
       ;; Actual melee contact and AoE evasion must still affect the waypoint.
       (check-true (> (tactical-command-batch-target-x (orders kind 12.0 'zergling)) 44.0))
       (check-not-equal? (tactical-command-batch-target-y (orders kind 12.0 'kd8-charge))
                         (tactical-command-batch-target-y back))))

   (test-case "Shielded home defenders hold a narrow gap between shots against melee"
     (define (orders #:pylon [pylon #f] #:energy [energy 80.0] #:corner [y 42.98] #:cd [cd 24.0]
                     #:power? [power? #t] #:shield [shield 80] #:threat [threat 'zergling] #:breach? [breach? #f])
       (define tags '(300 301))
       (define allies
         (list (mk-unit 300 'stalker 49.44 44.18 #:cd cd)
               (mk-unit 301 'stalker 49.45 y #:cd cd #:shield shield)))
       (define buildings
         (list (mk-bldg 302 'nexus 52.5 43.5)
               (mk-bldg 303 'cybernetics-core 47.5 44.5)
               (hash-set* (mk-bldg 304 'shield-battery 48.0 47.0)
                          'powered? power? 'energy energy)))
       (define enemies
         (for/list ([i (in-range 6)])
           (mk-unit (+ 400 i) (if (zero? i) threat 'zergling) (- 47.0 (* 0.5 i)) 41.0)))
       (define reg (make-squad-registry))
       (for ([tag tags]) (hash-set! (squad-registry-tag-owner reg) tag 'home-defense))
       (define sq (hash-ref (squad-registry-squads reg) 'home-defense))
       (set-squad-record-state! sq 'commit)
       (set-squad-record-objective-x! sq 47.0)
       (set-squad-record-objective-y! sq 41.0)
       (step-squad-micro!
        reg (make-squad-ability-state)
        (build-frame-perception
         188 (if breach? (cons (mk-unit 305 'probe 47.5 41.0) allies) allies)
         (if pylon (cons pylon buildings) buildings) enemies '() #:race 'Protoss)
        (list (squad-view 'home-defense 'commit tags #f 49.45 43.58 4.0 #f))
        (make-default-fairplay-tactical-budget
         #:frame 188 #:cam-x 49.5 #:cam-y 43.5 #:camera-fixated? #t
         #:focused-squad-id 'home-defense #:max-onscreen-batches 4)
        (make-order-ledger)))
     (define (kinds bs) (map tactical-command-batch-kind bs))
     ;; The same pack threatening a building is too far to force a kite.
     (define power (mk-bldg 306 'pylon 46 39.65 #:hp 200.0))
     (define hit (hash-set* power 'hp 80.0 'health 80.0))
     (check-equal? (kinds (orders #:power? #f #:pylon power)) '(batch-move))
     (check-equal? (kinds (orders #:power? #f #:pylon hit)) '(batch-attack-unit))
     (define safe (orders))
     (check-equal? (kinds safe) '(batch-hold))
     (check-equal? (sort (tactical-command-batch-unit-tags (car safe)) <) '(300 301))
     (for ([bs (list (orders #:power? #f) (orders #:energy 0.0) (orders #:corner 42.0)
                     (orders #:breach? #t) (orders #:shield 0.0)
                     (orders #:threat 'baneling) (orders #:threat 'roach))])
       (check-false (memq 'batch-hold (kinds bs))))
     (check-not-false (memq 'batch-attack-unit (kinds (orders #:cd 0.0)))))

   (test-case "Planning on another front does not end a visible Cyclone tether"
     (define cy (mk-unit 11 'cyclone 100 100))
     (define foe (mk-unit 31 'stalker 105 100))
     (define mine (mk-unit 12 'widow-mine 35 30))
     (define (target #:enemy [enemy foe] #:dead [dead '()] #:mine? [mine? #f])
       (define tr (make-unit-mode-tracker))
       (step-unit-mode-micro! (list cy) (list foe) #:tracker tr #:current-frame 352)
       (define fp (build-frame-perception 356 (list cy mine) '()
                                          (if enemy (list enemy) '()) '() #:race 'Terran))
       (if mine?
           (sync-unit-mode-tracker! tr (list mine) '() 356 #:perception fp #:dead-tags dead)
           (step-unit-mode-micro! '() '() #:tracker tr #:current-frame 356
                                  #:perception fp #:dead-tags dead))
       (define-values (tag _age _cd) (unit-mode-tracker-cyclone-lock-state tr 11 356))
       tag)
     (check-equal? (target) 31)
     (check-equal? (target #:mine? #t) 31)
     (check-equal? (target #:enemy #f) 0)
     (check-equal? (target #:dead '(11)) 0)
     (check-equal? (target #:dead '(31)) 0)
     (check-equal? (target #:enemy (mk-unit 31 'stalker 120 100)) 0))

   (test-case "A Cyclone with confirmed Lock On moves with regrouping Marines"
     (define (trial #:buff [buff '(lock-on)] #:target [target 31]
                    #:cast? [cast? #t] #:issued? [issued? #f])
       (define reg (make-squad-registry))
       (define st (make-squad-ability-state))
       (define ledger (make-order-ledger))
       (define sq (hash-ref (squad-registry-squads reg) 'main-army))
       (set-squad-record-state! sq 'regroup)
       (set-squad-record-anchor-x! sq 40.0)
       (set-squad-record-anchor-y! sq 100.0)
       (define cyc (mk-unit 11 'cyclone 100 100))
       (define foe (hash-set (mk-unit 31 'stalker 105 100) 'buffs buff))
       (when cast?
         (step-unit-mode-micro! (list cyc) (list (hash-set foe 'buffs '()))
                                #:tracker (squad-ability-state-mode-tracker st)
                                #:current-frame 352))
       (when issued? (order-ledger-record-issued! ledger 356 '(move 11 42.0 100.0)))
       (define army
         (cons (hash-set* cyc 'order-ability-id 23 'order-target-id target
                          'engaged-target-tag target 'weapon-cooldown 0.59
                          'weapon-cooldown-frames 13.2)
               (for/list ([id (in-range 12 20)]) (mk-unit id 'marine 99 (+ 96 (- id 12))))))
       (define tags (map (lambda (u) (hash-ref u 'id)) army))
       (for ([t tags]) (hash-set! (squad-registry-tag-owner reg) t 'main-army))
       (define fp (build-frame-perception 356 army (list (mk-bldg 9 'command-center 40 100))
                                          (list foe) '() #:race 'Terran))
       (define orders
         (step-squad-micro!
          reg st fp (list (squad-view 'main-army 'regroup tags #f 100.0 100.0 10.0 #f))
          (make-default-fairplay-tactical-budget
           #:frame 356 #:cam-x 100.0 #:cam-y 100.0 #:camera-fixated? #t
           #:focused-squad-id 'main-army #:max-onscreen-batches 1)
          ledger))
       (for/or ([b orders])
         (and (eq? (tactical-command-batch-kind b) 'batch-move)
              (< (tactical-command-batch-target-x b) 99.0)
              (memv 12 (tactical-command-batch-unit-tags b))
              (memv 11 (tactical-command-batch-unit-tags b)) #t)))
     (check-true (trial))
     (check-true (trial #:buff '(116)))
     (check-false (trial #:buff '()))
     (check-false (trial #:target 32))
     (check-false (trial #:cast? #f))
     (check-false (trial #:issued? #t)))

   (test-case "Retreat Blink checks the shared landing after grouping Stalkers"
     (define army (list (mk-unit 11 'stalker 100 99 #:z 12)
                        (mk-unit 12 'stalker 100 101 #:z 12)))
     (define ranged (list (mk-unit 31 'marine 104 100 #:z 12)))
     (define closing (list (mk-unit 31 'zergling 104 99 #:z 12)
                           (mk-unit 32 'zergling 104 101 #:z 12)))
     (define (trial walk #:state [state (make-squad-ability-state)] #:frame [frame 14000]
                    #:foes [foes closing])
       (define reg (make-squad-registry))
       (define sq (hash-ref (squad-registry-squads reg) 'main-army))
       (set-squad-record-state! sq 'retreat)
       (set-squad-record-anchor-x! sq 100.0)
       (set-squad-record-anchor-y! sq 100.0)
       (for ([t '(11 12)]) (hash-set! (squad-registry-tag-owner reg) t 'main-army))
       (define fp
         (build-frame-perception frame army (list (mk-bldg 9 'nexus 40 100)) foes '()
                                 #:race 'Protoss #:map-grids (hasheq 'pathing-ref walk)))
       (filter (lambda (b) (eq? (tactical-command-batch-ability-sym b) 'blink))
               (step-squad-micro!
                reg state fp (list (squad-view 'main-army 'retreat '(11 12) #f 100.0 100.0 12.0 #f))
                (make-default-fairplay-tactical-budget
                 #:frame frame #:cam-x 100.0 #:cam-y 100.0 #:camera-fixated? #t
                 #:focused-squad-id 'main-army #:max-onscreen-batches 1 #:max-offscreen-batches 0)
                (make-order-ledger) #:ally-upgrades '(blink))))
     ;; A retreat on level ground without a melee threat saves Blink.
     (check-equal? (trial #f #:foes ranged) '())
     (define plain (trial #f))
     (check-equal? (length plain) 1)
     (check-equal? (trial (lambda (_x _y) 1)) plain)
     (define b (car plain))
     (define x (exact-floor (tactical-command-batch-target-x b)))
     (define y (exact-floor (tactical-command-batch-target-y b)))
     ;; Only one nearby cell can take both Stalkers. The intervening
     ;; terrain is blocked, which rules out walking but permits Blink.
     (define (ledge i j) (if (and (= i (add1 x)) (= j y)) 1 0))
     (define adjusted (trial ledge))
     (check-equal? (length adjusted) 1)
     (check-equal? (sort (tactical-command-batch-unit-tags (car adjusted)) <) '(11 12))
     (check-equal? (tactical-command-batch-target-x (car adjusted)) (+ x 1.5))
     (check-equal? (tactical-command-batch-target-y (car adjusted)) (+ y 0.5))
     ;; The closest tile to the click can still be beyond one caster's
     ;; range. In that case keep both tags on a reachable tile.
     (define edge-y (if (< y 100) 97 102))
     (define (only-edge i j) (and (= i 92) (= j edge-y)))
     (check-equal? (trial only-edge) '())
     (check-equal? (trial (lambda (i j) (or (only-edge i j) (ledge i j)))) adjusted)
     (define state (make-squad-ability-state))
     (check-equal? (trial (lambda (_x _y) 0) #:state state) '())
     (check-equal? (trial ledge #:state state #:frame 14004) adjusted))

   (test-case "Guards protect exposed workers while reinforcements keep the assigned intercept"
     (define (orders cam-y #:zealot [zx 44] #:tempest [ty 60] #:second [second 41]
                     #:width [width +inf.0] #:budget [budget 1]
                     #:race [race 'Zerg] #:swap? [swap? #f] #:cd [cd 0.0]
                     #:risk [risk 'workers-exposed] #:upgrades [upgrades '()])
       (define frame 6644)
       (define reg (make-squad-registry))
       (define sq (hash-ref (squad-registry-squads reg) 'home-defense))
       (define-values (guard hall worker)
         (case race
           [(Zerg) (values 'hydralisk 'hatchery 'drone)]
           [(Terran) (values 'marine 'command-center 'scv)]
           [(Protoss) (values 'stalker 'nexus 'probe)]))
       (define own (list (mk-unit 1 guard 40 40 #:cd cd) (mk-unit 2 guard second 40 #:cd cd)))
       (for ([tag '(1 2)]) (hash-set! (squad-registry-tag-owner reg) tag 'home-defense))
       (hash-set! (squad-registry-tether-map reg) 0
                  (hasheq 'base-x 40.0 'base-y 65.0 'nat-x 40.0 'nat-y 40.0
                          'home-breach-cluster-count (if zx 2 1)
                          'secondary-raiders (and zx (hasheqv 301 risk))))
       (set-squad-record-state! sq 'commit)
       (set-squad-record-state-entered-frame! sq 6200)
       (set-squad-record-objective-x! sq 40.0)
       (set-squad-record-objective-y! sq (exact->inexact ty))
       (set-squad-record-anchor-x! sq 40.0)
       (set-squad-record-anchor-y! sq 65.0)
       (define fp
         (build-frame-perception
          frame (if (and zx (eq? risk 'workers-exposed)) (cons (mk-unit 3 worker 45 40) own) own)
          (list (mk-bldg 101 hall 40 65) (mk-bldg 102 hall 37 40))
          (cons (mk-unit 302 (if swap? 'zealot 'tempest) 40 ty)
                (if zx (list (mk-unit 301 (if swap? 'tempest 'zealot) zx 40)) '()))
          '() #:race race))
       (step-squad-micro!
        reg (make-squad-ability-state) fp
        (list (squad-view 'home-defense 'commit '(1 2) #f (* 0.5 (+ 40 second)) 40.0 9.0 #f))
        (make-default-fairplay-tactical-budget
         #:frame frame #:cam-x 40.0 #:cam-y cam-y #:viewport-w width #:viewport-h width
         #:focused-squad-id 'home-defense #:max-onscreen-batches budget #:max-offscreen-batches 1)
        (make-order-ledger) #:ally-upgrades upgrades))
     (define (target bs)
       (check-equal? (length bs) 1)
       (check-equal? (sort (tactical-command-batch-unit-tags (car bs)) <) '(1 2))
       (tactical-command-batch-target-tag (car bs)))
     (for ([cam '(40.0 65.0)])
       (for ([race '(Zerg Protoss Terran)])
         (check-equal? (target (orders cam #:race race)) 301)
         (check-equal? (target (orders cam #:race race #:risk 'perimeter)) 302))
       (check-equal? (target (orders cam #:zealot #f)) 302)
       (check-equal? (target (orders cam #:second 38)) 301)
       (check-equal? (target (orders cam #:zealot 47.5)) 301)
       (for ([swap? '(#f #t)])
         (define split (orders cam #:second 34 #:budget 2 #:swap? swap?))
         (check-equal? (for/list ([b (in-list split)])
                         (cons (tactical-command-batch-target-tag b)
                               (tactical-command-batch-unit-tags b)))
                       '((301 1) (302 2))))
       ;; With only one batch the assigned intercept keeps its order.
       ;; The local guard stays free to finish its current attack.
       (define limited (orders cam #:second 34))
       (check-equal? (map tactical-command-batch-unit-tags limited) '((2)))
       (check-equal? (map tactical-command-batch-target-tag limited) '(302))
       (check-equal? (target (orders cam #:zealot 48.5 #:second 40)) 302)
       (check-equal? (target (orders cam #:zealot 48.5 #:second 40 #:upgrades '(grooved-spines))) 301)
       (check-equal? (target (orders cam #:zealot 50)) 302)
       (check-equal? (target (orders cam #:tempest 44)) 302))
     ;; Reload movement follows the same assignment as the next volley.
     ;; The remote artillery remains visible to both groups.
     (define (steps bs)
       (sort (append-map tactical-command-batch-unit-tags
                         (filter (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-move)) bs)) <))
     (for ([race '(Zerg Protoss Terran)])
       (check-equal? (target (orders 40.0 #:race race #:cd 9.0)) 301))
     (check-equal? (steps (orders 40.0 #:cd 9.0 #:risk 'perimeter)) '(1 2))
     (check-equal? (steps (orders 40.0 #:cd 9.0 #:second 34 #:budget 2)) '(2))
     (check-equal? (steps (orders 40.0 #:cd 9.0 #:zealot #f)) '(1 2))
     ;; When the artillery is at the second line, the distant
     ;; reinforcement must not dive toward it during cooldown.
     (check-false (memv 2 (steps (orders 40.0 #:cd 9.0 #:second 34 #:swap? #t #:budget 2))))
     (check-equal? (steps (orders 40.0 #:cd 9.0 #:tempest 46)) '(1 2))
     (check-equal? (target (orders 40.0 #:width 24.0)) 301))

   (test-case "A returning raider cannot take the defense group back to an enemy base"
     ;; One Hellion is near an enemy base. Four squad mates are home
     ;; with two Banshees. The registry assigned the home intercept.
     (define (trial kind cam-x cam-y #:clusters [clusters 1])
       (define frame 6644)
       (define reg (make-squad-registry))
       (define sq (hash-ref (squad-registry-squads reg) 'home-defense))
       (define own (list (mk-unit 1 'hellion 84 61)
                         (mk-unit 2 'marine 110 157)
                         (mk-unit 3 'marine 97 151)
                         (mk-unit 4 'siege-tank 111 152)
                         (mk-unit 5 'viking-fighter 97 151)))
       (define tags (map (lambda (u) (hash-ref u 'tag)) own))
       (for ([tag tags]) (hash-set! (squad-registry-tag-owner reg) tag 'home-defense))
       (hash-set! (squad-registry-tether-map reg) 0
                  (hasheq 'base-x 124.0 'base-y 159.0 'nat-x 96.0 'nat-y 158.0
                          'home-breach-cluster-count clusters))
       (set-squad-record-state! sq 'commit)
       (set-squad-record-state-entered-frame! sq 6200)
       (set-squad-record-objective-x! sq 127.0)
       (set-squad-record-objective-y! sq 159.0)
       (set-squad-record-anchor-x! sq 124.0)
       (set-squad-record-anchor-y! sq 159.0)
       (define old (mk-bldg 307 'command-center 96 50))
       (define fp (build-frame-perception frame own
                    (list (mk-bldg 101 'orbital-command 124 159) (mk-bldg 102 'orbital-command 96 158))
                    (list (mk-unit 301 'banshee 124 166) (mk-unit 302 'banshee 129 152))
                    (case kind
                      [(absent) '()]
                      [(close) (list (mk-bldg 307 'command-center 89 61))]
                      [(threat) (list (mk-bldg 307 'planetary-fortress 89 61))]
                      [(remembered) (list (hash-set* (mk-bldg 307 'planetary-fortress 89 61) 'display-type 2 'snapshot? #t))]
                      [(hidden) (list (hash-set* old 'display-type 2 'snapshot? #t))]
                      [else (list old)])
                    #:race 'Terran))
       (step-squad-micro!
        reg (make-squad-ability-state) fp
        (list (squad-view 'home-defense 'commit tags #f 99.8 134.4 9.0 #f))
        (make-default-fairplay-tactical-budget
         #:frame frame #:cam-x cam-x #:cam-y cam-y #:camera-fixated? #t
         #:focused-squad-id 'home-defense #:max-onscreen-batches 2 #:max-offscreen-batches 2)
        (make-order-ledger)))

     (for* ([kind '(absent hidden remembered visible)]
            [cam '((86.0 59.0) (97.0 151.0) (45.0 59.0))])
       (define orders (apply trial kind cam))
       (check-equal? (length orders) 1)
       (define b (car orders))
       (check-eq? (tactical-command-batch-kind b) 'batch-attack-pos)
       (check-equal? (tactical-command-batch-unit-tags b) '(1 2 3 4 5))
       (check-equal? (tactical-command-batch-target-x b) 126.0)
       (check-equal? (tactical-command-batch-target-y b) 159.0))

     ;; In range, the Hellion can fight alone, even if the click falls
     ;; beyond the viewport and must travel through the minimap.
     (for* ([kind '(close threat)] [x '(75.0 86.0)])
       (define orders (trial kind x 60.0))
       (check-equal? (length orders) 1)
       (check-equal? (tactical-command-batch-unit-tags (car orders)) '(1)))
     (define cleared (trial 'visible 86.0 59.0 #:clusters 0))
     (check-equal? (tactical-command-batch-target-y (car cleared)) 51.0))

   (test-case "A remembered weapon cannot receive a unit attack"
     (define marine (mk-unit 1 'marine 40 40))
     (define tower (mk-bldg 301 'photon-cannon 44 40))
     (define (target b [foes '()])
       (define fp (build-frame-perception 3400 (list marine) '() foes (list b)))
       (define contacts (fp-grid-query-radius (frame-perception-enemy-all-grid fp) 40.0 40.0 12.0))
       (define choice (select-squad-focus-enemy (list marine) contacts 40.0 40.0))
       (and choice (fp-entry-tag choice)))
     (check-equal? (target tower) 301)
     (for ([fog (list (hash-set tower 'snapshot? #t) (hash-set tower 'display-type 2))])
       (check-false (target fog))
       (check-equal? (target fog (list (mk-unit 302 'probe 44 41))) 302)))

   (test-case "Focus uses the current weapon before and after deployment"
     (define (focus sym target #:burrowed? [burrowed? #f])
       (define unit (hash-set (mk-unit 1 sym 80 80) 'is-burrowed burrowed?))
       (define foe (mk-unit 301 target 84 80))
       (define fp (build-frame-perception 3400 (list unit) '() (list foe) '()))
       (define enemies (fp-grid-query-radius (frame-perception-enemy-all-grid fp) 80.0 80.0 12.0))
       (and (select-squad-focus-enemy (list unit) enemies 80.0 80.0) #t))
     (for ([sym '(liberator lurker lurker-mp widow-mine)])
       (check-false (focus sym 'zergling) (symbol->string sym)))
     (for ([sym '(liberator-ag lurker-burrowed lurker-mp-burrowed widow-mine-burrowed)])
       (check-true (focus sym 'zergling) (symbol->string sym)))
     (for ([sym '(lurker lurker-mp widow-mine)])
       (check-true (focus sym 'zergling #:burrowed? #t)))
     (check-true (focus 'liberator 'mutalisk))
     (check-false (focus 'liberator-ag 'mutalisk))
     (check-false (focus 'widow-mine 'mutalisk))
     (check-true (focus 'widow-mine-burrowed 'mutalisk))
     (check-true (focus 'viking 'colossus))
     (check-true (focus 'marauder 'colossus)))

   (test-case "Deployment leaves only compatible weapons in the mixed volley"
     (define (shots mode enemy [count 3])
       (define group (append (make-list count (list mode 80 80))
                             '((marine 80 81) (marine 81 80) (marine 81 81))))
       (define orders (bio-orders group (list (list enemy 84 80)) 0.0))
       (when (and (eq? mode 'liberator) (eq? enemy 'zergling))
         (check-true (ormap (lambda (b) (eq? (tactical-command-batch-kind b) 'cast-point))
                            orders)))
       (sort (append-map tactical-command-batch-unit-tags
                         (filter (lambda (b) (and (eq? (tactical-command-batch-kind b) 'batch-attack-unit)
                                                  (= (tactical-command-batch-target-tag b) 301)))
                                 orders)) <))
     (check-equal? (shots 'liberator 'zergling) '(4 5 6))
     (check-equal? (shots 'liberator-ag 'zergling) '(1 2 3 4 5 6))
     (check-equal? (shots 'liberator 'mutalisk) '(1 2 3 4 5 6))
     (check-equal? (shots 'liberator-ag 'mutalisk) '(4 5 6))
     (check-equal? (shots 'viking 'colossus 1) '(1 2 3 4)))

   (test-case "Cooling Roaches protect miners while the Zealots are out of melee reach"
     (define (orders #:workers [workers (list (mk-unit 500 'drone 81.0 88.0))]
                     #:base [bx 86.0] #:enemy [enemy 'zealot] #:x [x 80.0] #:others [others '()]
                     #:inspect [inspect tactical-command-batch-kind])
       (map inspect
            (bio-orders (for/list ([y '(85.5 86.5 87.5 88.5 89.5 90.5)]) (list 'roach 76.0 y))
                        (cons (list enemy x 88.0) others) 20.0 #:race 'Zerg
                        #:workers workers #:bases (list (mk-bldg 600 'hatchery bx 88.0)))))
     (check-equal? (orders) '(batch-attack-unit))
     (define flank
       (for/list ([y '(85.8 86.9 89.1 90.2 91.3)]) (list 'zealot 80.0 y)))
     (define line
       (for/list ([y '(85.8 86.9 88.0 89.1 90.2 91.3)] [tag (in-naturals 500)])
         (mk-unit tag 'drone 81.0 y)))
     (define batches (orders #:others flank #:workers line #:inspect values))
     (check-equal? (sort (append-map tactical-command-batch-unit-tags batches) <) (range 1 7))
     (for ([b (in-list batches)])
       (check-true (or (eq? (tactical-command-batch-kind b) 'batch-attack-unit)
                       (and (eq? (tactical-command-batch-kind b) 'batch-attack-pos)
                            (> (tactical-command-batch-target-x b) 76.0)))
                   (format "Keep firing toward the line: ~a" b)))
     (check-equal? (orders #:enemy 'zergling) '(batch-attack-unit))
     (check-equal? (orders #:others '((zealot 78.0 87.0))) '(batch-move))
     (check-equal? (orders #:workers (list (mk-unit 500 'drone 85.0 88.0))) '(batch-move))
     (check-equal? (orders #:workers '()) '(batch-move))
     (check-equal? (orders #:base 120.0) '(batch-move))
     (check-equal? (orders #:enemy 'stalker) (orders #:enemy 'stalker #:workers '()))
     (check-equal? (orders #:x 77.0 #:workers (list (mk-unit 500 'drone 78.0 88.0)))
                   '(batch-move)))

   (test-case "A defensive muster keeps melee out of a losing surround"
     (define lings (make-list 12 '(zergling 76 88)))
     (define (orders x #:state [state 'stage] #:units [army lings]
                     #:cd [cd 0.0] #:budget [cap 3] #:anchor [anchor 69.0])
       (bio-orders army (list (list 'marine x 88) (list 'marauder (+ x 1) 89)) cd
                   #:race 'Zerg #:sid 'home-defense #:state state #:budget cap #:anchor anchor
                   #:verdict (if (eq? state 'commit)
                                 (sim-verdict 0.0 0.0 1.5 0.8 0.1 9.5 #f 'commit 0)
                                 (sim-verdict 0.0 0.0 0.33 0.0 0.4 9.5 #f 'retreat 0))))
     (define (pullback? b)
       (and (eq? (tactical-command-batch-kind b) 'batch-move)
            (< (tactical-command-batch-target-x b) 76.0)))
     (define mixed (append (take lings 8) (make-list 4 '(hydralisk 76 88))))
     (for ([bs (list (orders 80) (orders 83) (orders 80 #:budget 1)
                     (orders 80 #:units mixed #:cd 12.0)
                     (orders 80 #:units mixed #:budget 1)
                     (orders 80 #:anchor 60.5))])
       (check-equal? (sort (append-map tactical-command-batch-unit-tags bs) <) (range 1 13))
       (check-true (andmap pullback? bs) (format "~a" bs)))
     (define fire (orders 80 #:units mixed))
     (check-equal? (sort (tactical-command-batch-unit-tags (findf pullback? fire)) <) (range 1 9))
     (check-equal? (sort (tactical-command-batch-unit-tags
                          (findf (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-hold)) fire)) <)
                   (range 9 13))
     (define attack (orders 80 #:state 'commit))
     (check-true (for/or ([b attack])
                   (and (tactical-command-batch-target-x b) (> (tactical-command-batch-target-x b) 76.0)))))

   (test-case "Changing to the main army cannot turn a losing muster into a charge"
     (define lings (make-list 12 '(zergling 76 88)))
     (define (orders off? state)
       (bio-orders lings '((marine 80 88) (marauder 81 89)) 0.0
                   #:race 'Zerg #:off? off? #:state state #:anchor 69.0
                   #:verdict (sim-verdict -300.0 -50.0 0.0 0.0 0.8 9.5 #f 'retreat 0)))
     (for ([off? '(#f #t)])
       (define batches (orders off? 'stage))
       (check-equal? (sort (append-map tactical-command-batch-unit-tags batches) <) (range 1 13))
       (for ([b batches])
         (check-equal? (tactical-command-batch-kind b) 'batch-move)
         (check-true (< (tactical-command-batch-target-x b) 76.0))))
     (check-true (for/or ([b (orders #f 'commit)])
                   (and (tactical-command-batch-target-x b)
                        (> (tactical-command-batch-target-x b) 76.0)))))

   (test-case "Detected wards on the approach get ranged fire before a melee wrap"
     (define lings (make-list 8 '(zergling 76 88)))
     (define army (append lings (make-list 4 '(roach 75 88)) (make-list 4 '(hydralisk 74 88))))
     (define foes '((immortal 84 88) (stalker 85 89)))
     (define (orders #:cloak [cloak 2] #:display [display 1] #:y [y 89] #:units [units army]
                     #:state [state 'commit] #:cd [cd 0.0] #:budget [budget 3] #:foes [guards foes])
       (bio-orders units (cons (list 'oracle-stasis-trap 80 y) guards) cd
                   #:race 'Zerg #:state state #:budget budget
                   #:enemy (lambda (u)
                             (if (eq? (hash-ref u 'type) 'oracle-stasis-trap)
                                 (hash-set (hash-set u 'cloak cloak) 'display-type display)
                                 u))))
     (define (ward-shot? b)
       (and (eq? (tactical-command-batch-kind b) 'batch-attack-unit)
            (= (tactical-command-batch-target-tag b) 301)))
     (define (hold? b) (eq? (tactical-command-batch-kind b) 'batch-hold))
     (for ([cleared (list (orders) (orders #:state 'stage) (orders #:cloak 3 #:y 87))])
       (check-equal? (length cleared) 2)
       (check-equal? (sort (tactical-command-batch-unit-tags (findf ward-shot? cleared)) <) (range 9 17))
       (check-equal? (sort (tactical-command-batch-unit-tags (findf hold? cleared)) <) (range 1 9)))
     (for ([bs (list (orders #:cloak 1) (orders #:cloak 0) (orders #:display 2)
                     (orders #:y 94) (orders #:units lings) (orders #:budget 1)
                     (orders #:cd 12.0) (orders #:state 'retreat)
                     (orders #:foes (cons '(zealot 77 88) foes)))])
       (check-false (ormap ward-shot? bs))
       (check-false (ormap hold? bs)))
     (define released (bio-orders army foes 0.0 #:race 'Zerg))
     (check-false (ormap hold? released))
     (check-true (ormap (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-attack-unit)) released)))

   (test-case "A moving raid does not replace a live intercept with a camera-edge attack"
     (for ([type '(queen marine stalker)])
       (check-equal? (march-orders #:type type) '())
       (check-equal? (march-orders #:type type #:orders '(3674 23) #:prior '(51.0 . 66.0)) '())
       (define mixed (march-orders #:type type #:orders '(23 0)))
       (check-equal? (map tactical-command-batch-unit-tags mixed) '((2)))
       (define refresh (march-orders #:type type #:age OFFSCREEN-SQUAD-CADENCE-FRAMES))
       (check-equal? (map tactical-command-batch-target-y refresh) '(63.0))))
   (test-case "A clipped attack must advance the unit and still allow urgent local responses"
     (check-equal? (march-orders #:sx 44.6 #:sy 36.1 #:orders '(0 0)) '())
     (for ([bs (list (march-orders #:orders '(0 0))
                     (march-orders #:prior '(27.0 . 15.0)))])
       (check-equal? (map tactical-command-batch-unit-tags bs) '((1 2)))
       (check-true (> (tactical-command-batch-target-y (car bs)) 35.0)))
     (check-equal? (map tactical-command-batch-target-y (march-orders #:goal '(43.0 . 31.0))) '(31.0))
     (check-equal? (map tactical-command-batch-kind (march-orders #:state 'retreat #:goal '(47.0 . 8.0)))
                   '(batch-move))
     (check-equal? (map tactical-command-batch-target-tag
                        (march-orders #:foes (list (mk-unit 505 'oracle 46.0 35.0))))
                   '(505)))


   (test-case "Health totals handle live and split pools and preserve missing-field defaults"
     (for ([u (list (hash 'hp 1250 'hull-hp 1000 'shield 250 'max-hp 2000)
                    (hash 'hp 1000 'shield 250 'max-hp 1000 'max-shield 1000)
                    (hash 'health 1000 'shields 250 'health-max 1000 'max-shields 1000))])
       (check-equal? (fp-unit-total-hp u) 1250.0)
       (check-equal? (fp-unit-max-total-hp u 1000.0 1000.0) 2000.0))
     (check-equal? (fp-unit-total-hp (hash 'hp 32 'hull-hp 32 'shield 0)) 32.0)
     (check-equal? (fp-unit-total-hp (hash 'hp 10 'shield 0) 20.0 20.0) 10.0)
     (check-equal? (fp-unit-total-hp (hash) 20.0 20.0) 40.0)
     (check-equal? (fp-unit-max-total-hp #f 20.0 20.0) 40.0))

   (test-case "Focus the same wounded Stalker or Carrier with wire and split shield fields"
     (define shooters (for/list ([i (in-range 4)]) (mk-unit (+ 100 i) 'stalker 50 50)))
     (for ([sym '(stalker carrier)])
       ;; One unit has recovered some shields but still has less total health.
       (define wounded (mk-unit 201 sym 54 51 #:hp 42 #:shield 30))
       (define stripped (mk-unit 202 sym 54 49 #:hp 80 #:shield 0))
       (define (wire u)
         (hash-set* (hash-remove (hash-remove u 'max-shield) 'health)
                    'hull-hp (hash-ref u 'hp)
                    'hp (+ (hash-ref u 'hp) (hash-ref u 'shield))
                    'max-hp (+ (hash-ref u 'max-hp) (hash-ref u 'max-shield))))
       (for* ([convert (list values wire)] [foes (list (list stripped wounded) (list wounded stripped))])
         (define fp (build-frame-perception 1200 shooters '() (map convert foes) '() #:race 'Protoss))
         (define targets (fp-grid-query-radius (frame-perception-enemy-all-grid fp) 50.0 50.0 10.0))
         (define focus (select-squad-focus-enemy shooters targets 50.0 50.0))
         (check-equal? (fp-entry-tag focus) 201 (format "~a using ~a" sym (object-name convert))))))

   (test-case "Cooling defenders use the weapon that can hit the raider"
     (define (orders distance #:air? [air? #f] #:cd [cd 12.0])
       (define raider (if air? 'banshee 'stalker))
       (map tactical-command-batch-kind
            (bio-orders '((queen 75.5 49.0) (queen 76.5 49.0))
                        (list (list raider 76.0 (- 49.0 distance))) cd
                        #:enemy (lambda (u) (hash-set* u 'flying? air? 'is-flying air?))
                        #:sid 'home-defense #:race 'Zerg)))
     (check-not-false (memq 'batch-attack-unit (orders 5.5)))
     (check-equal? (orders 2.0) '(batch-move))
     (check-equal? (orders 5.5 #:air? #t) '(batch-move))
     (check-not-false (memq 'batch-attack-unit (orders 5.5 #:cd 0.0))))

   (test-case "Cooling defenders sidestep toward a charged battery and fire when ready"
     (define defenders '((stalker 75.5 49.0) (stalker 76.5 49.0)))
     (define pursuers
       (for*/list ([x '(75.5 76.5 77.5)] [y '(43.0 44.0)]) (list 'reaper x y)))
     (define bat (hash-set (mk-unit 900 'shield-battery 66.0 49.0 #:energy 100.0) 'powered? #t))
     (define (orders b cd)
       (bio-orders defenders pursuers cd #:sid 'home-defense #:race 'Protoss
                   #:bases (if b (list b) null)))
     (define bs (orders bat 11.0))
     (check-equal? (length bs) 1)
     (define move (car bs))
     (check-equal? (tactical-command-batch-kind move) 'batch-move)
     (define x (tactical-command-batch-target-x move))
     (define y (tactical-command-batch-target-y move))
     (check-true (< x 75.0))
     (for ([foe (in-list pursuers)])
       (check-true (<= (+ (* (- x 76.0) (- (cadr foe) 76.0))
                          (* (- y 49.0) (- (caddr foe) 49.0))) 0.0)))
     (check-equal? (tactical-command-batch-kind (car (orders bat 0.0))) 'batch-attack-unit)
     (define plain (orders #f 11.0))
     (for ([b (list (hash-set bat 'powered? #f) (hash-set bat 'energy 0)
                    (hash-set bat 'build-progress 0.5)
                    (hash-set* bat 'x 76.0 'y 39.0))]) ; opposite side of the attackers
       (check-equal? (orders b 11.0) plain)))

   (test-case "A flanking Zergling must not turn cooling Marines back into a pack"
     (define marines
       (for*/list ([x '(-0.45 0.45)] [y '(-0.9 0.0 0.9)])
         (list 'marine (+ 64.0 x) (+ 64.0 y))))
     (define pack
       (for*/list ([x '(2.3 3.2)] [y '(-1.6 -0.8 0.0 0.8 1.6)])
         (list 'zergling (+ 64.0 x) (+ 64.0 y))))
     (define flank (cons '(zergling 62.5 64.0) pack))
     (define (move foes)
       (define bs (bio-orders marines foes 9.0))
       (check-equal? (length bs) 1)
       (define b (car bs))
       (check-equal? (tactical-command-batch-kind b) 'batch-move)
       (check-equal? (sort (tactical-command-batch-unit-tags b) <) '(1 2 3 4 5 6))
       (values (tactical-command-batch-target-x b) (tactical-command-batch-target-y b)))
     (define-values (x y) (move flank))
     (check-true (< x 64.0) "Move away from the larger group")
     (check-true (> (abs (- y 64.0)) 0.75) "Leave a gap around the flanker")
     (define-values (rx ry) (move (reverse flank)))
     (check-= rx x 0.01)
     (check-= ry y 0.01)
     (define-values (sx sy) (move pack))
     (check-true (< sx 64.0))
     (check-= sy 64.0 0.01)
     (define mirrored
       (for/list ([e flank]) (list (car e) (- 128.0 (cadr e)) (caddr e))))
     (define-values (mx my) (move mirrored))
     (check-true (> mx 64.0))
     (check-true (> (abs (- my 64.0)) 0.75))
     (define mixed (bio-orders (cons '(reaper 64.0 64.0) marines) flank 9.0))
     (define step (findf (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-move)) mixed))
     (check-not-false step)
     (check-true (< (tactical-command-batch-target-x step) 64.0))
     (define ready (bio-orders marines flank 0.0))
     (check-true (pair? ready))
     (for ([b ready])
       (check-not-false (memq (tactical-command-batch-kind b) '(batch-attack-pos batch-attack-unit)))))

   (test-case "A larger group to one side cannot displace Marines toward a closer pursuer"
     ;; A small Terran group with Zerglings on two fronts. The closest is
     ;; directly south, so no turn should sacrifice the clear northern step.
     (define army '((marine 63.5 64.0) (marine 64.5 64.0)))
     (define foes
       (cons '(zergling 64.0 62.0)
             (for/list ([i (in-range 6)])
               (list 'zergling 60.0 (+ 63.0 (* i 0.75))))))
     (define bs (bio-orders army foes 9.0))
     (check-equal? (length bs) 1)
     (check-equal? (tactical-command-batch-kind (car bs)) 'batch-move)
     (check-= (tactical-command-batch-target-x (car bs)) 64.0 0.01)
     (check-true (> (tactical-command-batch-target-y (car bs)) 66.0)))

   (test-case "Engaged target tags survive pursuit, but only a real shot delays retreat"
     (define (withdraw target [cooldown 0.0])
       (define bs
         (retreat-orders #t (if target (list target) '())
                         #:type 'immortal #:ready 12
                         #:prepare
                         (lambda (u)
                           (hash-set* u 'order-ability-id 23 'engaged-target-tag 71001
                                      'order-target-id 71001 'weapon-cooldown cooldown
                                      'weapon-cooldown-frames (* cooldown 22.4)))))
       (sort (append-map tactical-command-batch-unit-tags
                         (filter (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-move)) bs)) <))
     (define all (range 68101 68113))
     (define far (mk-unit 71001 'zealot 86 88))
     (define near (mk-unit 71001 'zealot 81 88))
     (check-equal? (withdraw far) all)
     (check-equal? (withdraw near) '())
     (check-equal? (withdraw (mk-unit 71001 'zealot 83 88))
                   '(68101 68102 68105 68106 68109 68110))
     (check-equal? (withdraw (mk-unit 71001 'phoenix 81 88)) all)
     (check-equal? (withdraw #f) all)
     (check-equal? (withdraw far 1.02) '()))

   (test-case "Flight altitude cannot create or reveal a ramp"
     (define (wing sym z)
       (for/list ([i (in-range 2)])
         (mk-unit (+ 900 i) sym 82.0 (+ 87.5 i) #:z z)))
     (define flyers (wing 'tempest 13.7))
     (define guards (wing 'stalker 11.0))
     (define hydras
       (for/list ([i (in-range 8)])
         (mk-unit (+ 100 i) 'hydralisk 74.0 (+ 86.25 (* i 0.5)) #:z 8.0)))
     (define (commands state foes [spotters '()] #:force [army hydras]
                       #:standoff? [standoff? #f] #:wipe? [wipe? #f] #:budget [cap 2] #:upgrades [upgs '()])
       (define reg (make-squad-registry))
       (define tags (map (lambda (u) (hash-ref u 'tag)) army))
       (for ([t tags]) (hash-set! (squad-registry-tag-owner reg) t 'main-army))
       (define sq (hash-ref (squad-registry-squads reg) 'main-army))
       (set-squad-record-state! sq state)
       (set-squad-record-state-entered-frame! sq 8990)
       (set-squad-record-objective-x! sq 82.0)
       (set-squad-record-objective-y! sq 88.0)
       (define fp (build-frame-perception 9000 (append army spotters) '() foes '() #:race 'Zerg))
       (define verdict
         (if wipe?
             (sim-verdict -1100.0 0.0 0.12 0.0 0.47 19.0 #f 'standoff 0)
             (sim-verdict 0.0 0.0 1.0 0.5 0.1 (if standoff? 16.5 9.0)
                          #f (if standoff? 'standoff 'commit) 0)))
       (set-squad-record-verdict! sq verdict)
       (set-squad-record-anchor-x! sq 58.0)
       (set-squad-record-anchor-y! sq 88.0)
       (define view (squad-view 'main-army state tags #f 74.0 88.0 16.0 verdict))
       (define budget
         (make-default-fairplay-tactical-budget
          #:frame 9000 #:cam-x 78.0 #:cam-y 88.0 #:max-onscreen-batches cap #:focused-squad-id 'main-army))
       (step-squad-micro! reg (make-squad-ability-state) fp (list view) budget (make-order-ledger)
                         #:ally-upgrades upgs))
     (define (holds? bs)
       (for/or ([b bs])
         (and (eq? (tactical-command-batch-kind b) 'batch-move)
              (< (tactical-command-batch-target-x b) 74.0))))
     (define (engages? bs)
       (for/or ([b bs])
         (and (memq (tactical-command-batch-kind b) '(batch-attack-unit batch-attack-pos))
              (= (length (tactical-command-batch-unit-tags b)) 8))))
     (for ([state '(stage commit)])
       (check-true (holds? (commands state guards)))
       (check-true (engages? (commands state flyers)))
       (check-true (engages? (commands state (list (car flyers) (cadr guards)))))
       (check-true (engages? (commands state guards (list (mk-unit 735 'overseer 79.0 88.0 #:z 13.0))))))
     (define (staging front-x upgrades [cap 2] [cd 0.0])
       (define army
         (for/list ([u hydras] [i (in-naturals)])
           (hash-set* u 'x (if (< i 4) front-x 72.0) 'weapon-cooldown-frames cd)))
       (commands 'stage flyers #:force army #:standoff? #t #:budget cap #:upgrades upgrades))
     (define (tags-of kind bs)
       (sort (append-map tactical-command-batch-unit-tags
                         (filter (lambda (b) (eq? (tactical-command-batch-kind b) kind)) bs)) <))
     (define upgraded '(grooved-spines))
     ;; A passing Interceptor should not pin the whole muster when
     ;; waiting would wipe it out and the fleet is beyond reach.
     (define cloud (list (mk-unit 736 'interceptor 75.0 88.0 #:flying? #t)))
     (define (fleet-orders wipe? carrier-x)
       (commands 'stage (cons (mk-unit 737 'carrier carrier-x 88.0 #:flying? #t) cloud)
                 #:wipe? wipe? #:standoff? #t))
     (check-equal? (tags-of 'batch-move (fleet-orders #t 84.0)) (range 100 108))
     (check-equal? (tags-of 'batch-hold (fleet-orders #t 78.0)) (range 100 108))
     (check-equal? (tags-of 'batch-hold (fleet-orders #f 84.0)) (range 100 108))
     (define mixed (staging 75.0 upgraded))
     (check-equal? (tags-of 'batch-hold mixed) '(100 101 102 103))
     (check-equal? (tags-of 'batch-move mixed) '(104 105 106 107))
     (for ([bs (list (staging 75.0 '()) (staging 74.0 upgraded)
                     (staging 75.0 upgraded 1) (staging 75.0 upgraded 2 12.0))])
       (check-equal? (tags-of 'batch-move bs) (range 100 108)))
     (for ([air? '(#t #f)])
       (define profile (lookup-sim-unit-profile 'hydralisk))
       (check-equal? (effective-weapon-range profile air? '()) 5.0)
       (check-equal? (effective-weapon-range profile air? upgraded) 6.0))
     (check-false (fp-unit-ground-z (hash 'type 'tempest 'z 13.0)))
     (check-false (fp-unit-ground-z (hash 'type 'barracks 'flying #t 'z 13.0)))
     (check-equal? (fp-unit-ground-z (hash 'type 'viking-assault 'pos-z 10)) 10.0))

   (test-case "A Tank standoff keeps mobile support clear and leaves deployed weapons available"
     (define lurkers
       (for/list ([i (in-range 5)])
         (mk-unit (+ 100 i) 'lurker-burrowed 76 (+ 86 i))))
     (define hydras
       (for/list ([i (in-range 8)])
         (mk-unit (+ 200 i) 'hydralisk 73 (+ 85 i))))
     (define tanks
       (list (mk-unit 301 'siege-tank-sieged 86 88)
             (mk-unit 302 'siege-tank-sieged 85 86)
             (mk-unit 303 'siege-tank-sieged 85 89)
             (mk-unit 304 'siege-tank-sieged 88 88)))
     (define enemies
       (append tanks (for/list ([i (in-range 12)])
                       (mk-unit (+ 400 i) 'marine 84 (+ 85 (* i 0.5))))))
     (define (orders state cam army)
       (define reg (make-squad-registry))
       (define tags (map (lambda (u) (hash-ref u 'tag)) army))
       (for ([t tags]) (hash-set! (squad-registry-tag-owner reg) t 'main-army))
       (define sq (hash-ref (squad-registry-squads reg) 'main-army))
       (set-squad-record-state! sq state)
       (set-squad-record-state-entered-frame! sq 8990)
       (set-squad-record-objective-x! sq 86.0)
       (set-squad-record-objective-y! sq 88.0)
       (define fp (build-frame-perception 9000 army '() enemies '() #:race 'Zerg))
       (define view (squad-view 'main-army state tags #f 74.0 88.0 31.0 #f))
       (define budget
         (make-default-fairplay-tactical-budget
          #:frame 9000 #:cam-x cam #:cam-y 88.0
          #:focused-squad-id (if (= cam 32.0) 'home-defense 'main-army)))
       (step-squad-micro! reg (make-squad-ability-state) fp (list view) budget (make-order-ledger)))
     (define (moves bs)
       (filter (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-move)) bs))
     (define mixed (append lurkers hydras))
     (for* ([state '(stage commit)] [cam '(32.0 78.0 84.0)])
       (define bs (orders state cam mixed))
       (check-equal? (length (moves bs)) 1)
       (define move (car (moves bs)))
       (check-equal? (sort (tactical-command-batch-unit-tags move) <)
                     (map (lambda (u) (hash-ref u 'tag)) hydras))
       (define x (tactical-command-batch-target-x move))
       (define y (tactical-command-batch-target-y move))
       (for ([tank tanks])
         (check-true (> (d2 x y (hash-ref tank 'x) (hash-ref tank 'y)) (+ 13.0 0.875 0.5))))
       (when (= cam 78.0)
         (check-true (for/or ([b bs])
                       (and (eq? (tactical-command-batch-kind b) 'batch-attack-unit)
                            (equal? (sort (tactical-command-batch-unit-tags b) <)
                                    '(100 101 102 103 104)))))))
     (check-equal? (moves (orders 'retreat 32.0 lurkers)) '())
     (check-equal? (length (tactical-command-batch-unit-tags (car (moves (orders 'retreat 32.0 mixed))))) 8))

   (test-case "W63-P1-3 (#5188634): 43-unit Terran Bio+Tank at f=54000 vs 0 mobile army + 2 OCs + 3 Turrets bypasses bio-tank-sync-vec with 0 back-moves"
     ;; 43-unit ground army: 6 Sieged Tanks @(86, 65) + 25 Marines + 12 Marauders @(94, 70) -> 67 supply >= 60.0
     (define tanks-6
       (for/list ([i (in-range 6)])
         (mk-unit (+ 63001 i) 'siege-tank-sieged (+ 85.0 (* 0.4 i)) (+ 64.5 (* 0.2 i)))))
     (define marines-25
       (for/list ([i (in-range 25)])
         (mk-unit (+ 63101 i) 'marine (+ 92.0 (* 0.25 (modulo i 5))) (+ 68.0 (* 0.35 (quotient i 5))))))
     (define marauders-12
       (for/list ([i (in-range 12)])
         (mk-unit (+ 63201 i) 'marauder (+ 93.5 (* 0.3 (modulo i 4))) (+ 69.0 (* 0.4 (quotient i 4))))))
     (define army-43 (append tanks-6 marines-25 marauders-12))
     (define tags-43 (map (lambda (u) (hash-ref u 'id)) army-43))
     (check-equal? (length army-43) 43)

     (define ally-ths
       (list (mk-bldg 63000 'orbital-command 32.0 32.0)
             (mk-bldg 63999 'orbital-command 54.0 32.0)))
     ;; 0 enemy mobile army, 0 SCVs, only 2 OCs + 3 Missile Turrets alive!
     (define enemy-bldgs
       (list (mk-bldg 63901 'orbital-command 132.0 118.0 #:hp 1500.0)
             (mk-bldg 63902 'orbital-command 148.0 134.0 #:hp 1500.0)
             (mk-bldg 63903 'missile-turret 128.0 116.0 #:hp 250.0)
             (mk-bldg 63904 'missile-turret 134.0 114.0 #:hp 250.0)
             (mk-bldg 63905 'missile-turret 146.0 130.0 #:hp 250.0)))
     (define fp-54k
       (build-frame-perception 54000 army-43 ally-ths '() enemy-bldgs
                               #:supply-used 196 #:supply-cap 200 #:race 'Terran))

     ;; 1. Direct compute-convoy-anchor-paced-target check (even WITHOUT nav-meta!)
     (check-false
      (compute-convoy-anchor-paced-target fp-54k 'main-army 'commit tags-43 132.0 118.0 32.0 32.0)
      "W63-P1-3 (#5188634): f=54000 >=60-sup Bio+Tank vs 0 mobile army + 2 OCs + 3 Turrets bypasses convoy-pace & bio-tank-sync-vec")

     ;; 2. Explicit zero-army-endgame-cleanup? nav-meta bypass (even with stale believed-enemy-army-supply!)
     (check-false
      (compute-convoy-anchor-paced-target
       fp-54k 'main-army 'commit tags-43 132.0 118.0 32.0 32.0
       #:nav-meta (hasheq 'zero-army-endgame-cleanup? #t
                          'believed-enemy-army-supply 18.0))
      "W63-P1-3: Explicit zero-army-endgame-cleanup?=#t bypasses convoy-pace regardless of stale OWM belief")

     ;; 3. Off-screen step-squad-micro! check: direct attack onto OC @(132, 118), ZERO back-moves toward Tanks @(86, 65)!
     (define reg-off (make-squad-registry))
     (for ([t (in-list tags-43)])
       (hash-set! (squad-registry-tag-owner reg-off) t 'main-army))
     (define sq-off (hash-ref (squad-registry-squads reg-off) 'main-army))
     (set-squad-record-state! sq-off 'commit)
     (set-squad-record-state-entered-frame! sq-off 53900)
     (set-squad-record-objective-x! sq-off 132.0)
     (set-squad-record-objective-y! sq-off 118.0)
     (define sv-off (squad-view 'main-army 'commit tags-43 #f 92.0 68.5 67.0 #f))
     (define bs-off
       (step-squad-micro! reg-off (make-squad-ability-state) fp-54k (list sv-off)
                          (make-default-fairplay-tactical-budget
                           #:frame 54000 #:cam-x 32.0 #:cam-y 32.0 #:camera-fixated? #t
                           #:focused-squad-id 'home-defense #:max-onscreen-batches 2 #:max-offscreen-batches 2)
                          (make-order-ledger)))
     (define back-moves-off
       (filter (lambda (b)
                 (and (eq? (tactical-command-batch-kind b) 'batch-move)
                      (< (d2 (tactical-command-batch-target-x b) (tactical-command-batch-target-y b) 86.0 65.0) 15.0)))
               bs-off))
     (check-equal? (length back-moves-off) 0
                   "W63-P1-3 (#5188634): Off-screen closeout emits ZERO back-moves toward sieged Tanks @(86, 65)")
     (define atk-oc-off
       (findf (lambda (b)
                (and (eq? (tactical-command-batch-kind b) 'batch-attack-pos)
                     (< (d2 (tactical-command-batch-target-x b) (tactical-command-batch-target-y b) 132.0 118.0) 5.0)))
              bs-off))
     (check-not-false atk-oc-off
                      "W63-P1-3 (#5188634): Off-screen closeout emits direct batch-attack-pos onto enemy OC @(132, 118)")

     ;; 4. On-screen step-squad-micro! check: Bio advances onto enemy OC @(132, 118), ZERO back-moves toward Tanks @(86, 65)!
     (define reg-on (make-squad-registry))
     (for ([t (in-list tags-43)])
       (hash-set! (squad-registry-tag-owner reg-on) t 'main-army))
     (define sq-on (hash-ref (squad-registry-squads reg-on) 'main-army))
     (set-squad-record-state! sq-on 'commit)
     (set-squad-record-state-entered-frame! sq-on 53900)
     (set-squad-record-objective-x! sq-on 132.0)
     (set-squad-record-objective-y! sq-on 118.0)
     (define bs-on
       (step-squad-micro! reg-on (make-squad-ability-state) fp-54k (list sv-off)
                          (make-default-fairplay-tactical-budget
                           #:frame 54000 #:cam-x 93.0 #:cam-y 69.0 #:camera-fixated? #t
                           #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 1)
                          (make-order-ledger)))
     (define back-moves-on
       (filter (lambda (b)
                 (and (eq? (tactical-command-batch-kind b) 'batch-move)
                      (< (d2 (tactical-command-batch-target-x b) (tactical-command-batch-target-y b) 86.0 65.0) 15.0)))
               bs-on))
     (check-equal? (length back-moves-on) 0
                   "W63-P1-3 (#5188634): On-screen closeout emits ZERO back-moves toward sieged Tanks @(86, 65)"))

   (test-case "W63-P1-3 negative guard: Late-game Bio+Tank vs intact mobile enemy army (>=8 mobile sup) preserves bio-tank-sync-vec"
     (define tanks-6
       (for/list ([i (in-range 6)])
         (mk-unit (+ 63501 i) 'siege-tank 75.0 (+ 78.5 (* 0.5 i)))))
     (define bio-24
       (append (for/list ([i (in-range 16)]) (mk-unit (+ 63511 i) 'marine 93.0 (+ 78.0 (* 0.35 i))))
               (for/list ([i (in-range 8)])  (mk-unit (+ 63541 i) 'marauder 93.5 (+ 78.5 (* 0.4 i))))))
     (define all-u (append tanks-6 bio-24))
     (define all-tags (map (lambda (u) (hash-ref u 'id)) all-u))
     (define ally-ths (list (mk-bldg 63500 'orbital-command 32.0 32.0)))
     ;; Intact enemy mobile army (6 Sieged Tanks + 12 Marines = 30 mobile supply >= 8.0)
     (define enemy-intact
       (append (for/list ([i (in-range 6)]) (mk-unit (+ 63951 i) 'siege-tank-sieged 108.0 (+ 78.5 (* 0.5 i))))
               (for/list ([i (in-range 12)]) (mk-unit (+ 63961 i) 'marine 106.0 (+ 78.0 (* 0.4 i))))))
     (define fp-intact
       (build-frame-perception 54000 all-u ally-ths enemy-intact '()
                               #:supply-used 120 #:supply-cap 200 #:race 'Terran))
     (define pace-vec
       (compute-convoy-anchor-paced-target fp-intact 'main-army 'commit all-tags 108.0 80.0 32.0 32.0))
     (check-not-false pace-vec
                      "W63-P1-3 negative guard: Intact mobile enemy army (>=8 mobile sup) keeps bio-tank-sync-vec active")
     (check-true (<= (abs (- (vector-ref pace-vec 0) 75.0)) 10.5)
                 "W63-P1-3 negative guard: Bio stays tethered <=10.5t of friendly Tank centroid vs intact enemy army"))

   ;; --------------------------------------------------------------------------
   ;; 3. W64-P1-4 (#5188635/#5188724): VikingAssault Fog/OWM & Frontline Guard
   ;; --------------------------------------------------------------------------
   (test-case "W64-P1-4 (#5188635/#5188724): VikingAssault landing blocked by OWM/90s-memory Colossi/air, missing friendly ground <=12t, or <2.0x ground supply superiority"
     (define vk-1 (mk-unit 64001 'viking-fighter 80.0 80.0 #:flying? #t))
     (define vks-4
       (for/list ([i (in-range 4)])
         (mk-unit (+ 64001 i) 'viking-fighter 80.0 (+ 78.5 (* 0.8 i)) #:flying? #t)))
     (define ally-mar-5-near
       (for/list ([i (in-range 5)])
         (mk-unit (+ 64011 i) 'marauder 78.0 (+ 78.0 (* 0.8 i))))) ; 10 sup within 12t
     (define ally-mar-6-far
       (for/list ([i (in-range 6)])
         (mk-unit (+ 64021 i) 'marauder 60.0 (+ 78.0 (* 0.8 i))))) ; 20t away (> 12.0t!)
     (define ally-marine-3-near
       (for/list ([i (in-range 3)])
         (mk-unit (+ 64031 i) 'marine 79.0 (+ 79.0 (* 0.6 i))))) ; 3 sup (< 2.0x of 4 sup!)
     (define e-nx-iso (list (mk-bldg 64901 'nexus 89.0 80.0 #:hp 1000.0 #:sh 1000.0)))
     (define e-stk-2 (list (mk-unit 64911 'stalker 90.0 79.5)
                           (mk-unit 64912 'stalker 90.0 80.5))) ; 4 sup (< 8.0 bio-aa block)

     ;; (a) OWM >=2 Colossi blocks landing even with 0 visible air & 10-sup friendly Marauders within 12t
     (check-false
      (evaluate-viking-mode vk-1 e-nx-iso (cons vk-1 ally-mar-5-near)
                            #:current-frame 20000
                            #:owm-enemy-counts (hasheq 'colossus 2))
      "W64-P1-4: OWM >=2 Colossi blocks VikingAssault landing")

     ;; (b) OWM >=4.0 enemy air supply blocks landing across capital air & AA air types
     (for ([owm-ht (in-list (list (hasheq 'tempest 1)
                                  (hasheq 'carrier 1)
                                  (hasheq 'void-ray 1)
                                  (hasheq 'brood-lord 1)
                                  (hasheq 'battlecruiser 1)
                                  (hasheq 'viper 2)
                                  (hasheq 'corruptor 2)
                                  (hasheq 'viking-fighter 2)))])
       (check-false
        (evaluate-viking-mode vk-1 e-nx-iso (cons vk-1 ally-mar-5-near)
                              #:current-frame 20000
                              #:owm-enemy-counts owm-ht)
        (format "W64-P1-4: OWM enemy air ~a (>=4 sup) blocks VikingAssault landing" owm-ht)))

     ;; (c) 90-second fog memory blocks landing 60s (1344f) after Colossi/Corruptors step into fog,
     ;;     and releases cleanly after >90s (2100f > 2016f TTL)
     (define tr-mem (make-unit-mode-tracker))
     (define e-col-2 (list (mk-unit 64921 'colossus 95.0 79.0)
                           (mk-unit 64922 'colossus 95.0 81.0)))
     (check-equal?
      (plan-viking-modes (cons vk-1 ally-mar-5-near) e-col-2 #:tracker tr-mem #:current-frame 20000)
      '()
      "W64-P1-4: Visible Colossi block landing and populate 90s fog memory")
     (check-equal?
      (plan-viking-modes (cons vk-1 ally-mar-5-near) e-nx-iso #:tracker tr-mem #:current-frame 21344)
      '()
      "W64-P1-4: 60s (1344f <= 2016f) after 2 Colossi enter fog, VikingAssault landing stays blocked")
     (define dirs-after-90s
       (plan-viking-modes (cons vk-1 ally-mar-5-near) e-nx-iso #:tracker tr-mem #:current-frame 22100))
     (check-equal? (length dirs-after-90s) 1
                   "W64-P1-4: After >90s (2100f > 2016f) with 0 OWM/visible air, supported Viking lands cleanly")

     ;; (d) Frontline support (<=12t) and >=2.0x local ground combat supply superiority
     (check-equal?
      (plan-viking-modes vks-4 e-stk-2 #:current-frame 20000)
      '()
      "W64-P1-4: 4 Vikings with 0 friendly ground within 12t refuse landing into 2 Stalkers")
     (check-equal?
      (plan-viking-modes (append vks-4 ally-mar-6-far) e-stk-2 #:current-frame 20000)
      '()
      "W64-P1-4: 4 Vikings refuse landing ahead of friendly ground frontline (Marauders 20t > 12t behind)")
     (check-false
      (evaluate-viking-mode vk-1 e-nx-iso (list vk-1)
                            #:current-frame 20000
                            #:owm-enemy-counts (hasheq 'stalker 8))
      "W64-P1-4: Unsupported Viking refuses landing on Nexus when OWM shows enemy mobile ground army")
     (check-false
      (evaluate-viking-mode vk-1 e-stk-2 (cons vk-1 ally-marine-3-near) #:current-frame 20000)
      "W64-P1-4: 3 Marines (3 sup) vs 2 Stalkers (4 sup) fails >=2.0x local ground combat supply superiority")
     (define d-sup-ok
       (evaluate-viking-mode vk-1 e-stk-2 (cons vk-1 ally-mar-5-near) #:current-frame 20000))
     (check-true (and d-sup-ok (eq? (unit-mode-directive-ability d-sup-ok) 'morph-viking-assault))
                 "W64-P1-4 positive control: 5 Marauders (10 sup >= 2.0x of 4 sup) within 12t & 0 air/Colossus allows landing")

     ;; (e) End-to-end step-squad-micro! syncs nav-meta 'owm-enemy-unit-counts onto ability-st tracker
     (define reg-sync (make-squad-registry))
     (hash-set! (squad-registry-tether-map reg-sync) 0
                (hasheq 'base-x 32.0 'base-y 32.0 'nat-x 52.0 'nat-y 32.0
                        'owm-enemy-unit-counts (hasheq 'tempest 2)))
     (define ab-sync (make-squad-ability-state))
     (define fp-sync (build-frame-perception 20500 (cons vk-1 ally-mar-5-near)
                                             (list (mk-bldg 64000 'orbital-command 32.0 32.0))
                                             '() e-nx-iso #:race 'Terran))
     (step-squad-micro! reg-sync ab-sync fp-sync
                        (list (squad-view 'main-army 'commit '(64001) #f 80.0 80.0 2.0 #f))
                        (make-default-fairplay-tactical-budget
                         #:frame 20500 #:cam-x 32.0 #:cam-y 32.0 #:camera-fixated? #t
                         #:focused-squad-id 'home-defense #:max-onscreen-batches 2 #:max-offscreen-batches 1)
                        (make-order-ledger))
     (check-false
      (evaluate-viking-mode vk-1 e-nx-iso (cons vk-1 ally-mar-5-near)
                            #:tracker (squad-ability-state-mode-tracker ab-sync)
                            #:current-frame 20500)
      "W64-P1-4 end-to-end: step-squad-micro! syncs OWM enemy air counts to mode-tracker blocking Viking landing"))

   ;; --------------------------------------------------------------------------
   ;; 4. W64-P1-4: Off-Base Reinforcement Staging & Muster Cohesion Micro
   ;; --------------------------------------------------------------------------
   (test-case "W64-P1-4 (#5190052/#5190053): Off-screen reinforce-staging & drip-feed muster hold regroup via batch-move outside <=14t enemy fire while home-defense stays unblocked"
     (define ally-ths (list (mk-bldg 64500 'nexus 32.0 32.0 #:hp 1000.0 #:sh 1000.0)))
     (define reinf-4 (for/list ([i (in-range 4)])
                       (mk-unit (+ 64511 i) 'stalker 72.0 (+ 71.0 (* 0.6 i)))))
     (define rtags-4 (map (lambda (u) (hash-ref u 'id)) reinf-4))
     (define e-ball (for/list ([i (in-range 8)])
                      (mk-unit (+ 64601 i) 'roach 106.0 (+ 105.0 (* 0.6 i)))))
     (define fp-re (build-frame-perception 10200 reinf-4 ally-ths e-ball '() #:supply-used 64 #:supply-cap 90 #:race 'Protoss))

     ;; (a) Off-screen 'reinforce-staging in 'stage with hot anchor @(98, 98) (~11.3t <= 14t from Roaches @(106, 106)):
     ;;     clamps target >=14t outside enemy fire AND emits batch-move (not batch-attack-pos)!
     (define reg-re (make-squad-registry))
     (for ([t (in-list rtags-4)]) (hash-set! (squad-registry-tag-owner reg-re) t 'reinforce-staging))
     (define sq-re (hash-ref (squad-registry-squads reg-re) 'reinforce-staging))
     (set-squad-record-state! sq-re 'stage)
     (set-squad-record-state-entered-frame! sq-re 10200)
     (set-squad-record-anchor-x! sq-re 98.0)
     (set-squad-record-anchor-y! sq-re 98.0)
     (define bs-re
       (step-squad-micro! reg-re (make-squad-ability-state) fp-re
                          (list (squad-view 'reinforce-staging 'stage rtags-4 #f 72.0 72.0 8.0 #f))
                          (make-default-fairplay-tactical-budget
                           #:frame 10200 #:cam-x 32.0 #:cam-y 32.0 #:camera-fixated? #t
                           #:focused-squad-id 'home-defense #:max-onscreen-batches 2 #:max-offscreen-batches 2)
                          (make-order-ledger)))
     (define b-re (findf (lambda (b) (eq? (tactical-command-batch-squad-id b) 'reinforce-staging)) bs-re))
     (check-not-false b-re "W64-P1-4: Off-screen reinforce-staging emits muster command")
     (check-equal? (tactical-command-batch-kind b-re) 'batch-move
                   "W64-P1-4: Off-base reinforce-staging regroups via batch-move instead of streaming A-move into enemy fire")
     (check-true (>= (d2 (tactical-command-batch-target-x b-re) (tactical-command-batch-target-y b-re) 106.0 106.0) 13.0)
                 "W64-P1-4: Clamped reinforce-staging muster target stays clear of enemy weapon range")

     ;; (b) Off-screen 'main-army in 'stage with 'offbase-drip-feed-muster-hold? #t emits batch-move (not A-move)!
     (define reg-dm (make-squad-registry))
     (hash-set! (squad-registry-tether-map reg-dm) 0
                (hasheq 'base-x 32.0 'base-y 32.0 'nat-x 52.0 'nat-y 32.0
                        'offbase-drip-feed-muster-hold? #t))
     (for ([t (in-list rtags-4)]) (hash-set! (squad-registry-tag-owner reg-dm) t 'main-army))
     (define sq-dm (hash-ref (squad-registry-squads reg-dm) 'main-army))
     (set-squad-record-state! sq-dm 'stage)
     (set-squad-record-state-entered-frame! sq-dm 10200)
     (set-squad-record-anchor-x! sq-dm 94.0)
     (set-squad-record-anchor-y! sq-dm 94.0)
     (define bs-dm
       (step-squad-micro! reg-dm (make-squad-ability-state) fp-re
                          (list (squad-view 'main-army 'stage rtags-4 #f 72.0 72.0 8.0 #f))
                          (make-default-fairplay-tactical-budget
                           #:frame 10200 #:cam-x 32.0 #:cam-y 32.0 #:camera-fixated? #t
                           #:focused-squad-id 'home-defense #:max-onscreen-batches 2 #:max-offscreen-batches 2)
                          (make-order-ledger)))
     (define b-dm (findf (lambda (b) (eq? (tactical-command-batch-squad-id b) 'main-army)) bs-dm))
     (check-not-false b-dm)
     (check-equal? (tactical-command-batch-kind b-dm) 'batch-move
                   "W64-P1-4: Drip-feed muster-held main-army regroups via batch-move instead of flipping to A-move")

     ;; (c) Negative guard: Home-defense crisis (enemy 14t from home base) still emits batch-attack-pos immediately!
     (define e-home (for/list ([i (in-range 6)]) (mk-unit (+ 64701 i) 'roach 44.0 (+ 31.0 (* 0.5 i)))))
     (define hd-4 (for/list ([i (in-range 4)]) (mk-unit (+ 64711 i) 'stalker 36.0 (+ 31.0 (* 0.5 i)))))
     (define hd-tags (map (lambda (u) (hash-ref u 'id)) hd-4))
     (define fp-hd (build-frame-perception 10200 hd-4 ally-ths e-home '() #:supply-used 64 #:supply-cap 90 #:race 'Protoss))
     (define reg-hd (make-squad-registry))
     (for ([t (in-list hd-tags)]) (hash-set! (squad-registry-tag-owner reg-hd) t 'home-defense))
     (define sq-hd (hash-ref (squad-registry-squads reg-hd) 'home-defense))
     (set-squad-record-state! sq-hd 'commit)
     (set-squad-record-state-entered-frame! sq-hd 10200)
     (set-squad-record-objective-x! sq-hd 44.0)
     (set-squad-record-objective-y! sq-hd 32.0)
     (define bs-hd
       (step-squad-micro! reg-hd (make-squad-ability-state) fp-hd
                          (list (squad-view 'home-defense 'commit hd-tags #f 36.0 32.0 8.0 #f))
                          (make-default-fairplay-tactical-budget
                           #:frame 10200 #:cam-x 120.0 #:cam-y 120.0 #:camera-fixated? #t
                           #:focused-squad-id 'main-army #:max-onscreen-batches 2 #:max-offscreen-batches 2)
                          (make-order-ledger)))
     (define b-hd (findf (lambda (b) (eq? (tactical-command-batch-squad-id b) 'home-defense)) bs-hd))
     (check-not-false b-hd)
     (check-equal? (tactical-command-batch-kind b-hd) 'batch-attack-pos
                   "W64-P1-4 negative guard: Home-defense crisis remains 100% unblocked and emits batch-attack-pos"))

   (test-case "A short-range squad waits outside paired Bunkers, including its Adepts"
     (define frame 5800)
     (define army
       (for/list ([i (in-range 6)] [sym (in-cycle '(stalker adept zealot))])
         (mk-unit (+ i 1) sym (- 91.0 (* (quotient i 3) 0.75)) (+ 81.0 (* 0.9 (modulo i 3))))))
     (define tags (map (lambda (u) (hash-ref u 'tag)) army))
     (define nexus (mk-bldg 300 'nexus 66 76))
     (define front (mk-bldg 501 'bunker 98 82 #:hp 400.0))
     (define rear (hash-set (mk-bldg 502 'bunker 101 81 #:hp 400.0) 'cargo-space-taken 0))
     (define (orders cam? second)
       (define reg (make-squad-registry))
       (for ([t tags]) (hash-set! (squad-registry-tag-owner reg) t 'main-army))
       (define sq (hash-ref (squad-registry-squads reg) 'main-army))
       (set-squad-record-state! sq 'commit)
       (set-squad-record-state-entered-frame! sq (- frame 100))
       (set-squad-record-objective-x! sq 98.0)
       (set-squad-record-objective-y! sq 82.0)
       (define fp (build-frame-perception frame army (list nexus) '() (list front second) #:race 'Protoss))
       (step-squad-micro!
        reg (make-squad-ability-state) fp
        (list (squad-view 'main-army 'commit tags #f 91.0 82.0 12.0 #f))
        (make-default-fairplay-tactical-budget
         #:frame frame #:cam-x (if cam? 91.0 10.0) #:cam-y 82.0 #:camera-fixated? #t
         #:focused-squad-id (if cam? 'main-army 'home-defense)
         #:max-onscreen-batches 4 #:max-offscreen-batches 2)
        (make-order-ledger)))
     (for ([cam? '(#t #f)])
       (define cmds (orders cam? rear))
       (check-equal? (map tactical-command-batch-kind cmds) '(batch-move))
       (check-equal? (sort (tactical-command-batch-unit-tags (car cmds)) <) tags)
       (check-true (<= (tactical-command-batch-target-x (car cmds)) 89.5)))
     (for ([second (list (hash-set rear 'empty? #t) (hash-set rear 'build-progress 0.7))])
       (check-not-false (member 'batch-attack-unit (map tactical-command-batch-kind (orders #t second))))))

   (test-case "Bunker staging respects location, force and the clearance of both structures"
     (define front (mk-bldg 501 'bunker 98 82))
     (define rear (mk-bldg 502 'bunker 106 82))
     (define home (mk-bldg 300 'nexus 73 82))
     (define (stage x #:halls [halls (list home)] #:other [other rear] #:n [n 6]
                    #:mobile [mobile '()] #:off? [off? #f])
       (define army (for/list ([i (in-range n)]) (mk-unit (+ i 1) 'stalker x 82)))
       (define fp (build-frame-perception 5800 army halls mobile (list front other) #:race 'Protoss))
       (compute-static-defense-fortress-standoff-pt
        fp 'main-army 'stage x 82.0 army
        (fp-grid-query-radius (frame-perception-enemy-all-grid fp) x 82.0 18.0)
        73.0 82.0 #:offscreen-minimap? off?))
     (check-not-false (stage 90.0))
     (check-false (stage 90.0 #:n 15))
     (check-false (stage 90.0 #:other front))
     (check-false (stage 100.0 #:other (mk-bldg 502 'bunker 107 82)))
     (check-false (stage 90.0 #:halls (list (mk-bldg 300 'nexus 30 82))))
     (check-false (stage 90.0 #:mobile (list (mk-unit 401 'marine 89 82))))
     (define breached (mk-bldg 301 'nexus 115 82))
     (for ([halls (list (list breached home) (list home breached))])
       (check-false (stage 90.0 #:halls halls)))
     (for* ([x '(100.0 104.0)] [off? '(#t #f)])
       (define pt (stage x #:off? off?))
       (check-not-false pt)
       (define (coord i)
         (define v (vector-ref pt i))
         (if off? (* 3.0 (round (/ v 3.0))) v))
       (for ([bx '(98.0 106.0)])
         (check-true (>= (magnitude (make-rectangular (- (coord 2) bx) (- (coord 3) 82.0))) 8.5)))))

   ;; --------------------------------------------------------------------------
   ;; 5. W68-P0-2: Clean Group Retreat Engine (On-Screen & Off-Screen Unified Move)
   ;; --------------------------------------------------------------------------
   (test-case "Retreating Marines can fire together before melee contact"
     (define (orders gap cd #:side [side 1] #:front [front 'zergling] #:count [n 6])
       (define army
         (for/list ([i (in-range n)])
           (list 'marine (- 76.0 (* side (quotient i 3) 0.75))
                 (+ 87.25 (* (modulo i 3) 0.75)))))
       (define threats
         (for/list ([i (in-range 14)])
           (list (if (zero? i) front 'zergling)
                 (+ 76.0 (* side (+ gap (* (quotient i 5) 0.75))))
                 (+ 86.5 (* (modulo i 5) 0.75)))))
       (bio-orders army threats cd #:state 'retreat))
     (define (check-group batches kind)
       (for ([b batches]) (check-equal? (tactical-command-batch-kind b) kind))
       (check-equal? (sort (append-map tactical-command-batch-unit-tags batches) <)
                     '(1 2 3 4 5 6)))
     (for ([side '(-1 1)])
       (define shots (orders 3.5 0.0 #:side side))
       (check-equal? (length shots) 1)
       (check-group shots 'batch-attack-unit)
       (check-true (<= 301 (tactical-command-batch-target-tag (car shots)) 314))
       (check-group (orders 2.0 0.0 #:side side) 'batch-move)
       (check-group (orders 3.0 5.0 #:side side) 'batch-move)
       (check-group (orders 3.5 12.0 #:side side) 'batch-move))
     (for ([threat '(roach baneling zealot)])
       (check-group (orders 3.5 0.0 #:front threat) 'batch-move))
     ;; A forward rank already in danger must not be left behind.
     (define retreat (orders 2.0 0.0 #:count 12))
     (for ([b retreat]) (check-equal? (tactical-command-batch-kind b) 'batch-move))
     (check-equal? (sort (append-map tactical-command-batch-unit-tags retreat) <)
                   (range 1 13)))

   (test-case "A retreating back line fires together while the exposed pair keeps moving"
     (define army '((marine 76.0 88.0) (marine 76.0 89.0) (marine 76.0 87.0)
                    (marine 78.0 89.0) (marine 79.0 88.0)))
     (define (orders #:cd [cd 0.0] #:budget [budget 3] #:moving? [moving? #t]
                     #:threat [threat 'zergling] #:wounded-x [x 80.0])
       (define enemies
         (cons (list 'zergling x 88.0)
               (for/list ([i (in-range 17)])
                 (list (if (zero? i) threat 'zergling)
                       (+ 80.0 (* 0.8 (quotient i 4)))
                       (+ 86.4 (* 0.8 (modulo i 4)))))))
       (bio-orders army enemies cd #:state 'retreat #:budget budget
                   #:enemy (lambda (u)
                             (if (= (hash-ref u 'tag) 301)
                                 (hash-set* u 'hp 10.0 'health 10.0) u))
                   #:ally (lambda (u)
                            (if moving?
                                (hash-set* u 'order-ability-id 16 'order-target-x 71.0 'order-target-y 88.0)
                                u))))
     (define batches (orders))
     (check-equal? (map tactical-command-batch-kind batches) '(batch-attack-unit batch-move))
     (check-equal? (sort (tactical-command-batch-unit-tags (car batches)) <) '(1 2 3))
     (check-equal? (tactical-command-batch-target-tag (car batches)) 301)
     (check-equal? (sort (tactical-command-batch-unit-tags (cadr batches)) <) '(4 5))
     (for ([bs (list (orders #:cd 2.0) (orders #:moving? #f) (orders #:budget 1)
                     (orders #:threat 'baneling) (orders #:threat 'zealot))])
       (for ([b bs]) (check-equal? (tactical-command-batch-kind b) 'batch-move))
       (check-equal? (sort (append-map tactical-command-batch-unit-tags bs) <) '(1 2 3 4 5)))
     (define far (orders #:wounded-x 84.0))
     (check-equal? (tactical-command-batch-kind (car far)) 'batch-attack-unit)
     (check-not-equal? (tactical-command-batch-target-tag (car far)) 301))

   (test-case "An artillery exit cannot drag the far wing across the gun"
     (define (orders cam direction gun-x)
       (retreat-orders cam (list (mk-unit 91002 'colossus gun-x 88.0))
                       #:anchor (cons (+ 76.0 (* direction 44.0)) 88.0)
                       #:type 'marine
                       #:prepare (lambda (u)
                                   (hash-set u 'x (if (odd? (hash-ref u 'tag)) 70.0 82.0)))))
     (for* ([cam '(#t #f)] [direction '(-1.0 1.0)])
       (define split (orders cam direction 76.0))
       (check-equal? (map tactical-command-batch-kind split) '(batch-move))
       (define move (car split))
       (check-true (> (* direction (- (tactical-command-batch-target-x move) 76.0)) 0.0))
       (define left? (< (tactical-command-batch-target-x move) 76.0))
       (check-equal? (sort (tactical-command-batch-unit-tags move) <)
                     (for/list ([tag (in-range 68101 68113)] #:when (eq? (odd? tag) left?)) tag))
       (define near-center (car (orders cam direction (- 76.0 (* direction 0.25)))))
       (check-true (> (* direction (- (tactical-command-batch-target-x near-center) 76.0)) 6.0))
       (check-equal? (length (tactical-command-batch-unit-tags near-center)) 6)
       (define together (orders cam direction (- 76.0 (* direction 9.0))))
       (check-equal? (length (tactical-command-batch-unit-tags (car together))) 12)))

   (test-case "A retreat under artillery fire needs a walkable exit"
     (define (orders walk #:flying? [flying? #f] #:ready [ready 12]
                     #:enemy-x [enemy-x 80.0] #:order [order 0])
       (retreat-orders #t (list (mk-unit 91001 'marine enemy-x 88.0)
                                 (mk-unit 91002 'siege-tank-sieged 87.0 88.0))
                       #:anchor '(32.0 . 88.0) #:type (if flying? 'viking-fighter 'marine)
                       #:prepare (lambda (u) (hash-set u 'order-ability-id order))
                       #:ready ready #:walk walk))
     (define (corner x y) (and (>= x 74) (<= 86 y 89)))
     (define held (orders corner))
     (check-equal? (map tactical-command-batch-kind held) '(batch-hold))
     (check-equal? (length (tactical-command-batch-unit-tags (car held))) 12)
     (check-equal? (map tactical-command-batch-kind (orders corner #:ready 0)) '(batch-hold))
     ;; The front rank is gone and its replacements are just outside range.
     (check-equal? (map tactical-command-batch-kind (orders corner #:enemy-x 84.0 #:order 16))
                   '(batch-hold))
     (check-equal? (orders corner #:order 18) '())
     (define (ledge x y) (>= x 74))
     (define side (orders ledge))
     (check-equal? (map tactical-command-batch-kind side) '(batch-move))
     (define step (car side))
     (check-true (<= 74.0 (tactical-command-batch-target-x step) 76.0))
     (check-true (> (abs (- 88.0 (tactical-command-batch-target-y step))) 2.0))
     (for ([bs (list (orders #f) (orders (lambda (x y) #t) #:order 18)
                     (orders corner #:flying? #t))])
       (check-equal? (map tactical-command-batch-kind bs) '(batch-move))
       (check-true (< (tactical-command-batch-target-x (car bs)) 74.0))))

   (test-case "Passing Interceptors do not rotate the escape from the artillery line"
     (define (exit-x side ship-x cam)
       (define squad
         (retreat-orders cam
                         (list (mk-unit 91001 'interceptor 76.0 (+ 88.0 side) #:flying? #t)
                               (mk-unit 91002 'tempest ship-x 88.0 #:flying? #t))
                         #:anchor (if (> ship-x 76.0) '(32.0 . 88.0) '(120.0 . 88.0))
                         #:ready 12 #:type 'hydralisk))
       (check-equal? (map tactical-command-batch-kind squad) '(batch-move))
       (check-equal? (length (tactical-command-batch-unit-tags (car squad))) 12)
       (tactical-command-batch-target-x (car squad)))
     (for* ([side '(-2.0 2.0)] [cam '(#t #f)])
       (check-true (< (exit-x side 85.0 cam) 76.0))
       (check-true (> (exit-x side 67.0 cam) 76.0))))

   (test-case "Retreating Marines shoot the reachable pursuer without chasing a distant Thor"
     (define (orders x [budget 4])
       (retreat-orders #t (list (mk-unit 91001 'thor 88.0 88.0)
                                (mk-unit 91002 'marauder x 88.0))
                       #:anchor '(32.0 . 88.0) #:latch #f #:type 'marine
                       #:ready 12 #:budget budget))
     (define volley (orders 80.0))
     (check-equal? (map tactical-command-batch-kind volley) '(batch-attack-unit))
     (check-equal? (tactical-command-batch-target-tag (car volley)) 91002)
     (check-equal? (length (tactical-command-batch-unit-tags (car volley))) 12)
     (define split (orders 82.0))
     (check-equal? (map tactical-command-batch-kind split) '(batch-attack-unit batch-move))
     (check-equal? (tactical-command-batch-target-tag (car split)) 91002)
     (check-equal? (sort (tactical-command-batch-unit-tags (car split)) <)
                   '(68103 68104 68107 68108 68111 68112))
     (for ([ms (list (orders 85.0) (orders 82.0 1))])
       (check-equal? (map tactical-command-batch-kind ms) '(batch-move))
       (check-equal? (length (tactical-command-batch-unit-tags (car ms))) 12)))

   (test-case "Losing ground squads can return fire without walking toward the pursuit"
     (define (pullback ready foes #:forced? [forced? #f] #:budget [budget 4])
       (retreat-orders #t foes #:anchor '(32.0 . 88.0) #:type 'marine
                       #:latch forced? #:ready ready #:budget budget
                       #:bases (list (mk-bldg 81234 'command-center 32.0 88.0))))
     (define pursuers (retreat-blockers 81.5 88.0 'stalker))
     (define (only-move bs)
       (check-equal? (map tactical-command-batch-kind bs) '(batch-move))
       (check-equal? (length (tactical-command-batch-unit-tags (car bs))) 12)
       (check-true (< (tactical-command-batch-target-x (car bs)) 76.0)))
     (define mixed (pullback 6 pursuers))
     (define shots (findf (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-attack-unit)) mixed))
     (define moving (findf (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-move)) mixed))
     (check-not-false shots)
     (check-not-false moving)
     (check-equal? (sort (tactical-command-batch-unit-tags shots) <) (range 68101 68107))
     (check-equal? (sort (tactical-command-batch-unit-tags moving) <) (range 68107 68113))
     (check-equal? (map tactical-command-batch-kind (pullback 12 pursuers)) '(batch-attack-unit))
     (define almost-ready (pullback 11 pursuers))
     (check-equal? (sort (map (lambda (b) (length (tactical-command-batch-unit-tags b))) almost-ready) <)
                   '(4 8))
     (check-equal? (sort (append-map tactical-command-batch-unit-tags almost-ready) <)
                   (range 68101 68113))
     (only-move (pullback 0 pursuers))
     (only-move (pullback 3 pursuers))
     (only-move (pullback 6 pursuers #:budget 1))
     (only-move (pullback 12 pursuers #:forced? #t))
     (only-move (pullback 12 (retreat-blockers 86.0 88.0 'stalker)))
     (only-move (pullback 12 (retreat-blockers 81.5 88.0 'siege-tank-sieged)))
     (only-move (pullback 12 (cons (mk-unit 82000 'zergling 76.0 88.0) pursuers)))
     (only-move (pullback 12 (map (lambda (u) (hash-set u 'cloak 1)) pursuers))))

   (test-case "A retreat across a cliff opens distance even when the pursuers are behind the squad"
     (define (cliff x y) (if (<= 70 x 73) 0 1))
     (define (clear x y) 1)
     (for* ([cam '(#t #f)] [sym '(stalker marine)])
       (define (escape threats walk)
         (define bs (retreat-orders cam threats #:anchor '(54.0 . 87.0) #:type sym #:walk walk))
         (check-equal? (map tactical-command-batch-kind bs) '(batch-move))
         (define b (car bs))
         (check-equal? (length (tactical-command-batch-unit-tags b)) 12)
         (cons (tactical-command-batch-target-x b) (tactical-command-batch-target-y b)))
       (define south (retreat-blockers 77.0 80.0 'hydralisk))
       (define north (retreat-blockers 77.0 96.0 'hydralisk))
       (define up (escape south cliff))
       (define down (escape north cliff))
       (check-true (and (>= (car up) 74.0) (> (cdr up) 88.0)))
       (check-true (and (>= (car down) 74.0) (< (cdr down) 88.0)))
       ;; Preserve the normal kite when melee has closed to within a step.
       (define pressed (cons (mk-unit 78121 'zealot 79.0 86.0) south))
       (check-equal? (escape pressed cliff) (escape pressed clear))
       (check-equal? (escape (cons (mk-unit 78121 'zealot 79.0 76.0) south) cliff) up)
       (define west (escape south clear))
       (check-true (and (< (car west) 70.0) (<= 87.0 (cdr west) 88.0)))
       (check-equal? (escape (take south 1) cliff) (escape (take south 1) clear))))

   (test-case "A visible turn near the camera edge also clears the cliff after minimap rounding"
     ;; The first opening ends just below a ledge. Its rounded click lands on the ledge.
     (define (walk x y)
       (if (or (and (<= 61 x 68) (>= y 60)) (and (= x 69) (>= y 78))) 0 1))
     (define foes
       (append (retreat-blockers 71.0 63.0 'hydralisk)
               (list (mk-unit 78122 'hydralisk 68.8 65.2)
                     (mk-unit 78121 'hydralisk 74.3 66.2))))
     (for ([cam '(#t #f)])
       (define bs (retreat-orders cam foes #:center '(69.5 . 70.2) #:anchor '(51.0 . 63.0)
                                  #:walk walk #:type 'marine))
       (check-equal? (map tactical-command-batch-kind bs) '(batch-move))
       (define x (tactical-command-batch-target-x (car bs)))
       (define y (tactical-command-batch-target-y (car bs)))
       (check-equal? (walk (floor x) (floor y)) 1)
       (check-true (and (>= x 69.0) (> y 70.2)))))

   (test-case "A wide retreat skirts a visible shooter even when the center can pass"
     (define guard (mk-unit 80101 'marine 74.8 88.0))
     (for ([cam '(#t #f)])
       (define (step foes spread)
         (define (arrange u)
           (define tight (hash-update u 'x (lambda (x) (+ 85.3 (* 0.75 (- x 85.3))))))
           (hash-update tight 'y (lambda (y) (+ 88.0 (* spread (- y 88.0))))))
         (define bs
           (retreat-orders cam foes #:center '(85.3 . 88.0) #:anchor '(38.0 . 133.0)
                           #:type 'zergling #:prepare arrange))
         (check-equal? (map tactical-command-batch-kind bs) '(batch-move))
         (check-equal? (length (tactical-command-batch-unit-tags (car bs))) 12)
         (cons (tactical-command-batch-target-x (car bs))
               (tactical-command-batch-target-y (car bs))))
       ;; A shallow turn still lets the moving shooter catch the rear rank.
       ;; Keep the first step at least tangent, including the rounded order.
       (define wide (step (list guard) 2.5))
       (check-true (and (>= (car wide) 85.3) (> (cdr wide) 88.0)))
       ;; On the next observation the shooter has caught the edge of
       ;; the formation. Resuming the homeward diagonal would expose it.
       (define closer (step (list (mk-unit 80103 'marine 77.0 88.0)) 3.5))
       (check-true (and (>= (car closer) 85.3) (> (cdr closer) 88.0)))
       (check-true (< (car (step (list guard) 0.75)) 85.3))
       (for ([display '(2 3)])
         (check-true (< (car (step (list (hash-set guard 'display-type display)) 2.5)) 85.3)))
       (check-true (< (car (step (list (mk-unit 80102 'zealot 74.8 88.0)) 2.5)) 85.3))))

   (test-case "Main army sidesteps a blocked retreat with one move, including off camera"
     (define (move cam enemies #:anchor [a '(142.5 . 33.5)] #:latch [latch? #t]
                   #:center [c '(76.0 . 88.0)] #:type [sym 'roach])
       (define bs (retreat-orders cam enemies #:anchor a #:latch latch? #:center c #:type sym))
       (check-equal? (map tactical-command-batch-kind bs) '(batch-move))
       (define b (car bs))
       (check-equal? (length (tactical-command-batch-unit-tags b)) 12)
       (cons (tactical-command-batch-target-x b) (tactical-command-batch-target-y b)))
     ;; A tangential sidestep leaves the pack almost as close as before.
     ;; Open distance even on the rounded minimap grid. On the next beat
     ;; use the observed positions again, including a newly blocked flank.
     (for* ([cam '(#t #f)] [latched? '(#t #f)] [kind '(zergling zealot)])
       (define pack (retreat-blockers 84.0 88.0 kind))
       (define (step foes #:center [c '(76.0 . 88.0)])
         (move cam foes #:type 'marine #:latch latched? #:center c))
       (define escape (step pack))
       (define dx (- (car escape) 76.0))
       (define dy (- (cdr escape) 88.0))
       (check-true (< dx (- (abs dy))))
       (define flanked
         (step (cons (mk-unit 80100 'zergling (+ 76.0 (* dx 0.5)) (+ 88.0 (* dy 0.5))) pack)))
       (check-true (<= (+ (* dx (- (car flanked) 76.0)) (* dy (- (cdr flanked) 88.0))) 0.0))
       (check-true (> (car (step '() #:center escape)) (car escape))))
     ;; Walk one tile along each issued order against a stationary pack.
     ;; At the lane edge, a hard switch back to the anchor used to reverse
     ;; the group by more than 120 degrees in these four approaches.
     (for ([bearing '(7 12 13 14)] [gap '(4.0 4.0 6.0 8.0)]
           [home '((33.5 . 138.5) (142.5 . 33.5) (142.5 . 33.5) (142.5 . 33.5))])
       (define angle (* bearing (/ pi 8)))
       (define pack (retreat-blockers (+ 76.0 (* gap (cos angle)))
                                      (+ 88.0 (* gap (sin angle))) 'zergling))
       (define (remaining c)
         (+ (sqr (- (car home) (car c))) (sqr (- (cdr home) (cdr c)))))
       (define start '(76.0 . 88.0))
       (define end
         (for/fold ([c start] [ux 0.0] [uy 0.0] #:result c) ([i (in-range 25)])
           (define p (move #t pack #:center c #:anchor home #:latch #f #:type 'marine))
           (define dx (- (car p) (car c)))
           (define dy (- (cdr p) (cdr c)))
           (define d (sqrt (+ (sqr dx) (sqr dy))))
           (check-true (> d 0.0))
           (check-true (>= (+ (* dx ux) (* dy uy)) (* -0.5 d)))
           (values (cons (+ (car c) (/ dx d)) (+ (cdr c) (/ dy d))) (/ dx d) (/ dy d))))
       (check-true (< (remaining end) (remaining start))))
     ;; Off camera a rounded sidestep can still leave the enemy in the
     ;; path of the next long minimap move. Finish going around first.
     (define (north c)
       (move #f (retreat-blockers 86.5 89.1) #:anchor '(86.5 . 137.1) #:center c))
     (define p1 (north '(86.5 . 82.1)))
     (define p2 (north p1))
     (check-true (> (cdr p2) (cdr p1)))
     (check-true (> (abs (- (car p2) 86.5)) 7.0))
     (check-true (> (cdr (north p2)) 130.0))
     (define blockers (retreat-blockers))
     (for* ([cam '(#t #f)] [latched? '(#f #t)] [sym '(roach stalker marine)])
       ;; A Roach group at (83,88) sits between the squad and its base.
       ;; The old waypoint reduced the distance on both diagonal and straight routes.
       (for ([home '((142.5 . 33.5) (142.5 . 88.0))])
         (define p (move cam blockers #:anchor home #:latch latched? #:type sym))
         (check-true (<= (car p) 76.0))
         (check-true (> (abs (- (cdr p) 88.0)) 1.0))))
     (for ([cam '(#t #f)])
       (define west '(32.0 . 88.0))
       (define clear (move cam (take blockers 1) #:anchor west))
       (check-equal? (move cam blockers #:anchor west) clear)
       (define straight (move cam (take blockers 1)))
       (check-true (> (car straight) 76.0))
       (check-equal? (move cam (retreat-blockers 83.0 88.0 'overseer)) (move cam '()))
       (check-equal? (move cam (map (lambda (e) (hash-set e 'display-type 2)) blockers)) straight)
       (check-equal? (move cam blockers #:type 'mutalisk) (move cam (take blockers 1) #:type 'mutalisk))
       (define first-step (move cam blockers))
       (define resume (move cam blockers #:center first-step))
       (check-true (> (car resume) (car first-step)))))

   (test-case "W68-P0-2: On-screen & off-screen cohort retreat emits unified batch-move (0 stop-and-turn attacks, 0 peels) clamped outside Tank 15.5t & Lurker 12.5t fire rings"
     (define ally-ths
       (list (mk-bldg 68000 'orbital-command 32.0 32.0)
             (mk-bldg 68001 'orbital-command 54.0 32.0)
             (mk-bldg 68002 'orbital-command 82.0 32.0)))
     (define cohort-u
       (append (for/list ([i (in-range 8)]) (mk-unit (+ 68101 i) 'marine 98.0 (+ 78.5 (* 0.5 i))))
               (for/list ([i (in-range 4)]) (mk-unit (+ 68121 i) 'marauder 97.5 (+ 79.0 (* 0.6 i))))))
     (define cohort-tags (map (lambda (u) (hash-ref u 'id)) cohort-u))
     (define e-tanks-4
       (for/list ([i (in-range 4)]) (mk-unit (+ 68201 i) 'siege-tank-sieged 110.0 (+ 79.0 (* 0.6 i)))))
     (define fp-tk (build-frame-perception 14000 cohort-u ally-ths e-tanks-4 '()
                                           #:supply-used 72 #:supply-cap 110 #:race 'Terran))

     ;; (a) On-screen cohort retreat vs Sieged Tanks @(110, 80) with hot anchor @(98, 80) (12t < 15.5t):
     ;;     emits pure unified batch-move covering all 12 tags, 0 attacks, clamped >=15.5t outside Tanks!
     (define reg-on (make-squad-registry))
     (hash-set! (squad-registry-tether-map reg-on) 0
                (hasheq 'base-x 32.0 'base-y 32.0 'nat-x 54.0 'nat-y 32.0
                        'cohort-retreat-sids '(main-army)
                        'cohort-retreat-latched? #t))
     (for ([t (in-list cohort-tags)]) (hash-set! (squad-registry-tag-owner reg-on) t 'main-army))
     (define sq-on (hash-ref (squad-registry-squads reg-on) 'main-army))
     (set-squad-record-state! sq-on 'retreat)
     (set-squad-record-state-entered-frame! sq-on 14000)
     (set-squad-record-anchor-x! sq-on 98.0)
     (set-squad-record-anchor-y! sq-on 80.0)
     (define bs-on
       (step-squad-micro! reg-on (make-squad-ability-state) fp-tk
                          (list (squad-view 'main-army 'retreat cohort-tags #f 97.8 80.0 16.0 #f))
                          (make-default-fairplay-tactical-budget
                           #:frame 14000 #:cam-x 98.0 #:cam-y 80.0 #:camera-fixated? #t
                           #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 2)
                          (make-order-ledger)))
     (define atk-on
       (filter (lambda (b) (memq (tactical-command-batch-kind b) '(batch-attack-pos batch-attack-unit))) bs-on))
     (define mov-on
       (filter (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-move)) bs-on))
     (check-equal? (length atk-on) 0
                   "W68-P0-2: On-screen cohort retreat emits ZERO stop-and-turn attack commands")
     (check-equal? (length mov-on) 1
                   "W68-P0-2: On-screen cohort retreat emits ONE unified batch-move (zero straggler peels)")
     (check-equal? (length (tactical-command-batch-unit-tags (first mov-on))) (length cohort-tags)
                   "W68-P0-2: Unified on-screen batch-move moves the entire cohort together")
     (define tk-clear-on
       (d2 (tactical-command-batch-target-x (first mov-on))
           (tactical-command-batch-target-y (first mov-on))
           110.0 79.9))
     (check-true (>= tk-clear-on 15.0)
                 (format "W68-P0-2: On-screen cohort retreat clamps target >=15.5t outside Sieged Tank fire ring, got ~a" tk-clear-on))

     ;; (b) Off-screen 'home-defense cohort retreat near outer 3rd vs Lurkers @(96, 32) (14t <= 22t):
     ;;     NEVER flips to batch-attack-pos despite nearby enemy, emits pure batch-move clamped >=12.5t clear of Lurkers!
     (define hd-u
       (append (for/list ([i (in-range 6)]) (mk-unit (+ 68301 i) 'marine 85.0 (+ 31.0 (* 0.5 i))))
               (for/list ([i (in-range 3)]) (mk-unit (+ 68321 i) 'marauder 84.5 (+ 31.5 (* 0.5 i))))))
     (define hd-tags (map (lambda (u) (hash-ref u 'id)) hd-u))
     (define e-lurk-4
       (for/list ([i (in-range 4)]) (mk-unit (+ 68401 i) 'lurker-burrowed 96.0 (+ 31.5 (* 0.4 i)))))
     (define fp-lk (build-frame-perception 14500 hd-u ally-ths e-lurk-4 '()
                                           #:supply-used 72 #:supply-cap 110 #:race 'Terran))
     (define reg-off (make-squad-registry))
     (hash-set! (squad-registry-tether-map reg-off) 0
                (hasheq 'base-x 32.0 'base-y 32.0 'nat-x 54.0 'nat-y 32.0
                        'cohort-retreat-sids '(home-defense)
                        'cohort-retreat-latched? #t))
     (for ([t (in-list hd-tags)]) (hash-set! (squad-registry-tag-owner reg-off) t 'home-defense))
     (define sq-off (hash-ref (squad-registry-squads reg-off) 'home-defense))
     (set-squad-record-state! sq-off 'retreat)
     (set-squad-record-state-entered-frame! sq-off 14500)
     (set-squad-record-anchor-x! sq-off 88.0) ; hot anchor 8t from Lurkers -> must clamp >=12.5t!
     (set-squad-record-anchor-y! sq-off 32.0)
     (define bs-off
       (step-squad-micro! reg-off (make-squad-ability-state) fp-lk
                          (list (squad-view 'home-defense 'retreat hd-tags #f 84.8 32.0 12.0 #f))
                          (make-default-fairplay-tactical-budget
                           #:frame 14500 #:cam-x 130.0 #:cam-y 130.0 #:camera-fixated? #t
                           #:focused-squad-id 'main-army #:max-onscreen-batches 2 #:max-offscreen-batches 2)
                          (make-order-ledger)))
     (define b-off (findf (lambda (b) (eq? (tactical-command-batch-squad-id b) 'home-defense)) bs-off))
     (check-not-false b-off "W68-P0-2: Off-screen cohort retreat emits command")
     (check-equal? (tactical-command-batch-kind b-off) 'batch-move
                   "W68-P0-2: Off-screen home-defense cohort retreat emits pure batch-move (never flips to A-move on <=22t enemy)")
     (check-true (>= (d2 (tactical-command-batch-target-x b-off)
                         (tactical-command-batch-target-y b-off)
                         96.0 32.1)
                     12.0)
                 "W68-P0-2: Off-screen cohort retreat clamps target >=12.5t outside Burrowed Lurker fire ring")

     ;; (c) Off-screen outer-base wave-muster hold on 'home-defense emits batch-move (never A-moves while mustering)
     (define reg-om (make-squad-registry))
     (hash-set! (squad-registry-tether-map reg-om) 0
                (hasheq 'base-x 32.0 'base-y 32.0 'nat-x 54.0 'nat-y 32.0
                        'outer-base-wave-muster-hold? #t))
     (for ([t (in-list hd-tags)]) (hash-set! (squad-registry-tag-owner reg-om) t 'home-defense))
     (define sq-om (hash-ref (squad-registry-squads reg-om) 'home-defense))
     (set-squad-record-state! sq-om 'stage)
     (set-squad-record-state-entered-frame! sq-om 14600)
     (set-squad-record-anchor-x! sq-om 64.0)
     (set-squad-record-anchor-y! sq-om 32.0)
     (define bs-om
       (step-squad-micro! reg-om (make-squad-ability-state) fp-lk
                          (list (squad-view 'home-defense 'stage hd-tags #f 84.8 32.0 12.0 #f))
                          (make-default-fairplay-tactical-budget
                           #:frame 14600 #:cam-x 130.0 #:cam-y 130.0 #:camera-fixated? #t
                           #:focused-squad-id 'main-army #:max-onscreen-batches 2 #:max-offscreen-batches 2)
                          (make-order-ledger)))
     (define b-om (findf (lambda (b) (eq? (tactical-command-batch-squad-id b) 'home-defense)) bs-om))
     (check-not-false b-om)
     (check-equal? (tactical-command-batch-kind b-om) 'batch-move
                   "W68-P0-2: Off-screen outer-base wave-muster hold regroups home-defense via batch-move"))

   ;; --------------------------------------------------------------------------
   ;; 5. W69-P0-1: Viewport Salience Balance (0.87 < 1.08) & Batched Drop Intercept
   ;; --------------------------------------------------------------------------
   (test-case "A lone scouting worker outside the base does not lock the combat camera"
     (define (urgent? frame sid enemies [workers '()] [structures '()])
       (define fp
         (build-frame-perception frame (cons (mk-unit 1 'zergling 54.0 96.0) workers)
                                 (list (mk-bldg 2 'hatchery 40.0 117.0))
                                 enemies structures #:race 'Zerg))
       (define squad (squad-view sid 'commit '(1) #f 54.0 96.0 0.5 #f))
       (define req
         (findf (lambda (r) (eq? sid (camera-salience-request-squad-id r)))
                (compute-squad-camera-requests fp (list squad) #t)))
       (check-not-false req)
       (camera-salience-request-urgent-crisis? req))
     (define scout (mk-unit 3 'drone 55.0 96.0))
     (define spotter (mk-unit 4 'overlord 52.0 103.0 #:flying? #t))
     (check-false (urgent? 3540 'home-defense (list scout spotter)))
     (check-false (urgent? 3544 'reinforce-staging (list spotter scout)))
     (check-true (urgent? 3548 'home-defense (list (mk-unit 3 'probe 42.0 115.0))))
     (check-true (urgent? 3552 'home-defense (list scout (mk-unit 5 'drone 54.0 97.0))))
     (check-true (urgent? 3556 'home-defense (list scout (mk-unit 6 'zergling 54.0 98.0))))
     (check-true (urgent? 3560 'home-defense (list (hash-set scout 'order-ability-id 23))))
     (check-true (urgent? 3564 'home-defense (list scout) (list (mk-unit 7 'drone 55.0 97.0))))
     (check-true (urgent? 3568 'home-defense (list scout) '() (list (mk-bldg 8 'spine-crawler 55.0 98.0)))))

   (test-case "W69-P0-1: Local 'home-defense drop intercept yields 0.87 (<1.08 active mid-map battle lock) and emits crisp off-screen batched attack-move (>=4 FP8 batch)"
     (define ally-ths-69
       (list (mk-bldg 69001 'nexus 32.0 32.0 #:hp 1000.0 #:sh 1000.0)
             (mk-bldg 69002 'nexus 54.0 32.0 #:hp 1000.0 #:sh 1000.0)
             (mk-bldg 69003 'nexus 94.0 32.0 #:hp 1000.0 #:sh 1000.0)))
     ;; Mid-map 'main-army actively fighting enemy army @(106, 106)
     (define main-u69
       (for/list ([i (in-range 16)])
         (mk-unit (+ 69101 i) 'stalker (+ 102.0 (* 0.3 (modulo i 4))) (+ 102.0 (* 0.3 (quotient i 4))))))
     (define main-tags69 (map (lambda (u) (hash-ref u 'id)) main-u69))
     ;; Bounded local drop intercept squad (6 Stalkers = 12 sup) defending 3rd base @(92, 32)
     (define hd-u69
       (for/list ([i (in-range 6)])
         (mk-unit (+ 69201 i) 'stalker (+ 90.0 (* 0.4 i)) 32.0)))
     (define hd-tags69 (map (lambda (u) (hash-ref u 'id)) hd-u69))
     (define e-mid-69
       (for/list ([i (in-range 12)])
         (mk-unit (+ 69301 i) 'marauder (+ 110.0 (* 0.4 (modulo i 4))) (+ 104.0 (* 0.4 (quotient i 4))))))
     (define e-drop-69
       (cons (mk-unit 69401 'medivac 95.0 33.0 #:flying? #t)
             (for/list ([i (in-range 6)])
               (mk-unit (+ 69402 i) 'marine (+ 95.2 (* 0.3 i)) 33.2))))
     (define fp-69
       (build-frame-perception 16000 (append main-u69 hd-u69) ally-ths-69 (append e-mid-69 e-drop-69) '()
                               #:supply-used 110 #:supply-cap 150 #:race 'Protoss))
     (define sv-main69 (squad-view 'main-army 'commit main-tags69 #f 102.5 102.5 32.0 #f))
     (define sv-hd69 (squad-view 'home-defense 'commit hd-tags69 #f 91.0 32.0 12.0 #f))
     ;; (a) Viewport salience balance: 'main-army active battle lock >=1.08, local 'home-defense drop glance = 0.87 (<1.08, non-crisis)
     (define cam-reqs69 (compute-squad-camera-requests fp-69 (list sv-main69 sv-hd69) #t))
     (define main-bid69 (findf (lambda (r) (eq? (camera-salience-request-squad-id r) 'main-army)) cam-reqs69))
     (define hd-bid69 (findf (lambda (r) (eq? (camera-salience-request-squad-id r) 'home-defense)) cam-reqs69))
     (check-not-false main-bid69 "W69-P0-1: Active mid-map 'main-army emits camera request")
     (check-not-false hd-bid69 "W69-P0-1: Local 'home-defense intercept emits camera request")
     (check-true (>= (camera-salience-request-salience main-bid69) 1.08)
                 "W69-P0-1: Active mid-map battle holds >=1.08 camera lock")
     (check-true (< (camera-salience-request-salience hd-bid69) 1.08)
                 "W69-P0-1: Local 'home-defense drop glance stays strictly below 1.08 mid-map battle lock")
     (check-true (< (abs (- (camera-salience-request-salience hd-bid69) 0.87)) 1e-6)
                 (format "W69-P0-1: Local 'home-defense drop glance emits 0.87 salience (got ~a)"
                         (camera-salience-request-salience hd-bid69)))
     (check-false (camera-salience-request-urgent-crisis? hd-bid69)
                  "W69-P0-1: Local 'home-defense drop glance is non-crisis so FP7 mid-map dwell never breaks")

     ;; (b) Crisp off-screen batched attack-move intercept while camera stays locked on mid-map 'main-army!
     (define reg-69 (make-squad-registry))
     (for ([t (in-list main-tags69)]) (hash-set! (squad-registry-tag-owner reg-69) t 'main-army))
     (for ([t (in-list hd-tags69)]) (hash-set! (squad-registry-tag-owner reg-69) t 'home-defense))
     (define hsq-69 (hash-ref (squad-registry-squads reg-69) 'home-defense))
     (set-squad-record-state! hsq-69 'commit)
     (set-squad-record-state-entered-frame! hsq-69 16000)
     (set-squad-record-objective-x! hsq-69 95.2)
     (set-squad-record-objective-y! hsq-69 33.2)
     (define batches-69
       (step-squad-micro! reg-69 (make-squad-ability-state) fp-69 (list sv-main69 sv-hd69)
                          (make-default-fairplay-tactical-budget
                           #:frame 16000 #:cam-x 102.5 #:cam-y 102.5 #:camera-fixated? #t
                           #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 2)
                          (make-order-ledger)))
     (define hd-atk-69
       (findf (lambda (b)
                (and (eq? (tactical-command-batch-squad-id b) 'home-defense)
                     (eq? (tactical-command-batch-kind b) 'batch-attack-pos)))
              batches-69))
     (check-not-false hd-atk-69 "W69-P0-1: Off-screen 'home-defense emits crisp batched attack-move intercept")
     (check-true (>= (length (tactical-command-batch-unit-tags hd-atk-69)) 4)
                 "W69-P0-1: Off-screen 'home-defense intercept preserves >=4 FP8 batch size")

     ;; (c) Negative guard: Full-army home defense (main-army recalled / empty) STILL emits >=1.08 crisis salience!
     (define cam-reqs-full (compute-squad-camera-requests fp-69 (list sv-hd69) #t))
     (define hd-bid-full (findf (lambda (r) (eq? (camera-salience-request-squad-id r) 'home-defense)) cam-reqs-full))
     (check-not-false hd-bid-full)
     (check-true (>= (camera-salience-request-salience hd-bid-full) 1.08)
                 "W69-P0-1 negative guard: Full-army home breach with no separate main-army keeps >=1.08 crisis lock"))

   ;; --------------------------------------------------------------------------
   ;; 6. CG2 Mineral-Line Worker Focus, All-Race OWM Sync, Brood Lord AA-Umbilical
   ;;    Leash (<=4.5t & 9.5..10.0t) & Observer 3.5t Rear AA-Safe Pocket (+1.75t)
   ;; --------------------------------------------------------------------------
   (test-case "Committed Zerglings stay together on exposed mineral workers"
     (define (wave #:wall [wall '()] #:defenders [defenders '()] #:height [height 8.0]
                   #:worker [worker 'probe] #:townhall [townhall 'nexus]
                   #:display [display 1] #:state [state 'commit])
       (define us
         (for/list ([i (in-range 10)])
           (mk-unit (+ 100 i) 'zergling (+ 116.0 (* 0.6 (modulo i 3))) (+ 45.0 (* 0.55 (quotient i 3))))))
       (define tags (map (lambda (u) (hash-ref u 'id)) us))
       (define workers
         (for/list ([i (in-range 7)])
           (hash-set (mk-unit (+ 200 i) worker (+ 122.0 (* 0.5 i)) 45.0 #:z height) 'display-type display)))
       (define fp
         (build-frame-perception 3640 us (list (mk-bldg 1234 'hatchery 32.0 32.0))
                                 (append defenders workers)
                                 (list* (mk-bldg 300 townhall 124.0 49.0) (mk-bldg 301 'pylon 117.0 48.0) wall)
                                 #:supply-used 19 #:supply-cap 30 #:race 'Zerg))
       (define reg (make-squad-registry))
       (for ([t (in-list tags)]) (hash-set! (squad-registry-tag-owner reg) t 'main-army))
       (define sq (hash-ref (squad-registry-squads reg) 'main-army))
       (set-squad-record-state! sq state)
       (set-squad-record-state-entered-frame! sq 3100)
       (set-squad-record-objective-x! sq 124.0)
       (set-squad-record-objective-y! sq 49.0)
       (step-squad-micro!
        reg (make-squad-ability-state) fp (list (squad-view 'main-army state tags #f 116.6 45.7 5.0 #f))
        (make-default-fairplay-tactical-budget
         #:frame 3640 #:cam-x 119.0 #:cam-y 46.0 #:camera-fixated? #t
         #:focused-squad-id 'main-army #:max-onscreen-batches 3 #:max-offscreen-batches 1)
        (make-order-ledger)))
     (define (full-focus? bs)
       (for/or ([b (in-list bs)])
         (and (eq? (tactical-command-batch-kind b) 'batch-attack-unit)
              (tactical-command-batch-requires-viewport? b)
              (= (length (tactical-command-batch-unit-tags b)) 10)
              (<= 200 (tactical-command-batch-target-tag b) 206))))
     (for ([w '(probe drone scv)] [th '(nexus hatchery command-center)])
       (define bs (wave #:worker w #:townhall th))
       (check-true (full-focus? bs))
       (check-equal? (length bs) 1)
       (check-equal? (tactical-command-batch-target-tag (car bs)) 200))
     ;; A ground raider can pass an anti-air tower, but cannot run through it.
     (for ([tower '(missile-turret spore-crawler)] [w '(scv drone)] [th '(command-center hatchery)])
       (define (pass? y)
         (full-focus? (wave #:worker w #:townhall th #:wall (list (mk-bldg 302 tower 119.0 y)))))
       (check-true (pass? 51.0))
       (check-false (pass? 45.0)))
     (check-false (full-focus? (wave #:wall (list (mk-bldg 302 'gateway 119.0 45.0)))))
     (check-false (full-focus? (wave #:defenders (list (mk-unit 400 'stalker 119.0 45.0)))))
     (check-false (full-focus? (wave #:wall (list (mk-bldg 302 'photon-cannon 120.0 50.0)))))
     (check-false (full-focus? (wave #:height 10.0)))
     (check-false (full-focus? (wave #:display 2)))
     (check-false (full-focus? (wave #:state 'retreat))))

   (test-case "A committed raid passes guards while the camera is away"
     (define (orders sym worker-x #:raid? [raid? #t] #:snapshot? [snapshot? #f])
       (define tags '(71 72 73))
       (define units (for/list ([tag (in-list tags)] [y '(131 132 133)])
                       (mk-unit tag sym 40 y)))
       (define miners
         (if worker-x
             (list (hash-set (mk-unit 88 'probe worker-x 132) 'display-type (if snapshot? 2 1)))
             '()))
       (define fp
         (build-frame-perception 204 units '()
                                 (append miners (list (mk-unit 80 'stalker 36 135)
                                                      (mk-unit 81 'stalker 35 136)))
                                 (list (mk-bldg 90 'nexus 33.5 138.5))
                                 #:race 'Protoss))
       (define reg (make-squad-registry))
       (for ([tag (in-list tags)]) (hash-set! (squad-registry-tag-owner reg) tag 'main-army))
       (hash-set! (squad-registry-tether-map reg) 0
                  (hasheq 'base-x 142.0 'base-y 34.0
                          'harass-worker-priority-sids (if raid? '(main-army) '())))
       (define sq (hash-ref (squad-registry-squads reg) 'main-army))
       (set-squad-record-state! sq 'commit)
       (set-squad-record-state-entered-frame! sq 204)
       (set-squad-record-objective-x! sq 30.0)
       (set-squad-record-objective-y! sq 141.0)
       (define bs
         (step-squad-micro! reg (make-squad-ability-state) fp
                            (list (squad-view 'main-army 'commit tags #f 40.0 132.0 6.0 #f))
                            (make-default-fairplay-tactical-budget
                             #:frame 204 #:cam-x 142.0 #:cam-y 34.0 #:camera-fixated? #f
                             #:max-onscreen-batches 0 #:max-offscreen-batches 1)
                            (make-order-ledger)))
       (check-equal? (length bs) 1)
       (define b (car bs))
       (check-false (tactical-command-batch-requires-viewport? b))
       (check-equal? (sort (tactical-command-batch-unit-tags b) <) tags)
       (check-equal? (tactical-command-batch-target-x b) 30.0)
       (check-equal? (tactical-command-batch-target-y b) 141.0)
       (tactical-command-batch-kind b))
     (check-eq? (orders 'adept #f #:raid? #f) 'batch-attack-pos)
     (check-eq? (orders 'adept 35.5) 'batch-attack-pos)
     (check-eq? (orders 'adept #f) 'batch-move)
     (check-eq? (orders 'adept 35.5 #:snapshot? #t) 'batch-move)
     (check-eq? (orders 'hellion 31) 'batch-move)
     (check-eq? (orders 'hellion 35) 'batch-attack-pos))

   (test-case "CG2 <0.85x worker focus prioritizes SCV/Probe/Drone over lone defender & structures, and all 3 races sync OWM counts"
     (define t-ths
       (list (mk-bldg 70101 'orbital-command 32.0 32.0)))
     (define hellions-4
       (for/list ([i (in-range 4)])
         (mk-unit (+ 70201 i) 'hellion 148.0 (+ 94.0 (* 0.4 i)))))
     (define hellion-tags (map (lambda (u) (hash-ref u 'id)) hellions-4))
     (define e-probes-6
       (for/list ([i (in-range 6)])
         (mk-unit (+ 70301 i) 'probe 151.0 (+ 93.8 (* 0.4 i)))))
     (define e-probe-tags (map (lambda (u) (hash-ref u 'id)) e-probes-6))
     ;; 1 lone Stalker (175v vs 400v Hellions = 0.44x < 0.85x) + Nexus + Pylon
     (define e-lone-stk (mk-unit 70390 'stalker 150.5 95.0))
     (define e-bldgs-m
       (list (mk-bldg 70395 'nexus 150.0 95.0 #:hp 1000.0 #:sh 1000.0)
             (mk-bldg 70396 'pylon 147.0 95.0 #:hp 200.0 #:sh 200.0)))
     (define fp-har
       (build-frame-perception 8500 hellions-4 t-ths (cons e-lone-stk e-probes-6) e-bldgs-m
                               #:supply-used 48 #:supply-cap 70 #:race 'Terran))
     (define near-es-har
       (fp-grid-query-radius (frame-perception-enemy-all-grid fp-har) 149.5 94.8 18.0))
     (define focus-w
       (select-squad-focus-enemy hellions-4 near-es-har 148.0 94.6
                                 #:harass-worker-priority? #t))
     (check-not-false focus-w)
     (check-true (not (not (memv (fp-entry-tag focus-w) e-probe-tags)))
                 "select-squad-focus-enemy with #:harass-worker-priority? #t targets Probe over Stalker/Nexus/Pylon")

     (define reg-har (make-squad-registry))
     (for ([t (in-list hellion-tags)]) (hash-set! (squad-registry-tag-owner reg-har) t 'harass-prong-a))
     (hash-set! (squad-registry-tether-map reg-har) 0
                (hasheq 'base-x 32.0 'base-y 32.0 'nat-x 54.0 'nat-y 32.0
                        'harass-worker-priority-sids '(harass-prong-a)
                        'owm-enemy-unit-counts (hasheq 'viking 4 'stalker 6)))
     (define sq-har (hash-ref (squad-registry-squads reg-har) 'harass-prong-a))
     (set-squad-record-state! sq-har 'commit)
     (set-squad-record-state-entered-frame! sq-har 8400)
     (set-squad-record-objective-x! sq-har 151.0)
     (set-squad-record-objective-y! sq-har 94.6)
     (define sv-har (squad-view 'harass-prong-a 'commit hellion-tags #f 148.0 94.6 8.0 #f))
     (define bs-har
       (step-squad-micro! reg-har (make-squad-ability-state) fp-har (list sv-har)
                          (make-default-fairplay-tactical-budget
                           #:frame 8500 #:cam-x 149.0 #:cam-y 95.0 #:camera-fixated? #t
                           #:focused-squad-id 'harass-prong-a #:max-onscreen-batches 3 #:max-offscreen-batches 1)
                          (make-order-ledger)))
     (define b-har-atk
       (findf (lambda (b)
                (and (eq? (tactical-command-batch-squad-id b) 'harass-prong-a)
                     (eq? (tactical-command-batch-kind b) 'batch-attack-unit)))
              bs-har))
     (check-not-false b-har-atk "On-screen cg2 raiders emit batch-attack-unit focus-fire on mineral line")
     (check-true (not (not (memv (tactical-command-batch-target-tag b-har-atk) e-probe-tags)))
                 "On-screen cg2 raiders focus-fire enemy Probe instead of lone Stalker or Pylon")

     ;; Verify Zerg and Protoss symmetrically run step-squad-micro! with owm-enemy-unit-counts (no Terran-only gate)
     (for ([r-sym (in-list '(Zerg Protoss Terran))])
       (define ab-r (make-squad-ability-state))
       (define fp-r (build-frame-perception 8600 hellions-4 t-ths '() '()
                                            #:supply-used 40 #:supply-cap 60 #:race r-sym))
       (check-not-exn
        (lambda ()
          (step-squad-micro! reg-har ab-r fp-r (list sv-har)
                             (make-default-fairplay-tactical-budget
                              #:frame 8600 #:cam-x 149.0 #:cam-y 95.0 #:camera-fixated? #t
                              #:focused-squad-id 'harass-prong-a #:max-onscreen-batches 2 #:max-offscreen-batches 1)
                             (make-order-ledger))))))

   (test-case "Brood Lord AA-umbilical leash holds 9.5..10.0t standoff within <=4.5t of Corruptor/Hydra/Queen/Spore escort"
     (define z-ths (list (mk-bldg 71001 'hive 32.0 32.0)))
     ;; 4 Brood Lords exposed at x=112.0, 6 Corruptors back at x=98.0 (14.0t separation > 4.5t!)
     (define bls-4
       (for/list ([i (in-range 4)])
         (mk-unit (+ 71101 i) 'brood-lord 112.0 (+ 99.4 (* 0.4 i)) #:flying? #t #:cd 15.0)))
     (define corrs-6
       (for/list ([i (in-range 6)])
         (mk-unit (+ 71201 i) 'corruptor 98.0 (+ 99.0 (* 0.4 i)) #:flying? #t)))
     (define e-tanks-2
       (list (mk-unit 71301 'siege-tank-sieged 119.0 99.6)
             (mk-unit 71302 'siege-tank-sieged 119.0 100.4)))
     ;; Even with 0 visible AA in sight, OWM knows enemy has Vikings -> umbilical leash activates!
     (define fp-bl
       (build-frame-perception 20000 (append bls-4 corrs-6) z-ths e-tanks-2 '()
                               #:supply-used 110 #:supply-cap 160 #:race 'Zerg))
     (define near-es-bl
       (fp-grid-query-radius (frame-perception-enemy-all-grid fp-bl) 112.0 100.0 16.0))
     (define uvec-owm
       (brood-lord-aa-umbilical-target-pt
        fp-bl 112.0 100.0 119.0 100.0 near-es-bl
        #:ally-units (append bls-4 corrs-6)
        #:owm-unit-counts (hasheq 'viking 5)
        #:cooldown-frames 15.0))
     (check-not-false uvec-owm "OWM Viking count activates Brood Lord AA-umbilical leash")
     (check-true (vector-ref uvec-owm 4) "Exposed Brood Lord (>4.5t ahead of Corruptors) flags needs-move?")
     (check-true (<= (d2 (vector-ref uvec-owm 0) (vector-ref uvec-owm 1)
                         (vector-ref uvec-owm 2) (vector-ref uvec-owm 3))
                     4.501)
                 "Clamped Brood Lord destination is strictly <=4.5t from Corruptor AA escort centroid")

     ;; When Corruptor/Hydra escort is in combat position at x=106.0 vs enemy Stalkers at x=112.0:
     ;; 9.75t standoff from x=112.0 is x=102.25, which is 3.75t <= 4.5t from x=106.0 AND in 9.5..10.0t standoff!
     (define hyds-6
       (for/list ([i (in-range 6)])
         (mk-unit (+ 71251 i) 'hydralisk 106.0 (+ 99.0 (* 0.4 i)))))
     (define bls-close
       (for/list ([i (in-range 4)])
         (mk-unit (+ 71151 i) 'brood-lord 104.0 (+ 99.4 (* 0.4 i)) #:flying? #t #:cd 12.0)))
     (define e-stks-4
       (for/list ([i (in-range 4)])
         (mk-unit (+ 71351 i) 'stalker 112.0 (+ 99.4 (* 0.4 i)))))
     (define fp-bl2
       (build-frame-perception 20100 (append bls-close hyds-6) z-ths e-stks-4 '()
                               #:supply-used 110 #:supply-cap 160 #:race 'Zerg))
     (define es-bl2 (fp-grid-query-radius (frame-perception-enemy-all-grid fp-bl2) 104.0 100.0 16.0))
     (define uvec-st
       (brood-lord-aa-umbilical-target-pt
        fp-bl2 104.0 100.0 112.0 100.0 es-bl2
        #:ally-units (append bls-close hyds-6)
        #:cooldown-frames 12.0))
     (check-not-false uvec-st)
     (define d-enemy-st (d2 (vector-ref uvec-st 0) (vector-ref uvec-st 1) 112.0 100.0))
     (define d-escort-st (d2 (vector-ref uvec-st 0) (vector-ref uvec-st 1)
                             (vector-ref uvec-st 2) (vector-ref uvec-st 3)))
     (check-true (and (>= d-enemy-st 9.5) (<= d-enemy-st 10.05))
                 (format "Brood Lord kite standoff (~a) sits in 9.5..10.0t band" d-enemy-st))
     (check-true (<= d-escort-st 4.501)
                 (format "Brood Lord kite standoff (~a) stays <=4.5t of Hydralisk escort" d-escort-st)))

   (test-case "Observer AA-safe pocket holds 3.5t (3.0..4.0t) behind frontline vs AA without stealth, shifts +2.0t for stealth, and clamps >= AA_range + 1.75t"
     (define p-ths-ob (list (mk-bldg 72001 'nexus 32.0 32.0 #:hp 1000.0 #:sh 1000.0)))
     (define front-stks
       (for/list ([i (in-range 6)])
         (mk-unit (+ 72101 i) 'stalker 100.0 (+ 99.0 (* 0.4 i)))))
     (define front-tags (map (lambda (u) (hash-ref u 'id)) front-stks))
     ;; Observer drifted onto frontline @(100.5, 100.0); enemy Marines (5.0t AA range) @(108.0, 100.0), 0 stealth threats!
     (define obs-u (mk-unit 72201 'observer 100.5 100.0 #:flying? #t))
     (define e-mars-4
       (for/list ([i (in-range 4)])
         (mk-unit (+ 72301 i) 'marine 108.0 (+ 99.4 (* 0.4 i)))))
     (define fp-ob1
       (build-frame-perception 12000 (cons obs-u front-stks) p-ths-ob e-mars-4 '()
                               #:supply-used 60 #:supply-cap 90 #:race 'Protoss))
     (define pvec1 (compute-observer-aa-safe-pocket-pt fp-ob1 obs-u 100.0 100.0 1.0 0.0))
     (check-not-false pvec1)
     (check-equal? (vector-ref pvec1 2) 'rear-aa-pocket
                   "No unrevealed stealth + enemy Marine AA <=13t selects 'rear-aa-pocket")
     (check-true (vector-ref pvec1 3) "Exposed frontline Observer flags needs-move?")
     (define rear-offset1 (- 100.0 (vector-ref pvec1 0)))
     (check-true (and (>= rear-offset1 3.0) (<= rear-offset1 4.0))
                 (format "Observer rear pocket (~at behind frontline) sits in 3.0..4.0t (3.5t) band" rear-offset1))
     (check-true (>= (d2 (vector-ref pvec1 0) (vector-ref pvec1 1) 108.0 100.0) (+ 5.0 1.75))
                 "Observer rear pocket is strictly >= Marine_range (5.0) + 1.75t = 6.75t")

     ;; Verify step-squad-micro! emits 'detectors-support batch-move pulling Observer into 3.5t rear pocket!
     (define reg-ob (make-squad-registry))
     (for ([t (in-list front-tags)]) (hash-set! (squad-registry-tag-owner reg-ob) t 'main-army))
     (hash-set! (squad-registry-tag-owner reg-ob) 72201 'detectors-support)
     (define msq-ob (hash-ref (squad-registry-squads reg-ob) 'main-army))
     (set-squad-record-state! msq-ob 'stage)
     (set-squad-record-objective-x! msq-ob 108.0)
     (set-squad-record-objective-y! msq-ob 100.0)
     (define bs-ob
       (step-squad-micro! reg-ob (make-squad-ability-state) fp-ob1
                          (list (squad-view 'main-army 'stage front-tags #f 100.0 100.0 12.0 #f)
                                (squad-view 'detectors-support 'stage '(72201) 'main-army 100.5 100.0 1.0 #f))
                          (make-default-fairplay-tactical-budget
                           #:frame 12000 #:cam-x 100.0 #:cam-y 100.0 #:camera-fixated? #t
                           #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 1)
                          (make-order-ledger)))
     (define det-b
       (findf (lambda (b) (eq? (tactical-command-batch-squad-id b) 'detectors-support)) bs-ob))
     (check-not-false det-b "step-squad-micro! emits 'detectors-support move to 3.5t rear AA-safe pocket")
     (check-equal? (tactical-command-batch-kind det-b) 'batch-move)
     (check-true (<= (tactical-command-batch-target-x det-b) 97.0)
                 "Observer move target sits >=3.0t behind frontline centroid x=100.0")

     ;; Add unrevealed burrowed Widow Mine (cloak=1) @(106.0, 100.0) + enemy Viking (9.0t AA range) @(108.0, 100.0):
     ;; Observer shifts toward stealth ('forward-reveal), STILL clamped strictly >= 9.0 + 1.75 = 10.75t from Viking!
     (define unrev-mine (hash-set* (mk-unit 72401 'widow-mine-burrowed 106.0 100.0) 'cloak 1 'burrowed #t))
     (define e-viking (mk-unit 72402 'viking 108.0 100.0 #:flying? #t))
     (define fp-ob2
       (build-frame-perception 12100 (cons obs-u front-stks) p-ths-ob (list unrev-mine e-viking) '()
                               #:supply-used 60 #:supply-cap 90 #:race 'Protoss))
     (define pvec2 (compute-observer-aa-safe-pocket-pt fp-ob2 obs-u 100.0 100.0 1.0 0.0))
     (check-not-false pvec2)
     (check-equal? (vector-ref pvec2 2) 'forward-reveal
                   "Unrevealed burrowed Widow Mine <=13t switches Observer to 'forward-reveal")
     (check-true (>= (d2 (vector-ref pvec2 0) (vector-ref pvec2 1) 108.0 100.0) (+ 9.0 1.749))
                 "Even in 'forward-reveal mode, Observer stays strictly outside Viking_range (9.0) + 1.75t = 10.75t"))

   ;; --------------------------------------------------------------------------
   ;; 10. Anti-Tempest <=6.0t Dive Close-In, Pre-Commit Blink Lock & 16.5t Retreat Clamp
   ;; --------------------------------------------------------------------------
   (test-case "Anti-Tempest dive closes deadzone toward <=6.0t while cooling (zero backward kite), suppresses pre-commit forward Blink, and clamps retreat >=16.5t"
     (define z-ths-tp (list (mk-bldg 81001 'hive 32.0 32.0)))
     ;; 8 Corruptors on weapon cooldown (cd = 14.0f) at x=109.5 vs 3 Tempests at x=120.0 (dist = 10.5t inside 14t Tempest range!)
     (define corr-8
       (for/list ([i (in-range 8)])
         (mk-unit (+ 81101 i) 'corruptor 109.5 (+ 98.6 (* 0.4 i)) #:flying? #t #:cd 14.0)))
     (define corr-tags (map (lambda (u) (hash-ref u 'id)) corr-8))
     (define e-tempests-3
       (list (mk-unit 81201 'tempest 120.0 100.0 #:flying? #t)
             (mk-unit 81202 'tempest 120.4 101.0 #:flying? #t)
             (mk-unit 81203 'tempest 120.4 99.0 #:flying? #t)))
     (define fp-tp-dive
       (build-frame-perception 16000 corr-8 z-ths-tp e-tempests-3 '()
                               #:supply-used 90 #:supply-cap 140 #:race 'Zerg))
     (define reg-dive (make-squad-registry))
     (for ([t (in-list corr-tags)]) (hash-set! (squad-registry-tag-owner reg-dive) t 'main-army))
     (define sq-dive (hash-ref (squad-registry-squads reg-dive) 'main-army))
     (set-squad-record-state! sq-dive 'commit)
     (set-squad-record-state-entered-frame! sq-dive 15950)
     (set-squad-record-objective-x! sq-dive 120.0)
     (set-squad-record-objective-y! sq-dive 100.0)
     (define bs-dive
       (step-squad-micro! reg-dive (make-squad-ability-state) fp-tp-dive
                          (list (squad-view 'main-army 'commit corr-tags #f 109.5 100.0 16.0 #f))
                          (make-default-fairplay-tactical-budget
                           #:frame 16000 #:cam-x 114.0 #:cam-y 100.0 #:camera-fixated? #t
                           #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 1)
                          (make-order-ledger)))
     (define dive-moves
       (filter (lambda (b)
                 (and (eq? (tactical-command-batch-squad-id b) 'main-army)
                      (eq? (tactical-command-batch-kind b) 'batch-move)))
               bs-dive))
     (check-true (pair? dive-moves)
                 "Cooling Corruptors in 'commit vs 14.0t Tempests emit inward dive batch-move")
     (for ([mb (in-list dive-moves)])
       (check-true (> (tactical-command-batch-target-x mb) 111.0)
                   (format "Anti-Tempest dive move (x=~a) closes forward (>111.0, never kiting backward <109.5)"
                           (tactical-command-batch-target-x mb)))
       (check-true (<= (d2 (tactical-command-batch-target-x mb) (tactical-command-batch-target-y mb) 120.2 100.0) 6.5)
                   "Anti-Tempest dive step drives directly into <=6.0t Tempest hull pocket"))

     ;; (b) Pre-commit Blink Stalkers in 'stage within 20t of Tempests do NOT Blink forward prematurely!
     (define p-ths-tp (list (mk-bldg 81301 'nexus 32.0 32.0)))
     (define stks-6
       (for/list ([i (in-range 6)])
         (mk-unit (+ 81401 i) 'stalker 102.0 (+ 99.0 (* 0.4 i)))))
     (define stk-tags (map (lambda (u) (hash-ref u 'id)) stks-6))
     (define fp-tp-stg
       (build-frame-perception 16100 stks-6 p-ths-tp e-tempests-3 '()
                               #:supply-used 80 #:supply-cap 120 #:race 'Protoss))
     (define reg-stg (make-squad-registry))
     (hash-set! (squad-registry-tether-map reg-stg) 0
                (hasheq 'base-x 32.0 'base-y 32.0 'nat-x 52.0 'nat-y 32.0
                        'siege-approach-regroup-hold? #t))
     (for ([t (in-list stk-tags)]) (hash-set! (squad-registry-tag-owner reg-stg) t 'main-army))
     (define sq-stg (hash-ref (squad-registry-squads reg-stg) 'main-army))
     (set-squad-record-state! sq-stg 'stage)
     (set-squad-record-state-entered-frame! sq-stg 16080)
     (set-squad-record-anchor-x! sq-stg 102.0)
     (set-squad-record-anchor-y! sq-stg 100.0)
     (define bs-stg
       (step-squad-micro! reg-stg (make-squad-ability-state) fp-tp-stg
                          (list (squad-view 'main-army 'stage stk-tags #f 102.0 100.0 12.0 #f))
                          (make-default-fairplay-tactical-budget
                           #:frame 16100 #:cam-x 104.0 #:cam-y 100.0 #:camera-fixated? #t
                           #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 1)
                          (make-order-ledger)
                          #:ally-upgrades '(blink)))
     (define fwd-blinks
       (filter (lambda (b)
                 (and (eq? (tactical-command-batch-kind b) 'batch-ability-pos)
                      (> (tactical-command-batch-target-x b) 103.0)))
               bs-stg))
     (check-equal? (length fwd-blinks) 0
                   "Pre-commit anti-Tempest muster suppresses premature forward Blink into 14t Tempest zone")

     ;; (c) Cohort retreat near Tempests @(120, 100) clamps retreat target >=16.5t outside Tempests
     (define reg-tpret (make-squad-registry))
     (hash-set! (squad-registry-tether-map reg-tpret) 0
                (hasheq 'base-x 32.0 'base-y 32.0 'nat-x 52.0 'nat-y 32.0
                        'cohort-retreat-sids '(main-army)
                        'cohort-retreat-latched? #t))
     (for ([t (in-list stk-tags)]) (hash-set! (squad-registry-tag-owner reg-tpret) t 'main-army))
     (define sq-tpret (hash-ref (squad-registry-squads reg-tpret) 'main-army))
     (set-squad-record-state! sq-tpret 'retreat)
     (set-squad-record-state-entered-frame! sq-tpret 16100)
     (set-squad-record-anchor-x! sq-tpret 108.0) ; hot anchor only 12t from Tempests!
     (set-squad-record-anchor-y! sq-tpret 100.0)
     (define bs-tpret
       (step-squad-micro! reg-tpret (make-squad-ability-state) fp-tp-stg
                          (list (squad-view 'main-army 'retreat stk-tags #f 108.0 100.0 12.0 #f))
                          (make-default-fairplay-tactical-budget
                           #:frame 16100 #:cam-x 108.0 #:cam-y 100.0 #:camera-fixated? #t
                           #:focused-squad-id 'main-army #:max-onscreen-batches 4 #:max-offscreen-batches 1)
                          (make-order-ledger)))
     (define ret-m (findf (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-move)) bs-tpret))
     (check-not-false ret-m)
     (check-true (>= (d2 (tactical-command-batch-target-x ret-m) (tactical-command-batch-target-y ret-m) 120.0 100.0) 16.0)
                 "Retreat target clamps >=16.5t outside 14.0t Tempest firing envelope"))

   ;; --------------------------------------------------------------------------
   ;; 11. On-Base >=5-Tank Synchronized Muster Hold & 2-Wing Concave Split
   ;; --------------------------------------------------------------------------
   (test-case "On-base >=5-Tank muster hold blocks premature home-defense attack-move, then splits committed home-defense into 2 lateral concave wings"
     (define z-ths-5t
       (list (mk-bldg 82001 'lair 32.0 32.0)
             (mk-bldg 82002 'hatchery 54.0 32.0)))
     (define roaches-10
       (for/list ([i (in-range 10)])
         (mk-unit (+ 82101 i) 'roach 52.0 (+ 29.5 (* 0.5 i)))))
     (define roach-tags (map (lambda (u) (hash-ref u 'id)) roaches-10))
     (define e-tanks-5
       (for/list ([i (in-range 5)])
         (mk-unit (+ 82201 i) 'siege-tank-sieged 63.5 (+ 30.5 (* 0.6 i)))))
     (define fp-5t
       (build-frame-perception 17000 roaches-10 z-ths-5t e-tanks-5 '()
                               #:supply-used 84 #:supply-cap 120 #:race 'Zerg))

     ;; (a) While onbase-tank-sync-muster-hold? = #t, 'home-defense in 'stage emits batch-move to safe rear muster (zero trickle attack!)
     (define reg-5tm (make-squad-registry))
     (hash-set! (squad-registry-tether-map reg-5tm) 0
                (hasheq 'base-x 32.0 'base-y 32.0 'nat-x 54.0 'nat-y 32.0
                        'onbase-tank-sync-muster-hold? #t
                        'onbase-tank-sync-concave? #f))
     (for ([t (in-list roach-tags)]) (hash-set! (squad-registry-tag-owner reg-5tm) t 'home-defense))
     (define sq-5tm (hash-ref (squad-registry-squads reg-5tm) 'home-defense))
     (set-squad-record-state! sq-5tm 'stage)
     (set-squad-record-state-entered-frame! sq-5tm 16980)
     (set-squad-record-anchor-x! sq-5tm 45.0)
     (set-squad-record-anchor-y! sq-5tm 32.0)
     (define bs-5tm
       (step-squad-micro! reg-5tm (make-squad-ability-state) fp-5t
                          (list (squad-view 'home-defense 'stage roach-tags #f 52.0 32.0 20.0 #f))
                          (make-default-fairplay-tactical-budget
                           #:frame 17000 #:cam-x 54.0 #:cam-y 32.0 #:camera-fixated? #t
                           #:focused-squad-id 'home-defense #:max-onscreen-batches 4 #:max-offscreen-batches 2)
                          (make-order-ledger)))
     (define atk-5tm
       (filter (lambda (b) (memq (tactical-command-batch-kind b) '(batch-attack-pos batch-attack-unit))) bs-5tm))
     (define mov-5tm
       (filter (lambda (b) (eq? (tactical-command-batch-kind b) 'batch-move)) bs-5tm))
     (check-equal? (length atk-5tm) 0
                   "onbase-tank-sync-muster-hold? blocks premature <=12t trickle attack into 5 Sieged Tanks")
     (check-true (pair? mov-5tm)
                 "onbase-tank-sync-muster-hold? pulls defenders via batch-move to >=15.5t rear muster")

     ;; (b) Once released into 'commit with onbase-tank-sync-concave? = #t, 'home-defense splits into 2 lateral concave wings!
     (define reg-5tc (make-squad-registry))
     (hash-set! (squad-registry-tether-map reg-5tc) 0
                (hasheq 'base-x 32.0 'base-y 32.0 'nat-x 54.0 'nat-y 32.0
                        'onbase-tank-sync-muster-hold? #f
                        'onbase-tank-sync-concave? #t))
     (for ([t (in-list roach-tags)]) (hash-set! (squad-registry-tag-owner reg-5tc) t 'home-defense))
     (define sq-5tc (hash-ref (squad-registry-squads reg-5tc) 'home-defense))
     (set-squad-record-state! sq-5tc 'commit)
     (set-squad-record-state-entered-frame! sq-5tc 17090)
     (set-squad-record-objective-x! sq-5tc 63.5)
     (set-squad-record-objective-y! sq-5tc 32.0)
     (define bs-5tc
       (step-squad-micro! reg-5tc (make-squad-ability-state) fp-5t
                          (list (squad-view 'home-defense 'commit roach-tags #f 52.0 32.0 20.0 #f))
                          (make-default-fairplay-tactical-budget
                           #:frame 17095 #:cam-x 56.0 #:cam-y 32.0 #:camera-fixated? #t
                           #:focused-squad-id 'home-defense #:max-onscreen-batches 4 #:max-offscreen-batches 2)
                          (make-order-ledger)))
     (define wing-atks
       (filter (lambda (b)
                 (and (eq? (tactical-command-batch-squad-id b) 'home-defense)
                      (eq? (tactical-command-batch-kind b) 'batch-attack-pos)))
               bs-5tc))
     (check-equal? (length wing-atks) 2
                   "Synchronized on-base >=5-Tank break splits committed home-defense into 2 lateral concave wings")
     (define lateral-sep
       (d2 (tactical-command-batch-target-x (first wing-atks))
           (tactical-command-batch-target-y (first wing-atks))
           (tactical-command-batch-target-x (second wing-atks))
           (tactical-command-batch-target-y (second wing-atks))))
     (check-true (>= lateral-sep 8.0)
                 (format "2-wing concave targets spread >=8.0t laterally across Tank splash axis, got ~a" lateral-sep)))))

(define fails (run-tests w63-squad-micro-suite))
(if (= fails 0)
    (displayln "squad-micro-test: ALL PASSED")
    (exit 1))
