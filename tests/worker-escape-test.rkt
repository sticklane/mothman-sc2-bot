#lang racket/base
(require rackunit racket/list racket/set
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/fairplay/human-attention-controller.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/perception/worker-route.rkt"
         "../lib/perception/impact-memory.rkt"
         (only-in "../lib/tactics/squad-micro.rkt" extract-live-hazards)
         "../lib/plan/worker-saturation-policy.rkt"
         "../lib/tactics/worker-escape.rkt"
         "../lib/tactics/mineral-line-defense.rkt")

(define (unit tag sym x y)
  (hash 'id tag 'type sym 'x x 'y y 'build-progress 1.0 'hp 40 'max-hp 40))
(define workers
  (for/list ([id (in-range 100 112)])
    (hash-set (unit id 'drone 80.0 (+ 40.0 (* 0.3 (- id 105)))) 'order-ability-id 0)))
(define ht (hash-set (unit 200 'high-templar 93.0 40.0) 'energy 75.0))
(define storm (vector 83.0 40.0 1.5 2.35 2.85))
(define (move w x y)
  (hash-set* w 'order-ability-id 16 'order-target-x x 'order-target-y y))

(define (plan ws enemies circles #:proposed [proposed (hasheqv)] #:path [path #f])
  (worker-escapes (build-frame-perception 11000 ws null enemies null #:race 'Zerg)
                  path ws circles (hasheqv) (lambda (w) #t) proposed))

(test-case "Only exposed idle workers need a new shelter"
  (define w (unit 111 'drone 80.0 40.0))
  (define tank (unit 901 'siege-tank-sieged 91.5 40.0))
  (define ws (list w))
  (define foes (list tank))
  (define fp (build-frame-perception 11000 ws null foes null #:race 'Zerg))
  (define (free? _) #t)
  (for ([other (list (hash-set tank 'snapshot? #t) (hash-set tank 'display-type 2)
                     (hash-set tank 'x 96.0) (hash-set tank 'x 81.5)
                     (unit 902 'phoenix 82.0 40.0))])
    (check-true (hash-empty? (plan ws (list other) null))))
  (check-true (hash-empty? (plan (list (move w 70.0 40.0)) foes null)))
  (check-true (hash-empty? (plan ws foes null #:proposed (hasheqv 111 (cons 70.0 40.0)))))
  (check-true (hash-empty? (worker-escapes fp #f ws null (hasheqv) free? (hasheqv)
                                           #:raid-pending? free?)))
  (check-true (hash-empty? (worker-escapes fp #f ws null (hasheqv) free? (hasheqv)
                                           #:halls (list (unit 500 'hatchery 75.0 40.0)))))
  (check-true (pair? (hash-ref (plan ws (list (unit 902 'marine 84.0 40.0)) null) 111)))
  (define pt (hash-ref (plan ws foes null) 111))
  (check-true (< (car pt) 77.0)))

(for ([camera-y '(18.0 68.0)])
  (test-case (format "Revisit a depleted base under siege from camera y=~a" camera-y)
    (define rt (make-live-bot-runtime #:race 'Protoss))
    (define probes
      (for/list ([id (in-range 100 115)])
        (unit id 'probe (+ 135.0 (* 0.5 (modulo id 3))) (+ 23.5 (* 0.4 (modulo id 5))))))
    (define obs
      (hash 'race 'Protoss 'enemy-race 'Terran 'base-x 124.5 'base-y 15.5
            'natural-x 99.5 'natural-y 42.5 'enemy-x 15.5 'enemy-y 120.5
            'map-width 140 'map-height 136 'minerals 4 'gas 2 'supply-used 32 'supply-cap 64
            'ally-units probes 'ally-buildings (list (unit 200 'nexus 124.5 15.5)
                                                     (unit 201 'nexus 126.5 68.5))))
    (define (step f enemies)
      (define out (step-live-bot-runtime! rt (hash-set* obs 'frame f 'enemy-units enemies)
                                          #:skip-sexp-roundtrip? #t))
      (fairplay-step-result-wire-unit-commands (hash-ref out 'fairplay-step-result)))
    (step 23316 null)
    (reset-human-attention-controller! (rt-attention-controller rt)
                                       #:initial-cam-x 126.0 #:initial-cam-y camera-y)
    (define seen (mutable-seteqv))
    (for* ([f (in-range 23320 23368 4)]
           [cmd (in-list (step f (list (unit 300 'siege-tank-sieged 135.0 35.0))))]
           #:when (= 16 (fairplay-unit-cmd-ability-id cmd))
           [tag (in-list (fairplay-unit-cmd-unit-tags cmd))] #:when (<= 100 tag 114))
      (check-true (< (fairplay-unit-cmd-target-y cmd) 21.0))
      (set-add! seen tag))
    (check-equal? (set-count seen) (length probes))))

(test-case "Both squads and workers remember Bile until impact, independent of ownership"
  (define m (make-impact-memory))
  (define own (hash 'x 83.0 'y 40.0 'type 'corrosive-bile 'alliance 1))
  (define hostile
    (car (hash-ref (parse-frame-state-sexp
                    (list 'frame-state 'effects (list (hash 'x 87.0 'y 40.0 'effect-id 11 'alliance 4))))
                   'effects)))
  (check-eq? (hash-ref hostile 'type) 'corrosive-bile)
  (define (step f . effects)
    (hash-ref (with-pending-impacts! m (hash 'frame f 'effects effects)) 'effects))
  (define (check-hazards effects n)
    (check-equal? (length (extract-live-hazards #f 80.0 40.0 effects)) n)
    (check-equal? (length (extract-hostile-keepout-circles effects)) n))
  (check-equal? (step 100 own) (list own))
  (check-equal? (step 104 own hostile) (list own hostile))
  (check-equal? (step 108 hostile (hash-set own 'type 'psi-storm))
                (list hostile (hash-set own 'type 'psi-storm) own))
  (check-hazards (step 112) 2)
  (check-hazards (step 122) 2)
  (check-hazards (step 123) 1)
  (check-hazards (step 126) 1)
  (check-hazards (step 127) 0)
  (step 128 own)
  (check-hazards (step 127) 0)
  (step 130 own)
  (reset-impact-memory! m)
  (check-hazards (step 131) 0))

(test-case "Both armies take storm damage even when SC2 omits the radius"
  (for* ([fields (list (hash 'effect-id 1) (hash 'type 'psi-storm) (hash 'type 'psionic-storm))]
         [side '(1 4)])
    (define ef (hash-set* fields 'alliance side 'radius 0.0 'x 83.0 'y 40.0))
    (check-equal? (extract-hostile-keepout-circles (list ef)) (list (vector 83.0 40.0 2.85)))))

(test-case "Interrupt a dangerous crossing, preserve an outward order and ignore a safe flank"
  (define ws (list (move (car workers) 92.0 40.0)
                   (move (unit 120 'drone 82.0 40.0) 75.0 40.0)
                   (move (unit 121 'drone 82.0 51.0) 90.0 51.0)))
  (define actions (plan ws null (list storm)))
  (check-false (worker-route-hazard (list storm) 82.0 40.0 75.0 40.0))
  (check-equal? (hash-ref actions 120) #f)
  (check-false (hash-has-key? actions 121))
  (define pt (hash-ref actions 100))
  (check-false (worker-route-hazard (list storm) 80.0 38.5 (car pt) (cdr pt)))
  (check-true (hash-empty? (plan ws null null)))
  (check-true (pair? (hash-ref (plan workers null (list storm)
                                    #:proposed (hasheqv 100 (cons 96.0 40.0))) 100))))

(test-case "A visible charged caster threatens a clump even before a storm"
  (define split (plan workers (list ht) null))
  (check-equal? (hash-count split) (length workers))
  (check-true (> (length (remove-duplicates (hash-values split))) 1))
  (for ([pt (in-hash-values split)]) (check-true (< (car pt) 80.0)))
  (for ([e (list (hash-set ht 'energy 74.0) (hash-set ht 'display-type 2)
                 (hash-set ht 'is-hallucination #t) (hash-set ht 'x 115.0))])
    (check-true (hash-empty? (plan workers (list e) null))))
  (check-true (hash-empty? (plan (list (car workers)) (list ht) null)))
  (define blocked (plan workers (list ht) null #:path (lambda (x y) (and (>= x 79) (< y 39)))))
  (check-true (positive? (hash-count blocked)))
  (for ([pt (in-hash-values blocked)]) (check-true (< (cdr pt) 39.0))))

(test-case "A visible Disruptor can reach a packed line before the next camera visit"
  (define launcher (unit 202 'disruptor 92.0 40.0))
  (define foes (list launcher))
  (define (gather w tag) (hash-set* w 'order-ability-id 1183 'order-target-id tag))
  (define stacked (for/list ([w workers]) (gather w 802)))
  (define paired
    (for/list ([w workers] [i (in-naturals)]) (gather w (+ 800 (quotient i 2)))))
  (for ([ws (list workers stacked)])
    (define split (plan ws foes null))
    (check-equal? (hash-count split) (length workers))
    (check-true (> (length (remove-duplicates (hash-values split))) 1))
    (for ([pt (in-hash-values split)]) (check-true (< (car pt) 80.0))))
  (check-true (hash-empty? (plan paired foes null)))
  (check-true (hash-empty? (plan (take workers 2) foes null)))
  (for ([e (list (hash-set launcher 'display-type 2) (hash-set launcher 'snapshot? #t)
                 (hash-set launcher 'is-hallucination #t) (hash-set launcher 'x 115.0))])
    (check-true (hash-empty? (plan stacked (list e) null))))
  (define going (cons (move (car workers) 72.0 40.0) (cdr workers)))
  (check-false (hash-ref (plan going foes null) 100))
  (define route (hasheqv 100 (cons 80.0 49.0)))
  (check-false (hash-has-key? (plan workers foes null #:proposed route) 100))
  (check-true (hash-has-key? (plan workers foes (list (vector 80.0 40.0 1.5 2.35 2.85))
                                   #:proposed route) 100)))

(test-case "A packed melee defense releases its workers while a launcher is in reach"
  (define fighters (for/list ([w workers]) (hash-set* w 'order-ability-id 23 'order-target-id 201)))
  (define melee (unit 201 'zealot 81.0 40.0))
  (define foes (list melee (unit 202 'disruptor 92.0 40.0)))
  (define (release? enemies)
    (define fp (build-frame-perception 11000 fighters null enemies null #:race 'Zerg))
    (rotating-defender? fp (car fighters) 11000 #hasheqv() #hasheq()))
  (check-true (release? foes))
  (check-false (release? (list melee)))
  (check-equal? (hash-count (plan fighters foes null)) (length fighters)))

(test-case "Far from the remaining base, dodge an incoming cast through the live action budget"
  (define rt (make-live-bot-runtime #:race 'Zerg))
  (define obs
    (hash 'race 'Zerg 'enemy-race 'Protoss 'base-x 40.0 'base-y 40.0 'natural-x 80.0 'natural-y 40.0
          'enemy-x 130.0 'enemy-y 130.0 'minerals 0 'gas 0 'supply-used 12 'supply-cap 24
          'ally-buildings (list (unit 500 'hatchery 40.0 40.0))
          'ally-units workers))
  (define (step f enemies)
    (define r (step-live-bot-runtime! rt (hash-set* obs 'frame f 'enemy-units enemies)
                                      #:skip-sexp-roundtrip? #t))
    (fairplay-step-result-wire-unit-commands (hash-ref r 'fairplay-step-result)))
  (step 12000 null)
  (reset-human-attention-controller! (rt-attention-controller rt) #:initial-cam-x 80.0 #:initial-cam-y 40.0)
  (define seen (mutable-seteqv))
  (for ([f (in-range 12004 12044 4)])
    (define cmds (step f (list ht)))
    (define confirmed (hash-ref (rt-l2-scratch rt) 'v2-effect-circle-dodge-ht))
    (for* ([c cmds] [id (fairplay-unit-cmd-unit-tags c)] #:when (<= 100 id 111))
      (check-equal? (fairplay-unit-cmd-ability-id c) 16)
      (check-true (> (fairplay-unit-cmd-target-x c) 60.0))
      (check-true (< (fairplay-unit-cmd-target-x c) 80.0))
      (check-equal? (vector-ref (hash-ref confirmed id) 1) f)
      (set-add! seen id))
    (for ([id (in-hash-keys confirmed)]) (check-true (set-member? seen id))))
  (check-true (positive? (set-count seen)))
  (step 12048 null)
  (check-true (hash-empty? (hash-ref (rt-l2-scratch rt) 'v2-effect-circle-dodge-ht))))

(test-case "A rounded click can leave overlapping projections without crossing the path"
  (define path (list (vector 79.0 40.0 2.2 3.45 3.95 (cons 1.0 0.0))
                     (vector 81.0 40.0 2.2 3.45 3.95 (cons 1.0 0.0))))
  (check-false (worker-route-hazard path 80.0 40.0 81.0 45.0))
  (check-true (vector? (worker-route-hazard path 80.0 39.9 81.0 45.0)))
  (check-true (vector? (worker-route-hazard path 80.0 40.0 81.0 42.0)))
  (check-true (vector? (worker-route-hazard path 80.0 40.0 87.0 45.0)))
  (define crossing-storm (vector 81.0 43.0 1.5 2.35 2.85))
  (check-eq? (worker-route-hazard (cons crossing-storm path) 80.0 40.0 81.0 45.0) crossing-storm))

(test-case "Stationary miners escape a closing Nova before it reaches the line"
  (define (orders direction)
    (define rt (make-live-bot-runtime #:race 'Zerg))
    (define obs
      (hash 'race 'Zerg 'enemy-race 'Protoss 'base-x 40.0 'base-y 40.0 'natural-x 80.0 'natural-y 40.0
            'enemy-x 130.0 'enemy-y 130.0 'minerals 0 'gas 0 'supply-used 12 'supply-cap 24
            'ally-buildings (list (unit 500 'hatchery 40.0 40.0))
            'ally-units (for/list ([w workers]) (hash-set w 'order-ability-id 1183))))
    (define (step f foes)
      (define r (step-live-bot-runtime! rt (hash-set* obs 'frame f 'enemy-units foes)
                                        #:skip-sexp-roundtrip? #t))
      (fairplay-step-result-wire-unit-commands (hash-ref r 'fairplay-step-result)))
    (step 12000 null)
    (reset-human-attention-controller! (rt-attention-controller rt) #:initial-cam-x 80.0 #:initial-cam-y 40.0)
    (for*/list ([f (in-range 12004 12024 4)]
                #:do [(define x (+ 71.0 (* direction (/ (- f 12004) 4))))]
                [c (step f (list (hash-set (unit 220 'disruptor-phased x 40.0) 'facing 4.71)))]
                #:when (= (fairplay-unit-cmd-ability-id c) 16)
                [id (fairplay-unit-cmd-unit-tags c)] #:when (<= 100 id 111))
      (check-true (> f 12004))
      (check-true (> (abs (- (fairplay-unit-cmd-target-y c) 40.0)) 1.5))
      id))
  (check-equal? (orders -1) null)
  (check-equal? (sort (remove-duplicates (orders 1)) <) (range 100 112)))

(test-case "A visible enemy grenade closes its patch and clears on disappearance"
  (define grenade (unit 210 'kd8-charge 80.0 40.0))
  (define (observe enemy [ally null] [prev #f])
    (build-frame-perception (if prev 12004 12000) (append workers ally) null enemy null
                            #:previous prev #:race 'Zerg))
  (define live (observe (list grenade)))
  (for ([fp (list live
                  (observe (list (hash-set (hash-remove grenade 'type) 'unit_type 830)))
                  (observe (list (hash-set* grenade 'type 'unknown 'type-id 830))))])
    (check-equal? (extract-hostile-keepout-circles null #:perception fp #:clearance 0.0)
                  (list (vector 80.0 40.0 2.0)))
    (check-equal? (map fourth (extract-live-hazards fp 80.0 40.0 null)) '(kd8-charge)))
  (for ([fp (list (observe null (list grenade))
                  (observe null null live)
                  (observe (list (hash-remove grenade 'x)))
                  (observe (list (hash-set grenade 'hallucination #t)))
                  (observe (list (hash-set grenade 'display-type 2)))
                  (observe (list (unit 210 'reaper 80.0 40.0)) null live))])
    (check-equal? (extract-hostile-keepout-circles null #:perception fp) null)
    (check-equal? (extract-live-hazards fp 80.0 40.0 null) null)))

(for ([projectile '(disruptor-phased kd8-charge)])
 (test-case (format "Offscreen ~a gets a camera visit and legal worker orders before impact" projectile)
  (define rt (make-live-bot-runtime #:race 'Zerg))
  (define terran? (eq? projectile 'kd8-charge))
  (define fighter (if terran? 'marine 'zealot))
  (define obs
    (hash 'race 'Zerg 'enemy-race (if terran? 'Terran 'Protoss)
          'base-x 40.0 'base-y 40.0 'natural-x 80.0 'natural-y 40.0
          'enemy-x 130.0 'enemy-y 130.0 'minerals 0 'gas 0 'supply-used 12 'supply-cap 24
          'ally-buildings (list (unit 500 'hatchery 40.0 40.0)) 'ally-units workers))
  (define (step f foes)
    (hash-ref (step-live-bot-runtime! #:free-camera? #f rt (hash-set* obs 'frame f 'enemy-units foes)
                                     #:skip-sexp-roundtrip? #t) 'fairplay-step-result))
  (step 12000 null)
  (reset-human-attention-controller! (rt-attention-controller rt) #:initial-cam-x 40.0 #:initial-cam-y 40.0)
  (define visit #f)
  (define seen (mutable-seteqv))
  (for ([f (in-range 12004 12036 4)])
    (define r (step f (list (unit 210 projectile 80.0 40.0)
                           (unit 211 fighter 45.0 40.0))))
    (define fb (fairplay-step-result-feedback r))
    (when (and (not visit) (eq? (attention-feedback-focused-region-id fb) 'nova-ball))
      (set! visit f)
      (check-= (attention-feedback-cam-x fb) 80.0 1.0)
      (check-false (attention-feedback-fixation-ready? fb)))
    (for* ([cmd (in-list (fairplay-step-result-wire-unit-commands r))]
           [tag (in-list (fairplay-unit-cmd-unit-tags cmd))]
           #:when (and (<= 100 tag 111) (= (fairplay-unit-cmd-ability-id cmd) 16)))
      (check-true (and visit (>= (- f visit) 4)))
      (check-true (attention-feedback-fixation-ready? fb))
      (check-true (> (fairplay-dist2d 80.0 40.0 (fairplay-unit-cmd-target-x cmd)
                                       (fairplay-unit-cmd-target-y cmd)) 2.0))
      (set-add! seen tag)))
  (check-equal? (set-count seen) 12)
  ;; The camera can stay put until another task asks for a visit.
  (check-true
   (for/or ([f (in-range 12036 12080 4)])
     (define clear (step f (list (unit 211 fighter 42.0 40.0))))
     (< (attention-feedback-cam-x (fairplay-step-result-feedback clear)) 55.0)))))

(test-case "Mining Probes leave overlapping KD8 circles before the first detonation"
  ;; Replay 5210072, first three charges in the main. Worker and attacker
  ;; positions are synthetic. Check commands, not simulated survival.
  (define probes
    (for/list ([i (in-range 12)])
      (hash-set (unit (+ 100 i) 'probe (+ 31.5 (* 0.5 (modulo i 4)))
                      (+ 143.5 (* 0.5 (quotient i 4)))) 'order-ability-id 298)))
  (define reapers
    (for/list ([i (in-range 7)]) (unit (+ 220 i) 'reaper (+ 36.0 (* 0.5 i)) 144.0)))
  (define obs
    (hash 'race 'Protoss 'enemy-race 'Terran 'base-x 32.0 'base-y 139.0
          'natural-x 59.0 'natural-y 138.0 'enemy-x 123.0 'enemy-y 24.0
          'minerals 0 'gas 0 'supply-used 12 'supply-cap 24
          'ally-buildings (list (unit 500 'nexus 32.0 139.0)) 'ally-units probes))
  (define (orders dt charges?)
    (define rt (make-live-bot-runtime #:race 'Protoss))
    (define (step f foes)
      (define r (step-live-bot-runtime! rt (hash-set* obs 'frame f 'enemy-units foes)
                                        #:skip-sexp-roundtrip? #t))
      (fairplay-step-result-wire-unit-commands (hash-ref r 'fairplay-step-result)))
    (step 6212 null)
    (reset-human-attention-controller! (rt-attention-controller rt) #:initial-cam-x 51.0 #:initial-cam-y 136.0)
    (define moved (mutable-seteqv))
    ;; First charge at 6213, first detonation at 6245. Allow two steps
    ;; for camera acquisition and the first escape commands.
    (for ([f (in-list (list (+ 6212 dt) (+ 6212 (* 2 dt))))])
      (define grenades
        (for/list ([row '((6213 33.0 144.0) (6214 35.0 144.0) (6223 34.0 146.0))]
                   [id (in-naturals 210)] #:when (and charges? (<= (car row) f)))
          (unit id 'kd8-charge (second row) (third row))))
      (define cmds (step f (append reapers grenades)))
      (define confirmed (hash-ref (rt-l2-scratch rt) 'v2-effect-circle-dodge-ht))
      (for ([cmd (in-list cmds)] #:when (= (fairplay-unit-cmd-ability-id cmd) 16))
        (for ([g grenades])
          (check-true (> (fairplay-dist2d (hash-ref g 'x) (hash-ref g 'y)
                                          (fairplay-unit-cmd-target-x cmd)
                                          (fairplay-unit-cmd-target-y cmd)) 2.0)))
        (for ([tag (fairplay-unit-cmd-unit-tags cmd)] #:when (hash-has-key? confirmed tag))
          (set-add! moved tag))))
    (sort (set->list moved) <))
  (for ([dt '(4 8)])
    (check-equal? (orders dt #f) null)
    (check-equal? (orders dt #t) (range 100 112))))

(test-case "A trapped worker can cross a delayed Nova to escape, never another blast"
  (define ws (list (unit 102 'probe 81.0 40.0)))
  (define nova (vector 80.0 40.0 2.2 3.45 3.95 #f 1000))
  (define (trapped effects)
    (plan ws null effects #:path (lambda (x y) (and (< x 78.0) (= y 40.0)))))
  (define p (hash-ref (trapped (list nova)) 102))
  (check-true (< (car p) 76.55))
  (define second (vector 79.0 40.0 2.2 3.45 3.95 #f 1001))
  (check-true (hash-empty? (trapped (list nova second))))
  (check-true (hash-empty? (trapped (list nova (vector 79.0 40.0 1.5 2.35 2.85)))))
  (check-true (hash-empty? (trapped (list (vector 80.0 40.0 1.5 2.35 2.85))))))

(test-case "A pending return waits for the dodge and a clear route"
  (define fp (build-frame-perception 11000 workers null null null #:race 'Zerg))
  (define hall (sat-base-info 1 'hatchery 120.0 40.0 #t #f 12 16 #f '(801)))
  (define miner (sat-worker-info 101 'drone 80.0 40.0 0 0 #f #f #t #t))
  (define (returning active circles)
    (worker-return-batches (list miner) (list hall) (hasheqv 101 11000) 11112 fp #f
                           #:evacuating active #:circles circles))
  (check-equal? (returning (seteqv 101) null) null)
  (check-equal? (returning (seteqv) (list (vector 98.0 40.0 2.85))) null)
  (check-equal? (returning (seteqv) null) (list (list hall 101))))

(test-case "An advancing army reaches idle evacuees after their hall disappears"
  (define marine (unit 207 'marine 90.0 40.0))
  (define fp (build-frame-perception 11112 workers null (list marine) null #:race 'Zerg))
  (define plans (worker-escapes fp #f workers null (hasheqv 102 11000 103 11000)
                                 (lambda (w) (not (= (hash-ref w 'id) 103))) (hasheqv)))
  (check-equal? (hash-keys plans) '(102))
  (check-true (< (car (hash-ref plans 102)) 80.0)))

(test-case "Recheck the actual minimap click between overlapping storms"
  (define w (move (unit 125 'drone 74.82 23.32) 78.0 27.0))
  (define circles (list (vector 72.87 25.41 1.5 2.35 2.85)
                        (vector 75.17 23.09 1.5 2.35 2.85)))
  (define ws (list w))
  (define fp (build-frame-perception 11000 ws null null null #:race 'Zerg))
  (define pt (hash-ref (worker-escapes fp #f ws circles (hasheqv) (lambda (_) #t) (hasheqv)
                                      #:coordinate fairplay-minimap-coordinate) 125))
  (check-equal? (fairplay-minimap-coordinate (car pt)) (car pt))
  (check-equal? (fairplay-minimap-coordinate (cdr pt)) (cdr pt))
  (check-false (worker-route-hazard circles 74.82 23.32 (car pt) (cdr pt))))

(test-case "Recheck a transfer between safe bases when a crossing comes under fire"
  (define halls (list (unit 500 'nexus 40.0 40.0) (unit 501 'nexus 120.0 40.0)))
  (define patch (unit 502 'mineral-field 121.0 40.0))
  (define gather (hash-set* (unit 100 'probe 80.0 40.0) 'order-ability-id 298 'order-target-id 502))
  (define ws (list gather
                   (move (unit 101 'probe 81.0 41.0) 120.0 40.0)
                   (move (unit 102 'probe 80.0 42.0) 40.0 40.0)
                   (move (unit 103 'probe 80.0 40.0) 100.0 40.0)
                   (hash-set* gather 'id 104 'x 119.0)
                   (hash-set* gather 'id 105 'order-target-id 999)))
  (define (orders foes)
    (define fp (build-frame-perception 8500 ws halls foes null #:race 'Protoss))
    (worker-escapes fp #f ws null (hasheqv) (lambda (_) #t) (hasheqv)
                    #:patches (list patch) #:halls halls))
  (define foe (unit 601 'reaper 90.0 40.0))
  (define exits (orders (list foe)))
  (check-true (hash-empty? (orders (list (unit 602 'reaper 80.0 48.0) (unit 603 'reaper 108.0 40.0)))))
  (check-equal? (sort (hash-keys exits) <) '(100 101))
  (for ([p (in-hash-values exits)]) (check-true (< (car p) 80.0)))
  (for ([enemies (list null (list (hash-set foe 'y 52.0))
                       (list (hash-set foe 'display-type 2))
                       (list (hash-set foe 'is-hallucination #t)))])
    (check-true (hash-empty? (orders enemies)))))

(test-case "A remote Gather can enter siege range before leaving the source base"
  (define halls (list (unit 500 'hatchery 40.0 40.0) (unit 501 'hatchery 80.0 40.0)))
  (define patches (list (unit 600 'mineral-field 84.0 40.0)
                        (unit 601 'mineral-field 45.0 40.0)))
  (define remote (hash-set* (unit 100 'drone 42.0 40.0) 'order-ability-id 1183 'order-target-id 600))
  (define ws (list remote (hash-set* remote 'id 101 'order-target-id 601)
                   (move (unit 102 'drone 42.0 40.0) 80.0 40.0)))
  (define (orders foe [halls halls] [patches patches])
    (define fp (build-frame-perception 8500 ws halls (list foe) null #:race 'Zerg))
    (worker-escapes fp #f ws null (hasheqv) (lambda (_) #t) (hasheqv)
                    #:patches patches #:halls halls))
  (define threat (unit 700 'tempest 61.0 40.0))
  (define exits (orders threat))
  (define (pending effects)
    (define fp (build-frame-perception 8500 ws halls (list threat) null #:race 'Zerg))
    (worker-escapes fp #f ws effects (hasheqv) (lambda (_) #t) (hasheqv)
                    #:patches patches #:halls halls #:raid-pending? (lambda (id) (= id 100))))
  (check-true (hash-empty? (pending null)))
  (check-true (hash-has-key? (pending (list (vector 42.0 40.0 1.5 2.35 2.85))) 100))
  (check-equal? (hash-keys exits) '(100))
  (check-true (< (car (hash-ref exits 100)) 42.0))
  ;; The same crossing matters between closer bases where the two
  ;; resource radii overlap. If both are on one line, leave it alone.
  (define closer (list (car halls) (unit 501 'hatchery 65.0 40.0)))
  (define patch (unit 600 'mineral-field 64.0 40.0))
  (check-equal? (hash-keys (orders threat closer (list patch))) '(100))
  (check-true (hash-empty? (orders threat (cons (unit 502 'hatchery 53.0 40.0) closer) (list patch))))
  (check-true (hash-empty? (orders (hash-set threat 'x 70.0))))
  (check-true (hash-empty? (orders (hash-set threat 'type 'marine))))
  (check-true (hash-empty? (orders (hash-set* threat 'type 'stalker 'x 54.0))))
  (check-true (hash-empty? (orders (hash-set threat 'y 53.0)))))

;; A transfer can be safe on departure and intercepted outside the raid
;; perimeter of either base. Keep the original mining order until contact.
(define cross-patches
  (for*/list ([x '(35.0 125.0)] [i (in-range 8)])
    (hash 'id (+ (if (< x 80) 700 800) i) 'x x 'y (+ 36.5 i)
          'minerals 1500 'mineral-contents 1500)))
(define (transfer id y)
  (hash-set* (unit id 'probe 80.0 y) 'order-ability-id 298 'order-target-id 803))
(define contact (unit 901 'reaper 89.0 40.0))
(define halls (list (unit 500 'nexus 40.0 40.0) (unit 501 'nexus 120.0 40.0)))

(for ([camera '(40.0 80.0)])
  (test-case (format "Intercept mining transfers between two safe bases from camera ~a" camera)
    (define rt (make-live-bot-runtime #:race 'Protoss))
    (define obs
      (hash 'race 'Protoss 'enemy-race 'Terran 'base-x 40.0 'base-y 40.0
            'natural-x 120.0 'natural-y 40.0 'enemy-x 150.0 'enemy-y 150.0
            'minerals 0 'gas 0 'supply-used 12 'supply-cap 32
            'mineral-patches cross-patches
            'ally-buildings (cons (unit 502 'assimilator 120.0 46.0) halls)))
    (define ws
      (for/list ([id (in-range 100 106)])
        (define w (transfer id (+ 39.0 (* 0.3 (- id 100)))))
        (case id
          [(100) (hash-set w 'order-target-id 502)]
          [(101) (move (hash-remove w 'order-target-id) 120.0 40.0)]
          [else w])))
    (define (step f foes miners)
      (define r (step-live-bot-runtime! rt (hash-set* obs 'frame f 'enemy-units foes 'ally-units miners)
                                        #:skip-sexp-roundtrip? #t))
      (fairplay-step-result-wire-unit-commands (hash-ref r 'fairplay-step-result)))
    (define (confirmed) (hash-ref (rt-l2-scratch rt) 'v2-effect-circle-dodge-ht))
    (step 12000 null ws)
    (reset-human-attention-controller! (rt-attention-controller rt)
                                       #:initial-cam-x camera #:initial-cam-y 40.0)
    (define seen (mutable-seteqv))
    (for ([f (in-range 12004 12052 4)] #:break (= (set-count seen) (length ws)))
      (for* ([cmd (step f (list contact) ws)]
             [id (fairplay-unit-cmd-unit-tags cmd)] #:when (<= 100 id 105))
        (check-equal? (fairplay-unit-cmd-ability-id cmd) 16)
        (check-true (< (fairplay-unit-cmd-target-x cmd) 80.0))
        (check-equal? (vector-ref (hash-ref (confirmed) id) 1) f)
        (set-add! seen id))
      (check-equal? (hash-count (confirmed)) (set-count seen)))
    (check-equal? (set-count seen) (length ws))
    (step 12056 null (map (lambda (w) (move w 74.0 40.0)) ws))
    (check-true (hash-empty? (confirmed)))))
