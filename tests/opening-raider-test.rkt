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
              #:workers [workers 16] #:fog? [fog? #f] #:static? [static? #f])
  (define race (if (eq? type 'adept) 'Protoss 'Terran))
  (define rt (make-live-bot-runtime #:race race))
  (define hx (if (eq? home 'near) 124.0 39.0))
  (define hy (if (eq? home 'near) 48.0 135.0))
  (define base
    (hash 'race race 'enemy-race 'Zerg
          'base-x hx 'base-y hy 'enemy-x 142.5 'enemy-y 33.5
          'minerals 0 'gas 0 'supply-used (* (if (eq? type 'reaper) 1 2) size) 'supply-cap 24
          'ally-buildings (if home (list (entity 50 (if (eq? race 'Terran) 'command-center 'nexus) hx hy 1500)) '())
          'enemy-buildings (cons (entity 55 'hatchery 142.5 33.5 1500)
                                 (if static? (list (entity 56 'spine-crawler 139.0 34.0 300)) '()))))
  (lambda (frame close? queens)
    (define units
      (for/list ([i (in-range size)])
        (entity (+ 100 i) type (+ (if close? 139.0 135.0) (* 0.1 i))
                (+ (if close? 31.0 38.0) i) 90)))
    (define enemies
      (append (for/list ([i (in-range queens)])
                (entity (+ 600 i) 'queen (+ 140.0 i) 35.0 175))
              (for/list ([i (in-range workers)])
                (hash-set (entity (+ 700 i) 'drone (+ 139.0 (* 0.45 i)) 28.0 40)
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

(for ([home '(far #f)])
  (test-case (format "Approach, target a worker and disengage when reinforcements arrive (home ~a)" home)
    (define step (raid #:home home))
    (define-values (start priority? approach) (step 1940 #f 2))
    (check-eq? start 'commit)
    (check-not-false priority?)
    (check-true (for/or ([cmd (in-list approach)])
                  (and (= 16 (fairplay-unit-cmd-ability-id cmd))
                       (> (fairplay-unit-cmd-target-x cmd) 135.0)
                       (< (fairplay-unit-cmd-target-y cmd) 35.0))))
    ;; Move into the mineral line. Allow the camera to follow the squad.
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
