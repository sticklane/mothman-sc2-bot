#lang racket/base
(require rackunit (only-in racket/math sqr) "../lib/opponent-world-model.rkt"
         "../lib/tactics/squad-registry.rkt" "../lib/tactics/tactics-types.rkt"
         (only-in "../lib/perception/frame-perception.rkt" build-frame-perception))

(define natural '(144.5 . 58.5))
(define third '(117.5 . 60.5))
(define fourth '(102.5 . 33.5))
(define (scout id pt [type 'oracle])
  (hasheq 'id id 'type type 'x (car pt) 'y (cdr pt) 'flying? (eq? type 'oracle) 'energy 200.0))
(define (step model f us #:pads [pads (list natural third fourth)] #:extra [extra '()]
              #:enemies [enemies '()])
  (step-opponent-world-model!
   model
   (hasheq 'frame f 'enemy-race 'Terran 'our-race 'Protoss
           'base-x 26.5 'base-y 130.5 'natural-x 26.5 'natural-y 105.5
           'enemy-x 142.5 'enemy-y 33.5 'enemy-exp-x (car natural) 'enemy-exp-y (cdr natural)
           'enemy-third-x (car third) 'enemy-third-y (cdr third)
           'enemy-fourth-x (car fourth) 'enemy-fourth-y (cdr fourth)
           'expansion-pads pads 'ally-units us 'enemy-units enemies
           'enemy-buildings
           (cons (hasheq 'id 100 'type 'command-center 'x 142.5 'y 33.5 'build-progress 1.0) extra))))

(define urgent opponent-world-summary-urgent-scout-pad)

;; An Oracle and the main army can reveal different sites on the same step.
;; Empty terrain is evidence about that site, not about the whole map.
(test-case "Continue the search at a distinct site after checking the natural"
  (define model (make-opponent-world-model 'Terran))
  (check-equal? (urgent (step model 21000 '())) natural)
  (define cleared (step model 21440 (list (scout 1 natural))))
  (check-false (opponent-world-summary-stopped-expanding? cleared))
  (check-equal? (urgent cleared) third)
  (check-equal? (urgent (step model 21600 '())) third)
  (check-false (urgent (step model 22000 (list (scout 1 third)))))
  (check-equal? (urgent (step model 25100 '())) natural))

(test-case "Simultaneous sightings skip both checked sites, even beside depots"
  (define model (make-opponent-world-model 'Terran))
  (define fifth '(143.5 . 86.5))
  (define pads (list fifth natural fourth third))
  (define s
    (step model 21440 (list (scout 1 natural) (scout 2 third))
          #:pads pads
          #:extra (list (hasheq 'id 101 'type 'supply-depot-lowered
                                'x 138.0 'y 54.0 'build-progress 1.0))))
  (check-equal? (urgent s) fourth))

(test-case "Unverified ground vision does not clear the natural"
  (define model (make-opponent-world-model 'Terran))
  (check-equal? (urgent (step model 21440 (list (scout 1 '(138.5 . 58.5) 'stalker)))) natural))

(test-case "Do not redirect to our side or a known town hall"
  (define model (make-opponent-world-model 'Terran))
  (define s
    (step model 21440 (list (scout 1 natural))
          #:pads (list natural '(142.5 . 33.5) '(36.5 . 80.5) '(65.5 . 135.5))))
  (check-false (urgent s)))


;; The operation controller still remembers the previous map sweep while the
;; opponent model needs fresh evidence. Pass the same sightings to both.
(define (vision scouts)
  (hasheq 'visibility-grid #t
          'visibility-ref
          (lambda (x y)
            (if (for/or ([u (in-list scouts)])
                  (<= (+ (sqr (- x (hash-ref u 'x))) (sqr (- y (hash-ref u 'y)))) 100.0))
                2 1))))

(define (objective enemies)
  (define model (make-opponent-world-model 'Terran))
  (define reg (make-squad-registry))
  (define oracle
    (hash-set* (scout 1 natural) 'hp 160.0 'max-hp 160.0 'shield 60.0 'max-shield 60.0 'tag 1))
  (define home (hasheq 'id 2 'type 'nexus 'x 26.5 'y 130.5 'hp 1000.0 'build-progress 1.0))
  (define intent (make-default-macro-tactical-intent
                  #:primary-objective-xy '(142.5 . 33.5)
                  #:defend-bases-xy '((26.5 . 130.5))))
  (hash-set! (squad-registry-tag-owner reg) 1 'harass-prong-a)
  (hash-set! (squad-registry-tag-assigned-frame reg) 1 18000)
  ;; Allied units saw the expansion sites more than a minute ago.
  (define patrol (list oracle (scout 3 third) (scout 4 fourth)))
  (step model 19900 patrol)
  (define earlier
    (build-frame-perception 19900 patrol (list home) '() '() #:race 'Protoss
                            #:map-grids (vision patrol)))
  (step-squad-registry! reg earlier model intent)
  (define intel (step model 21440 (list oracle) #:enemies enemies))
  (define fp
    (build-frame-perception 21440 (list oracle) (list home) enemies '() #:race 'Protoss
                            #:map-grids (vision (list oracle))))
  (step-squad-registry! reg fp model intent)
  (check-equal? (urgent intel) third)
  (check-equal? (squad-registry-owner-of reg 1) 'harass-prong-a)
  (define sq (hash-ref (squad-registry-squads reg) 'harass-prong-a))
  (cons (squad-record-state sq) (cons (squad-record-objective-x sq) (squad-record-objective-y sq))))

(define (enemy tag type x y)
  (hasheq 'id tag 'tag tag 'type type 'x x 'y y 'hp 45.0 'max-hp 45.0 'build-progress 1.0))

(test-case "A lone Oracle leaves a verified empty natural to check the third"
  (check-equal? (objective '()) (cons 'commit third)))

(test-case "Returning workers take priority over scouting"
  (check-equal? (objective (list (enemy 20 'scv 142.0 60.0))) '(commit 142.0 . 60.0)))

(test-case "Incoming anti-air interrupts the search"
  (define guards (for/list ([i (in-range 6)]) (enemy (+ 20 i) 'marine (+ 142.0 i) 60.0)))
  (check-equal? (car (objective guards)) 'retreat))

(test-case "Discovery at a nonstandard second base ends the search at that site"
  (define model (make-opponent-world-model 'Terran))
  (define pads (list natural third fourth '(143.5 . 86.5) '(91.5 . 57.5)))
  (check-equal? (urgent (step model 21440 (list (scout 1 natural)) #:pads pads)) third)
  (define found (hasheq 'id 111 'type 'command-center 'x (car third) 'y (cdr third)
                        'build-progress 1.0))
  (define intel (step model 21600 (list (scout 1 third)) #:pads pads #:extra (list found)))
  (check-equal? (urgent intel) fourth))
