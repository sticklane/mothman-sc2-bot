#lang racket/base
(require rackunit racket/list
         (prefix-in mode: "../lib/tactics/unit-mode-micro.rkt")
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/fairplay/human-attention-controller.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/tactics/order-ledger.rkt"
         "../lib/tactics/squad-registry.rkt"
         "../lib/tactics/squad-micro.rkt"
         "../lib/tactics/squad-abilities.rkt"
         "../lib/tactics/transport-drop-micro.rkt")

(define (unit tag type x y [hp 150.0])
  (hasheq 'tag tag 'id tag 'type type 'unit-type type 'x x 'y y
          'hp hp 'max-hp 150.0 'build-progress 1.0
          'flying? (and (memq type '(medivac viking-fighter warp-prism)) #t)))

(define ship (unit 1 'medivac 66.0 57.0 45.0))
(define loaded (hash-set* ship 'cargo-space-taken 8 'passengers '(5 6)))
(define tank (unit 3 'siege-tank 66.0 56.0 100.0))
(define infantry
  (for/list ([i (in-range 7)]) (unit (+ 50 i) 'marine (+ 63.0 i) 53.0)))
(define workers
  (for/list ([i (in-range 5)]) (unit (+ 70 i) 'scv (+ 63.0 i) 46.0)))
(define enemies (append infantry workers))
(define turret (unit 95 'missile-turret 66.0 52.0))
(define wing
  (for/list ([i (in-range 5)]) (unit (+ 10 i) 'viking-fighter (+ 65.0 i) 58.0)))

(define (flight u #:visible? [visible? #t] #:enemies [foes enemies] #:static [static '()]
                #:ground [ground (list tank)] #:off [off 3] #:state [st (make-squad-ability-state)] #:frame [f 200])
  (define allies (append (list u) ground wing))
  (define tags (map (lambda (a) (hash-ref a 'tag)) allies))
  (define reg (make-squad-registry))
  (for ([t (in-list tags)]) (hash-set! (squad-registry-tag-owner reg) t 'main-army))
  (define sq (hash-ref (squad-registry-squads reg) 'main-army))
  (set-squad-record-state! sq 'commit)
  (set-squad-record-objective-x! sq 66.0)
  (set-squad-record-objective-y! sq 44.0)
  (step-squad-micro!
   reg st (build-frame-perception f allies '() foes static #:race 'Terran)
   (list (squad-view 'main-army 'commit tags #f 66.0 57.0 14.0 #f))
   (make-default-fairplay-tactical-budget
    #:frame f #:cam-x (if visible? 66.0 135.0) #:cam-y (if visible? 56.0 125.0)
    #:camera-fixated? #t #:focused-squad-id 'main-army
    #:assigned-control-groups (hasheq 'main-army 1)
    #:max-onscreen-batches 6 #:max-offscreen-batches off)
   (make-order-ledger)))
(define (wire u visible? [foes enemies])
  (define ctrl (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Terran)
                                                #:initial-cam-x (if visible? 66.0 135.0)
                                                #:initial-cam-y (if visible? 56.0 125.0)))
  (define allies (append (list u tank) wing))
  (attention-controller-bind-control-group! ctrl 1 (map (lambda (a) (hash-ref a 'tag)) allies))
  (define fp (build-frame-perception 200 allies '() foes '() #:race 'Terran))
  (define intents (map tactical-batch->intent-cmd (flight u #:visible? visible? #:enemies foes)))
  (fairplay-step-result-wire-unit-commands (step-human-attention-controller! ctrl fp 200 intents)))

(define (ship-orders bs)
  (filter (lambda (b) (member 1 (tactical-command-batch-unit-tags b))) bs))

(test-case "A damaged Medivac cannot pick up the Tank it just dropped under fire"
  (define tr (make-transport-tracker))
  (define (step u frame)
    (plan-transport-fleet-micro (list u tank) enemies #:tracker tr #:current-frame frame))
  (step loaded 200)
  (define d (first (step ship 224)))
  (check-eq? (transport-directive-reason d) 'escape-anti-air)
  (check-true (> (transport-directive-ty d) 57))
  (check-equal? (transport-tracker-unload-cooldown tr 1 224) 0)
  (check-equal? (plan-raid-evac-and-rotate (list ship tank) enemies) '())
  (check-false (evaluate-save-pickup ship (list ship (hash-set tank 'hp 12.0)) infantry)))

(test-case "A ship below emergency dump health cannot claim new passengers"
  (define marine (hash-set* (unit 3 'marine 66.0 56.0 55.0) 'max-hp 55.0 'terrain-z 1.0))
  (define tr (make-transport-tracker))
  (define (cliff u m)
    (plan-cliff-ladder-shuttle (list u m) '() #:tracker tr #:current-frame 200
                               #:dest-x 66.0 #:dest-y 51.0 #:dest-z 3.0))
  (define (raid u m)
    (plan-transport-fleet-micro (list u m) workers #:tracker tr #:current-frame 200
                                #:home-x 10.0 #:home-y 10.0))
  (for* ([hp '(4.0 17.0)] [m (list marine (hash-set marine 'y 53.0))])
    (define fragile (hash-set ship 'hp hp))
    (check-equal? (raid fragile m) '())
    (check-equal? (cliff fragile m) '())
    (check-equal? (transport-tracker-unload-cooldown tr 1 200) 0))
  (check-equal? (raid ship marine) '())
  (define damaged (hash-set ship 'hp 4.0))
  (define carrying (hash-set* damaged 'cargo-space-taken 1 'passengers '(5)))
  (define d (first (plan-transport-fleet-micro (list carrying marine) workers #:current-frame 200)))
  (check-eq? (transport-directive-reason d) 'emergency-low-hp-dump)
  (define helper (hash-set* ship 'tag 2 'id 2 'hp 150.0))
  (check-eq? (transport-directive-reason (first (cliff helper marine))) 'cliff-ladder-load)
  (define rescue (plan-transport-fleet-micro (list damaged helper (hash-set tank 'hp 10.0)) workers))
  (check-equal? (map transport-directive-transport-tag rescue) '(2))
  (check-equal? (map transport-directive-action rescue) '(load-unit)))

(test-case "A sound ship can rescue the raider before a Baneling lands"
  (define marine (hash-set (unit 3 'marine 66.0 56.0 55.0) 'max-hp 55.0))
  (define helper (hash-set* ship 'tag 2 'id 2 'hp 150.0))
  (define orders
    (plan-transport-fleet-micro (list (hash-set ship 'hp 4.0) helper marine)
                                (cons (unit 82 'baneling 66.0 54.0) workers)
                                #:home-x 10.0 #:home-y 10.0))
  (check-equal? (map transport-directive-transport-tag orders) '(2))
  (check-equal? (map transport-directive-reason orders) '(raid-evac-pickup)))

(test-case "Mini drops reserve cargo only for fit transports"
  (define (mini hp)
    (plan-multi-angle-mini-overlord-drops
      (cons (hash-set (unit 1 'overlord-transport 66.0 57.0 hp) 'flying? #t)
            (for/list ([i (in-range 4)]) (unit (+ 10 i) 'zergling 66.0 56.0)))
      '() #:enemy-targets (list (cons 160.0 150.0))))
  (check-equal? (mini 4.0) '())
  (check-equal? (map transport-directive-action (mini 150.0)) '(load-unit)))

(test-case "The next eligible transport can claim the same passenger"
  (define healthy (hash-set* ship 'tag 2 'id 2 'hp 150.0))
  (for ([x '(66.0 69.0)])
    (define passenger (hash-set* tank 'hp 15.0 'x x))
    (define orders (plan-transport-fleet-micro (list ship healthy passenger) infantry))
    (check-equal? (for/list ([d (in-list orders)] #:when (= 3 (transport-directive-target-tag d)))
                    (transport-directive-transport-tag d)) '(2)))
  (for ([e (list (unit 61 'zealot 66.0 55.0)
                 (unit 61 'marine 66.0 46.0)
                 (hash-set turret 'build-progress 0.50)
                 (hash-set (unit 61 'marine 66.0 55.0) 'snapshot? #t)
                 (hash-set (unit 61 'marine 66.0 55.0) 'hallucination? #t)
                 (hash-set (unit 61 'photon-cannon 66.0 55.0) 'powered? #f))])
    (define d (first (plan-transport-fleet-micro (list ship (hash-set tank 'hp 10.0)) (list e))))
    (check-eq? (transport-directive-action d) 'load-unit)))

(test-case "A hotkey march cannot take a threatened ship back into fire"
  (for ([u (list ship loaded)])
    (define bs (flight u #:visible? #f))
    (define own (ship-orders bs))
    (check-equal? (length own) 1)
    (check-equal? (tactical-command-batch-unit-tags (first own)) '(1))
    (check-true (for/or ([b (in-list bs)]) (eq? (tactical-command-batch-ability-sym b) 'attack)))
    (check-equal? (ship-orders (flight u #:visible? #f #:off 0)) '())
    (define cmds (wire u #f))
    (check-equal? (map fairplay-unit-cmd-unit-tags cmds) '((1)))
    (check-equal? (map fairplay-unit-cmd-ability-id cmds) '(16))
    (check-true (> (fairplay-unit-cmd-target-y (first cmds)) 57)))
  (for ([visible? '(#t #f)])
    (define full (hash-set ship 'hp 150.0))
    (define orders (flight full #:visible? visible? #:enemies '() #:static (list turret)))
    (define move (first (ship-orders orders)))
    (check-eq? (tactical-command-batch-ability-sym move) 'move)
    (check-true (> (tactical-command-batch-target-y move) 57))))

(test-case "Save existing passengers in place, preserve the channel, then escape"
  (define cmds (wire loaded #t))
  (check-equal? (map fairplay-unit-cmd-ability-id cmds) '(396))
  (check-equal? (map fairplay-unit-cmd-target-unit-tag cmds) '(1))
  (check-equal? (map fairplay-unit-cmd-ability-id (wire ship #t)) '(16))
  (define locked (hash-set loaded 'orders (list (hasheq 'ability-id 396))))
  (for ([visible? '(#t #f)])
    (check-equal? (ship-orders (flight locked #:visible? visible?)) '()))
  (define st (make-squad-ability-state))
  (flight loaded #:state st)
  (define partial (hash-set* loaded 'cargo-space-taken 4 'passengers '(6)))
  (check-equal? (ship-orders (flight partial #:state st #:frame 204)) '())
  (check-eq? (tactical-command-batch-ability-sym
              (first (ship-orders (flight ship #:state st #:frame 208)))) 'move)
  (define blocked (flight (hash-set loaded 'pathable-below? #f)))
  (check-eq? (tactical-command-batch-ability-sym (first (ship-orders blocked))) 'move))

(define line
  (for/list ([i (in-range 4)]) (unit (+ 70 i) 'stalker (+ 64.5 i) 48.0)))
(define incoming
  (hash-set* loaded 'hp 90.0 'order-ability-id 16 'order-target-x 66.0 'order-target-y 20.0))
(define prism
  (hash-set* incoming 'type 'warp-prism 'unit-type 'warp-prism 'hp 80.0 'max-hp 80.0
             'shield 100.0 'max-shield 100.0 'passengers '(5 6 7 8)))
(define battery (append line (for/list ([i (in-range 4)]) (unit (+ 80 i) 'stalker (+ 64.5 i) 46.0))))

(test-case "Recheck an unload flight until touchdown and preserve a draining channel"
  (define (drop u ability)
    (hash-set* u 'order-ability-id ability 'order-target-y 51.0 'order-target-id 0
               'orders (list (hasheq 'ability-id ability))))
  (define flying (drop (hash-set* prism 'shield 22.0 'hp 73.0) 913))
  (for ([u (list flying (drop incoming 396) (drop incoming 3669)
                 (drop (hash-set* incoming 'type 'overlord-transport 'unit-type 'overlord-transport) 1408))])
    (define tr (make-transport-tracker))
    (sync-transport-tracker! tr (list u) 196)
    (transport-tracker-record-unload! tr 1 196)
    (define (plan ship foes f)
      (plan-transport-fleet-micro (list ship) foes #:tracker tr #:current-frame f))
    (check-equal? (plan u '() 200) '())
    (check-equal? (map transport-directive-action (plan u battery 204)) '(hold-and-reposition))
    (check-equal? (plan u '() 208) '())
    (check-equal? (plan (hash-set u 'order-target-id 1) battery 212) '())
    (check-equal? (plan (hash-set u 'y 51.0) battery 216) '())
    (define partial (hash-set* u 'cargo-space-taken 2 'passengers '(6)))
    (check-equal? (plan partial battery 220) '()))
  (for ([visible? '(#t #f)])
    (define cmds
      (filter (lambda (c) (member 1 (fairplay-unit-cmd-unit-tags c)))
              (wire flying visible? battery)))
    (check-equal? (map fairplay-unit-cmd-ability-id cmds) '(16))
    (check-true (> (fairplay-unit-cmd-target-y (first cmds)) 57.0))
    (for ([safe (list (hash-remove flying 'order-target-id)
                      (hash-set flying 'order-target-y 62.0)
                      (hash-set flying 'y 51.0)
                      (hash-set flying 'order-target-id 1))])
      (check-equal? (ship-orders (flight safe #:visible? visible? #:enemies battery)) '()))))

(define cyclone (unit 91 'cyclone 66.0 46.0))
(define empty-prism
  (hash-set* prism 'order-ability-id 0 'cargo-space-taken 0 'passengers '()))
(define trapped
  (hash-set* (unit 3 'immortal 66.0 56.0 4.0) 'max-hp 200.0 'buffs '(lock-on)))

(test-case "A locked rescue ship cannot take a second locked unit aboard"
  (define (rescue fleet)
    (mode:break-enemy-cyclone-lock-on trapped (cons trapped fleet) (list cyclone)))
  (define spare (hash-set* empty-prism 'tag 2 'id 2 'x 69.0))
  (for ([unfit (list (hash-set empty-prism 'buffs '(lock-on))
                     (hash-set empty-prism 'buff-ids '(116))
                     (hash-set empty-prism 'order-ability-id 913)
                     (hash-set* empty-prism 'shield 0.0 'hp 8.0)
                     (hash-set empty-prism 'cargo-space-taken 6)
                     (hash-set ship 'hp 150.0))])
    (check-eq? (mode:unit-mode-directive-reason (rescue (list unfit))) 'break-cyclone-lock-on-retreat)
    (check-equal? (mode:unit-mode-directive-target-tag (rescue (list spare unfit))) 2))
  (check-equal? (mode:unit-mode-directive-target-tag (rescue (list empty-prism))) 1))

(test-case "Tether damage persists outside weapon range only for the locked transport"
  (define (order ship)
    (transport-emergency-order ship (list cyclone) #f 200 '()))
  (check-false (order empty-prism))
  (for ([b '((116) (lock-on))])
    (define locked (hash-set empty-prism 'buffs b))
    (define retreat (order locked))
    (check-not-false retreat)
    (check-true (> (transport-directive-ty retreat) 57.0))
    (check-false (order (hash-set locked 'buffs '())))
    (check-false (evaluate-save-pickup locked (list trapped locked) '()))
    (for ([local? '(#t #f)])
      (define moves
        (filter (lambda (cmd) (member 1 (fairplay-unit-cmd-unit-tags cmd)))
                (wire locked local? (list cyclone))))
      (check-equal? (map fairplay-unit-cmd-ability-id moves) '(16))
      (check-true (> (fairplay-unit-cmd-target-y (first moves)) 57.0)))
    (define dying (hash-set* locked 'hp 8.0 'shield 20.0 'cargo-space-taken 4 'passengers '(3)))
    (check-eq? (transport-directive-action (order dying)) 'transport-drop-moving)
    (check-eq? (transport-directive-action (order (hash-set dying 'ground-safe? #f))) 'hold-and-reposition)
    (check-false (order (hash-set dying 'order-ability-id 913)))))

(test-case "A squad with two endangered transports keeps each escape direction"
  (define (ship-at tag x)
    (hash-set* incoming 'tag tag 'id tag 'x x 'order-target-x 66.0 'order-target-y 57.0
               'passengers (list (+ 100 tag))))
  (define left (ship-at 1 58.0))
  (define right (ship-at 2 74.0))
  (define foes (for/list ([i (in-range 8)]) (unit (+ 70 i) 'stalker 66.0 (+ 55.25 (* 0.5 i)))))
  (define allies (append (list left right tank) wing))
  (for ([visible? '(#t #f)])
    (define ctrl (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Terran)
                                                  #:initial-cam-x (if visible? 66.0 135.0)
                                                  #:initial-cam-y (if visible? 56.0 125.0)))
    (attention-controller-bind-control-group! ctrl 1 (map (lambda (u) (hash-ref u 'tag)) allies))
    (define fp (build-frame-perception 200 allies '() foes '() #:race 'Terran))
    (define batches (flight left #:ground (list right tank) #:visible? visible? #:enemies foes))
    (define intents (map tactical-batch->intent-cmd batches))
    (define moves
      (for*/list ([cmd (in-list (fairplay-step-result-wire-unit-commands
                                (step-human-attention-controller! ctrl fp 200 intents)))]
                  [tag (in-list (fairplay-unit-cmd-unit-tags cmd))]
                  #:when (memv tag '(1 2)))
        (define x (fairplay-unit-cmd-target-x cmd))
        (check-equal? (fairplay-unit-cmd-ability-id cmd) 16)
        (check-true (if (= tag 1) (< x 58.0) (> x 74.0))
                    (format "ship ~a sent to ~a" tag x))
        tag))
    (check-not-equal? moves '())
    (when visible? (check-equal? (sort moves <) '(1 2)))))

(test-case "Matching flight targets share a click and mixed minimap and camera moves stay precise"
  (define other (hash-set* incoming 'tag 2 'id 2 'x 72.0 'passengers '(9)))
  (define allies (list incoming other))
  (define fp (build-frame-perception 200 allies '() '() '() #:race 'Terran))
  (define (issue x)
    (define ctrl (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Terran)
                                                  #:initial-cam-x 66.0 #:initial-cam-y 56.0))
    (attention-controller-bind-control-group! ctrl 1 '(1 2))
    (define clicks
      (list (tactical-command-batch 'main-army 'single-caster #t 'batch-move 'move '(1) 0 60.0 57.0 #f)
            (tactical-command-batch 'main-army 'control-group #f 'batch-move 'urgent-retreat '(2) 0 x 57.0 #f)))
    (fairplay-step-result-wire-unit-commands
     (step-human-attention-controller! ctrl fp 200 (map tactical-batch->intent-cmd clicks))))
  (check-equal? (map fairplay-unit-cmd-unit-tags (issue 60.0)) '((1 2)))
  (define separate (issue 90.0))
  (check-equal? (sort (map fairplay-unit-cmd-target-x separate) <) '(60.0 90.0)))

(test-case "Afterburners extend the danger check before a loaded flight enters range"
  ;; A two second flight reaches this battery only with the boost active.
  (define crossing (hash-set incoming 'hp 150.0))
  (define far (for/list ([e (in-list battery)]) (hash-update e 'y (lambda (y) (- y 6.0)))))
  (check-false (transport-emergency-order crossing far #f 200 '()))
  (for ([buffs '((medivac-speed-boost) (89))])
    (define fast (hash-set crossing 'buffs buffs))
    (define turn (transport-emergency-order fast far #f 200 '()))
    (check-not-false turn)
    (check-true (> (transport-directive-ty turn) 57.0))
    (check-true (transport-unsafe-route? fast far 66.0 20.0))
    (check-false (transport-unsafe-route? fast far 66.0 54.0))
    (check-false (transport-unsafe-route? fast far 66.0 80.0))
    (check-false (transport-unsafe-route? (hash-set fast 'buffs '()) far 66.0 20.0))))

(test-case "A loaded escape can use the next urgent click on its existing hotkey"
  (define ctrl (make-human-attention-controller #:profile (make-pro-fairplay-profile 'Terran)
                                                #:initial-cam-x 135.0 #:initial-cam-y 125.0))
  (define allies (append (list incoming tank) wing))
  (attention-controller-bind-control-group! ctrl 1 (map (lambda (u) (hash-ref u 'tag)) allies))
  (define (step frame batches)
    (define fp (build-frame-perception frame allies '() line '() #:race 'Terran))
    (fairplay-step-result-wire-unit-commands
     (step-human-attention-controller! ctrl fp frame (map tactical-batch->intent-cmd batches))))
  (define approach
    (tactical-command-batch 'main-army 'control-group #f 'batch-move 'move '(1) 0 66.0 30.0 #f))
  (define retreat (ship-orders (flight incoming #:visible? #f #:enemies line)))
  (check-equal? (length (step 180 (list approach))) 1)
  (check-equal? (step 184 retreat) '())
  (define escaped (step 196 retreat))
  (check-equal? (map fairplay-unit-cmd-unit-tags escaped) '((1)))
  (check-true (> (fairplay-unit-cmd-target-y (car escaped)) 57.0)))

(test-case "A new firing line across the observed route requires a turn before damage"
  (define empty-prism (hash-set* prism 'cargo-space-taken 0 'passengers '()))
  (for ([u (list incoming prism empty-prism)] [foes (list line battery battery)])
    (for ([visible? '(#t #f)])
      (define cmds (wire u visible? foes))
      (define ours (filter (lambda (c) (member 1 (fairplay-unit-cmd-unit-tags c))) cmds))
      (check-equal? (map fairplay-unit-cmd-ability-id ours) '(16))
      (check-equal? (fairplay-unit-cmd-unit-tags (first ours)) '(1))
      (check-true (> (fairplay-unit-cmd-target-y (first ours)) 57.0)))
    (for ([safe (list (hash-set u 'order-target-y 80.0)
                      (hash-set u 'order-target-y 56.9)
                      (hash-set u 'order-ability-id 0))])
      (check-false (transport-emergency-order safe foes #f 200 '())))
    (check-false (transport-emergency-order u (take foes 1) #f 200 '()))
    (check-false (transport-emergency-order u (map (lambda (e) (hash-set e 'snapshot? #t)) foes) #f 200 '()))
    (check-false (transport-emergency-order u '() #f 204 '()))))

(test-case "A proposed mixed attack leaves the loaded ship behind until the crossing clears"
  (define idle (hash-set incoming 'order-ability-id 0))
  (define bs (flight idle #:visible? #f #:enemies line))
  (check-equal? (ship-orders bs) '())
  (check-true (for/or ([b (in-list bs)])
                (and (member 11 (tactical-command-batch-unit-tags b))
                     (eq? (tactical-command-batch-ability-sym b) 'attack))))
  (check-not-equal? (ship-orders (flight idle #:visible? #f #:enemies '())) '())
  (define targets (hasheqv 1 (cons idle line)))
  (define fp (build-frame-perception 200 (list idle) '() line '() #:race 'Terran))
  (define (cast y)
    (tactical-command-batch 'main-army 'single-caster #t 'cast-point 'medivac-unload-all-at '(1) 0 66.0 y #f))
  (check-equal? (screen-transport-routes fp targets (list (cast 50.0) (cast 57.0))) (list (cast 57.0))))

(test-case "An injured transport cannot claim a passenger across enemy fire"
  (define wounded (hash-set* tank 'hp 10.0 'y 52.0))
  (define helper (hash-set* ship 'tag 2 'id 2 'hp 150.0))
  (define (rescue foes)
    (for/list ([d (in-list (plan-transport-fleet-micro (list ship helper wounded) foes))]
               #:when (= 3 (transport-directive-target-tag d)))
      (transport-directive-transport-tag d)))
  (check-equal? (rescue line) '(2))
  ;; A ship that can survive a few shots must still refuse a lethal crossing.
  (check-equal? (rescue battery) '())
  (check-equal? (rescue (list (unit 95 'zealot 66.0 51.0))) '(1)))

(test-case "An empty Medivac can support ground troops but cannot lead the attack alone"
  (define empty (hash-set* incoming 'hp 117.0 'cargo-space-taken 0 'passengers '()))
  (define (orders ground visible?)
    (ship-orders (flight empty #:visible? visible? #:enemies line #:ground ground)))
  (for ([visible? '(#t #f)])
    (define turn (first (orders '() visible?)))
    (check-eq? (tactical-command-batch-ability-sym turn) 'move)
    (check-true (> (tactical-command-batch-target-y turn) 57)))
  (define supported (first (orders (list tank) #f)))
  (check-eq? (tactical-command-batch-ability-sym supported) 'attack)
  (check-true (< (tactical-command-batch-target-y supported) 57)))

(test-case "Overlapping flight paths share weapon observations without sharing danger"
  (define contacts (make-flight-threat-lookup))
  (define first-pass (contacts line))
  (define edge (contacts (take line 1)))
  (define full (contacts battery))
  (for ([u (list incoming incoming prism)]
        [local (list line (take line 1) battery)]
        [prepared (list first-pass edge full)])
    (check-equal? (transport-emergency-order u prepared #f 200 '())
                  (transport-emergency-order u local #f 200 '()))
    (for ([y '(20.0 56.9 80.0)])
      (check-equal? (transport-unsafe-route? u prepared 66.0 y)
                    (transport-unsafe-route? u local 66.0 y))))
  (check-true (transport-unsafe-route? incoming first-pass 66.0 20.0))
  (check-false (transport-unsafe-route? incoming edge 66.0 20.0))
  ;; Same tags on the next observation, but no active firing line.
  (define next (make-flight-threat-lookup))
  (define stale (next (map (lambda (e) (hash-set e 'snapshot? #t)) line)))
  (check-false (transport-unsafe-route? incoming stale 66.0 20.0))
  (check-false (transport-emergency-order incoming stale #f 204 '())))

;; Raw transports carry an id. The embedded passenger can have both
;; id and tag. Use this shape when checking ownership at the boundary.
(define departure
  (hash-set* (hash-remove ship 'tag)
             'hp 150.0 'cargo-space-taken 2
             'passengers (list (hash-set (unit 31 'widow-mine 66.0 57.0 90.0) 'max-hp 90.0))))
(define destination (cons 110.0 57.0))

(test-case "A loaded ship keeps its own objective across squad changes"
  (define reg (make-squad-registry))
  (define (goal owner state ground structures)
    (hash-set! (squad-registry-tag-owner reg) 1 owner)
    (define sq (hash-ref (squad-registry-squads reg) owner))
    (set-squad-record-state! sq state)
    (set-squad-record-objective-x! sq 110.0)
    (set-squad-record-objective-y! sq 57.0)
    (define fp (build-frame-perception 200 (cons departure ground) '() '() structures #:race 'Terran))
    (squad-registry-drop-objective reg fp departure 20.0 57.0))
  (define base (list (hash-set (unit 99 'nexus 95.0 57.0) 'structure? #t)))
  (check-equal? (goal 'harass-prong-a 'commit '() '()) destination)
  (check-false (goal 'harass-prong-a 'retreat '() base))
  (check-false (goal 'home-defense 'commit '() base))
  (check-false (goal 'detectors-support 'stage '() '()))
  (check-false (goal 'detectors-support 'stage '()
                     (list (hash-set* (first base) 'type 'command-center 'flying? #t))))
  (check-false (goal 'detectors-support 'stage (list tank) base))
  (check-equal? (goal 'detectors-support 'stage '() base) (cons 95.0 57.0)))

(define (delivery st frame u [enemies '()])
  (plan-transport-fleet-micro
   (list u) enemies #:tracker (squad-ability-state-transport-tracker st)
   #:current-frame frame #:home-x 40.0 #:home-y 57.0
   #:raid-goals (hasheqv 1 destination)))

(test-case "Boost admission, observation and arrival are different events"
  (define st (make-squad-ability-state))
  (define (directive t u) (first (delivery st t u)))
  (check-eq? (transport-directive-action (directive 200 departure)) 'medivac-boost)
  (settle-transport-orders! st 200 (hash (cons 2 2116) #t (cons 1 16) #t))
  (check-eq? (transport-directive-action (directive 204 departure)) 'medivac-boost)
  (settle-transport-orders! st 204 (hash (cons 1 2116) #t))
  (check-eq? (transport-directive-reason (directive 208 departure)) 'raid-transit)
  ;; The server did not activate the first boost. Retry after observation lag.
  (check-eq? (transport-directive-action (directive 224 departure)) 'medivac-boost)
  (define fast (hash-set departure 'buffs '(89)))
  (for ([t '(228 244 260 296)])
    (define move (directive t (if (< t 260) fast departure)))
    (check-eq? (transport-directive-action move) 'move-to-drop)
    (check-equal? (transport-directive-tx move) 110.0))
  (check-eq? (transport-directive-reason (directive 300 (hash-set departure 'hp 30.0)))
             'emergency-low-hp-dump))

(test-case "A proposed unload cannot block the next available command"
  (define st (make-squad-ability-state))
  (define probes (for/list ([i (in-range 5)]) (unit (+ 90 i) 'probe 68.0 (+ 56.0 (* i 0.5)))))
  (define (attempt t) (delivery st t departure probes))
  (check-eq? (transport-directive-action (first (attempt 200))) 'transport-drop-moving)
  (settle-transport-orders! st 200 (hash (cons 2 396) #t))
  (check-eq? (transport-directive-action (first (attempt 204))) 'transport-drop-moving)
  (settle-transport-orders! st 204 (hash (cons 1 396) #t))
  (check-equal? (attempt 208) '())
  (check-equal? (attempt 244) '())
  (check-eq? (transport-directive-action (first (attempt 248))) 'transport-drop-moving))
