#lang racket/base

(require rackunit
         "../lib/bot-runtime.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/sc2-placement.rkt"
         (prefix-in fp2: "../lib/fairplay/human-attention-controller.rkt"))

;; In replay 5208591 we attacked a Viking near the third at 983.6 seconds. At
;; 1021.3 the Orbital targeted that pad through fog. The alternate mineral
;; line and the exact unit counts here are synthetic.
(define (hall id kind x y [flying? #f])
  (hasheq 'id id 'type kind 'x x 'y y 'flying? flying? 'is-flying flying?
          'hp 1500.0 'max-hp 1500.0 'build-progress 1.0 'order-count 0 'order-ability-id 0))

(define near '(120.5 . 59.5))
(define far '(142.5 . 85.5))

(define (obs f seen? flying?)
  (define ths
    (list (hall 223 (if flying? 'orbital-command-flying 'orbital-command) 141.5 38.5 flying?)
          (hall 308 'orbital-command 117.5 28.5)
          (hall 552 'planetary-fortress 86.5 27.5)))
  (define patches
    (for/list ([xy (in-list (list near far '(141.5 . 38.5) '(117.5 . 28.5) '(86.5 . 27.5)))] [tag (in-naturals 900)])
      (hasheq 'id tag 'x (car xy) 'y (+ 6.5 (cdr xy)) 'mineral-contents 1200)))
  (hasheq 'frame f 'engine-mode 'v2 'race 'Terran 'enemy-race 'Terran
          'map-width 180 'map-height 180 'minerals 0 'gas 0 'supply-used 0 'supply-cap 45
          'base-x 141.5 'base-y 38.5 'natural-x 117.5 'natural-y 28.5
          'third-x 120.5 'third-y 59.5 'enemy-x 38.5 'enemy-y 141.5
          'expansion-pads (list near far) 'mineral-patches patches 'ally-buildings ths
          'ally-units '() 'enemy-buildings '()
          'enemy-units (if seen? (list (hasheq 'id 296 'type 'viking-assault 'x 113.2 'y 51.6 'hp 135.0)) '())))

(define (relocation seen? f #:flying? [flying? #t])
  (define rt (make-live-bot-runtime #:race 'Terran))
  (void (step-live-bot-runtime! rt (obs 22032 seen? #f)))
  (for/or ([frame (in-range f (+ f 64) 4)])
    (define raw (obs frame #f flying?))
    ;; Grounded scenario has just one mineral line left, at the contested pad.
    (define input (if flying? raw (hash-update raw 'mineral-patches (lambda (ps) (list (car ps))))))
    (define result (step-live-bot-runtime! rt input))
    (define fp-r (hash-ref result 'fairplay-step-result))
    (for/or ([c (in-list (fp2:fairplay-step-result-wire-unit-commands fp-r))]
             #:when (= (fp2:fairplay-unit-cmd-ability-id c) (if flying? 3678 3679)))
      (if flying?
          (cons (fp2:fairplay-unit-cmd-target-x c) (fp2:fairplay-unit-cmd-target-y c))
          'lift))))

(test-case "A depleted Orbital waits when the only destination is contested"
  (check-false (relocation #t 22876 #:flying? #f))
  (check-equal? (relocation #f 22876 #:flying? #f) 'lift))

(test-case "Flying Orbital avoids recent combat and releases the pad after two minutes"
  (check-equal? (relocation #t 22876) far)
  (check-equal? (relocation #f 22876) near "Independent games on this map share no sightings")
  (check-equal? (relocation #t 24900) near))

(test-case "A normal expansion and an Orbital use the same local evidence"
  (define history (make-hash))
  (define (observe! frame enemies #:reset? [reset? #f])
    (define fp (build-frame-perception frame '() '() enemies '()))
    (update-expansion-sightings! history fp '((120 . 59) (142 . 85)) frame #:reset? reset?))
  (define (pick frame)
    (define-values (x y)
      (select-uncamped-expansion-pad
       (list (hash 'x 120.0 'y 59.0 'remaining-resources 16000)
             (hash 'x 142.0 'y 85.0 'remaining-resources 1000))
       #:base-x 141.5 #:base-y 38.5 #:nat-x 117.5 #:nat-y 28.5
       #:third-x 120.0 #:third-y 59.0 #:enemy-x 38.5 #:enemy-y 141.5
       #:frame frame #:live-obs? #t #:pad-sightings history))
    (cons x y))
  (define threat (hasheq 'id 296 'type 'marine 'x 113.2 'y 51.6 'hp 45.0))
  (observe! 22032 (list (hash-set threat 'type 'scv) (hash-set threat 'is-hallucination #t)))
  (check-equal? (pick 22033) '(120.0 . 59.0))
  (observe! 22036 (list threat))
  (observe! 22876 '())
  (check-equal? (pick 22876) '(142.0 . 85.0))
  (check-true (expansion-pad-threatened? history '() 24724 120.0 59.0))
  (check-false (expansion-pad-threatened? history '() 24725 120.0 59.0))
  (check-equal? (pick 24725) '(120.0 . 59.0))
  (observe! 22032 '() #:reset? #t)
  (check-equal? (pick 22876) '(120.0 . 59.0))
  (define fogged (list (hash-set* threat 'type 'siege-tank-sieged 'last-seen-frame 22036)))
  (check-true (expansion-pad-threatened? history fogged 22876 120.0 59.0))
  (check-false (expansion-pad-threatened? history fogged 24725 120.0 59.0)))

;; In 5211044 and 5207731, ground attackers killed evacuated Terran halls.
;; Test a live home behind the attackers and two possible destinations.
(define (rescue #:attacker [type 'roach] #:hall [kind 'orbital-command]
                #:workers [workers 0] #:orders [orders 0] #:safe? [safe? #t]
                #:damage? [damage? #t] #:other? [other? #t] #:aa? [aa? #f]
                #:divert? [divert? #f] #:ongoing? [ongoing? #t])
  (define rt (make-live-bot-runtime #:race 'Terran))
  (define (step frame hp flying?)
    (define under-fire
      (hash-set* (hall 308 (if flying? 'orbital-command-flying kind) 117.5 28.5 flying?)
                 'assigned-harvesters workers 'hp hp 'order-count orders))
    (define raw (obs frame #f #f))
    (define input
      (hash-set* raw
                 'ally-buildings (if other? (list (car (hash-ref raw 'ally-buildings)) under-fire)
                                     (list under-fire))
                 'enemy-units
                 (append (if ongoing? (list (hasheq 'id 701 'type type 'x 112.0 'y 28.5 'hp 100.0)) '())
                         (cond
                           [(and flying? (eq? divert? 'route))
                            ;; Beyond 18 tiles from both ends but near the flight path.
                            (list (hasheq 'id 703 'type 'hydralisk 'x 106.0 'y 43.7 'hp 90.0))]
                           [(and flying? divert?)
                            (list (hasheq 'id 703 'type 'hydralisk 'x 108.5 'y 65.5 'hp 90.0))]
                           [else '()])
                         (if aa? (list (hasheq 'id 702 'type 'hydralisk 'x 118.5 'y 46.5 'hp 90.0)) '()))
                 'expansion-pads (list near far)
                 'mineral-patches (if safe? (hash-ref raw 'mineral-patches) (cddr (hash-ref raw 'mineral-patches)))))
    (define res (step-live-bot-runtime! rt input))
    (for/list ([cmd (in-list (fp2:fairplay-step-result-wire-unit-commands
                              (hash-ref res 'fairplay-step-result)))]
               #:when (and (member 308 (fp2:fairplay-unit-cmd-unit-tags cmd))
                           (memv (fp2:fairplay-unit-cmd-ability-id cmd) '(3679 3678))))
      (list (fp2:fairplay-unit-cmd-ability-id cmd)
            (fp2:fairplay-unit-cmd-target-x cmd) (fp2:fairplay-unit-cmd-target-y cmd))))
  (void (step 8000 (if damage? 1150.0 900.0) #f))
  (define lift
    (for/or ([f (in-range 8004 8072 4)])
      (for/or ([cmd (in-list (step f 900.0 #f))]) (= 3679 (car cmd)))))
  (and lift
       (or (for/or ([f (in-range 8072 8240 4)])
             (define cmds (step f 900.0 #t))
             (and (pair? cmds) (car cmds)))
           'lift-only)))

(test-case "An evacuated hall lifts under fire, keeps its pad and diverts from a new threat"
  (check-equal? (rescue) (list 3678 (car near) (cdr near)))
  (check-equal? (rescue #:hall 'command-center) (list 3678 (car near) (cdr near)))
  (check-equal? (rescue #:divert? 'route) (list 3678 (car far) (cdr far)))
  (check-equal? (rescue #:divert? #t) (list 3678 (car far) (cdr far))))

(test-case "An evacuation requires an idle hall, real danger and a safe route"
  (check-false (rescue #:attacker 'hydralisk))
  (check-false (rescue #:aa? #t))
  (check-false (rescue #:workers 7))
  (check-false (rescue #:orders 1))
  (check-false (rescue #:safe? #f))
  (check-false (rescue #:other? #f))
  (check-false (rescue #:damage? #f))
  (check-false (rescue #:ongoing? #f))
  (check-false (rescue #:hall 'planetary-fortress)))

(define (landing-diversion blocked?)
  (define rt (make-live-bot-runtime #:race 'Terran))
  (define (step frame distance busy?)
    (define raw (obs frame #f #t))
    (define th (car (hash-ref raw 'ally-buildings)))
    (define airborne
      (hash-set* th 'x (+ (car near) distance) 'y (cdr near)
                 'order-count (if busy? 1 0) 'order-ability-id (if busy? 1524 0)
                 'order-target-x (car near) 'order-target-y (cdr near)))
    (define res (step-live-bot-runtime! rt
                 (hash-update raw 'ally-buildings (lambda (bs) (cons airborne (cdr bs))))))
    (for/or ([cmd (in-list (fp2:fairplay-step-result-wire-unit-commands
                            (hash-ref res 'fairplay-step-result)))]
             #:when (and (member 223 (fp2:fairplay-unit-cmd-unit-tags cmd))
                         (= 3678 (fp2:fairplay-unit-cmd-ability-id cmd))))
      (cons (fp2:fairplay-unit-cmd-target-x cmd) (fp2:fairplay-unit-cmd-target-y cmd))))
  (define issued
    (for/or ([f (in-range 22032 22160 4)])
      (define point (step f 16.0 #f))
      (and point (begin (check-equal? point near) f))))
  (for/or ([dt (in-range 4 (if blocked? 540 336) 4)])
    (define distance (max (if blocked? 7.0 0.0) (- 16.0 (* dt 0.05))))
    (define point (step (+ issued dt) distance #t))
    (when point (check-true (> dt 300) "The hall must stop making progress before diversion"))
    point))

(test-case "An issued landing keeps its pad during travel and changes it after a true stall"
  (check-false (landing-diversion #f))
  (check-equal? (landing-diversion #t) far))

;; In 5214233 a bunker at the main kept the camera away from an evacuated
;; Orbital. Keep both attacks live and watch the actual camera and selection.
(define (contested-rescue anti-air?)
  (define rt (make-live-bot-runtime #:race 'Terran))
  (define (step frame)
    (define raw (obs frame #f #f))
    (define base (car (hash-ref raw 'ally-buildings)))
    (define orbital
      (hash-set* (cadr (hash-ref raw 'ally-buildings))
                 'assigned-harvesters 0 'hp (if (< frame 8064) 1150.0 900.0)))
    (define bunker
      (hash-set* (hall 401 'bunker 139.5 38.5) 'hp 400.0 'max-hp 400.0))
    (define input
      (hash-set* raw
                 'ally-buildings (list base orbital bunker)
                 'ally-units
                 (for/list ([i (in-range 4)])
                   (hasheq 'id (+ 501 i) 'type 'scv 'x (+ 138.5 i) 'y 40.5 'hp 45.0))
                 'enemy-units
                 (list (hasheq 'id 601 'type 'reaper 'x 137.0 'y 35.0 'hp 60.0)
                       (hasheq 'id 602 'type 'reaper 'x 114.5 'y 28.5 'hp 60.0)
                       ;; A Marine is already in the exclusion perimeter or
                       ;; enters it 32 loops after the first hit.
                       (hasheq 'id 603 'type 'marine 'hp 45.0 'y 28.5
                               'x (if anti-air? 100.0
                                      (min 111.0 (+ 95.5 (* 0.125 (- frame 8064)))))))))
    (hash-ref (step-live-bot-runtime! rt input) 'fairplay-step-result))
  (for/or ([f (in-range 8000 8176 4)])
    (define result (step f))
    (define fb (fp2:fairplay-step-result-feedback result))
    (for/or ([cmd (in-list (fp2:fairplay-step-result-wire-unit-commands result))]
             #:when (= (fp2:fairplay-unit-cmd-ability-id cmd) 3679))
      (list (fp2:fairplay-unit-cmd-unit-tags cmd)
            (fp2:attention-feedback-fixation-ready? fb)
            (fp2:in-fairplay-viewport? (fp2:attention-feedback-cam-x fb)
                                      (fp2:attention-feedback-cam-y fb) 117.5 28.5)))))

(test-case "An evacuated hall can lift during a second attack at the main"
  (check-equal? (contested-rescue #f) '((308) #t #t))
  (check-false (contested-rescue #t)))
