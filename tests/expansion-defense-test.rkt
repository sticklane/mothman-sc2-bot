#lang racket/base
(require rackunit racket/list "../lib/bot-runtime.rkt" "../lib/fairplay/fairplay-types.rkt"
         "../lib/fairplay/human-attention-controller.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/tactics/worker-intercept.rkt")

;; Tracker positions from the fight at loop 3120. The main was clear.
(define (at id type x y)
  (hash 'id id 'type type 'x x 'y y 'hp 35 'max-hp 35))
(define main (at 1 'hatchery 142.5 33.5))
(define natural (at 2 'hatchery 144.5 58.5))
(define pack
  (for/list ([x '(139.0 137.0 140.0 140.0 138.0 137.0 140.0 141.0 140.0 141.0)]
             [y '(53.0 52.0 53.0 52.0 52.0 53.0 52.0 53.0 54.0 54.0)] [i (in-naturals 300)])
    (at i 'zergling x y)))
(define reinforcements (list (at 101 'drone 146.0 30.0) (at 102 'drone 146.0 31.0)))
(define defenders (list (at 103 'drone 139.0 52.0) (at 104 'drone 141.0 53.0)))
(define (view [us defenders] [them pack] [second natural])
  (build-frame-perception 3120 (append reinforcements us) (list main second) them '() #:race 'Zerg))
(define target (cons 144.5 58.5))
(test-case "The second group supports the fight after it moves off the Hatchery"
  (define fp (view))
  (check-equal? (other-base-contact fp 142.5 33.5) target)
  (check-equal? (worker-group-contact fp 146.0 30.5 142.5 33.5) target)
  (check-equal? (worker-group-contact fp 140.0 50.0 142.5 33.5) target))
(test-case "A second attack at the main keeps reinforcements there"
  (define fp (view defenders (cons (at 400 'zergling 142.0 32.0) pack)))
  (check-false (other-base-contact fp 142.5 33.5))
  (check-false (worker-group-contact fp 146.0 30.5 142.5 33.5)))
(test-case "Do not start chasing a pack that has left, a lone scout or a memory"
  (for ([fp (in-list
             (list (view '()) (view (list (at 103 'drone 144.0 61.0)))
                   (view defenders (list (car pack)))
                   (view defenders (map (lambda (e) (hash-set e 'display-type 2)) pack))
                   (view defenders (map (lambda (e) (hash-set e 'is-hallucination #t)) pack))
                   (view defenders pack (hash-set natural 'build-progress 0.2))))])
    (check-false (other-base-contact fp 142.5 33.5))))

;; Use the same pack with synthetic health, camera and mining positions.
;; Check the order reaching the wire on the first frame of contact.
(define (test-crossing count)
  (define rt (make-live-bot-runtime #:race 'Zerg))
  (define miners
    (for/list ([i (in-range 16)])
      (hash-set (at (+ 100 i) 'drone 146.0 (+ 31.0 (* 0.3 i))) 'order-ability-id 3666)))
  (define frontline
    (for/list ([x '(138.0 137.0 134.0 138.0 136.0 136.0 139.0 141.0)]
               [y '(52.0 50.0 45.0 52.0 49.0 44.0 52.0 53.0)] [i (in-naturals 150)])
      (hash-set (at i 'drone x y) 'hp 16)))
  (define minerals
    (for/list ([i (in-range 8)])
      (hash-set (at (+ 800 i) 'mineral-field 149.0 (+ 29.0 i)) 'mineral-contents 1500)))
  (define orders
    (for/list ([frame (in-range 3096 3124 4)])
      (define obs
        (hash 'frame frame 'race 'Zerg 'enemy-race 'Zerg 'opponent-requested-race 'Zerg
              'base-x 142.5 'base-y 33.5 'natural-x 144.5 'natural-y 58.5
              'enemy-x 40.0 'enemy-y 95.0 'map-width 196 'map-height 196
              'minerals 80 'gas 0 'supply-used 24 'supply-cap 36
              'mineral-patches minerals 'neutral-units minerals
              'ally-buildings (list (hash-set* main 'hp 1500 'max-hp 1500)
                                    (hash-set* natural 'hp 400 'max-hp 1500))
              'ally-units (append miners (take frontline count)) 'enemy-units (if (< frame 3120) '() pack)))
      (define out (step-live-bot-runtime! rt obs #:skip-sexp-roundtrip? #t))
      (define step (hash-ref out 'fairplay-step-result))
      (for/list ([c (in-list (fairplay-step-result-wire-unit-commands step))]
                 #:when (and (= 23 (fairplay-unit-cmd-ability-id c))
                             (ormap (lambda (id) (<= 100 id 115)) (fairplay-unit-cmd-unit-tags c))))
        (cons (fairplay-unit-cmd-target-x c) (fairplay-unit-cmd-target-y c)))))
  (define first-contact (last orders))
  (check-not-equal? first-contact '())
  (for ([pt (in-list first-contact)])
    (check-= (car pt) (car target) 2.0)
    (check-= (cdr pt) (cdr target) 2.0)))

(for ([count '(1 2 8)])
  (test-case (format "Send help to the natural with ~a workers already there" count)
    (test-crossing count)))

;; Replay 5209709, with synthetic escorts and attackers. Start outside
;; combat, then move the camera to the natural as the breach begins.
(for ([bound? '(#t #f)])
  (test-case (if bound? "Recall Lurkers using their old control group"
                 "Visit stranded defenders if the hotkey cannot reach them")
    (define rt (make-live-bot-runtime #:race 'Zerg))
    (define (unit id type x y hp)
      (hash-set* (at id type x y) 'tag id 'hp hp 'max-hp hp 'build-progress 1.0))
    (define mobile-at (make-hasheqv))
    (define army
      (append (for/list ([id '(300 301)] [x '(123.0 103.6)] [y '(119.9 151.5)])
                (hash-set* (unit id 'lurker-burrowed x y 190) 'burrowed #t 'is-burrowed #t))
              (for/list ([i (in-range 6)]) (unit (+ 350 i) 'roach (+ 96.0 i) 174.0 145))))
    (define allies
      (append army (for/list ([i (in-range 14)])
                     (hash-set (unit (+ 400 i) 'drone 92.0 (+ 169.0 (* i 0.4)) 40) 'order-ability-id 3666))))
    (define foes
      (for/list ([i (in-range 20)])
        (unit (+ 500 i) 'marine (+ 104.0 (modulo i 5)) (+ 171.0 (quotient i 5)) 45)))
    (define base
      (hash 'race 'Zerg 'enemy-race 'Terran 'base-x 72.5 'base-y 171.5
            'natural-x 98.5 'natural-y 173.5 'enemy-x 143.5 'enemy-y 60.5
            'map-width 224 'map-height 224 'supply-used 34 'supply-cap 124
            'upgrades '(seismic-spines) 'minerals 4 'gas 2
            'ally-buildings (list (unit 1 'hive 72.5 171.5 2500) (unit 2 'hatchery 98.5 173.5 1100))))
    (define (step f)
      (define observed
        (for/list ([u allies])
          (if (<= (hash-ref mobile-at (hash-ref u 'id) +inf.0) f)
              (hash-set* u 'type 'lurker 'burrowed #f 'is-burrowed #f)
              u)))
      (define obs (hash-set* base 'frame f 'ally-units observed 'enemy-units (if (< f 19888) '() foes)))
      (hash-ref (step-live-bot-runtime! rt obs #:skip-sexp-roundtrip? #t) 'fairplay-step-result))
    (step 19884)
    (define ctrl (rt-attention-controller rt))
    (reset-human-attention-controller! ctrl #:initial-cam-x 98.5 #:initial-cam-y 173.5)
    (when bound?
      (attention-controller-bind-control-group! ctrl 1 (map (lambda (u) (hash-ref u 'id)) army) #:append? #f))
    (for ([f (in-range 19888 (if bound? 19920 20020) 4)])
      (for* ([cmd (fairplay-step-result-wire-unit-commands (step f))]
             #:when (= (fairplay-unit-cmd-ability-id cmd) 2110)
             [id (fairplay-unit-cmd-unit-tags cmd)])
        (hash-ref! mobile-at id (+ f 16))))
    (check-equal? (sort (hash-keys mobile-at) <) '(300 301))))
