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

;; The live wire translator clamps point orders to playable bounds and
;; resolves patch-specific abilities. Compare what the proxy can receive.
(define (wire-command c)
  (define p (sc2-raw-unit-command-target-pos c))
  (hasheq 'units (sort (sc2-raw-unit-command-unit-tags c) <)
          'ability (sc2-raw-unit-command-ability-id c)
          'target (sc2-raw-unit-command-target-unit-tag c)
          'queued (sc2-raw-unit-command-queue? c)
          'x (if p (sc2-point2d-x p) 0.0)
          'y (if p (sc2-point2d-y p) 0.0)))

;; Earlier snapshots have ordinary camera bids without group membership.
(define scheduler '(lib "fairplay/camera-scheduler.rkt" "lib"))
(define field? (dynamic-require scheduler 'field-camera-bid? (lambda () #f)))
(define field-tags (and field? (dynamic-require scheduler 'field-camera-bid-unit-tags)))

(define (bid b)
  (define row
    (hasheq 'region (symbol->string (camera-bid-region-id b))
            'x (camera-bid-focus-x b) 'y (camera-bid-focus-y b)
            'salience (camera-bid-salience b) 'urgent (camera-bid-urgent-crisis? b)
            'dwell (camera-bid-min-dwell-loops b)))
  (if (and field? (field? b)) (hash-set row 'units (sort (field-tags b) <)) row))

(define (proposal i)
  (hasheq 'source (symbol->string (intent-cmd-source i))
          'group (format "~a" (intent-cmd-squad-or-group-id i))
          'priority (intent-cmd-priority i)
          'units (sort (intent-cmd-unit-tags i) <)
          'ability (intent-cmd-ability-id i)
          'target (intent-cmd-target-unit-tag i)
          'x (intent-cmd-target-x i) 'y (intent-cmd-target-y i)))

;; A midgame ladder drill skips the opening observations that initialize
;; the opponent model. Seed it from the first player view, even when
;; nobody has died. Keep full replays and proxy runs on their usual path.
(define (initial-view view ladder first? tick)
  (if (and ladder first? (positive? tick))
      (hash-set view 'enable-opponent-world-model #t)
      view))

(module+ test
  (require rackunit (lib "opponent-world-model.rkt" "lib"))
  (test-case "An empty expansion can be scouted before any unit dies"
    (define rt (make-live-bot-runtime #:race 'Protoss))
    (define view (hash 'frame 5376 'race 'Protoss 'enemy-race 'Zerg 'mineral-harvesters 12
                       'enemy-x 37.5 'enemy-y 34.5 'enemy-expand-x 65.5 'enemy-expand-y 30.5))
    (check-eq? view (initial-view view #f #t 5376))
    (check-eq? view (initial-view view #t #t 0))
    (check-eq? view (initial-view view #t #f 5380))
    (define model (rt-opponent-world-model rt))
    (define (natural)
      (for/first ([p (in-list (opponent-world-model-pads model))]
                  #:when (eq? 'enemy-natural (pad-belief-entry-label p)))
        (pad-belief-entry-state p)))
    (step-layer1-perception! rt (initial-view view #t #t 5376))
    (check-eq? (natural) 'unscouted)
    (define scout (hash 'tag 101 'type 'oracle 'x 65.5 'y 30.5 'flying? #t))
    (step-layer1-perception! rt (hash-set* view 'frame 5380 'ally-units (list scout)))
    (check-eq? (natural) 'confirmed-empty)))

(define (run game race include-setup-deaths? macro? since all-groups? reply)
  (define dir (hash-ref game 'path))
  (define feedback (hash-ref game 'feedback_dir #f))
  (define side (hash-ref game 'side))
  (define start (hash-ref game 'start))
  (define proxy? (hash-has-key? game 'proxy_macro))
  (define ladder (hash-ref game 'ladder #f))
  (define live? (or proxy? ladder))
  (define info (sc2-response-game-info (response (build-path dir "info.pb"))))
  (random-seed 0)
  (define rt
    (if ladder
        (let ([bot (hash-ref ladder 'bot)])
          (make-live-bot-runtime
           #:race race #:bot-name (string->symbol bot)
           #:started-as-random? (regexp-match? #rx"-X" bot)
           #:cheese-mode? (regexp-match? #rx"C$" bot)
           #:cheese-profile (string->symbol (hash-ref ladder 'profile))
           #:cheese-seed (hash-ref ladder 'opponent)))
        (make-live-bot-runtime #:skip-build-order? (not macro?) #:race race)))
  (register-sc2-response-data! (sc2-response-data (response (hash-ref game 'data))))
  (define trace '())
  (define actors (make-hasheqv))
  (define visible-enemies '())
  (define last-events 0)
  (define (observe frame x y ready? intents explicit orders sync tours result)
    (define total (fairplay-telemetry-total-replay-apm-events (fairplay-step-result-telemetry result)))
    (define step-events (- total last-events))
    (set! last-events total)
    (when (>= frame since)
      (define fb (fairplay-step-result-feedback result))
      ;; The feedback snapshot follows admission. Each charged event
      ;; consumes one slot in both the burst and sustained windows.
      (define remaining (attention-feedback-apm-step-budget-events fb))
      (define groups (attention-feedback-bound-control-group-tags fb))
      (define selected
        (remove-duplicates
         (append-map fairplay-unit-cmd-unit-tags (fairplay-step-result-wire-unit-commands result))))
      (define row
        (hasheq 'tick frame 'command_view (list x y)
                'viewport (list (attention-feedback-viewport-w fb) (attention-feedback-viewport-h fb))
                'fixated ready? 'tracks_field_bids (and field? #t)
                'estimated_events step-events
                'event_budget_before (+ remaining step-events)
                'event_budget_after remaining
                'bids (hasheq 'explicit (map bid explicit) 'orders (map bid orders)
                              'sync (map bid sync) 'tour (map bid tours))
                'moved (and (fairplay-step-result-wire-camera-action result) #t)
                'focus (format "~a" (attention-feedback-focused-region-id fb))
                'camera_after (list (attention-feedback-cam-x fb) (attention-feedback-cam-y fb))
                'dwell_remaining (attention-feedback-dwell-remaining-loops fb)
                'proposals (map proposal intents)
                'visible_enemies visible-enemies
                ;; Include the uncommanded members too. A tag's presence on a
                ;; hotkey alone cannot distinguish a recall from a partial pick.
                'roster
                (for/list ([slot (in-list (sort (hash-keys groups) <))]
                           #:when (or all-groups?
                                      (ormap (lambda (tag) (memv tag selected)) (hash-ref groups slot))))
                  (hasheq 'slot slot
                          'members
                          (for/list ([tag (in-list (hash-ref groups slot))])
                            (define u (hash-ref actors tag #f))
                            (list tag (and u (sc2-unit-unit-type u))))))
                'actors
                (for/list ([tag (in-list selected)])
                  (define u (hash-ref actors tag #f))
                  (define pos (and u (sc2-unit-pos u)))
                  (hasheq 'tag tag 'type (and u (sc2-unit-unit-type u))
                          'xy (and pos (list (sc2-point3d-x pos) (sc2-point3d-y pos)))
                          'groups (sort (for/list ([(slot tags) (in-hash groups)] #:when (memv tag tags))
                                          slot) <)))
                'commands (for/list ([cmd (in-list (fairplay-step-result-wire-unit-commands result))])
                            (hash-set (command cmd) 'queued (fairplay-unit-cmd-queue? cmd)))))
      (set! trace (cons row trace))))
  ;; Ordinary order comparisons also run on older snapshots without tracing.
  (define observer
    (if since
        (dynamic-require '(lib "fairplay/human-attention-controller.rkt" "lib")
                         'current-attention-observer)
        (make-parameter #f)))
  ;; Keep the runtime, camera and control groups from the capture. Once the
  ;; simulator takes over, missing observations must never fall back to tape.
  (define (observation-path tick)
    (define live-step? (and feedback (> tick since)))
    (define path (build-path (if live-step? feedback dir) (format "~a.pb" tick)))
    (when live-step?
      (define deadline (+ (current-inexact-monotonic-milliseconds) 120000))
      (let wait ()
        (unless (file-exists? path)
          (when (>= (current-inexact-monotonic-milliseconds) deadline)
            (error 'drill-orders "timed out waiting for simulator observation ~a" path))
          (sleep 0.01)
          (wait))))
    path)
  (define first-view? #t)
  (define (step tick)
    (define raw (sc2-response-observation (response (observation-path tick))))
    (unless (and (= tick (sc2-observation-game-loop raw))
                 (= side (sc2-player-common-player-id (sc2-observation-player-common raw))))
      (error 'drill-orders "wrong clock or player at ~a in ~a" tick dir))
    (define obs
      (if (and (not proxy?) (< tick start))
          (struct-copy sc2-observation raw
                       [dead-unit-tags (if include-setup-deaths?
                                           (sc2-observation-dead-unit-tags raw)
                                           '())]
                       [units (filter (lambda (u) (not (= 4 (sc2-unit-alliance u))))
                                      (sc2-observation-units raw))])
          raw))
    (when (and since (>= tick since))
      (set! visible-enemies
            (for/list ([u (in-list (sc2-observation-units obs))]
                       #:when (and (= (sc2-unit-alliance u) 4)
                                   (= (sc2-unit-display-type u) 1)))
              (sc2-unit-tag u)))
      (set! actors (for/hasheqv ([u (in-list (sc2-observation-units obs))]
                                 #:when (= (sc2-unit-alliance u) 1))
                     (values (sc2-unit-tag u) u))))
    (define result
      (if live?
          (let ([view (sc2-observation->runtime-obs-hash
                       obs #:game-info info #:our-player-id side #:configured-race race
                       #:defer-expansions? (zero? tick))])
            (step-live-bot-runtime!
             rt (initial-view view ladder first-view? tick)
             #:skip-sexp-roundtrip? #t))
          (step-live-bot-runtime!
           rt (sc2-observation->runtime-obs-hash
               obs #:game-info info #:our-player-id side #:configured-race race))))
    (set! first-view? #f)
    (define fp-res (hash-ref result 'fairplay-step-result))
    (cond
      [live?
       (define commands
         (for/list ([c (in-list (fairplay-step-result->sc2-raw-actions fp-res))]
                    #:when (sc2-raw-unit-command? c))
           (wire-command c)))
       (when (and since (>= tick since))
         (define row (car trace))
         (unless (= tick (hash-ref row 'tick))
           (error 'drill-orders "missing observer step at ~a" tick))
         (define proposed (hash-ref row 'commands))
         (unless (equal? proposed commands)
           (set! trace (cons (hash-set* row 'commands commands 'controller_commands proposed)
                             (cdr trace)))))
       commands]
      [else (map command (fairplay-step-result-wire-unit-commands fp-res))]))
  (cond
    ;; The branch runner advances two live controllers on a common history.
    ;; Leave both runtimes intact while SC2 reloads the first disputed frame.
    [(hash-ref game 'interactive #f)
     (let loop ()
       (define tick (read-json))
       (unless (eof-object? tick)
         (unless (exact-nonnegative-integer? tick)
           (error 'drill-orders "invalid tick ~a" tick))
         (write-json (step tick) reply)
         (newline reply)
         (flush-output reply)
         (loop)))
     '()]
    [since
     (parameterize ([observer observe])
       (for ([tick (in-list (hash-ref game 'ticks))])
         (step tick)
         (when (and feedback (>= tick since))
           (define row (car trace))
           (unless (= (hash-ref row 'tick) tick)
             (error 'drill-orders "missing feedback trace at ~a" tick))
           (define tmp (build-path feedback "pending.json"))
           (call-with-output-file tmp (lambda (out) (write-json row out)))
           (rename-file-or-directory tmp (build-path feedback (format "~a.json" tick))))))
     (hasheq 'name (hash-ref game 'name) 'start start 'frames (reverse trace))]
    [else (map step (hash-ref game 'ticks))]))

(module+ main
  (define plan (read-json))
  (define race (string->symbol (hash-ref plan 'race)))
  ;; Follow the captured build unless this is an explicit comparison.
  (define requested (hash-ref plan 'field_scheduling #f))
  (define scheduling
    (dynamic-require scheduler 'current-field-scheduling
                     (lambda ()
                       (when (and requested (not (equal? requested "region")))
                         (error 'drill-orders "snapshot does not support per-unit scheduling"))
                       (make-parameter 'region))))
  (define policy (if requested (string->symbol requested) (scheduling)))
  (define separate? (hash-ref plan 'separate_retreats #f))
  (define retreats
    (if separate?
        (dynamic-require '(lib "tactics/squad-micro.rkt" "lib") 'current-separate-retreats?
                         (lambda () (error 'drill-orders "snapshot lacks separate retreats")))
        (make-parameter #f)))
  (define preserve? (hash-ref plan 'preserve_wings #f))
  (define wings
    (if preserve?
        (dynamic-require '(lib "fairplay/selection-batcher.rkt" "lib") 'current-preserve-wings?
                         (lambda () (error 'drill-orders "snapshot lacks wing preservation")))
        (make-parameter #f)))
  (define reply (current-output-port))
  (define results
    (parameterize ([current-output-port (current-error-port)]
                   [wings preserve?]
                   [retreats separate?]
                   [scheduling policy])
      (for/list ([game (in-list (hash-ref plan 'games))])
        (define since (hash-ref plan 'attention_since #f))
        (define result
          (run game race (hash-ref plan 'include_setup_deaths #f)
               (hash-ref plan 'allow_macro #f) since (hash-ref plan 'all_groups #f) reply))
        (if since (hash-set result 'field_scheduling (symbol->string policy)) result))))
  (write-json results)
  (newline))
