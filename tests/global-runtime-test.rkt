#lang racket/base
(require rackunit racket/list
         "../lib/bot-runtime.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/sc2-protobuf-ws.rkt")

(define (unit id type x y hp)
  (hasheq 'id id 'type type 'x x 'y y 'hp hp 'max-hp hp 'build-progress 1.0))

(define fight
  (hasheq 'frame 0 'race 'Terran 'enemy-race 'Zerg
          'base-x 32.0 'base-y 32.0 'enemy-x 110.0 'enemy-y 100.0
          'ally-buildings (list (unit 501 'command-center 32.0 32.0 1500)
                                (unit 502 'command-center 65.0 45.0 1500))
          'ally-units (for/list ([i (in-range 8)])
                        (unit (+ 1001 i) 'marine (+ 99.0 (* 0.4 i)) 100.0 45))
          'enemy-units (for/list ([i (in-range 6)])
                         (unit (+ 2001 i) 'zergling (+ 103.5 (* 0.4 i)) 100.0 35))))

(for ([skip-sexp? '(#t #f)])
  (test-case (if skip-sexp? "Direct wire commands" "Projected runtime commands")
    (define rt (make-live-bot-runtime #:race 'Terran #:skip-build-order? #t))
    (define issued 0)
    (define centers
      (for/list ([frame '(0 4 8)])
        (define result (step-live-bot-runtime! rt (hash-set fight 'frame frame)
                                              #:skip-sexp-roundtrip? skip-sexp?))
        (define step (hash-ref result 'fairplay-step-result))
        (define raw (fairplay-step-result->sc2-raw-actions step))
        (define camera (findf sc2-raw-camera-move? raw))
        (define orders (filter sc2-raw-unit-command? raw))
        (check-not-false camera)
        (check-equal? (length raw) (add1 (length orders)))
        (for ([a (in-list (hash-ref result 'actions))])
          (check-false (regexp-match? #rx"^control-group" (symbol->string (car a)))))
        (check-true (attention-feedback-fixation-ready? (fairplay-step-result-feedback step)))
        (when (zero? frame)
          ;; The Marines fight at the far side of the map while we view home.
          (check-true (for/or ([order (in-list orders)])
                        (and (= (sc2-raw-unit-command-ability-id order) 23)
                             (member 1001 (sc2-raw-unit-command-unit-tags order)) #t))))
        (set! issued (+ issued (length orders)))
        (check-equal? (hash-ref (hash-ref result 'telemetry) 'accepted) (length orders))
        (check-equal? (fairplay-telemetry-total-replay-apm-events (fairplay-step-result-telemetry step))
                      issued)
        (sc2-raw-camera-move-x camera)))
    (check-equal? (take centers 2) '(32.0 65.0))
    (check-true (> (third centers) 95.0))
    (check-false (current-free-camera?))))

(test-case "Legacy viewport tests can still request opening army focus"
  (define rt (make-live-bot-runtime #:race 'Terran #:skip-build-order? #t))
  (define step (hash-ref (step-live-bot-runtime! rt fight #:free-camera? #f) 'fairplay-step-result))
  (check-true (> (attention-feedback-cam-x (fairplay-step-result-feedback step)) 95.0)))
