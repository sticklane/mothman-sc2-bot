#lang racket/base

;; =============================================================================
;; `tests/squad-registry-test.rkt`
;; Wave 63 Phase 2 Lane `W63-P1-3` Unit Tests for `lib/tactics/squad-registry.rkt`:
;;   1. `#5188634` Winning-Endgame Sweep Static-Structure Non-Reset & Direct TH/Prod Routing
;;   2. Zerg `CG 2` Runby Activation (3+ Base >=45-sup Proportional Runby & Telemetry)
;;   3. Midgame Off-Base Drip-Feed Cohesion Guard (`#5189677`, `#5190008`)
;; =============================================================================

(require rackunit
         rackunit/text-ui
         racket/flonum
         racket/list
         racket/math
         "../lib/perception/frame-perception.rkt"
         "../lib/opponent-world-model.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/tactics/combat-sim.rkt"
         "../lib/tactics/squad-registry.rkt"
         (only-in "../lib/tactics/retreat-route.rkt" withdrawal-step)
         (only-in "../lib/tactics/tactics-engine.rkt"
                  make-tactics-engine-state reset-tactics-engine-state!
                  tactics-engine-state-registry step-tactics-engine!)
         (only-in "../lib/neural/goal-cortex.rkt"
                  goal-activations
                  goal-directive)
         (only-in "../lib/tactics/transport-drop-micro.rkt"
                  COUNTER-DROP-DEFENSE-POWER-MULT
                  COUNTER-DROP-MAX-ARMY-PULL-FRACTION))

(define *next-id* 70000)
(define (fresh-id!)
  (set! *next-id* (+ *next-id* 1))
  *next-id*)

(define (mk-unit sym x y
                 #:hp [hp #f]
                 #:shield [sh #f]
                 #:flying? [fly? #f])
  (define id (fresh-id!))
  (define p (lookup-sim-unit-profile sym))
  (define mhp (sim-unit-profile-max-hp p))
  (define msh (sim-unit-profile-max-shield p))
  (hasheq 'id id
          'tag id
          'type sym
          'unit-type sym
          'x (exact->inexact x)
          'y (exact->inexact y)
          'z 8.0
          'hp (exact->inexact (or hp mhp))
          'health (exact->inexact (or hp mhp))
          'max-hp (exact->inexact mhp)
          'shield (exact->inexact (or sh msh))
          'max-shield (exact->inexact msh)
          'flying? (or fly? (sim-unit-profile-flying? p))
          'display-type 1
          'build-progress 1.0))

(define (mk-many sym n x0 y0 spread)
  (for/list ([i (in-range n)])
    (define ang (* 2.0 pi (/ (exact->inexact i) (exact->inexact (max 1 n)))))
    (define rad (* spread (/ (exact->inexact (modulo i 3)) 2.0)))
    (mk-unit sym (+ x0 (* rad (cos ang))) (+ y0 (* rad (sin ang))))))

(define (mk-bldg sym x y #:hp [hp 1500.0] #:sh [sh 0.0] #:cargo [cargo 0])
  (define id (fresh-id!))
  (hasheq 'id id
          'tag id
          'type sym
          'unit-type sym
          'x (exact->inexact x)
          'y (exact->inexact y)
          'z 8.0
          'hp (exact->inexact hp)
          'health (exact->inexact hp)
          'max-hp (exact->inexact hp)
          'shield (exact->inexact sh)
          'max-shield (exact->inexact sh)
          'cargo-space-taken cargo
          'display-type 1
          'build-progress 1.0
          'assigned-harvesters 16
          'ideal-harvesters 16))

(define (mk-owm-summary frame erace bel-sup bel-val [bldg-ht (hasheq)] [bases 2])
  (opponent-world-summary
   frame erace bases 0 bases 40 0 #f #f #f #f
   12000 4000 1800 1200 600 0 0
   (exact->inexact bel-sup) (exact->inexact bel-val)
   400.0 200.0
   (exact->inexact bel-sup) (exact->inexact bel-val)
   (exact->inexact (* 0.5 bel-sup))
   10 #f #f #f #f #f 0 0
   (hasheq) bldg-ht))

(define (d2 x1 y1 x2 y2)
  (sqrt (+ (sqr (- x1 x2)) (sqr (- y1 y2)))))

(define w63-squad-registry-suite
  (test-suite
   "Wave 63 Lane W63-P1-3 Squad Registry Closeout, Zerg Runby & Drip-Feed Suite"

   (test-case "A forward drop belongs to the raid only after confirmed disembarkation"
     (define (run defenders #:reset? [reset? #f] #:home? [home? #f] #:unrelated? [unrelated? #f])
       (define reg (make-squad-registry))
       (define x (if home? 34.0 130.0))
       (define ship (mk-unit 'medivac x 120))
       (define crew (mk-many 'marine 8 x 120 1.0))
       (define replacement (mk-unit 'marine x 120))
       (define base (list (mk-bldg 'command-center 32 120)))
       (define target (list (mk-bldg 'nexus 144 120)))
       (define foes (append (mk-many 'probe 12 141 118 1.0)
                            (mk-many 'stalker defenders 135 120 1.0)))
       (define intent
         (make-default-macro-tactical-intent
          #:posture 'counter-timing #:timing-attack-ready? #t #:harass-enabled? #f
          #:primary-objective-xy '(144.0 . 120.0) #:defend-bases-xy '((32.0 . 120.0))))
       (define (step n)
         (define cargo (drop crew n))
         (define allies
           (cons (hash-set* ship 'passengers cargo 'cargo-space-taken (length cargo))
                 (if (and unrelated? (> n 0)) (list replacement) (take crew n))))
         (define-values (views _a _b)
           (step-squad-registry!
            reg (build-frame-perception (+ 200 (* 16 n)) allies base foes target
                                        #:race 'Terran #:supply-used 10 #:supply-cap 15)
            #f intent))
         (define (sid u) (squad-registry-owner-of reg (hash-ref u 'id)))
         (define raid (findf (lambda (s) (eq? (squad-view-id s) 'harass-prong-a)) views))
         (list (map sid (cdr allies)) (and raid (squad-view-state raid))))
       (step 0)
       (when reset? (reset-squad-registry! reg))
       (if (or reset? home? unrelated?) (step 1)
           (for/list ([n (in-range 1 9)]) (step n))))
     (define wave (run 1))
     (check-equal? (first wave) '((harass-prong-a) retreat))
     (check-equal? (last wave) (list (make-list 8 'harass-prong-a) 'commit))
     (check-eq? (second (last (run 4))) 'retreat)
     (for ([r (in-list (list (run 1 #:reset? #t) (run 1 #:home? #t) (run 1 #:unrelated? #t)))])
       (check-false (member 'harass-prong-a (first r)))))

   (test-case "Reassess the first contact of a march while retaining an ongoing commitment"
     (define (contact count [engaged? #f])
       (define reg (make-squad-registry))
       (define army (mk-many 'roach 16 94 96 2.0))
       (define base (list (mk-bldg 'hatchery 32 32)))
       (define intent
         (make-default-macro-tactical-intent
          #:posture 'counter-timing #:timing-attack-ready? #t #:harass-enabled? #f
          #:primary-objective-xy '(150.0 . 150.0) #:defend-bases-xy '((32.0 . 32.0))))
       (define (step t enemies)
         (define-values (views _a _b)
           (step-squad-registry!
            reg (build-frame-perception t army base enemies '()
                                        #:supply-used 36 #:supply-cap 60 #:race 'Zerg)
            #f intent))
         (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) views))
       (define first (step 208 (if engaged? (mk-many 'marine 8 103 96 1.5) '())))
       (check-eq? (squad-view-state first) 'commit)
       (define next (step 212 (mk-many 'marine count 103 96 1.5)))
       (list (sim-verdict-recommended-action (squad-view-verdict next))
             (squad-view-state next)))
     (check-equal? (contact 16) '(commit commit))
     (check-equal? (contact 32) '(standoff stage))
     (check-equal? (contact 40) '(retreat retreat))
     (check-equal? (contact 32 #t) '(standoff commit)))

   (test-case "Equal army cost cannot overrule a projected wipe at an outer base"
     (define (defense hp #:last? [last? #f] #:distance [d 12.0])
       (define forces (for/list ([u (mk-many 'zergling 24 50.0 50.0 3.0)]) (hash-set* u 'hp hp 'health hp)))
       (define attackers (mk-many 'marine 12 (+ 50.0 d) 50.0 3.0))
       (define bases (if last? '((50.0 . 50.0)) '((23.0 . 50.0) (45.0 . 50.0))))
       (define halls (for/list ([pt bases]) (mk-bldg 'hatchery (car pt) (cdr pt))))
       (define reg (make-squad-registry))
       (define-values (vs _a _b)
         (step-squad-registry!
          reg (build-frame-perception 13000 (append forces (mk-many 'drone 40 25.0 50.0 2.0)) halls attackers '()
                                      #:supply-used 120 #:supply-cap 180 #:race 'Zerg)
          (mk-owm-summary 13000 'Terran 12 600)
          (make-default-macro-tactical-intent #:posture 'defend-rush #:harass-enabled? #f
                                              #:primary-objective-xy '(146.0 . 126.0)
                                              #:defend-bases-xy bases)))
       (define sq (argmax (lambda (v) (length (squad-view-unit-tags v))) vs))
       (define v (squad-view-verdict sq))
       (check-equal? (squad-view-id sq) 'home-defense)
       (check-equal? (length (squad-view-unit-tags sq)) 24)
       (when (< hp 35.0)
         (check-equal? (sim-verdict-surviving-value-frac v) 0.0)
         (check-true (> (sim-verdict-retreat-net-delta v) (sim-verdict-commit-net-delta v))))
       (squad-view-state sq))
     (check-equal? (defense 18.0) 'retreat)
     (check-equal? (defense 35.0) 'commit)
     (check-equal? (defense 18.0 #:distance 9.0) 'commit)
     (check-equal? (defense 18.0 #:last? #t) 'commit))

   (test-case "A rear base across an attacking force is not a safe rally point"
     (define state (make-tactics-engine-state))
     (define owm (make-opponent-world-model 'Terran))
     (define intent
       (make-default-macro-tactical-intent
        #:posture 'defend-rush #:primary-objective-xy '(141.0 . 137.0)
        #:defend-bases-xy '((42.0 . 46.0) (99.0 . 38.0))))
     (define halls (list (mk-bldg 'orbital-command 42 46) (mk-bldg 'command-center 99 38)))
     (define army (append (mk-many 'marine 9 38 44 2.0) (mk-many 'marauder 4 38 44 2.0)
                          (mk-many 'viking-fighter 3 38 44 2.0) (mk-many 'hellion-tank 1 38 44 1.0)))
     (define foes (append (mk-many 'marine 30 52 47 2.0) (mk-many 'marauder 12 52 47 2.0)
                          (mk-many 'siege-tank-sieged 5 62 44 2.0)))
     (define terrain (hasheq 'pathing-ref (lambda (x y) 1)))
     ;; Move the same front one tile across the home perimeter while
     ;; keeping both halls and the same defending squad alive.
     (define moves
       (for*/list ([f (in-range 33800 34280 48)]
                   [b (in-list
                       (let* ([dx (if (even? (quotient (- f 33800) 48)) 3.0 4.0)]
                              [enemies (for/list ([e foes]) (hash-set e 'x (+ dx (hash-ref e 'x))))]
                              [fp (build-frame-perception f army halls enemies '()
                                                          #:race 'Terran #:map-grids terrain
                                                          #:supply-used 88 #:supply-cap 94)])
                         (tactics-step-result-command-batches
                          (step-tactics-engine!
                           state fp owm intent
                           (make-default-fairplay-tactical-budget
                            #:frame f #:cam-x 71.0 #:cam-y 48.0
                            #:assigned-control-groups (hasheq 'main-army 1 'home-defense 2))))))]
                   #:when (eq? (tactical-command-batch-kind b) 'batch-move))
         (tactical-command-batch-target-x b)))
     (check-true (pair? moves))
     (check-true (andmap (lambda (x) (< x 50.0)) moves) (format "emitted X coordinates ~a" moves)))

   (test-case "A distant rally across a cliff needs a walkable first step under fire"
     (define enemies (append (mk-many 'stalker 8 46 40 2.0)
                             (mk-many 'zealot 2 43 41 1.0)))
     (define (step walk threats)
       (define fp (build-frame-perception 10369 '() '() threats '()
                                          #:map-grids (hasheq 'pathing-ref walk)))
       (withdrawal-step fp 35.7 46.7 27.0 66.0))
     (define (cliff x y) (if (and (<= 49 y 52) (< x 55)) 0 1))
     (define pt (step cliff enemies))
     (check-not-false pt)
     (check-true (< (cdr pt) 49.0))
     (check-true (< (car pt) 36.0))
     (check-equal? (cliff (car pt) (cdr pt)) 1)
     (check-false (step (lambda (x y) 1) enemies))
     (check-false (step cliff '()))
     (check-false (step cliff (mk-many 'observer 4 44 42 1.0)))
     (check-false (step #f enemies)))

   (test-case "A cut-off rally uses an open route behind a nearby hall"
     (define (step #:wall [wall? #f] #:hall [hall? #t] #:attack [attack? #f]
                   #:approach [approach? #t] #:cliff [cliff? #f])
       (define (walk x y) (if (or (and wall? (= x 43)) (and cliff? (= x 24))) 0 1))
       (define fp
         (build-frame-perception
          13000 '() (if hall? (list (mk-bldg 'hatchery 47.5 45.5)) '())
          (append (mk-many 'marine 12 31 (if approach? 45 56) 1.0)
                  (if attack? (mk-many 'marauder 4 49 46 1.0) '()))
          '() #:map-grids (hasheq 'pathing-ref walk)))
       (withdrawal-step fp 40.0 45.0 10.0 45.0))
     (define sheltered (step))
     (check-not-false sheltered)
     (check-true (> (car sheltered) 50.0))
     (check-equal? (modulo (inexact->exact (car sheltered)) 3) 0)
     (check-equal? (step #:wall #t) (step #:wall #t #:hall #f))
     (check-equal? (step #:attack #t) (step #:attack #t #:hall #f))
     (check-true (> (car (step #:approach #f #:cliff #t)) 50.0))
     (check-false (step #:approach #f)))

   (test-case "Resting army covers both staffed expansions around a ridge and yields to a raid"
     (define state (make-tactics-engine-state))
     (define owm (make-opponent-world-model 'Terran))
     (define intent
       (make-default-macro-tactical-intent
        #:primary-objective-xy '(32.0 . 40.0)
        #:defend-bases-xy '((156.0 . 134.0) (158.0 . 104.0) (130.0 . 118.0))))
     (define halls (list (mk-bldg 'nexus 156 134) (mk-bldg 'nexus 158 104) (mk-bldg 'nexus 130 118)))
     (define buildings (list (mk-bldg 'gateway 150 107) (mk-bldg 'pylon 152 103)
                             (mk-bldg 'shield-battery 150 104) (mk-bldg 'shield-battery 146 103)))
     (define miners (append (mk-many 'probe 18 156 140 4.0) (mk-many 'probe 18 158 100 4.0)))
     (define workers (append miners (mk-many 'probe 12 130 123 3.0)))
     (define army (append (mk-many 'stalker 4 154 103 2.0) (mk-many 'immortal 2 154 103 2.0)
                          (mk-many 'adept 2 154 103 3.0) (mk-many 'zealot 1 154 103 2.0)))
     (define reads 0)
     (define (ridge x y)
       (set! reads (add1 reads))
       (if (and (<= 140 x 146) (<= 109 y 117)) 0 1))
     (define (step f bases [walk ridge] [foes null] [team workers])
       (define result
         (step-tactics-engine!
          state (build-frame-perception f (append team army) (append bases buildings) foes '()
                                        #:race 'Protoss #:map-grids (hasheq 'pathing-ref walk)
                                        #:supply-used 80 #:supply-cap 93)
          owm intent
          (make-default-fairplay-tactical-budget
           #:frame f #:cam-x 154.0 #:cam-y 103.0
           #:assigned-control-groups (hasheq 'main-army 1 'home-defense 2))))
       (tactics-step-result-command-batches result))
     (define (move-xy batches)
       (define b (findf (lambda (b) (eq? 'main-army (tactical-command-batch-squad-id b))) batches))
       (check-equal? (tactical-command-batch-kind b) 'batch-move)
       (cons (tactical-command-batch-target-x b) (tactical-command-batch-target-y b)))
     (define (at-natural? batches) (> (car (move-xy batches)) 151))
     ;; In 5207786 and 5210349 the third Nexus came under fire before
     ;; completion. The last two mineral lines were still working.
     (define (foundation . fields)
       (list-set halls 2 (apply hash-set* (third halls) 'assigned-harvesters 0
                                'build-progress 0.35 fields)))
     (for ([f (in-range 7800 8000 8)]) (step f (take halls 2) ridge null miners))
     (check-true (at-natural? (step 8000 (foundation 'in-transit? #t) ridge null miners)))
     (check-false (at-natural? (step 8032 (foundation) ridge null miners)))
     (check-true (at-natural? (step 8064 (foundation 'hp 1.0) ridge null miners)))
     (check-true (at-natural? (step 8096 (take halls 2) ridge null miners)))
     (check-false (at-natural? (step 8128 (foundation) ridge null miners)))
     (check-true (at-natural? (step 8160 (foundation 'build-progress 1.0) ridge null miners)))
     (for ([f (in-range 8200 8360 8)]) (step f halls))
     (define initial-reads reads)
     (define dest (move-xy (step 8360 halls)))
     (check-true (positive? initial-reads))
     (check-equal? reads initial-reads)
     (check-true (< (d2 (car dest) (cdr dest) 130 118) 22))
     (check-true (< (d2 (car dest) (cdr dest) 158 104) 22))
     (check-equal? (ridge (floor (car dest)) (floor (cdr dest))) 1)
     (check-true (at-natural? (step 8364 halls (lambda (x y) (if (= 144 x) 0 1)))))
     (check-false (at-natural? (step 8440 halls)))
     (define empty (list-set halls 2 (hash-set (third halls) 'assigned-harvesters 0)))
     (check-true (at-natural? (step 8444 empty)))
     (check-true (at-natural? (step 8496 (cons (mk-bldg 'gateway 143 107) halls))))
     (check-true (at-natural? (step 8504 halls #f)))
     (check-false (at-natural? (step 8520 halls)))
     (define response (step 8560 halls ridge (mk-many 'reaper 2 122 116 1.0)))
     (check-true (for/or ([b (in-list response)])
                   (and (eq? 'batch-attack-pos (tactical-command-batch-kind b))
                        (< (tactical-command-batch-target-x b) 130)))))

   (test-case "Returning defenders keep the approaching raid ahead of a remembered building"
     (define intent
       (make-default-macro-tactical-intent
        #:harass-enabled? #f
        #:primary-objective-xy '(110.0 . 30.0)
        #:defend-bases-xy '((20.0 . 116.0))))
     (define sites (list (mk-bldg 'nexus 20 116) (mk-bldg 'gateway 29 104)))
     (define allies (list* (mk-unit 'stalker 94 42) (mk-unit 'zealot 93 44)
                           (mk-many 'probe 16 16 118 3.0)))
     (define old (hash-set* (mk-bldg 'supply-depot 102 32) 'display-type 2 'snapshot? #t))
     ;; Watch the defenders, the base, or an unrelated part of the map.
     (define away '(60.0 . 75.0))
     (for* ([camera (in-list (list '(94.0 . 42.0) '(20.0 . 116.0) away))]
            [raid (in-list '((reaper 35 100) (hellion 32 103)))])
       (define state (make-tactics-engine-state))
       (define owm (make-opponent-world-model 'Terran))
       (define wave (mk-many (first raid) 2 (second raid) (third raid) 1.0))
       (define (orders f foes)
         (define res
           (step-tactics-engine!
            state (build-frame-perception f allies sites foes (list old) #:race 'Protoss
                                          #:supply-used 20 #:supply-cap 32)
            owm intent
            (make-default-fairplay-tactical-budget
             #:frame f #:cam-x (car camera) #:cam-y (cdr camera)
             #:assigned-control-groups (hasheq 'main-army 1 'home-defense 2))))
         (filter (lambda (b) (eq? 'home-defense (tactical-command-batch-squad-id b)))
                 (tactics-step-result-command-batches res)))
       (for ([f (in-range 4500 4580 4)])
         (check-equal? (orders f '()) '()))
       (define batches (append-map (lambda (f) (orders f wave)) (range 4580 4624 4)))
       (define reg (tactics-engine-state-registry state))
       (define sq (hash-ref (squad-registry-squads reg) 'home-defense))
       (check-true (pair? batches) (format "~a ~a" camera raid))
       (check-true (< (d2 (squad-record-objective-x sq) (squad-record-objective-y sq)
                          (second raid) (third raid)) 4.0))
       (for ([b (in-list batches)])
         (when (equal? camera away)
           (check-eq? (tactical-command-batch-selection-mode b) 'control-group)
           (check-false (tactical-command-batch-requires-viewport? b)))
         (check-true (< (tactical-command-batch-target-x b) 94.0))
         (check-true (> (tactical-command-batch-target-y b) 42.0)))))

   (test-case "A nearer raider cannot divert a mineral line intercept when the camera moves"
     (define intent
       (make-default-macro-tactical-intent
        #:primary-objective-xy '(138.0 . 145.0)
        #:defend-bases-xy '((38.0 . 34.0) (66.0 . 30.0) (30.0 . 62.0) (92.0 . 28.0))))
     (define halls (list (mk-bldg 'hatchery 38 34) (mk-bldg 'hatchery 66 30)
                         (mk-bldg 'hatchery 30 62) (mk-bldg 'hatchery 92 28)))
     (define crew (mk-many 'drone 20 27 62 4.0))
     (define evacuated
       (for/list ([w (in-list crew)])
         (hash-set* w 'x 39.0 'y 32.0)))
     (define workers (append (mk-many 'drone 18 66 27 4.0) (mk-many 'drone 17 38 31 3.0)))
     (define defenders (append (mk-many 'roach 6 60 50 2.0) (mk-many 'ravager 2 60 50 2.0)
                               (mk-many 'zergling 11 60 50 4.0) (mk-many 'baneling 8 60 50 2.0)))
     (define wave (mk-many 'roach 10 32 66 3.0))
     (define poke (list (mk-unit 'zergling 69 36)))
     (for ([camera (in-list '((60.0 . 50.0) (38.0 . 34.0)))])
       (define state (make-tactics-engine-state))
       (define owm (make-opponent-world-model 'Zerg))
       (define anti-air (mk-many 'hydralisk 6 60 50 2.0))
       (define (orders f foes)
         (define left? (>= f 9968))
         (define sites
           (list-set halls 2 (hash-set (third halls) 'assigned-harvesters (if left? 0 20))))
         (define allies (append (if left? evacuated crew) workers defenders
                                (if (>= f 10256) anti-air '())))
         (define res
           (step-tactics-engine!
            state (build-frame-perception f allies sites foes '() #:race 'Zerg
                                          #:supply-used 87 #:supply-cap 104)
            owm intent (make-default-fairplay-tactical-budget
                        #:frame f #:cam-x (car camera) #:cam-y (cdr camera)
                        #:assigned-control-groups (hasheq 'main-army 1 'home-defense 2))))
         (filter (lambda (b) (eq? 'home-defense (tactical-command-batch-squad-id b)))
                 (tactics-step-result-command-batches res)))
       (define (check-front f foes x y)
         (define batches (orders f foes))
         (check-equal? (sort (append-map tactical-command-batch-unit-tags batches) <)
                       (sort (map (lambda (u) (hash-ref u 'id)) defenders) <))
         (for ([b (in-list batches)])
           (check-true (< (d2 (tactical-command-batch-target-x b)
                               (tactical-command-batch-target-y b) x y) 6.0)
                       (format "camera ~a, frame ~a" camera f))))
       (define (check-objective f foes x y)
         (define batches (orders f foes))
         (define registry (tactics-engine-state-registry state))
         (define squad (hash-ref (squad-registry-squads registry) 'home-defense))
         (check-true (pair? batches) (format "orders for camera ~a, frame ~a" camera f))
         (check-true (< (d2 (squad-record-objective-x squad)
                             (squad-record-objective-y squad) x y) 6.0)
                     (format "objective for camera ~a, frame ~a" camera f)))
       (for ([f (in-range 9800 9900 8)]) (orders f '()))
       (check-front 9904 wave 32.0 66.0)
       (check-front 9936 (append poke wave) 32.0 66.0)
       ;; Workers leave the third. Its attackers can still kill the Hatchery.
       (check-front 9968 (append wave poke) 32.0 66.0)
       (check-front 10000 (append poke wave) 32.0 66.0)
       (check-front 10032 poke 69.0 36.0)
       (check-front 10064 (append wave poke) 32.0 66.0)
       ;; A new splash threat can still wipe the crowded line.
       ;; Micro can split here while the defense objective shifts.
       (check-objective 10096 (append (mk-many 'baneling 4 69 36 1.0) wave) 69.0 36.0)
       (check-front 10128 (append (mk-many 'mutalisk 14 30 62 2.0) poke) 69.0 36.0)
       (when (= (car camera) 60.0)
         (define close (mk-unit 'zergling 61 44))
         (check-true
          (for/or ([b (in-list (orders 10160 (cons close wave)))])
            (equal? (tactical-command-batch-target-tag b) (hash-ref close 'id)))))
       (define drop (hash-set (mk-unit 'medivac 68 35) 'cargo-space-taken 8))
       (check-objective 10256 (append wave (cons (hash-set drop 'cargo-space-taken 0) poke)) 32.0 66.0)
       (check-objective 10288 (append wave (cons drop poke)) 69.0 36.0)))

   (test-case "Stasis removes only unavailable fighters until they can act again"
     (define state (make-tactics-engine-state))
     (define owm (make-opponent-world-model 'Protoss))
     (define intent (make-default-macro-tactical-intent #:primary-objective-xy (cons 84.0 88.0)))
     (define foes (mk-many 'stalker 3 84 88 2.0))
     (define lings (mk-many 'zergling 12 79 88 1.5))
     (define support (mk-many 'hydralisk 4 77 88 1.0))
     (define (ids units) (sort (map (lambda (u) (hash-ref u 'tag)) units) <))
     (define frozen
       (for/list ([u (in-list lings)] [i (in-naturals)])
         (case (modulo i 4)
           [(0) (hash-set u 'buffs '(oracle-stasis-trap-target))]
           [(1) (hash-set u 'buffs '(stasis))]
           [(2) (hash-set u 'buff-ids '#(129))]
           [else (hash-set u 'buffs '(72))])))
     (define (step f units)
       (step-tactics-engine!
        state (build-frame-perception f units '() foes '() #:race 'Zerg) owm intent
        (make-default-fairplay-tactical-budget
         #:frame f #:cam-x 80.0 #:cam-y 88.0 #:assigned-control-groups (hasheq 'main-army 1))))
     (define (active result)
       (sort (append-map squad-view-unit-tags (tactics-step-result-squad-views result)) <))
     (define (ordered result)
       (append-map tactical-command-batch-unit-tags (tactics-step-result-command-batches result)))
     (define all (append lings support))
     (check-equal? (active (step 200 all)) (ids all))
     (define mixed (step 212 (append frozen support)))
     (check-equal? (active mixed) (ids support))
     (check-false (ormap (lambda (t) (memv t (ids lings))) (ordered mixed)))
     (define disabled (step 320 (cdr frozen)))
     (check-equal? (active disabled) '())
     (check-equal? (ordered disabled) '())
     ;; No elapsed-time assumption. One tag died, and an unrelated buff persists.
     (define ready (map (lambda (u) (hash-set u 'buff-ids '(57))) (cdr lings)))
     (define thawed (step 324 ready))
     (check-equal? (active thawed) (ids ready))
     (check-true (pair? (ordered thawed)))
     (check-false (squad-registry-owner-of (tactics-engine-state-registry state)
                                          (hash-ref (car lings) 'tag))))

   (test-case "A forward Observer checks the unseen natural before returning to escort"
     (define reg (make-squad-registry))
     (define owm (make-opponent-world-model 'Protoss))
     (define main (pad-belief-entry 'enemy-main 37.0 34.0 'confirmed-base 801 -9999 4100))
     (define nat (pad-belief-entry 'enemy-natural 65.0 30.0 'unscouted #f -9999 -9999))
     (set-opponent-world-model-pads! owm (list main nat))
     (define summary (mk-owm-summary 4777 'Protoss 8.0 700.0 (hasheq 'nexus 1 'gateway 2) 1))
     (set-opponent-world-model-last-summary! owm summary)
     (define obs (mk-unit 'observer 39 72 #:flying? #t))
     (define tag (hash-ref obs 'id))
     (define intent (make-default-macro-tactical-intent #:primary-objective-xy '(37.0 . 34.0)))
     (define (step f #:unit [u obs] #:robo [robo (mk-bldg 'robotics-facility 39 75)]
                   #:foes [foes '()] #:buildings [buildings '()])
       (step-squad-registry! reg
         (build-frame-perception f (list u (mk-unit 'stalker 41 138))
                                 (list (mk-bldg 'nexus 37 145) robo)
                                 foes buildings #:race 'Protoss)
         owm intent)
       (squad-registry-owner-of reg tag))
     (check-equal? (step 4777) 'recon-scout)
     (define sq (hash-ref (squad-registry-squads reg) 'recon-scout))
     (check-equal? (cons (squad-record-anchor-x sq) (squad-record-anchor-y sq)) '(65.0 . 30.0))
     (check-equal? (step 4920 #:unit (hash-set* obs 'x 50.0 'y 55.0)) 'recon-scout)
     (check-equal? (step 5100 #:unit (hash-set* obs 'x 62.0 'y 35.0)) 'detectors-support)
     (check-equal? (step 5120) 'detectors-support "Do not relaunch when the Observer passes the Robo")
     (reset-squad-registry! reg)
     (check-equal? (step 4777) 'recon-scout)
     (check-equal? (step 4785 #:foes (list (mk-unit 'zealot 41 144))) 'detectors-support)
     (check-equal? (step 6000) 'detectors-support)
     (reset-squad-registry! reg)
     (check-equal? (step 4777) 'recon-scout)
     (check-equal? (step 5400) 'detectors-support "A blocked route cannot hold the detector forever")
     (reset-squad-registry! reg)
     (check-equal? (step 4777 #:robo (mk-bldg 'robotics-facility 39 144)) 'detectors-support)
     (reset-squad-registry! reg)
     (check-equal? (step 4777 #:unit (hash-set obs 'y 141.0)
                        #:robo (mk-bldg 'robotics-facility 39 144)) 'detectors-support)
     (reset-squad-registry! reg)
     (check-equal? (step 4777 #:buildings (list (mk-bldg 'photon-cannon 63 33))) 'detectors-support)
     (reset-squad-registry! reg)
     (check-equal? (step 4777 #:foes (list (mk-unit 'observer 47 75 #:flying? #t))) 'detectors-support)
     (reset-squad-registry! reg)
     (set-opponent-world-model-last-summary! owm
       (struct-copy opponent-world-summary summary [requires-detection? #t]))
     (check-equal? (step 4777) 'detectors-support)
     (reset-squad-registry! reg)
     (set-opponent-world-model-last-summary! owm summary)
     (set-pad-belief-entry-state! nat 'confirmed-base)
     (check-equal? (step 4777) 'detectors-support)
     (reset-squad-registry! reg)
     (set-pad-belief-entry-state! nat 'confirmed-empty)
     (check-equal? (step 4777) 'detectors-support))

   (test-case "The forward detector gets a single scouting move, then a move back to its army"
     (define state (make-tactics-engine-state))
     (define owm (make-opponent-world-model 'Protoss))
     (define obs (mk-unit 'observer 39 72 #:flying? #t))
     (define army (mk-many 'stalker 5 41 145 1.0))
     (define buildings (list (mk-bldg 'nexus 37 145) (mk-bldg 'robotics-facility 39 70)))
     (define intent (make-default-macro-tactical-intent #:primary-objective-xy '(37.0 . 34.0)))
     (define (orders f u)
       (define fp (build-frame-perception f (cons u army) buildings '() '() #:race 'Protoss))
       (define budget
         (make-default-fairplay-tactical-budget
          #:frame f #:cam-x 37.0 #:cam-y 145.0
          #:assigned-control-groups (hasheq 'main-army 1 'home-defense 3 'detectors-support 7
                                            'recon-scout 9 'reinforce-staging 0)))
       (define result (step-tactics-engine! state fp owm intent budget))
       (filter (lambda (b) (memv (hash-ref obs 'id) (tactical-command-batch-unit-tags b)))
               (tactics-step-result-command-batches result)))
     (void (step-opponent-world-model!
            owm (hasheq 'frame 4777 'our-race 'Protoss 'enemy-race 'Protoss
                        'enemy-x 37.0 'enemy-y 34.0 'enemy-exp-x 65.0 'enemy-exp-y 30.0
                        'enemy-bldgs (list (mk-bldg 'nexus 37 34) (mk-bldg 'gateway 45 34)))))
     (define launch (append* (for/list ([f '(4777 4781 4785 4789)]) (orders f obs))))
     (check-equal? (map tactical-command-batch-squad-id launch) '(recon-scout))
     (check-equal? (map tactical-command-batch-kind launch) '(batch-move))
     (define move (car launch))
     (check-false (tactical-command-batch-queue? move))
     (check-true (< (d2 65.0 30.0 (tactical-command-batch-target-x move)
                         (tactical-command-batch-target-y move)) 3.0))
     (define back (orders 5252 (hash-set* obs 'x 65.0 'y 30.0)))
     (check-equal? (map tactical-command-batch-squad-id back) '(detectors-support))
     (check-true (< (d2 41.0 145.0 (tactical-command-batch-target-x (car back))
                         (tactical-command-batch-target-y (car back))) 10.0)))

   (test-case "A small ground army covers the gap between repeated attacks on its last base"
     (define state (make-tactics-engine-state))
     (define reg (tactics-engine-state-registry state))
     (define home (list (mk-bldg 'nexus 32 32) (mk-bldg 'photon-cannon 37 36) (mk-bldg 'gateway 38 34)))
     (define guards (mk-many 'zealot 3 37 36 1.0))
     (define tags (map (lambda (u) (hash-ref u 'tag)) guards))
     (define oracle (mk-unit 'oracle 37 39 #:flying? #t))
     (define army (append guards (list oracle) (mk-many 'probe 18 31 28 3.0)))
     (define intent (make-default-macro-tactical-intent #:timing-attack-ready? #t
                                                        #:primary-objective-xy '(140.0 . 120.0)
                                                        #:defend-bases-xy '((32.0 . 32.0))))
     (define scout (mk-unit 'zergling 69 51))
     (define (step f n #:extra [extra '()] #:homes [homes home] #:enemy [enemy 'zergling]
                   #:scout? [scout? #f])
       (define fp
         (build-frame-perception f (append army extra) homes
                                 (if scout? (list scout) (mk-many enemy n 40 35 1.5)) '()
                                 #:supply-used 32 #:supply-cap 50 #:race 'Protoss))
       (step-tactics-engine! state fp (mk-owm-summary f 'Zerg (* n 0.5) (* n 25)) intent))
     (define (guarding?)
       (andmap (lambda (tag) (eq? 'home-defense (squad-registry-owner-of reg tag))) tags))
     (define (waves)
       (step 8150 12)
       (step 8220 0)
       (check-false (guarding?) "An isolated attack still clears normally")
       (step 8670 10)
       (step 8682 0)
       (check-true (guarding?) "Keep nearby ground troops home immediately after the second wave"))
     (waves)
     (define orders
       (for*/list ([f (in-range 8732 8900 4)]
                   [b (in-list (tactics-step-result-command-batches (step f 0 #:scout? #t)))]
                   #:when (ormap (lambda (t) (memv t tags)) (tactical-command-batch-unit-tags b)))
         b))
     (check-true (guarding?))
     (check-not-eq? (squad-registry-owner-of reg (hash-ref oracle 'tag)) 'home-defense)
     (check-true (pair? orders))
     (for ([b (in-list orders)])
       (check-true (< (d2 (tactical-command-batch-target-x b) (tactical-command-batch-target-y b) 32.0 32.0)
                      12.0) "Orders keep the defenders near the base"))
     (step 9340 1)
     (step 9680 0)
     (check-false (guarding?) "A lone scout cannot renew the guard")
     (reset-tactics-engine-state! state)
     (waves)
     (step 8900 0 #:extra (mk-many 'zealot 5 35 35 1.0))
     (check-false (guarding?) "A replenished army can leave")
     (reset-tactics-engine-state! state)
     (waves)
     (step 8900 0 #:homes (cons (mk-bldg 'nexus 54 32) home))
     (check-false (guarding?) "The last-base guard ends once the natural finishes")
     (reset-tactics-engine-state! state)
     (step 8150 8 #:enemy 'drone)
     (step 8670 10)
     (step 8890 0)
     (check-false (guarding?) "Workers do not count as an earlier combat wave"))

   (test-case "A sweep checks a remembered base through fog before leaving for another pad"
     (define target '(142.5 . 33.5))
     (define homes (list (mk-bldg 'orbital-command 32 134)))
     (define intent
       (make-default-macro-tactical-intent #:posture 'counter-timing
                                          #:primary-objective-xy target
                                          #:defend-bases-xy '((32.0 . 134.0))))
     (define army (mk-many 'marauder 52 102 66 2.0))
     (define scout (mk-unit 'marine 129.5 33.5))
     (define reg (make-squad-registry))
     (define visits (squad-registry-visited-sweep-pads reg))
     (define owm (make-opponent-world-model 'Terran))
     (set-opponent-world-model-pads!
      owm (list (pad-belief-entry 'enemy-main (car target) (cdr target) 'confirmed-base #f -9999 29000)
                (pad-belief-entry 'enemy-third 147.0 120.0 'unscouted #f -9999 -9999)))
     (set-opponent-world-model-pads-initialized?! owm #t)
     (set-opponent-world-model-last-summary! owm (mk-owm-summary 30000 'Terran 0 0 (hasheq 'command-center 1) 1))
     (define (step frame x vis [buildings '()])
       (define grids
         (hasheq 'visibility-grid vis
                 'visibility-ref (lambda (ix iy)
                                   (if (and (= ix 142) (= iy 33)) (or vis 2) 0))))
       (step-squad-registry! reg
                             (build-frame-perception frame (cons (hash-set scout 'x x) army) homes '() buildings
                                                     #:map-grids grids #:supply-used 198 #:supply-cap 200 #:race 'Terran)
                             owm intent)
       (squad-registry-sweep-target reg))
     (step 30000 116.0 1)
     (check-equal? (step 30460 129.5 1) target "Passing within 13 tiles cannot reveal the base")
     (check-equal? (step 30500 136.5 1) target "A unit below a cliff still lacks vision")
     (check-not-equal? (step 30540 136.5 2) target "Move on immediately once the pad is visibly empty")
     (check-true (sweep-pad-cleared? visits (car target) (cdr target) 30540))
     (define rebuilt (mk-bldg 'command-center (car target) (cdr target)))
     (step 30580 136.5 2 (list rebuilt))
     (check-false (sweep-pad-cleared? visits (car target) (cdr target) 30580))
     (check-equal? (step 30620 129.5 1 (list (hash-set rebuilt 'display-type 2))) target
                   "A rebuilt base under fog needs another visit on this pass")
     (set! reg (make-squad-registry))
     (set! visits (squad-registry-visited-sweep-pads reg))
     (step 30000 116.0 #f)
     (check-equal? (step 30460 129.5 #f) target "Missing visibility data cannot grant map-wide sight")
     (check-not-equal? (step 30920 129.5 #f) target "An unreachable target still rotates out")
     (check-false (sweep-pad-cleared? visits (car target) (cdr target) 30920)
                  "A timeout cannot certify an empty base"))

   ;; --------------------------------------------------------------------------
   ;; 1. #5188634 Winning-Tie Endgame Closeout & Static Defense Non-Reset
   ;; --------------------------------------------------------------------------
   (test-case "W63-P1-3 (#5188634): Static structures/Turrets (vis-enemy-mobile-sup < 6.0) do NOT reset overwhelming-sweep-frames and main-army routes directly onto enemy OCs"
     (define reg (make-squad-registry))
     (define t-ths (list (mk-bldg 'orbital-command 32.0 32.0)
                         (mk-bldg 'orbital-command 54.0 32.0)))
     (define tanks-6 (mk-many 'siege-tank-sieged 6 86.0 65.0 1.2))
     (define bio-37 (append (mk-many 'marine 25 94.0 70.0 1.8)
                            (mk-many 'marauder 12 93.0 69.0 1.5)))
     (define army-43 (append tanks-6 bio-37))
     (for ([u (in-list army-43)])
       (hash-set! (squad-registry-tag-owner reg) (hash-ref u 'id) 'main-army))
     (define intent
       (make-default-macro-tactical-intent #:posture 'macro
                                           #:primary-objective-xy '(132.0 . 118.0)
                                           #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
     (define owm
       (struct-copy opponent-world-summary
                    (mk-owm-summary 53500 'Terran 0.0 0.0 (hasheq 'orbital-command 2) 2)
                    [confirmed-bases 2]))
     ;; Tick 1 (f=53500): 2 OCs + 3 Missile Turrets visible, 0 mobile enemy army
     (define e-bldgs-1
       (list (mk-bldg 'orbital-command 132.0 118.0)
             (mk-bldg 'orbital-command 148.0 134.0)
             (mk-bldg 'missile-turret 128.0 116.0 #:hp 250.0)
             (mk-bldg 'missile-turret 134.0 114.0 #:hp 250.0)
             (mk-bldg 'missile-turret 146.0 130.0 #:hp 250.0)))
     (step-squad-registry! reg
                           (build-frame-perception 53500 (append (mk-many 'scv 40 34.0 34.0 2.0) army-43)
                                                   t-ths '() e-bldgs-1
                                                   #:supply-used 196 #:supply-cap 200 #:race 'Terran)
                           owm intent)
     (define sweep-since-1 (hash-ref (squad-registry-visited-sweep-pads reg) 'overwhelming-sweep-since #f))
     (check-equal? sweep-since-1 53500 "W63-P1-3: overwhelming-sweep-since starts at f=53500 with static Turrets only")

     ;; Tick 2 (f=54000, +500f >= 448f): Add more static defense (PhotonCannons, SpineCrawlers, SporeCrawlers, empty Bunkers)
     ;; with 0 mobile army -> MUST NOT reset overwhelming-sweep-since!
     (define e-bldgs-2
       (append e-bldgs-1
               (list (mk-bldg 'photon-cannon 130.0 120.0 #:hp 150.0 #:sh 150.0)
                     (mk-bldg 'photon-cannon 136.0 120.0 #:hp 150.0 #:sh 150.0)
                     (mk-bldg 'spine-crawler 131.0 122.0 #:hp 300.0)
                     (mk-bldg 'spore-crawler 133.0 122.0 #:hp 400.0)
                     (mk-bldg 'bunker 129.0 118.0 #:hp 400.0 #:cargo 0)
                     (mk-bldg 'bunker 135.0 118.0 #:hp 400.0 #:cargo 0))))
     (define-values (svs-2 _nd2 _hb2)
       (step-squad-registry! reg
                             (build-frame-perception 54000 (append (mk-many 'scv 40 34.0 34.0 2.0) army-43)
                                                     t-ths '() e-bldgs-2
                                                     #:supply-used 196 #:supply-cap 200 #:race 'Terran)
                             owm intent))
     (check-equal? (hash-ref (squad-registry-visited-sweep-pads reg) 'overwhelming-sweep-since #f)
                   53500
                   "W63-P1-3: Static structures (Turrets/Cannons/Spines/Spores/empty Bunkers) do NOT reset overwhelming-sweep-since")
     (define tmeta-2 (hash-ref (squad-registry-tether-map reg) 0 (hasheq)))
     (check-true (hash-ref tmeta-2 'winning-endgame-sweep-active? #f)
                 "W63-P1-3: winning-endgame-sweep-active? activates cleanly")
     (check-true (hash-ref tmeta-2 'zero-army-endgame-cleanup? #f)
                 "W63-P1-3: zero-army-endgame-cleanup? activates cleanly")
     (define msv-2 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-2))
     (check-equal? (squad-view-state msv-2) 'commit
                   "W63-P1-3 (#5188634): main-army forces 'commit during closeout")
     (define msq-2 (hash-ref (squad-registry-squads reg) 'main-army))
     (check-true (< (d2 (squad-record-objective-x msq-2) (squad-record-objective-y msq-2) 132.0 118.0) 6.0)
                 "W63-P1-3 (#5188634): Ground main-army objective routes DIRECTLY onto enemy OC @(132, 118) without Tank-centroid cap")

     ;; Fogged known enemy OC/Barracks test: when 0 enemies visible, route directly onto known OWM OC/Barracks
     ;; BEFORE closer empty expansion pads!
     (define reg-fog (make-squad-registry))
     (for ([u (in-list army-43)])
       (hash-set! (squad-registry-tag-owner reg-fog) (hash-ref u 'id) 'main-army))
     (define owm-fog (make-opponent-world-model 'Terran))
     (set-opponent-world-model-last-summary! owm-fog (mk-owm-summary 54000 'Terran 0.0 0.0 (hasheq 'orbital-command 1 'barracks 1) 1))
     ;; Known enemy OC at (150, 140), while an empty closer pad sits at (105, 80)
     (hash-set! (opponent-world-model-known-bldgs owm-fog) 8801
                (tracked-enemy-bldg 8801 'orbital-command 'orbital-command 150.0 140.0 1500.0 1.0 0 0 0 #t #f 52000 52000 0))
     (set-opponent-world-model-pads!
      owm-fog
      (list (pad-belief-entry 'enemy-third 105.0 80.0 'unscouted #f -9999 -9999)
            (pad-belief-entry 'enemy-main 150.0 140.0 'confirmed-base 8801 -9999 52000)))
     (for ([f '(53500 53700)])
       (step-squad-registry! reg-fog
                             (build-frame-perception f (append (mk-many 'scv 40 34.0 34.0 2.0) army-43)
                                                     t-ths '() '()
                                                     #:supply-used 196 #:supply-cap 200 #:race 'Terran)
                             owm-fog intent))
     (define msq-fog (hash-ref (squad-registry-squads reg-fog) 'main-army))
     (check-true (< (d2 (squad-record-objective-x msq-fog) (squad-record-objective-y msq-fog) 150.0 140.0) 6.0)
                 "W63-P1-3: Fogged closeout routes ground main-army directly onto known enemy OC @(150, 140) before empty closer pad"))

   ;; --------------------------------------------------------------------------
   ;; 2. Zerg CG 2 Runby Activation (3+ base Zerg >= 45 combat supply)
   ;; --------------------------------------------------------------------------
   (test-case "W63-P1-3: 3-base Zerg (>=45 combat sup, unbreached) reliably dispatches harass-prong-a runby even with forward scout outlier & increments cg2-runby-dispatches"
     (define z-ths (list (mk-bldg 'hive 32.0 32.0 #:hp 2500.0)
                         (mk-bldg 'hatchery 52.0 32.0 #:hp 1500.0)
                         (mk-bldg 'hatchery 32.0 62.0 #:hp 1500.0)))
     (define e-bldgs (list (mk-bldg 'orbital-command 155.0 155.0)
                           (mk-bldg 'orbital-command 130.0 152.0)
                           (mk-bldg 'orbital-command 152.0 105.0)))
     (define e-units (append (mk-many 'marine 12 130.0 146.0 2.0)
                             (mk-many 'scv 12 152.0 103.0 1.5)))
     (define owm-z (make-opponent-world-model 'Terran))
     (set-opponent-world-model-last-summary! owm-z (mk-owm-summary 11000 'Terran 58.0 2200.0 (hasheq 'orbital-command 3) 3))
     (define intent-z
       (make-default-macro-tactical-intent #:posture 'macro #:harass-enabled? #t
                                           #:primary-objective-xy '(155.0 . 155.0)
                                           #:defend-bases-xy '((32.0 . 32.0) (52.0 . 32.0) (32.0 . 62.0))))

     ;; (a) 60-sup Zerg army (20 Roaches + 16 Zerglings + 8 Banelings + 1 forward outlier Ling 28t ahead!)
     ;; All freshly assigned to main-army on same frame (testing both single-seed outlier fix & tenure bypass!)
     (define reg-z1 (make-squad-registry))
     (define z-roaches (mk-many 'roach 20 68.0 68.0 2.0))       ; 40 sup
     (define z-lings (mk-many 'zergling 16 66.0 66.0 1.8))      ; 8 sup
     (define z-banes (mk-many 'baneling 8 67.0 67.0 1.5))       ; 4 sup
     (define z-scout-outlier (mk-unit 'zergling 96.0 86.0))     ; 1 forward outlier >28t closer to enemy 3rd!
     (define z-army1 (append z-roaches z-lings z-banes (list z-scout-outlier)))
     (for ([u (in-list z-army1)])
       (hash-set! (squad-registry-tag-owner reg-z1) (hash-ref u 'id) 'main-army)
       (hash-set! (squad-registry-tag-assigned-frame reg-z1) (hash-ref u 'id) 11000))
     (define-values (svs-z1 _ndz1 _hbz1)
       (step-squad-registry! reg-z1
                             (build-frame-perception 11000 (append (mk-many 'drone 60 34.0 34.0 2.5) z-army1)
                                                     z-ths e-units e-bldgs
                                                     #:supply-used 113 #:supply-cap 160 #:race 'Zerg)
                             owm-z intent-z))
     (define hp-z1 (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-a)) svs-z1))
     (check-not-false hp-z1
                      "W63-P1-3: 3-base Zerg (>=45 combat sup) dispatches non-empty harass-prong-a despite forward outlier & fresh tenure")
     (check-true (>= (length (squad-view-unit-tags hp-z1)) 6)
                 "W63-P1-3: Zergling/Baneling runby peels >=6 units")
     (check-true (>= (hash-ref (squad-registry-dispatch-counts reg-z1) 'cg2-runby-dispatches 0) 1)
                 "W63-P1-3: squad-registry-dispatch-counts increments 'cg2-runby-dispatches cleanly")
     (check-true (>= (hash-ref (hash-ref (squad-registry-tether-map reg-z1) 0 (hasheq)) 'cg2-runby-dispatches 0) 1)
                 "W63-P1-3: tether-map[0] publishes 'cg2-runby-dispatches >= 1 for Lane 1 telemetry")

     ;; Anti-air towers should not turn a light Marine screen into a retreat.
     (define arrived
       (for/list ([u (in-list z-army1)] [i (in-naturals)])
         (if (memv (hash-ref u 'id) (squad-view-unit-tags hp-z1))
             (hash-set* u 'x (+ 150.0 (* 0.5 (modulo i 4))) 'y 104.0)
             u)))
     (define workers (mk-many 'drone 60 34.0 34.0 2.5))
     (define marines (mk-many 'marine 5 153.0 105.0 1.0))
     (define (raid-orders frame defense guards)
       (define-values (views _n _h)
         (step-squad-registry!
          reg-z1
          (build-frame-perception frame (append workers arrived) z-ths (append e-units guards)
                                  (append defense e-bldgs)
                                  #:supply-used 113 #:supply-cap 160 #:race 'Zerg)
          owm-z intent-z))
       (define raiders (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-a)) views))
       (define meta (hash-ref (squad-registry-tether-map reg-z1) 0))
       (list (and raiders (squad-view-state raiders))
             (and (memq 'harass-prong-a (hash-ref meta 'harass-worker-priority-sids '())) #t)))
     (define towers (list (mk-bldg 'missile-turret 147.0 102.0)
                          (mk-bldg 'missile-turret 155.0 101.0)))
     (check-equal? (raid-orders 11040 '() marines) '(commit #t))
     (check-equal? (raid-orders 11048 towers marines) '(commit #t))
     (check-equal? (raid-orders 11056 (list (mk-bldg 'planetary-fortress 144.0 104.0)) '())
                   '(retreat #f))

     ;; (b) 3-base Zerg with pure Roaches (24 Roaches = 48 sup, 0 Zerglings) peels >=4 Roaches!
     (define reg-z2 (make-squad-registry))
     (define z-roaches-24 (mk-many 'roach 24 68.0 68.0 2.0))
     (for ([u (in-list z-roaches-24)])
       (hash-set! (squad-registry-tag-owner reg-z2) (hash-ref u 'id) 'main-army)
       (hash-set! (squad-registry-tag-assigned-frame reg-z2) (hash-ref u 'id) 11000))
     (define-values (svs-z2 _ndz2 _hbz2)
       (step-squad-registry! reg-z2
                             (build-frame-perception 11000 (append (mk-many 'drone 60 34.0 34.0 2.5) z-roaches-24)
                                                     z-ths e-units e-bldgs
                                                     #:supply-used 108 #:supply-cap 160 #:race 'Zerg)
                             owm-z intent-z))
     (define hp-z2 (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-a)) svs-z2))
     (check-not-false hp-z2 "W63-P1-3: 3-base Zerg with 48 sup pure Roaches dispatches harass-prong-a")
     (check-true (>= (length (squad-view-unit-tags hp-z2)) 4)
                 "W63-P1-3: Pure Roach runby peels >=4 Roaches")
     (check-true (>= (hash-ref (squad-registry-dispatch-counts reg-z2) 'cg2-runby-dispatches 0) 1)
                 "W63-P1-3: Pure Roach runby increments 'cg2-runby-dispatches")

     ;; (c) Negative guard: Active home breach blocks Zerg harass-prong-a dispatch!
     (define reg-z3 (make-squad-registry))
     (for ([u (in-list z-army1)])
       (hash-set! (squad-registry-tag-owner reg-z3) (hash-ref u 'id) 'main-army))
     (define home-raiders (mk-many 'hellion 8 54.0 34.0 1.5))
     (define-values (svs-z3 _ndz3 hb-z3)
       (step-squad-registry! reg-z3
                             (build-frame-perception 11000 (append (mk-many 'drone 60 34.0 34.0 2.5) z-army1)
                                                     z-ths (append e-units home-raiders) e-bldgs
                                                     #:supply-used 113 #:supply-cap 160 #:race 'Zerg)
                             owm-z intent-z))
     (check-true hb-z3 "W63-P1-3 negative guard: Home raiders trigger home-breach?")
     (check-false (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-a)) svs-z3)
                  "W63-P1-3 negative guard: Active home breach suppresses Zerg harass-prong-a dispatch"))

   ;; --------------------------------------------------------------------------
   ;; 3. Midgame Off-Base Drip-Feed Cohesion Guard (#5189677, #5190008)
   ;; --------------------------------------------------------------------------
   (test-case "W63-P1-3 (#5189677/#5190008): Off-base fragmented main-army (<0.70 local supply ratio) holds 'stage to muster before engaging Blink Stalkers, then commits once grouped"
     (define z-ths (list (mk-bldg 'hatchery 32.0 32.0 #:hp 1500.0)
                         (mk-bldg 'hatchery 52.0 32.0 #:hp 1500.0)))
     (define intent-df
       (make-default-macro-tactical-intent #:posture 'macro
                                           #:primary-objective-xy '(140.0 . 140.0)
                                           #:defend-bases-xy '((32.0 . 32.0) (52.0 . 32.0))))
     (define owm-df (mk-owm-summary 10500 'Protoss 42.0 1800.0 (hasheq 'nexus 2 'gateway 4) 2))
     ;; Blink Stalker ball (10 Stalkers = 20 sup) at (110, 110)
     (define e-stalkers (mk-many 'stalker 10 110.0 110.0 1.8))
     (define e-nx (list (mk-bldg 'nexus 140.0 140.0 #:hp 1000.0 #:sh 1000.0)))

     ;; (a) Fragmented off-base army: 5 lead Roaches (10 sup) @(98, 98) (~17t from Stalkers) +
     ;;     14 trailing Roaches (28 sup) @(78, 78) (>25t behind!) -> local front ratio = 10/38 = 0.26 < 0.70!
     (define reg-df (make-squad-registry))
     (define lead-5 (mk-many 'roach 5 98.0 98.0 1.2))
     (define trail-14 (mk-many 'roach 14 78.0 78.0 1.8))
     (define all-df (append lead-5 trail-14))
     (for ([u (in-list all-df)])
       (hash-set! (squad-registry-tag-owner reg-df) (hash-ref u 'id) 'main-army))
     (define sq-df (hash-ref (squad-registry-squads reg-df) 'main-army))
     (set-squad-record-state! sq-df 'commit)
     (set-squad-record-state-entered-frame! sq-df 10400)
     (define-values (svs-frag _ndf1 _hbf1)
       (step-squad-registry! reg-df
                             (build-frame-perception 10500 (append (mk-many 'drone 44 34.0 34.0 2.0) all-df)
                                                     z-ths e-stalkers e-nx
                                                     #:supply-used 82 #:supply-cap 110 #:race 'Zerg)
                             owm-df intent-df))
     (define msv-frag (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-frag))
     (check-not-false msv-frag)
     (check-equal? (squad-view-state msv-frag) 'stage
                   "W63-P1-3 (#5190008): Fragmented off-base main-army (<0.70 front ratio) holds 'stage to muster instead of drip-feeding into Blink Stalkers")

     ;; (a2) Off-base main-army (6 Stalkers = 12 sup) @(98, 98) with trailing reinforce-staging wave (8 Stalkers = 16 sup) @(74, 74)
     ;;      (>33t behind, local front ratio = 12/28 = 0.43 < 0.70) facing 10 Blink Stalkers @(110, 110) -> holds 'stage!
     (define reg-tr (make-squad-registry))
     (define p-ths (list (mk-bldg 'nexus 32.0 32.0 #:hp 1000.0 #:sh 1000.0)
                         (mk-bldg 'nexus 52.0 32.0 #:hp 1000.0 #:sh 1000.0)))
     (define main-6s (mk-many 'stalker 6 98.0 98.0 1.2))
     (define reinf-8s (mk-many 'stalker 8 74.0 74.0 1.5))
     (for ([u (in-list main-6s)])
       (hash-set! (squad-registry-tag-owner reg-tr) (hash-ref u 'id) 'main-army))
     (for ([u (in-list reinf-8s)])
       (hash-set! (squad-registry-tag-owner reg-tr) (hash-ref u 'id) 'reinforce-staging))
     (define sq-tr (hash-ref (squad-registry-squads reg-tr) 'main-army))
     (set-squad-record-state! sq-tr 'commit)
     (set-squad-record-state-entered-frame! sq-tr 10400)
     (define-values (svs-tr _ndtr _hbtr)
       (step-squad-registry! reg-tr
                             (build-frame-perception 10500 (append (mk-many 'probe 44 34.0 34.0 2.0) main-6s reinf-8s)
                                                     p-ths e-stalkers e-nx
                                                     #:supply-used 72 #:supply-cap 110 #:race 'Protoss)
                             owm-df intent-df))
     (define msv-tr (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-tr))
     (check-not-false msv-tr)
     (check-true (not (eq? (squad-view-state msv-tr) 'commit))
                 "W63-P1-3 (#5189677): Off-base main-army with trailing >14t reinforce-staging wave does NOT drip-feed 'commit into Blink Stalkers")

     ;; (b) Cohesive off-base army: all 19 Roaches (38 sup) grouped within <=5t @(97, 97) -> ratio = 1.0 >= 0.70 -> commits!
     (define reg-coh (make-squad-registry))
     (define grouped-19 (mk-many 'roach 19 97.0 97.0 2.0))
     (for ([u (in-list grouped-19)])
       (hash-set! (squad-registry-tag-owner reg-coh) (hash-ref u 'id) 'main-army))
     (define sq-coh (hash-ref (squad-registry-squads reg-coh) 'main-army))
     (set-squad-record-state! sq-coh 'stage)
     (set-squad-record-state-entered-frame! sq-coh 10400)
     (define-values (svs-coh _ndf2 _hbf2)
       (step-squad-registry! reg-coh
                             (build-frame-perception 10500 (append (mk-many 'drone 44 34.0 34.0 2.0) grouped-19)
                                                     z-ths e-stalkers e-nx
                                                     #:supply-used 82 #:supply-cap 110 #:race 'Zerg)
                             owm-df intent-df))
     (define msv-coh (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-coh))
     (check-not-false msv-coh)
     (check-equal? (squad-view-state msv-coh) 'commit
                   "W63-P1-3: Once grouped (>=0.70 local front supply ratio), cohesive main-army commits cleanly")

     ;; (c) Negative guard: Home defense stays completely unblocked!
     (define reg-hd (make-squad-registry))
     (define hd-lead (mk-many 'roach 8 54.0 34.0 1.2))
     (define hd-trail (mk-many 'roach 12 34.0 34.0 1.5))
     (define hd-all (append hd-lead hd-trail))
     (for ([u (in-list hd-all)])
       (hash-set! (squad-registry-tag-owner reg-hd) (hash-ref u 'id) 'main-army))
     (define e-home-stalkers (mk-many 'stalker 8 58.0 34.0 1.5))
     (define-values (svs-hd _ndhd hb-hd)
       (step-squad-registry! reg-hd
                             (build-frame-perception 10500 (append (mk-many 'drone 44 34.0 34.0 2.0) hd-all)
                                                     z-ths e-home-stalkers e-nx
                                                     #:supply-used 84 #:supply-cap 110 #:race 'Zerg)
                             owm-df intent-df))
     (check-true hb-hd "W63-P1-3 negative guard: Home breach detected")
     (define hd-committed?
       (for/or ([sv (in-list svs-hd)])
         (and (memq (squad-view-id sv) '(home-defense main-army))
              (eq? (squad-view-state sv) 'commit))))
     (check-true hd-committed?
                 "W63-P1-3 negative guard: Home defense commits immediately without off-base drip-feed hold"))

   ;; --------------------------------------------------------------------------
   ;; 4. W64-P1-4: 2-Base Midgame Zerg >=36 Supply Non-Mutalisk CG 2 Flank & OWM Counts
   ;; --------------------------------------------------------------------------
   (test-case "W64-P1-4 (#5190053): 2-base Zerg >=36 army supply promotes non-Mutalisk Ling/Roach/Baneling pack to cg2, increments cg2-runby-dispatches, and publishes owm-enemy-unit-counts"
     (define z-ths-2b (list (mk-bldg 'lair 32.0 32.0 #:hp 2000.0)
                            (mk-bldg 'hatchery 52.0 32.0 #:hp 1500.0)))
     (define e-bldgs-2b (list (mk-bldg 'nexus 155.0 155.0 #:hp 1000.0 #:sh 1000.0)
                              (mk-bldg 'nexus 132.0 152.0 #:hp 1000.0 #:sh 1000.0)))
     (define e-units-2b (append (mk-many 'stalker 8 118.0 118.0 1.8)
                                (mk-many 'probe 12 132.0 150.0 1.5)))
     (define owm-2b (make-opponent-world-model 'Protoss))
     (set-opponent-world-model-last-summary!
      owm-2b
      (struct-copy opponent-world-summary
                   (mk-owm-summary 8500 'Protoss 42.0 1900.0 (hasheq 'nexus 2 'gateway 4) 2)
                   [known-unit-counts (hasheq 'colossus 2 'stalker 8 'tempest 1)]))
     (define intent-2b
       (make-default-macro-tactical-intent #:posture 'macro #:harass-enabled? #t
                                           #:primary-objective-xy '(155.0 . 155.0)
                                           #:defend-bases-xy '((32.0 . 32.0) (52.0 . 32.0))))

     ;; (a) 2-base Zerg at 38 combat supply (11 Roaches + 16 Zerglings + 4 Hydralisks, 0 Mutalisks)
     (define reg-2b (make-squad-registry))
     (define z-38 (append (mk-many 'roach 11 64.0 64.0 1.8)      ; 22 sup
                          (mk-many 'zergling 16 63.0 63.0 1.6)   ; 8 sup
                          (mk-many 'hydralisk 4 65.0 65.0 1.2))) ; 8 sup -> 38 total
     (for ([u (in-list z-38)])
       (hash-set! (squad-registry-tag-owner reg-2b) (hash-ref u 'id) 'main-army)
       (hash-set! (squad-registry-tag-assigned-frame reg-2b) (hash-ref u 'id) 8500))
     (define-values (svs-2b _nd2b _hb2b)
       (step-squad-registry! reg-2b
                             (build-frame-perception 8500 (append (mk-many 'drone 44 34.0 34.0 2.0) z-38)
                                                     z-ths-2b e-units-2b e-bldgs-2b
                                                     #:supply-used 82 #:supply-cap 110 #:race 'Zerg)
                             owm-2b intent-2b))
     (define hp-2b (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-a)) svs-2b))
     (check-not-false hp-2b "W64-P1-4: 2-base Zerg >=36 combat supply promotes non-Mutalisk Ling/Roach pack to harass-prong-a (cg2)")
     (check-true (>= (squad-view-supply hp-2b) 6.0)
                 "W64-P1-4: Promoted Zerg cg2 flank pack carries >=6.0 supply")
     (check-true (>= (hash-ref (squad-registry-dispatch-counts reg-2b) 'cg2-runby-dispatches 0) 1)
                 "W64-P1-4: Zerg cg2 flank promotion increments 'cg2-runby-dispatches")
     (define tm-2b (hash-ref (squad-registry-tether-map reg-2b) 0 (hasheq)))
     (define owm-uc-2b (hash-ref tm-2b 'owm-enemy-unit-counts (hasheq)))
     (check-equal? (hash-ref owm-uc-2b 'colossus 0) 2
                   "W64-P1-4: tether-map[0] publishes OWM enemy Colossus count for Viking landing guard")
     (check-equal? (hash-ref owm-uc-2b 'tempest 0) 1
                   "W64-P1-4: tether-map[0] publishes OWM enemy Tempest count for Viking landing guard")

     ;; (b) 2-base Zerg at 36 supply mixed Ling/Bane/Roach (12 Roaches + 12 Lings + 12 Banes -> 36 sup)
     (define reg-mix (make-squad-registry))
     (define z-36-mix (append (mk-many 'roach 12 64.0 64.0 1.8)
                              (mk-many 'zergling 12 63.0 63.0 1.6)
                              (mk-many 'baneling 12 65.0 65.0 1.5)))
     (for ([u (in-list z-36-mix)])
       (hash-set! (squad-registry-tag-owner reg-mix) (hash-ref u 'id) 'main-army)
       (hash-set! (squad-registry-tag-assigned-frame reg-mix) (hash-ref u 'id) 8500))
     (define-values (svs-mix _ndm _hbm)
       (step-squad-registry! reg-mix
                             (build-frame-perception 8500 (append (mk-many 'drone 44 34.0 34.0 2.0) z-36-mix)
                                                     z-ths-2b e-units-2b e-bldgs-2b
                                                     #:supply-used 80 #:supply-cap 110 #:race 'Zerg)
                             owm-2b intent-2b))
     (define hp-mix (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-a)) svs-mix))
     (check-not-false hp-mix "W64-P1-4: 2-base Zerg at exact 36-sup Ling/Bane/Roach promotes harass-prong-a")
     (check-true (>= (hash-ref (squad-registry-dispatch-counts reg-mix) 'cg2-runby-dispatches 0) 1))

     ;; (c) Negative guard: <36 combat supply (30 sup) does NOT promote cg2
     (define reg-low (make-squad-registry))
     (define z-30 (append (mk-many 'roach 10 64.0 64.0 1.8)
                          (mk-many 'zergling 20 63.0 63.0 1.6)))
     (for ([u (in-list z-30)])
       (hash-set! (squad-registry-tag-owner reg-low) (hash-ref u 'id) 'main-army))
     (define-values (svs-low _ndl _hbl)
       (step-squad-registry! reg-low
                             (build-frame-perception 8500 (append (mk-many 'drone 44 34.0 34.0 2.0) z-30)
                                                     z-ths-2b e-units-2b e-bldgs-2b
                                                     #:supply-used 74 #:supply-cap 110 #:race 'Zerg)
                             owm-2b intent-2b))
     (check-false (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-a)) svs-low)
                  "W64-P1-4 negative guard: 2-base Zerg <36 combat supply holds main-army intact"))

   (test-case "A forward group forms without drawing in its trailing combatant"
     (define reg (make-squad-registry))
     (define lead (mk-many 'roach 7 104 104 0.6))
     (define tail (mk-unit 'roach 84 104))
     (define intent
       (make-default-macro-tactical-intent
        #:posture 'macro #:harass-enabled? #f
        #:primary-objective-xy '(145.0 . 104.0)
        #:defend-bases-xy '((32.0 . 32.0))))
     (step-squad-registry!
      reg
      (build-frame-perception 9800 (cons tail (append lead (mk-many 'drone 44 34 34 2.0)))
                              (list (mk-bldg 'hatchery 32 32))
                              (mk-many 'marine 12 115 104 1.5)
                              (list (mk-bldg 'command-center 145 104))
                              #:supply-used 60 #:supply-cap 100 #:race 'Zerg)
      (mk-owm-summary 9800 'Terran 44.0 1900.0 (hasheq 'command-center 3) 3)
      intent)
     (for ([u (in-list lead)])
       (check-eq? (squad-registry-owner-of reg (hash-ref u 'id)) 'main-army))
     (check-eq? (squad-registry-owner-of reg (hash-ref tail 'id)) 'reinforce-staging))

   (test-case "A moving convoy can stretch without turning home on a clear approach"
     (define (exercise mode)
       (define state (make-tactics-engine-state))
       (define reg (tactics-engine-state-registry state))
       (define homes (list (mk-bldg 'hatchery 32 32) (mk-bldg 'hatchery 52 32)))
       (define drones (mk-many 'drone 44 34 34 2.0))
       (define main (mk-many 'roach 14 120 104 0.5))
       (define rear (mk-many 'roach 20 66 68 1.0))
       (define enemies (mk-many 'marine 12 131 104 1.5))
       (define production (list (mk-bldg 'command-center 145 104)))
       (define intent
         (make-default-macro-tactical-intent
          #:posture 'macro #:harass-enabled? #f
          #:primary-objective-xy '(145.0 . 104.0)
          #:defend-bases-xy '((32.0 . 32.0) (52.0 . 32.0))))
       (define sq (hash-ref (squad-registry-squads reg) 'reinforce-staging))
       (define (step frame wave [attackers enemies])
         (define result
           (step-tactics-engine!
            state
            (build-frame-perception frame (append drones main wave)
                                    homes attackers production
                                    #:supply-used (+ 72 (* 2 (length wave)))
                                    #:supply-cap 160 #:race 'Zerg)
            (mk-owm-summary frame 'Terran 44.0 1900.0 (hasheq 'command-center 3) 3)
            intent
            (make-default-fairplay-tactical-budget
             #:frame frame #:cam-x 120.0 #:cam-y 104.0
             #:assigned-control-groups (hasheq 'main-army 1 'reinforce-staging 3))))
         (for/list ([b (in-list (tactics-step-result-command-batches result))]
                    #:when (eq? (tactical-command-batch-squad-id b) 'reinforce-staging))
           (tactical-command-batch-target-x b)))
       (step 9800 '())
       (define first-targets (step 9820 rear))
       (define x (squad-record-anchor-x sq))
       (define y (squad-record-anchor-y sq))
       (check-true (> x 90.0))
       (check-not-equal? first-targets '())
       ;; The two halves stretch just past the 7.7 tile launch radius.
       (for ([f '(9840 9860 9880 9900)] [spread '(7.5 8.0 7.5 8.0)]
             #:break (and (> f 9860) (not (eq? mode 'clear))))
         (define wave
           (for/list ([u (in-list rear)] [i (in-naturals)])
             (hash-set* u 'x (+ 76.0 (if (even? i) spread (- spread)))
                        'order-ability-id (if (< i (case mode [(withheld) 20] [(split) 10]
                                                           [(clear) 2] [else 0])) 0 16)
                        'order-target-x (if (eq? mode 'unrelated) 40.0 x)
                        'order-target-y y)))
         (define attackers
           (case mode
             [(blocked) (if (= f 9860) (append (mk-many 'marine 8 94 79 1.0) enemies) enemies)]
             [(breach) (if (= f 9860) (append (mk-many 'marine 20 34 32 1.0) enemies) enemies)]
             [else enemies]))
         (define orders (step f wave attackers))
         (cond
           [(or (= f 9840) (eq? mode 'clear))
            (check-true (> (squad-record-anchor-x sq) 90.0))
            (for ([target (in-list orders)]) (check-true (> target 90.0)))]
           [(eq? mode 'breach)
            (for ([u (in-list wave)])
              (check-eq? (squad-registry-owner-of reg (hash-ref u 'id)) 'home-defense))]
           [else
            (check-true (< (squad-record-anchor-x sq) 76.0))
            (check-not-equal? orders '())
            (for ([target (in-list orders)]) (check-true (< target 76.0)))])))
     (for-each exercise '(clear withheld split unrelated blocked breach)))

   (test-case "An arriving convoy cannot pull a distant reinforcement into a fight"
     (define state (make-tactics-engine-state))
     (define reg (tactics-engine-state-registry state))
     (define homes (list (mk-bldg 'hatchery 32 32) (mk-bldg 'hatchery 52 32)))
     (define drones (mk-many 'drone 44 34 34 2.0))
     (define main (mk-many 'roach 14 104 104 0.5))
     (define front (mk-many 'roach 7 97 104 0.6))
     (define rear (mk-unit 'roach 68 104))
     (define enemies (mk-many 'marine 12 115 104 1.5))
     (define production (list (mk-bldg 'command-center 145 104)))
     (define intent
       (make-default-macro-tactical-intent
        #:posture 'macro #:harass-enabled? #f
        #:primary-objective-xy '(145.0 . 104.0)
        #:defend-bases-xy '((32.0 . 32.0) (52.0 . 32.0))))
     (define (step frame reinforcements)
       (step-tactics-engine!
        state
        (build-frame-perception frame (append drones main reinforcements)
                                homes enemies production
                                #:supply-used (+ 72 (* 2 (length reinforcements)))
                                #:supply-cap 100 #:race 'Zerg)
        (mk-owm-summary frame 'Terran 44.0 1900.0 (hasheq 'command-center 3) 3)
        intent
        (make-default-fairplay-tactical-budget
         #:frame frame #:cam-x 104.0 #:cam-y 104.0
         #:assigned-control-groups (hasheq 'main-army 1))))
     (define (owner u) (squad-registry-owner-of reg (hash-ref u 'id)))
     (step 9800 '())
     (check-equal? (squad-record-state (hash-ref (squad-registry-squads reg) 'main-army))
                   'commit)
     ;; The distant Roach cannot supply the missing third member of a wave.
     (define partial (cons rear (take front 2)))
     (step 9812 partial)
     (for ([u (in-list partial)]) (check-eq? (owner u) 'reinforce-staging))
     ;; Seven arrivals hide the eighth in the staging squad's P80 spread.
     (define result (step 9824 (cons rear front)))
     (for ([u (in-list front)]) (check-eq? (owner u) 'main-army))
     (check-eq? (owner rear) 'reinforce-staging)
     (for ([b (in-list (tactics-step-result-command-batches result))]
           #:when (eq? (tactical-command-batch-squad-id b) 'main-army))
       (check-false (memv (hash-ref rear 'id) (tactical-command-batch-unit-tags b))))
     ;; The same tag can join a full wave once all three are in range.
     (step 10020 (append front (mk-many 'roach 2 98 104 0.5)
                         (list (hash-set rear 'x 98.0))))
     (check-eq? (owner rear) 'main-army))

   ;; --------------------------------------------------------------------------
   ;; 5. W64-P1-4: Off-Base Reinforcement Muster Outside <=14t Enemy Weapon Range
   ;; --------------------------------------------------------------------------
   (test-case "W64-P1-4 (#5190052/#5190053): Off-base reinforcement trickle regroups at safe muster anchor (>14t from enemy army) while cheese-commit and home-defense stay unblocked"
     (define p-ths (list (mk-bldg 'nexus 32.0 32.0 #:hp 1000.0 #:sh 1000.0)
                         (mk-bldg 'nexus 52.0 32.0 #:hp 1000.0 #:sh 1000.0)))
     (define intent-co
       (make-default-macro-tactical-intent #:posture 'macro
                                           #:primary-objective-xy '(145.0 . 145.0)
                                           #:defend-bases-xy '((32.0 . 32.0) (52.0 . 32.0))))
     (define owm-co (mk-owm-summary 9800 'Zerg 44.0 1900.0 (hasheq 'hatchery 3) 3))
     (define e-roaches (mk-many 'roach 10 112.0 112.0 1.5))
     (define e-hatch (list (mk-bldg 'hatchery 145.0 145.0 #:hp 1500.0)))

     ;; (a) Off-base main-army (6 Stalkers @(104, 104), 11.3t <= 14t from enemy Roaches!) +
     ;;     2-unit reinforcement trickle (2 Stalkers @(95, 95), 12.7t behind vanguard):
     ;;     Trickle MUST NOT merge directly into <=14t enemy fire, and muster anchor stays >=14.0t from enemy army!
     (define reg-rc (make-squad-registry))
     (define main-6 (mk-many 'stalker 6 104.0 104.0 1.0))
     (define reinf-2 (mk-many 'stalker 2 95.0 95.0 0.8))
     (for ([u (in-list main-6)]) (hash-set! (squad-registry-tag-owner reg-rc) (hash-ref u 'id) 'main-army))
     (for ([u (in-list reinf-2)]) (hash-set! (squad-registry-tag-owner reg-rc) (hash-ref u 'id) 'reinforce-staging))
     (define sq-mc (hash-ref (squad-registry-squads reg-rc) 'main-army))
     (set-squad-record-state! sq-mc 'commit)
     (set-squad-record-state-entered-frame! sq-mc 9700)
     (define-values (svs-rc _ndrc _hbrc)
       (step-squad-registry! reg-rc
                             (build-frame-perception 9800 (append (mk-many 'probe 44 34.0 34.0 2.0) main-6 reinf-2)
                                                     p-ths e-roaches e-hatch
                                                     #:supply-used 60 #:supply-cap 90 #:race 'Protoss)
                             owm-co intent-co))
     (define rsv-rc (findf (lambda (sv) (eq? (squad-view-id sv) 'reinforce-staging)) svs-rc))
     (check-not-false rsv-rc
                      "W64-P1-4: 2-Stalker reinforcement trickle does NOT merge into off-base main-army inside <=14t enemy fire")
     (check-true (not (eq? (squad-view-state rsv-rc) 'commit))
                 "W64-P1-4: Reinforce-staging holds in stage/regroup instead of committing directly into <=14t enemy fire")
     (define rsq-rc (hash-ref (squad-registry-squads reg-rc) 'reinforce-staging))
     (check-true (>= (d2 (squad-record-anchor-x rsq-rc) (squad-record-anchor-y rsq-rc) 112.0 112.0) 14.0)
                 "W64-P1-4: Off-base reinforcement muster anchor stays >=14.0t outside enemy army")

     ;; (b) Fragmented 12-sup off-base main-army (3 lead Stalkers @(104, 104) + 3 trailing Stalkers @(84, 84))
     ;;     triggers off-base drip-feed hold with safe muster anchor >=14.0t from enemy army!
     (define reg-sm (make-squad-registry))
     (define lead-3 (mk-many 'stalker 3 104.0 104.0 1.0))
     (define trail-3 (mk-many 'stalker 3 84.0 84.0 1.2))
     (for ([u (in-list (append lead-3 trail-3))])
       (hash-set! (squad-registry-tag-owner reg-sm) (hash-ref u 'id) 'main-army))
     (define sq-sm (hash-ref (squad-registry-squads reg-sm) 'main-army))
     (set-squad-record-state! sq-sm 'commit)
     (set-squad-record-state-entered-frame! sq-sm 9700)
     (define-values (svs-sm _ndsm _hbsm)
       (step-squad-registry! reg-sm
                             (build-frame-perception 9800 (append (mk-many 'probe 44 34.0 34.0 2.0) lead-3 trail-3)
                                                     p-ths e-roaches e-hatch
                                                     #:supply-used 56 #:supply-cap 90 #:race 'Protoss)
                             owm-co intent-co))
     (define msv-sm (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-sm))
     (check-not-false msv-sm)
     (check-true (not (eq? (squad-view-state msv-sm) 'commit))
                 "W64-P1-4: Fragmented 12-sup off-base main-army holds muster instead of drip-feeding into enemy fire")
     (check-true (>= (d2 (squad-record-anchor-x sq-sm) (squad-record-anchor-y sq-sm) 112.0 112.0) 14.0)
                 "W64-P1-4: Drip-feed muster anchor stays >=14.0t clear of enemy army")

     ;; (c) Negative guard: cheese-commit posture stays 100% unblocked!
     (define reg-ch (make-squad-registry))
     (define lings-12 (mk-many 'zergling 12 64.0 64.0 1.4))
     (for ([u (in-list lings-12)]) (hash-set! (squad-registry-tag-owner reg-ch) (hash-ref u 'id) 'reinforce-staging))
     (define intent-ch
       (make-default-macro-tactical-intent #:posture 'cheese-commit
                                           #:primary-objective-xy '(145.0 . 145.0)
                                           #:defend-bases-xy '((32.0 . 32.0))))
     (define-values (svs-ch _ndch _hbch)
       (step-squad-registry! reg-ch
                             (build-frame-perception 3600 (append (mk-many 'drone 14 34.0 34.0 1.5) lings-12)
                                                     (list (mk-bldg 'hatchery 32.0 32.0 #:hp 1500.0))
                                                     '() e-hatch
                                                     #:supply-used 20 #:supply-cap 28 #:race 'Zerg)
                             (mk-owm-summary 3600 'Zerg 6.0 300.0 (hasheq 'hatchery 1) 1)
                             intent-ch))
     (define msv-ch (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-ch))
     (check-not-false msv-ch "W64-P1-4 negative guard: cheese-commit promotes cleanly into main-army")
     (check-equal? (squad-view-state msv-ch) 'commit
                   "W64-P1-4 negative guard: cheese-commit launches directly into 'commit"))

   ;; --------------------------------------------------------------------------
   ;; 6. W67-P1-4: Symmetric Cross-Race Pooled main+staging Midgame Flank Prongs
   ;; --------------------------------------------------------------------------
   (test-case "W67-P1-4: Protoss (>=36 pooled sup Chargelots / Blink Stalkers) & Terran (>=40 pooled sup Hellions / Stim Marines) carve >=4-unit cg2 flank prongs when unbreached and hold on breach/fragmentation/retreat"
     (define p-ths-2b (list (mk-bldg 'nexus 32.0 32.0 #:hp 1000.0 #:sh 1000.0)
                            (mk-bldg 'nexus 52.0 32.0 #:hp 1000.0 #:sh 1000.0)))
     (define t-ths-2b (list (mk-bldg 'orbital-command 32.0 32.0 #:hp 1500.0)
                            (mk-bldg 'orbital-command 52.0 32.0 #:hp 1500.0)))
     (define ez-bldgs (list (mk-bldg 'hive 155.0 155.0 #:hp 2500.0)
                            (mk-bldg 'hatchery 130.0 152.0 #:hp 1500.0)
                            (mk-bldg 'hatchery 152.0 105.0 #:hp 1500.0)))
     (define ez-units (append (mk-many 'roach 10 130.0 146.0 2.0)
                              (mk-many 'drone 12 152.0 103.0 1.5)))
     (define owm-ez (make-opponent-world-model 'Zerg))
     (set-opponent-world-model-last-summary! owm-ez (mk-owm-summary 9200 'Zerg 56.0 2100.0 (hasheq 'hatchery 3) 3))
     (define intent-mp
       (make-default-macro-tactical-intent #:posture 'macro #:harass-enabled? #t
                                           #:primary-objective-xy '(155.0 . 155.0)
                                           #:defend-bases-xy '((32.0 . 32.0) (52.0 . 32.0))))

     ;; (a) Protoss >=36 pooled sup with 4 Chargelots split 2+2 across main-army + reinforce-staging
     (define reg-p1 (make-squad-registry))
     (define p1-main (append (mk-many 'immortal 7 66.0 66.0 2.0)  ; 28 sup
                             (mk-many 'zealot 2 65.0 65.0 1.5)))  ; 4 sup -> 32 sup in main
     (define p1-reinf (mk-many 'zealot 2 60.0 60.0 1.5))          ; 4 sup in staging -> 36 pooled sup
     (for ([u (in-list p1-main)])
       (hash-set! (squad-registry-tag-owner reg-p1) (hash-ref u 'id) 'main-army)
       (hash-set! (squad-registry-tag-assigned-frame reg-p1) (hash-ref u 'id) 9200))
     (for ([u (in-list p1-reinf)])
       (hash-set! (squad-registry-tag-owner reg-p1) (hash-ref u 'id) 'reinforce-staging)
       (hash-set! (squad-registry-tag-assigned-frame reg-p1) (hash-ref u 'id) 9200))
     (define-values (svs-p1 _ndp1 _hbp1)
       (step-squad-registry! reg-p1
                             (build-frame-perception 9200 (append (mk-many 'probe 44 34.0 34.0 2.0) p1-main p1-reinf)
                                                     p-ths-2b ez-units ez-bldgs
                                                     #:supply-used 80 #:supply-cap 110 #:race 'Protoss)
                             owm-ez intent-mp #:ally-upgrades '(charge)))
     (define hp-p1 (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-a)) svs-p1))
     (define mp-p1 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-p1))
     (check-not-false hp-p1 "W67-P1-4: Protoss >=36 pooled sup with 4 Chargelots split across main+staging carves harass-prong-a")
     (check-true (>= (length (squad-view-unit-tags hp-p1)) 4)
                 "W67-P1-4: Protoss Chargelot prong obeys FP8 >=4 unit floor")
     (check-true (and (>= (squad-view-supply hp-p1) 8.0) (<= (squad-view-supply hp-p1) 12.0))
                 "W67-P1-4: Protoss Chargelot prong carries bounded 8..12 supply")
     (check-true (and mp-p1 (>= (squad-view-supply mp-p1) (* 0.72 36.0)))
                 "W67-P1-4: Protoss retains >=72% core army supply after flank peel")
     (check-true (>= (hash-ref (squad-registry-dispatch-counts reg-p1) 'cg2-runby-dispatches 0) 1)
                 "W67-P1-4: Protoss Chargelot flank increments 'cg2-runby-dispatches")

     ;; (b) Protoss >=36 pooled sup with 4 Blink Stalkers split 2+2 across main-army + reinforce-staging
     (define reg-p2 (make-squad-registry))
     (define p2-main (append (mk-many 'immortal 7 66.0 66.0 2.0)  ; 28 sup
                             (mk-many 'stalker 2 65.0 65.0 1.5))) ; 4 sup
     (define p2-reinf (mk-many 'stalker 2 60.0 60.0 1.5))         ; 4 sup -> 36 pooled sup
     (for ([u (in-list p2-main)])
       (hash-set! (squad-registry-tag-owner reg-p2) (hash-ref u 'id) 'main-army)
       (hash-set! (squad-registry-tag-assigned-frame reg-p2) (hash-ref u 'id) 9200))
     (for ([u (in-list p2-reinf)])
       (hash-set! (squad-registry-tag-owner reg-p2) (hash-ref u 'id) 'reinforce-staging)
       (hash-set! (squad-registry-tag-assigned-frame reg-p2) (hash-ref u 'id) 9200))
     (define-values (svs-p2 _ndp2 _hbp2)
       (step-squad-registry! reg-p2
                             (build-frame-perception 9200 (append (mk-many 'probe 44 34.0 34.0 2.0) p2-main p2-reinf)
                                                     p-ths-2b ez-units ez-bldgs
                                                     #:supply-used 80 #:supply-cap 110 #:race 'Protoss)
                             owm-ez intent-mp #:ally-upgrades '(blink)))
     (define hp-p2 (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-a)) svs-p2))
     (check-not-false hp-p2 "W67-P1-4: Protoss >=36 pooled sup with 4 Blink Stalkers split across main+staging carves harass-prong-a")
     (check-true (>= (length (squad-view-unit-tags hp-p2)) 4)
                 "W67-P1-4: Protoss Blink Stalker prong obeys FP8 >=4 unit floor")
     (check-true (>= (hash-ref (squad-registry-dispatch-counts reg-p2) 'cg2-runby-dispatches 0) 1)
                 "W67-P1-4: Protoss Blink Stalker flank increments 'cg2-runby-dispatches")

     ;; (b2) Negative control: Stalkers WITHOUT Blink do NOT carve pooled flank prong
     (define reg-p2-noblink (make-squad-registry))
     (for ([u (in-list p2-main)])
       (hash-set! (squad-registry-tag-owner reg-p2-noblink) (hash-ref u 'id) 'main-army))
     (for ([u (in-list p2-reinf)])
       (hash-set! (squad-registry-tag-owner reg-p2-noblink) (hash-ref u 'id) 'reinforce-staging))
     (define-values (svs-p2-nb _ndp2nb _hbp2nb)
       (step-squad-registry! reg-p2-noblink
                             (build-frame-perception 9200 (append (mk-many 'probe 44 34.0 34.0 2.0) p2-main p2-reinf)
                                                     p-ths-2b ez-units ez-bldgs
                                                     #:supply-used 80 #:supply-cap 110 #:race 'Protoss)
                             owm-ez intent-mp #:ally-upgrades '()))
     (check-false (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-a)) svs-p2-nb)
                  "W67-P1-4 negative guard: Unupgraded Stalkers without Blink stay in core army")

     ;; (c) Terran >=40 pooled sup with 6 Hellions split 3+3 across main-army + reinforce-staging
     (define reg-t1 (make-squad-registry))
     (define t1-main (append (mk-many 'siege-tank 6 66.0 66.0 2.0) ; 18 sup
                             (mk-many 'marine 12 65.0 65.0 1.8)    ; 12 sup
                             (mk-many 'hellion 3 64.0 64.0 1.5)))  ; 6 sup -> 36 sup
     (define t1-reinf (mk-many 'hellion 3 59.0 59.0 1.5))          ; 6 sup -> 42 pooled sup
     (for ([u (in-list t1-main)])
       (hash-set! (squad-registry-tag-owner reg-t1) (hash-ref u 'id) 'main-army)
       (hash-set! (squad-registry-tag-assigned-frame reg-t1) (hash-ref u 'id) 9200))
     (for ([u (in-list t1-reinf)])
       (hash-set! (squad-registry-tag-owner reg-t1) (hash-ref u 'id) 'reinforce-staging)
       (hash-set! (squad-registry-tag-assigned-frame reg-t1) (hash-ref u 'id) 9200))
     (define-values (svs-t1 _ndt1 _hbt1)
       (step-squad-registry! reg-t1
                             (build-frame-perception 9200 (append (mk-many 'scv 44 34.0 34.0 2.0) t1-main t1-reinf)
                                                     t-ths-2b ez-units ez-bldgs
                                                     #:supply-used 86 #:supply-cap 120 #:race 'Terran)
                             owm-ez intent-mp #:ally-upgrades '()))
     (define hp-t1 (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-a)) svs-t1))
     (define mp-t1 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-t1))
     (check-not-false hp-t1 "W67-P1-4: Terran >=40 pooled sup with 6 Hellions split across main+staging carves harass-prong-a")
     (check-true (>= (length (squad-view-unit-tags hp-t1)) 4)
                 "W67-P1-4: Terran Hellion prong obeys FP8 >=4 unit floor")
     (check-true (and mp-t1 (>= (squad-view-supply mp-t1) (* 0.75 42.0)))
                 "W67-P1-4: Terran retains >=75% core army supply after Hellion flank peel")
     (check-true (>= (hash-ref (squad-registry-dispatch-counts reg-t1) 'cg2-runby-dispatches 0) 1)
                 "W67-P1-4: Terran Hellion flank increments 'cg2-runby-dispatches")

     ;; (d) Terran >=40 pooled sup with 8 Stim Marines split 4+4 across main-army + reinforce-staging
     (define reg-t2 (make-squad-registry))
     (define t2-main (append (mk-many 'siege-tank 6 66.0 66.0 2.0) ; 18 sup
                             (mk-many 'marauder 8 65.0 65.0 1.8)   ; 16 sup
                             (mk-many 'marine 4 64.0 64.0 1.5)))   ; 4 sup -> 38 sup
     (define t2-reinf (mk-many 'marine 4 59.0 59.0 1.5))           ; 4 sup -> 42 pooled sup
     (for ([u (in-list t2-main)])
       (hash-set! (squad-registry-tag-owner reg-t2) (hash-ref u 'id) 'main-army)
       (hash-set! (squad-registry-tag-assigned-frame reg-t2) (hash-ref u 'id) 9200))
     (for ([u (in-list t2-reinf)])
       (hash-set! (squad-registry-tag-owner reg-t2) (hash-ref u 'id) 'reinforce-staging)
       (hash-set! (squad-registry-tag-assigned-frame reg-t2) (hash-ref u 'id) 9200))
     (define-values (svs-t2 _ndt2 _hbt2)
       (step-squad-registry! reg-t2
                             (build-frame-perception 9200 (append (mk-many 'scv 44 34.0 34.0 2.0) t2-main t2-reinf)
                                                     t-ths-2b ez-units ez-bldgs
                                                     #:supply-used 86 #:supply-cap 120 #:race 'Terran)
                             owm-ez intent-mp #:ally-upgrades '(stimpack)))
     (define hp-t2 (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-a)) svs-t2))
     (define mp-t2 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-t2))
     (check-not-false hp-t2 "W67-P1-4: Terran >=40 pooled sup with 8 Stim Marines split across main+staging carves harass-prong-a")
     (check-true (and (>= (length (squad-view-unit-tags hp-t2)) 6)
                      (<= (length (squad-view-unit-tags hp-t2)) 12))
                 "W67-P1-4: Terran Stim Bio prong forms 6..12 unit pack")
     (check-true (and mp-t2 (>= (squad-view-supply mp-t2) (* 0.75 42.0)))
                 "W67-P1-4: Terran retains >=75% core army supply after Stim Bio flank peel")
     (check-true (>= (hash-ref (squad-registry-dispatch-counts reg-t2) 'cg2-runby-dispatches 0) 1)
                 "W67-P1-4: Terran Stim Bio flank increments 'cg2-runby-dispatches")

     ;; (e) Negative guard: Active home-breach? suppresses both Protoss & Terran pooled flank prongs
     (define home-lings (mk-many 'zergling 10 54.0 34.0 1.5))
     (define reg-p-hb (make-squad-registry))
     (for ([u (in-list p1-main)]) (hash-set! (squad-registry-tag-owner reg-p-hb) (hash-ref u 'id) 'main-army))
     (for ([u (in-list p1-reinf)]) (hash-set! (squad-registry-tag-owner reg-p-hb) (hash-ref u 'id) 'reinforce-staging))
     (define-values (svs-p-hb _ndphb hb-p)
       (step-squad-registry! reg-p-hb
                             (build-frame-perception 9200 (append (mk-many 'probe 44 34.0 34.0 2.0) p1-main p1-reinf)
                                                     p-ths-2b (append ez-units home-lings) ez-bldgs
                                                     #:supply-used 80 #:supply-cap 110 #:race 'Protoss)
                             owm-ez intent-mp #:ally-upgrades '(charge)))
     (check-true hb-p "W67-P1-4 negative guard: Home raiders trigger home-breach? for Protoss")
     (check-false (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-a)) svs-p-hb)
                  "W67-P1-4 negative guard: Active home-breach? blocks Protoss harass-prong-a")

     (define reg-t-hb (make-squad-registry))
     (for ([u (in-list t2-main)]) (hash-set! (squad-registry-tag-owner reg-t-hb) (hash-ref u 'id) 'main-army))
     (for ([u (in-list t2-reinf)]) (hash-set! (squad-registry-tag-owner reg-t-hb) (hash-ref u 'id) 'reinforce-staging))
     (define-values (svs-t-hb _ndthb hb-t)
       (step-squad-registry! reg-t-hb
                             (build-frame-perception 9200 (append (mk-many 'scv 44 34.0 34.0 2.0) t2-main t2-reinf)
                                                     t-ths-2b (append ez-units home-lings) ez-bldgs
                                                     #:supply-used 86 #:supply-cap 120 #:race 'Terran)
                             owm-ez intent-mp #:ally-upgrades '(stimpack)))
     (check-true hb-t "W67-P1-4 negative guard: Home raiders trigger home-breach? for Terran")
     (check-false (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-a)) svs-t-hb)
                  "W67-P1-4 negative guard: Active home-breach? blocks Terran harass-prong-a")

     ;; (f) Negative guard: Fragmented main-army suppresses pooled flank prongs
     (define reg-p-frag (make-squad-registry))
     (define p-frag-main (append (mk-many 'immortal 4 46.0 46.0 1.5)
                                 (mk-many 'immortal 4 86.0 86.0 1.5)
                                 (mk-many 'zealot 4 85.0 85.0 1.5)))
     (for ([u (in-list p-frag-main)])
       (hash-set! (squad-registry-tag-owner reg-p-frag) (hash-ref u 'id) 'main-army))
     (define-values (svs-p-frag _ndpf _hbpf)
       (step-squad-registry! reg-p-frag
                             (build-frame-perception 9200 (append (mk-many 'probe 44 34.0 34.0 2.0) p-frag-main)
                                                     p-ths-2b ez-units ez-bldgs
                                                     #:supply-used 84 #:supply-cap 110 #:race 'Protoss)
                             owm-ez intent-mp #:ally-upgrades '(charge)))
     (check-false (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-a)) svs-p-frag)
                  "W67-P1-4 negative guard: Fragmented main-army blocks Protoss harass-prong-a")

     ;; (g) Negative guard: Retreating main-army & <4-unit FP8 floor suppress pooled flank prongs
     (define reg-t-ret (make-squad-registry))
     (for ([u (in-list t2-main)]) (hash-set! (squad-registry-tag-owner reg-t-ret) (hash-ref u 'id) 'main-army))
     (for ([u (in-list t2-reinf)]) (hash-set! (squad-registry-tag-owner reg-t-ret) (hash-ref u 'id) 'reinforce-staging))
     (set-squad-record-state! (hash-ref (squad-registry-squads reg-t-ret) 'main-army) 'retreat)
     (define-values (svs-t-ret _ndtr _hbtr)
       (step-squad-registry! reg-t-ret
                             (build-frame-perception 9200 (append (mk-many 'scv 44 34.0 34.0 2.0) t2-main t2-reinf)
                                                     t-ths-2b ez-units ez-bldgs
                                                     #:supply-used 86 #:supply-cap 120 #:race 'Terran)
                             owm-ez intent-mp #:ally-upgrades '(stimpack)))
     (check-false (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-a)) svs-t-ret)
                  "W67-P1-4 negative guard: Retreating main-army blocks Terran harass-prong-a")

     (define reg-p-fp8 (make-squad-registry))
     (define p-fp8-main (append (mk-many 'immortal 8 66.0 66.0 2.0) ; 32 sup
                                (mk-many 'zealot 3 65.0 65.0 1.5))) ; 3 Chargelots < 4 FP8 floor!
     (for ([u (in-list p-fp8-main)]) (hash-set! (squad-registry-tag-owner reg-p-fp8) (hash-ref u 'id) 'main-army))
     (define-values (svs-p-fp8 _ndpf8 _hbpf8)
       (step-squad-registry! reg-p-fp8
                             (build-frame-perception 9200 (append (mk-many 'probe 44 34.0 34.0 2.0) p-fp8-main)
                                                     p-ths-2b ez-units ez-bldgs
                                                     #:supply-used 82 #:supply-cap 110 #:race 'Protoss)
                             owm-ez intent-mp #:ally-upgrades '(charge)))
     (check-false (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-a)) svs-p-fp8)
                  "W67-P1-4 negative guard: <4 Chargelots obeys FP8 floor and does not carve trickle prong"))

   ;; --------------------------------------------------------------------------
   ;; 6. W69-P0-1: Proportional Local Multi-Prong Drop/Runby Defense Engine,
   ;;    In-Transit Hysteresis Lock & Existential Full-Army Recall Guards
   ;; --------------------------------------------------------------------------
   (test-case "W69-P0-1: Dual simultaneous drop/runby (>24t apart) carves ~1.30x local intercept (zero slow siege, >=65% main-army at mid-map, zero secondary-breach hijack), locks in-transit hysteresis & recalls on >0.45x / last-2-TH breach"
     (check-true (< (abs (- COUNTER-DROP-DEFENSE-POWER-MULT 1.30)) 1e-6)
                 "W69-P0-1: COUNTER-DROP-DEFENSE-POWER-MULT must equal 1.30")
     (check-true (< (abs (- COUNTER-DROP-MAX-ARMY-PULL-FRACTION 0.35)) 1e-6)
                 "W69-P0-1: COUNTER-DROP-MAX-ARMY-PULL-FRACTION must equal 0.35")

     ;; (a) Dual simultaneous drop/runby (>24t apart) on 3-base Protoss:
     ;;     Main @(32, 32), Nat @(54, 32), 3rd @(94, 32).
     ;;     Mid-map 'main-army @(108, 102): 4 Colossi (24 sup, 2000v) + 16 Stalkers (32 sup, 2800v) + 8 Zealots (16 sup, 800v) = 72 sup / 5600v!
     ;;     Home 'reinforce-staging @(46, 32): 4 Stalkers (8 sup, 700v).
     ;;     Dual breach: 1 Medivac + 8 Marines @(94, 35) [3rd base, 600v] + 4 Zealots @(55, 34) [Natural, 400v] -> 39t > 24t apart, combined 1000v (1.30x = 1300v)!
     (define reg-mp (make-squad-registry))
     (define p-ths-3
       (list (mk-bldg 'nexus 32.0 32.0 #:hp 1000.0 #:sh 1000.0)
             (mk-bldg 'nexus 54.0 32.0 #:hp 1000.0 #:sh 1000.0)
             (mk-bldg 'nexus 94.0 32.0 #:hp 1000.0 #:sh 1000.0)))
     (define probes-mp
       (append (mk-many 'probe 16 32.0 30.0 2.0)
               (mk-many 'probe 16 54.0 30.0 2.0)
               (mk-many 'probe 16 94.0 30.0 2.0)))
     (define colossi-4 (mk-many 'colossus 4 108.0 102.0 1.5))
     (define stalkers-16 (mk-many 'stalker 16 107.0 100.0 2.5))
     (define zealots-8 (mk-many 'zealot 8 106.0 99.0 2.0))
     (define main-all (append colossi-4 stalkers-16 zealots-8))
     (define reinf-4 (mk-many 'stalker 4 46.0 32.0 1.5))
     (for ([u (in-list main-all)])
       (hash-set! (squad-registry-tag-owner reg-mp) (hash-ref u 'id) 'main-army)
       (hash-set! (squad-registry-tag-assigned-frame reg-mp) (hash-ref u 'id) 10000))
     (for ([u (in-list reinf-4)])
       (hash-set! (squad-registry-tag-owner reg-mp) (hash-ref u 'id) 'reinforce-staging)
       (hash-set! (squad-registry-tag-assigned-frame reg-mp) (hash-ref u 'id) 10000))
     (define msq-mp (hash-ref (squad-registry-squads reg-mp) 'main-army))
     (set-squad-record-state! msq-mp 'commit)
     (set-squad-record-state-entered-frame! msq-mp 10000)
     (set-squad-record-objective-x! msq-mp 155.0)
     (set-squad-record-objective-y! msq-mp 155.0)
     (define drop-3rd
       (cons (hash-set (mk-unit 'medivac 94.0 35.0 #:flying? #t) 'cargo-space-taken 0)
             (mk-many 'marine 8 94.5 34.5 1.2))) ; 200 + 400 = 600v
     (define runby-nat (mk-many 'zealot 4 55.0 34.0 1.2)) ; 400v -> combined 1000v, 39t > 24t apart!
     (define e-main-bldg (list (mk-bldg 'command-center 155.0 155.0 #:hp 1500.0 #:sh 0.0)))
     (define owm-mp (mk-owm-summary 10500 'Terran 40.0 2400.0 (hasheq 'command-center 3 'barracks 5) 3))
     (define intent-mp2
       (make-default-macro-tactical-intent
        #:posture 'counter-timing
        #:timing-attack-ready? #t
        #:harass-enabled? #f
        #:primary-objective-xy '(155.0 . 155.0)
        #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0) (94.0 . 32.0))))
     (define all-ally-mp (append probes-mp main-all reinf-4))
     (define all-enemy-mp (append drop-3rd runby-nat))
     (define-values (svs-mp1 _ndmp1 hb-mp1)
       (step-squad-registry! reg-mp
                             (build-frame-perception 10500 all-ally-mp p-ths-3 all-enemy-mp e-main-bldg
                                                     #:supply-used 128 #:supply-cap 160 #:race 'Protoss)
                             owm-mp intent-mp2))
     (check-true hb-mp1 "W69-P0-1: Dual drop/runby flags home-breach?")
     (define tmeta-mp1 (hash-ref (squad-registry-tether-map reg-mp) 0 (hasheq)))
     (check-true (hash-ref tmeta-mp1 'proportional-home-peel? #f)
                 "W69-P0-1: Dual bounded drop/runby triggers proportional-home-peel?")
     (check-equal? (hash-ref tmeta-mp1 'home-breach-cluster-count 0) 2
                   "W69-P0-1: Spatial clustering separates 3rd-base drop and Natural runby into 2 distinct clusters")
     (define ma-sv1 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-mp1))
     (define hd-sv1 (findf (lambda (sv) (eq? (squad-view-id sv) 'home-defense)) svs-mp1))
     (check-not-false ma-sv1 "W69-P0-1: 'main-army stays active at mid-map")
     (check-not-false hd-sv1 "W69-P0-1: 'home-defense local intercept squad formed")
     (define hd-tags1 (squad-view-unit-tags hd-sv1))
     (define ma-tags1 (squad-view-unit-tags ma-sv1))
     ;; >= 65% main-army supply retained at mid-map (72 * 0.65 = 46.8)
     (check-true (>= (squad-view-supply ma-sv1) (* 0.65 72.0))
                 (format "W69-P0-1: 'main-army must retain >=65%% supply at mid-map (got ~a of 72.0)" (squad-view-supply ma-sv1)))
     ;; Zero secondary-home-breach-pt hijack of 'main-army objective!
     (check-true (and (> (squad-record-objective-x msq-mp) 130.0)
                      (> (squad-record-objective-y msq-mp) 130.0))
                 (format "W69-P0-1: 'main-army objective stays on enemy base (155,155), NOT hijacked to (~a, ~a)"
                         (squad-record-objective-x msq-mp) (squad-record-objective-y msq-mp)))
     ;; Zero slow siege units (Colossi) pulled into 'home-defense!
     (define colossus-tags (map (lambda (u) (hash-ref u 'id)) colossi-4))
     (check-false (ormap (lambda (ct) (memv ct hd-tags1)) colossus-tags)
                  "W69-P0-1: Zero slow siege Colossi pulled from 'main-army into 'home-defense")
     ;; All 4 staging Stalkers carved FIRST (not blocked by muster holds)!
     (define reinf-tags (map (lambda (u) (hash-ref u 'id)) reinf-4))
     (check-true (andmap (lambda (rt) (and (memv rt hd-tags1) #t)) reinf-tags)
                 "W69-P0-1: All 4 'reinforce-staging units carved first into 'home-defense")
     ;; FP8 batch floor >= 4 and proportional value in ~1.20x..1.55x of 1000v threat
     (check-true (>= (length hd-tags1) 4)
                 "W69-P0-1: Local intercept cohort satisfies >=4 FP8 batch size")
     (define hd-val1
       (for/sum ([u (in-list (append main-all reinf-4))]
                 #:when (memv (hash-ref u 'id) hd-tags1))
         (sim-unit-profile-value (lookup-sim-unit-profile (hash-ref u 'type)))))
     (check-true (and (>= hd-val1 (* 1.20 1000.0)) (<= hd-val1 (* 1.55 1000.0)))
                 (format "W69-P0-1: Local intercept value (~a) must carve 1.20x..1.55x of 1000v threat" hd-val1))
     (check-equal? (squad-view-state hd-sv1) 'commit
                   "W69-P0-1: Local intercept squad immediately enters 'commit to intercept mineral-line raiders")

     ;; (b) In-Transit Hysteresis Lock: Re-stepping 4 consecutive frames while peeled edge units walk home
     ;;     (still far from 3rd base so hd-verdict < 1.0) MUST NOT re-peel a single additional main-army unit!
     (define hd-tags-sorted1 (sort hd-tags1 <))
     (define ma-tags-sorted1 (sort ma-tags1 <))
     (for ([df (in-list '(16 32 48 64))])
       (define-values (svs-k _ndk _hbk)
         (step-squad-registry! reg-mp
                               (build-frame-perception (+ 10500 df) all-ally-mp p-ths-3 all-enemy-mp e-main-bldg
                                                       #:supply-used 128 #:supply-cap 160 #:race 'Protoss)
                               owm-mp intent-mp2))
       (define hd-k (findf (lambda (sv) (eq? (squad-view-id sv) 'home-defense)) svs-k))
       (define ma-k (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-k))
       (define tmeta-k (hash-ref (squad-registry-tether-map reg-mp) 0 (hasheq)))
       (check-true (hash-ref tmeta-k 'home-peel-hyst-locked? #f)
                   (format "W69-P0-1: In-transit hysteresis lock active at +~af" df))
       (check-equal? (sort (squad-view-unit-tags hd-k) <) hd-tags-sorted1
                     (format "W69-P0-1: Zero frame-by-frame re-peeling at +~af while interceptors walk home" df))
       (check-equal? (sort (squad-view-unit-tags ma-k) <) ma-tags-sorted1
                     (format "W69-P0-1: 'main-army membership 100%% stable at +~af" df)))

     ;; Workers leaving the natural end the short pursuit there, even
     ;; while the larger drop at the third still owns the intercept.
     (define (secondary-risk meta)
       (define marked (hash-ref meta 'secondary-raiders #hasheqv()))
       (for/list ([z (in-list runby-nat)])
         (hash-ref marked (hash-ref z 'id) #f)))
     (check-equal? (secondary-risk tmeta-mp1) (make-list 4 'workers-exposed))
     (define evacuated
       (filter (lambda (u) (not (and (eq? (hash-ref u 'type) 'probe)
                                     (< 44.0 (hash-ref u 'x) 64.0))))
               all-ally-mp))
     (define (advance frame enemies)
       (step-squad-registry! reg-mp
                             (build-frame-perception frame evacuated p-ths-3 enemies e-main-bldg
                                                     #:supply-used 128 #:supply-cap 160 #:race 'Protoss)
                             owm-mp intent-mp2)
       (hash-ref (squad-registry-tether-map reg-mp) 0))
     (check-equal? (secondary-risk (advance 10580 all-enemy-mp)) (make-list 4 'perimeter))
     (check-equal? (secondary-risk (advance 10596 runby-nat)) (make-list 4 #f))

     ;; (c1) Negative guard: Existential >0.45x combined breach (>2520v vs 5600v main-army) recalls 'main-army cleanly!
     (define reg-ex (make-squad-registry))
     (for ([u (in-list main-all)])
       (hash-set! (squad-registry-tag-owner reg-ex) (hash-ref u 'id) 'main-army))
     (define big-breach
       (append (mk-many 'marauder 16 94.0 34.0 2.0) ; 2000v
               (mk-many 'stalker 8 55.0 34.0 2.0))) ; 1400v -> 3400v = 0.61x > 0.45x!
     (define-values (svs-ex _ndex _hbex)
       (step-squad-registry! reg-ex
                             (build-frame-perception 11000 (append probes-mp main-all) p-ths-3 big-breach e-main-bldg
                                                     #:supply-used 120 #:supply-cap 160 #:race 'Protoss)
                             owm-mp intent-mp2))
     (define hd-ex (findf (lambda (sv) (eq? (squad-view-id sv) 'home-defense)) svs-ex))
     (define tmeta-ex (hash-ref (squad-registry-tether-map reg-ex) 0 (hasheq)))
     (check-false (hash-ref tmeta-ex 'proportional-home-peel? #f)
                  "W69-P0-1 negative guard: >0.45x combined breach disables proportional peel")
     (check-true (and hd-ex (= (length (squad-view-unit-tags hd-ex)) (length main-all)))
                 "W69-P0-1 negative guard: >0.45x combined breach recalls entire 'main-army cleanly into 'home-defense")

     ;; (c2) Negative guard: Last-2-base threat (only 2 grounded TownHalls left, both breached simultaneously) recalls 'main-army!
     (define reg-l2 (make-squad-registry))
     (define p-ths-2
       (list (mk-bldg 'nexus 32.0 32.0 #:hp 1000.0 #:sh 1000.0)
             (mk-bldg 'nexus 54.0 32.0 #:hp 1000.0 #:sh 1000.0)))
     (for ([u (in-list main-all)])
       (hash-set! (squad-registry-tag-owner reg-l2) (hash-ref u 'id) 'main-army))
     (define dual-last2
       (append (mk-many 'marine 8 34.0 33.0 1.2) ; 400v at Main
               (mk-many 'zealot 4 55.0 34.0 1.2))) ; 400v at Nat -> 800v (<=0.45x) but breaches BOTH remaining TownHalls!
     (define intent-l2
       (make-default-macro-tactical-intent
        #:posture 'counter-timing #:timing-attack-ready? #t #:harass-enabled? #f
        #:primary-objective-xy '(155.0 . 155.0)
        #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
     (define-values (svs-l2 _ndl2 _hbl2)
       (step-squad-registry! reg-l2
                             (build-frame-perception 11200 (append probes-mp main-all) p-ths-2 dual-last2 e-main-bldg
                                                     #:supply-used 120 #:supply-cap 160 #:race 'Protoss)
                             owm-mp intent-l2))
     (define hd-l2 (findf (lambda (sv) (eq? (squad-view-id sv) 'home-defense)) svs-l2))
     (define tmeta-l2 (hash-ref (squad-registry-tether-map reg-l2) 0 (hasheq)))
     (check-false (hash-ref tmeta-l2 'proportional-home-peel? #f)
                  "W69-P0-1 negative guard: Simultaneous breach of last 2 TownHalls disables proportional peel")
     (check-true (and hd-l2 (= (length (squad-view-unit-tags hd-l2)) (length main-all)))
                 "W69-P0-1 negative guard: Last-2-base threat recalls entire 'main-army cleanly into 'home-defense"))

   ;; --------------------------------------------------------------------------
   ;; 5. OWM P80 Fog-Overhang Off-Base Initiation Block, Early 4s Negative-Slope
   ;;    Disengage (>=60% Army Saved), 1:11 Pro Snowball Finisher & <10m CG2 Harass
   ;; --------------------------------------------------------------------------
   (test-case "OWM P80 fog-overhang blocks <0.85x off-base push initiation while home-defense and scouted P80 commit cleanly"
     (define p-ths-p80
       (list (mk-bldg 'nexus 32.0 32.0 #:hp 1000.0 #:sh 1000.0)
             (mk-bldg 'nexus 54.0 32.0 #:hp 1000.0 #:sh 1000.0)))
     (define probes-p80 (mk-many 'probe 44 34.0 34.0 2.0))
     ;; 14 Stalkers = 28 sup, 2450v off-base at (110, 110) pushing (155, 155)
     ;; P50 believed = 1500v (2450/1500 = 1.63x looks winning!), yet unaccounted 3600m/1600g fog overhang lifts P80 > 3400v (<0.85x!)
     (define stk-14 (mk-many 'stalker 14 110.0 110.0 1.8))
     (define owm-high-p80
       (opponent-world-summary
        9500 'Terran 3 0 3 52 0 #f #f #f #f
        18000 6000 1800 3600 1600 0 0
        20.0 1500.0
        400.0 200.0
        10.0 750.0
        18.0
        45 #f #f #f #f #f 0 0
        (hasheq) (hasheq 'command-center 3 'barracks 5)))
     (define reg-p80 (make-squad-registry))
     (for ([u (in-list stk-14)])
       (hash-set! (squad-registry-tag-owner reg-p80) (hash-ref u 'id) 'main-army))
     (define msq-p80 (hash-ref (squad-registry-squads reg-p80) 'main-army))
     (set-squad-record-state! msq-p80 'stage)
     (set-squad-record-state-entered-frame! msq-p80 9000)
     (define int-p80
       (make-default-macro-tactical-intent
        #:posture 'counter-timing #:timing-attack-ready? #t #:harass-enabled? #f
        #:primary-objective-xy '(155.0 . 155.0)
        #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
     (define-values (svs-p80 _ndp80 _hbp80)
       (step-squad-registry! reg-p80
                             (build-frame-perception 9500 (append probes-p80 stk-14) p-ths-p80 '()
                                                     (list (mk-bldg 'command-center 155.0 155.0))
                                                     #:supply-used 72 #:supply-cap 110 #:race 'Protoss)
                             owm-high-p80 int-p80))
     (define mv-p80 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-p80))
     (define tm-p80 (hash-ref (squad-registry-tether-map reg-p80) 0 (hasheq)))
     (check-not-false mv-p80)
     (check-true (hash-ref tm-p80 'p80-fog-push-block? #f)
                 "High OWM P80 fog overhang (<0.85x P80 parity) sets p80-fog-push-block?")
     (check-true (flvector? (hash-ref tm-p80 'tactical-policy-probs #f))
                 "goal-tactical-policy-probs wired into tether-map telemetry")
     (check-not-equal? (squad-view-state mv-p80) 'commit
                       "OWM P80 fog overhang blocks blind off-base push initiation into 'stage/'retreat")

     ;; Home defense with exact same OWM P80 overhang commits unblocked!
     (define reg-hd-p80 (make-squad-registry))
     (define stk-home (mk-many 'stalker 14 52.0 34.0 1.8))
     (for ([u (in-list stk-home)])
       (hash-set! (squad-registry-tag-owner reg-hd-p80) (hash-ref u 'id) 'home-defense))
     (define e-invaders (mk-many 'marauder 6 56.0 34.0 1.2))
     (define-values (svs-hdp _ndhdp _hbhdp)
       (step-squad-registry! reg-hd-p80
                             (build-frame-perception 9500 (append probes-p80 stk-home) p-ths-p80 e-invaders '()
                                                     #:supply-used 72 #:supply-cap 110 #:race 'Protoss)
                             owm-high-p80 int-p80))
     (define hdv-p80 (findf (lambda (sv) (eq? (squad-view-id sv) 'home-defense)) svs-hdp))
     (check-not-false hdv-p80)
     (check-equal? (squad-view-state hdv-p80) 'commit
                   "OWM P80 fog overhang NEVER blocks home defense"))

   (test-case "Early 4.0s (90f) off-base negative-slope disengage triggers cohort 'retreat while >=60% of army is alive"
     (define z-ths-ns
       (list (mk-bldg 'lair 32.0 32.0 #:hp 2000.0 #:sh 0.0)
             (mk-bldg 'hatchery 54.0 32.0 #:hp 1500.0 #:sh 0.0)))
     (define drones-ns (mk-many 'drone 44 34.0 34.0 2.0))
     ;; 10 Roaches (1000v) off-base at (120, 120) engaging 9 Marauders (1125v) at (127, 120)
     (define roaches-10 (mk-many 'roach 10 120.0 120.0 1.5))
     (define marauders-9 (mk-many 'marauder 9 127.0 120.0 1.5))
     (define reg-ns (make-squad-registry))
     (for ([u (in-list roaches-10)])
       (hash-set! (squad-registry-tag-owner reg-ns) (hash-ref u 'id) 'main-army))
     (define msq-ns (hash-ref (squad-registry-squads reg-ns) 'main-army))
     (set-squad-record-state! msq-ns 'commit)
     (set-squad-record-state-entered-frame! msq-ns 11000)
     (define owm-ns (mk-owm-summary 11020 'Terran 22.0 1200.0 (hasheq 'command-center 2) 2))
     (define int-ns
       (make-default-macro-tactical-intent
        #:posture 'macro #:harass-enabled? #f
        #:primary-objective-xy '(150.0 . 150.0)
        #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
     ;; Frame 11020: initial contact snapshot (all 10 Roaches alive)
     (step-squad-registry! reg-ns
                           (build-frame-perception 11020 (append drones-ns roaches-10) z-ths-ns marauders-9 '()
                                                   #:supply-used 64 #:supply-cap 100 #:race 'Zerg)
                           owm-ns int-ns)
     ;; Frame 11068 (+48f <= 90f = 4.0s): 3 Roaches die (300v lost > 1.55 * 40v enemy lost),
     ;; 7 of 10 Roaches survive (70% >= 60% army alive! Local parity 700/1125 = 0.622 >= 0.62, < 0.80!)
     (define roaches-surv-7 (drop roaches-10 3))
     (define marauders-lightly-dmg
       (cons (hash-set* (car marauders-9) 'hp 85.0 'health 85.0)
             (cdr marauders-9)))
     (define-values (svs-ns2 _ndns2 _hbns2)
       (step-squad-registry! reg-ns
                             (build-frame-perception 11068 (append drones-ns roaches-surv-7) z-ths-ns marauders-lightly-dmg '()
                                                     #:supply-used 58 #:supply-cap 100 #:race 'Zerg)
                             owm-ns int-ns))
     (define mv-ns2 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-ns2))
     (define tm-ns2 (hash-ref (squad-registry-tether-map reg-ns) 0 (hasheq)))
     (check-not-false mv-ns2)
     (check-true (>= (/ (exact->inexact (length (squad-view-unit-tags mv-ns2))) 10.0) 0.60)
                 "At least 60% (70%) of allied army is still alive when breakoff fires")
     (check-true (hash-ref tm-ns2 'offbase-negative-slope-breakoff? #f)
                 "4.0s negative trade slope (>1.55x loss & <0.80 parity) fires offbase-negative-slope-breakoff?")
     (check-true (hash-ref tm-ns2 'cohort-retreat-latched? #f)
                 "Early negative-slope breakoff latches W68 unified zero-fire cohort retreat")
     (check-equal? (squad-view-state mv-ns2) 'retreat
                   "main-army transitions immediately to unified 'retreat while 70% of army survives"))

   (test-case "Reassess attrition under Shroud and restore the full window when cover expires"
     (define reg (make-squad-registry))
     (define hydras (mk-many 'hydralisk 14 120.0 120.0 1.5))
     (define ships (append (mk-many 'carrier 3 126.0 120.0 1.5)
                           (mk-many 'tempest 2 128.0 120.0 1.5)))
     (define bases (list (mk-bldg 'lair 32.0 32.0) (mk-bldg 'hatchery 54.0 32.0)))
     (define owm (mk-owm-summary 11020 'Protoss 30.0 2600.0 (hasheq 'nexus 2) 2))
     (define intent
       (make-default-macro-tactical-intent
        #:posture 'macro #:harass-enabled? #f #:primary-objective-xy '(150.0 . 150.0)
        #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
     (for ([u (in-list hydras)])
       (hash-set! (squad-registry-tag-owner reg) (hash-ref u 'id) 'main-army))
     (define (loss frame dead covered)
       (define group
         (for/list ([u (in-list (drop hydras dead))] [i (in-naturals)])
           (if (< i covered) (hash-set u 'buffs '(microbial-shroud)) u)))
       (step-squad-registry! reg
                             (build-frame-perception frame group bases ships '()
                                                     #:supply-used 64 #:supply-cap 100 #:race 'Zerg)
                             owm intent)
       (hash-ref (hash-ref (squad-registry-tether-map reg) 0) 'ally-lost-4s))
     (loss 11020 0 0)
     (check-equal? (loss 11024 1 11) 0.0)
     (define under-cover (loss 11028 2 10))
     (check-true (> under-cover 0.0))
     (check-equal? (loss 11032 2 3) (* 2.0 under-cover)))

   (test-case "1:11 Pro Snowball Finisher (>=9:00, >=1.60x army, >=1.25x income, sup>=55) drives main-army onto newest expansion & cg2 onto opposite outer line"
     (define p-ths-sb
       (list (mk-bldg 'nexus 32.0 32.0 #:hp 1000.0 #:sh 1000.0)
             (mk-bldg 'nexus 54.0 32.0 #:hp 1000.0 #:sh 1000.0)
             (mk-bldg 'nexus 32.0 60.0 #:hp 1000.0 #:sh 1000.0)))
     (define probes-sb (mk-many 'probe 66 34.0 34.0 2.5))
     ;; 28 Stalkers (56 sup, 4900v) + 6 Zealots (12 sup, 600v) = 68 sup (>=55), 5500v >= 1.60 * 1800v (3.06x!)
     (define army-sb
       (append (mk-many 'stalker 28 96.0 96.0 2.0)
               (mk-many 'zealot 6 98.0 96.0 1.5)))
     (define reg-sb (make-squad-registry))
     (for ([u (in-list army-sb)])
       (hash-set! (squad-registry-tag-owner reg-sb) (hash-ref u 'id) 'main-army))
     (define msq-sb (hash-ref (squad-registry-squads reg-sb) 'main-army))
     (set-squad-record-state! msq-sb 'stage)
     (set-squad-record-state-entered-frame! msq-sb 13400)
     ;; Enemy has Main @(155,155), Natural @(132,155), newest outer 3rd @(155,96), and opposite outer 4th @(96,155)
     (define owm-sb (make-opponent-world-model 'Zerg))
     (hash-set! (opponent-world-model-known-bldgs owm-sb) 9101
                (tracked-enemy-bldg 9101 'lair 'lair 155.0 155.0 2000.0 1.0 0 0 0 #t #f 2000 13400 0))
     (hash-set! (opponent-world-model-known-bldgs owm-sb) 9102
                (tracked-enemy-bldg 9102 'hatchery 'hatchery 132.0 155.0 1500.0 1.0 0 0 0 #t #f 4500 13400 0))
     (hash-set! (opponent-world-model-known-bldgs owm-sb) 9103
                (tracked-enemy-bldg 9103 'hatchery 'hatchery 96.0 155.0 1500.0 1.0 0 0 0 #t #f 8000 13400 0))
     (hash-set! (opponent-world-model-known-bldgs owm-sb) 9104
                (tracked-enemy-bldg 9104 'hatchery 'hatchery 155.0 96.0 1500.0 1.0 0 0 0 #t #f 12500 13450 0))
     (set-opponent-world-model-last-summary!
      owm-sb
      (opponent-world-summary
       13500 'Zerg 4 0 4 28 0 #f #f #f #f
       14000 4000 1100 300 100 0 0
       32.0 1800.0
       300.0 100.0
       32.0 1800.0
       16.0
       8 #f #f #f #f #f 0 0
       (hasheq) (hasheq 'hatchery 4)))
     (define int-sb
       (make-default-macro-tactical-intent
        #:posture 'macro #:harass-enabled? #t
        #:primary-objective-xy '(155.0 . 155.0)
        #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0) (32.0 . 60.0))))
     (define-values (svs-sb _ndsb _hbsb)
       (step-squad-registry! reg-sb
                             (build-frame-perception 13500 (append probes-sb army-sb) p-ths-sb '() '()
                                                     #:supply-used 134 #:supply-cap 170 #:race 'Protoss)
                             owm-sb int-sb
                             #:ally-upgrades '(charge)))
     (define mv-sb (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-sb))
     (define hv-sb (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-a)) svs-sb))
     (define tm-sb (hash-ref (squad-registry-tether-map reg-sb) 0 (hasheq)))
     (check-not-false mv-sb)
     (check-not-false hv-sb "Snowball finisher detaches harass-prong-a (cg2) onto opposite outer mineral line")
     (check-true (hash-ref tm-sb 'pro-snowball-finisher? #f)
                 "1:11 Pro Snowball Finisher activates past 9:00 with >=1.60x army + >=1.25x income")
     (check-true (hash-ref tm-sb 'pro-snowball-finisher-push? #f)
                 "main-army pro-snowball-finisher-push? bypasses passive 'stage holds")
     (check-equal? (squad-view-state mv-sb) 'commit
                   "Snowball finisher immediately drives main-army into 'commit")
     (check-true (< (d2 (squad-record-objective-x msq-sb) (squad-record-objective-y msq-sb) 155.0 96.0) 6.0)
                 "main-army targets enemy newest outer mining expansion @(155, 96)")
     (define hsq-sb (hash-ref (squad-registry-squads reg-sb) 'harass-prong-a))
     (check-true (< (d2 (squad-record-objective-x hsq-sb) (squad-record-objective-y hsq-sb) 96.0 155.0) 10.0)
                 "harass-prong-a clamps opposite outer mineral line @(96, 155)"))

   (test-case "Local raiders defend an expansion against a push and release after it clears"
     (define intent
       (make-default-macro-tactical-intent
        #:posture 'macro #:harass-enabled? #t
        #:primary-objective-xy '(155.0 . 155.0)
        #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0) (58.0 . 60.0))))
     (define bases (list (mk-bldg 'nexus 32 32) (mk-bldg 'nexus 54 32) (mk-bldg 'nexus 58 60)))
     (define targets (list (mk-bldg 'command-center 155 155) (mk-bldg 'command-center 150 95)))
     (define core (append (mk-many 'probe 48 34 34 2.0) (mk-many 'stalker 4 54 36 1.0)
                          (mk-many 'immortal 2 54 36 1.0)))
     (define group (mk-many 'adept 4 55 36 1.0))
     (define assault (append (mk-many 'marine 12 62 62 1.5) (mk-many 'marauder 4 62 62 2.0)))
     (define (exercise attackers far? recall?)
       (define state (make-tactics-engine-state))
       (define reg (tactics-engine-state-registry state))
       (define (step frame units enemies)
         (step-tactics-engine! state
                               (build-frame-perception frame (append core units) bases enemies targets
                                                       #:supply-used 72 #:supply-cap 94 #:race 'Protoss)
                               (mk-owm-summary frame 'Terran 22 1450 (hasheq 'command-center 2)) intent))
       (define (owners)
         (remove-duplicates
          (for/list ([u (in-list group)]) (squad-registry-owner-of reg (hash-ref u 'tag)))))
       (step 8760 group '())
       (check-equal? (owners) '(harass-prong-a))
       (define raiders
         (if far?
             (for/list ([u (in-list group)]) (hash-set* u 'x 148.0 'y 95.0))
             group))
       (step 8764 raiders attackers)
       (check-equal? (owners) (if recall? '(home-defense) '(harass-prong-a)))
       (when recall?
         (step 8772 group '())
         (check-equal? (owners) '(home-defense))
         (step 9010 group '())
         (check-false (memq 'home-defense (owners)))))
     (exercise assault #f #t)
     (exercise assault #t #f)
     (exercise (list (mk-unit 'marine 62 62)) #f #f)
     (exercise (mk-many 'banshee 6 62 62 1.5) #f #f))

   (test-case "Pre-10m CG2 behind-mineral-line worker harass (<0.85x commits onto workers; >=1.15x defenders pulls out in 0f dwell)"
     (define t-ths-hr
       (list (mk-bldg 'orbital-command 32.0 32.0 #:hp 1500.0 #:sh 0.0)
             (mk-bldg 'orbital-command 54.0 32.0 #:hp 1500.0 #:sh 0.0)))
     (define scvs-hr (mk-many 'scv 38 34.0 34.0 2.0))
     ;; Pre-10m (f=8760..8806 < 13440): 12 Marines (main-army) + 4 Hellions (400v raiders)
     (define mars-12 (mk-many 'marine 12 52.0 34.0 1.5))
     (define hells-4-home (mk-many 'hellion 4 55.0 35.0 1.0))
     (define behind-pt (compute-behind-mineral-line-harass-xy #f '(150.0 . 95.0) '(32.0 . 32.0) '(155.0 . 155.0)))
     (check-true (> (car behind-pt) 153.5)
                 "compute-behind-mineral-line-harass-xy offsets behind outer expansion mineral line away from map center")
     (define reg-hr (make-squad-registry))
     (define owm-hr (mk-owm-summary 8760 'Protoss 20.0 1400.0 (hasheq 'nexus 2) 2))
     (define int-hr
       (make-default-macro-tactical-intent
        #:posture 'macro #:harass-enabled? #t
        #:primary-objective-xy '(155.0 . 155.0)
        #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
     (define e-bldgs-hr (list (mk-bldg 'nexus 155.0 155.0 #:hp 1000.0 #:sh 1000.0)
                              (mk-bldg 'nexus 150.0 95.0 #:hp 1000.0 #:sh 1000.0)
                              (mk-bldg 'pylon 143.0 95.0 #:hp 200.0 #:sh 200.0)))
     ;; Step 0 (f=8760): cohesive pre-10m army carves 4 Hellions into harass-prong-a (cg2) targeting outer expansion @(150, 95)
     (step-squad-registry! reg-hr
                           (build-frame-perception 8760 (append scvs-hr mars-12 hells-4-home) t-ths-hr
                                                   '() e-bldgs-hr
                                                   #:supply-used 58 #:supply-cap 78 #:race 'Terran)
                           owm-hr int-hr)
     (define hells-4
       (for/list ([u (in-list hells-4-home)] [i (in-range 4)])
         (hash-set* u 'x (+ 148.0 (* 0.5 i)) 'y 95.0)))
     ;; (a) f=8800: Hellions arrive at outer mineral line with 8 Probes @(153, 95) + 1 lone Stalker @(146, 95) (175v / 400v = 0.44x < 0.85x)
     (define e-probes-8 (mk-many 'probe 8 153.0 95.0 1.2))
     (define e-lone-stk (list (mk-unit 'stalker 146.0 95.0)))
     (define-values (svs-hr1 _ndhr1 _hbhr1)
       (step-squad-registry! reg-hr
                             (build-frame-perception 8800 (append scvs-hr mars-12 hells-4) t-ths-hr
                                                     (append e-probes-8 e-lone-stk) e-bldgs-hr
                                                     #:supply-used 58 #:supply-cap 78 #:race 'Terran)
                             owm-hr int-hr))
     (define hv-hr1 (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-a)) svs-hr1))
     (define tm-hr1 (hash-ref (squad-registry-tether-map reg-hr) 0 (hasheq)))
     (check-not-false hv-hr1 "Pre-10m 4 Hellions carve into harass-prong-a (cg2)")
     (check-equal? (length (squad-view-unit-tags hv-hr1)) 4)
     (check-equal? (squad-view-state hv-hr1) 'commit
                   "With <0.85x defenders (0.44x), cg2 Hellions stay in 'commit on mineral line")
     (check-true (not (not (memq 'harass-prong-a (hash-ref tm-hr1 'harass-worker-priority-sids '()))))
                 "harass-prong-a flagged in harass-worker-priority-sids when defenders <0.85x")

     ;; (b) At f=8806 (+6f dwell!), 4 Stalkers arrive (700v / 400v = 1.75x >= 1.15x defenders) -> instant 0f pullout to 'retreat!
     (define e-stks-4 (mk-many 'stalker 4 145.0 95.0 1.0))
     (define-values (svs-hr2 _ndhr2 _hbhr2)
       (step-squad-registry! reg-hr
                             (build-frame-perception 8806 (append scvs-hr mars-12 hells-4) t-ths-hr
                                                     (append e-probes-8 e-stks-4) e-bldgs-hr
                                                     #:supply-used 58 #:supply-cap 78 #:race 'Terran)
                             owm-hr int-hr))
     (define hv-hr2 (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-a)) svs-hr2))
     (check-not-false hv-hr2)
     (check-equal? (squad-view-state hv-hr2) 'retreat
                   "When >=1.15x defenders arrive, cg2 raiders immediately pull out to 'retreat with 0f dwell"))

   ;; --------------------------------------------------------------------------
   ;; 12. Continuous Twin-IQL + CVaR Posture Arbiter, Schmitt Hysteresis & Hard Gates
   ;; --------------------------------------------------------------------------
   (test-case "Continuous Twin-IQL + CVaR arbiter shifts J(s,m) across commit/standoff/retreat, enforces +0.08 Schmitt hysteresis, zeroes skirmish IQL, and preserves G1..G13 hard gates"
     (define (mk-test-goal-dir adv-push adv-hold adv-retreat [adv-harass 0.0])
       (goal-directive
        #f
        (goal-activations 0.5 0.5 0.5 0.5 0.5 0.6 0.5 0.5 0.2 0.2)
        (flvector 0.15 0.15 0.40 0.10 0.10 0.10)
        (flvector 0.40 0.40 0.20 0.15)
        (flvector 0.40 0.35 0.15 0.10)
        0.10
        (hasheq 'workers 0.1 'min-bank 0.0 'gas-bank 0.0 'tech 0.1 'army-parity 0.2)
        0.20
        0.20
        (flvector 0.20 0.20 0.0 adv-push adv-hold adv-retreat adv-harass)))

     (define p-ths-arb
       (list (mk-bldg 'nexus 32.0 32.0 #:hp 1000.0 #:sh 1000.0)
             (mk-bldg 'nexus 54.0 32.0 #:hp 1000.0 #:sh 1000.0)))
     (define probes-arb (mk-many 'probe 44 34.0 34.0 2.0))
     ;; Even 24-supply Stalker vanguard @(102, 102) vs 24-supply Roach line @(116, 116) (~19.8t > 14.2t standoff)
     (define ally-stks-12 (mk-many 'stalker 12 102.0 102.0 1.2))
     (define enemy-rchs-12 (mk-many 'roach 12 116.0 116.0 1.2))
     (define e-th-arb (list (mk-bldg 'hatchery 150.0 150.0 #:hp 1500.0 #:sh 0.0)))
     (define owm-arb (mk-owm-summary 11000 'Zerg 24.0 1200.0 (hasheq 'hatchery 2) 0))
     (define int-arb
       (make-default-macro-tactical-intent
        #:posture 'macro #:harass-enabled? #f
        #:primary-objective-xy '(150.0 . 150.0)
        #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
     (define (run-arbiter-case init-state gd)
       (define r0 (make-squad-registry))
       (for ([u (in-list ally-stks-12)])
         (hash-set! (squad-registry-tag-owner r0) (hash-ref u 'id) 'main-army))
       (define msq (hash-ref (squad-registry-squads r0) 'main-army))
       (set-squad-record-state! msq init-state)
       (set-squad-record-state-entered-frame! msq 10900)
       (define-values (svs _nd _hb)
         (step-squad-registry! r0
                               (build-frame-perception 11000 (append probes-arb ally-stks-12) p-ths-arb
                                                       enemy-rchs-12 e-th-arb
                                                       #:supply-used 68 #:supply-cap 100 #:race 'Protoss)
                               owm-arb int-arb
                               #:goal-directive gd))
       (values (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs)
               (hash-ref (squad-registry-tether-map r0) 0 (hasheq))))

     ;; (a) Positive Twin-IQL push advantage (+0.75) drives arbiter mode & state to 'commit
     (define-values (mv-push tm-push)
       (run-arbiter-case 'stage (mk-test-goal-dir 0.75 -0.35 -0.45)))
     (check-equal? (hash-ref tm-push 'iql-cvar-arbiter-mode #f) 'commit)
     (check-equal? (squad-view-state mv-push) 'commit
                   "Positive Twin-IQL adv-push shifts continuous J(s,m) into 'commit")

     ;; (b) Positive Twin-IQL hold advantage (+0.75) holds 'stage ('standoff)
     (define-values (mv-hold tm-hold)
       (run-arbiter-case 'stage (mk-test-goal-dir -0.45 0.75 -0.35)))
     (check-equal? (hash-ref tm-hold 'iql-cvar-arbiter-mode #f) 'standoff)
     (check-equal? (squad-view-state mv-hold) 'stage
                   "Positive Twin-IQL adv-hold shifts continuous J(s,m) into 'stage")

     ;; (c) Strong Twin-IQL retreat advantage (+0.95) pulls squad into 'retreat even from >14.2t standoff
     (define-values (mv-ret tm-ret)
       (run-arbiter-case 'stage (mk-test-goal-dir -0.55 -0.35 0.95)))
     (check-equal? (hash-ref tm-ret 'iql-cvar-arbiter-mode #f) 'retreat)
     (check-equal? (squad-view-state mv-ret) 'retreat
                   "Strong Twin-IQL adv-retreat shifts continuous J(s,m) into strategic 'retreat")

     ;; (d) +0.08 Schmitt hysteresis prevents mode chatter on borderline scores
     (define-values (_mvc0 tm-cal)
       (run-arbiter-case 'regroup (mk-test-goal-dir 0.0 0.0 -0.50)))
     (define sc-cal (hash-ref tm-cal 'iql-cvar-arbiter-scores))
     ;; Pick adv-hold so un-biased j-commit and j-standoff sit within 0.01 (< 0.08 Schmitt band)
     (define base-diff (- (flvector-ref sc-cal 0) (flvector-ref sc-cal 1)))
     (define tie-adv-hold (/ base-diff 0.45))
     (define gd-tie (mk-test-goal-dir 0.0 tie-adv-hold -0.50))
     (define-values (mv-stay-c tm-stay-c) (run-arbiter-case 'commit gd-tie))
     (define-values (mv-stay-s tm-stay-s) (run-arbiter-case 'stage gd-tie))
     (check-equal? (hash-ref tm-stay-c 'iql-cvar-arbiter-mode #f) 'commit
                   "Schmitt +0.08 bias retains 'commit when prev-state is 'commit on tied utility")
     (check-equal? (squad-view-state mv-stay-c) 'commit)
     (check-equal? (hash-ref tm-stay-s 'iql-cvar-arbiter-mode #f) 'standoff
                   "Schmitt +0.08 bias retains 'standoff when prev-state is 'stage on tied utility")
     (check-equal? (squad-view-state mv-stay-s) 'stage)

     ;; (e) skirmish-mode? (0 bases, owm = #f) forces iql-tactical-advantages = #fl(0 0 0 0 0 0 0)
     (define reg-sk (make-squad-registry))
     (for ([u (in-list ally-stks-12)])
       (hash-set! (squad-registry-tag-owner reg-sk) (hash-ref u 'id) 'main-army))
     (step-squad-registry! reg-sk
                           (build-frame-perception 500 ally-stks-12 '() enemy-rchs-12 '()
                                                   #:supply-used 24 #:supply-cap 30 #:race 'Protoss)
                           #f
                           (make-default-macro-tactical-intent #:posture 'macro #:primary-objective-xy '(116.0 . 116.0))
                           #:goal-directive (mk-test-goal-dir 1.20 -0.80 -0.80))
     (define sk-iql (hash-ref (hash-ref (squad-registry-tether-map reg-sk) 0 (hasheq)) 'iql-tactical-advantages #f))
     (check-equal? sk-iql (flvector 0.0 0.0 0.0 0.0 0.0 0.0 0.0)
                   "Skirmish/Arena mode zeroes Twin-IQL vector so micro drills match pure combat-sim")

     ;; (f) Hard Gate G7 (>=3 Sieged Tanks defending choke with no undefended alt base) overrides even +1.20 adv-push!
     (define reg-g7 (make-squad-registry))
     (for ([u (in-list ally-stks-12)])
       (hash-set! (squad-registry-tag-owner reg-g7) (hash-ref u 'id) 'main-army))
     (define e-tanks-4 (mk-many 'siege-tank-sieged 4 114.0 114.0 1.0))
     (define e-th-fort (list (mk-bldg 'command-center 118.0 118.0 #:hp 1500.0 #:sh 0.0)))
     (define-values (svs-g7 _ndg7 _hbg7)
       (step-squad-registry! reg-g7
                             (build-frame-perception 11200 (append probes-arb ally-stks-12) p-ths-arb
                                                     e-tanks-4 e-th-fort
                                                     #:supply-used 68 #:supply-cap 100 #:race 'Protoss)
                             (mk-owm-summary 11200 'Terran 24.0 1400.0 (hasheq 'command-center 1) 4)
                             (struct-copy macro-tactical-intent int-arb
                                          [primary-objective-xy '(118.0 . 118.0)])
                             #:goal-directive (mk-test-goal-dir 1.20 -0.80 -0.80)))
     (define mv-g7 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-g7))
     (check-true (not (eq? (squad-view-state mv-g7) 'commit))
                 "Hard Gate G7 blocks short-range ground suicide into 4 Sieged Tanks despite +1.20 IQL push")
     (check-true (>= (sim-verdict-standoff-radius (squad-view-verdict mv-g7)) 15.5)
                 "Hard Gate G7 enforces >=15.5t standoff outside 13.0t Sieged Tank line"))

   ;; --------------------------------------------------------------------------
   ;; 13. Outer-Base Anti-Runby Garrison vs Hyper-Mobile Mass-Marine / Speedling Floods
   ;; --------------------------------------------------------------------------
   (test-case "Outer-base anti-runby anchor stations sticky 4..6-supply garrison at outer Battery/Spine on >=4 bases vs >=65% Marine/Speedling clades"
     (define p-ths-4
       (list (mk-bldg 'nexus 32.0 32.0 #:hp 1000.0 #:sh 1000.0)
             (mk-bldg 'nexus 54.0 32.0 #:hp 1000.0 #:sh 1000.0)
             (mk-bldg 'nexus 32.0 64.0 #:hp 1000.0 #:sh 1000.0)
             (mk-bldg 'nexus 90.0 32.0 #:hp 1000.0 #:sh 1000.0)))
     (define outer-bat (mk-bldg 'shield-battery 93.0 33.0 #:hp 150.0 #:sh 150.0))
     (define probes-64 (mk-many 'probe 64 36.0 34.0 2.5))
     (define p-army
       (append (mk-many 'zealot 3 88.0 33.0 1.0)    ; 6 sup near outer 4th base
               (mk-many 'stalker 14 72.0 72.0 1.8))) ; 28 sup main army
     (define owm-mass-marine (make-opponent-world-model 'Terran))
     (set-opponent-world-model-last-summary!
      owm-mass-marine
      (struct-copy opponent-world-summary
                   (mk-owm-summary 15000 'Terran 42.0 2100.0 (hasheq 'orbital-command 4 'barracks 8) 0)
                   [known-unit-counts (hasheq 'marine 36 'medivac 2)])) ; 36 / 40 = 90% >= 65% mobile light & marine >= 24!
     (define int-4b
       (make-default-macro-tactical-intent
        #:posture 'macro #:harass-enabled? #f
        #:primary-objective-xy '(155.0 . 155.0)
        #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0) (32.0 . 64.0) (90.0 . 32.0))))
     (define reg-gar (make-squad-registry))
     (define-values (svs-g1 _ndg1 _hbg1)
       (step-squad-registry! reg-gar
                             (build-frame-perception 15000 (append probes-64 p-army)
                                                     (append p-ths-4 (list outer-bat))
                                                     '() '()
                                                     #:supply-used 98 #:supply-cap 140 #:race 'Protoss)
                             owm-mass-marine int-4b))
     (define tm-g1 (hash-ref (squad-registry-tether-map reg-gar) 0 (hasheq)))
     (define hd-g1 (findf (lambda (sv) (eq? (squad-view-id sv) 'home-defense)) svs-g1))
     (check-true (hash-ref tm-g1 'outer-runby-garrison-active? #f)
                 ">=4 bases vs 36-Marine (90% mobile light) clade activates outer-runby-garrison-active?")
     (check-not-false hd-g1 "Outer-base anti-runby garrison stations defenders in 'home-defense")
     (check-true (and (>= (squad-view-supply hd-g1) 4.0) (<= (squad-view-supply hd-g1) 6.0))
                 (format "Outer-base garrison supply (~a) sits cleanly inside 4.0..6.0 supply budget" (squad-view-supply hd-g1)))
     (define hsq-gar (hash-ref (squad-registry-squads reg-gar) 'home-defense))
     (check-true (<= (d2 (squad-record-anchor-x hsq-gar) (squad-record-anchor-y hsq-gar) 93.0 33.0) 2.5)
                 "Peacetime outer-base garrison anchors at outer Shield Battery @(93, 33)")

     ;; Advance +100 frames (> HOME-CLEAR-MERGE-FRAMES = 64f) in peacetime: sticky garrison must NOT dissolve into main-army!
     (define-values (svs-g2 _ndg2 _hbg2)
       (step-squad-registry! reg-gar
                             (build-frame-perception 15100 (append probes-64 p-army)
                                                     (append p-ths-4 (list outer-bat))
                                                     '() '()
                                                     #:supply-used 98 #:supply-cap 140 #:race 'Protoss)
                             owm-mass-marine int-4b))
     (define hd-g2 (findf (lambda (sv) (eq? (squad-view-id sv) 'home-defense)) svs-g2))
     (check-not-false hd-g2 "Sticky outer-base garrison remains stationed past 64f peacetime merge window")
     (check-equal? (squad-view-unit-tags hd-g2) (squad-view-unit-tags hd-g1)
                   "Sticky outer-base garrison keeps identical unit tags without churning")

     ;; Negative guard 1: <4 bases (3 bases) keeps outer-runby-garrison-active? = #f
     (define reg-3b (make-squad-registry))
     (step-squad-registry! reg-3b
                           (build-frame-perception 15000 (append probes-64 p-army)
                                                   (take p-ths-4 3) '() '()
                                                   #:supply-used 98 #:supply-cap 140 #:race 'Protoss)
                           owm-mass-marine
                           (struct-copy macro-tactical-intent int-4b
                                        [defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0) (32.0 . 64.0))]))
     (check-false (hash-ref (hash-ref (squad-registry-tether-map reg-3b) 0 (hasheq)) 'outer-runby-garrison-active? #f)
                  "<4 bases does not split an outer-base anti-runby garrison")

     ;; Negative guard 2: 4 bases vs heavy Mech clade (8 Tanks + 4 Thors, 0% mobile light) keeps garrison inactive
     (define owm-mech (make-opponent-world-model 'Terran))
     (set-opponent-world-model-last-summary!
      owm-mech
      (struct-copy opponent-world-summary
                   (mk-owm-summary 15000 'Terran 48.0 3400.0 (hasheq 'orbital-command 4 'factory 5) 8)
                   [known-unit-counts (hasheq 'siege-tank-sieged 8 'thor 4)]))
     (define reg-mech (make-squad-registry))
     (step-squad-registry! reg-mech
                           (build-frame-perception 15000 (append probes-64 p-army)
                                                   (append p-ths-4 (list outer-bat)) '() '()
                                                   #:supply-used 98 #:supply-cap 140 #:race 'Protoss)
                           owm-mech int-4b)
     (check-false (hash-ref (hash-ref (squad-registry-tether-map reg-mech) 0 (hasheq)) 'outer-runby-garrison-active? #f)
                  "Heavy Mech clade (<65% mobile light) keeps full army together without outer runby split"))

   ;; --------------------------------------------------------------------------
   ;; W72-P0-4.2: Standoff 3.5s (78f) Forward Spell-Excursion for Casters & >=2 Disabled-Anchor Commit Bonus
   ;; --------------------------------------------------------------------------
   (test-case "W72-P0-4.2: Standoff 3.5s (78f) caster excursion projects Viper/Ghost/HT/Raven to cast_range - 0.5t avoiding PD, peels after cast/78f/<60% EHP, and commits main-army on >=2 disabled siege anchors"
     (define z-ths-ex
       (list (mk-bldg 'hive 32.0 32.0 #:hp 2500.0)
             (mk-bldg 'hatchery 54.0 32.0 #:hp 1500.0)
             (mk-bldg 'hatchery 32.0 64.0 #:hp 1500.0)))
     (define drones-ex (mk-many 'drone 50 34.0 34.0 2.0))
     ;; Main Zerg ground army staging around (64, 48) facing entrenched 6-Siege-Tank + Bio wall @(82, 62) (~22.8t away, inside 16..28t!)
     (define z-main-ex
       (append (mk-many 'roach 10 64.0 48.0 1.4)
               (mk-many 'hydralisk 8 63.0 47.0 1.4)))
     (define viper-110
       (hash-set* (mk-unit 'viper 61.0 46.0 #:flying? #t) 'energy 110.0))
     (define viper-80
       (hash-set* (mk-unit 'viper 60.5 45.5 #:flying? #t) 'energy 80.0))
     (define e-tank-line
       (append (mk-many 'siege-tank-sieged 6 82.0 62.0 1.1)
               (mk-many 'marine 18 81.0 61.0 1.5)))
     ;; Place an enemy Missile Turret on the direct upper-left ray @(74.5, 58.0) to verify lateral PD avoidance
     (define e-pd-turret (list (mk-bldg 'missile-turret 74.5 58.0 #:hp 250.0)))
     (define owm-ex (mk-owm-summary 12000 'Terran 44.0 2500.0 (hasheq 'orbital-command 3 'factory 3) 3))
     (define int-ex
       (make-default-macro-tactical-intent
        #:posture 'macro #:harass-enabled? #f
        #:primary-objective-xy '(82.0 . 62.0)
        #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0) (32.0 . 64.0))))
     (define reg-ex (make-squad-registry))
     (for ([u (in-list (append z-main-ex (list viper-110 viper-80)))])
       (hash-set! (squad-registry-tag-owner reg-ex) (hash-ref u 'id) 'main-army))

     ;; Tick 1 (f=12000): main-army holds standoff ('stage) vs 6 Sieged Tanks; both Vipers launch 78f excursion in 'harass-prong-b
     (define-values (svs-ex1 _ndex1 _hbex1)
       (step-squad-registry! reg-ex
                             (build-frame-perception 12000 (append drones-ex z-main-ex (list viper-110 viper-80))
                                                     z-ths-ex e-tank-line e-pd-turret
                                                     #:supply-used 112 #:supply-cap 150 #:race 'Zerg)
                             owm-ex int-ex))
     (define mv-ex1 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-ex1))
     (define hpb-ex1 (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-b)) svs-ex1))
     (check-not-false mv-ex1)
     (check-equal? (squad-view-state mv-ex1) 'stage "main-army holds standoff ('stage) outside unblinded 6-Tank wall")
     (check-not-false hpb-ex1 "Charged Vipers (>=75e, >=60% EHP) launch forward excursion in 'harass-prong-b")
     (check-equal? (sort (squad-view-unit-tags hpb-ex1) <)
                   (sort (list (hash-ref viper-110 'id) (hash-ref viper-80 'id)) <))
     (define hpb-sq1 (hash-ref (squad-registry-squads reg-ex) 'harass-prong-b))
     (define ex-obj-x (squad-record-objective-x hpb-sq1))
     (define ex-obj-y (squad-record-objective-y hpb-sq1))
     (define min-d-tank
       (apply min (map (lambda (tk) (d2 ex-obj-x ex-obj-y (hash-ref tk 'x) (hash-ref tk 'y)))
                       (take e-tank-line 6))))
     (check-true (and (>= min-d-tank 7.5) (<= min-d-tank 11.2))
                 (format "Excursion objective sits inside 8.8..10.5t Cloud/Abduct cast ring (got ~a)" min-d-tank))
     (check-true (> (d2 ex-obj-x ex-obj-y 74.5 58.0) 8.0)
                 "Lateral PD-avoidance ray steers Viper excursion outside Missile Turret lethal core")

     ;; Tick 2 (f=12020, <78f): Viper-110 spends energy (35e < 75e) and Viper-80 drops to 40% HP (<60% EHP) -> BOTH peel back immediately!
     (define viper-110-spent (hash-set* viper-110 'energy 35.0))
     (define viper-80-hurt (hash-set* viper-80 'hp 55.0 'health 55.0)) ; 55 / 150 = 36.7% < 60%
     (define-values (svs-ex2 _ndex2 _hbex2)
       (step-squad-registry! reg-ex
                             (build-frame-perception 12020 (append drones-ex z-main-ex (list viper-110-spent viper-80-hurt))
                                                     z-ths-ex e-tank-line e-pd-turret
                                                     #:supply-used 112 #:supply-cap 150 #:race 'Zerg)
                             owm-ex int-ex))
     (check-false (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-b)) svs-ex2)
                  "Cast-spent (<75e) and <60% EHP casters immediately peel out of 'harass-prong-b")

     ;; Tick 3 (f=12100, >45f peel breather): Fresh Raven (>=50e -> 8.8t Matrix) also projects excursion & bounds to 78f!
     (define reg-rv (make-squad-registry))
     (define t-main-rv (append (mk-many 'marine 14 64.0 48.0 1.4) (mk-many 'marauder 6 63.0 47.0 1.3)))
     (define raven-60 (hash-set* (mk-unit 'raven 61.0 46.0 #:flying? #t) 'energy 60.0))
     (for ([u (in-list t-main-rv)])
       (hash-set! (squad-registry-tag-owner reg-rv) (hash-ref u 'id) 'main-army))
     (hash-set! (squad-registry-tag-owner reg-rv) (hash-ref raven-60 'id) 'detectors-support)
     (define-values (svs-rv1 _ndrv1 _hbrv1)
       (step-squad-registry! reg-rv
                             (build-frame-perception 12100 (append t-main-rv (list raven-60))
                                                     (list (mk-bldg 'orbital-command 32.0 32.0) (mk-bldg 'orbital-command 54.0 32.0))
                                                     e-tank-line '()
                                                     #:supply-used 86 #:supply-cap 120 #:race 'Terran)
                             owm-ex int-ex))
     (define hpb-rv1 (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-b)) svs-rv1))
     (check-not-false hpb-rv1 ">=50e Raven launches 8.8t Interference Matrix standoff excursion")
     ;; Advance +82f (> 78f = 3.5s max excursion cap): Raven MUST peel back even if still >=50e!
     (define-values (svs-rv2 _ndrv2 _hbrv2)
       (step-squad-registry! reg-rv
                             (build-frame-perception 12182 (append t-main-rv (list raven-60))
                                                     (list (mk-bldg 'orbital-command 32.0 32.0) (mk-bldg 'orbital-command 54.0 32.0))
                                                     e-tank-line '()
                                                     #:supply-used 86 #:supply-cap 120 #:race 'Terran)
                             owm-ex int-ex))
     (check-false (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-b)) svs-rv2)
                  "Standoff caster excursion strictly terminates and peels back after 78f (3.5s) max window")

     ;; Tick 4: >=2 enemy Sieged Tanks Clouded (buff 83) -> main-army immediately receives commit bonus & breaches!
     (define e-tank-line-clouded
       (append (map (lambda (tk) (hash-set* tk 'buffs '(83))) (take e-tank-line 3))
               (drop e-tank-line 3)))
     (define-values (svs-ex4 _ndex4 _hbex4)
       (step-squad-registry! reg-ex
                             (build-frame-perception 12120 (append drones-ex z-main-ex (list viper-110-spent))
                                                     z-ths-ex e-tank-line-clouded '()
                                                     #:supply-used 112 #:supply-cap 150 #:race 'Zerg)
                             owm-ex int-ex))
     (define mv-ex4 (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-ex4))
     (check-equal? (squad-view-state mv-ex4) 'commit
                   ">=2 Clouded enemy Sieged Tanks release tank-line-suicide-hold? and trigger immediate main-army 'commit"))

   ;; --------------------------------------------------------------------------
   ;; W72-P1-5.1 & P1-5.3: Pre-10m 4..8-Supply cg2 Bypass Raider & 0% Small-Poke Main-Army Hijack
   ;; --------------------------------------------------------------------------
   (test-case "W72-P1-5.1 & 5.3: Pre-10m cg2 bypass raider stays active under outer-siege-regroup?, and <=10-sup outer pokes carve 1.3..1.6x locally with 0% main-army hijack"
     ;; (A) P1-5.1: <10m (f=9000 < 13440), outer 3rd under 16-sup enemy siege (outer-siege-regroup? = #t),
     ;; Main & Nat unbreached, total combat supply >= 18 -> 10 Speedlings (5.0 sup) still launch to unwalled enemy outer 3rd!
     (define z-ths-p1
       (list (mk-bldg 'lair 32.0 32.0 #:hp 2000.0)
             (mk-bldg 'hatchery 54.0 32.0 #:hp 1500.0)
             (mk-bldg 'hatchery 32.0 68.0 #:hp 1500.0)))
     (define drones-p1 (mk-many 'drone 44 33.0 33.0 2.0))
     (define z-core-p1
       (append (mk-many 'roach 7 50.0 34.0 1.2)      ; 14.0 sup core near Nat
               (mk-many 'zergling 10 52.0 36.0 1.2))) ; 5.0 sup Speedlings -> total 19.0 >= 18.0 sup!
     ;; Enemy 32-supply push sieging outer 3rd @(32, 68) (<0.78x parity -> outer-siege-regroup? = #t) while Main & Nat are >30t unbreached
     (define e-siege-3rd
       (append (mk-many 'stalker 8 34.0 74.0 1.2)
               (mk-many 'immortal 4 35.0 75.0 1.0)))
     ;; Unwalled enemy 3rd Nexus @(140, 96) far from enemy Main @(160, 160)
     (define e-unwalled-3rd (list (mk-bldg 'nexus 140.0 96.0 #:hp 1000.0 #:sh 1000.0)))
     (define owm-p1 (mk-owm-summary 9000 'Protoss 26.0 1800.0 (hasheq 'nexus 3 'gateway 5) 3))
     (define int-p1
       (make-default-macro-tactical-intent
        #:posture 'macro #:harass-enabled? #t
        #:primary-objective-xy '(160.0 . 160.0)
        #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0) (32.0 . 68.0))))
     (define reg-p1 (make-squad-registry))
     (for ([u (in-list z-core-p1)])
       (hash-set! (squad-registry-tag-owner reg-p1) (hash-ref u 'id) 'main-army))
     (define-values (svs-p1 _ndp1 _hbp1)
       (step-squad-registry! reg-p1
                             (build-frame-perception 9000 (append drones-p1 z-core-p1)
                                                     z-ths-p1 e-siege-3rd e-unwalled-3rd
                                                     #:supply-used 72 #:supply-cap 100 #:race 'Zerg)
                             owm-p1 int-p1
                             #:ally-upgrades '(metabolic-boost)))
     (check-true (hash-ref (squad-registry-visited-sweep-pads reg-p1) 'outer-siege-regroup? #f)
                 "Scenario actively triggers outer-siege-regroup? = #t on outer 3rd")
     (define hpa-p1 (findf (lambda (sv) (eq? (squad-view-id sv) 'harass-prong-a)) svs-p1))
     (check-not-false hpa-p1 "Pre-10m 4..8-sup Speedling raider pack stays active in 'harass-prong-a despite outer-siege-regroup?")
     (check-true (and (>= (squad-view-supply hpa-p1) 4.0) (<= (squad-view-supply hpa-p1) 8.0))
                 (format "Bypass raider supply (~a) sits cleanly inside 4..8 supply band" (squad-view-supply hpa-p1)))

     ;; (B) P1-5.3: 4 Zealots (8.0 <= 10.0 supply) poke Terran 3rd @(38.5, 66.5) while Terran main-army
     ;; stages at Natural @(58.0, 40.0) (<=22t of Natural @(56.5, 36.5), 32.8t from 3rd poke).
     ;; Verify local 'home-defense carve (1.3..1.6x threat supply) and 0% main-army objective hijack!
     (define t-ths-mp
       (list (mk-bldg 'orbital-command 32.5 32.5 #:hp 1500.0)
             (mk-bldg 'orbital-command 56.5 36.5 #:hp 1500.0)
             (mk-bldg 'orbital-command 38.5 66.5 #:hp 1500.0)
             (mk-bldg 'planetary-fortress 82.5 38.5 #:hp 1500.0)))
     (define scvs-mp (mk-many 'scv 56 34.0 33.0 2.0))
     (define t-main-mp
       (append (mk-many 'marine 18 58.0 40.0 1.5)
               (mk-many 'marauder 8 58.5 40.5 1.3)
               (mk-many 'siege-tank-sieged 2 57.0 39.0 0.8))) ; 40.0 sup main-army staging right at Natural!
     (define e-poke-4z (mk-many 'zealot 4 38.5 66.5 1.0)) ; 8.0 supply <= 10.0 small poke at 3rd!
     (define owm-mp (mk-owm-summary 11648 'Protoss 48.0 2800.0 (hasheq 'nexus 3 'robotics-facility 1) 3))
     (define int-mp
       (make-default-macro-tactical-intent
        #:posture 'macro #:harass-enabled? #t
        #:primary-objective-xy '(143.5 . 165.5)
        #:defend-bases-xy '((32.5 . 32.5) (56.5 . 36.5) (38.5 . 66.5) (82.5 . 38.5))))
     (define reg-mp (make-squad-registry))
     (for ([u (in-list t-main-mp)])
       (hash-set! (squad-registry-tag-owner reg-mp) (hash-ref u 'id) 'main-army))
     (define-values (svs-mp _ndmp _hbmp)
       (step-squad-registry! reg-mp
                             (build-frame-perception 11648 (append scvs-mp t-main-mp)
                                                     t-ths-mp e-poke-4z '()
                                                     #:supply-used 118 #:supply-cap 150 #:race 'Terran)
                             owm-mp int-mp
                             #:ally-upgrades '(stimpack combat-shield)))
     (define mv-mp (findf (lambda (sv) (eq? (squad-view-id sv) 'main-army)) svs-mp))
     (define hd-mp (findf (lambda (sv) (eq? (squad-view-id sv) 'home-defense)) svs-mp))
     (check-not-false mv-mp "main-army remains intact and is NOT dumped into 'home-defense by 4-Zealot poke")
     (check-not-false hd-mp "Proportional local defenders are carved into 'home-defense against 4-Zealot poke")
     (check-true (and (>= (squad-view-supply hd-mp) 6.0) (<= (squad-view-supply hd-mp) 13.0))
                 (format "Local poke carve (~a sup) stays bounded to 1.3..1.6x of 8-sup threat" (squad-view-supply hd-mp)))
     (define msq-mp (hash-ref (squad-registry-squads reg-mp) 'main-army))
     (define m-obj-d-to-poke
       (d2 (squad-record-objective-x msq-mp) (squad-record-objective-y msq-mp) 38.5 66.5))
     (check-true (> m-obj-d-to-poke 18.0)
                 (format "0% main-army hijack: main-army objective stays >18.0t away from 4-Zealot poke (got ~a)" m-obj-d-to-poke)))))

(define fails (run-tests w63-squad-registry-suite))
(if (= fails 0)
    (displayln "squad-registry-test: ALL PASSED")
    (exit 1))
