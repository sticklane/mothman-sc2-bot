#lang racket/base

(require rackunit racket/list
         "../lib/perception/frame-perception.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         (only-in "../lib/fairplay/human-attention-controller.rkt" attention-feedback->tactical-budget)
         "../lib/tactics/tactics-types.rkt"
         "../lib/tactics/tactics-engine.rkt"
         "../lib/tactics/order-ledger.rkt"
         "../lib/tactics/squad-abilities.rkt"
         "../lib/tactics/mineral-line-defense.rkt")

(define frame 7200)
(define (budget x y #:free? [free? #t] #:slots [slots 6])
  (parameterize ([current-free-camera? free?])
    (attention-feedback->tactical-budget
     (attention-feedback frame x y 24.0 18.0 #t 'main-army 0 0.0 0.0 0.0 slots (hasheq)))))
(define (unit id sym x y hp [maximum hp])
  (hasheq 'id id 'tag id 'type sym 'unit-type sym 'x x 'y y 'hp hp
          'max-hp maximum 'display-type 1 'build-progress 1.0))

(test-case "A Viper supporting a second fight can Abduct a visible Tank"
  (define allies
    (list (unit 1 'roach 130.0 130.0 145)
          (hash-set* (unit 2 'viper 50.0 50.0 150) 'flying? #t 'energy 90.0)
          (unit 3 'roach 54.0 49.5 145) (unit 4 'roach 54.0 50.5 145)))
  (define tank (unit 5 'siege-tank-sieged 58.5 50.0 175))
  (define (orders b enemy)
    (define fp (build-frame-perception frame allies '() (list enemy) '() #:race 'Zerg))
    (define-values (commands acted)
      (step-squad-abilities! (make-squad-ability-state) fp
                             (squad-view 'main-army 'commit '(1) #f 130.0 130.0 2.0 #f)
                             b (make-order-ledger) #:support-tags '(2 3 4) #:max-batches 3))
    (for/list ([cmd commands] #:when (eq? 'abduct (tactical-command-batch-ability-sym cmd)))
      (cons (tactical-command-batch-unit-tags cmd) (tactical-command-batch-target-tag cmd))))
  (check-equal? (orders (budget 130.0 130.0 #:free? #f) tank) '())
  (check-equal? (orders (budget 130.0 130.0) tank) '(((2) . 5)))
  (check-equal? (orders (budget 50.0 50.0) tank) '(((2) . 5)))
  (check-equal? (orders (budget 130.0 130.0) (hash-set tank 'display-type 2)) '()))

(test-case "A distant damaged Bunker can be repaired, but zero events stay zero"
  (define crew
    (for/list ([tag (in-range 100 110)]) (unit tag 'scv 99.0 171.0 45)))
  (define fp
    (build-frame-perception frame crew (list (unit 1 'orbital-command 98.5 173.5 1500)
                                             (unit 2 'bunker 105.0 170.0 180 400))
                            '() '() #:race 'Terran))
  (define (commands b)
    (tactics-step-result-command-batches
     (step-tactics-engine! (make-tactics-engine-state) fp #f #f b #f)))
  (define (repair? b)
    (for/or ([cmd (commands b)])
      (and (eq? (tactical-command-batch-ability-sym cmd) 'repair)
           (= (tactical-command-batch-target-tag cmd) 2))))
  (check-false (repair? (budget 32.0 32.0 #:free? #f)))
  (check-true (repair? (budget 32.0 32.0)))
  (check-equal? (commands (budget 32.0 32.0 #:slots 0)) '()))

(test-case "An injured Drone escapes away from the attack during a camera jump"
  (define w (unit 1 'drone 80.0 80.0 10 40))
  (define (escape free?)
    (worker-rush-surround-result-intents
     (step-cohesive-worker-rush-surround!
      #:frame frame #:race 'Zerg #:base-x 80.0 #:base-y 80.0 #:l2s (make-hash)
      #:workers (list w) #:workers-by-id (hasheqv 1 w) #:leased-def-worker-tags '()
      #:eff-in-base-enemies (list (unit 2 'probe 82.0 80.0 20))
      #:prepool-open-ang 0.0 #:def-worker-min-hp-now 15 #:eff-pre-combat-wr-leash-r 12.0
      #:worker-within-th-plateau-leash? (lambda (u r) #t)
      #:def-worker-base-eligible? (lambda (u #:allow-low-hp? low?) #t)
      #:zerg-prepool-surround-fight? #t #:prepool-pure-wr-surround-override? #f
      #:prepool-surround-min-batch-n 3 #:pre-combat-worker-rush? #t
      #:early-proxy-cannon-pull? #f #:lone-worker-harass-only? #f
      #:vp-fix-ready? #f #:eff-cam-x 20.0 #:eff-cam-y 20.0 #:free-camera? free?)))
  (check-equal? (escape #f) '())
  (define move (first (escape #t)))
  (check-equal? (mld-intent-spec-unit-tags move) '(1))
  (check-= (mld-intent-spec-target-x move) 72.5 0.01)
  (check-= (mld-intent-spec-target-y move) 80.0 0.01))
