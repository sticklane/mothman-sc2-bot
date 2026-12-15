#lang racket/base
(require racket/set racket/list rackunit
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/tactics/tactics-engine.rkt")
(define crew '(21 22 23 24 25 26))
(define (unit id sym x y hp max-hp)
  (hasheq 'id id 'tag id 'type sym 'x x 'y y 'hp hp 'max-hp max-hp 'build-progress 1.0))

(define (orders #:flee [flee '()] #:hp [hp 85.0] #:threats [enemies '()] #:old [old #f]
                #:mech [mech 'siege-tank-sieged] #:bunker [bx #f] #:static [buildings '()])
  (define engine (make-tactics-engine-state))
  (define frame 13000)
  (define miners
    (for/list ([tag (in-list crew)] [i (in-naturals)])
      (define u (unit tag 'scv (if (< tag 24) 71.0 82.0) (+ 51.0 (modulo i 3)) 45.0 45.0))
      (if (equal? old tag) (hash-set* u 'order-ability-id 316 'order-target-id 11) u)))
  (define base (unit 42 'command-center 68.0 42.0 1500.0 1500.0))
  (define tank (unit 11 mech 76.0 52.0 hp 175.0))
  (define fp
    (build-frame-perception frame (cons tank miners)
                            (if bx (list base (unit 45 'bunker bx 52.0 301.0 400.0)) (list base))
                            enemies buildings #:race 'Terran))
  (define budget
    (make-default-fairplay-tactical-budget #:frame frame #:cam-x 75.0 #:cam-y 51.0
                                           #:focused-squad-id 'main-army #:max-onscreen-batches 8))
  (define result
    (step-tactics-engine! engine fp #f #f budget #f
                          #:evacuating-workers (list->mutable-seteqv flee)))
  (for*/list ([b (in-list (tactics-step-result-command-batches result))]
              [tag (in-list (tactical-command-batch-unit-tags b))]
              #:when (member tag crew))
    (list tag (tactical-command-batch-ability-sym b) (tactical-command-batch-target-tag b))))
(define lings
  (for/list ([y '(51.0 52.0 53.0)] [tag (in-naturals 30)])
    (unit tag 'zergling 73.0 y 35.0 35.0)))

(define (tags os) (sort (map car os) <))
(define west '(21 22 23))
(define east '(24 25 26))

(test-case "Safe SCVs can take over a fleeing crew's repair slots"
  (check-equal? (tags (orders)) west)
  (check-equal? (tags (orders #:old 22)) '(21 23))
  (check-equal? (tags (orders #:flee west #:old 22)) east)
  (for ([hp '(85.0 154.0)])
    (check-equal? (orders #:flee crew #:hp hp) '()))
  (check-equal? (length (orders #:hp 154.0 #:flee east)) 2)
  (for ([x '(77.0 92.0)]) ; on-screen repair and off-screen bunker staging
    (check-equal? (orders #:hp 175.0 #:bunker x #:flee crew) '())
    (check-equal? (tags (orders #:hp 175.0 #:bunker x #:flee west)) east)))

(test-case "Both repair passes approach from the clear side of a melee fight"
  (define mirrored (map (lambda (u) (hash-set u 'x 80.0)) lings))
  (define fakes (map (lambda (u) (hash-set u 'hallucination? #t)) lings))
  (check-equal? (tags (orders #:threats lings)) east)
  (check-equal? (tags (orders #:threats fakes)) west)
  (check-equal? (orders #:threats lings #:flee east) '())
  (check-equal? (orders #:threats lings #:flee east #:hp 154.0) '())
  (define safe (tags (orders #:threats mirrored #:hp 154.0)))
  (check-equal? (length safe) 2)
  (for ([id (in-list safe)]) (check-not-false (member id west))))

(test-case "An active Cannon blocks field repairs but preserves Bunker defense"
  (define cannon (unit 60 'photon-cannon 76.0 60.0 150.0 150.0))
  (for ([hp '(85.0 154.0)])
    (check-equal? (orders #:hp hp #:static (list cannon)) '())
    (for ([safe (list (hash-set cannon 'powered? #f)
                      (hash-set cannon 'build-progress 0.6)
                      (hash-set cannon 'y 65.0))])
      (check-equal? (tags (orders #:hp hp #:static (list safe))) (tags (orders #:hp hp)))))
  (check-true (pair? (orders #:hp 175.0 #:static (list cannon) #:bunker 77.0))))

(test-case "Avoid sending fresh SCVs into uncontested siege fire"
  (define (siege x) (unit 333 'siege-tank-sieged x 52.0 175.0 175.0))
  (define (fort enemy [bx 80.0])
    (orders #:hp 175.0 #:bunker bx #:threats (list enemy)))
  ;; The allied Tank at x=76 can reach the first attacker but not the second.
  (check-true (ormap (lambda (o) (eq? (cadr o) 'repair)) (fort (siege 89.0))))
  (check-equal? (fort (siege 92.0)) '())
  (check-equal? (fort (siege 104.0) 92.0) '()) ; off-screen staging
  (check-true (pair? (fort (siege 110.0) 92.0)))
  (for ([safe (list (siege 95.0) ; outside range
                    (siege 78.0) ; inside minimum range
                    (hash-set (siege 92.0) 'type 'siege-tank)
                    (hash-set (siege 92.0) 'display-type 2)
                    (hash-set (siege 92.0) 'hallucination? #t))])
    (check-true (ormap (lambda (o) (eq? (cadr o) 'repair)) (fort safe))))
  ;; A damaged mobile Tank cannot answer at this distance. Exercise both the
  ;; grouped repair pass and the individual directives for lighter damage.
  (for ([hp '(85.0 154.0)])
    (define (field x)
      (orders #:hp hp #:mech 'siege-tank #:threats (list (siege x))))
    (check-true (pair? (field 95.0)))
    (check-equal? (field 88.0) '())))

;; Simulate consecutive observations with a newly damaged tank four
;; frames after a mineral-line breach. Inspect the actual wire commands.
(define (scenario n)
  (define rt (make-live-bot-runtime #:race 'Terran))
  (define minerals
    (for/list ([i (in-range 8)])
      (hash 'id (+ 8000 i) 'type 'mineral-field 'x 34.0 'y (+ 36.5 i)
            'minerals 1500 'mineral-contents 1500)))
  (define halls
    (for/list ([i (in-range 2)])
      (hash 'id (+ 10 i) 'type 'command-center 'x (+ 40.0 (* 28.0 i)) 'y 40.0 'build-progress 1.0)))
  (define workers
    (for/list ([i (in-range 12)])
      (hash 'id (+ 100 i) 'type 'scv 'x 35.0 'y (+ 40.0 (* 0.4 i))
            'hp 45 'max-hp 45 'order-ability-id 3666)))
  (define lings
    (for/list ([i (in-range n)])
      (hash 'id (+ 300 i) 'type 'zergling 'x 36.0 'y (+ 40.0 (* 0.75 i))
            'hp 35 'max-hp 35)))
  (define now 7056)
  (define moves (mutable-seteqv))
  (define repairs (mutable-seteqv))
  (for ([f (in-range (- now 48) (+ now 80) 4)])
    (define tank (hash 'id 500 'type 'siege-tank-sieged 'x 33.0 'y 44.0
                       'hp (if (< f (+ now 4)) 175 85) 'max-hp 175))
    (define obs
      (hash 'frame f 'race 'Terran 'enemy-race 'Zerg
            'base-x 40.0 'base-y 40.0 'enemy-x 140.0 'enemy-y 140.0
            'natural-x 68.0 'natural-y 40.0 'minerals 80 'gas 0 'supply-used 15 'supply-cap 23
            'mineral-patches minerals 'ally-buildings halls
            'ally-units (cons tank (if (or (zero? n) (< f now)) workers (cons (hash-set (car workers) 'hp 35) (cdr workers))))
            'enemy-units (if (< f now) '() lings)))
    (define step (hash-ref (step-live-bot-runtime! rt obs) 'fairplay-step-result))
    (for ([cmd (in-list (fairplay-step-result-wire-unit-commands step))]
          #:when (>= f now))
      (for ([tag (in-list (fairplay-unit-cmd-unit-tags cmd))] #:when (<= 100 tag 111))
        (case (fairplay-unit-cmd-ability-id cmd)
          [(16) (set-add! moves tag)]
          [(168 316 3685) (set-add! repairs tag)]))))
  (list (set-count moves) (set-count repairs)))

(test-case "An evacuation keeps priority between move retries on the wire"
  (check-equal? (scenario 0) '(0 3))
  (check-equal? (scenario 8) '(12 0)))
