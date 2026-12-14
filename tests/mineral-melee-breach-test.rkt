#lang racket/base

(require rackunit rackunit/text-ui racket/set
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/mineral-line-defense.rkt")

;; Damaged Probe, eleven healthy miners and a second, optional safe mineral line.
(define (breach #:enemy [enemy 'zergling] #:count [count 6] #:distance [distance 0.8]
                #:second? [second? #f] #:visible? [visible? #t] #:illusion? [illusion? #f]
                #:runtime? [runtime? #f] #:hit? [hit? #t] #:leased? [leased? #f] #:frame [now 2688])
  (define bases
    (for/list ([i (in-range (if second? 2 1))])
      (hash 'id (+ 200 i) 'type 'nexus 'x (+ 40.0 (* 28.0 i)) 'y 40.0 'build-progress 1.0)))
  (define workers
    (for/list ([i (in-range 12)])
      (hash 'id (+ 100 i) 'type 'probe 'x 35.0 'y (+ 40.0 (* 0.4 i))
            'hp 20 'max-hp 20 'shield (if (zero? i) 10 20) 'max-shield 20
            'order-ability-id 3666)))
  (define enemies
    (for/list ([i (in-range count)])
      (hash 'id (+ 300 i) 'type enemy 'x (+ 35.0 distance) 'y (+ 40.0 (* 0.75 i))
            'hallucination? illusion? 'hp 35 'max-hp 35)))
  (when runtime? (check-wire workers bases enemies now))
  (define fp (build-frame-perception now workers bases enemies '() #:race 'Protoss))
  (define scratch (make-hasheq))
  (define result
    (step-mineral-line-defense!
     #:frame now #:race 'Protoss #:enemy-race 'Zerg #:base-x 40.0 #:base-y 40.0
     #:perception fp #:l2s scratch #:cold-init-or-rewind? #f #:synth-snapshot-jump? #f
     #:dead-tags (seteqv) #:ally-dmg-frame-ht (if hit? (hasheqv 100 now) (hasheqv))
     #:workers workers #:workers-by-id (frame-perception-ally-by-tag fp)
     #:non-tumor-ally-bldgs bases #:ally-units workers #:enemy-units enemies #:enemy-bldgs '()
     #:step-mps (list (hash 'id 400 'x 34.0 'y 40.0 'minerals 1500))
     #:claimed-builders (seteqv) #:leased-def-set (if leased? (seteqv 100) (seteqv))
     #:proxy-wset-all (seteqv) #:ret-wht (make-hasheqv) #:rel-def-ht (make-hasheqv)
     #:active-scout-wid-now #f #:pending-scout-wid #f #:pre-combat-worker-rush? #f
     #:active-worker-rush-hold? #f #:zerg-prepool-kite-preserve? #f
     #:prepool-pure-wr-surround-override? #f #:zero-econ-last-stand? #f
     #:eff-home-def-sup 2.0 #:active-nuke-pts '() #:map-grids #f
     #:vp-fix-raid? visible? #:eff-cam-x (if visible? 40.0 80.0) #:eff-cam-y 40.0
     #:combat-unit-record? (lambda (u enemy?) (memq (hash-ref u 'type) '(zergling zealot)))))
  result)

(define (moved r)
  (sort (apply append
               (for/list ([i (in-list (mineral-line-defense-result-intents r))]
                          #:when (= 16 (mld-intent-spec-ability-id i)))
                 (mld-intent-spec-unit-tags i))) <))

;; Exercise the actual attention scheduler and emitted action, including the
;; health delta between consecutive observations. No simulated worker deaths.
(define (check-wire workers bases enemies now)
  (define rt (make-live-bot-runtime #:race 'Protoss))
  (define army
    (for/list ([t '(stalker stalker adept)] [i (in-naturals)])
      (hash 'id (+ 500 i) 'type t 'x 42.0 'y (+ 42.0 i)
            'hp 80 'max-hp 80 'shield 80 'max-shield 80)))
  (define minerals
    (for/list ([i (in-range 8)])
      (hash 'id (+ 8000 i) 'type 'mineral-field 'x 34.0 'y (+ 36.5 i)
            'minerals 1500 'mineral-contents 1500)))
  (define healthy (cons (hash-set (car workers) 'shield 20) (cdr workers)))
  (define sent? #f)
  (for ([f (in-range (- now 48) (+ now 20) 4)])
    (define obs
      (hash 'frame f 'race 'Protoss 'enemy-race 'Zerg
            'base-x 40.0 'base-y 40.0 'enemy-x 140.0 'enemy-y 140.0
            'natural-x 68.0 'natural-y 40.0 'minerals 80 'gas 0 'supply-used 18 'supply-cap 23
            'mineral-patches minerals 'ally-buildings bases
            'ally-units (append (if (< f now) healthy workers) army)
            'enemy-units (if (< f now) '() enemies)))
    (define step (hash-ref (step-live-bot-runtime! rt obs) 'fairplay-step-result))
    (for ([cmd (in-list (fairplay-step-result-wire-unit-commands step))]
          #:when (and (= (fairplay-unit-cmd-ability-id cmd) 16)
                      (memv 100 (fairplay-unit-cmd-unit-tags cmd))))
      (check-true (>= f now))
      (check-equal? (fairplay-unit-cmd-unit-tags cmd) '(100))
      (check-true (< (fairplay-unit-cmd-target-x cmd) 35.0))
      (set! sent? #t)))
  (check-true sent? "Injured miner needs an emitted move before the next volley"))

(define suite
  (test-suite
   "Mineral line melee contact"
   (test-case "The full runtime sends the retreat order for the wounded Probe"
     (void (breach #:runtime? #t)))
   (test-case "A single base rotates only the worker being hit, before a death"
     (check-equal? (moved (breach)) '(100))
     (check-equal? (moved (breach #:enemy 'zealot #:count 1)) '(100)))
   (test-case "Open ground escape points away from the pack on either side"
     (for ([d '(0.8 -0.8)])
       (define order (car (mineral-line-defense-result-intents (breach #:distance d))))
       (check-true (< (* d (- (mld-intent-spec-target-x order) 35.0)) 0.0))))
   (test-case "When off camera, request attention without issuing a blind order"
     (define r (breach #:visible? #f))
     (check-equal? (moved r) '())
     (check-true (ormap mld-camera-spec-urgent-crisis? (mineral-line-defense-result-cam-bids r))))
   (test-case "Early contact uses the same evacuation test as a late runby"
     (define late (moved (breach #:second? #t #:frame 8000)))
     (check-equal? (length late) 12)
     (check-equal? (moved (breach #:second? #t)) late)
     (for ([n '(1 3 5)])
       (check-equal? (moved (breach #:second? #t #:count n)) '())))
   (test-case "No breach on a feint, a distant pack, an illusion or a leased fighter"
     (for ([r (in-list (list (breach #:hit? #f) (breach #:distance 6.0)
                             (breach #:illusion? #t) (breach #:leased? #t)
                             (breach #:hit? #f #:second? #t)))])
       (check-equal? (moved r) '())
       (check-equal? (mineral-line-defense-result-cam-bids r) '())))))

(unless (zero? (run-tests suite)) (error 'mineral-melee-breach "failed"))
