#lang racket/base
;; Train to a separate output directory. No running bot reads this file automatically.
(require json racket/file racket/list racket/set racket/path file/sha1
         "train-owm-state-net.rkt"
         "../lib/neural/owm-state-weights.rkt")
(module+ main
  (define args (current-command-line-arguments))
  (define records (call-with-input-file (vector-ref args 0) read-json))
  (define destination (vector-ref args 1))
  (define initial
    (owm-net-weights OWM-STATE-W-SKIP OWM-STATE-B-OUT OWM-STATE-W1 OWM-STATE-B1
                     OWM-STATE-W2 OWM-STATE-B2 OWM-STATE-W3))
  (define seen (mutable-set))
  (define groups (make-hash))
  (define games (make-hash))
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
    (define samples (parse-replay-owm-samples path (string-append "local:" key) 'ladder-arena))
    (unless (pair? samples) (error 'train-local-owm "Cannot parse ~a" path))
    (hash-update! games held? (lambda (v) (cons samples v)) '()))
  (define train (append* (hash-ref games #f)))
  (define validation (append* (hash-ref games #t)))
  (printf "Training on ~a windows. Holding out ~a.\n" (length train) (length validation))
  (flush-output)
  (define next
    (train-owm-state-weights train #:epochs 4 #:lr 0.00015 #:l2 0.00060 #:init-weights initial))
  (define (score rows weights)
    (evaluate-owm-dataset-metrics rows (lambda (s) (evaluate-sample-with-weights s weights))))
  (define (compare rows)
    (hasheq 'n (length rows) 'prior (score rows initial) 'candidate (score rows next)))
  (define metrics
    (hasheq 'train_games (length (hash-ref games #f))
            'held_out_games (length (hash-ref games #t))
            'held_out_opponents (sort (for/list ([(o test?) (in-hash groups)] #:when test?) o) string<?)
            'validation (compare validation)
            'by_enemy (for/hasheq ([rows (in-list (group-by owm-replay-sample-enemy-race validation))])
                        (values (owm-replay-sample-enemy-race (car rows)) (compare rows)))))
  (make-directory* destination)
  (call-with-output-file (build-path destination "metrics.json")
    (lambda (p) (write-json metrics p)))
  (write-owm-state-weights-file! (build-path destination "candidate.rkt") next
                                 "Local opponent holdout experiment. Evaluate before promotion."))
