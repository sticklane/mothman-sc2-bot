#lang racket/base
(require rackunit
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/tactics/tactics-engine.rkt")

;; The first target and Hatchery match the replay at loop 4417.
;; Other unit locations and mirrored approaches are controlled inputs.
(define (fight race side dz #:guard? [guard? #f] #:far? [far? #f])
  (define-values (melee hall worker guard)
    (case race
      [(Zerg) (values 'zergling 'hatchery 'drone 'queen)]
      [(Protoss) (values 'zealot 'nexus 'probe 'stalker)]))
  (define (unit tag sym dx dy [z 11.98])
    (hasheq 'id tag 'tag tag 'type sym 'unit-type sym
            'x (+ 37.5 (* side dx)) 'y (+ 145.5 dy) 'z z
            'hp 60.0 'max-hp 60.0 'shield 0.0 'energy 0.0
            'weapon-cooldown 0.0 'build-progress 1.0))
  (define squad
    (append (for/list ([i (in-range 10)])
              (unit (+ i 101) melee 2.0 (- (* i 0.35) 1.5)))
            (for/list ([i (in-range 6)])
              (unit (+ i 201) worker -4.0 (- (* i 0.4) 1.0)))
            (if guard? (list (unit 301 guard 3.0 0.0)) '())))
  (define enemies
    (for/list ([i (in-range 3)])
      (unit (+ i 401) 'reaper (if far? 16.0 6.4) (+ -0.1 i) (+ 11.98 dz))))
  (define fp (build-frame-perception 4416 squad (list (unit 1 hall 0.0 0.0)) enemies '() #:race race))
  (define budget
    (make-default-fairplay-tactical-budget
     #:frame 4416 #:cam-x (+ 37.5 (* side 6.0)) #:cam-y 145.5 #:camera-fixated? #t
     #:focused-squad-id 'home-defense #:max-onscreen-batches 4 #:max-offscreen-batches 0))
  (define result (step-tactics-engine! (make-tactics-engine-state) fp #f #f budget #f))
  (define orders
    (for/list ([b (in-list (tactics-step-result-command-batches result))]
               #:when (ormap (lambda (t) (<= 101 t 110)) (tactical-command-batch-unit-tags b)))
      (tactical-command-batch-kind b)))
  (define home
    (for/first ([view (in-list (tactics-step-result-squad-views result))]
                #:when (eq? 'home-defense (squad-view-id view)))
      view))
  (list (and home (squad-view-state home)) orders))

(for* ([race '(Zerg Protoss)] [side '(-1 1)] [guard? '(#t #f)])
  (define setup (format "~a side ~a ranged support ~a" race side guard?))
  (define (run dz #:far? [far? #f])
    (fight race side dz #:guard? guard? #:far? far?))
  (for ([dz '(0.0 0.5 0.54)])
    (test-case (format "Defend a plateau breach at +~a, ~a" dz setup)
      (check-equal? (run dz) '(commit (batch-attack-unit)))))
  (for ([dz '(-1.5 2.5 0.9 -0.5)])
    (test-case (format "Avoid a different elevation at ~a, ~a" dz setup)
      (check-equal? (run dz) '(stage (batch-move)))))
  (test-case (format "Hold the base when Reapers are outside, ~a" setup)
    (check-equal? (run 0.5 #:far? #t) '(stage (batch-move)))))
