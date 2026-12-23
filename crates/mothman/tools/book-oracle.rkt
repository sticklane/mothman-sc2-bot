#lang racket/base

(require json
         racket/list
         racket/match
         "../../../builds/evaluator.rkt"
         "../../../builds/registry.rkt"
         "../../../builds/schema.rkt")

(define (json-option symbol)
  (if symbol (symbol->string symbol) 'null))

(define (opponent book)
  (case (string-ref (symbol->string (bo-playbook-matchup book)) 2)
    [(#\Z) 'Zerg]
    [(#\T) 'Terran]
    [(#\P) 'Protoss]
    [(#\X) 'Unknown]))

(define (world-for book prefix frame mode)
  (define race (bo-playbook-race book))
  (define hall (case race [(Zerg) 'hatchery] [(Terran) 'command-center] [(Protoss) 'nexus]))
  (define ready (make-hasheq (list (cons hall 1))))
  (define total (hash-copy ready))
  (define live (make-hasheq (if (eq? race 'Zerg) '((overlord . 1)) '())))
  (define produced (make-hasheq))
  (define researched '())
  (define pending '())
  (define ready-bases 1)
  (define total-bases 1)
  (define (credit! counts target amount)
    (hash-set! counts target (max amount (hash-ref counts target 0))))
  (for ([step (in-list (take (bo-playbook-steps book) prefix))]
        [index (in-naturals)])
    (define target (bo-step-target-sym step))
    (define amount (bo-step-target-count step))
    (define completed?
      (case mode [(ready lost) #t] [(mixed) (even? index)] [else #f]))
    (case (bo-step-kind step)
      [(build expand addon)
       (credit! total target amount)
       (when completed? (credit! ready target amount))
       (when (eq? (bo-step-kind step) 'expand)
         (set! total-bases (max amount total-bases))
         (when completed? (set! ready-bases (max amount ready-bases))))]
      [(research)
       (if completed?
           (set! researched (cons target researched))
           (set! pending (cons target pending)))]
      [(morph train)
       (cond
         [(memq target '(lair hive greater-spire orbital-command planetary-fortress))
          (credit! total target amount)
          (when completed? (credit! ready target amount))]
         [else
          (credit! produced target amount)
          (unless (eq? mode 'lost) (credit! live target amount))])]))
  (define supply (+ 12 (* 3 prefix)))
  (bo-eval-world race (opponent book) frame (+ 50 (* 21 prefix)) (* 18 prefix)
                 supply (+ supply 8) (+ 12 prefix) ready-bases total-bases
                 ready total live produced (remove-duplicates researched)
                 (remove-duplicates pending) (not (memq mode '(unsafe blocked)))))

(define scout-keys
  '(enemy_worker_rush enemy_early_pool enemy_proxy_or_missing_prod enemy_cannon_rush
    enemy_one_base_allin enemy_one_base_double_gas natural_blocked enemy_air_or_cloak_tech))

(define (make-scouts flags)
  (define enabled (map (lambda (key) (and (memq key flags) #t)) scout-keys))
  (define scouts (apply bo-scout-signals (take enabled 7)))
  (register-bo-scout-air-or-cloak-tech! scouts (last enabled)))

(define (scouts->json scouts flags)
  (if scouts
      (for/hasheq ([key (in-list scout-keys)])
        (values key (and (memq key flags) #t)))
      'null))

(define (world->json world)
  (match-define
    (bo-eval-world _ _ frame minerals gas supply cap workers ready-bases total-bases
                   ready-buildings total-buildings live-units produced-units researched pending safe?)
    world)
  (hasheq 'frame frame 'minerals minerals 'gas gas 'supply_used supply 'supply_cap cap
          'workers workers 'ready_bases ready-bases 'total_bases total-bases
          'ready_buildings ready-buildings 'total_buildings total-buildings
          'live_units live-units 'produced_units produced-units
          'researched_upgrades (map symbol->string researched)
          'pending_upgrades (map symbol->string pending) 'natural_safe safe?))

(provide front->json make-scouts scout-keys opponent)

(define (front->json front)
  (hasheq 'active_id (symbol->string (bo-playbook-id (bo-front-result-active-playbook front)))
          'branch_reason (json-option (bo-front-result-branched-reason front))
          'forced_posture (json-option (bo-front-result-forced-posture front))
          'handoff (bo-front-result-handoff-active? front)
          'steps (map bo-step-index (bo-front-result-frontier-steps front))
          'gas_pull (bo-front-result-active-gas-pull-count front)))

(define (emit book label world [flags '()])
  (define scouts (and flags (make-scouts flags)))
  (define front (evaluate-bo-step-front book world scouts))
  (write-json
   (hasheq 'id (symbol->string (bo-playbook-id book))
           'label label
           'world (world->json world)
           'scouts (scouts->json scouts flags)
           'front (front->json front)
           'readiness
           (for/list ([step (in-list (bo-playbook-steps book))])
             (list (and (bo-step-trigger-ready? step world) #t)
                   (and (bo-step-prereqs-ready? step world) #t)))))
  (newline))

(module+ main
  (for ([book (in-list ALL-PLAYBOOKS)])
    (emit book "spawn without scout data" (world-for book 0 0 'ready) #f)
    (for* ([prefix (in-range (add1 (length (bo-playbook-steps book))))]
           [mode (in-list '(ready mixed lost))])
      (emit book (format "~a prefix ~a" mode prefix)
            (world-for book prefix (+ 225 (* 222 prefix)) mode)))
    (for* ([frame (in-list '(2016 2687 2688 4704 6720))]
           [flags (in-list (cons '() (append (map list scout-keys) (list scout-keys))))])
      (define mode (cond [(memq 'natural_blocked flags) 'blocked]
                         [(memq 'enemy_proxy_or_missing_prod flags) 'unsafe]
                         [else 'ready]))
      (emit book (format "scouts at ~a ~a" frame flags)
            (world-for book 0 frame mode) flags))
    (emit book "unsafe natural with quiet scout data" (world-for book 0 3500 'unsafe))
    (define cheese (bo-playbook-cheese-meta book))
    (when cheese
      (define boundary (inexact->exact (ceiling (* 22.4 (bo-cheese-meta-fallback-macro-sec cheese)))))
      (for ([delta (in-list '(-1 0 1))])
        (emit book (format "fallback offset ~a" delta)
              (world-for book 0 (+ boundary delta) 'ready)
              '(enemy_worker_rush enemy_air_or_cloak_tech))))))
