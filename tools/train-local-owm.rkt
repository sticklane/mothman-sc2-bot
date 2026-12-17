#lang racket/base
;; Train to a separate output directory. No running bot reads this file automatically.
(require json racket/file racket/list racket/set racket/path racket/string file/sha1
         "train-owm-state-net.rkt"
         "../lib/neural/owm-training-frame.rkt"
         (only-in "../lib/neural/owm-state-net.rkt" owm-state-prediction-upgrades
                  owm-state-prediction-army-val-p50 owm-state-prediction-army-val-p80
                  OWM-MAX-PRED-UPGRADES)
         "../lib/neural/owm-state-weights.rkt")
(define (read-scouting in)
  (define source #f)
  (define inputs (make-hasheqv))
  (define legacy (make-hasheqv))
  (define (save! table frame row)
    (when (hash-has-key? table frame) (error 'read-scouting "Duplicate frame ~a" frame))
    (hash-set! table frame row))
  (for ([line (in-lines in)])
    (cond
      [(string-prefix? line "[SCBOT_OWM_INPUT]")
       (define row (line->training-frame line))
       (define version (if (string-prefix? line "[SCBOT_OWM_INPUT] v=2 ") 'recorded_v2 'recorded))
       (when (and source (not (eq? source version)))
         (error 'read-scouting "Mixed input versions in one log"))
       (set! source version)
       (save! inputs (owm-training-frame-frame row) row)]
      [(string-prefix? line "[SCBOT_OWM]")
       ;; The old upg list includes inferred upgrades. Never train on that output.
       (define m (regexp-match #px"^\\[SCBOT_OWM\\] f=(\\d+) b=(\\d+)/\\d+ g=(\\d+)/\\d+ " line))
       (unless m (error 'read-scouting "Malformed OWM observation"))
       (save! legacy (string->number (cadr m))
              (logged-scouting (string->number (caddr m)) (string->number (cadddr m))))]))
  (define frames (if (hash-empty? inputs) legacy inputs))
  (when (hash-empty? frames) (error 'read-scouting "No observations"))
  (values frames (or source 'reconstructed)))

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
(define upgrade-heads '(6))
(define army-heads '(3 4 5)) ; weighted median, upper spread and unweighted ratio

(define (visibility s)
  (cond [(positive? (owm-replay-sample-vis-army-w s)) 'visible]
        [(positive? (owm-replay-sample-retained-army-w s)) 'lost_contact]
        [else 'no_army_seen]))

;; Long games log more frames. Pair estimates on the same frames and give
;; each game one vote within the reported subset, including ties.
;; At the upper quantile a missed threat costs four times as much as
;; overestimating it by the same amount. Coverage alone rewards inflation.
(define (upper-loss estimate truth)
  (if (< estimate truth) (* 0.8 (- truth estimate)) (* 0.2 (- estimate truth))))

(define (paired-army-errors rows prior candidate [upper? #f])
  (define (mean xs) (/ (apply + xs) (length xs)))
  (define (game-error game predictor)
    (mean (for/list ([row (in-list game)])
            (define truth (owm-replay-sample-true-army-w row))
            (if upper? (upper-loss (predictor row) truth) (abs (- (predictor row) truth))))))
  (define games (group-by owm-replay-sample-game-id rows))
  (define before (for/list ([game games]) (game-error game prior)))
  (define after (for/list ([game games]) (game-error game candidate)))
  (define changes (map - after before))
  (hasheq 'games (length games) 'frames (length rows)
          'visible_above_tracker
          (for/sum ([row (in-list rows)])
            (if (> (owm-replay-sample-vis-army-w row) (owm-replay-sample-true-army-w row)) 1 0))
          (if upper? 'prior_pinball_loss 'prior_mae) (mean before)
          (if upper? 'candidate_pinball_loss 'candidate_mae) (mean after)
          'improved (count negative? changes) 'worse (count positive? changes)
          'unchanged (count zero? changes)))

;; Validate metadata across both splits before excluding reserved files.
(define (split-records records development?)
  (define seen (mutable-set))
  (define groups (make-hash))
  (for/list ([record records]
             #:do [(define key (hash-ref record 'sha))
                   (define opponent (string-foldcase (string-trim (hash-ref record 'opponent))))
                   (define held? (hash-ref record 'held_out))
                   (unless (and (boolean? held?) (non-empty-string? opponent)
                                (equal? (hash-ref! groups opponent (lambda () held?)) held?)
                                (not (set-member? seen key)))
                     (error 'split-records "Replay overlap or mixed opponent split: ~a" key))
                   (set-add! seen key)]
             #:unless (and development? held?))
    (hash-set record 'opponent opponent)))

;; Compare the evidence available to the bot with replay labels only after
;; prediction. A zero count before any research and a missed upgrade call
;; for different corrections, even when both inputs contain zero upgrades.
(define (upgrade-evidence row)
  (define seen (owm-replay-sample-seen-upgs row))
  (define done (owm-replay-sample-true-upgs row))
  ;; The tracker label saturates at the decoder limit. Beyond it we
  ;; cannot distinguish an exact count from an overcount.
  (cond [(>= done OWM-MAX-PRED-UPGRADES) 'label_capped]
        [(> seen done) 'above_tracker]
        [(zero? done) 'none_completed]
        [(zero? seen) 'none_seen]
        [(< seen done) 'partly_seen]
        [else 'count_matches]))

(define (upgrade-errors rows estimate)
  ;; Give each game one vote as well as reporting error per logged frame.
  (define (mean xs) (/ (apply + xs) (length xs)))
  (define game-errors
    (for/list ([game (in-list (group-by owm-replay-sample-game-id rows))])
      (for/list ([row (in-list game)])
        (abs (- (estimate row) (owm-replay-sample-true-upgs row))))))
  (hasheq 'frame_mae (mean (append* game-errors))
          'game_mae (mean (map mean game-errors))))

(module+ main
  (require racket/cmdline)
  (define army? #f)
  (define spread-only? #f)
  (define recorded-only? #f)
  (define v2-only? #f)
  (define-values (manifest destination)
    (command-line
     #:once-each
     [("--army-cross-validation") "Score army estimates on training opponents only, using v2 observations"
                                   (set! army? #t)
                                   (set! recorded-only? #t)
                                   (set! v2-only? #t)]
     [("--spread-only") "With --army-cross-validation, freeze the median and tune only upper spread"
                       (set! spread-only? #t)]
     [("--recorded-only") "Train and score only on inputs recorded by the running bot"
                          (set! recorded-only? #t)]
     [("--recorded-v2-only") "Exclude old upgrade counts and reconstructed observations"
                             (set! recorded-only? #t)
                             (set! v2-only? #t)]
     #:args (manifest destination)
     (values manifest destination)))
  (when (and spread-only? (not army?))
    (error 'train-local-owm "--spread-only requires --army-cross-validation"))
  (define heads (cond [spread-only? '(4)] [army? army-heads] [else upgrade-heads]))
  (define all-records (call-with-input-file manifest read-json))
  (define records (split-records all-records army?))
  (define games (make-hash))
  (define sources (make-hash))
  (define bots (make-hash))
  (define opponents (make-hash))
  (for ([r records])
    (define path (string->path (hash-ref r 'path)))
    (define key (hash-ref r 'sha))
    (define opponent (hash-ref r 'opponent))
    (define held? (hash-ref r 'held_out))
    (unless (equal? (bytes->hex-string (call-with-input-file path sha256-bytes)) key)
      (error 'train-local-owm "Changed replay: ~a" key))
    (define bot (hash-ref r 'bot))
    (define id (string-append "local:" key))
    (define-values (frames source) (load-observations path bot (hash-ref r 'log_sha)))
    (when (and (or (not recorded-only?) (not (eq? source 'reconstructed)))
               (or (not v2-only?) (eq? source 'recorded_v2)))
      (define samples (local-owm-samples path id bot opponent frames))
      (unless (pair? samples) (error 'train-local-owm "Cannot parse ~a" path))
      (hash-set! bots id bot)
      (hash-set! opponents id opponent)
      (hash-set! sources id (symbol->string source))
      (hash-update! games held? (lambda (v) (cons samples v)) '())))
  (unless (and (or army? (hash-has-key? games #t)) (hash-has-key? games #f))
    (error 'train-local-owm "Need separate training and validation opponents"))
  (define train (append* (hash-ref games #f)))
  (define validation (append* (hash-ref games #t '())))
  (if army?
      (printf "Cross-validating army estimates on ~a training windows.\n" (length train))
      (printf "Training on ~a windows. Holding out ~a.\n" (length train) (length validation)))
  (flush-output)
  (define (fit rows)
    (train-owm-state-weights rows #:epochs 4 #:lr 0.00015 #:l2 0.00060
                             #:init-weights initial #:output-heads heads))
  (define next (and (not army?) (fit train)))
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
  (define (upgrade-report pool candidate)
    (define source (group-label sources))
    (define (errors rows predictor)
      (upgrade-errors rows (compose owm-state-prediction-upgrades predictor)))
    (for/hasheq ([subset (in-list (group-by source pool))])
      (values (source (car subset))
              (for/hasheq ([rows (in-list (group-by upgrade-evidence subset))])
                (values (upgrade-evidence (car rows))
                        (hasheq 'n (length rows)
                                'games (length (group-by owm-replay-sample-game-id rows))
                                'opponents (length (group-by opponent-of rows))
                                'prior (errors rows (predict initial))
                                'candidate (errors rows candidate)))))))
  (define folds (group-by opponent-of train))
  (when (and army? (null? (cdr folds)))
    (error 'train-local-owm "Need two training opponents with recorded v2 observations"))
  (define cross-validation
    (and (pair? (cdr folds))
         (let ()
           (define predictors
             (for/hasheq ([fold (in-list folds)])
               (define target (opponent-of (car fold)))
               (define subset (filter (lambda (s) (not (eq? (opponent-of s) target))) train))
               (values target (predict (fit subset)))))
           (define (held-pred s) ((hash-ref predictors (opponent-of s)) s))
           (define (army-report rows)
             (define (score field upper?)
               (paired-army-errors rows (compose field (predict initial))
                                   (compose field held-pred) upper?))
             (hasheq 'median (score owm-state-prediction-army-val-p50 #f)
                     'upper (score owm-state-prediction-army-val-p80 #t)))
           (define (by key rows report)
             (for/hasheq ([group (in-list (group-by key rows))])
               (values (key (car group)) (report group))))
           (if army?
               (hasheq 'overall (compare train held-pred)
                       'by_visibility (breakdown visibility train held-pred)
                       'by_matchup (breakdown matchup train held-pred)
                       'paired (army-report train)
                       'paired_by_visibility (by visibility train army-report)
                       'by_opponent (by opponent-of train army-report)
                       'paired_by_matchup (by matchup train
                                              (lambda (rows) (by visibility rows army-report))))
               (hasheq 'overall (compare train held-pred)
                       'by_input_source (breakdown (group-label sources) train held-pred)
                       'by_upgrade_evidence (upgrade-report train held-pred)
                       'by_matchup (breakdown matchup train held-pred)
                       'by_opponent (breakdown opponent-of train held-pred))))))
  (define metrics
    (if army?
        (hasheq 'scope "development only" 'recorded_v2_only #t
                'tuned_outputs (if spread-only? '("army_p80_spread")
                                   '("army_p50" "army_p80_spread" "army_unweighted_ratio"))
                'train_games (length (hash-ref games #f))
                'excluded_training_games (- (length records) (hash-count sources))
                'reserved_records_skipped (- (length all-records) (length records))
                'leave_one_training_opponent_out cross-validation)
        (hasheq 'train_games (length (hash-ref games #f))
                'held_out_games (length (hash-ref games #t))
                'held_out_opponents (sort (remove-duplicates (map (compose symbol->string opponent-of)
                                                                  validation)) string<?)
                'recorded_only recorded-only?
                'recorded_v2_only v2-only?
                'excluded_games (- (length records) (hash-count sources))
                'validation (compare validation)
                'leave_one_training_opponent_out cross-validation
                'upgrade_labels "tracker-research-v2"
                'tuned_outputs '("upgrades")
                'perspective "local bot at logged observation frames"
                'by_input_source (breakdown (group-label sources))
                'by_upgrade_evidence (upgrade-report validation (predict next))
                'by_enemy (breakdown owm-replay-sample-enemy-race)
                'by_matchup (breakdown matchup)
                'by_bot (breakdown (group-label bots))
                'by_opponent (breakdown opponent-of)
                'by_visibility (breakdown visibility))))
  (make-directory* destination)
  (call-with-output-file (build-path destination "metrics.json")
    (lambda (p) (write-json metrics p)))
  (when next
    (write-owm-state-weights-file! (build-path destination "candidate.rkt") next
                                 "Local opponent holdout experiment. Evaluate before promotion.")))

(module+ test
  (require rackunit racket/runtime-path racket/flonum)
  (define-runtime-path replay "../replays/Mothman-T-full.SC2Replay")
  (define line "[SCBOT_OWM] f=896 b=1/2 g=0/3 w=18/0 inc=0M/0G prod=() upg=() units=()\n")
  (define-values (frames legacy-source)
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
  (define-values (joined source) (read-scouting (open-input-string (string-append line input-line))))
  (check-equal? legacy-source 'reconstructed)
  (check-equal? source 'recorded_v2)
  (define prior-line (string-replace input-line "v=2 " "v=1 "))
  (define-values (before old-source) (read-scouting (open-input-string prior-line)))
  (check-equal? old-source 'recorded)
  (check-equal? before joined)
  (check-exn #rx"Mixed input versions"
             (lambda () (read-scouting (open-input-string (string-append prior-line "\n" input-line)))))
  (check-exn exn:fail? (lambda () (line->training-frame (string-replace input-line "v=2 " "v=3 "))))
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

  (define (sample id seen done)
    (struct-copy owm-replay-sample (car pvp-rows)
                 [game-id id] [seen-upgs seen] [true-upgs done]))
  (check-equal? (map upgrade-evidence
                     (list (sample "a" 0 0) (sample "a" 0 2) (sample "a" 1 2)
                           (sample "b" 2 2) (sample "b" 3 2)))
                '(none_completed none_seen partly_seen count_matches above_tracker))
  (for ([seen '(8.0 9.0 11.0)])
    (check-equal? (upgrade-evidence (sample "late" seen 9.0)) 'label_capped))
  (check-equal? (upgrade-errors (list (sample "a" 0 1) (sample "a" 0 1) (sample "b" 0 4))
                                owm-replay-sample-seen-upgs)
                (hasheq 'frame_mae 2 'game_mae 5/2))

  (define dev (hasheq 'opponent "example" 'held_out #f 'sha "a"))
  (define reserved (hasheq 'opponent "reserved" 'held_out #t 'sha "b"))
  (check-equal? (split-records (list dev reserved) #t) (list dev))
  (check-equal? (split-records (list dev reserved) #f) (list dev reserved))
  (for ([bad (list (hash-set reserved 'sha "a") (hash-set reserved 'opponent " Example ")
                   (hash-set reserved 'held_out 'unknown))])
    (check-exn #rx"overlap" (lambda () (split-records (list dev bad) #t))))
  (define (army-row id value seen retained)
    (struct-copy owm-replay-sample recorded
                 [game-id id] [true-army-w value] [vis-army-w seen] [retained-army-w retained]))
  (define contacts (list (army-row "a" 1 0 0) (army-row "a" 3 0 1)
                         (army-row "b" 8 9 1) (army-row "c" 3 3 0)))
  (check-equal? (map visibility contacts) '(no_army_seen lost_contact visible visible))
  (check-equal? (paired-army-errors contacts (lambda (_) 0) (lambda (_) 6))
                (hasheq 'games 3 'frames 4 'prior_mae 13/3 'candidate_mae 3
                        'visible_above_tracker 1 'improved 1 'worse 1 'unchanged 1))

  (check-= (upper-loss 5 10) 4 1e-8)
  (check-= (upper-loss 15 10) 1 1e-8)
  (define upper (paired-army-errors contacts (lambda (_) 0) (lambda (_) 6) #t))
  (check-= (hash-ref upper 'candidate_pinball_loss) 1.0 1e-8)
  (check-equal? (hash-ref upper 'improved) 3)
  (for ([heads (in-list (list upgrade-heads army-heads '(4)))])
    (define tuned (train-owm-state-weights generic #:epochs 1 #:init-weights initial #:output-heads heads))
    (for ([field (list owm-net-weights-w1 owm-net-weights-w2 owm-net-weights-b1 owm-net-weights-b2)])
      (check-equal? (field tuned) (field initial)))
    (for ([field (list owm-net-weights-w-skip owm-net-weights-b-out owm-net-weights-w3)])
      (define width (quotient (flvector-length (field initial)) OWM-STATE-OUT-DIM))
      (define changed
        (for/set ([v (in-flvector (field tuned))] [old (in-flvector (field initial))]
                  [i (in-naturals)] #:unless (= old v))
          (quotient i width)))
      (check-equal? changed (list->set heads))))
  (check-exn #rx"Output-only" (lambda () (train-owm-state-weights generic #:output-heads upgrade-heads))))
