#lang racket/base
(require rackunit
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt")

;; A flying raider trails a group of workers. The spare base lies much
;; farther east than the detector. Compare actual group MOVE destinations.
(define (retreat race tower #:x [x 49.0] #:progress [progress 1.0]
                  #:two-raiders? [two-raiders? #f] #:chase [chase #f] #:hidden? [hidden? #f] #:edge? [edge? #f]
                  #:arrive? [arrive? #f] #:power [powered? #t] #:crossfire? [crossfire? #f]
                  #:contact-gap? [gap? #f])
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
  (define obs
    (hash 'frame 11000 'race race 'enemy-race 'Terran
          'base-x 44.0 'base-y 40.0 'enemy-x 140.0 'enemy-y 140.0
          'natural-x 90.0 'natural-y 40.0 'minerals 80 'gas 0 'supply-used 12 'supply-cap 40
          'expansion-pads '((44.0 . 40.0) (90.0 . 40.0)) 'mineral-patches minerals
          'ally-buildings (list (point 1 hall 44.0 40.0 1500)
                                (point 2 hall 90.0 40.0 1500)
                                (hash-set* (point 3 tower x 40.0 200)
                                           'build-progress progress 'powered? powered?))
          'ally-units workers 'enemy-units '()))
  (void (step-live-bot-runtime! rt obs))
  (define arrived
    (for/list ([w (in-list workers)])
      (hash-set* w 'x (if (and edge? (= (hash-ref w 'id) 104)) 47.5 51.0)
                 'order-ability-id 0)))
  (define (workers-at f)
    (cond [(and chase (>= f 11116)) arrived]
          [(and arrive? (>= f 11052)) arrived]
          [else workers]))
  ;; After the group has crossed the tower, the aircraft closes from
  ;; the west. Keep the workers still so any second departure is visible.
  (define (opposition f)
    (cond [(and gap? (<= 11052 f 11088)) '()]
          [(and chase (>= f 11116))
           (list (hash-set* (car enemies) 'x chase 'cloak (if hidden? 1 2)))]
          [else enemies]))
  (define targets
    (for*/list ([f (in-range 11020 (if chase 11200 11100) 4)]
                [cmd (in-list
                      (fairplay-step-result-wire-unit-commands
                       (hash-ref (step-live-bot-runtime!
                                  rt (hash-set* obs 'frame f 'enemy-units (opposition f)
                                                 'ally-units (workers-at f)))
                                 'fairplay-step-result)))]
                #:when (and (= (fairplay-unit-cmd-ability-id cmd) 16)
                            (pair? (cdr (fairplay-unit-cmd-unit-tags cmd)))
                            (andmap (lambda (id) (<= 100 id 111)) (fairplay-unit-cmd-unit-tags cmd))))
      (cons (fairplay-unit-cmd-target-x cmd) (fairplay-unit-cmd-target-y cmd))))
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
