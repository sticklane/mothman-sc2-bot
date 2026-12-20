;; Run in a separate process at each frozen snapshot. Only read the
;; player's observations. This checks a recorded click, not a new policy.
(require json)
(for ([path '("lib/opponent-world-model.rkt" "lib/sc2-protobuf-ws.rkt" "lib/perception/frame-perception.rkt"
              "lib/perception/worker-route.rkt" "lib/sc2-ground-distance.rkt")])
  (namespace-require (path->complete-path path)))

(define job (read-json))
(define folder (hash-ref job 'folder))
(define side (hash-ref job 'side))
(define (read-response name)
  (decode-sc2-response (file->bytes (build-path folder name))))
(define info (sc2-response-game-info (read-response "info.pb")))
(define (scene tick)
  (define obs (sc2-response-observation (read-response (format "~a.pb" tick))))
  (unless (and (= tick (sc2-observation-game-loop obs))
               (= side (sc2-player-common-player-id (sc2-observation-player-common obs))))
    (error 'scene "wrong observation loop or player"))
  (sc2-observation->runtime-obs-hash obs #:game-info info #:our-player-id side))
(define opening (scene 0))
(define terrain (hash-ref opening 'our-ground-bfs))
(unless (sc2-ground-bfs? terrain) (error 'scene "missing opening terrain"))
(define-values (required allowed) (procedure-keywords build-frame-perception))
(define motion? (and (memq '#:previous allowed) #t))
(define (perception t o previous)
  (define args
    (list t (hash-ref o 'ally-units) (hash-ref o 'ally-buildings)
          (hash-ref o 'enemy-units) (hash-ref o 'enemy-buildings)))
  (if motion?
      (keyword-apply build-frame-perception '(#:previous) (list previous) args)
      (apply build-frame-perception args)))
(define siege-zones (namespace-variable-value 'worker-siege-zones #t (lambda () #f)))
(define owm (make-opponent-world-model (hash-ref opening 'enemy-race 'Unknown)))
(define rows (hash-ref job 'rows))
;; Orders use the preceding observation. A return probe uses this frame
;; and must pass the normal route check, without the escape exception.
(define returning? (hash-ref job 'returning #f))
(define (sample tick) (if returning? tick (sub1 tick)))
(define needed (for/seteqv ([row rows]) (sample (hash-ref row 'tick))))
(define history
  (for*/seteqv ([t (in-set needed)] [dt (in-range 0 97 4)] #:when (>= t dt)) (- t dt)))
(define frames (make-hasheqv))
(define counts (make-hash))
(define previous #f)
(for ([tick (in-list (sort (set->list history) <))])
  (define obs (if (zero? tick) opening (scene tick)))
  (step-opponent-world-model! owm obs)
  (define fp (perception tick obs previous))
  (set! previous fp)
  (when (set-member? needed tick)
    (define zones (if siege-zones (siege-zones (owm-hidden-siege-tanks owm) tick) '()))
    (define exposed?
      (if siege-zones
          (keyword-apply make-worker-route-check '(#:siege-zones) (list zones) (list fp terrain))
          (make-worker-route-check fp terrain)))
    (hash-set! counts (string->symbol (number->string tick)) (length zones))
    (hash-set! frames tick
               (cons exposed?
                     (for/hasheqv ([u (in-list (hash-ref obs 'ally-units))]
                                   #:when (memq (hash-ref u 'type) '(scv probe drone)))
                       (values (hash-ref u 'id) u))))))
(define results
  (for/list ([row (in-list (hash-ref job 'rows))])
    (define tick (hash-ref row 'tick))
    (define data (hash-ref frames (sample tick)))
    (define target (hash-ref row 'target))
    (for/list ([w (in-list (hash-ref row 'workers))])
      (match-define (list tag x y) w)
      (define u (hash-ref (cdr data) tag))
      (unless (and (= x (hash-ref u 'x)) (= y (hash-ref u 'y)))
        (error 'scene "worker mismatch at ~a" tick))
      (and ((car data) x y (car target) (cadr target) #:include-workers? #t #:escaping? (not returning?))
           #t))))
(define report (hasheq 'motion motion? 'siege (and siege-zones #t) 'zones counts 'exposed results))
;; A worker can reach the outside of the line while the raiders are
;; standing between the mineral patch and the resource drop-off.
(define (shuttle-risk row)
  (match-define (list (list x y) (list tx ty)) (hash-ref row 'shuttle))
  (define exposed? (car (hash-ref frames (hash-ref row 'tick))))
  (and (or (exposed? x y tx ty #:include-workers? #t)
           (exposed? tx ty x y #:include-workers? #t)) #t))
(write-json (if returning? (hash-set report 'shuttle (map shuttle-risk rows)) report))
(newline)
