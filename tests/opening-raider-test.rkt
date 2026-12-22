#lang racket/base

(require rackunit
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/tactics/squad-registry.rkt"
         "../lib/tactics/tactics-engine.rkt")

;; Exercise squad assignment through the action governor. Positions, vision
;; and reinforcements are injected independently of the commands we collect.
(define (entity tag sym x y hp)
  (hash 'id tag 'type sym 'x x 'y y 'hp hp 'max-hp hp 'build-progress 1.0))

(define (raid #:home [home 'far] #:type [type 'hellion] #:size [size 4]
              #:workers [workers 16] #:guard [guard 'queen] #:hp [hp (if (eq? type 'reaper) 60 90)]
              #:progress [progress 1.0] #:snapshot? [snapshot? #f] #:fog? [fog? #f] #:static? [static? #f])
  (define tower (if (symbol? static?) static? 'spine-crawler))
  (define race (if (memq type '(adept dark-templar)) 'Protoss 'Terran))
  (define rt (make-live-bot-runtime #:race race))
  (define hx (if (eq? home 'near) 124.0 39.0))
  (define hy (if (eq? home 'near) 48.0 135.0))
  (define-values (foe base-type worker-type)
    (case guard
      [(queen) (values 'Zerg 'hatchery 'drone)]
      [(marine) (values 'Terran 'command-center 'scv)]
      [else (values 'Protoss 'nexus 'probe)]))
  (define town
    (hash-set* (entity 55 base-type 142.5 33.5 1500)
               'display-type (if snapshot? 2 1) 'build-progress progress))
  (define base
    (hash 'race race 'enemy-race foe
          'base-x hx 'base-y hy 'enemy-x 142.5 'enemy-y 33.5
          'minerals 0 'gas 0 'supply-used (* (case type [(reaper) 1] [(liberator liberator-ag) 3] [else 2]) size) 'supply-cap 24
          'ally-buildings (if home (list (entity 50 (if (eq? race 'Terran) 'command-center 'nexus) hx hy 1500)) '())
          'enemy-buildings (cons town
                                 (if static? (list (entity 56 tower 139.0 34.0 300)) '()))))
  (lambda (frame close? guards [seen workers] #:damage [damage 0] #:cooldown [cooldown 0.0]
          #:miners [miners #f] #:guards-at [guards-at '(140.0 . 35.0)]
          #:detector [detector #f] #:revealed? [revealed? #f]
          #:escort [escort '()] #:trailer [trailer #f])
    (define units
      (for/list ([i (in-range size)])
        (define trailing? (and trailer (= i (sub1 size))))
        (define u (entity (+ 100 i) type
                          (if trailing? (car trailer) (+ (if close? 139.0 135.0) (* 0.1 i)))
                          (if trailing? (cdr trailer) (+ (if close? 31.0 38.0) i))
                          (if (eq? type 'reaper) 60 90)))
        (cond
          [(memq type '(liberator liberator-ag))
           (hash-set* u 'flying? #t 'hp (if (zero? i) (- hp damage) hp) 'max-hp hp)]
          [(eq? type 'adept)
           (let ([remaining (if (zero? i) (- 140 damage) 140)])
             (hash-set* u 'weapon-cooldown-frames cooldown 'hp remaining 'max-hp 140 'hull-hp (min 70 remaining)
                        'shield (max 0 (- remaining 70))))]
          [(eq? type 'dark-templar)
           (hash-set* u 'hp 120 'max-hp 120 'hull-hp 40 'shield 80 'cloak (if revealed? 2 1))]
          [else (hash-set* u 'hp (if (zero? i) (- hp damage) hp)
                           'weapon-cooldown-frames cooldown)])))
    (define enemies
      (append escort
              (if detector
                  (list (hash-set (entity 560 'overseer (car detector) (cdr detector) 200) 'flying? #t))
                  '())
              (for/list ([i (in-range guards)])
                (entity (+ 600 i) guard (+ (car guards-at) i) (cdr guards-at) 175))
              (for/list ([i (in-range seen)])
                (define wx (if miners (car miners) 139.0))
                (define wy (if miners (cdr miners) 28.0))
                (hash-set (entity (+ 700 i) worker-type (+ wx (* 0.45 i)) wy 40)
                          'display-type (if fog? 2 1)))))
    (define obs (hash-set* base 'frame frame 'ally-units units 'enemy-units enemies))
    (define step (hash-ref (step-live-bot-runtime! rt obs) 'fairplay-step-result))
    (define reg (tactics-engine-state-registry (rt-tactics-engine-state rt)))
    (define sid (squad-registry-owner-of reg 100))
    (define meta (hash-ref (squad-registry-tether-map reg) 0 (hash)))
    (define priority? (memq sid (hash-ref meta 'harass-worker-priority-sids '())))
    (define state (squad-record-state (hash-ref (squad-registry-squads reg) sid)))
    (define commands
      (for/list ([cmd (in-list (fairplay-step-result-wire-unit-commands step))]
                 #:when (memv 100 (fairplay-unit-cmd-unit-tags cmd)))
        cmd))
    (values state priority? commands)))

(define (shoots-worker? cmds)
  (for/or ([cmd (in-list cmds)])
    (and (= 23 (fairplay-unit-cmd-ability-id cmd))
         (<= 700 (fairplay-unit-cmd-target-unit-tag cmd) 715))))

;; These groups have reached the far base before seeing its mineral line.
;; No proxy or additional recruits are available.
(for* ([home '(far #f)] [guard '(stalker queen)])
  (test-case (format "A small raid already at the base passes the ~a (home ~a)" guard home)
    (define step (raid #:type 'reaper #:size 3 #:home home #:guard guard))
    (define support
      (if (eq? guard 'stalker)
          (list (entity 620 'adept 141.0 36.0 140))
          (for/list ([i (in-range 4)])
            (entity (+ 620 i) 'zergling (+ 139.0 (modulo i 2)) (+ 35.0 (quotient i 2)) 35))))
    (define (advance f)
      (define-values (state priority? orders)
        (step f (>= f 100) 1 (cond [(< f 96) 0] [(= f 96) 1] [else 16])
              #:escort support #:miners '(142.0 . 29.0)))
      (check-eq? state 'commit)
      (check-not-false priority?)
      orders)
    (define approaches (for/list ([f (in-range 76 100 4)]) (advance f)))
    (check-true
     (for*/or ([orders (in-list approaches)] [c (in-list orders)])
       (and (= 16 (fairplay-unit-cmd-ability-id c))
            (> (fairplay-unit-cmd-target-x c) 142.5)
            (< (fairplay-unit-cmd-target-y c) 33.5))))
    (check-true (for/or ([f (in-range 100 144 4)]) (shoots-worker? (advance f))))
    (define-values (_state priority? orders) (step 144 #t 4 #:escort support))
    (check-false priority?)
    (check-false (shoots-worker? orders))))

(test-case "A hit before the first sighting breaks parity, a hit in firing range allows a shot"
  (define support (list (entity 620 'adept 141.0 36.0 140)))
  (for ([close? '(#f #t)])
    (define step (raid #:type 'reaper #:size 3 #:guard 'stalker))
    (define-values (_s active? _orders) (step 76 #f 1 0 #:escort support))
    (check-not-false active?)
    (define shots
      (for/list ([f (in-range 80 116 4)])
        (define-values (_state priority? cmds)
          (step f close? 1 (if close? 16 0) #:escort support #:damage 13))
        (check-equal? (and priority? #t) close?)
        (shoots-worker? cmds)))
    (check-equal? (and (memq #t shots) #t) close?)))

(test-case "Keep incomplete waves and defended approaches out of worker focus"
  (for ([step (list (raid #:type 'reaper #:size 1)
                    (raid #:type 'reaper #:size 3 #:home 'near)
                    (raid #:type 'reaper #:size 3 #:static? #t)
                    (raid #:type 'reaper #:size 3 #:snapshot? #t)
                    (raid #:type 'marine #:size 3)
                    (raid #:type 'reaper #:size 3 #:hp 20))])
    (define-values (_state priority? _cmds) (step 76 #f 1 0))
    (check-false priority?))
  ;; Keep the group center close while the last raider is outside the
  ;; base perimeter. A unit back home can also have a different assignment.
  (for ([trailer '((128.0 . 41.0) (39.0 . 135.0))])
    (define-values (_state priority? _cmds)
      ((raid #:type 'reaper #:size 3 #:guard 'stalker)
       76 #f 1 0 #:trailer trailer #:escort (list (entity 620 'adept 141.0 36.0 140))))
    (check-false priority?)))

(for ([home '(far #f)])
  (test-case (format "Finish a raid already in range after shield damage (home ~a)" home)
    (define step (raid #:type 'adept #:size 3 #:guard 'stalker #:home home))
    (define-values (_s active? _m) (step 204 #f 2 0))
    (check-not-false active?)
    (define shots
      (for/list ([frame (in-range 208 268 4)])
        (define-values (st focus? cmds) (step frame #t 2 16 #:damage 52))
        (check-not-false focus?)
        (check-eq? st 'commit)
        (shoots-worker? cmds)))
    (check-not-false (memq #t shots))
    (define-values (_state focus? _cmds) (step 268 #t 2 16 #:damage 112))
    (check-false focus?)))

(test-case "Do not start a losing raid or chase miners out of range under fire"
  (define step (raid #:type 'adept #:size 3 #:guard 'stalker))
  (define-values (_s active? _m) (step 204 #t 2 16 #:damage 52))
  (check-false active?)
  (define next (raid #:type 'adept #:size 3 #:guard 'stalker))
  (define-values (_s1 active1? _m1) (next 204 #f 2 0))
  (check-not-false active1?)
  (define-values (_s2 active2? _m2) (next 208 #f 2 16 #:damage 52))
  (check-false active2?))

(for ([home '(far #f)])
  (test-case (format "Approach, target a worker and disengage when reinforcements arrive (home ~a)" home)
    (define step (raid #:home home))
    ;; Test the approach before miners come into view. Visible workers
    ;; can be targeted immediately, even with the camera elsewhere.
    (define-values (start priority? approach) (step 1940 #f 2 0))
    (check-eq? start 'commit)
    (check-not-false priority?)
    (check-true (for/or ([cmd (in-list approach)])
                  (and (= 16 (fairplay-unit-cmd-ability-id cmd))
                       (> (fairplay-unit-cmd-target-x cmd) 135.0)
                       (< (fairplay-unit-cmd-target-y cmd) 35.0))))
    ;; Reveal the workers, then move into the mineral line.
    (define shots
      (for/list ([frame (in-range 1944 2052 4)])
        (define-values (st _priority? cmds) (step frame (>= frame 1992) 2))
        (check-eq? st 'commit)
        (shoots-worker? cmds)))
    (check-not-false (memq #t shots))
    (define-values (exit still-targeting? retreat) (step 2052 #t 6))
    (check-false still-targeting?)
    (check-eq? exit 'retreat)
    (check-false (shoots-worker? retreat))))

(for ([type '(hellion reaper adept)])
  (test-case (format "~a targets visible workers at a lightly defended base" type)
    (define step (raid #:type type))
    ;; A grenade or shade can precede the first shot.
    (check-true
     (for/or ([frame (in-range 1940 1980 4)])
       (define-values (_state priority? cmds) (step frame #t 1))
       (and priority? (shoots-worker? cmds))))))

(for ([step (list (raid #:static? #t) (raid #:workers 1) (raid #:fog? #t)
                  (raid #:home 'near) (raid #:size 8) (raid #:type 'siege-tank))]
      [name '(fortified builder snapshot home large siege)])
  (test-case (format "Preserve normal combat behavior for ~a" name)
    (define-values (_state priority? _cmds) (step 1940 #f 2))
    (check-false priority?)))

;; Replay openings with the defenders in vision and no miners visible yet.
(for ([type '(hellion adept)] [guard '(queen stalker)] [size '(4 3)])
  (test-case (format "~a approaches the far side, then fires only at visible miners" type)
    (define step (raid #:home #f #:type type #:size size #:guard guard))
    (define orders
      (for/list ([f (in-range 208 240 4)])
        (define-values (state priority? cmds) (step f #f 2 0))
        (check-eq? state 'commit)
        (check-not-false priority?)
        (check-false (shoots-worker? cmds))
        cmds))
    (check-true
     (for*/or ([cmds (in-list orders)] [cmd (in-list cmds)])
       (and (= (fairplay-unit-cmd-ability-id cmd) 16)
            (> (fairplay-unit-cmd-target-x cmd) 142.5)
            (< (fairplay-unit-cmd-target-y cmd) 33.5))))
    (for ([seen '(1 2 3)] [f '(240 244 248)])
      (define-values (state priority? _cmds) (step f #t 2 seen))
      (check-eq? state 'commit)
      (check-not-false priority?))
    (check-true
     (for/or ([f (in-range 252 284 4)])
       (define-values (_state priority? cmds) (step f #t 2 16))
       (and priority? (shoots-worker? cmds))))
    (define-values (exit targeting? _cmds) (step 284 #t 6 16))
    (check-eq? exit 'retreat)
    (check-false targeting?)))

(for ([step (list (raid #:workers 0 #:static? #t) (raid #:workers 0 #:snapshot? #t)
                  (raid #:workers 0 #:progress 0.6) (raid #:workers 0 #:hp 25)
                  (raid #:workers 0 #:home 'near) (raid #:workers 0 #:size 1))]
      [name '(fortified unseen unfinished wounded home lone)])
  (test-case (format "Skip the blind approach for ~a" name)
    (define-values (_state priority? _cmds) (step 208 #f 2))
    (check-false priority?)))

(test-case "Return to normal targeting when the mineral line is visibly empty"
  (define step (raid #:workers 0))
  (define-values (_start approaching? _moves) (step 208 #f 2))
  (define-values (_finish searching? _cmds) (step 240 #t 2))
  (check-not-false approaching?)
  (check-false searching?))

(for* ([type '(hellion adept)] [seen '(2 3)])
  (test-case (format "~a sees ~a miners first, then the rest of the line" type seen)
    (define step (if (eq? type 'hellion) (raid) (raid #:type 'adept #:size 3 #:guard 'stalker)))
    (define-values (st active? _cmds) (step 204 #f 2 seen #:miners '(142.0 . 28.5)))
    (check-eq? st 'commit)
    (check-not-false active?)
    (check-true
     (for/or ([f (in-range 208 280 4)])
       (define-values (_st _active? shots) (step f #t 2 16))
       (shoots-worker? shots)))))

(test-case "Two builders on the approach do not establish a mining line"
  (define-values (_st active? _cmds) ((raid) 204 #f 2 2 #:miners '(138.0 . 36.0)))
  (check-false active?))

(test-case "Partial sightings still require an exposed, complete base and a healthy group"
  (for ([step (list (raid #:fog? #t) (raid #:snapshot? #t) (raid #:progress 0.5)
                    (raid #:hp 25) (raid #:static? #t) (raid #:home 'near))])
    (define-values (_st active? _cmds) (step 204 #f 2 2 #:miners '(142.0 . 28.5)))
    (check-false active?)))

(test-case "Weapon reach includes the worker footprint without extending a chase"
  ;; The closest Adept is at (139, 31). The first Probe is 3.5 tiles east
  ;; and 3 or 3.5 south. Attack range is 4 and the two radii add 0.875 tiles.
  (for ([gap '(3.0 3.5)] [expected? '(#t #f)])
    (define step (raid #:type 'adept #:size 3 #:guard 'stalker))
    (define-values (_st active? _cmds) (step 204 #f 2 0))
    (check-not-false active?)
    (define-values (_st2 focus? _cmds2)
      (step 208 #t 2 4 #:damage 52 #:miners (cons 142.5 (- 31.0 gap))))
    (check-equal? (and focus? #t) expected?)))

;; Three Dark Templars and two Queens. The failed raid alternated between
;; the Hatchery and a Queen, even after Drones were visible.
(for ([home '(far #f)])
  (test-case (format "An undetected Dark Templar raid reaches the miners (home ~a)" home)
    (define step (raid #:type 'dark-templar #:size 3 #:home home))
    (define-values (st active? _orders) (step 76 #f 2 0))
    (check-not-false active?)
    (check-eq? st 'commit)
    (define attacks
      (for*/list ([f (in-range 80 224 4)]
                  [cmd (in-list
                        (let-values ([(s prio? cs)
                                      (step f (>= f 140) 2 16 #:detector '(90.0 . 50.0))])
                          (check-not-false prio?)
                          cs))]
                  #:when (= 23 (fairplay-unit-cmd-ability-id cmd)))
        (fairplay-unit-cmd-target-unit-tag cmd)))
    (check-true (for/or ([t attacks]) (<= 700 t 715)))
    (check-false (memv 55 attacks))
    ;; Allow the squad planner to refresh. The ability pass can target
    ;; the Hatchery again once an Overseer reaches the line.
    (define resumed
      (for/list ([f (in-range 224 276 4)])
        (define-values (_state still-active? cmds)
          (step f #t 2 16 #:detector '(145.0 . 28.0)))
        (check-false still-active?)
        (check-false (shoots-worker? cmds))
        (for/or ([cmd (in-list cmds)]) (= 55 (fairplay-unit-cmd-target-unit-tag cmd)))))
    (check-not-false (memq #t resumed))))

(test-case "Cloak does not justify raiding under detection or inside the home perimeter"
  (for ([step (list (raid #:type 'dark-templar #:size 3 #:home 'near)
                    (raid #:type 'dark-templar #:size 3 #:static? #t))])
    (define-values (_s active? _orders) (step 76 #f 2))
    (check-false active?))
  (for ([revealed? '(#f #t)])
    (define step (raid #:type 'dark-templar #:size 3))
    (define-values (_s active? _orders)
      (step 76 #f 2 16 #:detector (and (not revealed?) '(148.0 . 31.0)) #:revealed? revealed?))
    (check-false active?)))


(test-case "The same Overseer crossing the mineral line invalidates a cached raid"
  (define step (raid #:type 'dark-templar #:size 3))
  (for ([f '(76 80 84 88)] [covered? '(#f #t #f #t)])
    (define-values (_s active? _cmds)
      (step f #t 2 16 #:detector (if covered? '(145.0 . 28.0) '(90.0 . 50.0))))
    (check-equal? (and active? #t) (not covered?))))

;; A Probe can be the nearest enemy even while the Stalkers are behind us.
;; A step away from that Probe used to walk the squad back into the guards.
(for* ([type '(adept reaper)] [guard '(stalker zealot)] [behind? '(#t #f)])
  (test-case (format "~a reloads with ~a guards behind the raid? ~a" type guard behind?)
    (define adept? (eq? type 'adept))
    (define step (raid #:type type #:size (if adept? 3 4) #:guard guard))
    (define (advance f cd)
      (define arrived? (>= f 232))
      (define-values (state priority? cmds)
        (step f arrived? (cond [(>= f 272) 6] [adept? 2] [else 1]) (if arrived? 12 0)
              #:guards-at (if behind? '(135.0 . 34.0) '(142.0 . 30.0))
              #:miners '(141.5 . 29.5) #:cooldown cd
              #:damage (if (>= f 240) 52 0)))
      (when arrived?
        (check-eq? state (if (< f 272) 'commit 'retreat))
        (check-equal? (and priority? #t) (< f 272)))
      cmds)
    (for ([f (in-range 212 232 4)]) (advance f 0.0))
    ;; Adepts fire on first sight. Reapers can lead with a grenade.
    (define opening (append (advance 232 0.0) (advance 236 0.0)))
    (check-true (shoots-worker? opening))
    (define move (findf (lambda (c) (= (fairplay-unit-cmd-ability-id c) 16))
                        (advance 240 23.0)))
    (check-not-false move)
    (check-equal? (> (fairplay-unit-cmd-target-x move) 139.3) behind?)
    (for ([f (in-range 244 260 4)]) (advance f (- 263.0 f)))
    (check-true (shoots-worker? (advance 260 3.0)))
    (check-false (shoots-worker? (advance 272 23.0)))))

;; Replay regression. A pack facing two Queens previously moved away from
;; the miners on every reload, then had to approach again to fire.
(for ([mx '(141.5 143.5)] [near? '(#t #f)])
  (test-case (format "Hellions reload toward the worker line at ~a" mx)
    (define step (raid #:home #f))
    (define (advance f [cd 0.0] [guards 2])
      (define arrived? (>= f 232))
      (define-values (state priority? cmds)
        (step f arrived? guards (if arrived? 12 0)
              #:miners (cons mx 29.5) #:cooldown cd))
      (when (and arrived? (= guards 2))
        (check-eq? state 'commit)
        (check-not-false priority?))
      cmds)
    (for ([f (in-range 212 232 4)]) (advance f))
    (define first-shot (advance 232))
    (advance 236)
    (check-true (shoots-worker? first-shot))
    ;; The center worker lines up more miners in the closer formation.
    ;; In the farther formation only the near end is within range.
    (define tag (fairplay-unit-cmd-target-unit-tag (car first-shot)))
    (check-true (if near? (<= 705 tag 706) (= tag 700)))
    (define reload (advance 240 35.0))
    (check-true (for/or ([c (in-list reload)])
                  (and (= (fairplay-unit-cmd-ability-id c) 16)
                       (> (fairplay-unit-cmd-target-x c) 139.3)
                       (< (fairplay-unit-cmd-target-y c) 32.5))))
    (for ([f (in-range 244 272 4)]) (advance f (- 275.0 f)))
    (check-true (shoots-worker? (advance 272 3.0)))
    (define-values (state priority? _orders)
      (step 276 #t 6 12 #:miners (cons mx 29.5) #:cooldown 35.0))
    (check-eq? state 'retreat)
    (check-false priority?)))

(for ([tower '(missile-turret spore-crawler)])
  (test-case (format "Ground raiders can pass ~a but it still detects a cloaked raid" tower)
    (define guard (if (eq? tower 'missile-turret) 'marine 'queen))
    (define step (raid #:guard guard #:static? tower))
    (define-values (state active? _orders) (step 1940 #f 1))
    (check-eq? state 'commit)
    (check-not-false active?)
    (check-not-false
     (for/or ([frame (in-range 1944 2044 4)])
       (define-values (_state priority? cmds) (step frame #t 1))
       (and priority? (shoots-worker? cmds))))
    (define dt (raid #:type 'dark-templar #:size 3 #:guard guard #:static? tower))
    (define-values (_state visible? _cmds) (dt 1940 #t 0))
    (check-false visible?)))

(test-case "Liberators stay on the mineral line after the last Queen falls"
  (for ([mode '(liberator liberator-ag)])
    (define step (raid #:type mode #:size 2 #:hp 180))
    (for ([f (in-range 252 500 8)])
      (define-values (state priority? _) (step f #f 0))
      (check-not-false priority?)
      (check-eq? state 'commit))))

(test-case "Liberators respect known anti-air at the mineral line"
  (for ([tower '(spore-crawler missile-turret photon-cannon)])
    (define step (raid #:type 'liberator #:size 2 #:hp 180 #:static? tower))
    (define-values (_ priority? orders) (step 252 #f 0))
    (check-false priority?)))

(test-case "Fighter mode closes on an exposed mineral line before the miners are visible"
  (define step (raid #:type 'liberator #:size 2 #:hp 180 #:workers 0))
  (check-true
   (for/or ([f (in-range 252 316 4)])
     (define-values (state priority? commands) (step f #f 0))
     (and priority? (eq? state 'commit)
          (for/or ([cmd (in-list commands)])
            (and (= (fairplay-unit-cmd-ability-id cmd) 16)
                 (> (fairplay-unit-cmd-target-x cmd) 142.5)
                 (< (fairplay-unit-cmd-target-y cmd) 33.5)))))))

(test-case "A grounded defense leaves its mining line open to an Oracle wing"
  (define (destination tower)
    (define rt (make-live-bot-runtime #:race 'Protoss))
    (define obs
      (hash 'race 'Protoss 'enemy-race 'Zerg 'frame 5376
            'base-x 39.0 'base-y 135.0 'enemy-x 142.5 'enemy-y 33.5
            'minerals 0 'gas 0 'supply-used 12 'supply-cap 24
            'ally-buildings (list (entity 50 'nexus 39.0 135.0 1500))
            'ally-units
            (append (list (entity 201 'zealot 45.0 130.0 100)
                          (entity 202 'zealot 47.0 130.0 100)
                          (entity 203 'adept 47.0 134.0 70))
                    (for/list ([i (in-range 2)])
                      (hash-set* (entity (+ i 100) 'oracle (+ 45.0 i) 124.0 100)
                                 'shield 60 'max-shield 60 'energy 50.0 'flying? #t)))
            'enemy-buildings
            (list (entity 55 'hatchery 142.5 33.5 1500)
                  (entity 56 'hatchery 110.5 33.5 1500)
                  (entity 57 tower 111.0 35.0 300))
            'enemy-units
            (for/list ([i (in-range 6)])
              (entity (+ 700 i) 'drone (+ 108.0 i) 29.0 40))))
    (step-live-bot-runtime! rt obs)
    (define reg (tactics-engine-state-registry (rt-tactics-engine-state rt)))
    (define wing (hash-ref (squad-registry-squads reg) (squad-registry-owner-of reg 100)))
    (check-eq? (squad-registry-owner-of reg 100) 'harass-prong-a)
    (squad-record-objective-x wing))
  (check-= (destination 'spine-crawler) 110.5 6.0)
  (check-= (destination 'spore-crawler) 142.5 6.0))
