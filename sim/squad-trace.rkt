#lang racket/base
;; Optional local match diagnostics. Never feed outcomes back into the current game.
(require json racket/list racket/match
         "../lib/perception/frame-perception.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/tactics/tactics-types.rkt"
         "../lib/sc2-protobuf-ws.rkt"
         (only-in "../lib/tactics/combat-sim.rkt" SIM-ENGAGE-HORIZON-TILES)
         (only-in "../lib/pro-corpus-data.rkt" SC2-SCENARIO-FRAMES-PER-SEC))
(provide make-squad-trace squad-observer trace-pending? finish-squad-frame!)

;; Measurement interval only. Round up so an observation never covers less than 8s.
(define interval (inexact->exact (ceiling (* 8 SC2-SCENARIO-FRAMES-PER-SEC))))
(struct window (id frame ally enemy dead))
(struct trace (port orders next last active pending previous) #:mutable)
(define (make-squad-trace [out (current-error-port)] #:orders [orders #f])
  (trace out orders 0 -1 (make-hash) '() '()))
(define (trace-pending? t) (pair? (trace-pending t)))
(define (emit! t entry)
  (fprintf (trace-port t) "[SCBOT_SQUAD] ~a\n" (jsexpr->string entry))
  (flush-output (trace-port t)))

(define (visible? u)
  (and u (equal? (hash-ref u 'display-type 1) 1)
       (not (hash-ref u 'snapshot? #f)) (not (hash-ref u 'is-shimmer? #f))
       (not (hash-ref u 'is-hallucination #f)) (not (hash-ref u 'hallucination #f))))
(define (units tags index)
  (for/list ([tag (in-list tags)]
             #:do [(define u (hash-ref index tag #f))]
             #:when (visible? u))
    (hasheq 'tag tag 'type (format "~a" (hash-ref u 'type 'unknown))
            'order (hash-ref u 'order-ability-id 0) 'target (hash-ref u 'order-target-id 0)
            'hp (fp-unit-total-hp u) 'energy (hash-ref u 'energy 0)
            'x (hash-ref u 'x) 'y (hash-ref u 'y))))
;; Orders are the current observation, before this frame's commands.
(define (order-details u)
  (hasheq 'cooldown (hash-ref u 'weapon-cooldown-frames #f)
          'engaged (hash-ref u 'engaged-target-tag 0)
          'orders
          (for/list ([o (in-list (hash-ref u 'orders '()))])
            (define x (hash-ref o 'target-x #f))
            (define y (hash-ref o 'target-y #f))
            (hasheq 'ability (hash-ref o 'ability-id) 'target (hash-ref o 'target-id 0)
                    'point (and x y (list x y))))))
(define (forecast v)
  (and v (hasheq 'action (symbol->string (sim-verdict-recommended-action v))
                 'commit (sim-verdict-commit-net-delta v)
                 'retreat (sim-verdict-retreat-net-delta v)
                 'surviving_value (sim-verdict-surviving-value-frac v)
                 'stealth (sim-verdict-blocked-by-stealth? v))))

(define (command actors cmd result)
  (define (record tags ability queue point target)
    (define ours (filter (lambda (tag) (hash-has-key? actors tag)) tags))
    (and (pair? ours) (hasheq 'tags ours 'ability ability 'queue queue
                              'point point 'target target)))
  (define (planned tags ability queue kind x y tag)
    (record tags ability queue (and (eq? kind 'point) (list x y))
            (and (eq? kind 'unit) tag)))
  (match cmd
    [(intent-cmd source priority group tags ability kind x y tag q _)
     (define row (planned tags ability q kind x y tag))
     (and row (hash-set* row 'source (format "~a" source) 'priority priority
                         'group (format "~a" group)))]
    [(fairplay-unit-cmd ability kind x y tag tags q)
     (planned tags ability q kind x y tag)]
    [(sc2-raw-unit-command ability pt tag tags q)
     (define row (record tags ability q
                         (and pt (list (sc2-point2d-x pt) (sc2-point2d-y pt)))
                         (and tag (positive? tag) tag)))
     (and row (hash-set row 'result result))]
    [_ #f]))

(define ((squad-observer t [marker (getenv "MOTHMAN_TRACE_PLAYABLE")])
         frame reset? fp deaths views defenders proposals admitted defense)
  ;; Only local multi-drill proxies publish this gate. Never use it for play.
  (define playable? (or (not marker) (file-exists? marker)))
  (define active (trace-active t))
  ;; Preserve unmatched opens as censored observations across drill boundaries.
  (when (or reset? (< frame (trace-last t))) (hash-clear! active) (set-trace-previous! t '()))
  (set-trace-last! t frame)
  (set-trace-pending! t '())
  (define allies (frame-perception-ally-by-tag fp))
  (define enemies (frame-perception-enemy-by-tag fp))
  (define (contacts cx cy)
    (for/list ([e (in-list (fp-grid-query-radius
                             (frame-perception-enemy-all-grid fp) cx cy SIM-ENGAGE-HORIZON-TILES))]
               #:when (and (not (fp-entry-hallucination? e)) (visible? (fp-entry-unit e))))
      (fp-entry-tag e)))
  (define (stage! event id name state ours theirs v)
    (define actors (for/hasheqv ([tag (in-list ours)]) (values tag #t)))
    (define (orders cmds) (filter-map (lambda (c) (command actors c #f)) cmds))
    (define row
      (hasheq 'event event 'id id 'frame frame 'squad (format "~a" name)
              'state (format "~a" state) 'forecast (forecast v)
              'ally (units ours allies) 'enemy (units theirs enemies)
              'proposal (orders proposals) 'admitted (orders admitted)))
    (define entry
      (if (eq? name 'worker-defense)
          (hash-set* row 'defenders defenders 'defense defense 'previous (trace-previous t))
          row))
    (set-trace-pending! t (cons (cons actors entry) (trace-pending t))))
  ;; One optional row per playable frame, even if the last squad disbands.
  ;; Keep it off the window stream so it never changes the training sample.
  (when (and playable? (trace-orders t))
    (define squads
      (for/list ([sv (in-list views)] #:when (pair? (squad-view-unit-tags sv)))
        (hasheq 'id (format "~a" (squad-view-id sv))
                'state (format "~a" (squad-view-state sv))
                'tags (squad-view-unit-tags sv))))
    (define tags (remove-duplicates (append defenders (append-map squad-view-unit-tags views))))
    (define ours (units tags allies))
    (define nearby
      (remove-duplicates
       (append-map (lambda (u) (contacts (hash-ref u 'x) (hash-ref u 'y))) ours)))
    (define actors (for/hasheqv ([tag (in-list tags)]) (values tag #t)))
    (define (orders cmds) (filter-map (lambda (c) (command actors c #f)) cmds))
    (define row
      (hasheq 'event "orders" 'frame frame 'reset reset? 'dead deaths
              'squads squads 'defenders defenders
              'ally (for/list ([u (in-list ours)])
                      (hash-set u 'observed (order-details (hash-ref allies (hash-ref u 'tag)))))
              'enemy (units nearby enemies)
              'proposal (orders proposals) 'admitted (orders admitted)))
    (set-trace-pending! t (cons (cons actors row) (trace-pending t))))
  (define (open! name state tags cx cy v)
    (define nearby (contacts cx cy))
    (when (pair? nearby)
      (define ours (filter (lambda (tag) (visible? (hash-ref allies tag #f))) tags))
      (when (pair? ours)
        (define id (add1 (trace-next t)))
        (set-trace-next! t id)
        (hash-set! active name (window id frame ours nearby (make-hasheqv)))
        (stage! "open" id name state ours nearby v))))
  ;; Capture a handoff even when the last worker leaves and no new group forms.
  ;; Keep this as context on the original window, never another training example.
  (define previous (trace-previous t))
  (define defense-window (hash-ref active 'worker-defense #f))
  (when (and playable? defense-window
             (for/or ([tag (in-list previous)]) (not (memv tag defenders))))
    (define tags (remove-duplicates (append previous defenders)))
    (define anchor (for/or ([tag (in-list tags)]) (hash-ref allies tag #f)))
    (stage! "decision" (window-id defense-window) 'worker-defense 'handoff tags
            (if anchor (contacts (hash-ref anchor 'x) (hash-ref anchor 'y))
                (window-enemy defense-window)) #f))
  (for ([name (in-list (hash-keys active))])
    (match-define (window id start ours theirs dead) (hash-ref active name))
    (for ([tag (in-list deaths)] #:when (or (memv tag ours) (memv tag theirs)))
      (hash-set! dead tag #t))
    (when (>= (- frame start) interval)
      (define close
        (hasheq 'event "close" 'id id 'frame frame 'dead (hash-keys dead)
                'ally (units ours allies) 'enemy (units theirs enemies)
                'defenders defenders))
      ;; A terminal duel observation may have no subsequent action response.
      (if playable?
          (set-trace-pending! t (cons (cons #f close) (trace-pending t)))
          (emit! t close))
      (hash-remove! active name)))
  ;; The last observation can complete a window. Unfinished windows stay
  ;; censored even if another drill starts without a runtime reset.
  (unless playable? (hash-clear! active))
  (for ([sv (in-list views)]
        #:when (and playable? (pair? (squad-view-unit-tags sv))
                    (not (hash-has-key? active (squad-view-id sv)))))
    (open! (squad-view-id sv) (squad-view-state sv) (squad-view-unit-tags sv)
           (squad-view-centroid-x sv) (squad-view-centroid-y sv) (squad-view-verdict sv)))
  (when (and playable? (pair? defenders) (not (hash-has-key? active 'worker-defense)))
    (define-values (x y n)
      (for/fold ([x 0.0] [y 0.0] [n 0]) ([tag (in-list defenders)]
                                         #:do [(define u (hash-ref allies tag #f))]
                                         #:when u)
        (values (+ x (hash-ref u 'x)) (+ y (hash-ref u 'y)) (add1 n))))
    (when (positive? n) (open! 'worker-defense 'defend defenders (/ x n) (/ y n) #f)))
  (set-trace-previous! t (if playable? defenders '())))

(define (finish-squad-frame! t sent results)
  ;; SC2 returns one status per encoded action, including camera commands.
  ;; An incomplete response cannot be aligned safely even for its first action.
  (define aligned? (= (length sent) (length results)))
  (for ([entry (in-list (reverse (trace-pending t)))])
    (match-define (cons actors row) entry)
    (cond
      [actors
       (define wire
         (filter values
                 (for/list ([c (in-list sent)] [r (if aligned? (in-list results) (in-cycle '(#f)))])
                   (command actors c r))))
       (define record (hash-set row 'wire wire))
       (cond
         [(equal? (hash-ref row 'event) "orders")
          (define out (trace-orders t))
          (write-json record out)
          (newline out)
          (flush-output out)]
         [else (emit! t record)])]
      [else (emit! t row)]))
  (set-trace-pending! t '()))

(module+ test
  (require rackunit racket/file)
  (define marker (make-temporary-file))
  (define out (open-output-string))
  (define t (make-squad-trace out))
  (define observe (squad-observer t marker))
  (define (step frame)
    (define ally (hasheq 'id 1 'type 'probe 'x 40.0 'y 40.0 'hp 40))
    (define enemy (hash-set* ally 'id 2 'type 'zergling))
    (observe frame #f (build-frame-perception frame (list ally) '() (list enemy) '())
             '() '() '(1) '() '() (hasheq)))
  (dynamic-wind
   void
   (lambda ()
     (delete-file marker)
     (step 20)
     (check-false (trace-pending? t))
     (call-with-output-file marker void)
     (step 36)
     (check-true (trace-pending? t))
     (finish-squad-frame! t '() '())
     (delete-file marker)
     (step 216)
     (check-false (trace-pending? t))
     (check-equal?
      (for/list ([line (in-lines (open-input-string (get-output-string out)))])
        (define e (string->jsexpr (substring line (string-length "[SCBOT_SQUAD] "))))
        (list (hash-ref e 'event) (hash-ref e 'frame)))
      '(("open" 36) ("close" 216))))
   (lambda () (when (file-exists? marker) (delete-file marker)))))

(module+ test
  (define log (open-output-string))
  (define detail (open-output-string))
  (define tt (make-squad-trace log #:orders detail))
  (define watch (squad-observer tt #f))
  (define fighter
    (hasheq 'id 7 'type 'stalker 'x 0.0 'y 0.0 'hp 20 'weapon-cooldown-frames 4.5
            'orders (list (hasheq 'ability-id 23 'target-id 8)
                          (hasheq 'ability-id 16 'target-x 2.0 'target-y 3.0))))
  (define threat (hash-set* fighter 'id 8 'type 'roach))
  (define view (squad-view 'home 'commit '(7) #f 0.0 0.0 2.0 #f))
  (for ([frame '(36 40)])
    (watch frame #f (build-frame-perception frame (list fighter) '() (list threat) '())
           '() (list view) '()
           (list (intent-cmd 'micro 1 'home '(7 99) 16 'point 4.0 5.0 0 #f #f))
           (list (fairplay-unit-cmd 16 'point 4.0 5.0 0 '(7) #f)) (hasheq))
    (finish-squad-frame!
     tt (list (sc2-raw-camera-move 0 0 0)
              (sc2-raw-unit-command 16 (sc2-point2d 4.0 5.0) 0 '(7) #f))
     (if (= frame 36) '(1 1) '(1))))
  (define rows
    (for/list ([line (in-lines (open-input-string (get-output-string detail)))])
      (string->jsexpr line)))
  (check-equal? (map (lambda (r) (hash-ref r 'frame)) rows) '(36 40))
  (check-equal? (length (regexp-match* #rx"SCBOT_SQUAD" (get-output-string log))) 1)
  (define (first-in row key) (car (hash-ref row key)))
  (define obs (hash-ref (first-in (car rows) 'ally) 'observed))
  (check-equal? (hash-ref obs 'cooldown) 4.5)
  (check-equal? (hash-ref (cadr (hash-ref obs 'orders)) 'point) '(2.0 3.0))
  (check-equal? (hash-ref (first-in (car rows) 'proposal) 'tags) '(7))
  (check-equal? (hash-ref (first-in (car rows) 'admitted) 'point) '(4.0 5.0))
  (check-equal? (hash-ref (first-in (car rows) 'wire) 'result) 1)
  (check-false (hash-ref (first-in (cadr rows) 'wire) 'result)))
