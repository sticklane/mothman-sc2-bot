#lang racket/base
(require rackunit
         "../lib/bot-runtime.rkt" "../lib/fairplay/fairplay-types.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/opponent-world-model.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/tactics/squad-registry.rkt")
(define (entity tag sym x y [air? #f])
  (hash 'id tag 'type sym 'x x 'y y 'hp 100 'max-hp 100 'flying? air? 'build-progress 1.0))

;; Reproduce a mixed army closing out a game after the last enemy base fell.
(define ground
  (for/list ([i (in-range 12)])
    (entity (+ i 100) 'stalker 82.0 (+ 165.0 i))))
(define wings
  (for/list ([sym '(carrier carrier carrier carrier carrier carrier tempest tempest tempest void-ray void-ray)]
             [i (in-naturals)])
    (entity (+ i 200) sym 74.0 (+ 165.0 i) #t)))

(define goal (cons 66.0 136.0))
(define buildings (list (entity 50 'nexus 175.0 76.0)))
(define intent
  (make-default-macro-tactical-intent
   #:posture 'counter-timing #:harass-enabled? #t
   #:defend-bases-xy '((175.0 . 76.0))
   #:primary-objective-xy goal))

(define (scenario race structures #:initial [initial race] #:pure-air? [pure-air? #f])
  (define reg (make-squad-registry))
  (define owm (make-opponent-world-model initial))
  (define army
    (append wings
            (if pure-air?
                (for/list ([i (in-range 4)])
                  (entity (+ 300 i) 'carrier 78.0 (+ 165.0 i) #t))
                ground)))
  (for/fold ([old-corner #f] [old-targets '()]) ([f '(32616 33000 33200 33300)])
    (define known? (or (eq? initial race) (= f 33300)))
    (define seen (if known? structures '()))
    (define fp (build-frame-perception f army buildings '() seen
                                       #:supply-used 188 #:supply-cap 200 #:race 'Protoss))
    (step-opponent-world-model! owm
      (hash 'frame f 'ally-units army 'ally-buildings buildings
            'enemy-buildings seen 'enemy-race (if known? race initial)))
    (define-values (_views _n _b) (step-squad-registry! reg fp owm intent))
    (define corner (hash-ref (squad-registry-visited-sweep-pads reg) 'active-hunter-air-corner #f))
    (when (and (not known?) (= f 33200)) (check-pred pair? corner))
    (define targets
      (for/list ([u (in-list army)] #:when (hash-ref u 'flying?))
        (define owner (squad-registry-owner-of reg (hash-ref u 'id)))
        (define sq (hash-ref (squad-registry-squads reg) owner))
        (cons (squad-record-objective-x sq) (squad-record-objective-y sq))))
    (values corner targets)))

(for ([race '(Zerg Protoss)] [type '(spine-crawler pylon)])
  (define last-building (list (entity 800 type (car goal) (cdr goal))))
  (for ([pure? '(#t #f)])
    (test-case (format "~a vs ~a finishes the visible structure" (if pure? "Fleet" "Mixed army") race)
      (define-values (corner targets) (scenario race last-building #:pure-air? pure?))
      (check-false corner)
      (for ([target (in-list targets)]) (check-equal? target goal))))
  (test-case (format "No lifted building search in fog against ~a" race)
    (define-values (corner _targets) (scenario race '()))
    (check-false corner))
  (test-case (format "Learning the opponent is ~a cancels an existing search" race)
    (define-values (corner targets) (scenario race last-building #:initial 'Unknown))
    (check-false corner)
    (for ([target (in-list targets)]) (check-equal? target goal))))

(for ([race '(Unknown Terran)])
  (test-case (format "Retain the search against ~a" race)
    (define-values (corner targets) (scenario race '()))
    (check-pred pair? corner)
    (for ([target (in-list targets)]) (check-equal? target corner))))

(test-case "A visible lifted building overrides an incorrect race estimate"
  (define xy (cons 81.0 155.0))
  (define-values (corner targets)
    (scenario 'Zerg (list (entity 801 'barracks-flying (car xy) (cdr xy) #t))))
  (check-equal? corner xy)
  (for ([target (in-list targets)]) (check-equal? target xy)))

(test-case "The carrier's final attack order goes to the remaining ground structures"
  (define rt (make-live-bot-runtime #:race 'Protoss))
  (define obs
    (hash 'race 'Protoss 'enemy-race 'Zerg 'mineral-harvesters 60
          'base-x 175.0 'base-y 76.0 'enemy-x 66.0 'enemy-y 136.0
          'natural-x 145.0 'natural-y 76.0
          'minerals 80 'gas 0 'supply-used 188 'supply-cap 200
          'ally-buildings buildings 'ally-units (append ground wings)
          'enemy-units '()
          'enemy-buildings (list (entity 800 'spine-crawler 66.0 136.0)
                                 (entity 801 'spore-crawler 67.0 137.0)
                                 (entity 802 'extractor 69.0 138.0))))
  ;; The first death event activates the opponent model in this late-game fixture.
  (define last-attack #f)
  (for ([f (in-range 32616 33590 12)])
    (define frame (hash-set* obs 'frame f 'dead-unit-tags (if (= f 32616) '(799) '())))
    (define step (hash-ref (step-live-bot-runtime! rt frame) 'fairplay-step-result))
    (for ([cmd (in-list (fairplay-step-result-wire-unit-commands step))]
          #:when (and (= 23 (fairplay-unit-cmd-ability-id cmd))
                      (memv 200 (fairplay-unit-cmd-unit-tags cmd))))
      (set! last-attack cmd)))
  (check-not-false last-attack)
  (check-= (fairplay-unit-cmd-target-x last-attack) (car goal) 4.0)
  (check-= (fairplay-unit-cmd-target-y last-attack) (cdr goal) 4.0))
