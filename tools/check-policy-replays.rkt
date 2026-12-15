#lang racket/base
;; Compare two fixed policies on pro actions without fitting critics on the
;; evaluation replays. Each game gets one vote even when its players contribute
;; different numbers of windows, or the same replay is archived twice.
(require file/sha1 json racket/cmdline racket/list racket/string
         "rl-pro-tactics-scorer.rkt")

(define (replays dir)
  (for/hash ([path (in-directory dir)]
             #:when (and (file-exists? path) (string-suffix? (path->string path) ".SC2Replay")))
    (values (bytes->hex-string (call-with-input-file path sha256-bytes)) path)))

(define (evaluation-files training evaluation)
  (define train (replays training))
  (define test (replays evaluation))
  (when (or (hash-empty? train) (hash-empty? test))
    (error 'evaluation-files "Both directories must contain replays"))
  (for ([sha (in-hash-keys test)])
    (when (hash-has-key? train sha)
      (error 'evaluation-files "Replay in both directories: ~a" sha)))
  (for/list ([sha (in-list (sort (hash-keys test) string<?))])
    (cons sha (hash-ref test sha))))

(define (load-policy path)
  (define (weight key) (dynamic-require path key))
  (rl-cortex-model "candidate" (weight 'GOAL-W-PRIOR) (weight 'GOAL-B-PRIOR)
                   (weight 'GOAL-W1) (weight 'GOAL-B1) (weight 'GOAL-W2)
                   (weight 'GOAL-B2) (weight 'GOAL-W3) (weight 'GOAL-B3)))

(define (compare before after files)
  (define-values (specs _meta _live?) (load-pro-deep-specs))
  (define rows
    (append*
     (for/list ([entry (in-list files)] [id (in-naturals)])
       (define ws (parse-replay-rl-trajectories (cdr entry) id 'pro-corpus specs))
       (unless (pair? ws) (error 'compare "No trajectories for ~a" (cdr entry)))
       ;; Score observed behavior, without the advantage-weighted targets.
       (for/list ([w (in-list ws)])
         (struct-copy rl-trajectory-window w [y-rl (rl-trajectory-window-y-beh w)])))))
  (define (loss policy ws) (evaluate-awr-bce-loss policy ws #:use-awr? #f))
  (define (summary windows)
    (define games (group-by rl-trajectory-window-replay-id windows))
    (define a (map (lambda (g) (loss before g)) games))
    (define b (map (lambda (g) (loss after g)) games))
    (define n (length games))
    (hasheq 'games n 'windows (length windows)
            'improved (count < b a) 'worse (count > b a)
            'current_bce (/ (apply + a) n) 'candidate_bce (/ (apply + b) n)))
  (define ids (list->vector (map (lambda (entry) (string->symbol (car entry))) files)))
  (define (game-key w) (vector-ref ids (rl-trajectory-window-replay-id w)))
  (define (matchup w) (string->symbol (rl-trajectory-window-matchup-str w)))
  (define (groups key [pool rows] [report summary])
    (for/hasheq ([group (in-list (group-by key pool))])
      (values (key (car group)) (report group))))
  (hasheq 'metric "Mean per-game binary cross-entropy against reconstructed actions. Lower is closer."
          'overall (summary rows)
          'by_matchup (groups matchup)
          'situations_by_matchup
          (groups matchup rows (lambda (pool) (groups rl-trajectory-window-situation-sym pool)))
          'by_race (groups rl-trajectory-window-race-sym)
          'by_situation (groups rl-trajectory-window-situation-sym)
          'by_replay (groups game-key)))

(module+ main
  (command-line
   #:args (weights training evaluation)
   (define files (evaluation-files training evaluation))
   (write-json (compare (make-live-trained-rl-model) (load-policy (path->complete-path weights)) files))
   (newline)))

(module+ test
  (require rackunit racket/file racket/runtime-path)
  (define-runtime-path games "../replays")
  (define-runtime-path live "../lib/neural/goal-cortex-weights.rkt")
  (define root (make-temporary-file "policy-check-~a" 'directory))
  (dynamic-wind
    void
    (lambda ()
      (define corpus (build-path root "corpus"))
      (define test (build-path root "test"))
      (make-directory corpus)
      (make-directory test)
      (check-exn #rx"must contain" (lambda () (evaluation-files corpus test)))
      (define p (build-path games "Mothman-P-full.SC2Replay"))
      (copy-file p (build-path corpus "p.SC2Replay"))
      (copy-file p (build-path test "renamed.SC2Replay"))
      (check-exn #rx"both directories" (lambda () (evaluation-files corpus test)))
      (delete-file (build-path test "renamed.SC2Replay"))
      (for ([name '("a.SC2Replay" "b.SC2Replay")])
        (copy-file (build-path games "Mothman-Z-full.SC2Replay") (build-path test name)))
      (define result (compare (make-live-trained-rl-model) (load-policy live)
                              (evaluation-files corpus test)))
      (define overall (hash-ref result 'overall))
      (check-equal? (hash-ref overall 'games) 1)
      (check-equal? (hash-ref overall 'improved) 0)
      (check-equal? (hash-ref overall 'worse) 0)
      (check-equal? (hash-count (hash-ref result 'by_matchup)) 2)
      (for ([(key report) (in-hash (hash-ref result 'by_matchup))])
        (define buckets (hash-ref (hash-ref result 'situations_by_matchup) key))
        (check-equal? (for/sum ([v (in-hash-values buckets)]) (hash-ref v 'windows))
                      (hash-ref report 'windows)))
      (check-not-exn (lambda () (jsexpr->string result))))
    (lambda () (delete-directory/files root))))
