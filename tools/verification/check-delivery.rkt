#lang racket/base

(require racket/list racket/runtime-path racket/system
         "../../lib/fairplay/human-attention-controller.rkt"
         "../../lib/perception/frame-perception.rkt"
         "../../lib/tactics/squad-abilities.rkt")

(define-runtime-path here ".")
(define table
  (let ([out (open-output-string)])
    (parameterize ([current-directory here] [current-output-port out])
      (unless (system* (find-executable-path "lean") "-DwarningAsError=true" "--run" "Delivery.lean")
        (error 'delivery "~a" (get-output-string out))))
    (define in (open-input-string (get-output-string out)))
    (begin0
      (for/vector ([n (in-range 1024)])
        (define row (read in))
        (unless (and (equal? n (car row)) (= (length row) 4)
                     (andmap (lambda (v) (memv v '(0 1))) (cdr row)))
          (error 'delivery "bad model row ~a" row))
        (cdr row))
      (unless (eof-object? (read in)) (error 'delivery "unexpected model output")))))

(define (transition . flags)
  (vector-ref table
              (for/sum ([flag flags] [i (in-naturals)] #:when flag)
                (arithmetic-shift 1 i))))

(define (location tag) (if (or (<= tag 2) (= tag 6)) 25.0 90.0))
(define (height tag) (+ (location tag) (* 2.0 (modulo tag 3))))
(define (unit tag type)
  (define p (location tag))
  (hasheq 'id tag 'tag tag 'type type 'x p 'y (height tag) 'hp 100.0 'max-hp 100.0
          'health 100.0 'display-type 1 'build-progress 1.0))
(define (member-of? fb slot tag)
  (and (memv tag (hash-ref (attention-feedback-bound-control-group-tags fb) slot '())) #t))
(define (wing fb tag)
  (for/first ([k '(5 6 7 8)] #:when (member-of? fb k tag)) k))
(define (inside? fb tag)
  (define p (location tag))
  (and (<= (abs (- p (attention-feedback-cam-x fb))) 12.0)
       (<= (abs (- (height tag) (attention-feedback-cam-y fb))) 9.0)))

(define counts (make-hash))
(define (count! key) (hash-update! counts key add1 0))

;; Keep the observed mode fixed to stress retries, including rejected
;; attempts. Request at the attention boundary independently of dwell.
(define (exercise ability mask first bay?)
  (define ctrl
    (make-human-attention-controller #:initial-cam-x first #:initial-cam-y first
                                     #:profile (make-pro-fairplay-profile 'Terran)))
  (define tanks '(1 2 3 4))
  (define initial (filter (lambda (tag) (bitwise-bit-set? mask (sub1 tag))) tanks))
  ;; A Marine shares the key. It can never receive the mode command.
  (attention-controller-bind-control-group! ctrl 1 (cons 5 initial))
  (define deploy? (= ability 388))
  (define modes (make-hash))
  (define pending (make-hasheqv))
  (define last (make-hasheqv))
  (define army (make-hasheqv))
  (for ([tag initial]) (hash-set! army tag #t))
  (define wings (make-hasheqv))
  (for ([i (in-range 32)])
    (define frame (+ 140 (* 4 i)))
    (define before (attention-controller-feedback ctrl frame))
    (define alive (if (< i 24) tanks '(1 3 4)))
    (define excluded (if (<= 8 i 20) '(1 3) '()))
    ;; Leave Tank 3 quiet before the rebind. Otherwise duplicate suppression
    ;; can hide a stale hotkey even if the locality check admits the actor.
    (define requested (if (or (<= 8 i 11) (= (modulo i 3) 2)) '(1 4) alive))
    (define buildings (if (and bay? (>= i 12)) (list (unit 6 'engineering-bay)) '()))
    (define reclaim? (and (pair? buildings) (attention-feedback-fixation-ready? before)
                          (inside? before 6)))
    (define fp
      (build-frame-perception
       frame (cons (unit 5 'marine)
                   (for/list ([tag alive])
                     (unit tag (if deploy? 'siege-tank 'siege-tank-sieged))))
       buildings '() '() #:race 'Terran))
    (define aim (if (even? (quotient i 8)) 90.0 25.0))
    (define bid (make-camera-bid #:region-id (if (= aim 90.0) 'main-army 'home-defense)
                                 #:focus-x aim #:focus-y aim #:salience 1.0
                                 #:urgent-crisis? #t #:min-dwell-loops 4))
    (parameterize ([current-siege-requests pending])
      (for ([tag requested])
        (request-tank-mode! modes tag frame (if deploy? 'remote-deploy 'remote-exit))))
    (define intent (make-intent-cmd #:source 'tactical-squad #:squad-or-group-id 'main-army
                                    #:unit-tags requested #:ability-id ability))
    (define result
      (step-human-attention-controller! ctrl fp frame (list intent) (list bid)
                                        #:auto-sweep-cg1-exclude-tags excluded))
    (define after (fairplay-step-result-feedback result))
    (define (fail . detail)
      (error 'delivery "ability ~a, initial mask ~a, camera ~a, bay ~a, frame ~a, ~a"
             ability mask first bay? frame detail))
    (define groups (attention-feedback-bound-control-group-tags after))
    (when (and reclaim? (not (equal? '(6) (hash-ref groups 8 '()))))
      (fail 'missing-bay))
    ;; Read actors from wire commands independently of the signature cache
    ;; consumed by the production timer update.
    (define sent
      (append-map (lambda (cmd)
                    (unless (= ability (fairplay-unit-cmd-ability-id cmd)) (fail cmd))
                    (fairplay-unit-cmd-unit-tags cmd))
                  (fairplay-step-result-wire-unit-commands result)))
    (unless (and (not (check-duplicates sent)) (andmap (lambda (t) (memv t requested)) sent))
      (fail 'unexpected-actors sent))
    ;; Same history through 184. At 188 only the Bay differs.
    (when (and (zero? mask) (= first 90.0) (= i 12))
      (unless (and (equal? (wing before 3) 8) (not (member-of? before 1 3))
                   (not (inside? before 3)) (equal? (and (memv 3 sent) #t) (not bay?)))
        (fail 'reclaimed-key sent)))
    (settle-siege-requests! pending modes frame (fairplay-step-result-emitted-cmd-sigs result))
    (unless (hash-empty? pending) (fail 'unsettled pending))
    (when (and (pair? sent) (< (length sent) (length requested))) (count! 'split))
    (when (fairplay-step-result-wire-camera-action result) (count! 'jump))
    (for ([tag tanks])
      (define main? (hash-ref army tag #f))
      (define old (hash-ref wings tag #f))
      (define prior (or main? old))
      (define seen (and (attention-feedback-fixation-ready? before) (inside? before tag)))
      (define issued (memv tag sent))
      (define new (wing after tag))
      (define taken (and (equal? old 8) reclaim?))
      (when (and taken (not main?) (not seen) (memv tag requested))
        (count! 'lost-remote))
      ;; Saving a box and emitting an order are choices. The model checks
      ;; whether those choices were possible from the prior state.
      (define row (transition main? old (memv tag alive) seen (memv tag excluded)
                              (memv old '(5 6 7)) taken (and new (or taken (not old)))
                              (memv tag requested) issued))
      (define bound (= (car row) 1))
      (define saved (= (cadr row) 1))
      (define delivered (= (caddr row) 1))
      (unless (and (equal? main? (member-of? before 1 tag))
                   (equal? old (wing before tag))
                   (for/and ([k (in-hash-keys groups)])
                     (or (= k 1) (equal? k new) (not (member-of? after k tag))))
                   (equal? bound (member-of? after 1 tag))
                   (equal? saved (and new #t))
                   (or taken (not old) (not new) (= old new))
                   (equal? delivered (and issued #t)))
        (fail tag 'prior main? old 'seen seen 'expected row 'sent sent
              (attention-feedback-bound-control-group-tags after)))
      (hash-set! army tag bound)
      (hash-set! wings tag new)
      (define key (cons tag (if deploy? 'offscreen-siege-try 'offscreen-unroot-try)))
      (when delivered (hash-set! last tag frame))
      (unless (= (hash-ref last tag 0) (hash-ref modes key 0))
        (fail tag 'timer (hash-ref last tag 0) (hash-ref modes key 0)))
      (count! 'steps)
      (when (and prior (not bound) (not saved)) (count! 'removed))
      (when (and issued (not seen))
        (count! 'remote)
        (when (and old (not main?)) (count! 'wing-only)))
      (when (and (not issued) (memv tag requested) (positive? (hash-ref last tag 0)))
        (count! 'denied-retry))
      (when (and (not prior) seen issued) (count! 'local))
      (when (and (not prior) (not (inside? before tag)) (inside? after tag)
                 (memv tag requested)) (count! 'destination)))))

(for* ([ability '(388 390)] [mask (in-range 16)] [first '(25.0 90.0)] [bay? '(#f #t)])
  (exercise ability mask first bay?))
(for ([key '(split jump removed remote wing-only lost-remote local denied-retry destination)])
  (unless (positive? (hash-ref counts key 0)) (error 'delivery "no ~a coverage" key)))
(printf "Checked 128 attention histories. ~a\n" counts)
