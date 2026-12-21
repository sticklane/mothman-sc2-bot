#lang racket/base

;; Run under racket -S SNAPSHOT. Keep the controller's history through
;; setup, matching the duel proxy's contact and debug death filters.
(require json racket/file racket/list
         (lib "sc2-protobuf-ws.rkt" "lib")
         (lib "bot-runtime.rkt" "lib")
         (lib "fairplay/fairplay-types.rkt" "lib"))

(define (command c)
  (hasheq 'units (sort (fairplay-unit-cmd-unit-tags c) <)
          'ability (fairplay-unit-cmd-ability-id c)
          'target (fairplay-unit-cmd-target-unit-tag c)
          'x (fairplay-unit-cmd-target-x c)
          'y (fairplay-unit-cmd-target-y c)))

(define (response path) (decode-sc2-response (file->bytes path)))

(define (run game race include-setup-deaths? macro?)
  (define dir (hash-ref game 'path))
  (define side (hash-ref game 'side))
  (define start (hash-ref game 'start))
  (define info (sc2-response-game-info (response (build-path dir "info.pb"))))
  (random-seed 0)
  (define rt (make-live-bot-runtime #:skip-build-order? (not macro?) #:race race))
  (register-sc2-response-data! (sc2-response-data (response (hash-ref game 'data))))
  (for/list ([tick (in-list (hash-ref game 'ticks))])
    (define raw (sc2-response-observation
                 (response (build-path dir (format "~a.pb" tick)))))
    (unless (and (= tick (sc2-observation-game-loop raw))
                 (= side (sc2-player-common-player-id (sc2-observation-player-common raw))))
      (error 'drill-orders "wrong clock or player at ~a in ~a" tick dir))
    (define obs
      (if (< tick start)
          (struct-copy sc2-observation raw
                       [dead-unit-tags (if include-setup-deaths?
                                           (sc2-observation-dead-unit-tags raw)
                                           '())]
                       [units (filter (lambda (u) (not (= 4 (sc2-unit-alliance u))))
                                      (sc2-observation-units raw))])
          raw))
    (define input (sc2-observation->runtime-obs-hash
                   obs #:game-info info #:our-player-id side #:configured-race race))
    (define result (step-live-bot-runtime! rt input))
    (map command (fairplay-step-result-wire-unit-commands
                  (hash-ref result 'fairplay-step-result)))))

(module+ main
  (define plan (read-json))
  (define race (string->symbol (hash-ref plan 'race)))
  (define results
    (parameterize ([current-output-port (current-error-port)])
      (for/list ([game (in-list (hash-ref plan 'games))])
        (run game race (hash-ref plan 'include_setup_deaths #f)
             (hash-ref plan 'allow_macro #f)))))
  (write-json results)
  (newline))
