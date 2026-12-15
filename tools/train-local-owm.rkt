#lang racket/base
;; Train to a separate output directory. No running bot reads this file automatically.
(require json racket/file racket/list racket/set racket/path racket/string file/sha1
         "train-owm-state-net.rkt"
         "../lib/neural/owm-training-frame.rkt"
         "../lib/neural/owm-state-weights.rkt")
(define (read-scouting in)
  (define inputs (make-hasheqv))
  (define legacy (make-hasheqv))
  (define (save! table frame row)
    (when (hash-has-key? table frame) (error 'read-scouting "Duplicate frame ~a" frame))
    (hash-set! table frame row))
  (for ([line (in-lines in)])
    (cond
      [(string-prefix? line "[SCBOT_OWM_INPUT]")
       (define row (line->training-frame line))
       (save! inputs (owm-training-frame-frame row) row)]
      [(string-prefix? line "[SCBOT_OWM]")
       ;; The old upg list includes inferred upgrades. Never train on that output.
       (define m (regexp-match #px"^\\[SCBOT_OWM\\] f=(\\d+) b=(\\d+)/\\d+ g=(\\d+)/\\d+ " line))
       (unless m (error 'read-scouting "Malformed OWM observation"))
       (save! legacy (string->number (cadr m))
              (logged-scouting (string->number (caddr m)) (string->number (cadddr m))))]))
  (define frames (if (hash-empty? inputs) legacy inputs))
  (when (hash-empty? frames) (error 'read-scouting "No observations"))
  frames)

(define (load-observations path bot expected-sha)
  (unless (regexp-match? #px"^Mothman-[PTZX](?:2|C)?$" bot)
    (error 'load-observations "Unexpected local bot ~a" bot))
  (define file (path-replace-extension (file-name-from-path path) ""))
  (define log (build-path (path-only path) 'up "logs" (format "~a_~a.log" file bot)))
  (define data (file->bytes log))
  (unless (equal? expected-sha (bytes->hex-string (sha256-bytes data)))
    (error 'load-observations "Changed observations for ~a" path))
  (read-scouting (open-input-bytes data)))

(define initial
    (owm-net-weights OWM-STATE-W-SKIP OWM-STATE-B-OUT OWM-STATE-W1 OWM-STATE-B1
                     OWM-STATE-W2 OWM-STATE-B2 OWM-STATE-W3))
(define heads '(6)) ; upgrade count only

(module+ main
  (require racket/cmdline)
  (define recorded-only? #f)
  (define-values (manifest destination)
    (command-line
     #:once-each
     [("--recorded-only") "Train and score only on inputs recorded by the running bot"
                          (set! recorded-only? #t)]
     #:args (manifest destination)
     (values manifest destination)))
  (define records (call-with-input-file manifest read-json))
  (define seen (mutable-set))
  (define groups (make-hash))
  (define games (make-hash))
  (define sources (make-hash))
  (define bots (make-hash))
  (define opponents (make-hash))
  (for ([r records])
    (define path (string->path (hash-ref r 'path)))
    (define key (hash-ref r 'sha))
    (define opponent (hash-ref r 'opponent))
    (define held? (hash-ref r 'held_out))
    (unless (and (boolean? held?)
                 (equal? (hash-ref! groups opponent (lambda () held?)) held?)
                 (not (set-member? seen key))
                 (equal? (bytes->hex-string (call-with-input-file path sha256-bytes)) key))
      (error 'train-local-owm "Replay overlap, changed file or mixed opponent split: ~a" key))
    (set-add! seen key)
    (define bot (hash-ref r 'bot))
    (define id (string-append "local:" key))
    (define frames (load-observations path bot (hash-ref r 'log_sha)))
    (define recorded? (owm-training-frame? (car (hash-values frames))))
    (when (or recorded? (not recorded-only?))
      (define samples (local-owm-samples path id bot opponent frames))
      (unless (pair? samples) (error 'train-local-owm "Cannot parse ~a" path))
      (hash-set! bots id bot)
      (hash-set! opponents id opponent)
      (hash-set! sources id (if recorded? "recorded" "reconstructed"))
      (hash-update! games held? (lambda (v) (cons samples v)) '())))
  (unless (and (hash-has-key? games #t) (hash-has-key? games #f))
    (error 'train-local-owm "Need separate training and validation opponents"))
  (define train (append* (hash-ref games #f)))
  (define validation (append* (hash-ref games #t)))
  (printf "Training on ~a windows. Holding out ~a.\n" (length train) (length validation))
  (flush-output)
  (define (fit rows)
    (train-owm-state-weights rows #:epochs 4 #:lr 0.00015 #:l2 0.00060
                             #:init-weights initial #:output-heads heads))
  (define next (fit train))
  (define (predict weights)
    (lambda (s) (evaluate-sample-with-weights s weights)))
  (define (compare rows [candidate (predict next)])
    (hasheq 'n (length rows)
            'games (length (remove-duplicates (map owm-replay-sample-game-id rows)))
            'prior (evaluate-owm-dataset-metrics rows (predict initial))
            'candidate (evaluate-owm-dataset-metrics rows candidate)))
  (define (breakdown key [pool validation] [candidate (predict next)])
    (for/hasheq ([rows (in-list (group-by key pool))])
      (values (key (car rows)) (compare rows candidate))))
  (define (group-label table)
    (lambda (s) (string->symbol (hash-ref table (owm-replay-sample-game-id s)))))
  (define (matchup s)
    (string->symbol (format "~a-vs-~a" (owm-replay-sample-our-race s)
                            (owm-replay-sample-enemy-race s))))
  ;; Each training opponent gets predictions from a model that never saw
  ;; that opponent. These diagnostics never include the final validation pool.
  (define opponent-of (group-label opponents))
  (define folds (group-by opponent-of train))
  (define cross-validation
    (and (pair? (cdr folds))
         (let ()
           (define predictors
             (for/hasheq ([fold (in-list folds)])
               (define target (opponent-of (car fold)))
               (define subset (filter (lambda (s) (not (eq? (opponent-of s) target))) train))
               (values target (predict (fit subset)))))
           (define (held-pred s) ((hash-ref predictors (opponent-of s)) s))
           (hasheq 'overall (compare train held-pred)
                   'by_input_source (breakdown (group-label sources) train held-pred)
                   'by_matchup (breakdown matchup train held-pred)
                   'by_opponent (breakdown opponent-of train held-pred)))))
  (define metrics
    (hasheq 'train_games (length (hash-ref games #f))
            'held_out_games (length (hash-ref games #t))
            'held_out_opponents (sort (remove-duplicates (map (compose symbol->string opponent-of)
                                                              validation)) string<?)
            'recorded_only recorded-only?
            'excluded_games (- (length records) (hash-count sources))
            'validation (compare validation)
            'leave_one_training_opponent_out cross-validation
            'upgrade_labels "tracker-research-v2"
            'tuned_outputs '("upgrades")
            'perspective "local bot at logged observation frames"
            'by_input_source (breakdown (group-label sources))
            'by_enemy (breakdown owm-replay-sample-enemy-race)
            'by_matchup (breakdown matchup)
            'by_bot (breakdown (group-label bots))
            'by_opponent (breakdown opponent-of)
            'by_visibility
            (breakdown (lambda (s)
                         (cond [(positive? (owm-replay-sample-vis-army-w s)) 'visible]
                               [(positive? (owm-replay-sample-retained-army-w s)) 'lost_contact]
                               [else 'no_army_seen])))))
  (make-directory* destination)
  (call-with-output-file (build-path destination "metrics.json")
    (lambda (p) (write-json metrics p)))
  (write-owm-state-weights-file! (build-path destination "candidate.rkt") next
                                 "Local opponent holdout experiment. Evaluate before promotion."))

(module+ test
  (require rackunit racket/runtime-path racket/flonum)
  (define-runtime-path replay "../replays/Mothman-T-full.SC2Replay")
  (define line "[SCBOT_OWM] f=896 b=1/2 g=0/3 w=18/0 inc=0M/0G prod=() upg=() units=()\n")
  (define frames
    (read-scouting
     (open-input-string
      (string-append line "[SCBOT_OWM] f=12096 b=2/4 g=2/5 w=48/2 prod=() upg=(a,b,a)\n"))))
  (check-exn #rx"Duplicate frame" (lambda () (read-scouting (open-input-string (string-append line line)))))
  (check-exn #rx"Malformed" (lambda () (read-scouting (open-input-string "[SCBOT_OWM] f=12"))))
  (check-exn #rx"No observations" (lambda () (read-scouting (open-input-string "no telemetry"))))
  (define (samples bot enemy) (local-owm-samples replay "test" bot enemy frames))
  (check-equal? (samples "Mothman" "Zerg_Roach_Hydra") '())
  (check-equal? (samples "Mothman-T" "wrong") '())
  (define rows (samples "Mothman-T" "zerg_roach_hydra"))
  (check-equal? (map owm-replay-sample-frame rows) '(896 12096))
  (check-equal? (map owm-replay-sample-our-race rows) '(Terran Terran))
  (check-equal? (map owm-replay-sample-enemy-race rows) '(Zerg Zerg))
  (check-equal? (map owm-replay-sample-seen-upgs rows) '(0.0 0.0))
  (define exact-row
    (owm-training-frame 896 (make-flvector 32 0.125) 450.0 350.0 2.0 1.0 3.0 #t 1.0 600.0 17.0))
  (define input-line (training-frame->line exact-row))
  (check-equal? (line->training-frame input-line) exact-row)
  (check-exn exn:fail? (lambda () (line->training-frame (string-append input-line ",1"))))
  (define joined (read-scouting (open-input-string (string-append line input-line))))
  (check-equal? (hash-count joined) 1)
  (define recorded (car (local-owm-samples replay "test" "Mothman-T" "zerg_roach_hydra" joined)))
  (check-equal? (owm-replay-sample-x-vec recorded) (owm-training-frame-x exact-row))
  (check-equal? (owm-replay-sample-true-army-w recorded) (owm-replay-sample-true-army-w (car rows)))
  (check-equal? (owm-replay-sample-seen-upgs recorded) 1.0)
  (check-equal? (owm-replay-sample-vis-army-w recorded) 450.0)
  (check-equal? (map owm-replay-sample-conf-bases rows) '(1.0 2.0))
  (check-equal? (map owm-replay-sample-conf-gases rows) '(0.0 2.0))
  ;; Generic replay extraction still trains both sides, without granting
  ;; access to all completed upgrades when a unit enters vision.
  (define generic (parse-replay-owm-samples replay "test" 'ladder-arena))
  (check-equal? (list->set (map owm-replay-sample-our-race generic)) (set 'Terran 'Zerg))
  (check-true (ormap positive? (map owm-replay-sample-true-upgs generic)))
  (check-true (andmap zero? (map owm-replay-sample-seen-upgs generic)))

  ;; In this PvP the bot finishes Warp Gate at 4953 and its opponent
  ;; at 5185. Neither completion grants sight of the opponent's research.
  (define-runtime-path pvp "../replays/Mothman-P-full.SC2Replay")
  (define pvp-rows
    (local-owm-samples pvp "pvp" "Mothman-P" "protoss_stalker_immortal"
                       (for/hasheqv ([f '(4954 5184 5185 7314)])
                         (values f (logged-scouting 1 1)))))
  (check-equal? (map owm-replay-sample-true-upgs pvp-rows) '(0.0 0.0 1.0 2.0))
  (check-true (andmap zero? (map owm-replay-sample-seen-upgs (take pvp-rows 2))))

  (define tuned (train-owm-state-weights generic #:epochs 1 #:init-weights initial #:output-heads heads))
  (for ([field (list owm-net-weights-w1 owm-net-weights-w2 owm-net-weights-b1 owm-net-weights-b2)])
    (check-equal? (field tuned) (field initial)))
  (for ([field (list owm-net-weights-w-skip owm-net-weights-b-out owm-net-weights-w3)])
    (define width (quotient (flvector-length (field initial)) OWM-STATE-OUT-DIM))
    (define changed
      (for/set ([v (in-flvector (field tuned))] [old (in-flvector (field initial))]
                [i (in-naturals)] #:unless (= old v))
        (quotient i width)))
    (check-equal? changed (list->set heads)))
  (check-exn #rx"Output-only" (lambda () (train-owm-state-weights generic #:output-heads heads))))
