;; Replay tactical choices from the player's observation. No outcomes or
;; future positions are available to the route checker.
(require json)
(for ([path '("lib/sc2-protobuf-ws.rkt" "lib/perception/frame-perception.rkt"
              "lib/perception/worker-route.rkt" "lib/sc2-ground-distance.rkt"
              "lib/perception/ground-detour.rkt" "lib/sc2-game-constants.rkt"
              "lib/sc2-placement.rkt" "lib/fairplay/fairplay-types.rkt")])
  (namespace-require (path->complete-path path)))

(define (range-to p q) (sqrt (+ (sqr (- (car p) (car q))) (sqr (- (cadr p) (cadr q))))))
(define (xy u) (list (hash-ref u 'x) (hash-ref u 'y)))
(define radius (unit-collision-radius 'drone))
(define speed (hash-ref (sc2-unit-combat-stats 'drone) 'speed))
(define step (* 1.07 speed)) ; individual retry interval

;; Measure visible mobile ground weapons only. Do not treat a Medivac,
;; a worker or an unseen unit as a pursuing combat unit.
(define (attackers fp p)
  (define rows '())
  (fp-grid-for-each-within
   (frame-perception-enemy-all-grid fp) (car p) (cadr p)
   (+ 17.0 (* 3 step)) ; route check envelope plus the sampled exits
   (lambda (e d2)
     (define sym (fp-entry-sym e))
     (define u (fp-entry-unit e))
     (when (and (fp-entry-combat? e) (not (fp-entry-true-worker? e))
                (not (fp-entry-hallucination? e))
                (eqv? (hash-ref u 'display-type 1) 1)
                (not (eqv? (hash-ref u 'cloak 0) 1))
                (not (hash-ref u 'is-shimmer? #f))
                (hash-has-key? SC2-UNIT-COMBAT-STATS-TABLE sym)
                (sc2-unit-can-attack-ground? sym))
       (define reach (+ radius (unit-collision-radius sym)
                        (hash-ref (sc2-unit-combat-stats sym) 'ground-range)))
       (set! rows (cons (list (xy u) reach (symbol->string sym) (fp-entry-tag e)) rows))))
   #:include-bldgs? #f)
  rows)

(define (margin e p) (- (range-to (car e) p) (cadr e)))
(define (room enemies p)
  (for/fold ([m +inf.0]) ([e enemies]) (min m (margin e p))))

;; Test a local exit, then a continuation with at most a 45 degree turn.
;; Use the same visible forces for both legs, without assuming future vision.
(define (options p foes clear?)
  (define (dest origin i)
    (define a (* i (/ pi 4.0)))
    (list (fairplay-minimap-coordinate (+ (car origin) (* step (cos a))))
          (fairplay-minimap-coordinate (+ (cadr origin) (* step (sin a))))))
  (define (exit? start end)
    (and (> (room foes end) (+ (room foes start) (* 2 radius)))
         (clear? start end)))
  (define choices
    (for/list ([i (in-range 8)]
               #:do [(define q (dest p i))]
               #:when (exit? p q))
      (define further
        (for/or ([j (in-list (list i (add1 i) (sub1 i)))])
          (define r (dest q j))
          (and (exit? q r) r)))
      (list q further)))
  (define open (filter cadr choices))
  (define best (if (pair? open) open choices))
  (and (pair? best) (argmax (lambda (c) (room foes (car c))) best)))

(define (review job)
  (define folder (hash-ref job 'folder))
  (define side (hash-ref job 'side))
  (define (read-response name)
    (decode-sc2-response (file->bytes (build-path folder name))))
  (define info (sc2-response-game-info (read-response "info.pb")))
  (define (scene t)
    (define obs (sc2-response-observation (read-response (format "~a.pb" t))))
    (unless (and (= t (sc2-observation-game-loop obs))
                 (= side (sc2-player-common-player-id (sc2-observation-player-common obs))))
      (error 'scene "wrong frame or player"))
    (sc2-observation->runtime-obs-hash obs #:game-info info #:our-player-id side))
  (define opening (scene 0))
  (define terrain (hash-ref opening 'our-ground-bfs))
  (define grids (hash-ref opening 'map-grids))
  (define turns (make-ground-detour terrain))
  (unless turns (error 'review "missing terrain"))
  (define (walkable? x y)
    (and (sc2-grid-pathable? grids x y) (rational? (terrain x y))))
  (define (local-map p)
    (define cx (exact-floor (car p)))
    (define cy (exact-floor (cadr p)))
    (for/list ([y (in-range (+ cy 16) (- cy 17) -1)])
      (list->string (for/list ([x (in-range (- cx 16) (+ cx 17))])
                      (if (walkable? x y) #\. #\#)))))
  (define rows (hash-ref job 'visits))
  (define pending (make-hasheqv))
  (define seen (make-hasheq))
  (define previous #f)
  (define last-tick #f)
  (for ([v rows])
    (for ([t (in-range (sub1 (hash-ref v 'tick)) (hash-ref v 'end) 4)])
      (hash-update! pending t (lambda (ls) (cons v ls)) '())))
  (define (perceive t o before)
    (build-frame-perception t (hash-ref o 'ally-units) (hash-ref o 'ally-buildings)
                            (hash-ref o 'enemy-units) (hash-ref o 'enemy-buildings)
                            #:previous before))
  (for ([t (in-list (sort (hash-keys pending) <))]
        #:do [(define active (filter (lambda (v) (not (hash-has-key? seen v))) (hash-ref pending t)))]
        #:when (pair? active))
    (define obs (scene t))
    (define prior (cond [(and last-tick (= t (+ last-tick 4))) previous]
                        [(>= t 4) (perceive (- t 4) (scene (- t 4)) #f)]
                        [else #f]))
    (define fp (perceive t obs prior))
    (set! previous fp)
    (set! last-tick t)
    (define exposed? (make-worker-route-check fp terrain))
    (define (blocked? p q)
      (and (exposed? (car p) (cadr p) (car q) (cadr q) #:escaping? #t #:include-workers? #t) #t))
    (define (clear? p q)
      (and (walkable? (car q) (cadr q))
           (not (turns (car p) (cadr p) (car q) (cadr q)))
           (not (blocked? p q))))
    (define workers
      (for/hasheqv ([w (hash-ref obs 'ally-units)] #:when (memq (hash-ref w 'type) '(probe drone scv)))
        (values (bitwise-and #xffffffff (hash-ref w 'id)) w)))
    (for ([v active])
      (define tag (hash-ref v 'worker))
      (define w (hash-ref workers tag #f))
      (define initial? (= t (sub1 (hash-ref v 'tick))))
      (when (and initial? (not (and w (equal? (xy w) (hash-ref v 'start)))))
        (error 'review "worker mismatch ~a at ~a" tag t))
      (when w
        (define p (xy w))
        (define foes (attackers fp p))
        (when (<= (room foes p) step)
          (define e (argmin (lambda (enemy) (margin enemy p)) foes))
          (define ab (hash-ref w 'order-ability-id 0))
          (define aim (and (eqv? ab 16) (list (hash-ref w 'order-target-x #f) (hash-ref w 'order-target-y #f))))
          (define q (if initial? (hash-ref v 'target) (and aim (andmap real? aim) aim)))
          (define sampled? (apply walkable? p))
          (define choice (and sampled? (options p foes clear?)))
          (define travel
            (and choice
                 (let ([distance (+ (range-to p (car choice))
                                    (if (cadr choice) (apply range-to choice) 0))])
                   (* 4 (exact-ceiling (/ (* SC2-FASTER-FPS distance) speed 4))))))
          (define nearby? (and q (<= (range-to p q) step)))
          (hash-set! seen v
                     (hasheq 'loop t 'worker_xy p 'enemy_xy (car e) 'enemy (third e)
                             'enemy_tag (bitwise-and #xffffffff (fourth e)) 'margin (room foes p)
                             'others (for/list ([other foes]
                                                #:unless (eq? other e)
                                                #:when (<= (margin other p) (* 3 step)))
                                       (list (car other) (cadr other)))
                             'order ab 'target q 'blocked (and q (blocked? p q))
                             'terrain (local-map p) 'sampled sampled?
                             'nearby nearby?
                             'next_exit (and nearby? (apply walkable? q) (options q foes clear?))
                             'travel travel 'alternative choice))))))
  ;; Freeze choices before inspecting later enemy positions. A different
  ;; attacker can cover the endpoint even when the first one cannot.
  (define later (make-hasheqv))
  (for/list ([v rows])
    (define a (hash-ref seen v #f))
    (define path (and a (hash-ref a 'alternative)))
    (cond
      [(not path) a]
      [else
       (define at (+ (hash-ref a 'loop) (hash-ref a 'travel)))
       (define q (or (cadr path) (car path)))
       (define fp
         (and (hash-has-key? pending at)
              (hash-ref! later at (lambda () (perceive at (scene at) #f)))))
       (hash-set a 'cover
                 (and fp (for/list ([e (attackers fp q)] #:when (<= (margin e q) 0.0))
                           (list (third e) (bitwise-and #xffffffff (fourth e))))))])))
(for ([job (in-producer read-json eof)])
  (write-json (review job))
  (newline)
  (flush-output))
