#lang racket/base
(require racket/list rackunit
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/fairplay/human-attention-controller.rkt")

;; A subset of the rounded tracker locations from a PvZ breach at loop 5520.
;; Energy, shields and order history are synthetic.
(define (unit tag type x y hp)
  (hash 'id tag 'tag tag 'type type 'x (exact->inexact x) 'y (exact->inexact y)
        'hp hp 'max-hp hp 'build-progress 1.0 'buffs '()))
(define (defense mode #:cam [cam 97.0] #:flood? [flood? #f] #:clear? [clear? #f])
  (define rt (make-live-bot-runtime #:race 'Protoss))
  (define buildings
    (append (list (unit 1 'nexus 123 24 1000) (unit 2 'stargate 114 32 600))
            (if (memq mode '(scout remote)) '() (list (unit 3 'nexus 96 25 1000)))))
  (define obs
    (hash 'race 'Protoss 'enemy-race 'Zerg 'minerals 0 'gas 0
          'supply-used 25 'supply-cap 50 'mineral-harvesters 0
          'base-x 123.0 'base-y 24.0 'natural-x 96.0 'natural-y 25.0
          'enemy-x 32.0 'enemy-y 139.0 'ally-buildings buildings
          'expansion-pads '((123.0 . 24.0) (96.0 . 25.0))))
  (define escort (list (unit 220 'zealot 94 34 100) (unit 259 'zealot 93 33 100)
                       (unit 279 'adept 90 31 70)))
  (define wave
    (append (for/list ([xy '((93 34) (92 34) (93 37) (93 36) (90 32) (93 33) (92 36))]
                       [i (in-naturals 400)])
              (unit i 'zergling (car xy) (cadr xy) 35))
            (if flood?
                (for/list ([xy '((93 36) (92 35) (92 36) (90 31) (93 35) (93 36) (93 35) (91 34) (91 35))]
                           [i (in-naturals 407)])
                  (unit i 'zergling (car xy) (cadr xy) 35))
                '())
            (case mode
              [(aa) (for/list ([i (in-range 4)]) (unit (+ 500 i) 'hydralisk 97 (+ 31 i) 90))]
              [(hidden) (list (hash-set* (unit 501 'lurker-mp-burrowed 94 31 200) 'is-burrowed #t 'cloak 1))]
              [(remote) (list (unit 502 'zergling 123 25 35))]
              [else '()])))
  (define ground-moved? #f)
  (define (step t units enemies)
    (define result
      (step-live-bot-runtime! rt (hash-set* obs 'frame t 'ally-units units 'enemy-units enemies)))
    (define wire (fairplay-step-result-wire-unit-commands (hash-ref result 'fairplay-step-result)))
    (for ([cmd (in-list wire)] #:when (and (>= t 5520) (= (fairplay-unit-cmd-ability-id cmd) 16)
                                          (member 259 (fairplay-unit-cmd-unit-tags cmd))))
      (set! ground-moved? #t))
    (for/list ([cmd (in-list wire)]
               #:when (member 245 (fairplay-unit-cmd-unit-tags cmd)))
      (list t (fairplay-unit-cmd-ability-id cmd)
            (fairplay-unit-cmd-target-x cmd) (fairplay-unit-cmd-target-y cmd)
            (fairplay-unit-cmd-target-unit-tag cmd))))
  (step 5500 escort '())
  (reset-human-attention-controller! (rt-attention-controller rt) #:initial-cam-x cam #:initial-cam-y 32.0)
  (define active? (eq? mode 'active))
  (define energy (case mode [(hidden) 90.0] [(low) 28.0] [else 56.0]))
  (define issued
    (append*
     (for/list ([t (in-range 5520 5564 4)])
      (define x (if (eq? mode 'approach) 102 100))
      (define oracle
        (hash-set* (unit 245 'oracle x 32 100)
                   'shield 60.0 'max-shield 60.0 'flying? #t
                   'energy energy
                   'buffs (if active? '(99) '())))
      (define cmds (step t (cons oracle escort)
                         (if (and clear? (>= t 5544)) (drop-right wave 4) wave)))
      ;; Model energy spent on Revelation and a successful beam toggle.
      (when (assoc 2146 (map cdr cmds)) (set! energy (- energy 25.0)))
      (when (assoc 2375 (map cdr cmds)) (set! active? #t))
      cmds)))
  (when flood? (check-true ground-moved?))
  issued)

(for ([mode '(home approach active)])
  (test-case (format "Defend the mineral line with Pulsar Beam (~a)" mode)
    (define orders (defense mode))
    (define ids (map cadr orders))
    (check-equal? (car ids) (if (eq? mode 'active) 23 2375))
    (check-equal? (count (lambda (id) (= 2375 id)) ids) (if (eq? mode 'active) 0 1))
    (check-false (ormap (lambda (id) (memv id '(2146 16 2376))) ids))
    (check-true (for/or ([cmd (in-list orders)])
                  (and (= (cadr cmd) 23) (<= 400 (last cmd) 406))))))

(for ([mode '(scout remote low)])
  (test-case (format "Keep ordinary Revelation priority (~a)" mode)
    (define orders (defense mode))
    (check-equal? (cadar orders) 2146)
    (check-equal? (cadadr orders) 16)))

(test-case "Reveal the hidden Lurker first, then help against the wave"
  (define orders (defense 'hidden))
  (check-equal? (cdar orders) '(2146 94.0 31.0 0))
  (check-equal? (cadadr orders) 2375))

(test-case "Disengage from lethal anti-air despite the breach"
  (define orders (defense 'aa))
  (check-equal? (cadar orders) 16)
  (check-true (> (caddar orders) 100.0))
  (check-false (member 2375 (map cadr orders))))

;; Four Hydralisks at x=97 cover the retreat of the two Zealots and
;; Adept. The Oracle at x=100 must not reverse into their firing arcs.
(for ([cam '(97.0 92.0 89.0 88.0 84.0 123.0)])
  (test-case (format "Preserve the air escape through ground retreat at camera x=~a" cam)
    (define orders (defense 'aa #:cam cam #:flood? #t))
    (check-not-equal? orders '())
    (for ([cmd (in-list orders)])
      (check-equal? (cadr cmd) 16)
      (check-true (> (caddr cmd) 100.0) (format "~a" cmd)))))

(test-case "Rejoin the defense once the Hydralisks leave"
  (define orders (defense 'aa #:flood? #t #:clear? #t))
  (check-true (for/or ([cmd (in-list orders)])
                (and (>= (car cmd) 5544) (= (cadr cmd) 2375)))))

;; The script lane uses the process exit status to detect failures.
(module+ main
  (require rackunit/log)
  (void (test-log #:display? #t #:exit? #t)))
