#lang racket/base

;; Read the production expressions as data. Never evaluate a source file.
(require racket/file racket/list racket/path racket/match racket/runtime-path racket/string racket/system)

(define-runtime-path registry "../../lib/tactics/squad-registry.rkt")
(define-runtime-path model "Squad.lean")

(define (unique form? tree)
  (define (walk x)
    (cond [(form? x) (list x)]
          [(pair? x) (append (walk (car x)) (walk (cdr x)))]
          [else '()]))
  (match (walk tree)
    [(list found) found]
    [xs (error 'registry "expected one definition, found ~a" (length xs))]))

(define (head? prefix)
  (lambda (x) (and (pair? x) (eq? (car x) (car prefix))
                   (pair? (cdr x)) (eq? (cadr x) (cadr prefix)))))

(define forms
  (call-with-input-file registry
    (lambda (in)
      (read-line in) ; #lang racket/base
      (for/list ([x (in-port read in)]) x))))
(define dispatch
  (unique (head? '(case prev-state)) (unique (head? '(define next-state)) forms)))
(define defense
  (match (unique (head? '(define defend-outnumbered-next-state)) forms)
    [`(define defend-outnumbered-next-state (if ,_ ',yes ',no))
     (format "(if i.defensiveStage then .~a else .~a)" yes no)]))

;; Each atom represents the truth value of the entire test, including
;; clocks and spatial tests. Repeated tests must use the same field.
(define atoms
  (hash 'eff-stealth-blocked? "stealthBlocked"
        'any-negative-slope-breakoff? "losingGround"
        '(fl> entrenched-min-dist entrenched-req-clear) "outsideSiege"
        'prev-active? "previous"
        'cohort-retreat-eligible? "eligible"
        'escaped-cleanly? "escaped"
        'pooled-recovered? "recovered"
        '(< frame prev-min-until) "beforeMinimum"
        '(fl<= vanguard-enemy-dist prev-clear-r) "nearby"
        'cohort-losing-siege-charge? "losingCharge"
        'cohort-parity-collapse? "collapse"
        '(and (eq? sid 'home-defense) home-def-trickle-muster-hold?
              (not (eq? prev-state 'commit))
              (fl< raw-squad-val EARLY-WIPE-MIN-START-VAL)) "smallDefense"
        'pulling-back-to-linkup? "linkup"
        '(and vanguard-pullback-to-reinforce? (not close-lethal-retreat?)
              (>= dwell req-commit-dwell)) "pullback"
        'early-wipe-disengage-active? "wipe"
        'defend-outnumbered-disengage? "outnumbered"
        'cohort-retreat-latched? "withdrawal"
        '(eq? eff-rec 'commit) "wantsCommit"
        'fortified-redirect-xy "alternate"
        'onbase-tank-sync-muster-hold? "mustAssemble"
        'caster-retreat-latched? "casterRetreat"))

(define (guard x)
  (match x
    [(? (lambda (e) (hash-has-key? atoms e))) (string-append "i." (hash-ref atoms x))]
    [`(and ,xs ...) (string-append "(" (string-join (map guard xs) " && ") ")")]
    [`(or ,xs ...) (string-append "(" (string-join (map guard xs) " || ") ")")]
    ['redirect-clear? "(redirectClear i)"]
    [`(not ,v) (string-append "!" (guard v))]
    [_ (error 'registry "unmodeled priority guard ~s" x)]))

(define (result x)
  (match x
    [`(quote ,s) (format ".~a" s)]
    ['defend-outnumbered-next-state defense]
    [_ (error 'registry "unmodeled result ~s" x)]))

;; Stop at the first ordinary rule after the withdrawal and redirect rules.
;; Any mode is possible below this cut. Fail on an unfamiliar prefix.
(define (arm x)
  (match-define (list (list mode) _ ... (list 'cond clauses ...)) x)
  (define (cut? c)
    (match (car c)
      ['inner-regroup-parity-hold? (not (eq? mode 'commit))]
      [`(or (and tank-line-suicide-hold? . ,_) . ,_) (eq? mode 'commit)]
      [_ #f]))
  (define-values (rules rest) (splitf-at clauses (lambda (c) (not (cut? c)))))
  (unless (pair? rest) (error 'registry "missing fallback for ~a" mode))
  (string-append
   (format "  | .~a =>\n" mode)
   (apply string-append
          (for/list ([r rules])
            (match-define (list condition destination) r)
            (format "    if ~a then ~a else\n" (guard condition) (result destination))))
   "    i.fallback\n"))

(match-define (list 'case 'prev-state arms ... '(else 'stage)) dispatch)
(match-define (list 'define 'redirect-clear? redirect)
  (unique (head? '(define redirect-clear?)) forms))
;; Model the latch result. Its persisted timer and the spatial predicates
;; that feed the next call are external inputs, checked in the registry test.
(match-define
  `(define cohort-retreat-latched?
     (let* (,_ ... (stay? ,stay) (enter? ,enter))
       (cond [stay? #t] [enter? (hash-set! . ,_) #t] [else (hash-remove! . ,_) #f])))
  (unique (head? '(define cohort-retreat-latched?)) forms))
(define generated
  (string-append (format "def redirectClear (i : Inputs) : Bool :=\n  ~a\n\n" (guard redirect))
                 (format "def latched (i : Inputs) : Bool :=\n  ~a ||\n  ~a\n\n" (guard stay) (guard enter))
                 "def step (s : Mode) (i : Inputs) : Mode :=\n  match s with\n"
                 (apply string-append (map arm arms))))
(define source (file->string model))
(match-define (list before body) (string-split source "-- BEGIN registry\n" #:trim? #f))
(match-define (list old after) (string-split body "-- END registry\n" #:trim? #f))
(match (vector->list (current-command-line-arguments))
  ['("--refresh")
   (display-to-file (string-append before "-- BEGIN registry\n" generated "-- END registry\n" after)
                    model #:exists 'truncate/replace)]
  ['()
   (unless (equal? old generated)
     (error 'registry "stale model, run racket tools/verification/check-squad.rkt --refresh and review"))
   (parameterize ([current-directory (path-only model)])
     (define lean (find-executable-path "lean"))
     (unless lean (error 'registry "Lean 4 is required, see README.md"))
     (unless (system* lean "-DwarningAsError=true" "Squad.lean") (exit 1))
     (displayln "Registry projection matches. Lean checked the squad contracts."))]
  [_ (error 'registry "expected no options or --refresh")])
