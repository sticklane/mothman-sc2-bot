#lang racket/base

(require rackunit racket/list
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/combat-sim.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/tactics/order-ledger.rkt"
         "../lib/tactics/tactics-engine.rkt")

(define (group kind n base x [charges #f])
  (define profile (lookup-sim-unit-profile kind))
  (define hp (sim-unit-profile-max-hp profile))
  (define shield (sim-unit-profile-max-shield profile))
  (for/list ([i (in-range n)])
    (define u
      (hasheq 'id (+ base i) 'type kind 'hp hp 'max-hp hp 'shield shield 'max-shield shield
              'x x 'y (+ 85.0 (* 0.75 i)) 'z 8.0
              'flying? (sim-unit-profile-flying? profile) 'build-progress 1.0))
    (if charges (hash-set u 'energy (list-ref charges i)) u)))

(define (trade allies enemies)
  (sim-verdict-trade-ratio (simulate-squad-engagement allies enemies)))

(define hydras (group 'hydralisk 14 10 74.0))
(define fleet (append (group 'carrier 3 40 85.0) (group 'tempest 2 50 86.0)))
(define (with-casters sym charges)
  (append hydras (group sym (length charges) 100 72.0 charges)))

(define (trial)
  (define engine (make-tactics-engine-state))
  (define intent (make-default-macro-tactical-intent #:primary-objective-xy '(85.0 . 86.0)))
  (define ledger (make-order-ledger))
  (lambda (frame allies enemies)
    (define fp (build-frame-perception frame allies '() enemies '()
                                       #:race 'Zerg #:supply-used 34 #:supply-cap 60))
    (define budget (make-default-fairplay-tactical-budget
                    #:frame frame #:cam-x 80.0 #:cam-y 86.0 #:focused-squad-id 'main-army))
    (define result (step-tactics-engine! engine fp #f intent budget ledger))
    (for/first ([view (in-list (tactics-step-result-squad-views result))]
                #:when (eq? (squad-view-id view) 'main-army))
      (sim-verdict-trade-ratio (squad-view-verdict view)))))

(module+ test
  (test-case "A single charged caster cannot fund the whole squad"
    (for ([sym '(infestor high-templar ghost raven sentry)])
      (define (score charges) (trade (with-casters sym charges) fleet))
      (define empty (score '(0 0 0)))
      (check-equal? empty (trade (append hydras (group sym 3 100 72.0)) fleet))
      (check-equal? empty (score '(74.9 74.9 74.9)))
      (check-true (< empty (score '(75 0 0))))
      (check-equal? (score '(75 0 0)) (score '(0 150 0)))
      (unless (eq? sym 'sentry)
        (check-true (< (score '(75 0 0)) (score '(75 75 0)))))))

  (test-case "Each Queen pays for each Transfusion"
    (define (score charges) (trade (with-casters 'queen charges) fleet))
    (check-equal? (score '(0 0 0)) (score '(49 49 49)))
    (check-equal? (score '(50 50 0)) (score '(0 100 0)))
    (check-true (< (score '(0 0 0)) (score '(50 0 0)) (score '(100 0 0)))))

  (test-case "A Viper can fund both Bomb and Abduct only with both costs covered"
    (define (score charges) (trade (with-casters 'viper charges) fleet))
    (check-equal? (score '(45 45 45)) (score '(0 0 0)))
    (check-equal? (score '(75 75 0)) (score '(124 124 0)))
    (check-equal? (score '(125 0 0)) (score '(199 0 0)))
    (check-equal? (score '(200 0 0)) (score '(125 75 0)))
    (check-true (> (score '(200 0 0)) (score '(199 0 0))))
    (define tanks (group 'siege-tank-sieged 4 60 85.0))
    (check-equal? (trade (with-casters 'viper '(125 0 0)) tanks)
                  (trade (with-casters 'viper '(75 0 0)) tanks)))

  (test-case "Three successive Fungal casts consume the forecast one caster at a time"
    ;; Drill 70 recorded three Fungal commands. Hold the armies fixed to
    ;; isolate future spell availability from any damage already dealt.
    (define step (trial))
    (define (estimate frame charges)
      (step frame (with-casters 'infestor charges) fleet))
    (define full (estimate 128 '(120 120 120)))
    (define two (estimate 132 '(45 120 120)))
    (define one (estimate 136 '(45 45 120)))
    (define spent (estimate 152 '(45 45 45)))
    (check-true (> full two one spent))
    (define (plan charges)
      (sim-verdict-recommended-action
       (simulate-squad-engagement (with-casters 'infestor charges) fleet)))
    (check-equal? (plan '(120 120 120)) 'commit)
    (check-equal? (plan '(45 45 45)) 'retreat))

  (test-case "Stationary forces refresh the actual squad verdict on spend and recovery"
    ;; Recreate the Hydralisk and Infestor group against the Carrier drill.
    ;; Positions stay fixed. Only energy changes inside the memo window.
    (for ([ours? '(#t #f)])
      (define step (trial))
      (define (score frame charges)
        (define swarm (with-casters 'infestor charges))
        (if ours? (step frame swarm fleet) (step frame fleet swarm)))
      (define ready (score 100 '(120 120 120)))
      (define partial (score 104 '(45 120 45)))
      (define spent (score 108 '(45 45 45)))
      (check-true (if ours? (> ready partial spent) (< ready partial spent)))
      (check-equal? (score 112 '(120 120 120)) ready)))

  (test-case "A supporting detector outside the main squad also invalidates its verdict"
    (define step (trial))
    (define (score frame energy)
      (step frame (with-casters 'raven (list energy 0 0)) fleet))
    (define before (score 100 74))
    (check-true (> (score 104 75) before))
    (check-equal? (score 108 0) before)))

(module+ test
  (test-case "Parasitic Bomb cannot spill onto the more valuable Marine group"
    (for ([ours? '(#t #f)])
      (define (score fighters charges)
        (define air (with-casters 'viper charges))
        (define mixed (append (group 'marine 18 200 86.0)
                              (group 'viking-fighter fighters 300 84.0)))
        (if ours? (trade air mixed) (trade mixed air)))
      (define none '(0 0 0))
      (define one '(125 0 0))
      (define two '(125 125 0))
      (define three '(125 125 125))
      (check-equal? (score 0 none) (score 0 three))
      (for ([n '(1 2)])
        (check-true ((if ours? > <) (score n one) (score n none)))
        (check-equal? (score n one) (score n three)))
      (check-true ((if ours? > <) (score 4 two) (score 4 one)))
      (check-equal? (score 4 two) (score 4 three)))))
