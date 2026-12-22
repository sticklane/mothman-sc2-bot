#lang racket/base
(require rackunit
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt")

;; A flying raider trails a group of workers. The spare base lies much
;; farther east than the detector. Compare actual group MOVE destinations.
(define (retreat race tower #:x [x 49.0] #:progress [progress 1.0]
                  #:two-raiders? [two-raiders? #f] #:chase [chase #f] #:hidden? [hidden? #f] #:edge? [edge? #f]
                  #:arrive? [arrive? #f] #:power [powered? #t] #:crossfire? [crossfire? #f]
                  #:contact-gap? [gap? #f] #:receiving? [receiving? #f] #:third [third #f]
                  #:wave [wave 0] #:guards [guards #f] #:wounded [wounded 0] #:reinforce? [reinforce? #f]
                  #:blocked? [blocked? #f] #:reopen? [reopen? #f] #:finish? [finish? #f])
  (define-values (worker hall)
    (case race [(Zerg) (values 'drone 'hatchery)] [(Terran) (values 'scv 'command-center)]
          [else (values 'probe 'nexus)]))
  (define rt (make-live-bot-runtime #:race race))
  (define (point id type x y hp)
    (hash 'id id 'type type 'x x 'y y 'hp hp 'max-hp hp))
  (define workers
    (for/list ([i (in-range 12)])
      (hash-set* (point (+ 100 i) worker 39.0 (+ 37.25 (* 0.5 i)) 40)
                 'order-ability-id 3666 'order-target-tag 8000)))
  (define enemies
    (append (list (hash-set* (point 501 'banshee 34.0 40.0 140)
                             'flying? #t 'cloak (if two-raiders? 2 1)))
            (if two-raiders? (list (hash-set* (point 503 'banshee 35.5 40.0 140)
                                        'flying? #t 'cloak 2)) '())
            (if crossfire? (list (point 502 'marine 51.0 45.0 45)) '())))
  (define minerals
    (for/list ([i (in-range 8)])
      (hash-set (point (+ 8000 i) 'mineral-field 38.0 (+ 36.5 i) 1500)
                'mineral-contents 1500)))
  (define extra-halls
    (if third
        (list (hash-set* (point 4 hall 61.0 59.0 1500)
                         'build-progress third 'ideal-harvesters 16))
        '()))
  (define extra-patches
    (if third
        (for/list ([i (in-range 8)])
          (hash-set (point (+ 8200 i) 'mineral-field 66.0 (+ 55.5 i) 1500)
                    'mineral-contents 1500))
        '()))
  (define obs
    (hash 'frame 11000 'race race 'enemy-race 'Terran
          'base-x 44.0 'base-y 40.0 'enemy-x 140.0 'enemy-y 140.0
          'natural-x 90.0 'natural-y 40.0 'minerals 80 'gas 0 'supply-used 12 'supply-cap 40
          'expansion-pads (append '((44.0 . 40.0) (90.0 . 40.0)) (if third '((61.0 . 59.0)) '()))
          'mineral-patches
          (if receiving?
              (append minerals extra-patches
                      (for/list ([i (in-range 8)])
                        (hash-set (point (+ 8100 i) 'mineral-field 95.0 (+ 36.5 i) 1500)
                                  'mineral-contents 1500)))
              (append minerals extra-patches))
          'ally-buildings (list* (point 1 hall 44.0 40.0 1500)
                                (hash-set (point 2 hall 90.0 40.0 1500)
                                          'ideal-harvesters (if receiving? 16 0))
                                (hash-set* (point 3 tower x 40.0 200)
                                           'build-progress progress 'powered? powered?)
                                extra-halls)
          'ally-units workers 'enemy-units '()))
  (void (step-live-bot-runtime! rt obs))
  (define arrived
    (for/list ([w (in-list workers)])
      (hash-set* w 'x (if (and edge? (= (hash-ref w 'id) 104)) 47.5 51.0)
                 'hp (if (< (hash-ref w 'id) (+ 100 wounded)) 20 40)
                 'order-ability-id 0)))
  (define departure #f)
  (define mining? #f)
  (define (workers-at f)
    (cond [(and finish? departure)
           (for/list ([w (in-list arrived)])
             (define elapsed (- f departure))
             (if (< elapsed 224)
                 (hash-set* w 'x (+ 51.0 (* elapsed 0.16)) 'order-ability-id 16
                            'order-target-x 90.0 'order-target-y 40.0)
                 (hash-set w 'x 88.0)))]
          [(and chase (>= f 11116)) arrived]
          [(and arrive? (>= f 11052)) arrived]
          [else workers]))
  ;; After the group has crossed the tower, the aircraft closes from
  ;; the west. Keep the workers still so any second departure is visible.
  (define (opposition f)
    (cond [(and blocked? (or (not reopen?) (< f 11132)))
           (append (or guards (list (point 535 'marine 72.0 40.0 45)))
                   (if (and reinforce? departure (>= f (+ departure 4)))
                       (list (point 536 'marine 72.0 41.0 45)) '())
                   (if (>= f 11052)
                       (for/list ([i (in-range wave)])
                         (point (+ 600 i) 'marine 36.0 (+ 36.0 (* i 0.5)) 45))
                       '())
                   enemies)]
          [(and gap? (<= 11052 f 11088)) '()]
          [(and chase (>= f 11116))
           (list (hash-set* (car enemies) 'x chase 'cloak (if hidden? 1 2)))]
          [else enemies]))
  (define targets
    (for*/list ([f (in-range 11020 (cond [finish? 11520] [(or chase receiving?) 11200] [else 11100]) 4)]
                [cmd (in-list
                      (fairplay-step-result-wire-unit-commands
                       (hash-ref (step-live-bot-runtime!
                                  rt (hash-set* obs 'frame f 'enemy-units (opposition f)
                                                 'ally-units (workers-at f)))
                                 'fairplay-step-result)))]
                #:do [(when (and finish? departure (>= (- f departure) 224)
                                 (= (fairplay-unit-cmd-ability-id cmd) 3666)
                                 (<= 8100 (fairplay-unit-cmd-target-unit-tag cmd) 8107))
                        (set! mining? #t))]
                #:when (and (= (fairplay-unit-cmd-ability-id cmd) 16)
                            (pair? (cdr (fairplay-unit-cmd-unit-tags cmd)))
                            (andmap (lambda (id) (<= 100 id 111)) (fairplay-unit-cmd-unit-tags cmd))))
      (when (and finish? (> (fairplay-unit-cmd-target-x cmd) 85.0))
        (unless departure (set! departure f)))
      (cons (fairplay-unit-cmd-target-x cmd) (fairplay-unit-cmd-target-y cmd))))
  (when (and finish? (not reinforce?)) (check-true mining?))
  (check-not-equal? targets '())
  targets)

(for ([race '(Zerg Terran Protoss)] [tower '(spore-crawler missile-turret photon-cannon)])
  (test-case (format "~a workers take cover behind a nearby detector" race)
    (for ([p (in-list (retreat race tower))])
      (check-true (< 49.0 (car p) 52.0))
      (check-= (cdr p) 40.0 1.0)))
  (test-case (format "~a workers skip unfinished or contested cover" race)
    (for ([p (in-list (append (retreat race tower #:progress 0.9)
                              (retreat race tower #:x 32.0)))])
      (check-= (car p) 90.0 1.0))
    (for ([p (in-list (retreat race tower #:crossfire? #t))])
      (check-true (> (abs (- (car p) 51.0)) 5.0)))))

(for ([race '(Zerg Terran Protoss)] [tower '(spore-crawler missile-turret photon-cannon)])
  (test-case (format "~a miners prefer the clear completed base during an air raid" race)
    (define (first-exit third blocked?)
      (car (retreat race tower #:progress 0.9 #:receiving? #t #:third third #:blocked? blocked?)))
    (check-= (car (first-exit 0.86 #f)) 90.0 1.0)
    (check-= (car (first-exit 1.0 #f)) 61.0 1.0)
    ;; Keep the only clear escape when the completed base is cut off.
    (check-= (car (first-exit 0.86 #t)) 61.0 1.0)))

(test-case "Sheltered workers wait for a completed mineral line before leaving cover"
  (define (sheltered third)
    (retreat 'Protoss 'photon-cannon #:arrive? #t #:receiving? #t
             #:third third #:blocked? #t))
  (for ([p (in-list (sheltered 0.9))]) (check-= (car p) 51.0 1.0))
  (check-true (for/or ([p (in-list (sheltered 1.0))]) (<= (abs (- (car p) 61.0)) 1.0))))

(test-case "Arriving under cover does not send the group on to the exposed expansion"
  (for ([p (in-list (retreat 'Terran 'missile-turret #:arrive? #t))])
    (check-= (car p) 51.0 1.0)))

(test-case "A brief gap in contact cannot turn a sheltered group toward the expansion"
  (for ([p (in-list (retreat 'Terran 'missile-turret #:arrive? #t #:contact-gap? #t))])
    (check-= (car p) 51.0 1.0)))

(test-case "An unpowered Cannon cannot protect fleeing Probes"
  (for ([p (in-list (retreat 'Protoss 'photon-cannon #:power #f))])
    (check-= (car p) 90.0 1.0)))

(for ([race '(Zerg Terran Protoss)] [tower '(spore-crawler missile-turret photon-cannon)])
  (test-case (format "~a miners stay behind a firing tower until the attacker can reach them" race)
    ;; The Banshee is seven tiles from the tower but nine from the workers.
    (for ([p (in-list (retreat race tower #:chase 42.0))])
      (check-= (car p) 51.0 1.0))
    ;; If the Banshee gets close enough to shoot, release the group.
    (check-not-false (for/or ([p (in-list (retreat race tower #:chase 46.0))])
                       (> (car p) 60.0)))))

(test-case "Keep evacuating if one miner is in reach or the pursuer remains hidden"
  (for ([path (in-list (list (retreat 'Terran 'missile-turret #:chase 42.0 #:edge? #t)
                             (retreat 'Zerg 'spore-crawler #:chase 42.0 #:hidden? #t)))])
    (check-= (caar path) 51.0 1.0)
    (check-not-false (for/or ([p (in-list (cdr path))]) (> (car p) 60.0)))))

(test-case "Cross a firing tower when the first stop is still in Banshee range"
  ;; Miners are on the exposed side. The nearer Banshee can hit the usual
  ;; stop at x=42. A deeper stop is still within the tower's coverage.
  (for ([race '(Terran Protoss Zerg)] [tower '(missile-turret photon-cannon spore-crawler)])
    (define path (retreat race tower #:x 40.0 #:two-raiders? #t))
    (for ([p (in-list path)])
      (check-true (< 42.625 (car p) 48.0)))
    (for ([p (in-list (retreat race tower #:x 40.0 #:two-raiders? #t #:progress 0.9))])
      (check-= (car p) 90.0 1.0))))

;; The mineral line runs across the turret's firing arc. The nearer stop
;; leaves workers in range. The Command Center occupies the straight exit.
(define (side-raid race worker hall tower #:progress [progress 1.0] #:angle [angle 1.0]
                   #:hidden? [hidden? #f] #:advance [advance 0.0] #:crossing? [crossing? #f])
  (define rt (make-live-bot-runtime #:race race))
  (define (mx x) (+ 140.0 (* angle (- x 140.0))))
  (define (record id sym x y hp)
    (hasheq 'id id 'type sym 'x (mx x) 'y y 'hp hp 'max-hp hp))
  (define patches
    (for/list ([pt '((142 27.5) (143 26.5) (145 27.5) (148 28.5)
                     (149 29.5) (149 31.5) (150 32.5) (149 33.5))] [i (in-naturals 8000)])
      (hash-set (record i 'mineral-field (car pt) (cadr pt) 1500) 'mineral-contents 1500)))
  (define workers
    (for/list ([pt '((142 28) (141 28) (143 27) (143 28) (144 28) (144 28) (147 29) (146 29)
                     (148 30) (147 30) (147 32) (147 31) (149 34) (148 32) (147 33) (147 33))]
               [i (in-naturals)])
      (hash-set* (record (+ 100 i) worker (+ 0.5 (car pt)) (+ (if crossing? 0.0 0.5) (cadr pt)) 45)
                 'order-ability-id 3666 'order-target-tag (+ 8000 (quotient i 2)))))
  (define enemies
    (for/list ([y '(22.30 23.74)] [id '(501 502)])
      (hash-set* (record id 'banshee (if crossing? 140.2 139.2) (+ y advance) 140) 'flying? #t 'cloak (if hidden? 1 2))))
  (define buildings
    (list (record 1 hall 142.5 33.5 1500) (record 2 hall 144.5 58.5 1500)
          (hash-set (record 3 tower 140.0 29.0 200) 'build-progress progress)))
  (define obs
    (hasheq 'frame 11000 'race race 'enemy-race 'Terran
            'base-x (mx 142.5) 'base-y 33.5 'enemy-x 33.5 'enemy-y 138.5
            'natural-x (mx 144.5) 'natural-y 58.5 'minerals 80 'gas 0 'supply-used 16 'supply-cap 40
            'expansion-pads (list (cons (mx 142.5) 33.5) (cons (mx 144.5) 58.5))
            'mineral-patches patches 'ally-buildings buildings 'ally-units workers 'enemy-units '()))
  (void (step-live-bot-runtime! rt obs))
  (for*/first ([f (in-range 11020 11100 4)]
              [cmd (in-list
                    (fairplay-step-result-wire-unit-commands
                     (hash-ref (step-live-bot-runtime!
                                rt (hash-set* obs 'frame f 'enemy-units enemies
                                              'ally-units (if (< f 11036) workers (cdr workers))))
                               'fairplay-step-result)))]
              #:when (and (= (fairplay-unit-cmd-ability-id cmd) 16)
                          (pair? (cdr (fairplay-unit-cmd-unit-tags cmd)))))
    (cons (mx (fairplay-unit-cmd-target-x cmd)) (fairplay-unit-cmd-target-y cmd))))

(test-case "Closing aircraft leave a narrow safe angle between the hall and the firing arc"
  (for ([angle '(1.0 -1.0)])
    (define dst (side-raid 'Terran 'scv 'command-center 'missile-turret
                           #:angle angle #:advance 2.26))
    (define (distance x y)
      (sqrt (+ (expt (- (car dst) x) 2) (expt (- (cdr dst) y) 2))))
    (check-true (<= (distance 140.0 29.0) 7.01) (format "destination ~a" dst))
    (check-true (> (distance 139.2 26.0) 7.125))
    (check-true (> (max (abs (- (car dst) 142.5)) (abs (- (cdr dst) 33.5))) 2.875))
    (check-true (> (cdr (side-raid 'Terran 'scv 'command-center 'missile-turret
                                    #:angle angle #:advance 2.26 #:hidden? #t)) 50.0))))

(for ([race '(Zerg Terran Protoss)] [worker '(drone scv probe)]
      [hall '(hatchery command-center nexus)] [tower '(spore-crawler missile-turret photon-cannon)])
  (for ([angle '(1.0 -1.0)])
    (test-case (format "~a workers use a clear flank under tower fire, orientation ~a" race angle)
      (define dst (side-raid race worker hall tower #:angle angle))
      (define x (car dst))
      (define y (cdr dst))
      (define (distance x0 y0) (sqrt (+ (expt (- x x0) 2) (expt (- y y0) 2))))
      (check-true (< (distance 140.0 29.0) 7.0))
      (check-true (> (distance 139.2 23.74) 7.125))
      (check-true (> (max (abs (- x 142.5)) (abs (- y 33.5))) 2.875))
      (check-true (> (cdr (side-raid race worker hall tower #:angle angle #:progress 0.8)) 50.0))
      (check-true (> (cdr (side-raid race worker hall tower #:angle angle #:hidden? #t)) 50.0))))

  (for ([angle '(1.0 -1.0)])
    (test-case (format "~a miners still take cover when both Banshees advance, orientation ~a" race angle)
      (define (target #:hidden? [hidden? #f] #:progress [progress 1.0])
        (side-raid race worker hall tower #:angle angle #:advance 1.0 #:crossing? #t
                   #:hidden? hidden? #:progress progress))
      (define dst (target))
      (define x (car dst))
      (define y (cdr dst))
      (define (distance a b) (sqrt (+ (expt (- x a) 2) (expt (- y b) 2))))
      ;; Keep the worker inside the tower's reach and clear of both aircraft and the hall.
      (check-true (<= (distance 140.0 29.0) (+ 7.625 1e-8)))
      (check-true (> (distance 140.2 24.74) 7.125))
      (check-true (> (max (abs (- x 142.5)) (abs (- y 33.5))) 2.875))
      (check-true (> (cdr (target #:progress 0.8)) 50.0))
      (check-true (> (cdr (target #:hidden? #t)) 50.0)))))

(test-case "Shelter buys time to reach a working mineral line"
  (define (path blocked? reopen?)
    (retreat 'Zerg 'spore-crawler #:arrive? #t #:receiving? #t
             #:blocked? blocked? #:reopen? reopen?))
  (define (reaches? path)
    (and (< 49.0 (caar path) 52.0)
         (for/or ([p (in-list path)]) (< (abs (- (car p) 90.0)) 1.0))))
  (check-true (reaches? (path #f #f)))
  (check-false (reaches? (path #t #f)))
  (check-true (reaches? (path #t #t))))

(test-case "A surrounded group can leave temporary cover through limited fire"
  (define guard (hash 'id 535 'type 'marine 'x 72.0 'y 40.0 'hp 45 'max-hp 45))
  (define (crosses? guards [wave 16] [wounded 0])
    (define path (retreat 'Zerg 'spore-crawler #:arrive? #t #:receiving? #t #:blocked? #t
                          #:wave wave #:guards guards #:wounded wounded))
    (check-= (caar path) 51.0 1.0)
    (for/or ([p (in-list path)]) (< (abs (- (car p) 90.0)) 1.0)))
  (check-true (crosses? (list guard)))
  (check-false (crosses? (list guard) 1))
  (check-false (crosses? (list guard) 16 6))
  (check-true (crosses? (list guard) 16 5))
  (check-false (crosses? (list guard (hash-set guard 'id 536))))
  (check-false (crosses? (list (hash-set guard 'type 'hellion))))
  (check-false (crosses? (list (hash-set guard 'buffs '(stimpack))))))

(test-case "A confirmed departure continues past one guard and turns for a second"
  (define (turns-back? reinforce?)
    (define path
      (retreat 'Zerg 'spore-crawler #:arrive? #t #:receiving? #t #:finish? #t
               #:blocked? #t #:wave 16 #:reinforce? reinforce?))
    (define crossing (memf (lambda (p) (> (car p) 85.0)) path))
    (check-not-false crossing)
    (for/or ([p (in-list (cdr crossing))]) (< (car p) 75.0)))
  (check-false (turns-back? #f))
  (check-true (turns-back? #t)))

(test-case "A sheltered group finishes the crossing and mines while the Banshee stays"
  (define path (retreat 'Zerg 'spore-crawler #:arrive? #t #:receiving? #t #:finish? #t))
  (check-= (caar path) 51.0 1.0)
  ;; The controller can retry the first move before the workers arrive.
  (define crossed? #f)
  (for ([p (in-list path)])
    (when (> (car p) 85.0) (set! crossed? #t))
    (check-= (car p) (if crossed? 90.0 51.0) 1.0))
  (check-true crossed?))

(test-case "An evacuated base cannot recall miners to gas until the raid clears"
  (define rt (make-live-bot-runtime #:race 'Zerg))
  (define (point id type x y hp)
    (hash 'id id 'type type 'x x 'y y 'hp hp 'max-hp hp))
  (define ws
    (for/list ([i (in-range 28)])
      (define home? (< i 12))
      (hash-set* (point (+ 100 i) 'drone (if home? 39.0 87.0) (+ 37.25 (* 0.5 (modulo i 12))) 40)
                 'order-ability-id 3666 'order-target-tag (if home? 8000 8100))))
  (define obs
    (hash 'race 'Zerg 'enemy-race 'Terran
          'base-x 44.0 'base-y 40.0 'enemy-x 140.0 'enemy-y 140.0
          'natural-x 90.0 'natural-y 40.0 'minerals 200 'gas 0 'supply-used 28 'supply-cap 40
          'expansion-pads '((44.0 . 40.0) (90.0 . 40.0))
          'mineral-patches
          (for*/list ([tag '(8000 8100)] [i (in-range 8)])
            (hash-set (point (+ tag i) 'mineral-field (if (= tag 8000) 38.0 95.0) (+ 36.5 i) 1500)
                      'mineral-contents 1500))
          'ally-buildings
          (list (point 1 'hatchery 44.0 40.0 1500)
                (hash-set* (point 2 'hatchery 90.0 40.0 1500) 'assigned-harvesters 16 'ideal-harvesters 16)
                (point 3 'spore-crawler 49.0 40.0 200)
                (point 4 'spawning-pool 44.0 33.0 1000)
                (hash-set* (point 5 'extractor 49.0 45.0 500)
                           'vespene-contents 1500 'assigned-harvesters 0 'ideal-harvesters 3))
          'ally-units ws))
  (define enemies (list (hash-set* (point 501 'banshee 34.0 40.0 140) 'flying? #t 'cloak 1)))
  (define (gas-orders first last contacts)
    (for*/list ([f (in-range first last 8)]
                #:do [(define step (step-live-bot-runtime! rt (hash-set* obs 'frame f 'enemy-units contacts)))]
                [cmd (in-list (fairplay-step-result-wire-unit-commands (hash-ref step 'fairplay-step-result)))]
                #:when (eqv? 5 (fairplay-unit-cmd-target-unit-tag cmd)))
      (list f (fairplay-unit-cmd-unit-tags cmd))))
  (check-equal? (gas-orders 11020 11320 enemies) '())
  (check-not-equal? (gas-orders 11320 11800 '()) '()))
